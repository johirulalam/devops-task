terraform {
  required_version = ">= 1.10.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  # Partial configuration; one state file per environment:
  #   terraform init -backend-config=env/staging.s3.tfbackend -backend-config="bucket=<state_bucket>"
  backend "s3" {}
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project     = var.project
      Environment = var.environment
      ManagedBy   = "terraform"
      Stack       = "app"
      Repository  = var.github_repository
    }
  }
}
