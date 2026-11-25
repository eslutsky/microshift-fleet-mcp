# Spec: MCP tooling for the MicroShift fleet lab

- **Date:** 2026-11-25
- **Status:** draft, for review
- **Plan item:** lab prep, "Tooling" (`TODO.md` in the vault folder `Redhat/shift-week/2026-11-30/`)
- **Unblocks:** Monday's baselines (the openshift-mcp-server tool table), Tuesday's 3 questions through MCP, Thursday's MicroShift tools

## 1. Goal

From Claude Code on the laptop, an operator can query the lab through two MCP servers that run on the bare-metal host:

| Server | Talks to | Answers |
|---|---|---|
| **flightctl-mcp**, the fork `eslutsky/flightctl-mcp` | Flight Control 1.4.1 API (`https://fc.lab.local:3443`) | fleet-wide and last-known device state, events, enrollment, plus commands on a device through the console |
| **openshift-mcp-server** (`main`) | MicroShift API on `ushift-1` (`https://ushift-1.lab.local:6443`) | live Kubernetes detail for one device |

**Done when** the smoke tests in §7 pass from the laptop.

## 2. Non-goals

- MicroShift-specific MCP tools (`microshift_fleet_health`, etc.): Thursday.
- The table of which openshift-mcp-server tools work on MicroShift: that is Monday's baseline, the next item after this one.
- Evals: Thursday.
- An upstream PR to `flightctl/flightctl-mcp`. The patch is written so it *could* go upstream, but opening the PR is optional and after shift week.
- openshift-mcp-server for `ushift-2` / `ushift-3`. One device is enough for the live path. More can be added the same way.

## 3. Decisions

| # | Decision | Why |
|---|---|---|
| D1 | Fork `flightctl/flightctl-mcp` to **`eslutsky/flightctl-mcp`** and work on branch **`fc-1.4-compat`** | The user asked for the fork. Thursday's tools build on the same fork |
| D2 | **Minimal compatibility patch**: change only config loading, auth and the console isolation (§5.1). Keep upstream's structure and tool signatures | Upstream's last commit is 2025-07-09. Its `client.yaml` parsing and Keycloak-only token URL don't fit FC 1.4.1 with the PAM issuer. A small diff stays upstreamable |
| D3 | **Keep `run_command_on_device`**, but stop it from overwriting the CLI login (§5.1 C4) | The user chose to keep it, for live debugging |
| D4 | **The AI client stays on the laptop.** Each MCP server is launched over `ssh -T lab-metal <wrapper>` (stdio) | No Claude login on the host. The `lab-metal` ssh alias follows the public IP, which changes on every start. **Replaces the 2026-11-24 decision** to run the AI client on the host. The MCP servers still run on the host |
| D5 | flightctl-mcp runs from a **Python 3.12 venv** on the host. Host Python is 3.9, and `fastmcp` needs 3.10 or newer | Fastest edit loop for Thursday |
| D6 | openshift-mcp-server is **built from `main`** (today `108fc244`, which includes `7e9dcc71`) with `GOTOOLCHAIN=auto`. go.mod needs Go 1.26 and the host has 1.25.8 | Plan requirement: `7e9dcc71` or newer |
| D7 | openshift-mcp-server is **read-only** with toolsets `core,config` | Plan (TODO, Monday) |
| D8 | Both servers use the **stdio** transport. No network ports are opened | Simplest. ssh provides auth and encryption |

## 4. Architecture

```mermaid
flowchart LR
  subgraph LAPTOP["Laptop"]
    CC["Claude Code<br/>.mcp.json in ~/dev/microshift-fleet-mcp"]
  end
  subgraph HOST["lab-metal (c5.metal host)"]
    W1["/usr/local/bin/flightctl-mcp-stdio"]
    W2["/usr/local/bin/omcp-ushift-1-stdio"]
    P1["flightctl-mcp (fork)<br/>/var/lib/lab/mcp/flightctl-mcp<br/>python3.12 venv"]
    P2["openshift-mcp-server<br/>/var/lib/lab/mcp/bin/openshift-mcp-server"]
    CFG["~/.config/flightctl/client.yaml<br/>(written by lab-env's flightctl login)"]
    KC["~/.config/lab/kubeconfig-ushift-1"]
    W1 --> P1
    W2 --> P2
    P1 -. reads .-> CFG
    P2 -. reads .-> KC
  end
  FC["fc.lab.local<br/>API :3443 · PAM issuer :443"]
  U1["ushift-1.lab.local :6443"]
  CC -- "ssh -T lab-metal (stdio)" --> W1
  CC -- "ssh -T lab-metal (stdio)" --> W2
  P1 -- "Bearer token" --> FC
  P2 -- "kubeconfig (kubeadmin cert)" --> U1
```

Data flow: Claude Code starts the wrapper over ssh, and the stdio JSON-RPC stream runs through the ssh channel. flightctl-mcp gets an access token from the PAM issuer using the refresh token in `client.yaml`, then calls `https://fc.lab.local:3443/api/v1/...`. This was checked on 2026-11-25: a Bearer token on `/api/v1/devices` returns 200.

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
- refresh token ← `authentication.refresh-token`
- organization ← `organization`

The old layout keeps working, so the upstream tests still pass. Environment variables still override everything.

**C2. Token endpoint from OIDC discovery.** `GET {issuer}/.well-known/openid-configuration` → `token_endpoint`. On the lab that is `https://fc.lab.local/_/pam-issuer/api/v1/auth/token`, and grant types include `refresh_token` and `password`. The Keycloak auto-correct stays as a fallback when discovery fails.

**C3. Token lifecycle.**
- Keep the newest refresh token in memory when the issuer rotates it.
- On `invalid_grant`, **re-read `client.yaml` once** and retry. `lab-env start` runs `flightctl login` on every host boot, so a long-running or newly started server picks up the fresh login.
- If it still fails, raise `AuthenticationError` with a clear hint: "run `lab-env start` or `flightctl login` on the host".
- No password grant in the MCP server: credentials stay with `lab-env`.

**C4. Isolate `run_command_on_device`.** Today it runs `flightctl login <url> --token <access-token>` and then `flightctl console`, which **overwrites the host's `~/.config/flightctl/client.yaml`** and with it the refresh token everything else uses.
- Change: run both commands with `--config-dir ~/.config/flightctl-mcp`, a private CLI config owned by the MCP server.
- Use the 1.4.1 syntax `flightctl console device/<name> --notty -- <command>`.
- Pass the CA instead of `--insecure-skip-tls-verify`.

**C5. Organization.** Send the configured organization on API calls (`?org=` / the CLI `--org`) when it is set. It's harmless with the single `Default` org, and needed if orgs are added.

**Tests:**
- unit tests for C1 (a fixture of the 1.4 `client.yaml` with fake secrets) and C2/C3 (mocked discovery, rotation and the `invalid_grant` re-read)
- the existing `pytest` suite must still pass
- `test_live_instance.py` run against the lab as an integration check

### 5.2 Host runtime

- `sudo dnf install -y python3.12` (AppStream). Clone the fork to `/var/lib/lab/mcp/flightctl-mcp`, venv in `.venv`, `pip install -r requirements.txt`.
- Wrapper `/usr/local/bin/flightctl-mcp-stdio`: `exec /var/lib/lab/mcp/flightctl-mcp/.venv/bin/python main.py` with `MCP_TRANSPORT=stdio` (supported upstream; it's the default when unset). Logs go to the repo's log dir, never to stdout, which would corrupt stdio.
- openshift-mcp-server: clone `main` to `/var/lib/lab/mcp/src/openshift-mcp-server`, `GOTOOLCHAIN=auto make build` (or `go build ./cmd/...`), install the binary to `/var/lib/lab/mcp/bin/openshift-mcp-server`. Record the built SHA in the setup log.
- kubeconfig: copy `ushift-1:/var/lib/microshift/resources/kubeadmin/ushift-1.lab.local/kubeconfig` (server `https://ushift-1.lab.local:6443`; the file exists) to host `~/.config/lab/kubeconfig-ushift-1`, mode 600. It's re-copied only if MicroShift regenerates its certificates.
- Config `~/.config/lab/omcp-ushift-1.toml`:
  ```toml
  kubeconfig = "/home/ec2-user/.config/lab/kubeconfig-ushift-1"
  toolsets   = ["core", "config"]
  read_only  = true
  ```
  Key names are to be confirmed against `docs/configuration.md` at build time. The config path is passed with `--config`.
- Wrapper `/usr/local/bin/omcp-ushift-1-stdio`: `exec /var/lib/lab/mcp/bin/openshift-mcp-server --config ~/.config/lab/omcp-ushift-1.toml` (stdio is its default when no port is set; to be confirmed).
- Everything lives on the `/var/lib/lab` EBS volume or in `~/.config/lab`, so it survives host stops. Nothing new runs at boot: the servers start only when Claude Code connects.

### 5.3 Laptop: Claude Code config

A project-scoped `.mcp.json` in the lab repo (`~/dev/microshift-fleet-mcp`), committed. It holds no secrets:
```json
{
  "mcpServers": {
    "flightctl":   { "command": "ssh", "args": ["-T", "lab-metal", "/usr/local/bin/flightctl-mcp-stdio"] },
    "omcp-ushift-1": { "command": "ssh", "args": ["-T", "lab-metal", "/usr/local/bin/omcp-ushift-1-stdio"] }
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
| Device offline + `run_command_on_device` | The console fails; the tool returns the CLI error. Status queries still answer from FC's last-known state |
| Remote console unreachable | The CLI config points the console at `https://fc.lab.local:3444`, but the FC gateway listens on `443/3443/4317/7443/7444/8445`, **not `3444`**. To check during implementation: find the right console endpoint and open the firewall port, or record it as a limitation |
| `ushift-1` down | openshift-mcp-server calls fail with a connection error. flightctl-mcp is unaffected |

## 7. Acceptance (smoke tests from the laptop)

1. `claude mcp list` (run in `~/dev/microshift-fleet-mcp`) shows `flightctl` and `omcp-ushift-1` as connected.
2. "List the devices in fleet lab": 3 devices, with aliases `ushift-1/2/3`, Online. Uses `query_devices` with `labelSelector fleet=lab`.
3. "Show the last 10 events": returns FC events (`query_events`).
4. "Run `uptime` on ushift-1": returns output (`run_command_on_device`). Afterwards, `flightctl get devices` on the host still works with the original login (C4 isolation). If the console endpoint problem (§6) can't be fixed, this test is recorded as a known limitation instead of failing the spec.
5. "List all pods on ushift-1": 9 Running pods (openshift-mcp-server `pods_list`).
6. A write attempt through openshift-mcp-server (for example "delete pod X") is refused (read-only).
7. Re-login resilience: on the host, run `flightctl login` again (as `lab-env start` does), then repeat test 2 in the **same** Claude session. It still works (C3).
8. Fork unit tests pass (`pytest`), including the new C1–C3 tests.

## 8. Documentation and logging

- `setup-log.md`: decisions D1–D8 (D4 explicitly replaces the 2026-11-24 decision), each task with its result, the built openshift-mcp-server SHA, and the fork commit SHAs.
- `flow.md`: new §2.10 "MCP servers and AI client" with reproducible commands, and the architecture diagram updated to put the AI client on the laptop.
- `lab-operations.md`: one paragraph. The MCP servers need no start/stop; after a host start, reconnect with `/mcp` in Claude Code.
- `TODO.md`: change "Tooling on the workstation" to say the MCP servers run on the host and the AI client on the laptop over ssh, and tick it when §7 passes.
- Lab repo: `.mcp.json`, `host/mcp/` (wrappers + an install script), and this spec.

## 9. Risks

| Risk | Mitigation |
|---|---|
| The PAM issuer rotates refresh tokens and the CLI and MCP race on one token | C3 keeps the MCP's rotated token in memory and re-reads the file on failure. C4 keeps the CLI and MCP console logins apart. If races still happen, give the MCP its own login (a separate `--config-dir` filled by `lab-env`) |
| Go 1.26 toolchain download blocked | Fallback: install a Go 1.26 tarball into `/var/lib/lab/mcp/go` |
| `fastmcp` / `httpx` versions drifted since 2025-07 and break the old code | Pin working versions in the fork's `requirements.txt`; record them |
| ssh stdio adds latency or banner noise | `-T` (no tty). The host has no MOTD output on non-interactive sessions; to be checked in smoke test 1 |
| Root disk at 82% | Everything new goes under `/var/lib/lab` (EBS, 120 GB) |
