output "instance_id" {
  value = aws_instance.app.id
}

output "instance_arn" {
  value = aws_instance.app.arn
}

output "app_url" {
  value = var.app_port == 80 ? "http://${aws_eip.app.public_ip}" : "http://${aws_eip.app.public_ip}:${var.app_port}"
}

output "log_group_name" {
  value = aws_cloudwatch_log_group.app.name
}

output "admin_token_parameter" {
  value = aws_ssm_parameter.admin_token.name
}
