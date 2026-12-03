###############################################################################
# app_server: one EC2 host running the application container for one
# environment, plus everything it needs (security group, least-privilege
# instance role, CloudWatch log group) and a deploy role scoped to it.
###############################################################################

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}
data "aws_partition" "current" {}

locals {
  name       = "${var.project}-${var.environment}"
  account_id = data.aws_caller_identity.current.account_id
  region     = data.aws_region.current.region
  partition  = data.aws_partition.current.partition
  ecr_repo   = "arn:${local.partition}:ecr:${local.region}:${local.account_id}:repository/${var.ecr_repository_name}"
  registry   = "${local.account_id}.dkr.ecr.${local.region}.amazonaws.com"
  tags = merge(var.tags, {
    Project     = var.project
    Environment = var.environment
  })
}

# Latest Amazon Linux 2023 AMI (ships with the SSM agent and AWS CLI v2).
data "aws_ssm_parameter" "al2023" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-${var.architecture}"
}

###############################################################################
# Logs
###############################################################################
resource "aws_cloudwatch_log_group" "app" {
  name              = "/${var.project}/${var.environment}/app"
  retention_in_days = var.log_retention_days
  tags              = local.tags
}

###############################################################################
# Network: only HTTP in; HTTPS out (ECR, S3 layers, SSM, CloudWatch, dnf).
# No SSH: shell access and deploys go through SSM, which is IAM-authenticated
# and audited in CloudTrail.
###############################################################################
resource "aws_security_group" "app" {
  name        = "${local.name}-app"
  description = "${local.name}: HTTP in, HTTPS out. No SSH (SSM is used instead)."
  vpc_id      = var.vpc_id
  tags        = merge(local.tags, { Name = "${local.name}-app" })
}

resource "aws_vpc_security_group_ingress_rule" "http" {
  for_each          = toset(var.allowed_http_cidrs)
  security_group_id = aws_security_group.app.id
  description       = "HTTP to the application"
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
  # Public web service by design; narrow allowed_http_cidrs or front it with an ALB/CloudFront if needed.
  cidr_ipv4 = each.value
}

resource "aws_vpc_security_group_egress_rule" "https" {
  security_group_id = aws_security_group.app.id
  description       = "HTTPS to AWS APIs (ECR, S3, SSM, CloudWatch) and OS package repos"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  # trivy:ignore:AVD-AWS-0104 justified: AWS public endpoints have no fixed CIDRs; VPC endpoints would remove this (see README, improvements).
  cidr_ipv4 = "0.0.0.0/0"
}

###############################################################################
# Instance role: pull this one ECR repo, write to this one log group, and the
# minimum the SSM agent needs for Run Command / Session Manager.
###############################################################################
data "aws_iam_policy_document" "ec2_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "instance" {
  name               = "${local.name}-instance"
  description        = "EC2 instance role for ${local.name}"
  assume_role_policy = data.aws_iam_policy_document.ec2_trust.json
  tags               = local.tags
}

data "aws_iam_policy_document" "instance" {
  statement {
    sid       = "EcrAuth"
    actions   = ["ecr:GetAuthorizationToken"] # not resource-scopable
    resources = ["*"]
  }
  statement {
    sid = "EcrPullThisRepo"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:GetDownloadUrlForLayer",
    ]
    resources = [local.ecr_repo]
  }
  statement {
    sid       = "WriteOwnLogGroup"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.app.arn}:*"]
  }
  # Minimal SSM agent permissions (instead of the broader
  # AmazonSSMManagedInstanceCore managed policy, which also grants
  # ssm:GetParameter(s) on every parameter in the account).
  statement {
    sid       = "SsmAgentCore"
    actions   = ["ssm:UpdateInstanceInformation"]
    resources = ["*"]
  }
  statement {
    sid = "SsmAgentMessaging"
    actions = [
      "ssmmessages:CreateControlChannel",
      "ssmmessages:CreateDataChannel",
      "ssmmessages:OpenControlChannel",
      "ssmmessages:OpenDataChannel",
      "ec2messages:AcknowledgeMessage",
      "ec2messages:DeleteMessage",
      "ec2messages:FailMessage",
      "ec2messages:GetEndpoint",
      "ec2messages:GetMessages",
      "ec2messages:SendReply",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "instance" {
  name   = "least-privilege"
  role   = aws_iam_role.instance.id
  policy = data.aws_iam_policy_document.instance.json
}

resource "aws_iam_instance_profile" "app" {
  name = "${local.name}-instance"
  role = aws_iam_role.instance.name
  tags = local.tags
}

###############################################################################
# Instance
###############################################################################
resource "aws_instance" "app" {
  ami                    = data.aws_ssm_parameter.al2023.insecure_value
  instance_type          = var.instance_type
  subnet_id              = var.subnet_id
  vpc_security_group_ids = [aws_security_group.app.id]
  iam_instance_profile   = aws_iam_instance_profile.app.name
  monitoring             = false # basic 5-min metrics are free; detailed costs extra

  user_data = templatefile("${path.module}/templates/cloud-init.yaml.tftpl", {
    aws_region        = local.region
    log_group         = aws_cloudwatch_log_group.app.name
    environment       = var.environment
    app_log_level     = var.app_log_level
    initial_image     = var.initial_image_tag == "" ? "" : "${local.registry}/${var.ecr_repository_name}:${var.initial_image_tag}"
    deploy_script_b64 = filebase64("${path.module}/files/deploy-app.sh")
  })
  # Bootstrap changes produce a fresh instance instead of silently drifting.
  user_data_replace_on_change = true

  metadata_options {
    http_tokens                 = "required" # IMDSv2 only
    http_put_response_hop_limit = 1          # containers (one extra hop) cannot reach IMDS / steal role creds
    http_endpoint               = "enabled"
    instance_metadata_tags      = "disabled"
  }

  root_block_device {
    volume_type           = "gp3"
    volume_size           = var.root_volume_size_gb
    encrypted             = true
    delete_on_termination = true
  }

  tags        = merge(local.tags, { Name = "${local.name}-app" })
  volume_tags = local.tags

  lifecycle {
    # A new AMI is published every few weeks; pick it up deliberately
    # (terraform apply -replace=...) rather than on an unrelated apply.
    ignore_changes = [ami]
  }
}

###############################################################################
# Deploy role for GitHub Actions: only the "<environment>" GitHub Environment
# of this repository can assume it, and it can only run SSM commands on
# instances tagged with this project + environment.
###############################################################################
data "aws_iam_policy_document" "deploy_trust" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [var.github_oidc_provider_arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${var.github_repository}:environment:${var.environment}"]
    }
  }
}

resource "aws_iam_role" "deploy" {
  name                 = "${local.name}-gha-deploy"
  description          = "GitHub Actions deploys to ${local.name} via SSM"
  assume_role_policy   = data.aws_iam_policy_document.deploy_trust.json
  max_session_duration = 3600
  tags                 = local.tags
}

data "aws_iam_policy_document" "deploy" {
  statement {
    sid       = "FindInstances"
    actions   = ["ec2:DescribeInstances"] # Describe* cannot be resource-scoped
    resources = ["*"]
  }
  statement {
    sid       = "CheckImageExists"
    actions   = ["ecr:DescribeImages"]
    resources = [local.ecr_repo]
  }
  statement {
    sid       = "RunShellScriptDocument"
    actions   = ["ssm:SendCommand"]
    resources = ["arn:${local.partition}:ssm:${local.region}::document/AWS-RunShellScript"]
  }
  statement {
    sid       = "OnlyThisEnvironmentsInstances"
    actions   = ["ssm:SendCommand"]
    resources = ["arn:${local.partition}:ec2:${local.region}:${local.account_id}:instance/*"]
    condition {
      test     = "StringEquals"
      variable = "ssm:resourceTag/Project"
      values   = [var.project]
    }
    condition {
      test     = "StringEquals"
      variable = "ssm:resourceTag/Environment"
      values   = [var.environment]
    }
  }
  statement {
    sid       = "ReadCommandResults"
    actions   = ["ssm:GetCommandInvocation", "ssm:ListCommandInvocations"]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "deploy" {
  name   = "ssm-deploy"
  role   = aws_iam_role.deploy.id
  policy = data.aws_iam_policy_document.deploy.json
}
