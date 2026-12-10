locals {
  # Body sent on POST /transactional/v2/projects
  project_payload = jsonencode({
    name      = var.project_name
    generator = "terraform-ibm-watsonx-ai"
    type      = "wx"
    storage = {
      type         = "bmcos_object_storage"
      guid         = var.cos_guid
      resource_crn = var.cos_crn
      delegated    = var.watsonx_project_delegated
    }
    description = var.project_description
    public      = true
    tags        = var.project_tags
    compute = [
      {
        name = var.watsonx_ai_runtime_name
        guid = var.watsonx_ai_runtime_guid
        type = "machine_learning"
        crn  = var.watsonx_ai_runtime_crn
      }
    ]
    settings = {
      access_restrictions = {
        data = var.mark_as_sensitive
      }
    }
  })

  # Body sent on PATCH /v2/projects/{id}
  project_patch = jsonencode({
    name        = var.project_name
    type        = "wx"
    description = var.project_description
    public      = true
    compute = [
      {
        name        = var.watsonx_ai_runtime_name
        guid        = var.watsonx_ai_runtime_guid
        type        = "machine_learning"
        crn         = var.watsonx_ai_runtime_crn
        credentials = {}
      }
    ]
  })
}

# Creates the project over HTTP (POST) if a project with this name does not exist yet.
# The name is only used here, to find or create the project. Once the project exists
# its ID is recorded in terraform_data.project_id, and every later step uses the ID.
resource "terraform_data" "project" {
  triggers_replace = {
    region      = var.region
    script_hash = filesha256("${path.module}/scripts/project.sh")
  }

  provisioner "local-exec" {
    command     = "${path.module}/scripts/project.sh create"
    interpreter = ["/bin/bash", "-c"]
    environment = {
      iam_token       = local.sensitive_tokendata
      region          = var.region
      project_payload = local.project_payload
    }
  }
}

# Finds the project by name. This is only used to learn the ID the first time (new
# deployment, or an upgrade from the restapi provider). After a rename the name no
# longer matches, so an empty result is not an error.
data "http" "project_by_name" {
  depends_on = [terraform_data.project]
  url        = "${local.dataplatform_api}/v2/projects?name=${urlencode(var.project_name)}&limit=100"
  method     = "GET"
  request_headers = {
    Accept        = "application/json"
    Authorization = local.sensitive_tokendata
  }

  retry {
    attempts     = 3
    min_delay_ms = 2000
  }

  lifecycle {
    postcondition {
      condition     = self.status_code == 200
      error_message = "Looking up the watsonx.ai project '${var.project_name}' returned HTTP ${self.status_code}."
    }
  }
}

locals {
  discovered_project_id = try([for p in jsondecode(data.http.project_by_name.response_body).resources : p.metadata.guid if p.entity.name == var.project_name][0], null)
}

# Records the project ID in state. The input is set once, when this resource is
# created, and is never changed afterwards (ignore_changes), so renaming the project
# does not lose track of it.
resource "terraform_data" "project_id" {
  input = local.discovered_project_id
  triggers_replace = {
    region = var.region
  }

  lifecycle {
    ignore_changes = [input]
    postcondition {
      condition     = self.input != null
      error_message = "Could not find the watsonx.ai project '${var.project_name}' to record its ID."
    }
  }
}

# Deletes the project on destroy. The destroy provisioner cannot read provider data
# sources or variables, only 'self', so the API key is kept in the resource.
# The key is in triggers_replace and not in input, because input is mirrored to the
# output attribute, which would print the previous key in clear text in the plan.
# create_before_destroy makes a changed key create the new resource first. Terraform then
# removes the old (deposed) object without running its destroy provisioner, so a key
# change does not delete the project. The provisioner runs on terraform destroy, with the
# latest key. IBMCLOUD_API_KEY is only set for the script when a key is passed, otherwise
# project.sh uses the IBMCLOUD_API_KEY already exported in the environment.
resource "terraform_data" "project_delete" {
  depends_on = [terraform_data.project_id]
  input = {
    project_id = terraform_data.project_id.input
    region     = var.region
  }
  triggers_replace = {
    api_key = var.ibmcloud_api_key
  }

  lifecycle {
    create_before_destroy = true
  }

  provisioner "local-exec" {
    when        = destroy
    command     = "${path.module}/scripts/project.sh delete"
    interpreter = ["/bin/bash", "-c"]
    environment = merge(
      {
        region     = self.input.region
        project_id = self.input.project_id != null ? self.input.project_id : ""
      },
      self.triggers_replace.api_key != null ? { IBMCLOUD_API_KEY = self.triggers_replace.api_key } : {}
    )
  }
}

# Applies the mutable settings over HTTP (PATCH) whenever they change, without
# replacing the project. The project is addressed by ID, so a changed name is
# applied as a rename.
resource "terraform_data" "project_update" {
  depends_on = [terraform_data.project_id]
  triggers_replace = {
    project_name            = var.project_name
    region                  = var.region
    project_description     = var.project_description
    watsonx_ai_runtime_name = var.watsonx_ai_runtime_name
    watsonx_ai_runtime_guid = var.watsonx_ai_runtime_guid
    watsonx_ai_runtime_crn  = var.watsonx_ai_runtime_crn
    script_hash             = filesha256("${path.module}/scripts/project.sh")
  }

  provisioner "local-exec" {
    command     = "${path.module}/scripts/project.sh update"
    interpreter = ["/bin/bash", "-c"]
    environment = {
      iam_token     = local.sensitive_tokendata
      region        = var.region
      project_id    = terraform_data.project_id.input
      project_patch = local.project_patch
    }
  }
}

resource "time_sleep" "wait_5_seconds" {
  depends_on      = [terraform_data.project_id, terraform_data.project_update]
  create_duration = "5s"
}

# Reads the project back over HTTP by ID (GET /v2/projects?project_ids=...).
data "http" "project" {
  depends_on = [time_sleep.wait_5_seconds]
  url        = "${local.dataplatform_api}/v2/projects?project_ids=${terraform_data.project_id.input}&limit=100"
  method     = "GET"
  request_headers = {
    Accept        = "application/json"
    Authorization = local.sensitive_tokendata
  }

  retry {
    attempts     = 3
    min_delay_ms = 2000
  }

  lifecycle {
    postcondition {
      condition     = self.status_code == 200
      error_message = "Reading the watsonx.ai project '${var.project_name}' returned HTTP ${self.status_code}."
    }
    postcondition {
      condition     = length([for p in try(jsondecode(self.response_body).resources, []) : p if p.metadata.guid == terraform_data.project_id.input]) == 1
      error_message = "Expected exactly one watsonx.ai project with ID '${terraform_data.project_id.input}'."
    }
  }
}

locals {
  dataplatform_api_mapping = {
    "us-south" = "https://api.dataplatform.cloud.ibm.com",
    "eu-gb"    = "https://api.eu-gb.dataplatform.cloud.ibm.com",
    "eu-de"    = "https://api.eu-de.dataplatform.cloud.ibm.com",
    "jp-tok"   = "https://api.jp-tok.dataplatform.cloud.ibm.com",
    "au-syd"   = "https://api.au-syd.dai.cloud.ibm.com",
    "ca-tor"   = "https://api.ca-tor.dai.cloud.ibm.com"
  }
  dataplatform_api     = local.dataplatform_api_mapping[var.region]
  watsonx_project_data = [for p in jsondecode(data.http.project.response_body).resources : p if p.metadata.guid == terraform_data.project_id.input][0]
  watsonx_project_id   = local.watsonx_project_data.metadata.guid
  dataplatform_ui_mapping = {
    "us-south" = "https://dataplatform.cloud.ibm.com",
    "eu-gb"    = "https://eu-gb.dataplatform.cloud.ibm.com",
    "eu-de"    = "https://eu-de.dataplatform.cloud.ibm.com",
    "jp-tok"   = "https://jp-tok.dataplatform.cloud.ibm.com",
    "au-syd"   = "https://au-syd.dai.cloud.ibm.com",
    "ca-tor"   = "https://ca-tor.dai.cloud.ibm.com"
  }
  dataplatform_ui = local.dataplatform_ui_mapping[var.region]

  #following are required for output
  account_id = module.watsonx_ai_runtime_crn_parser.account_id
}

module "watsonx_ai_runtime_crn_parser" {
  source  = "terraform-ibm-modules/common-utilities/ibm//modules/crn-parser"
  version = "1.9.0"
  crn     = var.watsonx_ai_runtime_crn
}

data "ibm_iam_auth_token" "tokendata" {}

locals {
  sensitive_tokendata = sensitive(data.ibm_iam_auth_token.tokendata.iam_access_token)
}

resource "null_resource" "add_collaborators_to_project" {
  for_each   = { for member in var.watsonx_ai_new_project_members : member.email => member }
  depends_on = [data.ibm_iam_auth_token.tokendata]
  triggers = {
    always_run = timestamp()
  }
  provisioner "local-exec" {
    command     = "${path.module}/scripts/add_collaborators_to_project.sh"
    interpreter = ["/bin/bash", "-c"]
    environment = {
      iam_token  = local.sensitive_tokendata
      region     = var.region
      project_id = local.watsonx_project_id
      user_name  = each.value.email
      iam_id     = each.value.iam_id
      role       = each.value.role
      state      = each.value.state
      type       = each.value.type
    }
  }
}
