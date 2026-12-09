#!/usr/bin/env bash
# Create MicroShift device VM ushift-<n> from the stock RHEL boot ISO + rendered kickstart.
# Usage: create-device.sh <n> [image-ref]      (run on the host as ec2-user; uses sudo)
set -euo pipefail
n=${1:?usage: create-device.sh <n> [image-ref]}
image=${2:-registry.lab.local:5000/microshift:v4.22}
name=ushift-$n fqdn=ushift-$n.lab.local
ip=192.168.122.$((20 + n)) mac=$(printf '52:54:00:1a:b0:%02x' $((0x20 + n)))
iso=/var/lib/lab/images/rhel-9.8-x86_64-boot.iso
secrets=$HOME/.config/lab
work=/var/lib/lab/build/devices; mkdir -p "$work"
export LIBVIRT_DEFAULT_URI=qemu:///system

sudo virsh dominfo "$name" &>/dev/null && { echo "$name already exists"; exit 1; }

# Fixed IP + DNS name on network 'default' (idempotent)
sudo virsh net-dumpxml default | grep -q "mac='$mac'" || \
  sudo virsh net-update default add ip-dhcp-host "<host mac='$mac' name='$name' ip='$ip'/>" --live --config
sudo virsh net-dumpxml default | grep -q "<hostname>$fqdn<" || \
  sudo virsh net-update default add dns-host "<host ip='$ip'><hostname>$fqdn</hostname></host>" --live --config
grep -q " $fqdn\$" /etc/hosts || echo "$ip $fqdn" | sudo tee -a /etc/hosts >/dev/null

# Kickstart with the secrets (kept out of git; deleted after the install)
ks=$work/$name.ks.cfg
( umask 077; "$(dirname "$0")/render-kickstart.sh" "$fqdn" "$image" \
    "$HOME/.pull-secret.json" "$secrets/fc-config.yaml" "$HOME/.ssh/id_rsa.pub" > "$ks" )

sudo virt-install --name "$name" --vcpus 2 --memory 2048 --os-variant rhel9.6 \
  --disk path=/var/lib/lab/images/$name.qcow2,size=20 \
  --network network=default,model=virtio,mac=$mac \
  --events on_reboot=restart \
  --location "$iso" --initrd-inject "$ks" \
  --extra-args "inst.ks=file:/$(basename "$ks") console=ttyS0" \
  --graphics none --noautoconsole --wait -1
rm -f "$ks"
sudo virsh autostart --disable "$name" >/dev/null   # lab-env.service owns start order
echo "$name installed: ssh redhat@$ip"
