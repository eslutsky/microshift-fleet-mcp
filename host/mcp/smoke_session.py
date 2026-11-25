#!/usr/bin/env python3
"""Spec §7 test 7: one long-lived flightctl-mcp session keeps working across a host `flightctl login`
(as `lab-env start` does on every boot).

Run on the host:
  /var/lib/lab/mcp/flightctl-mcp/.venv/bin/python /var/lib/lab/build/repo/host/mcp/smoke_session.py
"""
import asyncio
import os
import subprocess

from mcp import ClientSession, StdioServerParameters
from mcp.client.stdio import stdio_client

LAB = os.path.expanduser("~/.config/lab")
# Same login as lab-env's fc_login; the password is read inside the shell, never in argv.
RELOGIN = (
    f"FLIGHTCTL_USERNAME=lab FLIGHTCTL_PASSWORD=$(cat {LAB}/fc-admin.pass) "
    f"flightctl login https://fc.lab.local:3443 --certificate-authority {LAB}/fc-ca-bundle.crt "
    f"--auth-certificate-authority {LAB}/fc-ca-bundle.crt >/dev/null"
)
EXPECTED = ["ushift-1", "ushift-2", "ushift-3"]


async def lab_aliases(session: ClientSession) -> list:
    result = await session.call_tool("query_devices", {"label_selector": "fleet=lab"})
    text = " ".join(getattr(c, "text", "") for c in result.content)
    assert not result.isError, text[:500]
    return [a for a in EXPECTED if f'"{a}"' in text]


async def main() -> None:
    params = StdioServerParameters(command="/usr/local/bin/flightctl-mcp-stdio")
    async with stdio_client(params) as (read, write):
        async with ClientSession(read, write) as session:
            await session.initialize()
            before = await lab_aliases(session)
            print("before re-login:", before)
            subprocess.run(["bash", "-c", RELOGIN], check=True)
            print("host flightctl login done")
            after = await lab_aliases(session)
            print("after re-login:", after)
            uptime = await session.call_tool("run_command_on_device", {"device_name": "ushift-1", "command": "uptime"})
            print("console after re-login:", " ".join(getattr(c, "text", "") for c in uptime.content)[:120])
            assert before == after == EXPECTED
            assert not uptime.isError
    print("PASS: same session works across a host re-login")


asyncio.run(main())
