# Provider requirements for this module. The calling root module configures
# the aws provider (region, default tags).
terraform {
  required_version = ">= 1.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = ">= 2.8"
    }
    null = {
      source  = "hashicorp/null"
      version = ">= 3.3"
    }
  }
}
