#!/usr/bin/env bash
set -Eeuo pipefail

echo "[INFO] Stopping CloudWatch Agent service..."
sudo systemctl stop amazon-cloudwatch-agent 2>/dev/null || true
sudo systemctl disable amazon-cloudwatch-agent 2>/dev/null || true

echo "[INFO] Removing package..."
sudo dpkg -r amazon-cloudwatch-agent 2>/dev/null || sudo apt remove -y amazon-cloudwatch-agent 2>/dev/null || true

echo "[INFO] Removing config and log files..."
sudo rm -rf /opt/aws/amazon-cloudwatch-agent
sudo rm -rf /var/log/amazon/amazon-cloudwatch-agent
sudo rm -rf /opt/aws/amazon-cloudwatch-agent/etc
sudo rm -f /etc/systemd/system/multi-user.target.wants/amazon-cloudwatch-agent.service

echo "[INFO] Reloading systemd..."
sudo systemctl daemon-reload

echo "[DONE] Amazon CloudWatch Agent removed."

echo ""
echo "[CHECK] Verify:"
echo "  systemctl status amazon-cloudwatch-agent"
echo "  dpkg -l | grep amazon-cloudwatch-agent || true"
