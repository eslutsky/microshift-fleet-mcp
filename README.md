# microshift-fleet-mcp

A MicroShift-aware MCP server on top of the Flight Control API, which answers fleet-wide questions
Live details from a single device come through the Flight Control console.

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

## Update the fleet with Claude

Claude changes the fleet's OS image through the MCP tool `set_fleet_os_image`. Flight Control
then rolls it out by the fleet's rollout policy, one device at a time.

**Before you start**
- Push the new image to the registry. Flight Control doesn't watch the registry, so nothing
  changes until the fleet points at the new tag.
- Run Claude Code from a checkout of this repo, so it picks up [`.mcp.json`](.mcp.json). That file
  starts the server with `--enable-writes`; without it the server only has read tools.
- The server accepts only images under `registry.lab.local:5000/microshift:`.
- Don't pre-approve `set_fleet_os_image` in your Claude Code permissions. The permission prompt
  is your last check before the fleet changes.

**Steps**

1. Check the starting point:
   > What's the state of the lab fleet? Which MicroShift version are the devices running, and are they healthy?

   Claude calls `microshift_fleet_health` and `microshift_upgrade_state`.

2. Ask for the update:
   > Upgrade the lab fleet to registry.lab.local:5000/microshift:v5.0.

   Claude calls `set_fleet_os_image` without `apply`, which is only a preview: current and new
   image, the devices affected, and the rollout batches. It then asks you to confirm. Nothing has
   changed yet.

3. Confirm:
   > Yes, apply it.

   Claude Code shows a permission prompt for `set_fleet_os_image` with `apply: true`. Approve it.
   The fleet now targets the new image, and Flight Control starts the first batch. The tool refuses
   the change if the fleet's image changed after the preview.

4. Follow the rollout, every few minutes:
   > How is the upgrade going?

   Claude calls `microshift_upgrade_state` and reports device by device: which batch is running,
   which device is updating, which are still waiting, and the MicroShift version and health of
   each. A 4.22 → 5.0 rollout of three devices takes about 25 minutes.

**If a device fails:** greenboot rolls it back to the previous image and the rollout stops, so the
other devices stay where they were. Ask Claude why it failed; it can read the device's events and
run read-only commands on it through `flightctl console`.

**Going back:** MicroShift can't move to an older minor version once a device has migrated its
data, so after a successful 4.22 → 5.0 update you fix forward with a newer image.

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


