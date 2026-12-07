variable "project" {
  description = "Project name, used as a prefix for resource names."
  type        = string
  default     = "devops-task"
}

variable "environment" {
  description = "Deployment environment."
  type        = string
  validation {
    condition     = contains(["staging", "production"], var.environment)
    error_message = "environment must be staging or production."
  }
}

variable "aws_region" {
  type    = string
  default = "ap-south-1"
}

variable "instance_type" {
  description = "EC2 instance type. t3.micro is Free Tier eligible."
  type        = string
  default     = "t3.micro"
}

variable "container_image" {
  description = "Initial container image to run (CI/CD deploys newer tags afterwards)."
  type        = string
}

variable "app_port" {
  description = "Public HTTP port exposed by the security group (mapped to container port 8080)."
  type        = number
  default     = 80
}

variable "allowed_http_cidrs" {
  description = "CIDR blocks allowed to reach the app over HTTP."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "log_retention_days" {
  description = "CloudWatch Logs retention for container logs."
  type        = number
  default     = 14
}

variable "github_repository" {
  description = "GitHub repository allowed to deploy, in owner/name form."
  type        = string
}

variable "root_volume_size_gb" {
  type    = number
  default = 8
}
