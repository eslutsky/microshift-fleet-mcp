# MCP tooling (flightctl-mcp, option B) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Claude Code on the laptop queries the MicroShift fleet lab through one MCP server, a patched fork of `flightctl-mcp` running on the bare-metal host over `ssh -T lab-metal` (stdio).

**Architecture:** Fork `flightctl/flightctl-mcp` to `eslutsky/flightctl-mcp`, branch `fc-1.4-compat`. Patch only config loading (C1), token discovery and lifecycle (C2/C3), the console path (C4) and the org parameter (C5), all in `resource_queries.py`, plus stdout hygiene in `cli.py` and one docstring in `main.py`. Deploy it into a Python 3.12 venv on the host, behind the wrapper `/usr/local/bin/flightctl-mcp-stdio`. A committed `.mcp.json` in the lab repo launches it over ssh.

**Tech Stack:** Python 3.12 (host) / 3.14 (laptop tests), `mcp` FastMCP server (from `fastmcp`), `requests`, `PyYAML`, `pytest`, flightctl CLI 1.4.1, bash.

**Spec:** `docs/superpowers/specs/2026-11-25-mcp-tooling-design.md` (approved 2026-11-25; probe results in §10).

## Global Constraints

- Fork: `eslutsky/flightctl-mcp`, branch `fc-1.4-compat`, local clone `~/dev/flightctl-mcp`. Keep upstream structure and tool signatures (D2). Commits signed off (`git commit -s`, upstream uses DCO) and ending with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.
- Lab repo: `~/dev/microshift-fleet-mcp` (private `eslutsky/microshift-fleet-mcp`); synced to the host with `rsync -a --exclude .git ~/dev/microshift-fleet-mcp/ lab-metal:/var/lib/lab/build/repo/`.
- Host: `ssh lab-metal` (alias follows the changing public IP), user `ec2-user`. Host dnf needs `--disablerepo=microshift-built`. Everything new lives under `/var/lib/lab` or `~/.config` (root disk is at 82%).
- Python 3.12 on the host (`fastmcp` needs ≥3.10; host default is 3.9).
- stdio transport only; no new network ports (D8). **Nothing may write to stdout in the server process** except the MCP protocol.
- Secrets never on a command line or in logs: no `--token <value>`, no password in argv. Files holding tokens are mode 600; the console config dir is mode 700.
- Console: `flightctl console device/<name> --notty -- sh -c '<cmd>'`, private `--config-dir ~/.config/flightctl-mcp`. Commands run as `flightctl-console` (passwordless sudo). Default timeout 60 s, output cap 64 KiB.
- API org filter is `?org_id=` (not `org`).
- Run tests as explicit files: `.venv/bin/pytest test_flightctl_mcp.py test_fc14_compat.py` (upstream's `test_live_instance.py` is a script, not a pytest module).
- Every finished task adds an entry to the vault log `/home/eslutsky/Documents/vault/Redhat/shift-week/2026-11-30/setup-log.md` (task, result, commit SHA).

## File Structure

Fork `~/dev/flightctl-mcp`:
- Modify `resource_queries.py`: `Configuration` (C1), `FlightControlClient` token code (C2/C3), queries + `get_device` / `resolve_device` (C5), `run_console_command` + `_console_login` (C4), module helpers `_parse_expiry`, `_write_ca_data`, `_is_invalid_grant`, `strip_cli_noise`, `format_console_result`, class `InvalidGrantError`.
- Modify `cli.py`: no stdout output.
- Modify `main.py`: `run_command_on_device` docstring.
- Modify `test_flightctl_mcp.py`: fixture and the two upstream console tests, adjusted to the new behaviour.
- Create `test_fc14_compat.py`: all new tests.
- Modify `README.md`: a short "Flight Control 1.4 compatibility (fork)" section.

Lab repo `~/dev/microshift-fleet-mcp`:
- Create `host/mcp/flightctl-mcp-stdio` (wrapper), `host/mcp/install.sh`, `host/mcp/smoke_session.py`, `host/mcp/README.md`.
- Create `.mcp.json`.

Vault: `setup-log.md`, `flow.md` (§2.10), `lab-operations.md`, `TODO.md`.

---

### Task 1: Fork, clone, baseline

**Files:** none changed (fork and environment only).

**Interfaces:** Produces the clone `~/dev/flightctl-mcp` on branch `fc-1.4-compat` with a working `.venv`.

- [ ] **Step 1: Fork and clone**

```bash
cd ~/dev && gh repo fork flightctl/flightctl-mcp --clone=true --remote=true -- flightctl-mcp 2>&1 | tail -3
cd ~/dev/flightctl-mcp && git remote -v && git checkout -b fc-1.4-compat && git log --oneline -1
```
Expected: remotes `origin` = `eslutsky/flightctl-mcp`, `upstream` = `flightctl/flightctl-mcp`; HEAD `3fbced9`.

- [ ] **Step 2: Create the laptop venv**

```bash
cd ~/dev/flightctl-mcp && python3 -m venv .venv && .venv/bin/pip install -q -r requirements.txt
```
If `fastmcp` fails to build on Python 3.14, install only what the tests import: `.venv/bin/pip install -q requests PyYAML pytest pytest-mock` (the tests don't import `main.py`). `.venv/` is already ignored? Check `cat .gitignore`; if not, add `.venv/` in Task 2's commit.

- [ ] **Step 3: Run the upstream suite as a baseline**

```bash
cd ~/dev/flightctl-mcp && .venv/bin/pytest test_flightctl_mcp.py -q 2>&1 | tail -5
```
Expected: all pass, 2 skipped (`TestIntegration`: no `~/.config/flightctl/client.yaml` on the laptop). Record the counts; if anything fails on a clean checkout, note it in the log and don't "fix" it as part of this work.

- [ ] **Step 4: Push the branch and log**

```bash
cd ~/dev/flightctl-mcp && git push -u origin fc-1.4-compat
```
Log in `setup-log.md`: fork URL, branch, baseline result.

---

### Task 2: C1 — read the FC 1.4 `client.yaml` layout

**Files:**
- Modify: `resource_queries.py` (imports, new helpers, `Configuration._load_config`, new `Configuration.get_auth_ssl_verify`)
- Create: `test_fc14_compat.py`

**Interfaces:**
- Produces on `Configuration`: `api_base_url: str|None`, `ca_cert_path: str|None` (API CA; from `certificate-authority-data`), `organization: str|None`, `oidc_issuer: str|None` (no trailing `/`), `oidc_token_url: str|None` (unchanged meaning; `None` for the 1.4 layout until discovery), `client_id: str`, `client_secret: str|None` (empty → `None`), `refresh_token: str|None`, `cached_access_token: str|None`, `cached_access_token_expiry: float` (epoch seconds, `0.0` if unknown), `auth_ca_cert_path: str|None`, `get_auth_ssl_verify() -> bool|str`.
- Produces module helpers: `_parse_expiry(value) -> float`, `_write_ca_data(b64: str) -> str`.

- [ ] **Step 1: Write the failing tests** — create `test_fc14_compat.py`:

```python
"""Tests for the Flight Control 1.4 compatibility patch (branch fc-1.4-compat)."""

import base64
import json
import os
import subprocess
import time
from pathlib import Path
from unittest.mock import Mock, patch

import pytest
import requests
import yaml

import resource_queries
from resource_queries import (
    AuthenticationError,
    Configuration,
    FlightControlClient,
    FlightControlError,
)

FAKE_CA_PEM = b"-----BEGIN CERTIFICATE-----\nZmFrZQ==\n-----END CERTIFICATE-----\n"
ORG = "00000000-0000-0000-0000-000000000000"


def fc14_client_yaml(tmp_path, **overrides):
    """A client.yaml in the layout `flightctl login` 1.4.1 writes (fake secrets)."""
    ca_file = tmp_path / "ca-bundle.crt"
    ca_file.write_bytes(FAKE_CA_PEM)
    data = {
        "service": {
            "server": "https://fc.lab.local:3443/",
            "certificate-authority-data": base64.b64encode(FAKE_CA_PEM).decode(),
        },
        "organization": ORG,
        "authentication": {
            "refresh-token": "fake-refresh",
            "access-token": "fake-cached-access",
            "access-token-expiry": "2099-01-01T00:00:00.123456789Z",
            "token-to-use": "id",
            "auth-provider": {
                "ca-file": str(ca_file),
                "auth-provider": {
                    "apiVersion": "v1beta1",
                    "kind": "AuthProvider",
                    "spec": {
                        "issuer": "https://fc.lab.local/_/pam-issuer/api/v1/auth/",
                        "clientId": "flightctl-client",
                        "clientSecret": "",
                        "providerType": "oidc",
                    },
                },
            },
        },
    }
    data.update(overrides)
    path = tmp_path / "client.yaml"
    path.write_text(yaml.safe_dump(data))
    return path


def load_config(path, env=None):
    """Build a Configuration from a given client.yaml path, with a controlled environment."""
    with patch.object(Configuration, "__init__", lambda self: None):
        config = Configuration()
    config.logger = Mock()
    config.config_path = Path(path)
    config.certs_path = Path("/nonexistent")
    with patch.dict(os.environ, env or {}, clear=True):
        config._load_config()
    return config


class TestFc14Config:
    def test_service_fields(self, tmp_path):
        c = load_config(fc14_client_yaml(tmp_path))
        assert c.api_base_url == "https://fc.lab.local:3443"
        assert Path(c.ca_cert_path).read_bytes() == FAKE_CA_PEM
        assert c.get_ssl_verify() == c.ca_cert_path
        assert c.organization == ORG

    def test_auth_fields(self, tmp_path):
        c = load_config(fc14_client_yaml(tmp_path))
        assert c.oidc_issuer == "https://fc.lab.local/_/pam-issuer/api/v1/auth"
        assert c.oidc_token_url is None
        assert c.client_id == "flightctl-client"
        assert c.client_secret is None
        assert c.refresh_token == "fake-refresh"
        assert c.auth_ca_cert_path == str(tmp_path / "ca-bundle.crt")
        assert c.get_auth_ssl_verify() == str(tmp_path / "ca-bundle.crt")

    def test_cached_access_token(self, tmp_path):
        c = load_config(fc14_client_yaml(tmp_path))
        assert c.cached_access_token == "fake-cached-access"
        assert c.cached_access_token_expiry == pytest.approx(4070908800.123456, abs=0.001)

    def test_env_overrides_still_win(self, tmp_path):
        env = {"API_BASE_URL": "https://other:3443", "REFRESH_TOKEN": "env-refresh", "OIDC_TOKEN_URL": "https://idp/token"}
        c = load_config(fc14_client_yaml(tmp_path), env)
        assert c.api_base_url == "https://other:3443"
        assert c.refresh_token == "env-refresh"
        assert c.oidc_token_url == "https://idp/token"

    def test_auth_ssl_verify_falls_back_to_api_verify(self, tmp_path):
        c = load_config(fc14_client_yaml(tmp_path))
        c.auth_ca_cert_path = None
        assert c.get_auth_ssl_verify() == c.ca_cert_path
        c.insecure_skip_verify = True
        assert c.get_auth_ssl_verify() is False


class TestParseExpiry:
    @pytest.mark.parametrize(
        "value,expected",
        [
            ("2099-01-01T00:00:00Z", 4070908800.0),
            ("2099-01-01T00:00:00.123456789Z", 4070908800.123456),
            ("2099-01-01T02:00:00+02:00", 4070908800.0),
            ("not a time", 0.0),
            (None, 0.0),
            ("", 0.0),
        ],
    )
    def test_values(self, value, expected):
        assert resource_queries._parse_expiry(value) == pytest.approx(expected, abs=0.001)
```

- [ ] **Step 2: Run them to verify they fail**

Run: `.venv/bin/pytest test_fc14_compat.py -q 2>&1 | tail -5`
Expected: FAIL (`AttributeError: ... 'oidc_issuer'`, `_parse_expiry` missing).

- [ ] **Step 3: Implement C1** in `resource_queries.py`.

Replace the import block at the top with:
```python
import base64
import logging
import logging.handlers
import os
import re
import shutil
import subprocess
import tempfile
import threading
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Dict, List, Optional

import requests
import yaml
```

Add after the `APIError` class:
```python
_RFC3339 = re.compile(r"^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(\.\d+)?(Z|[+-]\d{2}:\d{2})$")


def _parse_expiry(value: Any) -> float:
    """RFC 3339 time as written by the flightctl CLI (nanosecond precision) -> epoch seconds; 0.0 if unknown."""
    if isinstance(value, datetime):
        dt = value
    elif isinstance(value, str) and (m := _RFC3339.match(value.strip())):
        frac = (m.group(2) or ".0")[:7]  # Python parses at most microseconds
        tz = "+00:00" if m.group(3) == "Z" else m.group(3)
        dt = datetime.fromisoformat(m.group(1) + frac + tz)
    else:
        return 0.0
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return dt.timestamp()


def _write_ca_data(b64: str) -> str:
    """Write base64 `certificate-authority-data` to a private temp file and return its path."""
    fd, path = tempfile.mkstemp(prefix="flightctl-mcp-ca-", suffix=".crt")
    with os.fdopen(fd, "wb") as f:
        f.write(base64.b64decode(b64))
    return path
```

In `Configuration._load_config`, extend the defaults block:
```python
        # Default values
        self.api_base_url = None
        self.oidc_token_url = None
        self.oidc_issuer = None
        self.client_id = "flightctl"
        self.client_secret = None
        self.refresh_token = None
        self.cached_access_token = None
        self.cached_access_token_expiry = 0.0
        self.insecure_skip_verify = False
        self.ca_cert_path = None
        self.auth_ca_cert_path = None
        self.organization = None
```

Replace the body of the `try:` that parses the file (from `config = yaml.safe_load(f)` through the CA check) with:
```python
                with open(self.config_path, "r") as f:
                    config = yaml.safe_load(f) or {}

                # Extract service configuration
                service_config = config.get("service") or {}
                self.api_base_url = (service_config.get("server") or "").rstrip("/") or None
                self.insecure_skip_verify = service_config.get("insecureSkipVerify", False)
                if service_config.get("certificate-authority-data"):
                    self.ca_cert_path = _write_ca_data(service_config["certificate-authority-data"])
                self.organization = config.get("organization") or None

                # Extract authentication configuration
                auth_config = config.get("authentication") or {}
                auth_provider = auth_config.get("auth-provider") or {}
                if "auth-provider" in auth_provider:
                    self._load_auth_fc14(auth_config, auth_provider)
                else:
                    self._load_auth_legacy(auth_provider)

                self.logger.info("Loaded configuration from flightctl config file")
```

Add these two methods to `Configuration` (the legacy one is the old code, moved unchanged):
```python
    def _load_auth_legacy(self, auth_provider: Dict[str, Any]) -> None:
        """Pre-1.x layout: authentication.auth-provider.config.{server,client-id,refresh-token}."""
        provider_config = auth_provider.get("config", {}) or {}
        self.oidc_token_url = (provider_config.get("server") or "").rstrip("/") or None
        self.client_id = provider_config.get("client-id", "flightctl")
        self.refresh_token = provider_config.get("refresh-token")
        ca_cert = provider_config.get("certificate-authority")
        if ca_cert and Path(ca_cert).exists():
            self.ca_cert_path = ca_cert

    def _load_auth_fc14(self, auth_config: Dict[str, Any], auth_provider: Dict[str, Any]) -> None:
        """FC 1.4 layout: authentication.{refresh-token,access-token,...} + an embedded AuthProvider object."""
        spec = (auth_provider.get("auth-provider") or {}).get("spec") or {}
        self.oidc_issuer = (spec.get("issuer") or "").rstrip("/") or None
        self.client_id = spec.get("clientId") or self.client_id
        self.client_secret = spec.get("clientSecret") or None
        self.refresh_token = auth_config.get("refresh-token")
        self.cached_access_token = auth_config.get("access-token")
        self.cached_access_token_expiry = _parse_expiry(auth_config.get("access-token-expiry"))
        ca_file = auth_provider.get("ca-file")
        if ca_file and Path(ca_file).exists():
            self.auth_ca_cert_path = ca_file
```

Add after `get_ssl_verify`:
```python
    def get_auth_ssl_verify(self):
        """SSL verification for the token issuer: its own CA file if configured, else the API setting."""
        if self.insecure_skip_verify:
            return False
        return self.auth_ca_cert_path or self.get_ssl_verify()
```

Remove the now-unused function-local `import re` in the Keycloak auto-fix block (the module imports `re`).

- [ ] **Step 4: Run all tests**

Run: `.venv/bin/pytest test_flightctl_mcp.py test_fc14_compat.py -q 2>&1 | tail -5`
Expected: all pass (upstream `test_config_file_parsing` still passes via `_load_auth_legacy`).

- [ ] **Step 5: Commit**

```bash
git add resource_queries.py test_fc14_compat.py && git commit -s -q -m "config: read the Flight Control 1.4 client.yaml layout

Reads service.certificate-authority-data, organization, and the embedded
AuthProvider (issuer, clientId, clientSecret, ca-file), the refresh token
and the CLI's cached access token. The old layout keeps working.

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>" && git push -q
```

---

### Task 3: C2 + C3 — token endpoint discovery and token lifecycle

**Files:**
- Modify: `resource_queries.py` (`FlightControlClient.__init__`, `_get_access_token`; new `_token_url`, `_refresh_access_token`, `_reload_tokens_from_cli_config`, `_adopt_cached_token`; module `REFRESH_HINT`, `InvalidGrantError`, `_is_invalid_grant`)
- Modify: `test_flightctl_mcp.py` (the `mock_config` fixture)
- Modify: `test_fc14_compat.py` (append)

**Interfaces:**
- Consumes (Task 2): `Configuration.oidc_issuer`, `oidc_token_url`, `client_id`, `client_secret`, `refresh_token`, `cached_access_token`, `cached_access_token_expiry`, `get_auth_ssl_verify()`.
- Produces: `FlightControlClient._get_access_token() -> str` (same name as upstream), `_refresh_token: str`, `_token_url() -> str`, `InvalidGrantError(AuthenticationError)`, `REFRESH_HINT: str`, `console_config_dir: Path` and `_console_token: Optional[str]` (initialised here, used in Task 5).

- [ ] **Step 1: Write the failing tests** — append to `test_fc14_compat.py`:

```python
TOKEN_URL = "https://fc.lab.local/_/pam-issuer/api/v1/auth/token"


def fc14_mock_config(**kw):
    c = Mock()
    c.api_base_url = "https://fc.lab.local:3443"
    c.oidc_token_url = None
    c.oidc_issuer = "https://fc.lab.local/_/pam-issuer/api/v1/auth"
    c.client_id = "flightctl-client"
    c.client_secret = None
    c.refresh_token = "r1"
    c.cached_access_token = None
    c.cached_access_token_expiry = 0.0
    c.organization = None
    c.insecure_skip_verify = False
    c.get_ssl_verify.return_value = "/tmp/api-ca.crt"
    c.get_auth_ssl_verify.return_value = "/tmp/auth-ca.crt"
    for k, v in kw.items():
        setattr(c, k, v)
    return c


def client_with_token_url(**kw):
    return FlightControlClient(fc14_mock_config(oidc_token_url=TOKEN_URL, **kw))


def response(status=200, body=None):
    r = Mock()
    r.status_code = status
    r.json.return_value = body if body is not None else {}
    r.text = json.dumps(body if body is not None else {})
    if status >= 400:
        err = requests.exceptions.HTTPError(f"HTTP {status}")
        err.response = r
        r.raise_for_status.side_effect = err
    else:
        r.raise_for_status.return_value = None
    return r


INVALID_GRANT = {"error": "invalid_grant", "error_description": "token revoked"}


class TestDiscovery:
    @patch("resource_queries.requests.get")
    def test_token_url_from_discovery(self, mock_get):
        mock_get.return_value = response(200, {"token_endpoint": TOKEN_URL})
        client = FlightControlClient(fc14_mock_config())
        assert client._token_url() == TOKEN_URL
        assert mock_get.call_args.args[0] == (
            "https://fc.lab.local/_/pam-issuer/api/v1/auth/.well-known/openid-configuration"
        )
        assert mock_get.call_args.kwargs["verify"] == "/tmp/auth-ca.crt"
        client._token_url()
        mock_get.assert_called_once()  # cached

    @patch("resource_queries.requests.get")
    def test_keycloak_fallback_when_discovery_fails(self, mock_get):
        mock_get.side_effect = requests.exceptions.ConnectionError("boom")
        client = FlightControlClient(fc14_mock_config(oidc_issuer="https://kc/realms/flightctl"))
        assert client._token_url() == "https://kc/realms/flightctl/protocol/openid-connect/token"

    def test_explicit_token_url_skips_discovery(self):
        client = client_with_token_url()
        with patch("resource_queries.requests.get") as get:
            assert client._token_url() == TOKEN_URL
            get.assert_not_called()

    def test_init_needs_issuer_or_token_url(self):
        with pytest.raises(FlightControlError, match="OIDC_TOKEN_URL not configured"):
            FlightControlClient(fc14_mock_config(oidc_issuer=None))


class TestTokenLifecycle:
    def test_uses_cached_cli_token_while_valid(self):
        c = client_with_token_url(cached_access_token="cli-access", cached_access_token_expiry=time.time() + 600)
        with patch("resource_queries.requests.post") as post:
            assert c._get_access_token() == "cli-access"
            post.assert_not_called()

    def test_ignores_nearly_expired_cli_token(self):
        c = client_with_token_url(cached_access_token="old", cached_access_token_expiry=time.time() + 30)
        ok = response(200, {"access_token": "new", "expires_in": 3600})
        with patch("resource_queries.requests.post", return_value=ok) as post:
            assert c._get_access_token() == "new"
            post.assert_called_once()

    def test_refresh_request_and_rotation(self):
        c = client_with_token_url()
        ok = response(200, {"access_token": "a1", "refresh_token": "r2", "expires_in": 3600})
        with patch("resource_queries.requests.post", return_value=ok) as post:
            assert c._get_access_token() == "a1"
        assert c._refresh_token == "r2"
        kwargs = post.call_args.kwargs
        assert post.call_args.args[0] == TOKEN_URL
        assert kwargs["data"] == {"grant_type": "refresh_token", "refresh_token": "r1", "client_id": "flightctl-client"}
        assert kwargs["verify"] == "/tmp/auth-ca.crt"

    def test_sends_client_secret_when_set(self):
        c = client_with_token_url(client_secret="s3cret")
        ok = response(200, {"access_token": "a1", "expires_in": 3600})
        with patch("resource_queries.requests.post", return_value=ok) as post:
            c._get_access_token()
        assert post.call_args.kwargs["data"]["client_secret"] == "s3cret"

    def test_invalid_grant_rereads_client_yaml_once(self):
        c = client_with_token_url()
        fresh = Mock(refresh_token="r-new", cached_access_token=None, cached_access_token_expiry=0.0)
        posts = [response(400, INVALID_GRANT), response(200, {"access_token": "a2", "expires_in": 3600})]
        with patch("resource_queries.requests.post", side_effect=posts) as post, patch(
            "resource_queries.Configuration", return_value=fresh
        ):
            assert c._get_access_token() == "a2"
        assert [call.kwargs["data"]["refresh_token"] for call in post.call_args_list] == ["r1", "r-new"]

    def test_invalid_grant_adopts_fresh_cli_access_token(self):
        c = client_with_token_url()
        fresh = Mock(refresh_token="r-new", cached_access_token="cli-a", cached_access_token_expiry=time.time() + 600)
        with patch("resource_queries.requests.post", side_effect=[response(400, INVALID_GRANT)]) as post, patch(
            "resource_queries.Configuration", return_value=fresh
        ):
            assert c._get_access_token() == "cli-a"
        post.assert_called_once()

    def test_invalid_grant_twice_gives_clear_error(self):
        c = client_with_token_url()
        fresh = Mock(refresh_token="r-new", cached_access_token=None, cached_access_token_expiry=0.0)
        posts = [response(400, INVALID_GRANT), response(400, INVALID_GRANT)]
        with patch("resource_queries.requests.post", side_effect=posts), patch(
            "resource_queries.Configuration", return_value=fresh
        ):
            with pytest.raises(AuthenticationError, match="lab-env start"):
                c._get_access_token()

    def test_invalid_grant_with_unchanged_file_gives_clear_error(self):
        c = client_with_token_url()
        fresh = Mock(refresh_token="r1", cached_access_token=None, cached_access_token_expiry=0.0)
        with patch("resource_queries.requests.post", side_effect=[response(400, INVALID_GRANT)]) as post, patch(
            "resource_queries.Configuration", return_value=fresh
        ):
            with pytest.raises(AuthenticationError, match="lab-env start"):
                c._get_access_token()
        post.assert_called_once()

    def test_other_http_error_is_authentication_error(self):
        c = client_with_token_url()
        with patch("resource_queries.requests.post", return_value=response(500, {"error": "server_error"})):
            with pytest.raises(AuthenticationError, match="HTTP 500"):
                c._get_access_token()
```

- [ ] **Step 2: Run them to verify they fail**

Run: `.venv/bin/pytest test_fc14_compat.py -q 2>&1 | tail -5`
Expected: FAIL (`_token_url` missing, init raises for the issuer-only config, …).

- [ ] **Step 3: Update the upstream fixture** in `test_flightctl_mcp.py` (`TestFlightControlClient.mock_config`), so `Mock` doesn't invent truthy values for the new attributes:

```python
    @pytest.fixture
    def mock_config(self):
        """Create a mock configuration for testing."""
        config = Mock()
        config.api_base_url = "https://api.test.com"
        config.oidc_token_url = "https://auth.test.com/token"
        config.oidc_issuer = None
        config.client_id = "test-client"
        config.client_secret = None
        config.refresh_token = "test-refresh-token"
        config.cached_access_token = None
        config.cached_access_token_expiry = 0.0
        config.organization = None
        config.insecure_skip_verify = False
        config.get_ssl_verify.return_value = True
        config.get_auth_ssl_verify.return_value = True
        return config
```

- [ ] **Step 4: Implement C2 + C3** in `resource_queries.py`.

Add after `_write_ca_data`:
```python
REFRESH_HINT = (
    "The Flight Control refresh token was rejected. Run `lab-env start` (or `flightctl login`) "
    "on the host, then retry."
)


class InvalidGrantError(AuthenticationError):
    """The token endpoint rejected the refresh token (OAuth error `invalid_grant`)."""


def _is_invalid_grant(resp: Any) -> bool:
    if resp.status_code not in (400, 401):
        return False
    try:
        return resp.json().get("error") == "invalid_grant"
    except (ValueError, AttributeError):
        return False
```

Replace `FlightControlClient.__init__` with:
```python
    def __init__(self, config: Optional[Configuration] = None):
        self.logger = logging.getLogger(__name__)
        self.config = config or Configuration()

        # Validate required configuration
        if not self.config.api_base_url:
            raise FlightControlError("API_BASE_URL not configured. Set environment variable or run 'flightctl login'")
        if not (self.config.oidc_token_url or self.config.oidc_issuer):
            raise FlightControlError("OIDC_TOKEN_URL not configured. Set environment variable or run 'flightctl login'")
        if not self.config.refresh_token:
            raise FlightControlError("REFRESH_TOKEN not configured. Set environment variable or run 'flightctl login'")

        self._token_lock = threading.Lock()
        self._access_token = None
        self._token_expiry = 0  # Epoch seconds
        self._refresh_token = self.config.refresh_token
        self._discovered_token_url: Optional[str] = None
        self._adopt_cached_token(self.config.cached_access_token, self.config.cached_access_token_expiry)

        # Private flightctl CLI config for run_console_command (never the user's ~/.config/flightctl)
        self.console_config_dir = Path(
            os.environ.get("FLIGHTCTL_MCP_CONSOLE_DIR", str(Path.home() / ".config" / "flightctl-mcp"))
        )
        self._console_token: Optional[str] = None

        self.logger.info("FlightControl client initialized for API: %s", self.config.api_base_url)
```

Replace `_get_access_token` (the whole method) with:
```python
    def _get_access_token(self) -> str:
        with self._token_lock:
            if self._access_token and time.time() < self._token_expiry - 60:
                self.logger.debug("Using cached access token")
                return self._access_token
            try:
                return self._refresh_access_token()
            except InvalidGrantError:
                self.logger.warning("Refresh token rejected; re-reading the flightctl client config once")
                if not self._reload_tokens_from_cli_config():
                    raise AuthenticationError(REFRESH_HINT)
                if self._access_token and time.time() < self._token_expiry - 60:
                    return self._access_token
                try:
                    return self._refresh_access_token()
                except InvalidGrantError:
                    raise AuthenticationError(REFRESH_HINT)

    def _adopt_cached_token(self, token: Optional[str], expiry: float) -> None:
        """Use an access token the CLI already holds, if it is valid for more than a minute."""
        if token and expiry and time.time() < expiry - 60:
            self._access_token = token
            self._token_expiry = expiry

    def _reload_tokens_from_cli_config(self) -> bool:
        """Pick up a newer `flightctl login` (lab-env runs one on every host boot). True if anything changed."""
        fresh = Configuration()
        if not fresh.refresh_token or fresh.refresh_token == self._refresh_token:
            return False
        self._refresh_token = fresh.refresh_token
        self._adopt_cached_token(fresh.cached_access_token, fresh.cached_access_token_expiry)
        return True

    def _token_url(self) -> str:
        """Token endpoint: explicit config, else OIDC discovery on the issuer, else the Keycloak layout."""
        if self.config.oidc_token_url:
            return self.config.oidc_token_url
        if self._discovered_token_url:
            return self._discovered_token_url
        issuer = self.config.oidc_issuer
        try:
            resp = requests.get(
                f"{issuer}/.well-known/openid-configuration",
                verify=self.config.get_auth_ssl_verify(),
                timeout=10,
            )
            resp.raise_for_status()
            url = resp.json()["token_endpoint"]
        except (requests.exceptions.RequestException, ValueError, KeyError) as e:
            url = f"{issuer}/protocol/openid-connect/token"
            self.logger.warning("OIDC discovery failed for %s (%s); falling back to %s", issuer, e, url)
        self._discovered_token_url = url
        return url

    def _refresh_access_token(self) -> str:
        """One refresh_token grant. Keeps a rotated refresh token. Raises InvalidGrantError on invalid_grant."""
        data = {"grant_type": "refresh_token", "refresh_token": self._refresh_token, "client_id": self.config.client_id}
        if self.config.client_secret:
            data["client_secret"] = self.config.client_secret
        now = time.time()
        self.logger.debug("Refreshing OIDC access token")
        try:
            resp = requests.post(
                self._token_url(),
                data=data,
                headers={"Content-Type": "application/x-www-form-urlencoded"},
                verify=self.config.get_auth_ssl_verify(),
                timeout=30,
            )
        except Exception as e:
            self.logger.error("Failed to refresh OIDC token: %s", e)
            raise AuthenticationError(f"Failed to refresh OIDC token: {e}")
        if _is_invalid_grant(resp):
            raise InvalidGrantError("Refresh token rejected (invalid_grant)")
        try:
            resp.raise_for_status()
            body = resp.json()
            access_token = body["access_token"]
        except requests.exceptions.HTTPError:
            self.logger.error("Token endpoint returned HTTP %s", resp.status_code)
            raise AuthenticationError(f"Failed to refresh OIDC token: HTTP {resp.status_code}")
        except (KeyError, ValueError) as e:
            raise AuthenticationError(f"Invalid OIDC token response: missing {e}")
        if not access_token or not isinstance(access_token, str):
            raise AuthenticationError("Invalid access token received from OIDC provider")
        if body.get("refresh_token"):
            self._refresh_token = body["refresh_token"]
        self._access_token = access_token
        self._token_expiry = now + int(body.get("expires_in", 3600))
        self.logger.info("Successfully refreshed OIDC access token")
        return access_token
```

- [ ] **Step 5: Run all tests**

Run: `.venv/bin/pytest test_flightctl_mcp.py test_fc14_compat.py -q 2>&1 | tail -5`
Expected: all pass. (Upstream `test_token_refresh_failure` sets `post.side_effect = Exception(...)` and still gets `AuthenticationError`.)

- [ ] **Step 6: Commit**

```bash
git add resource_queries.py test_flightctl_mcp.py test_fc14_compat.py && git commit -s -q -m "auth: OIDC discovery for the token endpoint; refresh-token lifecycle

Discover token_endpoint from {issuer}/.well-known/openid-configuration
(Keycloak layout as fallback). Start from the CLI's cached access token,
keep a rotated refresh token, and on invalid_grant re-read client.yaml
once before failing with a clear hint.

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>" && git push -q
```

---

### Task 4: C5 — org filter, single-device fetch, alias resolution

**Files:**
- Modify: `resource_queries.py` (`_query_resources`; new `get_device`, `resolve_device`; import `quote`)
- Modify: `test_fc14_compat.py` (append)

**Interfaces:**
- Consumes: `Configuration.organization`, `get_ssl_verify()`; `FlightControlClient._get_access_token()`.
- Produces: `get_device(name: str) -> Optional[Dict[str, Any]]` (None on 404), `resolve_device(name_or_alias: str) -> Dict[str, Any]` (raises `FlightControlError`), `org_id` param on every API call.

- [ ] **Step 1: Write the failing tests** — append to `test_fc14_compat.py`:

```python
DEVICE = {"metadata": {"name": "o1top", "labels": {"alias": "ushift-1"}}}


class TestOrgAndDeviceLookup:
    def test_queries_send_org_id(self):
        c = client_with_token_url(organization="org-1")
        with patch.object(c, "_get_access_token", return_value="t"), patch(
            "resource_queries.requests.get", return_value=response(200, {"items": []})
        ) as get:
            c.query_devices(label_selector="fleet=lab")
        assert get.call_args.kwargs["params"] == {"labelSelector": "fleet=lab", "org_id": "org-1"}
        assert get.call_args.kwargs["verify"] == "/tmp/api-ca.crt"

    def test_no_org_id_when_unset(self):
        c = client_with_token_url()
        with patch.object(c, "_get_access_token", return_value="t"), patch(
            "resource_queries.requests.get", return_value=response(200, {"items": []})
        ) as get:
            c.query_devices(label_selector="fleet=lab")
        assert get.call_args.kwargs["params"] == {"labelSelector": "fleet=lab"}

    def test_get_device_found_and_missing(self):
        c = client_with_token_url(organization="org-1")
        with patch.object(c, "_get_access_token", return_value="t"), patch(
            "resource_queries.requests.get", side_effect=[response(200, DEVICE), response(404, {})]
        ) as get:
            assert c.get_device("o1top") == DEVICE
            assert c.get_device("nosuch") is None
        assert get.call_args_list[0].args[0] == "https://fc.lab.local:3443/api/v1/devices/o1top"
        assert get.call_args_list[0].kwargs["params"] == {"org_id": "org-1"}

    def test_get_device_auth_error(self):
        c = client_with_token_url()
        with patch.object(c, "_get_access_token", return_value="t"), patch(
            "resource_queries.requests.get", return_value=response(401, {})
        ):
            with pytest.raises(AuthenticationError):
                c.get_device("o1top")

    def test_resolve_by_alias(self):
        c = client_with_token_url()
        with patch.object(c, "query_devices", return_value=[DEVICE]) as q, patch.object(c, "get_device") as g:
            assert c.resolve_device("ushift-1") is DEVICE
        q.assert_called_once_with(label_selector="alias=ushift-1", limit=2)
        g.assert_not_called()

    def test_resolve_by_name_when_no_alias_matches(self):
        c = client_with_token_url()
        with patch.object(c, "query_devices", return_value=[]), patch.object(c, "get_device", return_value=DEVICE) as g:
            assert c.resolve_device("o1top") is DEVICE
        g.assert_called_once_with("o1top")

    def test_resolve_ambiguous_alias(self):
        c = client_with_token_url()
        with patch.object(c, "query_devices", return_value=[DEVICE, DEVICE]):
            with pytest.raises(FlightControlError, match="more than one device"):
                c.resolve_device("ushift-1")

    def test_resolve_unknown(self):
        c = client_with_token_url()
        with patch.object(c, "query_devices", return_value=[]), patch.object(c, "get_device", return_value=None):
            with pytest.raises(FlightControlError, match="No device named or aliased 'ghost'"):
                c.resolve_device("ghost")

    def test_resolve_skips_alias_lookup_for_non_label_values(self):
        c = client_with_token_url()
        with patch.object(c, "query_devices") as q, patch.object(c, "get_device", return_value=None):
            with pytest.raises(FlightControlError):
                c.resolve_device("bad name!")
        q.assert_not_called()
```

- [ ] **Step 2: Run them to verify they fail**

Run: `.venv/bin/pytest test_fc14_compat.py -q -k OrgAndDevice 2>&1 | tail -5`
Expected: FAIL (`org_id` missing from params; `get_device` / `resolve_device` missing).

- [ ] **Step 3: Implement C5** in `resource_queries.py`.

Add to the imports: `from urllib.parse import quote`. Add after `InvalidGrantError`/`_is_invalid_grant`:
```python
# A Kubernetes-style label value; anything else can't be an alias, so skip the label lookup.
_LABEL_VALUE = re.compile(r"^[A-Za-z0-9]([-A-Za-z0-9_.]{0,61}[A-Za-z0-9])?$")
```

In `_query_resources`, inside the `while True:` loop after the `continue_token` param, add:
```python
            if self.config.organization:
                params["org_id"] = self.config.organization
```
and give the existing `requests.get(...)` call `timeout=30`:
```python
                resp = requests.get(url, headers=headers, params=params, verify=self.config.get_ssl_verify(), timeout=30)
```

Add these public methods after `query_resource_syncs`:
```python
    def get_device(self, name: str) -> Optional[Dict[str, Any]]:
        """Fetch one device by its generated name. Returns None if it doesn't exist."""
        url = f"{self.config.api_base_url}/api/v1/devices/{quote(name, safe='')}"
        headers = {"Authorization": f"Bearer {self._get_access_token()}"}
        params = {"org_id": self.config.organization} if self.config.organization else {}
        try:
            resp = requests.get(url, headers=headers, params=params, verify=self.config.get_ssl_verify(), timeout=30)
        except requests.exceptions.RequestException as e:
            raise APIError(f"Network error fetching device {name}: {e}")
        if resp.status_code == 404:
            return None
        if resp.status_code == 401:
            raise AuthenticationError(f"Authentication failed fetching device {name}")
        try:
            resp.raise_for_status()
            return resp.json()
        except requests.exceptions.HTTPError:
            raise APIError(f"Failed to fetch device {name}: HTTP {resp.status_code}", resp.status_code, resp.text)
        except ValueError as e:
            raise APIError(f"Invalid JSON for device {name}: {e}")

    def resolve_device(self, name_or_alias: str) -> Dict[str, Any]:
        """Find a device by its `alias` label (e.g. ushift-1) or by its generated name."""
        if _LABEL_VALUE.match(name_or_alias):
            matches = self.query_devices(label_selector=f"alias={name_or_alias}", limit=2)
            if len(matches) == 1:
                return matches[0]
            if len(matches) > 1:
                names = ", ".join(m["metadata"]["name"] for m in matches)
                raise FlightControlError(f"Alias '{name_or_alias}' matches more than one device: {names}")
        device = self.get_device(name_or_alias)
        if device is None:
            raise FlightControlError(f"No device named or aliased '{name_or_alias}'")
        return device
```

- [ ] **Step 4: Run all tests**

Run: `.venv/bin/pytest test_flightctl_mcp.py test_fc14_compat.py -q 2>&1 | tail -5`
Expected: all pass.

- [ ] **Step 5: Commit**

```bash
git add resource_queries.py test_fc14_compat.py && git commit -s -q -m "api: send org_id; add get_device and alias-aware resolve_device

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>" && git push -q
```

---

### Task 5: C4 — isolated, robust `run_command_on_device`; clean stdout

**Files:**
- Modify: `resource_queries.py` (replace `run_console_command`; new `_console_login`; module `OFFLINE_STATES`, `strip_cli_noise`, `format_console_result`; `import json`)
- Modify: `cli.py` (no stdout output)
- Modify: `main.py` (`run_command_on_device` docstring only)
- Modify: `test_flightctl_mcp.py` (the two upstream console tests)
- Modify: `test_fc14_compat.py` (append)

**Interfaces:**
- Consumes: `resolve_device()` (Task 4), `_get_access_token()` (Task 3), `console_config_dir` and `_console_token` (Task 3), `Configuration.organization`, `get_ssl_verify()`.
- Produces: `run_console_command(cli_path: str, device_name: str, command: str, timeout: int = 60, max_output: int = 65536) -> str` (same first three parameters as upstream, so `main.py`'s call is unchanged), `strip_cli_noise(stderr: str) -> str`, `format_console_result(returncode: int, stdout: str, stderr: str, max_output: int) -> str`, `OFFLINE_STATES: frozenset`.

- [ ] **Step 1: Write the failing tests** — first add `format_console_result, strip_cli_noise` to the `from resource_queries import (...)` list at the top of `test_fc14_compat.py`, then append:

```python
ONLINE = {"metadata": {"name": "o1top"}, "status": {"summary": {"status": "Online", "info": "ok"}}}
OFFLINE = {
    "metadata": {"name": "eh5t"},
    "status": {"summary": {"status": "Unknown", "info": "Device is disconnected"}},
}
NOISE = 'time="2026-11-25T16:05:16Z" level=info msg="no refresh token found, skipping token refresh"\n'


def completed(rc=0, out="", err=""):
    return subprocess.CompletedProcess(args=[], returncode=rc, stdout=out, stderr=err)


@pytest.fixture
def console_client(tmp_path):
    c = client_with_token_url(organization="org-1")
    c.console_config_dir = tmp_path / "fcmcp"
    return c


def run_console(c, side_effect, device=ONLINE, command="uptime", **kw):
    with patch.object(c, "resolve_device", return_value=device), patch.object(
        c, "_get_access_token", return_value="tok-1"
    ), patch("resource_queries.shutil.which", return_value="/usr/bin/flightctl"), patch(
        "resource_queries.subprocess.run", side_effect=side_effect
    ) as run:
        out = c.run_console_command("/usr/bin/flightctl", "ushift-1", command, **kw)
    return out, run


class TestConsole:
    def test_login_then_console_with_private_config_dir(self, console_client):
        seen = {}

        def fake_run(cmd, **kw):
            if cmd[1] == "login":
                cred = Path(cmd[cmd.index("--credentials-file") + 1])
                seen["cred"] = json.loads(cred.read_text())
                seen["mode"] = cred.stat().st_mode & 0o777
            return completed(0, "up 6:38\n", NOISE)

        out, run = run_console(console_client, fake_run, command="oc get pods -A | wc -l")
        d = str(console_client.console_config_dir)
        login, console = run.call_args_list[0].args[0], run.call_args_list[1].args[0]
        assert login == [
            "/usr/bin/flightctl", "login", "https://fc.lab.local:3443",
            "--config-dir", d, "--credentials-file", f"{d}/credentials.json",
            "--certificate-authority", "/tmp/api-ca.crt", "--org", "org-1",
        ]
        assert console == [
            "/usr/bin/flightctl", "console", "device/o1top", "--config-dir", d, "--notty",
            "--org", "org-1", "--", "sh", "-c", "oc get pods -A | wc -l",
        ]
        assert seen == {"cred": {"token": "tok-1"}, "mode": 0o600}
        assert not (console_client.console_config_dir / "credentials.json").exists()
        assert console_client.console_config_dir.stat().st_mode & 0o777 == 0o700
        assert "tok-1" not in " ".join(login + console)
        assert out == "up 6:38"

    def test_login_only_when_token_changes(self, console_client):
        run_console(console_client, lambda cmd, **kw: completed(0, "x"))
        _, run = run_console(console_client, lambda cmd, **kw: completed(0, "x"))
        assert run.call_count == 1
        assert run.call_args.args[0][1] == "console"

    def test_offline_device_refused_before_console(self, console_client):
        with patch.object(console_client, "resolve_device", return_value=OFFLINE), patch(
            "resource_queries.shutil.which", return_value="/usr/bin/flightctl"
        ), patch("resource_queries.subprocess.run") as run:
            with pytest.raises(FlightControlError, match="is Unknown: Device is disconnected.*last-known status"):
                console_client.run_console_command("/usr/bin/flightctl", "ushift-3", "uptime")
        run.assert_not_called()

    def test_nonzero_exit_returns_code_and_streams(self, console_client):
        def fake_run(cmd, **kw):
            return completed(0) if cmd[1] == "login" else completed(3, "out\n", NOISE + "err\n")

        out, _ = run_console(console_client, fake_run)
        assert out == "exit code: 3\n--- stdout ---\nout\n--- stderr ---\nerr"

    def test_timeout(self, console_client):
        def fake_run(cmd, **kw):
            if cmd[1] == "console":
                raise subprocess.TimeoutExpired(cmd, kw["timeout"])
            return completed(0)

        with pytest.raises(FlightControlError, match="timed out after 5s"):
            run_console(console_client, fake_run, timeout=5)

    def test_login_failure_cleans_up_credentials(self, console_client):
        def fake_run(cmd, **kw):
            raise subprocess.CalledProcessError(1, cmd, stderr=NOISE + "Error: unauthorized\n")

        with pytest.raises(FlightControlError, match="Failed to login to flightctl console: Error: unauthorized"):
            run_console(console_client, fake_run)
        assert not (console_client.console_config_dir / "credentials.json").exists()

    def test_empty_command_rejected(self, console_client):
        with patch("resource_queries.shutil.which", return_value="/usr/bin/flightctl"):
            with pytest.raises(FlightControlError, match="Command cannot be empty"):
                console_client.run_console_command("/usr/bin/flightctl", "ushift-1", "  ")


class TestConsoleHelpers:
    def test_strip_cli_noise(self):
        assert strip_cli_noise(NOISE + "real error\n" + 'time="t" level=debug msg="b"\n') == "real error\n"

    def test_clean_success_is_just_stdout(self):
        assert format_console_result(0, "hello\n", "", max_output=100) == "hello"

    def test_output_cap(self):
        assert format_console_result(0, "a" * 100, "", max_output=10) == "a" * 10 + "\n[... truncated: 90 more bytes]"


class TestCliStdoutClean:
    def test_skip_existing_prints_nothing(self, capsys):
        from cli import FlightctlCLI

        with patch("cli.shutil.which", return_value="/usr/bin/flightctl"):
            FlightctlCLI("https://api.test.com").download()
        assert capsys.readouterr().out == ""
```

- [ ] **Step 2: Run them to verify they fail**

Run: `.venv/bin/pytest test_fc14_compat.py -q -k "Console or Cli" 2>&1 | tail -5`
Expected: FAIL (import error for `format_console_result` / `strip_cli_noise` first).

- [ ] **Step 3: Implement C4** in `resource_queries.py`.

Add `import json` to the imports. Add after `_LABEL_VALUE`:
```python
# Device summary states in which a console session can't work.
OFFLINE_STATES = frozenset({"Unknown", "Offline", "PoweredOff"})

_CLI_NOISE = re.compile(r'^time="[^"]*" level=(trace|debug|info) ')


def strip_cli_noise(stderr: str) -> str:
    """Drop the flightctl CLI's own info/debug log lines, keep everything else."""
    return "".join(line for line in stderr.splitlines(keepends=True) if not _CLI_NOISE.match(line))


def format_console_result(returncode: int, stdout: str, stderr: str, max_output: int) -> str:
    """Plain stdout on a clean success; otherwise exit code plus both streams. Each stream capped."""

    def cap(text: str) -> str:
        data = text.encode()
        if len(data) <= max_output:
            return text
        return data[:max_output].decode(errors="ignore") + f"\n[... truncated: {len(data) - max_output} more bytes]"

    out, err = stdout.rstrip("\n"), stderr.rstrip("\n")
    if returncode == 0 and not err.strip():
        return cap(out)
    return "\n".join([f"exit code: {returncode}", "--- stdout ---", cap(out), "--- stderr ---", cap(err)])
```

Replace the whole `run_console_command` method with:
```python
    def run_console_command(
        self, cli_path: str, device_name: str, command: str, timeout: int = 60, max_output: int = 64 * 1024
    ) -> str:
        """
        Run a shell command on a device through `flightctl console` and return its output.

        The device can be given by its `alias` label or its generated name. The CLI runs with a
        private config dir (self.console_config_dir), so the user's own `flightctl login` is never
        touched. The command runs under `sh -c` as the device's `flightctl-console` user.
        """
        if not shutil.which(cli_path):
            raise FlightControlError("flightctl CLI not found. Please ensure it's installed and in PATH.")
        if not device_name or not device_name.strip():
            raise FlightControlError("Device name cannot be empty")
        if not command or not command.strip():
            raise FlightControlError("Command cannot be empty")

        device = self.resolve_device(device_name.strip())
        name = device["metadata"]["name"]
        summary = (device.get("status") or {}).get("summary") or {}
        state = summary.get("status")
        if state in OFFLINE_STATES:
            raise FlightControlError(
                f"Device '{device_name}' ({name}) is {state}: {summary.get('info') or 'no details'}. "
                "Commands need a connected device; its last-known status is still available through query_devices."
            )

        self._console_login(cli_path, self._get_access_token())
        cmd = [cli_path, "console", f"device/{name}", "--config-dir", str(self.console_config_dir), "--notty"]
        if self.config.organization:
            cmd += ["--org", self.config.organization]
        cmd += ["--", "sh", "-c", command]

        self.logger.info("Running console command on device %s (%s): %s", device_name, name, command)
        try:
            result = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        except subprocess.TimeoutExpired:
            raise FlightControlError(f"Command timed out after {timeout}s on device '{device_name}'")
        except OSError as e:
            raise FlightControlError(f"Failed to run flightctl console: {e}")
        return format_console_result(result.returncode, result.stdout, strip_cli_noise(result.stderr), max_output)

    def _console_login(self, cli_path: str, access_token: str) -> None:
        """Log the private CLI config in with our access token; only when the token changed."""
        if access_token == self._console_token:
            return
        conf_dir = self.console_config_dir
        conf_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
        os.chmod(conf_dir, 0o700)
        cred = conf_dir / "credentials.json"
        fd = os.open(cred, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as f:
            json.dump({"token": access_token}, f)

        cmd = [cli_path, "login", self.config.api_base_url, "--config-dir", str(conf_dir), "--credentials-file", str(cred)]
        verify = self.config.get_ssl_verify()
        if verify is False:
            cmd.append("--insecure-skip-tls-verify")
        elif isinstance(verify, str):
            cmd += ["--certificate-authority", verify]
        if self.config.organization:
            cmd += ["--org", self.config.organization]
        try:
            subprocess.run(cmd, check=True, capture_output=True, text=True, timeout=60)
        except subprocess.CalledProcessError as e:
            raise FlightControlError(f"Failed to login to flightctl console: {strip_cli_noise(e.stderr or '').strip()}")
        except subprocess.TimeoutExpired:
            raise FlightControlError("Timed out logging in to flightctl console")
        finally:
            cred.unlink(missing_ok=True)
        self._console_token = access_token
```

- [ ] **Step 4: Make `cli.py` silent on stdout.** Add `import logging` and replace the `print(...)` line and both `subprocess.run` calls in `download()`:

```python
        existing_cli = shutil.which("flightctl")
        if existing_cli:
            logging.getLogger(__name__).info("flightctl CLI already available at %s, skipping download", existing_cli)
            self.cli_path = existing_cli
            return
```
```python
            subprocess.run(["curl", "-kfLo", tar_path, cli_url], check=True, capture_output=True)
            subprocess.run(["tar", "-xf", tar_path, "-C", tmpdir], check=True, capture_output=True)
```
(stdout belongs to the MCP stdio protocol; `tar -v` and `print` would corrupt it.)

- [ ] **Step 5: Update the `main.py` docstring** of `run_command_on_device` (signature and body unchanged):

```python
    """
    Runs a Linux shell command on a device through the Flight Control console and returns its output.

    The command runs as `sh -c '<command>'` (pipes and quotes work) through
    `flightctl console device/<name>`, which reaches the device over its agent's outbound
    connection to Flight Control - no direct network access to the device is needed.

    Args:
        device_name (str): The device's alias (e.g. "ushift-1") or its generated name.
        command (str): The shell command to run.

    The command runs as the `flightctl-console` user, which has passwordless sudo. Use sudo for
    anything privileged, for example:
    - `sudo oc get pods -A --kubeconfig /var/lib/microshift/resources/kubeadmin/kubeconfig`
    - `sudo journalctl -u microshift -n 50 --no-pager`
    - `sudo journalctl -u flightctl-agent -n 50 --no-pager`
    - `sudo bootc status`

    Returns:
        str: stdout on success. If the command exits non-zero or writes to stderr, the result is
        "exit code: N", then "--- stdout ---" and "--- stderr ---" sections. Each stream is capped
        at 64 KiB; the command times out after 60 s.

    If the device is offline, the tool says so instead of running anything; use query_devices for
    its last-known status.
    """
```

- [ ] **Step 6: Adjust the two upstream console tests** in `test_flightctl_mcp.py` (they predate alias resolution and the private config dir):

```python
    @patch("resource_queries.subprocess.run")
    def test_console_command_success(self, mock_run, client, tmp_path):
        """Test successful console command execution."""
        mock_result = Mock()
        mock_result.returncode = 0
        mock_result.stdout = "command output"
        mock_result.stderr = ""
        mock_run.return_value = mock_result
        client.console_config_dir = tmp_path
        device = {"metadata": {"name": "test-device"}, "status": {"summary": {"status": "Online"}}}

        with patch.object(client, "_get_access_token", return_value="valid-token"), patch.object(
            client, "resolve_device", return_value=device
        ):
            with patch("resource_queries.shutil.which", return_value="/usr/bin/flightctl"):
                result = client.run_console_command("/usr/bin/flightctl", "test-device", "ps aux")

        assert result == "command output"
        assert mock_run.call_count == 2  # login + command

    @patch("resource_queries.subprocess.run")
    def test_console_command_failure(self, mock_run, client, tmp_path):
        """Test console command execution failure."""
        import subprocess

        mock_run.side_effect = subprocess.CalledProcessError(1, ["flightctl"], stderr="Command failed")
        client.console_config_dir = tmp_path
        device = {"metadata": {"name": "test-device"}, "status": {"summary": {"status": "Online"}}}

        with patch.object(client, "_get_access_token", return_value="valid-token"), patch.object(
            client, "resolve_device", return_value=device
        ):
            with patch("resource_queries.shutil.which", return_value="/usr/bin/flightctl"):
                with pytest.raises(FlightControlError, match="Failed to login"):
                    client.run_console_command("/usr/bin/flightctl", "test-device", "ps aux")
```

- [ ] **Step 7: Run all tests**

Run: `.venv/bin/pytest test_flightctl_mcp.py test_fc14_compat.py -q 2>&1 | tail -5`
Expected: all pass, 2 skipped. Paste the summary line into the log later (spec §7 test 8).

- [ ] **Step 8: Commit**

```bash
git add resource_queries.py cli.py main.py test_flightctl_mcp.py test_fc14_compat.py && git commit -s -q -m "console: private CLI config, sh -c, alias, offline check, cap and timeout

run_command_on_device no longer overwrites ~/.config/flightctl: it logs a
private --config-dir in with a credentials file (no token in argv), and
runs 'flightctl console device/<name> --notty -- sh -c <cmd>'. Resolves
aliases, refuses offline devices, returns exit code and both streams,
caps output and times out. cli.py no longer writes to stdout, which
would corrupt the stdio transport.

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>" && git push -q
```

---

### Task 6: Host runtime — install, wrapper, live check

**Files:**
- Create (lab repo): `host/mcp/flightctl-mcp-stdio`, `host/mcp/install.sh`, `host/mcp/README.md`
- Modify (fork): `README.md`

**Interfaces:**
- Consumes: branch `fc-1.4-compat` pushed to `https://github.com/eslutsky/flightctl-mcp.git`.
- Produces: `/usr/local/bin/flightctl-mcp-stdio` on the host (stdio MCP server, no args), venv at `/var/lib/lab/mcp/flightctl-mcp/.venv`.

- [ ] **Step 1: Write the wrapper** `~/dev/microshift-fleet-mcp/host/mcp/flightctl-mcp-stdio`:

```sh
#!/bin/sh
# flightctl-mcp (fork eslutsky/flightctl-mcp, branch fc-1.4-compat) over stdio.
# Started by Claude Code on the laptop: ssh -T lab-metal /usr/local/bin/flightctl-mcp-stdio
# stdout is the MCP protocol; the server logs to /tmp/flightctl-mcp/flightctl-mcp.log.
cd /var/lib/lab/mcp/flightctl-mcp || exit 1
MCP_TRANSPORT=stdio exec .venv/bin/python main.py
```

- [ ] **Step 2: Write the installer** `~/dev/microshift-fleet-mcp/host/mcp/install.sh`:

```bash
#!/usr/bin/env bash
# Install or update flightctl-mcp on the lab host. Run as ec2-user from the synced repo:
#   bash /var/lib/lab/build/repo/host/mcp/install.sh
set -euo pipefail
REPO=${FLIGHTCTL_MCP_REPO:-https://github.com/eslutsky/flightctl-mcp.git}
BRANCH=${FLIGHTCTL_MCP_BRANCH:-fc-1.4-compat}
DIR=/var/lib/lab/mcp/flightctl-mcp
HERE=$(cd "$(dirname "$0")" && pwd)

rpm -q python3.12 >/dev/null || sudo dnf -y -q --disablerepo=microshift-built install python3.12
sudo install -d -o "$(id -un)" -g "$(id -gn)" /var/lib/lab/mcp
if [ -d "$DIR/.git" ]; then
  git -C "$DIR" fetch -q origin "$BRANCH"
  git -C "$DIR" checkout -q -B "$BRANCH" "origin/$BRANCH"   # deploy-only clone: always match the remote
else
  git clone -q -b "$BRANCH" "$REPO" "$DIR"
fi
[ -x "$DIR/.venv/bin/python" ] || python3.12 -m venv "$DIR/.venv"
"$DIR/.venv/bin/pip" install -q --upgrade pip
"$DIR/.venv/bin/pip" install -q -r "$DIR/requirements.txt"
sudo install -m 755 "$HERE/flightctl-mcp-stdio" /usr/local/bin/flightctl-mcp-stdio
echo "flightctl-mcp $(git -C "$DIR" rev-parse --short HEAD) installed; wrapper /usr/local/bin/flightctl-mcp-stdio"
```

- [ ] **Step 3: Sync and install**

```bash
cd ~/dev/microshift-fleet-mcp && chmod +x host/mcp/install.sh host/mcp/flightctl-mcp-stdio
rsync -a --exclude .git ~/dev/microshift-fleet-mcp/ lab-metal:/var/lib/lab/build/repo/
ssh lab-metal 'bash /var/lib/lab/build/repo/host/mcp/install.sh'
```
Expected: last line `flightctl-mcp <sha> installed; wrapper /usr/local/bin/flightctl-mcp-stdio`.

- [ ] **Step 4: Record the dependency versions**

```bash
ssh lab-metal '/var/lib/lab/mcp/flightctl-mcp/.venv/bin/pip freeze | grep -iE "^(fastmcp|mcp|requests|httpx|pyyaml|pydantic)=="'
```
Note them in the log. Pin in the fork's `requirements.txt` only if something is broken.

- [ ] **Step 5: stdio handshake on the host**

```bash
ssh lab-metal 'printf "%s\n" "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"clientInfo\":{\"name\":\"smoke\",\"version\":\"0\"}}}" | timeout 30 /usr/local/bin/flightctl-mcp-stdio | head -c 300; echo'
```
Expected: one JSON line starting `{"jsonrpc":"2.0","id":1,"result":{` with `serverInfo`. Anything before it on stdout is a bug (fix it, don't work around it).

- [ ] **Step 6: Live integration run**

```bash
ssh lab-metal 'cd /var/lib/lab/mcp/flightctl-mcp && .venv/bin/python test_live_instance.py 2>&1 | tail -20'
```
Expected: connectivity ✅, device/fleet/event queries ✅. The script's console step uses upstream's sample device name; a "No device named or aliased" error there is fine. Real console checks are in Task 7.

- [ ] **Step 7: Fork README section** — append to `~/dev/flightctl-mcp/README.md`:

```markdown
## Flight Control 1.4 compatibility (fork `eslutsky/flightctl-mcp`, branch `fc-1.4-compat`)

- Reads the `client.yaml` that `flightctl login` 1.4 writes: `service.certificate-authority-data`,
  `organization`, and the embedded `AuthProvider` (`issuer`, `clientId`, `ca-file`).
- Finds the token endpoint with OIDC discovery (`{issuer}/.well-known/openid-configuration`);
  works with the Flight Control PAM issuer. Keycloak URLs still work.
- Starts from the CLI's cached access token, keeps rotated refresh tokens, and re-reads `client.yaml`
  once if the refresh token is rejected.
- `run_command_on_device` uses its own CLI config dir (`~/.config/flightctl-mcp`, or
  `FLIGHTCTL_MCP_CONSOLE_DIR`), so it never overwrites your `flightctl login`. It accepts device
  aliases, refuses offline devices, runs the command under `sh -c`, and returns exit code + stdout/stderr
  (capped at 64 KiB, 60 s timeout).
- Sends `org_id` on API calls when `organization` is set.
```

- [ ] **Step 8: Commit both repos**

```bash
cd ~/dev/flightctl-mcp && git add README.md && git commit -s -q -m "docs: describe the FC 1.4 compatibility changes

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>" && git push -q
cd ~/dev/microshift-fleet-mcp && git add host/mcp && git commit -q -m "host/mcp: flightctl-mcp installer and stdio wrapper

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>" && git push -q
ssh lab-metal 'bash /var/lib/lab/build/repo/host/mcp/install.sh'   # picks up the README commit
```

---

### Task 7: Laptop config and smoke tests (spec §7)

**Files:**
- Create (lab repo): `.mcp.json`, `host/mcp/smoke_session.py`, `host/mcp/README.md`

**Interfaces:**
- Consumes: `/usr/local/bin/flightctl-mcp-stdio` on the host; the `lab-metal` ssh alias; tool names `query_devices`, `query_events`, `run_command_on_device` (Claude Code exposes them as `mcp__flightctl__<tool>`).

- [ ] **Step 1: Write `.mcp.json`** in `~/dev/microshift-fleet-mcp`:

```json
{
  "mcpServers": {
    "flightctl": {
      "command": "ssh",
      "args": ["-T", "lab-metal", "/usr/local/bin/flightctl-mcp-stdio"]
    }
  }
}
```

- [ ] **Step 2: Smoke 1 — connected**

```bash
cd ~/dev/microshift-fleet-mcp && claude mcp list 2>&1 | grep -i flightctl
```
Expected: `flightctl: ssh -T lab-metal /usr/local/bin/flightctl-mcp-stdio - ✓ Connected`. If it says the project server needs approval, ask the user to run `claude` once in this directory and approve it. Steps 3–6 don't depend on that (they use `--mcp-config`).

- [ ] **Step 3: Smoke 2 and 3 — fleet and events**

```bash
cd ~/dev/microshift-fleet-mcp
claude -p --mcp-config .mcp.json --strict-mcp-config --allowedTools "mcp__flightctl__query_devices" \
  "Use query_devices with label_selector fleet=lab. Reply only with a table: alias, generated name (first 12 chars), summary status."
claude -p --mcp-config .mcp.json --strict-mcp-config --allowedTools "mcp__flightctl__query_events" \
  "Use query_events with limit 10. Reply with one line per event: time, involved object, reason."
```
Expected: 3 rows `ushift-1/2/3`, `Online`; 10 event lines.

- [ ] **Step 4: Smoke 4 and 5 — commands on a device, host login intact**

```bash
cd ~/dev/microshift-fleet-mcp
claude -p --mcp-config .mcp.json --strict-mcp-config --allowedTools "mcp__flightctl__run_command_on_device" \
  "Run uptime on ushift-1 with run_command_on_device. Reply with the raw output only."
claude -p --mcp-config .mcp.json --strict-mcp-config --allowedTools "mcp__flightctl__run_command_on_device" \
  "On ushift-1, run: sudo oc get pods -A --kubeconfig /var/lib/microshift/resources/kubeadmin/kubeconfig . Reply with the count of pods and how many are Running."
ssh lab-metal 'flightctl get devices >/dev/null && echo host-login-intact; ls -ld ~/.config/flightctl-mcp; ls ~/.config/flightctl-mcp'
```
Expected: an `up …` line; `9 pods, 9 Running`; `host-login-intact`; `drwx------ … flightctl-mcp` containing `client.yaml` only (no `credentials.json`).

- [ ] **Step 5: Smoke 6 — offline device**

```bash
ssh lab-metal 'sudo virsh shutdown ushift-3'
# wait until Flight Control stops reporting it Online (poll every 30 s, give up after 15 min)
ssh lab-metal 'for i in $(seq 30); do s=$(flightctl get devices -l alias=ushift-3 -o json | python3 -c "import json,sys; print(json.load(sys.stdin)[\"items\"][0][\"status\"][\"summary\"][\"status\"])"); echo "$(date +%T) $s"; [ "$s" != Online ] && break; sleep 30; done'
cd ~/dev/microshift-fleet-mcp
claude -p --mcp-config .mcp.json --strict-mcp-config --allowedTools "mcp__flightctl__run_command_on_device,mcp__flightctl__query_devices" \
  "Run uptime on ushift-3. If that fails, show ushift-3's last-known summary status from query_devices. Quote the tool's error message verbatim."
ssh lab-metal 'sudo virsh start ushift-3'
```
Expected: the tool error says `Device 'ushift-3' (eh5t…) is <state>: …`, and the last-known status is answered. **Record the state string Flight Control actually used.** If it is not in `OFFLINE_STATES` (`Unknown`, `Offline`, `PoweredOff`), the console attempt fails with a CLI error instead: add the observed value to `OFFLINE_STATES` in the fork (with a test case in `test_offline_device_refused_before_console` via `pytest.mark.parametrize`), commit, push, rerun `install.sh` and repeat this step. Afterwards wait for ushift-3 to be `Online` again (`ssh lab-metal lab-env status`).

- [ ] **Step 6: Smoke 7 — one session across a host re-login.** Write `~/dev/microshift-fleet-mcp/host/mcp/smoke_session.py`:

```python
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
```

Run:
```bash
rsync -a --exclude .git ~/dev/microshift-fleet-mcp/ lab-metal:/var/lib/lab/build/repo/
ssh lab-metal '/var/lib/lab/mcp/flightctl-mcp/.venv/bin/python /var/lib/lab/build/repo/host/mcp/smoke_session.py'
ssh lab-metal 'flightctl get devices >/dev/null && echo host-login-intact'
```
Expected: `PASS: same session works across a host re-login`; `host-login-intact`.

- [ ] **Step 7: Smoke 8** — already run in Task 5 Step 7 (unit tests). Rerun once on the final fork HEAD:

```bash
cd ~/dev/flightctl-mcp && git pull -q && .venv/bin/pytest test_flightctl_mcp.py test_fc14_compat.py -q 2>&1 | tail -2
```

- [ ] **Step 8: `host/mcp/README.md`** (lab repo):

```markdown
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
```

- [ ] **Step 9: Commit**

```bash
cd ~/dev/microshift-fleet-mcp && git add .mcp.json host/mcp && git commit -q -m "MCP: .mcp.json for Claude Code over ssh; session smoke test; host/mcp README

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>" && git push -q
```

---

### Task 8: Documentation and logging (spec §8)

**Files (vault `/home/eslutsky/Documents/vault/Redhat/shift-week/2026-11-30/`):**
- Modify: `setup-log.md`, `flow.md`, `lab-operations.md`, `TODO.md`
- Modify (lab repo): `docs/superpowers/specs/2026-11-25-mcp-tooling-design.md` (status line)

- [ ] **Step 1: `setup-log.md`** — one section per task already logged (Tasks 1–7). Add a closing entry: the smoke-test table (8 rows: test, result, evidence), fork HEAD SHA, lab repo SHA, dependency versions from Task 6 Step 4, the offline state string from Task 7 Step 5, and anything that deviated from the plan.

- [ ] **Step 2: `flow.md`** — add `### 2.10 MCP server and AI client` after §2.9, containing:
  - one paragraph: Claude Code on the laptop → `ssh -T lab-metal /usr/local/bin/flightctl-mcp-stdio` → fork on `fc-1.4-compat` → FC API `:3443` for fleet questions, FC console for in-device commands (`flightctl-console` user + `sudo`)
  - the reproducible commands: `rsync … && ssh lab-metal 'bash /var/lib/lab/build/repo/host/mcp/install.sh'`, then `claude mcp list` in the lab repo
  - a 3-row table of example questions with the tool each one used (from Task 7)
  - replace the §3 Mon `_TBD:_` line's MCP part with a link to §2.10.

- [ ] **Step 3: `lab-operations.md`** — add under "After starting the instance":

```markdown
**MCP (Claude Code on the laptop):** nothing to start on the host; the server is launched per session over ssh. After a host start, run `status.sh` (refreshes the `lab-metal` alias to the new IP), then `/mcp` → reconnect `flightctl` in Claude Code. If tools fail with "refresh token was rejected", run `ssh lab-metal sudo lab-env start` (re-runs `flightctl login`) and retry.
```
and a troubleshooting row: `flightctl MCP server failed to connect` → host stopped or IP changed: run `status.sh`, then `/mcp`; server log `/tmp/flightctl-mcp/flightctl-mcp.log` on the host.

- [ ] **Step 4: `TODO.md`** — tick the Tooling item (`- [x] **Tooling:** …`) and append `Done 2026-11-25: [[flow#2.10 MCP server and AI client]].`

- [ ] **Step 5: Spec status** — set the spec's status line to `- **Status:** implemented 2026-11-25 (fork <sha>, lab repo <sha>)`, commit and push the lab repo:

```bash
cd ~/dev/microshift-fleet-mcp && git add docs && git commit -q -m "spec: MCP tooling implemented

Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>" && git push -q
```
