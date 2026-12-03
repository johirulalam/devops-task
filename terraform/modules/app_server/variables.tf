variable "project" {
  description = "Project name; prefixes resource names and is the Project tag the CD pipeline targets."
  type        = string
}

variable "environment" {
  description = "Deployment environment."
  type        = string

  validation {
    condition     = contains(["staging", "production"], var.environment)
    error_message = "environment must be \"staging\" or \"production\"."
  }
}

variable "vpc_id" {
  description = "VPC to launch into."
  type        = string
}

variable "subnet_id" {
  description = "Public subnet for the instance."
  type        = string
}

variable "instance_type" {
  description = "EC2 instance type. Must match var.architecture (t3.* = x86_64, t4g.* = arm64)."
  type        = string
  default     = "t3.micro"
}

variable "architecture" {
  description = "CPU architecture of the AMI; the image is multi-arch so either works."
  type        = string
  default     = "x86_64"

  validation {
    condition     = contains(["x86_64", "arm64"], var.architecture)
    error_message = "architecture must be x86_64 or arm64."
  }
}

variable "root_volume_size_gb" {
  description = "Root EBS volume size (GiB)."
  type        = number
  default     = 10
}

variable "allowed_http_cidrs" {
  description = "CIDRs allowed to reach the app on port 80. Public by default (it is a public web service)."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "log_retention_days" {
  description = "CloudWatch Logs retention for the container log group."
  type        = number
  default     = 30

  validation {
    condition     = contains([1, 3, 5, 7, 14, 30, 60, 90, 120, 150, 180, 365, 400, 545, 731, 1096, 1827, 2192, 2557, 2922, 3288, 3653], var.log_retention_days)
    error_message = "log_retention_days must be a value CloudWatch Logs supports (e.g. 7, 14, 30, 90, 365)."
  }
}

variable "app_log_level" {
  description = "LOG_LEVEL passed to the application."
  type        = string
  default     = "info"
}

variable "ecr_repository_name" {
  description = "ECR repository holding the application image."
  type        = string
}

variable "initial_image_tag" {
  description = "Image tag deployed at first boot. Empty = skip; the CD pipeline deploys later."
  type        = string
  default     = ""
}

variable "github_repository" {
  description = "owner/name of the GitHub repository whose '<environment>' GitHub Environment may deploy here."
  type        = string
}

variable "github_oidc_provider_arn" {
  description = "ARN of the account's GitHub Actions OIDC provider (from the global stack)."
  type        = string
}

variable "tags" {
  description = "Extra tags for all resources."
  type        = map(string)
  default     = {}
}
