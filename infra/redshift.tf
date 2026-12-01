# --- Redshift Serverless: dbt target, loads raw.* from the lake with COPY ---

# Three subnets by zone ID (stable across accounts, unlike zone names). Serverless needs three AZs and doesn't support every zone; usw2-az4 is left out.
data "aws_subnets" "redshift" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
  filter {
    name   = "availability-zone-id"
    values = ["usw2-az1", "usw2-az2", "usw2-az3"]
  }
}

# --- IAM: lets Redshift read the lake for COPY ---

resource "aws_iam_role" "redshift" {
  name = "gpu-rental-platform-redshift-copy"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = ["redshift.amazonaws.com", "redshift-serverless.amazonaws.com"] }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "redshift_lake_read" {
  name = "lake-read"
  role = aws_iam_role.redshift.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "s3:GetObject"
        Resource = ["${aws_s3_bucket.lake.arn}/raw/*", "${aws_s3_bucket.lake.arn}/archive/*"] # archive/: the inference archive
      },
      {
        Effect   = "Allow"
        Action   = ["s3:ListBucket", "s3:GetBucketLocation"]
        Resource = aws_s3_bucket.lake.arn
      },
    ]
  })
}

# --- Namespace (storage, databases, users) and workgroup (compute, network) ---

resource "aws_redshiftserverless_namespace" "wh" {
  namespace_name        = "gpu-rental-platform"
  db_name               = "warehouse"
  admin_username        = "admin"
  manage_admin_password = true # Redshift generates it in Secrets Manager; never in state

  iam_roles            = [aws_iam_role.redshift.arn]
  default_iam_role_arn = aws_iam_role.redshift.arn # lets COPY use IAM_ROLE default
}

resource "aws_redshiftserverless_workgroup" "wh" {
  workgroup_name = "gpu-rental-platform"
  namespace_name = aws_redshiftserverless_namespace.wh.namespace_name
  base_capacity  = 4 # RPUs; the smallest size

  subnet_ids          = data.aws_subnets.redshift.ids
  security_group_ids  = [aws_security_group.redshift.id]
  publicly_accessible = false # private; reached through the SSM jump host
}

# Hard daily cap: when compute use reaches the limit, the workgroup stops accepting queries until the next day.
resource "aws_redshiftserverless_usage_limit" "daily" {
  resource_arn  = aws_redshiftserverless_workgroup.wh.arn
  usage_type    = "serverless-compute"
  amount        = 8 # RPU-hours per day: 2 busy hours at 4 RPU
  period        = "daily"
  breach_action = "deactivate"
}

output "redshift_host" {
  value = aws_redshiftserverless_workgroup.wh.endpoint[0].address
}

output "redshift_admin_secret_arn" {
  value = aws_redshiftserverless_namespace.wh.admin_password_secret_arn
}
