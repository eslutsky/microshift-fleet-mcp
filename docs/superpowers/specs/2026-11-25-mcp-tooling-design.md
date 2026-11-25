# Spec: MCP tooling for the MicroShift fleet lab

- **Date:** 2026-11-25 (revised the same day: option B, flightctl-mcp only)
- **Status:** implemented 2026-11-25 (fork `fe5c42c`, lab repo `006d8bb`); probes in §10
- **Plan item:** lab prep, "Tooling" (`TODO.md` in the vault folder `Redhat/shift-week/2026-11-30/`)
- **Unblocks:** Monday's baselines, Tuesday's 3 questions through MCP, Thursday's MicroShift tools

## 1. Goal

From Claude Code on the laptop, an operator can query the lab through **one MCP server, flightctl-mcp** (the fork `eslutsky/flightctl-mcp`), which runs on the bare-metal host and talks to the Flight Control 1.4.1 API at `https://fc.lab.local:3443`. It covers two layers:

| Layer | How | Answers |
|---|---|---|
| **Fleet** | Flight Control API tools: `query_devices`, `query_fleets`, `query_events`, … | fleet-wide state, last-known device status (also when offline), rollouts, events, enrollment |
| **Inside a device** | `run_command_on_device` → `flightctl console device/<name> -- <cmd>` running `oc …` / `journalctl …` on the device | pods, logs, MicroShift health; live only, and only for Online devices |

Flight Control is the **only way in**, as on a real edge site where devices sit behind NAT and only the agent's outbound connection works. No device API (`:6443`) is called directly and no kubeconfig leaves a device.

**Done when** the smoke tests in §7 pass from the laptop.

## 2. Non-goals

- **openshift-mcp-server.** Dropped by decision D9. It can be added later as a "direct access" comparison if the demo needs one.
- MicroShift-specific MCP tools (`microshift_fleet_health`, etc.): Thursday. They will build on `run_command_on_device`.
- Evals: Thursday.
- An upstream PR to `flightctl/flightctl-mcp`. The patch is written so it *could* go upstream; opening the PR is optional and after shift week.

## 3. Decisions

| # | Decision | Why |
|---|---|---|
| D1 | Fork `flightctl/flightctl-mcp` to **`eslutsky/flightctl-mcp`** and work on branch **`fc-1.4-compat`** | The user asked for the fork. Thursday's tools build on the same fork |
| D2 | **Minimal compatibility patch**: change only config loading, auth and the console path (§5.1). Keep upstream's structure and tool signatures | Upstream's last commit is 2025-07-09. Its `client.yaml` parsing and Keycloak-only token URL don't fit FC 1.4.1 with the PAM issuer. A small diff stays upstreamable |
| D3 | **Keep `run_command_on_device`** and make it work reliably: its own CLI config (C4) and a reachable console endpoint (C6). With D9 it is the **only** path into a device, so it is required, not optional | Live debugging; the in-device layer of the demo |
| D4 | **The AI client stays on the laptop.** The MCP server is launched over `ssh -T lab-metal <wrapper>` (stdio) | No Claude login on the host. The `lab-metal` ssh alias follows the public IP, which changes on every start. **Replaces the 2026-11-24 decision** to run the AI client on the host |
| D5 | flightctl-mcp runs from a **Python 3.12 venv** on the host. Host Python is 3.9, and `fastmcp` needs 3.10 or newer | Fastest edit loop for Thursday |
| D8 | **stdio** transport. No network ports are opened for MCP | Simplest. ssh provides auth and encryption |
| D9 | **flightctl-mcp only; no openshift-mcp-server** (option B, chosen by the user 2026-11-25). In-device questions go through the FC console with `oc` on the device | Matches real edge networking (FC is the single way in). One server, no Go build, no copied kubeconfigs. Cost: free-text `oc` output instead of structured Kubernetes tools, and it depends on the console working |

D6 and D7 (the openshift-mcp-server build and its read-only toolsets) were removed by D9.

## 4. Architecture

```mermaid
flowchart LR
  subgraph LAPTOP["Laptop"]
    CC["Claude Code<br/>.mcp.json in ~/dev/microshift-fleet-mcp"]
  end
  subgraph HOST["lab-metal (c5.metal host)"]
    W1["/usr/local/bin/flightctl-mcp-stdio"]
    P1["flightctl-mcp (fork)<br/>/var/lib/lab/mcp/flightctl-mcp<br/>python3.12 venv"]
    CFG["~/.config/flightctl/client.yaml<br/>(written by lab-env's flightctl login)"]
    CFG2["~/.config/flightctl-mcp/<br/>(private CLI config for the console)"]
    W1 --> P1
    P1 -. reads .-> CFG
    P1 -. "flightctl console" .-> CFG2
  end
  FC["fc.lab.local<br/>API :3443 · PAM issuer :443 · console"]
  subgraph DEV["ushift-1..3 (MicroShift 5.0)"]
    AG["flightctl-agent"]
    OC["oc / journalctl"]
    AG --> OC
  end
  CC -- "ssh -T lab-metal (stdio)" --> W1
  P1 -- "Bearer token (API)" --> FC
  P1 -- "console session" --> FC
  AG -- "outbound agent connection :7443" --> FC
```

Data flow:
- **Fleet queries.** flightctl-mcp gets an access token from the PAM issuer using the refresh token in `client.yaml`, then calls `https://fc.lab.local:3443/api/v1/...`. Checked 2026-11-25: a Bearer token on `/api/v1/devices` returns 200.
- **Device commands.** flightctl-mcp runs `flightctl console device/<name> --notty -- sh -c '<cmd>'`. FC relays the session to the agent over the agent's existing outbound connection, and the agent runs the command as user **`flightctl-console`**, which has **passwordless sudo** (shipped by the `flightctl-agent` RPM). Privileged commands need `sudo`: `sudo oc --kubeconfig /var/lib/microshift/resources/kubeadmin/kubeconfig …`, `sudo journalctl …`. `oc` is on the device image (`openshift-clients-5.0.0`, pulled in by `microshift`). The console goes through the API port `:3443` (§10).

## 5. Components

### 5.1 The flightctl-mcp fork (`eslutsky/flightctl-mcp`, branch `fc-1.4-compat`)

Changes, all in `resource_queries.py` (`FlightControlConfig` / `FlightControlClient`) unless noted:

**C1. Read the FC 1.4 `client.yaml` layout.** Observed on the host (secrets redacted):
```yaml
service:
  server: https://fc.lab.local:3443
  certificate-authority-data: <base64>
organization: 00000000-0000-0000-0000-000000000000
authentication:
  refresh-token: <secret>
  auth-provider:
    ca-file: /home/ec2-user/.config/lab/fc-ca-bundle.crt
    auth-provider:            # an AuthProvider object
      spec: { issuer: https://fc.lab.local/_/pam-issuer/api/v1/auth, clientId: flightctl-client, ... }
```
- API base URL ← `service.server`
- API CA ← `service.certificate-authority-data`, decoded to a temp file used as `verify=`
- token issuer ← `authentication.auth-provider.auth-provider.spec.issuer`
- client ID ← `...spec.clientId`
- issuer CA ← `authentication.auth-provider.ca-file`
- client secret ← `...spec.clientSecret`, sent on the token request only when non-empty
- refresh token ← `authentication.refresh-token`
- cached access token ← `authentication.access-token` + `access-token-expiry`, used while still valid so the server doesn't refresh (and maybe rotate) on start-up
- organization ← `organization`

The old layout keeps working, so the upstream tests still pass. Environment variables still override everything.

**C2. Token endpoint from OIDC discovery.** `GET {issuer}/.well-known/openid-configuration` → `token_endpoint`. On the lab that is `https://fc.lab.local/_/pam-issuer/api/v1/auth/token`, and grant types include `refresh_token` and `password`. The Keycloak auto-correct stays as a fallback when discovery fails.

**C3. Token lifecycle.**
- Keep the newest refresh token in memory when the issuer rotates it.
- On `invalid_grant`, **re-read `client.yaml` once** and retry. `lab-env start` runs `flightctl login` on every host boot, so a long-running or newly started server picks up the fresh login.
- If it still fails, raise `AuthenticationError` with a clear hint: "run `lab-env start` or `flightctl login` on the host".
- No password grant in the MCP server: credentials stay with `lab-env`.

**C4. Isolate `run_command_on_device`.** Today it runs `flightctl login <url> --token <access-token>` and then `flightctl console`, which **overwrites the host's `~/.config/flightctl/client.yaml`** and with it the refresh token everything else uses.
- Run both commands with `--config-dir ~/.config/flightctl-mcp`, a private CLI config owned by the MCP server (mode 700).
- Log in with `--credentials-file` (a mode-600 JSON `{"token": …}` written to that dir and deleted afterwards), never `--token` on the command line, where it shows in `ps`. Log in again only when the access token has changed. (Upstream calls `flightctl console login`, which isn't a 1.4.1 command.)
- Use the 1.4.1 syntax `flightctl console device/<name> --notty -- sh -c '<command>'`, so pipes and quotes work (upstream split the command on spaces).
- Pass the CA (`--certificate-authority`) instead of `--insecure-skip-tls-verify`.
- Drop the CLI's own `level=info` log lines from stderr.
- The docstring tells the AI client that commands run as `flightctl-console` and to use `sudo` for `oc` / `journalctl`.
- Accept a device **alias** (`ushift-1`) as well as the generated name, resolving it through the API, so prompts can say "ushift-1".
- Return stdout, stderr and the exit code; cap the output size (default 64 KiB, truncation noted) so a large `oc get -o yaml` can't flood the client.
- A per-call timeout (default 60 s).

**C5. Organization.** Send the configured organization on API calls (`?org_id=`, checked: a wrong `org_id` → 403, while `org` is ignored) and the CLI `--org` when it is set. It's harmless with the single `Default` org, and needed if orgs are added.

**C6. Console endpoint — resolved by probe, no change needed.** The CLI config lists `remoteAccessService: https://fc.lab.local:3444`, which nothing listens on, but `flightctl console` works anyway through the API `:3443` (`uptime` on ushift-1 in 0.27 s, 2026-11-25). Nothing to build; smoke tests 4–6 keep it covered.

**Tests:**
- unit tests for C1 (a fixture of the 1.4 `client.yaml` with fake secrets), C2/C3 (mocked discovery, rotation and the `invalid_grant` re-read) and C4 (command line built with `--config-dir`, alias resolution, output cap)
- the existing `pytest` suite must still pass
- `test_live_instance.py` run against the lab as an integration check

### 5.2 Host runtime

- `sudo dnf install -y python3.12` (AppStream). Clone the fork to `/var/lib/lab/mcp/flightctl-mcp`, venv in `.venv`, `pip install -r requirements.txt`.
- Wrapper `/usr/local/bin/flightctl-mcp-stdio`: `exec /var/lib/lab/mcp/flightctl-mcp/.venv/bin/python main.py` with `MCP_TRANSPORT=stdio` (supported upstream; it's the default when unset). Logs go to the repo's log dir, never to stdout, which would corrupt stdio.
- Everything lives on the `/var/lib/lab` EBS volume or in `~/.config`, so it survives host stops. Nothing new runs at boot: the server starts only when Claude Code connects.

### 5.3 Laptop: Claude Code config

A project-scoped `.mcp.json` in the lab repo (`~/dev/microshift-fleet-mcp`), committed. It holds no secrets:
```json
{
  "mcpServers": {
    "flightctl": { "command": "ssh", "args": ["-T", "lab-metal", "/usr/local/bin/flightctl-mcp-stdio"] }
  }
}
```
It depends on the `lab-metal` alias from `skills:metal-lab-host` (`~/.ssh/config.d/lab-metal`).

## 6. Error handling

| Situation | Behaviour |
|---|---|
| Host stopped / ssh fails | Claude Code shows the server as failed to connect. Fix: start the host (`skills:metal-lab-host`), then reconnect with `/mcp` |
| FC API down | The tool returns an error that names the URL. `lab-env status` diagnoses it |
| Refresh token expired / rotated away | C3: re-read `client.yaml` once, then a clear `AuthenticationError` with a fix hint |
| Device offline + `run_command_on_device` | The tool returns "device is offline, last seen …" (checked through the API before opening the console). Status queries still answer from FC's last-known state |
| Command hangs or prints a lot | C4 timeout and output cap |
| MicroShift down on the device | `oc` fails; the tool returns its stderr and exit code. `journalctl -u microshift` through the same tool is the next step |

## 7. Acceptance (smoke tests from the laptop)

1. `claude mcp list` (run in `~/dev/microshift-fleet-mcp`) shows `flightctl` as connected.
2. "List the devices in fleet lab": 3 devices, with aliases `ushift-1/2/3`, Online. Uses `query_devices` with `labelSelector fleet=lab`.
3. "Show the last 10 events": returns FC events (`query_events`).
4. "Run `uptime` on ushift-1": returns output (`run_command_on_device`, by alias). Afterwards, `flightctl get devices` on the host still works with the original login (C4 isolation).
5. "List all pods on ushift-1": 9 Running pods, through `run_command_on_device` running `sudo oc get pods -A --kubeconfig …`.
6. Offline device: stop `ushift-3` with `virsh shutdown`, then "run `uptime` on ushift-3" returns the offline message and "show ushift-3's status" still answers from last-known state. Start it again afterwards.
7. Re-login resilience: on the host, run `flightctl login` again (as `lab-env start` does), then repeat test 2 in the **same** Claude session. It still works (C3).
8. Fork unit tests pass (`pytest`), including the new C1–C4 tests.

## 8. Documentation and logging

- `setup-log.md`: decisions D1–D9 (D4 explicitly replaces the 2026-11-24 decision; D9 records option B), each task with its result, the console endpoint finding (C6), and the fork commit SHAs.
- `flow.md`: new §2.10 "MCP server and AI client" with reproducible commands, and the architecture diagram updated to put the AI client on the laptop and show FC as the only path into devices.
- `lab-operations.md`: one paragraph. The MCP server needs no start/stop; after a host start, reconnect with `/mcp` in Claude Code.
- `TODO.md`: change "Tooling on the workstation" to say the MCP server runs on the host and the AI client on the laptop over ssh, and tick it when §7 passes.
- Lab repo: `.mcp.json`, `host/mcp/` (wrapper + an install script), and this spec.

## 9. Risks

| Risk | Mitigation |
|---|---|
| The PAM issuer rotates refresh tokens and the CLI and MCP race on one token | C3 keeps the MCP's rotated token in memory and re-reads the file on failure. C4 keeps the CLI and MCP console logins apart. If races still happen, give the MCP its own login (a separate `--config-dir` filled by `lab-env`) |
| `run_command_on_device` is effectively root on the device (`flightctl-console` has `NOPASSWD: ALL`); the AI client could run something destructive | Claude Code asks before each tool call by default; don't pre-approve this tool. A command allowlist is a possible Thursday follow-up, not in scope |
| `fastmcp` / `httpx` versions drifted since 2025-07 and break the old code | Pin working versions in the fork's `requirements.txt`; record them |
| ssh stdio adds latency or banner noise | `-T` (no tty). The host has no MOTD output on non-interactive sessions; to be checked in smoke test 1 |
| Root disk at 82% | Everything new goes under `/var/lib/lab` (EBS, 120 GB) |

## 10. Probe results (2026-11-25, after approval, read-only)

| Check | Result |
|---|---|
| `flightctl console device/<name> --notty -- uptime` with the host login | works, 0.27 s, through `:3443` (C6 resolved) |
| Console user on the device | `flightctl-console` (uid 979), `sudo -l` → `(ALL) NOPASSWD: ALL`; can't read the kubeconfig or the journal without `sudo` |
| `sudo oc get pods -A --kubeconfig /var/lib/microshift/resources/kubeadmin/kubeconfig` through the console | 9 pods Running |
| `flightctl login --config-dir <tmp> --credentials-file <{"token":…}>` | `Login successful`; `token-to-use: access`; console works with it; **the host's own login stays intact** |
| Exit code of the remote command | passed through (`exit 3` → CLI exit 3); stdout and stderr kept apart |
| CLI noise | one `level=info msg="no refresh token found…"` line on stderr per call with a token-only login |
| API `GET /api/v1/devices/<name>` | 200; unknown name → 404 |
| Alias | label `alias=ushift-1`; `labelSelector=alias=ushift-1` returns the one device |
| Org filter | `?org_id=` (wrong value → 403); `?org=` is ignored |
| Device summary | `status.summary.status` = `Online` for a live device; `status.lastSeen` is not set in 1.4.1 |
| Token endpoint (discovery) | `https://fc.lab.local/_/pam-issuer/api/v1/auth/token`; grants `authorization_code`, `refresh_token`, `password`; response has `access_token`, `id_token`, `expires_in` 3600 |
