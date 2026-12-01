# --- SSM jump host: private access to RDS and Redshift, no inbound ports ---

# Latest Amazon Linux 2023 for arm64 (SSM agent preinstalled), from AWS's public parameter.
data "aws_ssm_parameter" "al2023_arm64" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-arm64"
}

# --- IAM: lets the SSM agent register the instance with Systems Manager ---

resource "aws_iam_role" "bastion" {
  name = "gpu-rental-platform-bastion"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "bastion_ssm" {
  role       = aws_iam_role.bastion.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "bastion" {
  name = "gpu-rental-platform-bastion"
  role = aws_iam_role.bastion.name
}

# --- Security group: no ingress at all ---

resource "aws_security_group" "bastion" {
  name        = "gpu-rental-platform-bastion"
  description = "SSM jump host: no ingress; egress to SSM, RDS and Redshift"
  vpc_id      = data.aws_vpc.default.id
}

resource "aws_vpc_security_group_egress_rule" "bastion_to_ssm" {
  security_group_id = aws_security_group.bastion.id
  description       = "HTTPS to the SSM service (outbound-only control channel)"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_vpc_security_group_egress_rule" "bastion_to_rds" {
  security_group_id            = aws_security_group.bastion.id
  description                  = "Postgres to RDS"
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
  referenced_security_group_id = aws_security_group.rds.id
}

resource "aws_vpc_security_group_egress_rule" "bastion_to_redshift" {
  security_group_id            = aws_security_group.bastion.id
  description                  = "Redshift to the workgroup"
  ip_protocol                  = "tcp"
  from_port                    = 5439
  to_port                      = 5439
  referenced_security_group_id = aws_security_group.redshift.id
}

resource "aws_vpc_security_group_ingress_rule" "rds_from_bastion" {
  security_group_id            = aws_security_group.rds.id
  description                  = "Postgres from the SSM jump host"
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
  referenced_security_group_id = aws_security_group.bastion.id
}

resource "aws_vpc_security_group_ingress_rule" "redshift_from_bastion" {
  security_group_id            = aws_security_group.redshift.id
  description                  = "Redshift from the SSM jump host"
  ip_protocol                  = "tcp"
  from_port                    = 5439
  to_port                      = 5439
  referenced_security_group_id = aws_security_group.bastion.id
}

# --- Instance ---

resource "aws_instance" "bastion" {
  ami                         = data.aws_ssm_parameter.al2023_arm64.insecure_value
  instance_type               = "t4g.nano"
  subnet_id                   = sort(data.aws_subnets.redshift.ids)[0] # sorted: a stable pick from an unordered list
  vpc_security_group_ids      = [aws_security_group.bastion.id]
  iam_instance_profile        = aws_iam_instance_profile.bastion.name
  associate_public_ip_address = true # outbound path to SSM via the internet gateway; nothing can connect in

  metadata_options {
    http_tokens = "required" # IMDSv2 only
  }

  root_block_device {
    encrypted = true
  }

  tags = {
    Name = "gpu-rental-platform-bastion"
  }

  lifecycle {
    ignore_changes = [ami] # the parameter moves to each new AMI; don't replace the host every time
  }
}

output "bastion_id" {
  value = aws_instance.bastion.id
}
