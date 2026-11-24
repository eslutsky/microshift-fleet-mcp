#!/usr/bin/env bash
# Usage: render-kickstart.sh <hostname> <image-ref> <pull-secret> <fc-config.yaml> <ssh-pubkey> > ks.cfg
set -euo pipefail
host=$1 image=$2 ps=$3 fc=$4 key=$5
tmpl="$(dirname "$0")/kickstart.ks.tmpl"
python3 -I - "$tmpl" "$host" "$image" "$ps" "$fc" "$key" <<'PY'
import sys
tmpl, host, image, ps, fc, key = sys.argv[1:]
s = open(tmpl).read()
s = (s.replace("@HOSTNAME@", host).replace("@IMAGE_REF@", image)
      .replace("@REGISTRY@", image.split("/")[0])
      .replace("@SSH_PUBKEY@", open(key).read().strip())
      .replace("@PULL_SECRET@", open(ps).read().strip())
      .replace("@FC_CONFIG@", open(fc).read().rstrip()))
sys.stdout.write(s)
PY
