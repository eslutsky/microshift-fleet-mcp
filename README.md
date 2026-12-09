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

```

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


