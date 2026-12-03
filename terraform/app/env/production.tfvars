environment         = "production"
aws_region          = "us-east-1"
instance_type       = "t3.small" # headroom for traffic; t4g.small (arm64) is ~20% cheaper
architecture        = "x86_64"
root_volume_size_gb = 20
log_retention_days  = 90
app_log_level       = "info"
