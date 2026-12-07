terraform {
  required_version = ">= 1.10.0" # needed for native S3 state locking (use_lockfile)

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  # Partial backend config: bucket/key/region come from environments/<env>.s3.tfbackend
  # so staging and production use the same code but separate state files.
  #   terraform init -backend-config=environments/staging.s3.tfbackend
  backend "s3" {
    encrypt      = true
    use_lockfile = true # S3-native lock file (replaces the deprecated DynamoDB lock table)
  }
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project     = var.project
      Environment = var.environment
      ManagedBy   = "terraform"
    }
  }
}
