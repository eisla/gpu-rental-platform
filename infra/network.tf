# --- Existing network (read-only lookups) ---

data "aws_vpc" "default" {
  default = true
}

data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
}

# --- S3 gateway endpoint: private route from the VPC to S3, no charge ---

resource "aws_vpc_endpoint" "s3" {
  vpc_id            = data.aws_vpc.default.id
  service_name      = "com.amazonaws.us-west-2.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [data.aws_vpc.default.main_route_table_id]
}

# --- Security groups (no inline rules; Terraform strips the default allow-all egress) ---

# create_before_destroy + name_prefix: a changed description replaces the group, so the new one
# is created and attached first and the old one deleted last (names must be unique per VPC).
resource "aws_security_group" "rds" {
  name_prefix = "gpu-rental-platform-rds-"
  description = "Postgres: replication from DMS, access via the SSM jump host"
  vpc_id      = data.aws_vpc.default.id

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_security_group" "dms" {
  name        = "gpu-rental-platform-dms"
  description = "DMS replication instance: no ingress, egress to RDS and S3 only"
  vpc_id      = data.aws_vpc.default.id
}

resource "aws_security_group" "redshift" {
  name_prefix = "gpu-rental-platform-redshift-"
  description = "Redshift Serverless: access via the SSM jump host"
  vpc_id      = data.aws_vpc.default.id

  lifecycle {
    create_before_destroy = true
  }
}

# -- RDS ---

resource "aws_vpc_security_group_ingress_rule" "rds_from_dms" {
  security_group_id            = aws_security_group.rds.id
  description                  = "Postgres from DMS (logical replication)"
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
  referenced_security_group_id = aws_security_group.dms.id
}

# --- DMS (egress only) ---

resource "aws_vpc_security_group_egress_rule" "dms_to_rds" {
  security_group_id            = aws_security_group.dms.id
  description                  = "Postgres to RDS"
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
  referenced_security_group_id = aws_security_group.rds.id
}

resource "aws_vpc_security_group_egress_rule" "dms_to_s3" {
  security_group_id = aws_security_group.dms.id
  description       = "HTTPS to S3 via the gateway endpoint"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  prefix_list_id    = aws_vpc_endpoint.s3.prefix_list_id
}

# --- Outputs ---

output "subnet_ids" {
  value = data.aws_subnets.default.ids
}

output "sg_rds_id" {
  value = aws_security_group.rds.id
}

output "sg_dms_id" {
  value = aws_security_group.dms.id
}

output "sg_redshift_id" {
  value = aws_security_group.redshift.id
}
