variable "project_id" {
  type        = string
  description = "Google Cloud project id (mcduck-bank-2027-stage or mcduck-bank-2027)."
}

variable "environment" {
  type        = string
  description = "staging or production. Alerts exist only in production."

  validation {
    condition     = contains(["staging", "production"], var.environment)
    error_message = "environment must be \"staging\" or \"production\"."
  }
}

variable "github_repository" {
  type        = string
  description = "GitHub repository as owner/name. Besides labelling, it feeds the identity condition (job_workflow_ref), which is case-sensitive: it must match GitHub's canonical owner/name exactly. Trust also rests on the numeric repository id."
  default     = "tbailey1712/mcduck-bank"
}

variable "github_repository_id" {
  type        = string
  description = "Numeric GitHub repository id. No default: supplied from the untracked <env>.local.tfvars."

  validation {
    condition     = can(regex("^[0-9]+$", var.github_repository_id))
    error_message = "github_repository_id must be the numeric repository id."
  }
}

variable "github_environment" {
  type        = string
  description = "The one GitHub environment whose workflows may impersonate the deployer."

  validation {
    condition     = can(regex("^[a-z0-9-]+$", var.github_environment))
    error_message = "github_environment must be lowercase letters, digits and hyphens."
  }
}

variable "runtime_service_account_email" {
  type        = string
  description = "Email of the project's DEFAULT compute service account (the functions no longer run as it; builds still may). No default: differs per project."
}

variable "alert_email" {
  type        = string
  description = "Address that receives alerts. Only used when environment is production."
  sensitive   = true
  default     = null
}

variable "database_delete_protection" {
  type        = bool
  description = "Firestore delete protection. Set per environment in the tfvars file to today's state (staging false, production true)."
  default     = false
}

variable "database_pitr_enabled" {
  type        = bool
  description = "Firestore point-in-time recovery. Today's state is disabled; flip after the import plan is empty."
  default     = false
}

variable "secret_replication" {
  type = object({
    automatic = bool
    locations = list(string)
  })
  description = "Replication of the two secret containers, matching what gcloud secrets describe shows. automatic = true for automatic replication; otherwise list the user-managed locations."
}
