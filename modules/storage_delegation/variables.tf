############################################################
# COS variables
############################################################

variable "cos_instance_guid" {
  description = "The globally unique identifier of the Cloud Object Storage instance."
  type        = string
  default     = null
}

############################################################
# KMS variables
############################################################

variable "cos_kms_key_crn" {
  description = "The KMS key CRN used to encrypt the COS buckets used by the watsonx.ai projects."
  type        = string
  default     = null
}

variable "ibmcloud_api_key" {
  type        = string
  description = "The IBM Cloud API key that the destroy time script uses to delete the storage delegation. The key is stored in the Terraform state, and a changed key is stored without deleting the delegation. If not set, the script reads IBMCLOUD_API_KEY, IC_API_KEY or TF_VAR_ibmcloud_api_key from the environment."
  default     = null
  sensitive   = true
}

variable "skip_iam_authorization_policy" {
  type        = bool
  description = "Whether to create an IAM authorization policy that permits the Object Storage instance to read the encryption key from the KMS instance. An authorization policy must exist before an encrypted bucket can be created. Set to `true` to avoid creating the policy."
  default     = false
}
