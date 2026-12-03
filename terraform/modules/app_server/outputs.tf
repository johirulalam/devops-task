output "instance_id" {
  value = aws_instance.app.id
}

output "public_ip" {
  value = aws_instance.app.public_ip
}

output "public_dns" {
  value = aws_instance.app.public_dns
}

output "app_url" {
  value = "http://${aws_instance.app.public_dns}"
}

output "log_group_name" {
  value = aws_cloudwatch_log_group.app.name
}

output "security_group_id" {
  value = aws_security_group.app.id
}

output "instance_role_arn" {
  value = aws_iam_role.instance.arn
}

output "deploy_role_arn" {
  description = "Set as the AWS_ROLE_ARN variable of the matching GitHub Environment."
  value       = aws_iam_role.deploy.arn
}
