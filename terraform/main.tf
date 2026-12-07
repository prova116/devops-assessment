module "app_server" {
  source = "./modules/app_server"

  name                = "${var.project}-${var.environment}"
  environment         = var.environment
  instance_type       = var.instance_type
  container_image     = var.container_image
  app_port            = var.app_port
  allowed_http_cidrs  = var.allowed_http_cidrs
  log_retention_days  = var.log_retention_days
  root_volume_size_gb = var.root_volume_size_gb
}

module "github_deploy_role" {
  source = "./modules/github_deploy_role"

  name              = "${var.project}-${var.environment}-gha-deploy"
  github_repository = var.github_repository
  environment       = var.environment
  instance_arn      = module.app_server.instance_arn
}
