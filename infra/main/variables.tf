variable "region" {
  description = "AWS region for everything in this project"
  type        = string
  default     = "us-east-1"
}
variable "alert_email" {
  description = "Where CloudWatch alarm emails go. Set in alerts.auto.tfvars (git-ignored), never in code."
  type        = string
  # No default on purpose: Terraform must be told, so the address is never in git.
}

variable "db_endpoint_override" {
  description = "Incident use only: host:port of a restored DB instance for the app to use instead of radar-db. Empty = radar-db."
  type        = string
  default     = ""
}
