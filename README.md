# AWS Monitoring Weekly Report

AWS 리소스 메트릭과 ECS 로그를 수집해 주간 리포트를 생성하는 스크립트 모음입니다.

## Included Scripts

- `aws_monitoring_weekly_merged_v4.sh`: 주간 메트릭 수집 및 리포트 생성
- `get_ecs_logs.sh`: ECS 로그 수집 보조 스크립트
- `install_cloudwatch_agent_ubuntu.sh`: Ubuntu용 CloudWatch Agent 설치
- `uninstall_cloudwatch_agent_ubuntu.sh`: Ubuntu용 CloudWatch Agent 제거
- `run.ps1`: Windows에서 프로젝트 로컬 AWS 자격 증명과 도구 경로를 적용한 실행 래퍼

## Requirements

- AWS CLI
- `jq`
- Python 3
- Git Bash

## Project-local AWS Credentials

이 프로젝트는 루트의 `.aws` 폴더를 기준으로 AWS 자격 증명을 분리해서 사용할 수 있습니다.

Expected files:

```ini
.aws/credentials
.aws/config
```

Example:

```ini
[default]
aws_access_key_id = YOUR_ACCESS_KEY
aws_secret_access_key = YOUR_SECRET_KEY
```

```ini
[default]
region = ap-northeast-2
output = json
```

`.aws/`는 `.gitignore`에 포함되어 있으므로 Git에 올라가지 않습니다.

## Environment Variables

프로젝트 기본 설정은 `.env.example`에 들어 있습니다. 로컬에서 값을 바꾸려면 `.env.example`을 복사해 `.env`를 만든 뒤 필요한 값만 수정하면 됩니다.

```powershell
Copy-Item .env.example .env
```

`.env`는 Git에 포함되지 않으며, 스크립트 실행 시 자동으로 로드됩니다.

## Usage

AWS 계정 확인:

```powershell
.\run.ps1 sts get-caller-identity
```

주간 리포트 생성:

```powershell
.\run.ps1
```

실행 결과는 `output/` 아래에 생성됩니다.

## Notes

- PowerShell에서 직접 `aws`를 실행하면 전역 자격 증명을 볼 수 있으므로, 이 프로젝트에서는 `.\run.ps1` 사용을 권장합니다.
- 생성 산출물과 개인 설정 파일은 기본적으로 Git에 포함되지 않도록 설정되어 있습니다.
