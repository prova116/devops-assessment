variable "name" {
  description = "Name prefix, e.g. devops-task-staging."
  type        = string
}

variable "environment" {
  type = string
}

variable "instance_type" {
  type = string
}

variable "container_image" {
  type = string
}

variable "app_port" {
  type = number
}

variable "allowed_http_cidrs" {
  type = list(string)
}

variable "log_retention_days" {
  type = number
  validation {
    condition     = contains([1, 3, 5, 7, 14, 30, 60, 90, 120, 150, 180, 365], var.log_retention_days)
    error_message = "log_retention_days must be a CloudWatch-supported value."
  }
}

variable "root_volume_size_gb" {
  type = number
}
