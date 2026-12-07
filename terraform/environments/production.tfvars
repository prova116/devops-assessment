environment         = "production"
aws_region          = "ap-south-1"
instance_type       = "t3.small"
log_retention_days  = 30
root_volume_size_gb = 16
github_repository   = "OWNER/REPO"
container_image     = "ghcr.io/owner/repo:latest"
# In production, restrict to the load balancer / CDN ranges instead of the internet.
allowed_http_cidrs = ["0.0.0.0/0"]
