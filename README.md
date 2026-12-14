# Deploying AWS EC2 with HCP Terraform (GitOps workflow, no stored AWS keys)

A step-by-step guide to provisioning AWS resources with **HCP Terraform** (formerly Terraform Cloud). You will connect a GitHub repository to a workspace, give the workspace keyless access to AWS through OpenID Connect (OIDC), and let pull requests and merges drive plans and applies.

> **Naming note:** HashiCorp renamed *Terraform Cloud* to *HCP Terraform*. Both names appear in older articles and in some URLs (`app.terraform.io`).

---

## Table of Contents

- [Overview](#overview)
- [How it works](#how-it-works)
- [Prerequisites](#prerequisites)
- [Project structure](#project-structure)
- [Getting started](#getting-started)
  - [1. Set up HCP Terraform](#1-set-up-hcp-terraform)
  - [2. Configure dynamic AWS credentials (OIDC)](#2-configure-dynamic-aws-credentials-oidc)
  - [3. Review the Terraform configuration](#3-review-the-terraform-configuration)
  - [4. Point the config at your workspace](#4-point-the-config-at-your-workspace)
  - [5. The GitOps loop: pull request, plan, merge, apply](#5-the-gitops-loop-pull-request-plan-merge-apply)
- [Configuration reference](#configuration-reference)
- [Outputs](#outputs)
- [Cost and cleanup](#cost-and-cleanup)
- [Troubleshooting](#troubleshooting)
- [Next steps](#next-steps)
- [Contributing](#contributing)
- [License](#license)

---

## Overview

Instead of running `terraform apply` on a laptop, HCP Terraform stores the state, runs plans and applies remotely, and reacts to Git events.

**What you will learn**
- Creating an HCP Terraform organization, project and VCS-driven workspace
- Authenticating to AWS with short-lived OIDC credentials instead of access keys
- Reviewing speculative plans on pull requests and applying on merge
- Writing a small, hardened EC2 configuration (IMDSv2, encrypted root volume, validated variables)

---

## How it works

```
Pull request  ->  HCP Terraform speculative plan (read-only, shown on the PR)
Merge to main ->  HCP Terraform run  ->  confirm & apply  ->  AWS
                         |
                         +-- exchanges a signed OIDC token for temporary
                             credentials by assuming an IAM role
```

---

## Prerequisites

| Requirement | Details |
|---|---|
| **AWS account** | Permission to create an IAM OIDC provider, an IAM role and an EC2 instance |
| **HCP Terraform account** | Sign up at [app.terraform.io](https://app.terraform.io). Check the current [pricing and plan limits](https://www.hashicorp.com/products/terraform/pricing) before you start |
| **GitHub account** | This repository forked or copied to your account |
| **Terraform CLI** | 1.10 or later, only for local `fmt`/`validate` ([install guide](https://developer.hashicorp.com/terraform/install)) |

No AWS access keys are needed.

---

## Project structure

```
.
├── main.tf                    # EC2 instance and AMI lookup
├── variables.tf               # Inputs, with validation
├── outputs.tf                 # Instance ID and public IP
├── provider.tf                # Terraform/provider versions, AWS provider, default tags
├── backend.tf                 # HCP Terraform (cloud) block: edit for your org/workspace
├── terraform.tfvars.example   # Example values (real tfvars are git-ignored)
├── .github/workflows/         # Static checks: fmt, validate, Checkov
├── LICENSE
└── README.md
```

---

## Getting started

### 1. Set up HCP Terraform

1. Sign in at [app.terraform.io](https://app.terraform.io) and create an **organization** (or use an existing one).
2. Choose or create a **project** to hold the workspace.
3. Click **New workspace** and choose **Version Control Workflow**.
4. Connect GitHub and select your copy of this repository.
5. Name the workspace (for example `aws-ec2-dev`) and create it.
6. Under **Settings → General**, leave **Auto-apply** off for now, so every apply needs a manual confirmation.

---

### 2. Configure dynamic AWS credentials (OIDC)

HCP Terraform signs a short-lived identity token for every run. AWS trusts that token and returns temporary credentials for an IAM role. There are no long-lived keys to store or rotate.

#### Step A: Create an IAM OIDC identity provider

In **AWS Console → IAM → Identity providers → Add provider**:

| Field | Value |
|---|---|
| Provider type | OpenID Connect |
| Provider URL | `https://app.terraform.io` |
| Audience | `aws.workload.identity` |

#### Step B: Create an IAM role HCP Terraform can assume

Use this trust policy and replace the placeholders:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": {
        "Federated": "arn:aws:iam::<AWS_ACCOUNT_ID>:oidc-provider/app.terraform.io"
      },
      "Action": "sts:AssumeRoleWithWebIdentity",
      "Condition": {
        "StringEquals": {
          "app.terraform.io:aud": "aws.workload.identity"
        },
        "StringLike": {
          "app.terraform.io:sub": "organization:<TFC_ORG>:project:<TFC_PROJECT>:workspace:<TFC_WORKSPACE>:run_phase:*"
        }
      }
    }
  ]
}
```

The `sub` condition is what scopes the role to **one** organization, project and workspace. Avoid wildcards for the project or workspace in anything beyond a throwaway lab.

Attach a least-privilege permissions policy rather than `AmazonEC2FullAccess`. A starting point for this repository:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": [
        "ec2:RunInstances",
        "ec2:TerminateInstances",
        "ec2:CreateTags",
        "ec2:DeleteTags",
        "ec2:ModifyInstanceAttribute",
        "ec2:ModifyInstanceMetadataOptions",
        "ec2:StartInstances",
        "ec2:StopInstances",
        "ec2:Describe*",
        "ssm:GetParameter"
      ],
      "Resource": "*"
    }
  ]
}
```

Tighten the `Resource` entries and add conditions as you learn which calls your plan actually makes.

#### Step C: Add variables to the workspace

In **Workspace → Variables**, add these as **Environment variables**:

| Variable | Value |
|---|---|
| `TFC_AWS_PROVIDER_AUTH` | `true` |
| `TFC_AWS_RUN_ROLE_ARN` | `arn:aws:iam::<account-id>:role/<role-name>` |

`TFC_AWS_WORKLOAD_IDENTITY_AUDIENCE` defaults to `aws.workload.identity`, so you only need it if you chose a different audience.

**Better: separate plan and apply roles.** Create a read-only role for plans and a second role with write access for applies, and set `TFC_AWS_PLAN_ROLE_ARN` and `TFC_AWS_APPLY_ROLE_ARN` instead of `TFC_AWS_RUN_ROLE_ARN`. A pull request plan then cannot change anything, even if the code is malicious.

---

### 3. Review the Terraform configuration

The configuration is in the repository root. The key points:

- **AMI lookup** (`main.tf`): reads the public SSM parameter for the latest Amazon Linux 2023 x86_64 image. `lifecycle { ignore_changes = [ami] }` stops a newly published AMI from replacing a running instance.
- **Hardening:** IMDSv2 is required (`http_tokens = "required"`) and the root volume is encrypted.
- **Variables** (`variables.tf`): `instance_type` and `environment` are validated.
- **Provider** (`provider.tf`): `required_version >= 1.10.0`, AWS provider `~> 5.0`, and `default_tags` applied to every resource.
- **State:** managed by HCP Terraform, so there is no state file in the repository.

Commit `.terraform.lock.hcl` after your first `terraform init` so everyone uses the same provider builds.

---

### 4. Point the config at your workspace

Edit `backend.tf` with your own values:

```hcl
terraform {
  cloud {
    organization = "your-org-name"

    workspaces {
      name = "aws-ec2-dev"
    }
  }
}
```

Set your variable values as **workspace variables** (type: Terraform variable) in HCP Terraform. The repository ignores `*.tfvars` on purpose so values are not committed. See `terraform.tfvars.example` for the names.

To run `fmt` and `validate` locally without touching the workspace:

```bash
terraform fmt -check
terraform init -backend=false
terraform validate
```

---

### 5. The GitOps loop: pull request, plan, merge, apply

1. Create a branch and change something, for example `instance_type`.
2. Open a pull request. HCP Terraform starts a **speculative plan** and reports the result on the PR. A speculative plan cannot be applied.
3. Review the plan together with the code change. The GitHub Actions checks (`fmt`, `validate`, Checkov) run alongside it.
4. Merge into `main`. HCP Terraform starts a real run.
5. Open the workspace **Runs** tab, review the plan and click **Confirm & Apply**.
6. Read the `instance_id` and `public_ip` outputs from the workspace, then confirm in **AWS Console → EC2**.

Recommended repository settings: protect `main`, require pull request review, and require the CI checks to pass before merging.

---

## Configuration reference

| Variable | Type | Default | Description |
|---|---|---|---|
| `aws_region` | `string` | `us-east-1` | AWS region to deploy into |
| `instance_type` | `string` | `t3.micro` | EC2 instance type (validated: `t3.nano`, `t3.micro`, `t3.small`) |
| `environment` | `string` | `dev` | Environment name, used in tags (`dev`, `staging` or `prod`) |

The AMI is looked up automatically, so no AMI ID variable is needed and the same code works in any region.

---

## Outputs

| Output | Description |
|---|---|
| `instance_id` | AWS-assigned ID of the EC2 instance (for example `i-0abcd1234ef567890`) |
| `public_ip` | Public IPv4 address assigned to the instance |

---

## Cost and cleanup

A `t3.micro` instance is not free outside the AWS free tier, and HCP Terraform plan limits and pricing change over time, so check both before leaving anything running.

To destroy everything: in the workspace go to **Settings → Destruction and Deletion → Queue destroy plan**, review, and confirm. Afterwards you can delete the workspace, the IAM role and the OIDC provider if you no longer need them.

---

## Troubleshooting

**`No valid credential sources found` or `Error: Retrieving AWS account details`**
Check that `TFC_AWS_PROVIDER_AUTH` and `TFC_AWS_RUN_ROLE_ARN` are set as **Environment variables** (not Terraform variables) on this workspace.

**`AccessDenied` / `Not authorized to perform sts:AssumeRoleWithWebIdentity`**
The trust policy does not match the token. Check that the `sub` value uses your exact organization, project and workspace names, and that the audience in the trust policy matches `aws.workload.identity` (or your custom audience).

**`UnauthorizedOperation` during plan or apply**
The role works but lacks a permission. The error names the missing action; add it to the role's policy.

**`terraform init` fails with workspace not found**
Check `organization` and `workspaces.name` in the `cloud {}` block in **`backend.tf`**, and run `terraform login` for local runs.

**Run not triggered after a push or pull request**
Check **Workspace Settings → Version Control**: the repository, branch and any working directory or trigger path filters.

---

## Next steps

- Add a second workspace (for example `aws-ec2-prod`) that reuses this code with different variables, using a shared **variable set** for common values
- Add policy as code (Sentinel or OPA) to block oversized instances or untagged resources
- Turn on **health assessments** for drift detection and add run notifications (Slack or email)
- Manage the workspace itself with the `tfe` Terraform provider so the setup is reproducible

---

## Contributing

1. Fork this repository
2. Create a branch: `git checkout -b feature/my-improvement`
3. Commit your changes: `git commit -m 'feat: add my improvement'`
4. Push the branch and open a pull request

Please keep examples beginner-friendly and run `terraform fmt` and `terraform validate` first.

---

## License

This project is licensed under the [MIT License](LICENSE).
