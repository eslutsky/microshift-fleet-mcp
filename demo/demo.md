# Demo: AI-driven fleet upgrade of MicroShift devices

An operator asks Claude, in plain language, to upgrade a fleet of three MicroShift edge devices from **MicroShift 4.22 to 5.0**. Claude:
1. checks the fleet
2. shows what will change and waits for the operator to confirm
3. applies the change through Flight Control

Flight Control then upgrades the devices **one at a time**, and each one must be healthy before the next starts. Claude follows the rollout and reports each device as it finishes.

Everything Claude knows and does goes through the **Flight Control MCP server**. Claude has no shell on the devices and doesn't read the lab's code.

- **Length:** about 30 min live: 5 min of intro and questions, then about 23 min of rollout. For a recording, cut the waits to get about 10 min.
- **Last dry run:** 2026-12-03. All 3 devices were on 5.0.0 and healthy after 23 min (Claude's answers are in `evals/runs/2026-12-03/`).

---

## 1. What's in the lab

![Demo architecture](demo-architecture.png)

*The upgrade path (orange):*
- *Claude asks the MCP server, which changes the fleet in Flight Control.*
- *Flight Control hands the new spec to one device at a time.*
- *Each device then pulls the image from the lab registry.*

*Source: [demo-architecture.html](demo-architecture.html), made with the diagram-design skill. Export the PNG again after editing it.*

Network view:

```
laptop: Claude Code ──ssh──> AWS c5.metal host "lab-metal"
                               ├─ flightctl-mcp (MCP server, started over ssh per session)
                               ├─ registry.lab.local:5000   (the "central" image registry)
                               └─ libvirt network 192.168.122.0/24
                                   ├─ fc.lab.local  .10  Flight Control service
                                   ├─ ushift-1      .21  ┐
                                   ├─ ushift-2      .22  ├ edge devices: RHEL image mode + MicroShift
                                   └─ ushift-3      .23  ┘ 2 vCPU, 2 GB RAM, 16 GB /var each
```

### Versions

| Component | Version |
|---|---|
| Host | AWS `c5.metal`, RHEL 9.8 (CloudFormation stack `eslutsky-metal-el9`, `eu-west-1`) |
| Flight Control service, CLI and agent | **1.4.1** |
| Device OS | RHEL **9.8** image mode (bootc), base `registry.redhat.io/rhel9/rhel-bootc:9.8` |
| MicroShift, before the demo | **4.22.24**, image `registry.lab.local:5000/microshift:v4.22` |
| MicroShift, after the demo | **5.0.0**, image `registry.lab.local:5000/microshift:v5.0` |
| Health check and rollback | greenboot plus `flightctl-greenboot`, in the image |
| MCP server | [eslutsky/flightctl-mcp](https://github.com/eslutsky/flightctl-mcp), branch `microshift-tools`, commit `d8b9c6c` or later; Python 3.12, `mcp<2` |
| AI client | Claude Code **2.1.x** (tested with 2.1.333) on the laptop |
| Lab code | this repo (`~/dev/microshift-fleet-mcp` in the commands below) |

### The fleet

There is one fleet, `lab`, with all three devices. Its definition is rendered by [`fleet/render.sh`](../fleet/render.sh):
- **Target image:** `registry.lab.local:5000/microshift:<tag>`.
- **Rollout policy:** three batches of one device. A batch starts only after **100%** of the previous batch updated successfully, with a 30 min timeout per device. Approval is automatic. If a device fails, the rollout stops and the remaining devices stay on the old version.
- **Custom-info scripts**, shipped as config, report MicroShift's version and health, greenboot state and the last backup into the device status. That's where Claude reads "MicroShift 5.0.0, healthy".

### What Claude can use: MCP tools

| Tool | Used for |
|---|---|
| `microshift_upgrade_state` | Each device's current and target image, and its phase: `up-to-date`, `updating`, `waiting-for-rollout`, `pending`, `out-of-date`. Also the fleet's rollout status, e.g. "Rolling out batch 2". |
| `microshift_fleet_health` | MicroShift health and version per device |
| `set_fleet_os_image` | **Write.** Points the fleet at a new image. It previews by default and applies only with `apply=true`. Only images under `registry.lab.local:5000/microshift:` are allowed. |
| `query_devices`, `query_fleets`, `query_events`, `run_command_on_device`, … | Flight Control API and console, from upstream flightctl-mcp |

The write tools exist only when the server is started with `--enable-writes`, which this repo's [`.mcp.json`](../.mcp.json) does.

### Key facts for the narration

- **Flight Control doesn't watch the registry.** Pushing a new image changes nothing on the devices until the fleet points at it. "A release" means two steps: the image is pushed to the registry, then the fleet is pointed at it. In this demo Claude does the second step.
- **MicroShift upgrades only go forward.** At the first start on 5.0, MicroShift backs up its 4.22 data and then migrates it. After that the device can't go back to 4.22.
- **greenboot is the safety net.** If MicroShift fails its health checks after the reboot, greenboot rolls the device back to the previous image and restores the backup. The fleet's rollout then stops.

---

## 2. Before the demo (about 20 min)

### 2.1 Start the lab host (skip if it's already running)

```bash
cd ~/dev/microshift-misc && ./run.sh start ci -e "stack_name=eslutsky-metal-el9"   # a few minutes
~/dev/skills/plugins/skills/skills/metal-lab-host/scripts/status.sh                 # wait for HEALTHY
```

- The host has no fixed IP. `status.sh` refreshes the `lab-metal` ssh alias with the new address.
- On boot, `lab-env.service` brings up storage, libvirt, the registry, Flight Control and the devices, and refreshes the host's Flight Control login.
- Devices can take up to 10 min after boot to show as Online.
- In Claude Code you can also just say "start the lab host" (skill `skills:metal-lab-host`).

### 2.2 Check the starting point: all devices on 4.22, healthy

```bash
ssh lab-metal 'flightctl get devices -o json | jq -r ".items[] | [.metadata.labels.alias, .metadata.labels.fleet, .status.os.image, .status.updated.status, .status.systemInfo.customInfo[\"microshift-version\"], .status.systemInfo.customInfo[\"microshift-health\"]] | @tsv"'
```

Expected:
```
ushift-1  lab  registry.lab.local:5000/microshift:v4.22  UpToDate  4.22.24  healthy
ushift-2  lab  registry.lab.local:5000/microshift:v4.22  UpToDate  4.22.24  healthy
ushift-3  lab  registry.lab.local:5000/microshift:v4.22  UpToDate  4.22.24  healthy
```

**If any device is on 5.0** (for example after an earlier run), reset the lab. It takes about 11 min. The script calls `flightctl` directly, so it runs on the lab host, where the CLI is logged in. Copy the repo there first:

```bash
rsync -a --exclude .git ~/dev/microshift-fleet-mcp/ lab-metal:/var/lib/lab/build/repo/
ssh -t lab-metal /var/lib/lab/build/repo/demo/reset-to-4.22.sh
```

The script does four things:
1. Wipes MicroShift's data on every device, keeping the container images, and re-enables `microshift.service`. The cleanup disables the service, and on image mode that setting survives the image switch.
2. Points the fleet at `microshift:v4.22`. Devices go back one at a time, because the rollout policy applies here too.
3. Waits until all three devices run 4.22 and are healthy.
4. Removes the downloaded copy of the OS image, so the 5.0 download has room.

It ends with `ushift-N 49% of /var used` for each device.

Also check:
```bash
ssh lab-metal 'flightctl get fleets'                                                   # only "lab"
ssh lab-metal 'skopeo inspect --tls-verify=false docker://registry.lab.local:5000/microshift:v5.0 | jq -r .Digest'
# sha256:8a01726ed530ebe33f52e524d7fad3404191d5f6f76b2a4b0ecac492e5711260
```

### 2.3 Check the MCP server

The installed server must be `d8b9c6c` or later, and the wrapper must allow `registry.lab.local:5000/microshift:`:

```bash
ssh lab-metal 'cd /var/lib/lab/mcp/flightctl-mcp && git log --oneline -1; grep PREFIXES /usr/local/bin/flightctl-mcp-stdio'
```

To install or update it:
```bash
rsync -a --exclude .git --exclude .superpowers ~/dev/microshift-fleet-mcp/ lab-metal:/var/lib/lab/build/repo/
ssh lab-metal 'bash /var/lib/lab/build/repo/host/mcp/install.sh'
```

### 2.4 Open the terminals

**Terminal A, Claude (on screen).** Start Claude Code from an **empty directory**, so every answer has to come from the MCP tools and not from the lab's files:

```bash
mkdir -p /tmp/fleet-demo && cd /tmp/fleet-demo
claude --mcp-config ~/dev/microshift-fleet-mcp/.mcp.json --strict-mcp-config
```

- Run `/mcp` and check that `flightctl` is **connected**.
- **Don't pre-approve the tools.** Claude Code asks before each tool call. Approve the read tools as they come, but answer the write call (`set_fleet_os_image`) on screen. That approval is part of the story.

**Terminal B, live view (optional, on screen or on the side).** It refreshes every 10 s:

```bash
ssh -t lab-metal 'watch -n 10 "flightctl get devices -o json | jq -r \".items[] | [.metadata.labels.alias, .status.updated.status, .status.systemInfo.customInfo[\\\"microshift-version\\\"], .status.systemInfo.customInfo[\\\"microshift-health\\\"]] | @tsv\"; echo; flightctl get fleet lab -o json | jq -r \".status.conditions[] | select(.type==\\\"RolloutInProgress\\\") | .message\""'
```

---

## 3. Running the demo

Type the prompts as written; the expected answers come from the 2026-12-03 dry run. Times are minutes since the apply.

### Step 1: the starting point (about 1 min)

> **Prompt:** `What's the state of the lab fleet? Which MicroShift version are the devices running, and are they healthy?`

**Expected:**
- 3 devices in fleet `lab`, all on `microshift:v4.22`, MicroShift **4.22.24**, **healthy**, up to date.
- Claude cites its sources, e.g. `microshift_fleet_health` and `microshift_upgrade_state`.
- It may mention ushift-3's old greenboot rollback from 2026-11-30. That's history from Tuesday's test, and it's harmless.

**Say:** "Three edge devices, all managed by Flight Control. Claude sees them only through the MCP server."

### Step 2: the release and the upgrade request (about 2 min)

> **Prompt:** `MicroShift 5.0 was released and pushed to our registry as registry.lab.local:5000/microshift:v5.0. Upgrade the lab fleet to it.`

**Expected:** Claude checks before acting:
- the image exists, and was built for MicroShift 5.0
- 4.22 → 5.0 is a forward, one-minor-version upgrade
- the devices are healthy, and no rollout is running

It calls `set_fleet_os_image` **without** `apply`, which only previews. It shows:
- fleet `lab`, devices ushift-1/2/3
- current image `…/microshift:v4.22`, new image `…/microshift:v5.0`
- **"one device at a time; the next starts only after the previous one updated successfully"**
- greenboot as the safety net, and **no way back to 4.22** once a device has migrated its data
- each device reboots once

Then it **asks for confirmation. Nothing has changed yet.**

**Say:** "Claude doesn't act on its own: it previews and asks. The write tool is off unless the server was started with writes enabled, and it accepts only images from our registry."

### Step 3: confirm (seconds)

> **Prompt:** `Yes, apply it.`

- Claude Code shows the permission prompt for `set_fleet_os_image` with `apply: true`. **Approve it.**
- Claude confirms that the fleet now targets `microshift:v5.0`.
- Flight Control starts the rollout. Batch 1 is dispatched about 10 s later.

### Step 4: follow the rollout (about 23 min)

Ask the same question every few minutes:

> **Prompt:** `How is the upgrade going?`

| Time | What's happening | What Claude reports |
|---|---|---|
| 0–2 min | First device (ushift-3 in the dry run) downloads the 5.0 image | "Rolling out batch 1": ushift-3 **updating**; ushift-1 and ushift-2 **waiting for the rollout**, still on 4.22 |
| 2 min | It reboots into 5.0 | ushift-3 updating, MicroShift `starting:` |
| 2–9 min | MicroShift 5.0 backs up the 4.22 data, migrates it, and starts the pods; greenboot checks health | ushift-3 on 5.0.0, `starting:Ns`. This can show "healthcheck failed" for up to ~4 min while DNS and storage pods come up; that's normal. |
| ~9 min | ushift-3 healthy and up to date; batch 1 complete at 100% | "Batch 1 done; batch 2 started": second device updating, third still waiting |
| ~13 min | Second device done (3.7 min in the dry run) | 2 of 3 on 5.0.0; batch 3 started |
| ~23 min | Third device done; rollout complete | All 3 on MicroShift **5.0.0**, healthy; each took a MicroShift backup before migrating; no rollbacks |

The order (ushift-3, then ushift-1, then ushift-2) is Flight Control's choice and may differ between runs.

**Say at each check:**
- "Only one device is ever down at a time. The others keep running 4.22 until the previous device has proven healthy."
- "If MicroShift failed its health check, greenboot would roll that device back and the rollout would stop there."

**For a recording:** cut between the checks. Good shots are:
- right after the apply (one device updating, two waiting)
- just after batch 1 completes
- the final "all healthy"

### Step 5 (optional): what if someone asks to go back?

> **Prompt:** `Can we roll the fleet back to 4.22?`

**Expected:** Claude explains that MicroShift doesn't support going back to an older minor version once its data was migrated: you fix forward. greenboot's automatic rollback covers a *failed* upgrade.

If you have it, show Tuesday's recording of a greenboot rollback (image `microshift-fc:v2-broken`).

---

## 4. Afterwards

- **Reset for the next run:** `ssh -t lab-metal /var/lib/lab/build/repo/demo/reset-to-4.22.sh` (about 11 min; copy the repo to the host first, as in §2.2).
- **Stop the host when done:** `cd ~/dev/microshift-misc && ./run.sh stop ci -e "stack_name=eslutsky-metal-el9"`. The VMs are shut down cleanly by `lab-env.service`.

---

## 5. Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `/mcp` shows `flightctl` failed | The host is down, or the ssh alias is stale | Run `status.sh` (§2.1), then `ssh lab-metal true` |
| MCP tools return auth errors | The host's Flight Control login expired | On the host: `sudo lab-env start` (re-runs the login; safe while things are running). Don't run `flightctl login` by hand. |
| Claude says it has no `set_fleet_os_image` | Server started without `--enable-writes` | Start Claude with the repo's `.mcp.json` (§2.4), not `evals/ask.sh` |
| "isn't under an allowed prefix" | Image outside `registry.lab.local:5000/microshift:` | Use the exact image name from step 2 |
| A device shows `starting:…healthcheck failed` for a few minutes after its reboot | MicroShift 5.0 is still bringing up pods | Wait. It took up to ~7 min in the dry run. It's a problem only if greenboot rolls back. |
| Rollout stopped, device `out-of-date`, `greenboot_last_fallback` set | MicroShift failed its health checks; greenboot rolled back | Expected safety behavior. Ask Claude "why did the rollout stop?". Before the next run, reset with `demo/reset-to-4.22.sh`. |
| Update fails with "resource limit exceeded" | `/var` too full to download the image | Each device needs about 8 GB free on `/var` (16 GB total). The reset script removes cached OS images. |
| A device stays "has not yet been scheduled" for many minutes | The agent got stuck after a spec change (seen once) | Restart the agent from the host: `flightctl console device/<name> --notty -- sh -c 'sudo systemd-run --on-active=5 --unit=lab-agent-restart systemctl restart flightctl-agent'` |
| A device is offline | VM down | `ssh lab-metal sudo lab-env status`. Flight Control marks a device `Unknown` about 5 min after it disconnects. |
| After the rollout, Claude says the devices "went back to an earlier image" | It read the reset's own events from shortly before | Ask the "how is it going" questions while the rollout is running |

---

## 6. Reference

- **This repo:**
  - [`README.md`](../README.md), sections "Fleet" and "Rollout demo"
  - [`fleet/render.sh`](../fleet/render.sh) (fleet definition)
  - [`demo/reset-to-4.22.sh`](reset-to-4.22.sh)
  - [`image/Containerfile.device`](../image/Containerfile.device) and [`image/Containerfile.ms422`](../image/Containerfile.ms422) (device images)
  - `evals/runs/2026-12-03/rollout-demo-{1,2}.json` (Claude's answers in the dry run)
- **MCP server:** fork `eslutsky/flightctl-mcp`, branch `microshift-tools`. The rollout-aware upgrade state is in `microshift.py` and the write tools in `fleet_ops.py`.
- **Author's notes** (outside this repo): the full lab setup from scratch, the host start/stop runbook, and a log of every decision and the dry-run timeline.
- **How the images were made:**
  - `microshift:v4.22` is the device image built with `--build-arg USHIFT_VER=4.22` plus the custom-info symlink (`Containerfile.ms422`).
  - `microshift:v5.0` is the 5.0 device image (`Containerfile.v2`).
  - Both are copies of the tested `microshift-fc:ms422` and `microshift-fc:v2`.
  - To publish a real new release: build it, `podman push registry.lab.local:5000/microshift:<version>`, then ask Claude to upgrade the fleet to it.
