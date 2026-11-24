#!/usr/bin/env bash
# Install lab-env on the host: script, systemd unit, and hand VM start order to the unit.
set -euo pipefail
cd "$(dirname "$0")"
sudo install -m 755 lab-env /usr/local/sbin/lab-env
sudo install -m 644 lab-env.service /etc/systemd/system/lab-env.service
# The unit starts VMs in order (registry -> FC -> devices); libvirt autostart would race it.
for vm in fc ushift-1 ushift-2 ushift-3; do
  sudo virsh dominfo "$vm" &>/dev/null && sudo virsh autostart --disable "$vm" >/dev/null || true
done
sudo systemctl daemon-reload
sudo systemctl enable lab-env.service
echo "installed; run: sudo systemctl start lab-env   (or: lab-env status)"
