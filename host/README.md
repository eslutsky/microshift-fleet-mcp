# host/: start and stop the lab around a bare-metal shutdown

The c5.metal host is stopped when not in use to save money. `lab-env` brings
the whole lab back after a boot and shuts it down cleanly before a power-off.

| File | Installed as | What |
|---|---|---|
| `lab-env` | `/usr/local/sbin/lab-env` | `start` / `stop` / `status` |
| `lab-env.service` | `/etc/systemd/system/lab-env.service` | runs `lab-env start` on boot and `lab-env stop` on shutdown |
| `install.sh` | — | installs both, enables the unit, and turns off libvirt autostart for the lab VMs |

## Order

**start:** check that `/var/lib/lab` (EBS `nvme0n1`) is mounted → libvirt sockets, network `default`, pool `lab` → `lab-registry.service` (waits for `/v2/`) → VM `fc` (waits up to 10 min for the FC API at `https://fc.lab.local:3443`) → `flightctl login` as `lab` → VMs `ushift-1..3`.

**stop:** `ushift-1..3` in parallel (ACPI shutdown, 180 s, then forced off) → `fc` → registry. Under systemd, the registry is stopped by systemd itself after this unit.

Missing VMs are skipped, so the script works before the devices exist.

## Use
```bash
bash host/install.sh            # once, from a checkout on the host
lab-env status                  # any time; re-elevates with sudo
sudo lab-env stop               # by hand, before an AWS stop (the unit also does it on shutdown)
sudo systemctl start lab-env    # by hand after boot (the unit does it on boot)
journalctl -u lab-env -b        # what happened on this boot
```

> Don't `systemctl restart lab-env` casually. A restart is a full stop (all VMs off) followed by a start.

## Settings
Override any variable at the top of `lab-env` in `/etc/sysconfig/lab-env`, for example `DEVICE_VMS="ushift-1 ushift-2"` or `STOP_TIMEOUT=300`.

## After an AWS stop/start
- The **public IP changes** unless the instance has an Elastic IP. `lab-env status` prints the current one; update your `ssh` target.
- Everything under `/var/lib/lab` and the VM disks are on EBS and survive.
- The FC VM's RHEL content comes from the host's entitlement cert, copied in at build time. If it has rotated, copy it in again.
