# Offline plan-level tests for the app_server module: `terraform test`
# needs no AWS account. API-backed data sources are overridden; IAM policy
# documents are rendered by the real provider so their content is asserted.

provider "aws" {
  region                      = "us-east-1"
  access_key                  = "test"
  secret_key                  = "test"
  skip_credentials_validation = true
  skip_requesting_account_id  = true
  skip_metadata_api_check     = true
}

override_data {
  target = data.aws_caller_identity.current
  values = { account_id = "123456789012" }
}

override_data {
  target = data.aws_ssm_parameter.al2023
  values = { insecure_value = "ami-0123456789abcdef0" }
}

variables {
  project                  = "devops-task"
  vpc_id                   = "vpc-0123456789abcdef0"
  subnet_id                = "subnet-0123456789abcdef0"
  ecr_repository_name      = "devops-task"
  github_repository        = "johirulalam/devops-task"
  github_oidc_provider_arn = "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com"
}

run "staging_is_locked_down" {
  command = plan

  variables {
    environment        = "staging"
    log_retention_days = 14
    initial_image_tag  = "1.0.7"
  }

  assert {
    condition     = aws_instance.app.metadata_options[0].http_tokens == "required"
    error_message = "IMDSv2 must be enforced"
  }
  assert {
    condition     = aws_instance.app.metadata_options[0].http_put_response_hop_limit == 1
    error_message = "IMDS hop limit must be 1 so containers cannot obtain instance credentials"
  }
  assert {
    condition     = aws_instance.app.root_block_device[0].encrypted
    error_message = "Root volume must be encrypted"
  }
  assert {
    condition     = alltrue([for r in aws_vpc_security_group_ingress_rule.http : r.from_port == 80 && r.to_port == 80])
    error_message = "Only port 80 may be open inbound (no SSH)"
  }
  assert {
    condition     = aws_vpc_security_group_egress_rule.https.from_port == 443 && aws_vpc_security_group_egress_rule.https.to_port == 443
    error_message = "Egress must be limited to HTTPS"
  }
  assert {
    condition     = aws_cloudwatch_log_group.app.retention_in_days == 14 && aws_cloudwatch_log_group.app.name == "/devops-task/staging/app"
    error_message = "Log group must be per-environment with explicit retention"
  }
  assert {
    condition     = strcontains(aws_instance.app.user_data, "LOG_GROUP=/devops-task/staging/app") && strcontains(aws_instance.app.user_data, "APP_ENV=staging")
    error_message = "cloud-init must configure the awslogs group and app environment"
  }
  assert {
    condition     = strcontains(aws_instance.app.user_data, "123456789012.dkr.ecr.us-east-1.amazonaws.com/devops-task:1.0.7")
    error_message = "Initial deploy must use the ECR image for initial_image_tag"
  }
  assert {
    condition     = aws_instance.app.tags["Environment"] == "staging" && aws_instance.app.tags["Project"] == "devops-task"
    error_message = "Instance must carry the tags the CD pipeline and deploy role rely on"
  }
  assert {
    condition     = jsondecode(aws_iam_role.deploy.assume_role_policy).Statement[0].Condition.StringEquals["token.actions.githubusercontent.com:sub"] == "repo:johirulalam/devops-task:environment:staging"
    error_message = "Deploy role must only trust the staging GitHub Environment"
  }
  assert {
    condition = contains(
      [for s in jsondecode(data.aws_iam_policy_document.deploy.json).Statement : try(s.Condition.StringEquals["ssm:resourceTag/Environment"], "")],
      "staging"
    )
    error_message = "Deploy role may only send commands to staging instances"
  }
}

run "production_uses_own_scope" {
  command = plan

  variables {
    environment        = "production"
    log_retention_days = 90
  }

  assert {
    condition     = aws_cloudwatch_log_group.app.name == "/devops-task/production/app" && aws_cloudwatch_log_group.app.retention_in_days == 90
    error_message = "Production log group/retention not applied"
  }
  assert {
    condition     = !strcontains(aws_instance.app.user_data, "deploy-app.sh deploy")
    error_message = "No initial deploy when initial_image_tag is empty"
  }
  assert {
    condition     = jsondecode(aws_iam_role.deploy.assume_role_policy).Statement[0].Condition.StringEquals["token.actions.githubusercontent.com:sub"] == "repo:johirulalam/devops-task:environment:production"
    error_message = "Production deploy role must only trust the production GitHub Environment"
  }
}

run "rejects_unknown_environment" {
  command = plan

  variables {
    environment = "dev"
  }

  expect_failures = [var.environment]
}
