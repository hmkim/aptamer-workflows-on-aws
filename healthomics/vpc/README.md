[English](README.md) | [한국어](README.ko.md)

# HealthOmics VPC networking

Optional. The default path is `RESTRICTED` networking in [`../README.md`](../README.md). Use VPC mode only when runs need more than same-Region S3 and ECR, for example public data on the internet or an S3 bucket in another Region. Validated in us-west-2 on 2026-11-29 (see [Validated on](#validated-on)).

| File | Purpose |
|---|---|
| `vpc.yaml` | Run security group (HTTPS egress only, no ingress), `AWS::Omics::Configuration` for VPC-mode runs, opt-in PrivateLink interface endpoints |
| `omics-vpc-configuration.sh` | CLI alternative to the CloudFormation configuration: `create` (waits for `ACTIVE`, up to 15 minutes), `status`, `wait`, `delete` |
| `connectivity-test/` | Small test workflow that tries a few URLs from inside a run and writes `connectivity.tsv`; run it in both modes to compare |

## `vpc.yaml` parameters

| Parameter | Default | Meaning |
|---|---|---|
| `VpcId` | required | `VpcId` output of the network stack |
| `PrivateSubnetIds` | required | `PrivateSubnetIds` output of the network stack: private, NAT route, one per AZ |
| `VpcCidr` | required | `VpcCidr` output of the network stack; scopes the endpoint security group |
| `CreateConfiguration` | `true` | Create the HealthOmics configuration in CloudFormation; `false` to use the script |
| `ConfigurationName` | stack name | Configuration name passed to `start-run --configuration-name`, at most 50 characters |
| `CreateInterfaceEndpoints` | `false` | Create the interface endpoints selected below |
| `EndpointWorkflows` | `true` | `com.amazonaws.<region>.workflows-omics` (workflow and run APIs) |
| `EndpointStorage` | `false` | `storage-omics` (sequence store data plane) |
| `EndpointControlStorage` | `false` | `control-storage-omics` (sequence and reference store control plane) |
| `EndpointAnalytics` | `false` | `analytics-omics` (variant and annotation stores) |
| `EndpointTags` | `false` | `tags-omics` (tagging) |
| `ProjectTag` | `aptamer-workflows` | `Project` tag value |

Outputs: `RunSecurityGroupId`, `SubnetIds`, `ConfigurationName`, `ConfigurationArn`, `InterfaceEndpointsEnabled`, `InterfaceEndpointServices`.

For hardened use, restrict the run security group's TCP 443 egress (default `0.0.0.0/0`) to VPC endpoints or prefix lists when runs need only AWS services.

`scripts/setup-healthomics.sh --vpc --interface-endpoints [--endpoint-services <list>]` sets the endpoint parameters (default `workflows-omics` only) and first checks that each service is offered in the Region. Not every Region offers all five. Check with:

```bash
aws ec2 describe-vpc-endpoint-services --region <REGION> \
  --query 'ServiceNames[?contains(@, `omics`)]' --output text
```

On 2026-11-26 this listed all five in us-east-1, us-west-2 and eu-west-1, and only `workflows-omics`, `analytics-omics` and `tags-omics` in ap-northeast-2.

## Facts this design relies on

From [VPC networking](https://docs.aws.amazon.com/omics/latest/dev/workflows-vpc-networking.html), [internet access](https://docs.aws.amazon.com/omics/latest/dev/workflows-vpc-internet.html), and [interface endpoints](https://docs.aws.amazon.com/omics/latest/dev/vpc-interface-endpoints.html):

- `RESTRICTED` (default) allows only same-Region S3 and ECR. `VPC` mode sends run traffic through HealthOmics-managed network interfaces in your subnets.
- A configuration takes 1-16 subnets (at most one per Availability Zone, in AZs where HealthOmics operates) and 1-5 security groups from one VPC. Its name is at most 50 characters. It is immutable; 10 per account by default.
- The first configuration in an account creates the `AWSServiceRoleForHealthOmics` service-linked role. The deployer needs `iam:CreateServiceLinkedRole` for `omics.amazonaws.com`.
- Public subnets give a run no internet access. Use private subnets with a NAT route, as `../../batch/network.yaml` creates.
- Interface endpoints let clients inside the VPC call HealthOmics APIs privately. VPC-mode runs do not need them. Each endpoint has an hourly charge per AZ.
- Do not modify or delete the network interfaces that HealthOmics creates.

## Run in VPC mode

```bash
AWS_REGION='<AWS_REGION>' ... ../orchestrate.sh run --networking-mode VPC --configuration-name '<CONFIGURATION_NAME>'
```

Use the same environment variables as a `RESTRICTED` run. Delete the configuration (or the `vpc.yaml` stack) before deleting the network.

## Connectivity test

`connectivity-test/connectivity-test.sh` registers and runs a one-task Nextflow workflow. The task tries each URL in `TARGETS` (default: public HTTPS, public HTTP, and an S3 endpoint in another Region) with a 15 second timeout per address, writes `connectivity.tsv` (`OK` when a server answered with any HTTP status, `FAIL` otherwise), and always exits 0. It uses the workflow image, which has `python3`. Run it once in each mode with the variables from the HealthOmics guide (`BUCKET_NAME`, `RUN_ROLE_ARN`, `PIPELINE_IMAGE`):

```bash
cd healthomics/vpc/connectivity-test
eval "$(WORKFLOW_NAME=aptamer-connectivity-test ./connectivity-test.sh register)"   # sets WORKFLOW_ID
export WORKFLOW_ID
RUN_NAME=connectivity-restricted ./connectivity-test.sh run
RUN_NAME=connectivity-vpc ./connectivity-test.sh run --networking-mode VPC --configuration-name '<CONFIGURATION_NAME>'
./connectivity-test.sh result <run-id>
```

Each run takes about 10 minutes. `result` prints the table when the run is `COMPLETED`. Expected result with the shared network and the default run security group:

| Target | RESTRICTED | VPC |
|---|---|---|
| `https://ftp.ncbi.nlm.nih.gov/` | FAIL (timeout) | OK, HTTP 200 |
| `http://ftp.ncbi.nlm.nih.gov/` | FAIL (timeout) | FAIL: the run security group allows TCP 443 only |
| `https://s3.us-east-1.amazonaws.com/` | FAIL (timeout) | OK, HTTP 200 |

The shared network has no IPv6 route. In VPC mode a client that tries IPv6 addresses first waits for each one to time out before it uses IPv4: in validation, `https://ftp.ncbi.nlm.nih.gov/` (2 IPv6 and 2 IPv4 addresses) answered after 30.8 seconds with a 15 second timeout. Set short connect timeouts or prefer IPv4 in tools that download data.

## Validated on

us-west-2, 2026-11-29, new stack prefix, shared network in us-west-2a and us-west-2b, one NAT gateway:

| Check | Result |
|---|---|
| `setup-healthomics.sh --vpc` | Network and both stacks created in 13.5 minutes; the configuration went from `CREATING` to `ACTIVE` in about 9 minutes |
| D1 run in VPC mode | `COMPLETED`; sorted `top_candidates.tsv` SHA-256 and `checksums.sha256` identical to the `RESTRICTED` run started at the same time (and to the Batch result of 2026-11-26) |
| Run timing | `RESTRICTED`: 1.3 minutes from creation to start, 9.2 minutes running. VPC: 9.9 minutes to start, 19.4 minutes running; tasks waited longer for capacity (mean 269 s against 75 s) and each ran about 10 s longer. The first run on each new configuration stayed in `STARTING` for about 10 minutes (seen on both configurations); later VPC runs started in 1 to 2 minutes, like `RESTRICTED` runs |
| Connectivity test | As in the table above, in two rounds |
| Network interfaces | Two interfaces (one per subnet, type `lambda`, tags `Service=HealthOmics` and `eniType=CUSTOMER`) appeared when the configuration became `ACTIVE`, grew to four during runs, and were removed when the configuration was deleted. They belong to the configuration, not to one run |
| Interface endpoint | `--interface-endpoints` added `workflows-omics` in about 1 minute. From an EC2 instance in a private subnet, `workflows-omics.<region>.amazonaws.com` resolved to the endpoint's private IP addresses and `aws omics list-workflows` answered through them |
| CLI configuration | `--configuration-by-script` replaced the CloudFormation configuration with a script-created one (`ACTIVE` in about 8.5 minutes), and a VPC run on it completed; `cleanup.sh` deleted it through the script |
| Cleanup | `scripts/cleanup.sh --delete-data` deleted the script-created configuration (about 1.5 minutes), then the VPC, HealthOmics and network stacks in 4 minutes in total, with no retry: the HealthOmics network interfaces were already gone when the network was deleted. Workflows, runs and log streams were deleted by hand as in [the cleanup guide](../../docs/getting-started/90-cleanup.md#step-5-remove-healthomics-workflows) |

Not validated: the `storage-omics`, `control-storage-omics`, `analytics-omics` and `tags-omics` endpoints, other Regions, and VPC mode for the RaptGen workflow.
