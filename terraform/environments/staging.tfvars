environment        = "staging"
aws_region         = "ap-south-1"
instance_type      = "t3.micro"
log_retention_days = 14
# GitHub repository allowed to deploy (OIDC trust) and the image it publishes (image path must be lowercase).
github_repository = "prova116/devops-assessment"
container_image   = "ghcr.io/prova116/devops-assessment:latest"
