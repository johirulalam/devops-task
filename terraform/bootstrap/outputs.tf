output "state_bucket" {
  description = "Pass to the other stacks: terraform init -backend-config=\"bucket=<this>\""
  value       = aws_s3_bucket.state.bucket
}

output "state_kms_key_arn" {
  description = "KMS key encrypting the state bucket."
  value       = aws_kms_key.state.arn
}

output "aws_region" {
  value = var.aws_region
}
