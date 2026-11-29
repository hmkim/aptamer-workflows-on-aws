[English](README.md) | [한국어](README.ko.md)

# HealthOmics VPC 네트워킹

선택 사항입니다. 기본 경로는 [`../README.md`](../README.ko.md)의 `RESTRICTED` 네트워킹입니다. 실행이 같은 Region의 S3와 ECR 말고 다른 곳(예: 인터넷의 공개 데이터, 다른 Region의 S3 버킷)에 접근해야 할 때만 VPC 모드를 쓰세요. 2026-11-29에 us-west-2에서 검증했습니다([검증 기록](#검증-기록) 참고).

| 파일 | 용도 |
|---|---|
| `vpc.yaml` | run 보안 그룹(HTTPS egress만, ingress 없음), VPC 모드 run용 `AWS::Omics::Configuration`, 선택형 PrivateLink interface endpoint |
| `omics-vpc-configuration.sh` | CloudFormation configuration의 CLI 대안: `create`(`ACTIVE`까지 최대 15분 대기), `status`, `wait`, `delete` |
| `connectivity-test/` | run 안에서 URL 몇 개에 접속해 보고 `connectivity.tsv`를 쓰는 작은 테스트 워크플로. 두 모드로 실행해 비교합니다 |

## `vpc.yaml` 파라미터

| 파라미터 | 기본값 | 뜻 |
|---|---|---|
| `VpcId` | 필수 | network 스택의 `VpcId` output |
| `PrivateSubnetIds` | 필수 | network 스택의 `PrivateSubnetIds` output: private, NAT 경로 있음, AZ당 하나 |
| `VpcCidr` | 필수 | network 스택의 `VpcCidr` output. endpoint 보안 그룹 범위를 정함 |
| `CreateConfiguration` | `true` | HealthOmics configuration을 CloudFormation에서 만듦. 스크립트를 쓰려면 `false` |
| `ConfigurationName` | 스택 이름 | `start-run --configuration-name`에 넘기는 configuration 이름. 최대 50자 |
| `CreateInterfaceEndpoints` | `false` | 아래에서 고른 interface endpoint 생성 |
| `EndpointWorkflows` | `true` | `com.amazonaws.<region>.workflows-omics` (workflow, run API) |
| `EndpointStorage` | `false` | `storage-omics` (sequence store data plane) |
| `EndpointControlStorage` | `false` | `control-storage-omics` (sequence/reference store control plane) |
| `EndpointAnalytics` | `false` | `analytics-omics` (variant, annotation store) |
| `EndpointTags` | `false` | `tags-omics` (태그) |
| `ProjectTag` | `aptamer-workflows` | `Project` 태그 값 |

Output: `RunSecurityGroupId`, `SubnetIds`, `ConfigurationName`, `ConfigurationArn`, `InterfaceEndpointsEnabled`, `InterfaceEndpointServices`.

보안 강화가 필요하면, 실행이 AWS 서비스만 쓸 때 run 보안 그룹의 TCP 443 egress(기본 `0.0.0.0/0`)를 VPC endpoint나 prefix list로 제한하세요.

`scripts/setup-healthomics.sh --vpc --interface-endpoints [--endpoint-services <list>]`가 endpoint 파라미터를 정하고(기본 `workflows-omics`만), 먼저 각 서비스가 그 Region에 있는지 확인합니다. 모든 Region에 다섯 개가 다 있지는 않습니다. 확인 방법:

```bash
aws ec2 describe-vpc-endpoint-services --region <REGION> \
  --query 'ServiceNames[?contains(@, `omics`)]' --output text
```

2026-11-26 기준 us-east-1, us-west-2, eu-west-1에는 다섯 개가 모두 있었고, ap-northeast-2에는 `workflows-omics`, `analytics-omics`, `tags-omics`만 있었습니다.

## 이 설계가 기대는 사실

[VPC networking](https://docs.aws.amazon.com/omics/latest/dev/workflows-vpc-networking.html), [internet access](https://docs.aws.amazon.com/omics/latest/dev/workflows-vpc-internet.html), [interface endpoints](https://docs.aws.amazon.com/omics/latest/dev/vpc-interface-endpoints.html)에서 가져온 내용입니다.

- `RESTRICTED`(기본값)는 같은 Region의 S3와 ECR만 허용합니다. `VPC` 모드는 run 트래픽을 내 subnet 안의 HealthOmics 관리 네트워크 인터페이스로 보냅니다.
- configuration 하나는 subnet 1~16개(AZ당 최대 하나, HealthOmics가 운영되는 AZ)와 같은 VPC의 보안 그룹 1~5개를 받습니다. 이름은 최대 50자입니다. 한 번 만들면 바꿀 수 없고, 계정당 기본 10개입니다.
- 계정의 첫 configuration이 `AWSServiceRoleForHealthOmics` service-linked role을 만듭니다. 배포하는 사람에게 `omics.amazonaws.com`에 대한 `iam:CreateServiceLinkedRole` 권한이 필요합니다.
- public subnet은 run에 인터넷을 주지 않습니다. `../../batch/network.yaml`이 만드는 것처럼 NAT 경로가 있는 private subnet을 쓰세요.
- interface endpoint는 VPC 안의 클라이언트가 HealthOmics API를 private하게 호출하게 해 줍니다. VPC 모드 run에는 필요하지 않습니다. endpoint마다 AZ별로 시간당 요금이 있습니다.
- HealthOmics가 만든 네트워크 인터페이스는 바꾸거나 지우지 마세요.

## VPC 모드로 실행

```bash
AWS_REGION='<AWS_REGION>' ... ../orchestrate.sh run --networking-mode VPC --configuration-name '<CONFIGURATION_NAME>'
```

`RESTRICTED` run과 같은 환경 변수를 쓰세요. network를 지우기 전에 configuration(또는 `vpc.yaml` 스택)을 먼저 지우세요.

## 연결 테스트

`connectivity-test/connectivity-test.sh`는 task 하나짜리 Nextflow 워크플로를 등록하고 실행합니다. task는 `TARGETS`의 URL(기본값: 공개 HTTPS, 공개 HTTP, 다른 Region의 S3 endpoint)마다 주소당 15초 timeout으로 접속해 보고, `connectivity.tsv`에 결과를 씁니다(서버가 어떤 HTTP 상태로든 답하면 `OK`, 아니면 `FAIL`). task는 항상 0으로 끝납니다. `python3`이 든 워크플로 이미지를 씁니다. HealthOmics 가이드의 변수(`BUCKET_NAME`, `RUN_ROLE_ARN`, `PIPELINE_IMAGE`)로 두 모드를 한 번씩 실행합니다.

```bash
cd healthomics/vpc/connectivity-test
eval "$(WORKFLOW_NAME=aptamer-connectivity-test ./connectivity-test.sh register)"   # WORKFLOW_ID 설정
export WORKFLOW_ID
RUN_NAME=connectivity-restricted ./connectivity-test.sh run
RUN_NAME=connectivity-vpc ./connectivity-test.sh run --networking-mode VPC --configuration-name '<CONFIGURATION_NAME>'
./connectivity-test.sh result <run-id>
```

실행마다 약 10분 걸립니다. `result`는 run이 `COMPLETED`이면 표를 출력합니다. 공유 네트워크와 기본 run 보안 그룹에서 기대하는 결과:

| 대상 | RESTRICTED | VPC |
|---|---|---|
| `https://ftp.ncbi.nlm.nih.gov/` | FAIL (timeout) | OK, HTTP 200 |
| `http://ftp.ncbi.nlm.nih.gov/` | FAIL (timeout) | FAIL: run 보안 그룹이 TCP 443만 허용 |
| `https://s3.us-east-1.amazonaws.com/` | FAIL (timeout) | OK, HTTP 200 |

공유 네트워크에는 IPv6 경로가 없습니다. VPC 모드에서 IPv6 주소를 먼저 시도하는 클라이언트는 IPv6 주소마다 timeout을 기다린 뒤 IPv4를 씁니다. 검증에서 `https://ftp.ncbi.nlm.nih.gov/`(IPv6 주소 2개, IPv4 주소 2개)는 15초 timeout에서 30.8초 만에 응답했습니다. 데이터를 받는 도구에는 connect timeout을 짧게 잡거나 IPv4를 우선하게 하세요.

## 검증 기록

us-west-2, 2026-11-29, 새 스택 prefix, us-west-2a와 us-west-2b의 공유 네트워크, NAT gateway 하나:

| 확인 항목 | 결과 |
|---|---|
| `setup-healthomics.sh --vpc` | network와 두 스택 생성에 13.5분. configuration이 `CREATING`에서 `ACTIVE`가 되기까지 약 9분 |
| D1을 VPC 모드로 실행 | `COMPLETED`. 정렬한 `top_candidates.tsv`의 SHA-256과 `checksums.sha256`이 동시에 시작한 `RESTRICTED` 실행(그리고 2026-11-26 Batch 결과)과 같음 |
| 실행 시간 | `RESTRICTED`: 생성부터 시작까지 1.3분, 실행 9.2분. VPC: 시작까지 9.9분, 실행 19.4분. task가 capacity를 더 오래 기다렸고(평균 269초 대 75초) task마다 약 10초 더 걸림. 새 configuration의 첫 실행은 `STARTING`에서 약 10분 머물렀고(두 configuration 모두), 그 뒤의 VPC 실행은 `RESTRICTED`처럼 1~2분 만에 시작함 |
| 연결 테스트 | 위 표와 같음 (두 번 실행) |
| 네트워크 인터페이스 | configuration이 `ACTIVE`가 될 때 인터페이스 2개(subnet마다 하나, type `lambda`, 태그 `Service=HealthOmics`, `eniType=CUSTOMER`)가 생겼고, 실행 중 4개로 늘었다가 configuration을 지우자 사라짐. run 하나가 아니라 configuration에 속함 |
| Interface endpoint | `--interface-endpoints`가 약 1분 만에 `workflows-omics`를 추가. private subnet의 EC2 인스턴스에서 `workflows-omics.<region>.amazonaws.com`이 endpoint의 사설 IP로 풀렸고 `aws omics list-workflows`가 그 주소로 응답함 |
| CLI configuration | `--configuration-by-script`가 CloudFormation configuration을 스크립트로 만든 것으로 바꿈(약 8.5분 만에 `ACTIVE`). 그 configuration으로 VPC 실행이 완료됨. `cleanup.sh`가 스크립트로 삭제함 |
| 정리 | `scripts/cleanup.sh --delete-data`가 스크립트로 만든 configuration을 지우고(약 1.5분) VPC, HealthOmics, network 스택을 모두 4분 만에 재시도 없이 지움. network를 지울 때 HealthOmics 네트워크 인터페이스는 이미 없었음. workflow, run, log stream은 [정리 가이드](../../docs/getting-started/90-cleanup.ko.md#5단계-healthomics-워크플로-삭제)대로 직접 지움 |

검증하지 않은 것: `storage-omics`, `control-storage-omics`, `analytics-omics`, `tags-omics` endpoint, 다른 Region, RaptGen 워크플로의 VPC 모드.
