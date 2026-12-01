# --- RDS Postgres 17: CDC source for DMS ---

resource "aws_db_subnet_group" "rds" {
  name       = "gpu-rental-platform-rds"
  subnet_ids = data.aws_subnets.default.ids
}

resource "aws_db_parameter_group" "pg17" {
  name   = "gpu-rental-platform-pg17"
  family = "postgres17"

  parameter {
    name         = "rds.logical_replication"
    value        = "1"
    apply_method = "pending-reboot" # static parameter; active from first boot
  }

  parameter {
    name  = "max_slot_wal_keep_size"
    value = "4096" # MB. A replication slot nobody reads is dropped at this size instead of filling the disk; DMS then needs a reload
  }
}

resource "aws_db_instance" "pg" {
  identifier     = "gpu-rental-platform-pg"
  engine         = "postgres"
  engine_version = "17"
  instance_class = "db.t4g.micro"

  allocated_storage     = 20
  max_allocated_storage = 50 # storage autoscaling: a WAL spike grows the disk instead of stopping the database
  storage_type          = "gp3"
  storage_encrypted     = true

  db_name                     = "gpu_rental"
  username                    = "postgres"
  manage_master_user_password = true # RDS generates and rotates it in Secrets Manager; never in state

  db_subnet_group_name   = aws_db_subnet_group.rds.name
  parameter_group_name   = aws_db_parameter_group.pg17.name
  vpc_security_group_ids = [aws_security_group.rds.id]
  publicly_accessible    = false # private; reached through the SSM jump host

  multi_az            = false
  apply_immediately   = true # prototype: don't wait for the maintenance window
  skip_final_snapshot = true # prototype: destroy without a snapshot
  deletion_protection = false
}

output "rds_address" {
  value = aws_db_instance.pg.address
}

output "rds_secret_arn" {
  value = aws_db_instance.pg.master_user_secret[0].secret_arn
}
