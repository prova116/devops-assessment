# Single EC2 host running the app container, in the default VPC.
# Access is via SSM Session Manager / Run Command: there is no SSH key and no port 22.

data "aws_region" "current" {}

data "aws_vpc" "default" {
  default = true
}

data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
  filter {
    name   = "default-for-az"
    values = ["true"]
  }
}

locals {
  # Graviton (t4g, m7g, ...) instances need the arm64 AMI; the image is multi-arch.
  arch = can(regex("^[a-z]+[0-9]+[a-z]*g[a-z]*\\.", var.instance_type)) ? "arm64" : "x86_64"
}

# Always the latest patched Amazon Linux 2023 (SSM agent preinstalled).
data "aws_ssm_parameter" "al2023" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-${local.arch}"
}

# ------------------------------------------------------------------ logging
resource "aws_cloudwatch_log_group" "app" {
  name              = "/${var.name}/app"
  retention_in_days = var.log_retention_days
}

# --------------------------------------------------------------- app secret
# The real value is set out-of-band (aws ssm put-parameter --overwrite) so it never
# lives in git or tfvars; Terraform only owns the parameter's existence.
resource "aws_ssm_parameter" "admin_token" {
  name        = "/${var.name}/admin-token"
  description = "ADMIN_TOKEN for the app (guards /admin/simulate-error)."
  type        = "SecureString"
  value       = "unset"
  lifecycle {
    ignore_changes = [value]
  }
}

# ------------------------------------------------------------ security group
resource "aws_security_group" "app" {
  name        = "${var.name}-app"
  description = "HTTP to the app only. No SSH: administration via SSM."
  vpc_id      = data.aws_vpc.default.id
}

resource "aws_vpc_security_group_ingress_rule" "http" {
  for_each          = toset(var.allowed_http_cidrs)
  security_group_id = aws_security_group.app.id
  description       = "App HTTP"
  ip_protocol       = "tcp"
  from_port         = var.app_port
  to_port           = var.app_port
  cidr_ipv4         = each.value
}

# Egress is needed for: pulling images from GHCR, SSM/CloudWatch API endpoints,
# OS updates. Restricting by FQDN needs a proxy or VPC endpoints (see README).
resource "aws_vpc_security_group_egress_rule" "https" {
  security_group_id = aws_security_group.app.id
  description       = "HTTPS out (registry, AWS APIs)"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_vpc_security_group_egress_rule" "http" {
  security_group_id = aws_security_group.app.id
  description       = "HTTP out (dnf mirrors)"
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
  cidr_ipv4         = "0.0.0.0/0"
}

# ------------------------------------------------------------- IAM (instance)
data "aws_iam_policy_document" "ec2_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "instance" {
  name               = "${var.name}-instance"
  assume_role_policy = data.aws_iam_policy_document.ec2_assume.json
}

# Required for SSM Run Command / Session Manager (replaces SSH).
resource "aws_iam_role_policy_attachment" "ssm_core" {
  role       = aws_iam_role.instance.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

data "aws_iam_policy_document" "instance" {
  statement {
    sid       = "WriteContainerLogs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents", "logs:DescribeLogStreams"]
    resources = ["${aws_cloudwatch_log_group.app.arn}:*"]
  }
  statement {
    sid       = "ReadAppSecret"
    actions   = ["ssm:GetParameter"]
    resources = [aws_ssm_parameter.admin_token.arn]
  }
}

resource "aws_iam_role_policy" "instance" {
  name   = "app-runtime"
  role   = aws_iam_role.instance.id
  policy = data.aws_iam_policy_document.instance.json
}

resource "aws_iam_instance_profile" "instance" {
  name = "${var.name}-instance"
  role = aws_iam_role.instance.name
}

# --------------------------------------------------------------------- EC2
resource "aws_instance" "app" {
  ami                    = data.aws_ssm_parameter.al2023.value
  instance_type          = var.instance_type
  subnet_id              = data.aws_subnets.default.ids[0]
  vpc_security_group_ids = [aws_security_group.app.id]
  iam_instance_profile   = aws_iam_instance_profile.instance.name

  user_data = templatefile("${path.module}/user_data.sh.tftpl", {
    aws_region        = data.aws_region.current.region
    environment       = var.environment
    log_group         = aws_cloudwatch_log_group.app.name
    admin_token_param = aws_ssm_parameter.admin_token.name
    host_port         = var.app_port
    container_image   = var.container_image
    deploy_script     = file("${path.module}/files/deploy.sh")
  })
  user_data_replace_on_change = true

  metadata_options {
    http_tokens                 = "required" # IMDSv2 only (SSRF hardening)
    http_put_response_hop_limit = 1          # containers cannot reach instance credentials
    http_endpoint               = "enabled"
  }

  root_block_device {
    volume_type = "gp3"
    volume_size = var.root_volume_size_gb
    encrypted   = true
  }

  monitoring = false # detailed monitoring costs extra; app metrics come from Prometheus

  tags = { Name = var.name }

  lifecycle {
    # New AMIs are published often; replace the host deliberately, not on every plan.
    ignore_changes = [ami]
  }
}

# Stable public address for smoke tests / DNS.
resource "aws_eip" "app" {
  instance = aws_instance.app.id
  domain   = "vpc"
  tags     = { Name = var.name }
}
