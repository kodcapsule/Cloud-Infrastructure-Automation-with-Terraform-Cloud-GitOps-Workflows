# Latest Amazon Linux 2023 AMI, read from the public SSM parameter so the
# lookup is stable and always points at the current x86_64 image.
data "aws_ssm_parameter" "al2023_ami" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

resource "aws_instance" "web" {
  ami           = data.aws_ssm_parameter.al2023_ami.value
  instance_type = var.instance_type

  # Require IMDSv2 (blocks SSRF-style credential theft from instance metadata)
  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required"
  }

  root_block_device {
    encrypted   = true
    volume_type = "gp3"
  }

  tags = {
    Name = "DevOps-Web-Server-${var.environment}"
  }

  lifecycle {
    # A newer AMI being published must not replace a running instance.
    ignore_changes = [ami]
  }
}

# The resource was renamed from "web-server" to "web". This keeps Terraform
# from destroying and recreating it just because of the new address.
moved {
  from = aws_instance.web-server
  to   = aws_instance.web
}
