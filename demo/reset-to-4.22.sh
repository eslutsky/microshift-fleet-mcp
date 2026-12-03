#!/bin/bash
# Put every device in the lab fleet back on MicroShift 4.22, ready for the rollout demo
# (4.22 -> 5.0, one device at a time). Run from the laptop; takes about 12 minutes.
#
# MicroShift can't go back from 5.0 to 4.22 with its data, so this wipes MicroShift's data first
# (release images kept), then points the fleet at microshift:v4.22. The fleet's rolloutPolicy
# applies to the reset too: devices go back one at a time.
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
H=${LAB_HOST:-lab-metal}

on_device() { # name script  (script on stdin; the console URL limit rules out long commands)
  ssh "$H" "flightctl console device/$1 --notty -- bash -s"
}

devices=$(ssh "$H" "flightctl get devices -l fleet=lab -o json | jq -r '.items[].metadata.name'")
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
scp -q "$repo/fleet/fleet-lab.yaml" "$H:/tmp/fleet-lab.yaml"
ssh "$H" "flightctl apply -f /tmp/fleet-lab.yaml"

echo "waiting for all devices to run 4.22 and be healthy..."
ssh "$H" 'for i in $(seq 1 120); do
  s=$(flightctl get devices -l fleet=lab -o json | jq -r "[.items[] | select(.status.updated.status==\"UpToDate\" and (.status.systemInfo.customInfo[\"microshift-version\"]|startswith(\"4.22\")) and .status.systemInfo.customInfo[\"microshift-health\"]==\"healthy\")] | length")
  n=$(flightctl get devices -l fleet=lab -o json | jq ".items|length")
  echo "$(date -u +%T) $s/$n ready"; [ "$s" = "$n" ] && exit 0; sleep 20
done; echo "timed out"; exit 1'

# Drop the downloaded copy of v4.22 so the 5.0 download has room (the booted OS is in ostree).
for d in $devices; do
  on_device "$d" <<'EOF'
for i in $(sudo podman images --format '{{.Repository}}:{{.Tag}}' | grep -E 'lab.local:5000/microshift(-fc)?:'); do
  sudo podman rmi -f "$i" >/dev/null
done
echo "$(hostname -s) $(df -h /var | tail -1 | awk '{print $5}') of /var used"
EOF
done
