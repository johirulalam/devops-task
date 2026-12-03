output "ecr_repository_url" {
  description = "Image repository URL (without tag)."
  value       = aws_ecr_repository.app.repository_url
}

output "ecr_repository_arn" {
  value = aws_ecr_repository.app.arn
}

output "github_oidc_provider_arn" {
  value = local.oidc_provider_arn
}

output "publish_role_arn" {
  description = "Set as the repository-level GitHub Actions variable AWS_ROLE_ARN."
  value       = aws_iam_role.publish.arn
}
