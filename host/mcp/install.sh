#!/usr/bin/env bash
# Install or update flightctl-mcp on the lab host. Run as ec2-user from the synced repo:
#   bash /var/lib/lab/build/repo/host/mcp/install.sh
set -euo pipefail
REPO=${FLIGHTCTL_MCP_REPO:-https://github.com/eslutsky/flightctl-mcp.git}
BRANCH=${FLIGHTCTL_MCP_BRANCH:-microshift-tools}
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
