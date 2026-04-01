#!/usr/bin/env bash
set -Eeuo pipefail

# =========================================================
# EC2 CloudWatch Agent Install & Memory Metrics Setup
# ---------------------------------------------------------
# Purpose:
#   Install Amazon CloudWatch Agent on Ubuntu and publish:
#   - mem_used_percent
#   - disk_used_percent
#   - swap_used_percent
#
# Notes:
#   - Run on the target EC2 instance
#   - The EC2 instance should have:
#       * an IAM role with CloudWatchAgentServerPolicy
#       or
#       * AWS credentials configured
# =========================================================

REGION="${REGION:-ap-northeast-2}"
CONFIG_PATH="/opt/aws/amazon-cloudwatch-agent/bin/config.json"

echo "[INFO] Installing dependencies..."
sudo apt update
sudo apt install -y wget curl

echo "[INFO] Downloading CloudWatch Agent..."
cd /tmp
wget -q https://amazoncloudwatch-agent.s3.amazonaws.com/ubuntu/amd64/latest/amazon-cloudwatch-agent.deb -O amazon-cloudwatch-agent.deb

echo "[INFO] Installing CloudWatch Agent package..."
sudo dpkg -i -E ./amazon-cloudwatch-agent.deb

echo "[INFO] Writing CloudWatch Agent config..."
sudo mkdir -p /opt/aws/amazon-cloudwatch-agent/bin

sudo tee "${CONFIG_PATH}" >/dev/null <<'EOF'
{
  "agent": {
    "metrics_collection_interval": 60,
    "run_as_user": "root"
  },
  "metrics": {
    "append_dimensions": {
      "InstanceId": "${aws:InstanceId}",
      "InstanceType": "${aws:InstanceType}",
      "AutoScalingGroupName": "${aws:AutoScalingGroupName}"
    },
    "aggregation_dimensions": [
      ["InstanceId"]
    ],
    "metrics_collected": {
      "mem": {
        "measurement": [
          "mem_used_percent"
        ],
        "metrics_collection_interval": 60
      },
      "disk": {
        "measurement": [
          "used_percent"
        ],
        "resources": [
          "/"
        ],
        "ignore_file_system_types": [
          "sysfs",
          "devtmpfs",
          "tmpfs",
          "overlay",
          "squashfs"
        ],
        "metrics_collection_interval": 60
      },
      "swap": {
        "measurement": [
          "swap_used_percent"
        ],
        "metrics_collection_interval": 60
      }
    }
  }
}
EOF

echo "[INFO] Starting CloudWatch Agent..."
sudo /opt/aws/amazon-cloudwatch-agent/bin/amazon-cloudwatch-agent-ctl \
  -a fetch-config \
  -m ec2 \
  -c file:${CONFIG_PATH} \
  -s

echo "[INFO] Enabling service..."
sudo systemctl enable amazon-cloudwatch-agent
sudo systemctl restart amazon-cloudwatch-agent

echo ""
echo "[DONE] CloudWatch Agent installed and started."
echo "[CHECK] Service status:"
sudo systemctl --no-pager --full status amazon-cloudwatch-agent | head -n 20

echo ""
echo "[CHECK] After 3~10 minutes, verify metric publication with:"
echo "aws cloudwatch list-metrics --namespace CWAgent --metric-name mem_used_percent --region ${REGION}"
