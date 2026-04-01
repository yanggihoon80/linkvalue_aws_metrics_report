$ErrorActionPreference = "Stop"

$projectRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$credentialsFile = Join-Path $projectRoot ".aws\credentials"
$configFile = Join-Path $projectRoot ".aws\config"
$jqDir = Join-Path $projectRoot ".tools\jq"
$awsDir = "C:\Program Files\Amazon\AWSCLIV2"
$pythonDir = "C:\Users\lenovo\AppData\Local\Programs\Python\Python311"
$pythonScriptsDir = "C:\Users\lenovo\AppData\Local\Programs\Python\Python311\Scripts"
$awsExe = "C:\Program Files\Amazon\AWSCLIV2\aws.exe"
$bashExe = "C:\Program Files\Git\bin\bash.exe"
$scriptPath = Join-Path $projectRoot "aws_monitoring_weekly_merged_v4.sh"

if (Test-Path $credentialsFile) {
  $env:AWS_SHARED_CREDENTIALS_FILE = $credentialsFile
}

if (Test-Path $configFile) {
  $env:AWS_CONFIG_FILE = $configFile
}

$extraPaths = @($jqDir, $awsDir, $pythonDir, $pythonScriptsDir) |
  Where-Object { Test-Path $_ }

if ($extraPaths.Count -gt 0) {
  $env:PATH = ($extraPaths -join ";") + ";" + $env:PATH
}

Write-Host "AWS_SHARED_CREDENTIALS_FILE=$env:AWS_SHARED_CREDENTIALS_FILE"
Write-Host "AWS_CONFIG_FILE=$env:AWS_CONFIG_FILE"

if ($args.Count -gt 0) {
  & $awsExe @args
} else {
  & $bashExe $scriptPath
}
