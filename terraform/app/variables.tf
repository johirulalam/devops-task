variable "aws_region" {
  description = "AWS region."
  type        = string
  default     = "us-east-1"
}

variable "project" {
  description = "Project name (resource prefix and Project tag used by the CD pipeline)."
  type        = string
  default     = "devops-task"
}

variable "environment" {
  description = "staging or production."
  type        = string
}

variable "github_repository" {
  description = "owner/name of the GitHub repository allowed to deploy."
  type        = string
  default     = "johirulalam/devops-task"
}

variable "instance_type" {
  description = "EC2 instance type."
  type        = string
  default     = "t3.micro"
}

variable "architecture" {
  description = "x86_64 (t3.*) or arm64 (t4g.*)."
  type        = string
  default     = "x86_64"
}

variable "root_volume_size_gb" {
  type    = number
  default = 10
}

variable "allowed_http_cidrs" {
  description = "CIDRs allowed to reach port 80."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "log_retention_days" {
  description = "CloudWatch Logs retention in days."
  type        = number
  default     = 30
}

variable "app_log_level" {
  type    = string
  default = "info"
}

variable "ecr_repository_name" {
  description = "Name of the ECR repository created by the global stack."
  type        = string
  default     = "devops-task"
}

variable "initial_image_tag" {
  description = "Image tag to deploy at first boot (empty = let CI/CD deploy)."
  type        = string
  default     = ""
}

variable "subnet_id" {
  description = "Optional explicit subnet. Default: a default-VPC subnet in an AZ that offers instance_type."
  type        = string
  default     = ""
}
