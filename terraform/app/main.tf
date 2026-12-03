# Default VPC keeps the footprint (and cost) minimal: public subnets, an
# internet gateway and no NAT gateway. See README for the production layout.
data "aws_vpc" "default" {
  default = true
}

# Not every AZ offers every instance type (e.g. t3.micro in use1-az3), so only
# consider subnets in AZs where the chosen type is available.
data "aws_ec2_instance_type_offerings" "available" {
  location_type = "availability-zone"
  filter {
    name   = "instance-type"
    values = [var.instance_type]
  }
}

data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
  filter {
    name   = "default-for-az"
    values = ["true"]
  }
  filter {
    name   = "availability-zone"
    values = data.aws_ec2_instance_type_offerings.available.locations
  }
}

data "aws_iam_openid_connect_provider" "github" {
  url = "https://token.actions.githubusercontent.com"
}

module "app_server" {
  source = "../modules/app_server"

  project     = var.project
  environment = var.environment

  vpc_id    = data.aws_vpc.default.id
  subnet_id = var.subnet_id != "" ? var.subnet_id : sort(data.aws_subnets.default.ids)[0]

  instance_type       = var.instance_type
  architecture        = var.architecture
  root_volume_size_gb = var.root_volume_size_gb
  allowed_http_cidrs  = var.allowed_http_cidrs
  log_retention_days  = var.log_retention_days
  app_log_level       = var.app_log_level

  ecr_repository_name      = var.ecr_repository_name
  initial_image_tag        = var.initial_image_tag
  github_repository        = var.github_repository
  github_oidc_provider_arn = data.aws_iam_openid_connect_provider.github.arn
}
