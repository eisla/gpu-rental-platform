terraform {
  required_version = ">= 1.9"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
  }
}

provider "aws" {
  region = "us-west-2"

  default_tags {
    tags = {
      project = "gpu-rental-platform"
    }
  }
}

resource "aws_s3_bucket" "lake" {
  bucket_prefix = "gpu-rental-platform-lake-" # AWS to append unique suffix
  force_destroy = true                        # prototype: destroy deletes the lake, the only replay source
}

resource "aws_s3_bucket_public_access_block" "lake" {
  bucket = aws_s3_bucket.lake.id

  block_public_acls       = true
  ignore_public_acls      = true
  block_public_policy     = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "lake" {
  bucket = aws_s3_bucket.lake.id

  versioning_configuration {
    status = "Enabled"
  }
}

output "lake_bucket" {
  value = aws_s3_bucket.lake.bucket
}
