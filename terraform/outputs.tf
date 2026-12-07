output "instance_id" {
  description = "Set as GitHub Environment variable EC2_INSTANCE_ID."
  value       = module.app_server.instance_id
}

output "app_url" {
  description = "Set as GitHub Environment variable APP_URL."
  value       = module.app_server.app_url
}

output "github_deploy_role_arn" {
  description = "Set as GitHub Environment variable AWS_ROLE_ARN."
  value       = module.github_deploy_role.role_arn
}

output "log_group" {
  value = module.app_server.log_group_name
}

output "admin_token_parameter" {
  description = "SSM SecureString holding ADMIN_TOKEN. Set its value out-of-band (see README)."
  value       = module.app_server.admin_token_parameter
}

output "ssm_session_command" {
  description = "Shell access without SSH."
  value       = "aws ssm start-session --target ${module.app_server.instance_id} --region ${var.aws_region}"
}
