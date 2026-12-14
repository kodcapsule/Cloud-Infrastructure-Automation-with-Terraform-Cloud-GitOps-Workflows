variable "instance_type" {
  description = "The type of instance to create"
  type        = string
  default     = "t3.micro"

  validation {
    condition     = can(regex("^t3\\.(nano|micro|small)$", var.instance_type))
    error_message = "Use t3.nano, t3.micro or t3.small for this demo."
  }
}

variable "environment" {
  description = "The environment for the instance (used in tags)"
  type        = string
  default     = "dev"

  validation {
    condition     = contains(["dev", "staging", "prod"], var.environment)
    error_message = "environment must be one of: dev, staging, prod."
  }
}

variable "aws_region" {
  description = "AWS region to deploy resources"
  type        = string
  default     = "us-east-1"
}
