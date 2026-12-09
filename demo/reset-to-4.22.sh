#!/bin/bash
# Put every device in the lab fleet back on MicroShift 4.22, ready for the rollout demo
# (4.22 -> 5.0, one device at a time). Takes about 12 minutes.
#
# Runs where the flightctl CLI is installed and logged in (the lab host), with this repo checked out
# there; it calls flightctl directly, not over ssh. From the laptop:
#   rsync -a --exclude .git ~/dev/microshift-fleet-mcp/ lab-metal:/var/lib/lab/build/repo/
#   ssh -t lab-metal /var/lib/lab/build/repo/demo/reset-to-4.22.sh
#
# MicroShift can't go back from 5.0 to 4.22 with its data, so this wipes MicroShift's data first
# (release images kept), then points the fleet at microshift:v4.22. The fleet's rolloutPolicy
# applies to the reset too: devices go back one at a time.
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)

for cmd in flightctl jq; do
  command -v "$cmd" >/dev/null || { echo "$cmd not found; run this on the lab host" >&2; exit 1; }
done
flightctl get fleets >/dev/null || { echo "flightctl isn't logged in" >&2; exit 1; }

on_device() { # name  (script on stdin; the console URL limit rules out long commands)
  flightctl console "device/$1" --notty -- bash -s
}

devices=$(flightctl get devices -l fleet=lab -o json | jq -r '.items[].metadata.name')
for d in $devices; do
  # 'yes' answers microshift-cleanup-data's prompt. The cleanup disables microshift.service, and
  # on image mode that /etc change survives the image switch, so enable it again.
  on_device "$d" <<'EOF'
echo "== $(hostname -s)"
sudo systemctl stop microshift
yes 2>/dev/null | sudo microshift-cleanup-data --all --keep-images 2>&1 | tail -1
sudo rm -rf /var/lib/microshift-backups
sudo systemctl enable microshift 2>/dev/null
for i in $(sudo podman images --format '{{.Repository}}:{{.Tag}}' | grep -E 'lab.local:5000/microshift(-fc)?:'); do
  sudo podman rmi -f "$i" >/dev/null
done
df -h /var | tail -1
EOF
done

LAB_IMAGE=v4.22 bash "$repo/fleet/render.sh"
flightctl apply -f "$repo/fleet/fleet-lab.yaml"

echo "waiting for all devices to run 4.22 and be healthy..."
for i in $(seq 1 120); do
  json=$(flightctl get devices -l fleet=lab -o json)
  s=$(jq -r '[.items[] | select(.status.updated.status=="UpToDate"
    and (.status.systemInfo.customInfo["microshift-version"] // "" | startswith("4.22"))
    and .status.systemInfo.customInfo["microshift-health"]=="healthy")] | length' <<<"$json")
  n=$(jq '.items | length' <<<"$json")
  echo "$(date -u +%T) $s/$n ready"
  [ "$s" = "$n" ] && break
  [ "$i" = 120 ] && { echo "timed out" >&2; exit 1; }
  sleep 20
done

# Drop the downloaded copy of v4.22 so the 5.0 download has room (the booted OS is in ostree).
for d in $devices; do
  on_device "$d" <<'EOF'
for i in $(sudo podman images --format '{{.Repository}}:{{.Tag}}' | grep -E 'lab.local:5000/microshift(-fc)?:'); do
  sudo podman rmi -f "$i" >/dev/null
done
echo "$(hostname -s) $(df -h /var | tail -1 | awk '{print $5}') of /var used"
EOF
done
