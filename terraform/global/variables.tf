variable "aws_region" {
  description = "AWS region for the ECR repository."
  type        = string
  default     = "us-east-1"
}

variable "project" {
  description = "Project name, used as a prefix for resource names."
  type        = string
  default     = "devops-task"
}

variable "github_repository" {
  description = "GitHub repository (owner/name) allowed to assume the CI role."
  type        = string
  default     = "johirulalam/devops-task"

  validation {
    condition     = can(regex("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", var.github_repository))
    error_message = "Use the form owner/repository."
  }
}

variable "create_github_oidc_provider" {
  description = "Create the GitHub Actions OIDC provider. Set false if the account already has one (only one per URL is allowed)."
  type        = bool
  default     = true
}

variable "ecr_keep_images" {
  description = "Number of tagged images kept in ECR (older ones expire)."
  type        = number
  default     = 30
}

variable "ecr_force_delete" {
  description = "Allow destroying the ECR repository while it still contains images. Convenient for test accounts; set false in production."
  type        = bool
  default     = true
}
