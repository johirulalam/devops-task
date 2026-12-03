terraform {
  # >= 1.10 for S3-native state locking (use_lockfile), used by the other stacks.
  required_version = ">= 1.10.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  # Chicken-and-egg: this stack creates the state bucket, so its own state is
  # local. It holds a single bucket and is applied once per AWS account.
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project   = var.project
      ManagedBy = "terraform"
      Stack     = "bootstrap"
    }
  }
}
