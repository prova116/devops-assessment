variable "name" {
  type = string
}

variable "github_repository" {
  description = "owner/name"
  type        = string
  validation {
    condition     = can(regex("^[^/]+/[^/]+$", var.github_repository))
    error_message = "github_repository must be in owner/name form."
  }
}

variable "environment" {
  type = string
}

variable "instance_arn" {
  type = string
}
