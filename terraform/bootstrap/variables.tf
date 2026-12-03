variable "aws_region" {
  description = "Region for the Terraform state bucket."
  type        = string
  default     = "us-east-1"
}

variable "project" {
  description = "Project name, used as a prefix for resource names."
  type        = string
  default     = "devops-task"
}

variable "force_destroy" {
  description = "Allow `terraform destroy` to delete a non-empty state bucket. Keep false outside of throwaway test accounts."
  type        = bool
  default     = false
}

variable "noncurrent_version_retention_days" {
  description = "How long old state versions are kept (for recovery from a bad apply)."
  type        = number
  default     = 90
}
