# --- DMS: full load + CDC from RDS Postgres to S3 Parquet ---

# Off by default: the replication instance bills hourly and can't be stopped, only deleted.
# `terraform apply -var cdc_enabled=true` brings back the instance and task (task created stopped).
# Endpoints, roles and the subnet group cost nothing and stay either way.
variable "cdc_enabled" {
  type    = bool
  default = false
}

# DMS's own Postgres login. Generated here, not the RDS master password: that one rotates
# every 7 days and DMS would keep the stale copy. Stored in local (gitignored) state.
resource "random_password" "dms" {
  length  = 32
  special = false # DMS connection strings mishandle some punctuation; 32 alphanumerics is plenty
}

# --- IAM: service roles DMS requires ---

locals {
  dms_trust = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "dms.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

# Fixed, account-wide name: DMS looks for exactly "dms-vpc-role" to manage its network interfaces.
resource "aws_iam_role" "dms_vpc" {
  name               = "dms-vpc-role"
  assume_role_policy = local.dms_trust
}

resource "aws_iam_role_policy_attachment" "dms_vpc" {
  role       = aws_iam_role.dms_vpc.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonDMSVPCManagementRole"
}

# Fixed name too: lets DMS write task logs to CloudWatch. Without logs, a failing task is a black box.
resource "aws_iam_role" "dms_cloudwatch" {
  name               = "dms-cloudwatch-logs-role"
  assume_role_policy = local.dms_trust
}

resource "aws_iam_role_policy_attachment" "dms_cloudwatch" {
  role       = aws_iam_role.dms_cloudwatch.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonDMSCloudWatchLogsRole"
}

# Write access to the lake bucket only.
resource "aws_iam_role" "dms_s3" {
  name               = "gpu-rental-platform-dms-s3"
  assume_role_policy = local.dms_trust
}

resource "aws_iam_role_policy" "dms_s3" {
  name = "lake-write"
  role = aws_iam_role.dms_s3.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["s3:PutObject", "s3:DeleteObject", "s3:PutObjectTagging"]
        Resource = "${aws_s3_bucket.lake.arn}/*"
      },
      {
        Effect   = "Allow"
        Action   = "s3:ListBucket"
        Resource = aws_s3_bucket.lake.arn
      },
    ]
  })
}

# --- Replication instance ---

resource "aws_dms_replication_subnet_group" "dms" {
  replication_subnet_group_id          = "gpu-rental-platform-dms"
  replication_subnet_group_description = "Default VPC subnets"
  subnet_ids                           = data.aws_subnets.default.ids

  depends_on = [aws_iam_role_policy_attachment.dms_vpc] # DMS needs dms-vpc-role before it can create this
}

resource "aws_dms_replication_instance" "dms" {
  count = var.cdc_enabled ? 1 : 0

  replication_instance_id    = "gpu-rental-platform-dms"
  replication_instance_class = "dms.t3.small" # dms.t3.micro is not offered in us-west-2
  engine_version             = "3.6.1"
  allocated_storage          = 20

  replication_subnet_group_id = aws_dms_replication_subnet_group.dms.id
  vpc_security_group_ids      = [aws_security_group.dms.id]
  publicly_accessible         = false # no public IP; reaches RDS inside the VPC and S3 via the gateway endpoint

  multi_az          = false
  apply_immediately = true
}

# --- Endpoints ---

resource "aws_dms_endpoint" "source" {
  endpoint_id   = "gpu-rental-platform-pg-source"
  endpoint_type = "source"
  engine_name   = "postgres"

  server_name   = aws_db_instance.pg.address
  port          = aws_db_instance.pg.port
  database_name = aws_db_instance.pg.db_name
  username      = "dms_user"
  password      = random_password.dms.result
  ssl_mode      = "require"

  postgres_settings {
    capture_ddls     = false # DDL capture needs event triggers (superuser); schema changes aren't in scope
    heartbeat_enable = false # on, DMS 3.6.1 looped: ~600 heartbeat writes/s, no changes captured. Stop the task when idle instead
  }
}

resource "aws_dms_s3_endpoint" "target" {
  endpoint_id             = "gpu-rental-platform-s3-target"
  endpoint_type           = "target"
  bucket_name             = aws_s3_bucket.lake.bucket
  bucket_folder           = "raw"
  service_access_role_arn = aws_iam_role.dms_s3.arn

  data_format              = "parquet"
  parquet_version          = "parquet-2-0"
  include_op_for_full_load = true        # full-load rows get Op = I, like CDC rows
  timestamp_column_name    = "commit_ts" # source commit time on CDC rows

  date_partition_enabled   = true # raw/<schema>/<table>/YYYY/MM/DD/ for CDC files
  date_partition_sequence  = "YYYYMMDD"
  date_partition_delimiter = "SLASH"

  depends_on = [aws_iam_role_policy.dms_s3]
}

# --- Task ---

resource "aws_dms_replication_task" "cdc" {
  count = var.cdc_enabled ? 1 : 0

  replication_task_id      = "gpu-rental-platform-cdc"
  migration_type           = "full-load-and-cdc"
  replication_instance_arn = aws_dms_replication_instance.dms[0].replication_instance_arn
  source_endpoint_arn      = aws_dms_endpoint.source.endpoint_arn
  target_endpoint_arn      = aws_dms_s3_endpoint.target.endpoint_arn
  start_replication_task   = false # start by hand, after the schema load and the dms_user grants

  table_mappings = jsonencode({
    rules = [
      {
        "rule-type"      = "selection"
        "rule-id"        = "1"
        "rule-name"      = "public-all"
        "object-locator" = { "schema-name" = "public", "table-name" = "%" }
        "rule-action"    = "include"
      },
      {
        "rule-type"      = "selection"
        "rule-id"        = "2"
        "rule-name"      = "inference-is-batch" # D2: exported by the archival job, not streamed
        "object-locator" = { "schema-name" = "public", "table-name" = "inference_event%" }
        "rule-action"    = "exclude"
      },
    ]
  })

  replication_task_settings = jsonencode({
    Logging = { EnableLogging = true }
    # The default, DROP_AND_CREATE, deletes each table's whole S3 prefix on a (re)load, CDC history included
    FullLoadSettings = { TargetTablePrepMode = "DO_NOTHING" }
  })

  depends_on = [aws_iam_role_policy_attachment.dms_cloudwatch]
}

output "dms_task_arn" {
  value = one(aws_dms_replication_task.cdc[*].replication_task_arn) # null while cdc_enabled = false
}


output "dms_password" {
  value     = random_password.dms.result # set as dms_user's password in Postgres; Secrets Manager move is deferred
  sensitive = true
}
