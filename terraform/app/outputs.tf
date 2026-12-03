output "instance_id" {
  value = module.app_server.instance_id
}

output "app_url" {
  value = module.app_server.app_url
}

output "public_ip" {
  value = module.app_server.public_ip
}

output "log_group_name" {
  value = module.app_server.log_group_name
}

output "deploy_role_arn" {
  description = "Set as AWS_ROLE_ARN on the matching GitHub Environment."
  value       = module.app_server.deploy_role_arn
}

output "ssm_session_command" {
  description = "Interactive shell without SSH."
  value       = "aws ssm start-session --target ${module.app_server.instance_id} --region ${var.aws_region}"
}

output "tail_logs_command" {
  value = "aws logs tail ${module.app_server.log_group_name} --follow --region ${var.aws_region}"
}
