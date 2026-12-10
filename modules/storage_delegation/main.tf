module "kms_key_crn_parser" {
  source  = "terraform-ibm-modules/common-utilities/ibm//modules/crn-parser"
  version = "1.9.0"
  crn     = var.cos_kms_key_crn
}

locals {
  region = module.kms_key_crn_parser.region

  kms_service                 = module.kms_key_crn_parser.service_name
  kms_account_id              = module.kms_key_crn_parser.account_id
  kms_key_id                  = module.kms_key_crn_parser.resource
  target_resource_instance_id = module.kms_key_crn_parser.service_instance
}

resource "ibm_iam_authorization_policy" "cos_s2s_keyprotect" {
  count                       = !var.skip_iam_authorization_policy ? 1 : 0
  source_service_name         = "cloud-object-storage"
  source_resource_instance_id = var.cos_instance_guid
  resource_attributes {
    name     = "serviceName"
    operator = "stringEquals"
    value    = local.kms_service
  }
  resource_attributes {
    name     = "accountId"
    operator = "stringEquals"
    value    = local.kms_account_id
  }
  resource_attributes {
    name     = "serviceInstance"
    operator = "stringEquals"
    value    = local.target_resource_instance_id
  }
  resource_attributes {
    name     = "resourceType"
    operator = "stringEquals"
    value    = "key"
  }
  resource_attributes {
    name     = "resource"
    operator = "stringEquals"
    value    = local.kms_key_id
  }
  # Scope of policy now includes the key, so ensure to create new policy before
  # destroying old one to prevent any disruption to every day services.
  lifecycle {
    create_before_destroy = true
  }
  roles = ["Reader"]
}

resource "time_sleep" "wait_for_authorization_policy" {
  depends_on = [ibm_iam_authorization_policy.cos_s2s_keyprotect]
  # workaround for https://github.com/IBM-Cloud/terraform-provider-ibm/issues/4478
  create_duration = "60s"
  # workaround for https://github.com/terraform-ibm-modules/terraform-ibm-cos/issues/672
  destroy_duration = "30s"
}

data "ibm_iam_auth_token" "tokendata" {}

locals {
  sensitive_tokendata = sensitive(data.ibm_iam_auth_token.tokendata.iam_access_token)

  delegation_payload = jsonencode({
    cos_instance_id = var.cos_instance_guid
    kms_key_crn     = var.cos_kms_key_crn
    catalogs        = true
    projects        = true
  })
}

# Creates the storage delegation over HTTP (POST) and removes it on destroy (DELETE).
# The destroy provisioner cannot read provider data sources or variables, only 'self',
# so the API key is kept in triggers_replace. It is not kept in the input, because the
# input is mirrored to the output attribute, which would print the key in clear text.
# IBMCLOUD_API_KEY is only set for the script when a key is passed, otherwise
# storage_delegation.sh uses the IBMCLOUD_API_KEY already exported in the environment.
# The script hash is deliberately not a trigger here: changing the script must not
# replace this resource, because replacing it would delete and re-create the delegation.
# create_before_destroy makes a changed key create the new resource first. Terraform then
# removes the old (deposed) object without running its destroy provisioner, so a key
# change does not delete the delegation. The provisioner runs on terraform destroy.
resource "terraform_data" "storage_delegation" {
  depends_on = [time_sleep.wait_for_authorization_policy]
  triggers_replace = {
    cos_instance_id = var.cos_instance_guid
    region          = local.region
    api_key         = var.ibmcloud_api_key
  }

  lifecycle {
    create_before_destroy = true
  }

  provisioner "local-exec" {
    command     = "${path.module}/scripts/storage_delegation.sh create"
    interpreter = ["/bin/bash", "-c"]
    environment = {
      iam_token          = local.sensitive_tokendata
      region             = local.region
      delegation_payload = local.delegation_payload
    }
  }

  provisioner "local-exec" {
    when        = destroy
    command     = "${path.module}/scripts/storage_delegation.sh delete"
    interpreter = ["/bin/bash", "-c"]
    environment = merge(
      {
        region          = self.triggers_replace.region
        cos_instance_id = self.triggers_replace.cos_instance_id
      },
      self.triggers_replace.api_key != null ? { IBMCLOUD_API_KEY = self.triggers_replace.api_key } : {}
    )
  }
}

# Applies a changed KMS key over HTTP (PATCH) without removing the delegation.
# This has to be a separate resource: provisioners only run on create and destroy, so
# putting kms_key_crn in the triggers of the resource above would delete and re-create
# the delegation on every key change.
resource "terraform_data" "storage_delegation_update" {
  depends_on = [terraform_data.storage_delegation]
  triggers_replace = {
    cos_instance_id = var.cos_instance_guid
    region          = local.region
    kms_key_crn     = var.cos_kms_key_crn
    script_hash     = filesha256("${path.module}/scripts/storage_delegation.sh")
  }

  provisioner "local-exec" {
    command     = "${path.module}/scripts/storage_delegation.sh update"
    interpreter = ["/bin/bash", "-c"]
    environment = {
      iam_token          = local.sensitive_tokendata
      region             = local.region
      delegation_payload = local.delegation_payload
    }
  }
}
