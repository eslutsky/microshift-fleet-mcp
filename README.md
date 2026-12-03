# microshift-fleet-mcp

A lab for one question: **can an AI assistant answer fleet questions about MicroShift devices
through Flight Control and its MCP server, with sources, even when a device is offline?**
The constraint: nothing heavy runs on the 2 GB devices.

The 3 fleet questions:
1. Which devices rolled back, when, and why?
2. What is the MicroShift health, version and restore state of each device?
3. Which devices have an update downloaded but not applied?

## Lab

```
laptop (Claude Code) --ssh--> AWS c5.metal host "lab-metal"
                                ├─ flightctl-mcp (stdio, started over ssh)
                                ├─ registry.lab.local:5000   (local image registry)
                                └─ libvirt network 192.168.122.0/24
                                    ├─ fc.lab.local     .10  Flight Control 1.4.1
                                    ├─ ushift-1         .21  ┐ RHEL 9.8 image mode (bootc)
                                    ├─ ushift-2         .22  ├ MicroShift 5.0, flightctl-agent 1.4.1
                                    └─ ushift-3         .23  ┘ 2 vCPU, 2 GB RAM each
```

- **MCP:** [flightctl-mcp](https://github.com/eslutsky/flightctl-mcp), fork branch `fc-1.4-compat`,
  is the only MCP server. [`.mcp.json`](.mcp.json) starts it with `ssh -T lab-metal /usr/local/bin/flightctl-mcp-stdio`.
- **In-device questions:** run through `flightctl console`, not ssh, so they also go through Flight Control.

## Repository layout

| Path | What |
|---|---|
| [`host/`](host/README.md) | `lab-env` start/stop/status for the whole lab around an AWS stop and start |
| [`host/mcp/`](host/mcp/README.md) | installs flightctl-mcp and its stdio wrapper on the host |
| `install/` | `create-device.sh <n> [image]` creates `ushift-<n>` from the RHEL boot ISO and a rendered kickstart (secrets stay out of git) |
| `image/Containerfile.device` | **v1**: RHEL bootc 9.8, MicroShift, flightctl-agent and flightctl-greenboot |
| `image/Containerfile.broken` | **v2-broken**: v1 plus an invalid MicroShift config, so greenboot rolls the device back (lab-only: shorter greenboot wait) |
| `image/Containerfile.v2` | **v2**: v1 plus a symlink from `/usr/lib/flightctl/custom-info.d` to `/etc`, so custom-info scripts can be shipped as config |
| `image/Containerfile.v3` | **v3**: v2 with a new release marker, the target for the staged update |
| `fleet/render.sh` | generates `fleet/fleet-{lab,canary,staged}.yaml` with the custom-info scripts embedded; don't edit the YAML by hand |
| `device/custom-info.d/` | the scripts the agent runs, which report into `status.systemInfo.customInfo` |
| `evals/ask.sh` | asks one question with headless Claude Code and only the flightctl MCP tools |
| `evals/runs/<date>/` | saved answers (JSON, with turns, tokens and cost) |
| `docs/superpowers/` | design and plan for the MCP tooling |

## Fleets

| Fleet | Image | Purpose |
|---|---|---|
| `lab` | v2 | normal devices |
| `canary` | v2 | where a bad update is tried first (rollback scenario) |
| `staged` | v3 | downloads every 5 min, but holds the apply until Jan 1, so the update stays downloaded |

Move a device between fleets by changing its `fleet` label, for example with `flightctl edit device/<name>`.

## Custom-info scripts

flightctl-agent runs these about every 60 s and reports the values to Flight Control, so
the last values stay readable after a device goes offline. Each finishes in under a second
and prints at most 256 bytes. They print only `A-Za-z0-9 ._:@,/-`, because Flight Control
strips `=`, quotes and parentheses.

| Script | Example value |
|---|---|
| `microshift-health` | `healthy`, `starting:120s,<ns>/<name>`, `degraded:<ns>/<name>`, `down:service-inactive` |
| `microshift-version` | `5.0.0` |
| `greenboot-boot-counter` | `counter:none success:1` |
| `microshift-last-restore` | `restore:skipped@2026-11-30T11:34:04Z backup:2026-11-30T11:55Z` |
| `os-staged` | `downloaded:microshift-fc:v3`, `staged:<image>` or `none` |
| `greenboot-last-fallback` | `<time> from:microshift-fc:v2-broken check:40_microshift_running_check.sh err:<MicroShift error>` |

## Common tasks

On the host, from a checkout synced to `/var/lib/lab/build/repo`:

```bash
# build and push an image (v1 shown; the others build FROM v1 or v2)
sudo podman build --authfile ~/.pull-secret.json \
  -t registry.lab.local:5000/microshift-fc:v1 -f image/Containerfile.device .
sudo podman push registry.lab.local:5000/microshift-fc:v1

# change a script or a fleet, then re-render and apply
fleet/render.sh                        # LAB_IMAGE, CANARY_IMAGE, STAGED_IMAGE override the images
for f in fleet/fleet-*.yaml; do flightctl apply -f "$f"; done

# take a device offline and bring it back (Flight Control marks it Unknown about 5.5 min later)
sudo virsh domif-setlink ushift-3 vnet3 down
sudo virsh domif-setlink ushift-3 vnet3 up
```

On the laptop:

```bash
evals/ask.sh q1-online "Which devices rolled back, when, and why?"
```

`ask.sh` runs Claude from an empty temp dir, so the answer can come only from the MCP tools.
It allows all `mcp__flightctl__*` tools headless, with an instruction to stay read-only.
`run_command_on_device` is effectively root, so don't pre-approve it anywhere else.

## Findings so far

- **Rollback:** Flight Control records that a device rolled back and when, but not why.
  Offline, its update status turns `Unknown`. With `greenboot-last-fallback`, the exact
  reason (the failed check and MicroShift's error) is readable even while the device is offline.
- **Freshness:** there is no `lastSeen` field in the API, and customInfo has no per-value
  timestamp, so freshness has to come from events and conditions.
- **Filtering:** field selectors cover 11 fields, none on customInfo or lastSeen. But Flight
  Control copies every custom-info value into a device label `custominfo.flightctl.io/<script>`
  (with `:` and `@` turned into `-`), and label selectors work on those:
  `flightctl get devices -l 'custominfo.flightctl.io/microshift-health!=healthy'`.
- **A stopped MicroShift doesn't change Flight Control's device status.** With
  `microshift.service` stopped, the device stays `Online` and `UpToDate`, with no event. Only
  `status.systemd` (`inactive/dead`) and `microshift-health` (`down:service-inactive`, about 2 min
  later) show it. Greenboot checks only at boot, so there's no rollback either.
- **Events:** about half are `DeviceLabelReconciliationRequested` noise, which pushes useful
  events out of a page.
- **Prefetch:** the update policy downloads into container storage; `bootc status` shows no
  staged image until the apply. `os-staged` reads the agent's artifact list instead.
- **Footprint:** the agent idles at about 33 MiB RSS and 0.12% of a core. The re-measure with
  the scripts installed is still open.
- **Agent quirk:** flightctl-agent 1.4.1 rejected padded base64 inline content, so the scripts
  ship as plain text.

## MCP tools for MicroShift

Added to the [flightctl-mcp fork](https://github.com/eslutsky/flightctl-mcp) on branch
`microshift-tools` (installed on the host by `host/mcp/install.sh`):

| Tool | What |
|---|---|
| `microshift_fleet_health(fleet, only_unhealthy)` | MicroShift health of every device, problems first: state, raw `microshift-health`, `microshift.service` state, version, last fallback and restore, Flight Control's own status, and the source field of each value. Devices that aren't reporting are marked, with their last-known values. `only_unhealthy` filters on the server by the `microshift-health` label and adds devices that aren't reporting. |
| `microshift_upgrade_state(fleet)` | Booted vs. target OS image per device and the update phase (`up-to-date`, `pending`, `updating`, `held-by-update-policy`, `out-of-date`), with the agent's message, desired vs. applied config version, `os-staged`, MicroShift version and health, and the last greenboot fallback. |
| `set_fleet_os_image(fleet, image, apply)` | **Write.** Points a fleet at another OS image (upgrade, or move back). Preview unless `apply=true`. |
| `assign_device_to_fleet(device, fleet, apply)` | **Write.** Moves a device to another fleet by its `fleet` label (canary first). Preview unless `apply=true`. |

The write tools exist only when the server starts with `--enable-writes` (the wrapper then sets
`FLIGHTCTL_MCP_ENABLE_WRITES=1` and limits images to `registry.lab.local:5000/microshift-fc:`).
The interactive `.mcp.json` passes it; `evals/ask.sh` doesn't. Each patch starts with a JSON-patch
`test` of the value it read, so a concurrent change is rejected rather than overwritten. Don't
pre-approve the write tools: let Claude Code ask for each call.

### Upgrade and downgrade demo

- **Upgrade:** `image/Containerfile.ms422` is the device image with MicroShift **4.22.24**
  (`Containerfile.device` built with `--build-arg USHIFT_VER=4.22`, tagged `ms422-base`, plus v2's
  custom-info symlink). The canary fleet goes `ms422` → `v2` (MicroShift 5.0.0): a real
  minor-version upgrade, where MicroShift backs up its data and migrates it.
- **Downgrade:** MicroShift can't go back to an older minor version once its data was migrated.
  "Downgrade" is greenboot's automatic rollback (`v2-broken`, Tuesday), or an image change that
  keeps the MicroShift version (`v3` → `v2`).
- **Putting a device on 4.22** (setup, not part of the demo): on the device, pre-pull the 4.22
  release images, then `microshift-cleanup-data --all --keep-images`, remove
  `/var/lib/microshift-backups`, and **`systemctl enable microshift` again** (the cleanup disables
  it, and on image mode that `/etc` change survives the image switch). Then point the fleet at `ms422`.
- **Disk:** MicroShift pulls its release images at runtime (about 3 GB per version), on top of
  the OS images. ushift-3's root LV was grown from 10 to 16 GB (`lvextend -r -L +6G rhel/root`; the
  VG had 9 GB free).
