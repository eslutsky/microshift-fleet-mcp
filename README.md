# microshift-fleet-mcp

A lab for one question: **can an AI assistant answer fleet questions about MicroShift devices
through Flight Control and its MCP server, with sources, even when a device is offline?**
The constraint: nothing heavy runs on the 2 GB devices.

The 3 fleet questions:
1. Which devices rolled back, when, and why?
2. What is the MicroShift health, version and restore state of each device?
3. Which devices have an update downloaded but not applied?

## Lab

One Linux machine with KVM and libvirt (bare metal, or a VM with nested virtualization) runs
everything: a local image registry, the Flight Control service in a VM, and three MicroShift
device VMs. The AI client runs on a laptop and reaches the lab host over ssh.

```
laptop (Claude Code) --ssh--> lab host (ssh alias "lab-metal")
                                ├─ flightctl-mcp (stdio, started over ssh)
                                ├─ registry.lab.local:5000   (local image registry)
                                └─ libvirt network 192.168.122.0/24
                                    ├─ fc.lab.local     .10  Flight Control 1.4.1
                                    ├─ ushift-1         .21  ┐ RHEL 9.8 image mode (bootc)
                                    ├─ ushift-2         .22  ├ MicroShift 5.0, flightctl-agent 1.4.1
                                    └─ ushift-3         .23  ┘ 2 vCPU, 2 GB RAM each
```

- **ssh alias:** the examples below and the repo's [`.mcp.json`](.mcp.json) and `evals/ask.sh`
  reach the lab host as `lab-metal`. Add a `Host lab-metal` entry for your machine to `~/.ssh/config`.
- **MCP:** [flightctl-mcp](https://github.com/eslutsky/flightctl-mcp), fork branch `microshift-tools`,
  is the only MCP server. `.mcp.json` starts it with `ssh -T lab-metal /usr/local/bin/flightctl-mcp-stdio`.
- **In-device questions:** run through `flightctl console`, not ssh, so they also go through Flight Control.

### Flight Control web UI

The UI is at **https://fc.lab.local**, on the Flight Control VM (`192.168.122.10:443`). That VM is
on the libvirt network inside the lab host, so the laptop reaches it through a tunnel ([sshuttle](https://github.com/sshuttle/sshuttle)).

1. **Once:** map the name on the laptop:
   ```bash
   echo '192.168.122.10 fc.lab.local   # lab: Flight Control via sshuttle' | sudo tee -a /etc/hosts
   ```
2. **Start the tunnel** and leave it running (it asks for your local sudo password; Ctrl+C closes it):
   ```bash
   sshuttle -r lab-metal 192.168.122.0/24
   ```
3. **Open https://fc.lab.local.** Use the name, not the IP: the login redirects only work with
   `fc.lab.local`. The certificate is from Flight Control's internal CA, so the browser warns. Accept the
   warning, or import the CA: `scp lab-metal:.config/lab/fc-ca-bundle.crt .`
4. **Log in** as user `lab`. The password is in a mode-600 file on the host; show it in your own
   terminal with `ssh lab-metal cat .config/lab/fc-admin.pass`.

The tunnel puts the whole lab network on the laptop, so the devices (`.21`–`.23`) are reachable too.
During the rollout demo, **Fleets → lab** and **Devices** show the progress live.

## Repository layout

| Path | What |
|---|---|
| [`host/`](host/README.md) | `lab-env` start/stop/status: brings the whole lab (storage, libvirt, registry, Flight Control, devices) up and down with the host |
| [`host/mcp/`](host/mcp/README.md) | installs flightctl-mcp and its stdio wrapper on the host |
| `install/` | `create-device.sh <n> [image]` creates `ushift-<n>` from the RHEL boot ISO and a rendered kickstart (secrets stay out of git) |
| [`image/Containerfile`](image/Containerfile) | the device image: RHEL bootc 9.8, MicroShift, flightctl-agent and flightctl-greenboot, and a symlink from `/usr/lib/flightctl/custom-info.d` to `/etc` so custom-info scripts can be shipped as config. `--build-arg USHIFT_VER=4.22` builds `microshift:v4.22`, the default builds `microshift:v5.0`. |
| `fleet/render.sh` | generates `fleet/fleet-lab.yaml` (image, rollout policy, custom-info scripts embedded); don't edit the YAML by hand |
| `demo/demo.md` | runbook for the rollout demo: setup, prompts, expected answers, troubleshooting; architecture diagram (`demo-architecture.{html,png}`) |
| `demo/reset-to-4.22.sh` | puts every device back on MicroShift 4.22 for the rollout demo (about 12 min); runs on the lab host, calling `flightctl` directly |
| `device/custom-info.d/` | the scripts the agent runs, which report into `status.systemInfo.customInfo` |
| `evals/ask.sh` | asks one question with headless Claude Code and only the flightctl MCP tools |
| `evals/runs/<date>/` | saved answers (JSON, with turns, tokens and cost) |
| `docs/superpowers/` | design and plan for the MCP tooling |

## Fleet

One fleet, `lab`, with all three devices (`fleet=lab` label). Its OS image is named by MicroShift
version:

| Image | MicroShift |
|---|---|
| `registry.lab.local:5000/microshift:v4.22` | 4.22 |
| `registry.lab.local:5000/microshift:v5.0` | 5.0 |

The fleet has a **rollout policy**: three batches of one device, and a batch starts only after
100% of the previous batch updated successfully (30 min timeout per device). Changing the image
updates one device at a time, and a device that fails stops the rollout. Approval is automatic.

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
| `os-staged` | `downloaded:microshift:v5.0`, `staged:<image>` or `none` |
| `greenboot-last-fallback` | `<time> from:<image> check:40_microshift_running_check.sh err:<MicroShift error>` |

## Common tasks

On the lab host, from a checkout of this repo (for example synced to `/var/lib/lab/build/repo`):

```bash
# build and push the device image (USHIFT_VER picks MicroShift: 4.22 or 5.0, the default).
# The host needs a RHEL subscription (for the MicroShift repos) and an OpenShift pull secret.
sudo podman build --authfile ~/.pull-secret.json --build-arg USHIFT_VER=4.22 \
  -t registry.lab.local:5000/microshift:v4.22 -f image/Containerfile .
sudo podman push registry.lab.local:5000/microshift:v4.22

# change a script or a fleet, then re-render and apply
fleet/render.sh                        # LAB_IMAGE=v5.0 overrides the image tag (default v4.22)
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
| `microshift_upgrade_state(fleet)` | Booted vs. target OS image per device and the update phase (`up-to-date`, `pending`, `updating`, `waiting-for-rollout`, `held-by-update-policy`, `out-of-date`) and, for fleets with a rollout policy, the rollout status (which batch, devices done, last batch report), with the agent's message, desired vs. applied config version, `os-staged`, MicroShift version and health, and the last greenboot fallback. |
| `set_fleet_os_image(fleet, image, apply)` | **Write.** Points a fleet at another OS image (upgrade, or move back). Preview unless `apply=true`. |
| `assign_device_to_fleet(device, fleet, apply)` | **Write.** Moves a device to another fleet by its `fleet` label. Preview unless `apply=true`. |

The write tools exist only when the server starts with `--enable-writes` (the wrapper then sets
`FLIGHTCTL_MCP_ENABLE_WRITES=1` and limits images to `registry.lab.local:5000/microshift:`).
The interactive `.mcp.json` passes it; `evals/ask.sh` doesn't. Each patch starts with a JSON-patch
`test` of the value it read, so a concurrent change is rejected rather than overwritten. Don't
pre-approve the write tools: let Claude Code ask for each call.

### Rollout demo: MicroShift 4.22 → 5.0, one device at a time

Step-by-step runbook for presenting it, with the diagram, versions, prompts, timings and troubleshooting: [`demo/demo.md`](demo/demo.md).

![Demo architecture: Claude Code → flightctl-mcp → Flight Control → ushift-1/2/3 one at a time; devices pull the image from the lab registry](demo/demo-architecture.png)

*Source: [`demo/demo-architecture.html`](demo/demo-architecture.html). The orange path is the upgrade:
Claude asks the MCP server, which changes the fleet; Flight Control hands the new spec to one device
at a time; each device pulls the image from the registry.*

```mermaid
sequenceDiagram
  autonumber
  actor Op as Operator
  participant CC as Claude Code (laptop)
  participant MCP as flightctl-mcp (lab host)
  participant FC as Flight Control 1.4.1
  participant REG as registry.lab.local:5000
  participant D as ushift-1/2/3

  Note over REG: Release: microshift:v5.0 pushed.<br/>Flight Control doesn't watch the registry, so nothing changes yet.
  Op->>CC: Upgrade the lab fleet to microshift:v5.0
  CC->>MCP: microshift_upgrade_state, microshift_fleet_health
  MCP->>FC: GET devices, fleets
  FC-->>CC: 3 devices on 4.22.24, healthy, no rollout running
  CC->>MCP: set_fleet_os_image (preview, no apply)
  MCP-->>CC: v4.22 to v5.0, batches of 1, 1, 1 at 100% success
  CC-->>Op: Preview: one device at a time, greenboot as the safety net,<br/>no way back to 4.22 after migration. Apply?
  Op->>CC: Yes, apply it (and approves the tool call)
  CC->>MCP: set_fleet_os_image apply=true
  MCP->>FC: PATCH fleet lab: template os.image = microshift:v5.0
  loop Each batch: one device
    FC->>D: new spec, to the device selected for this batch
    D->>REG: pull microshift:v5.0
    D->>D: reboot, MicroShift backs up<br/>and migrates its data, greenboot checks
    alt healthy
      D-->>FC: UpToDate, MicroShift 5.0.0, healthy
      FC->>FC: batch done at 100%, start the next batch
    else health check fails
      D->>D: greenboot rolls back<br/>to 4.22, restores backup
      D-->>FC: update failed
      FC->>FC: rollout stops, the other devices stay on 4.22
    end
  end
  Op->>CC: How is the upgrade going? (asked every few minutes)
  CC->>MCP: microshift_upgrade_state
  MCP-->>CC: Rolling out batch N: updating / waiting-for-rollout / done per device
  CC-->>Op: Device-by-device progress, then all 3 on 5.0.0 and healthy
```

1. "What's the state of the fleet?" → all 3 devices on MicroShift 4.22.24, healthy.
2. "MicroShift 5.0 was released and pushed to our registry as
   `registry.lab.local:5000/microshift:v5.0`. Upgrade the lab fleet to it." → Claude previews
   (3 devices, one at a time, greenboot as the safety net, no way back to 4.22 after the data
   migration) and asks; the operator confirms; `set_fleet_os_image` applies.
3. "How is the upgrade going?" a few times → `microshift_upgrade_state` shows the batch in
   progress (`rollouts.lab.status`, e.g. "Rolling out batch 2"), the device updating, the devices
   `waiting-for-rollout`, and the ones done on 5.0.0 and healthy.

Flight Control doesn't watch the registry: pushing an image changes nothing until the fleet points
at it. Each device takes about 4–6 minutes (download, reboot, MicroShift backs up and migrates
its data, greenboot); the next batch starts about 15 s after the previous device reports
UpToDate.

- **Reset for another take:** `demo/reset-to-4.22.sh`, run on the lab host (it calls `flightctl` directly):
  `rsync -a --exclude .git ./ lab-metal:/var/lib/lab/build/repo/ && ssh -t lab-metal /var/lib/lab/build/repo/demo/reset-to-4.22.sh`.
  MicroShift can't go back to an older minor
  version once its data was migrated, so the script wipes MicroShift's data first
  (`microshift-cleanup-data --all --keep-images`, which also **disables `microshift.service`**;
  the script enables it again, since on image mode that `/etc` change survives the image switch).
- **Disk:** MicroShift pulls its release images at runtime (about 3 GB per version), on top of
  the OS images. Give each device a root LV of at least 16 GB (the kickstart creates 10 GB; grow it
  with `lvextend -r -L +6G rhel/root`). Remove the
  downloaded copy of the current OS image (`podman rmi`) before the demo; the booted OS is in
  ostree.
