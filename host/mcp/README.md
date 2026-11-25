# host/mcp: flightctl-mcp on the lab host

Claude Code runs on the laptop; the MCP server runs on the host and is started over ssh (stdio):
`.mcp.json` at the repo root → `ssh -T lab-metal /usr/local/bin/flightctl-mcp-stdio`.

| File | What |
|---|---|
| `install.sh` | installs python3.12, clones/updates the fork `eslutsky/flightctl-mcp` (`fc-1.4-compat`) into `/var/lib/lab/mcp/flightctl-mcp`, builds its venv, installs the wrapper |
| `flightctl-mcp-stdio` | the wrapper Claude Code starts over ssh |
| `smoke_session.py` | spec §7 test 7: one session across a host `flightctl login` |

- Auth: reads `~/.config/flightctl/client.yaml`, which `lab-env start` refreshes with `flightctl login` on every boot.
- Device commands go through `flightctl console` with a private CLI config in `~/.config/flightctl-mcp` (mode 700).
- Nothing runs at boot; after a host start, reconnect in Claude Code with `/mcp`.
- Logs: `/tmp/flightctl-mcp/flightctl-mcp.log` on the host.
- Update: `rsync` the repo to the host, then `bash /var/lib/lab/build/repo/host/mcp/install.sh`.
