#!/bin/bash
# One-node Garage for the lab: layout, the two buckets, one key with access
# to both: the key gen-secrets.sh chose (out/garage-key.json).
set -euo pipefail
cd "$(dirname "$0")"
g() { docker compose -f out/compose.lab.yaml exec -T garage /garage "$@"; }
for _ in $(seq 1 30); do g status >/dev/null 2>&1 && break; sleep 1; done
id=$(g status 2>/dev/null | awk '/^[0-9a-f]{16}/ {print $1; exit}')
g layout assign -z lab -c 1G "$id" >/dev/null 2>&1 || true
g layout apply --version 1 >/dev/null 2>&1 || true
for b in repo1 repo2; do g bucket create "$b" >/dev/null 2>&1 || true; done
g key import --yes -n lab-key "$(jq -r .access_key out/garage-key.json)" "$(jq -r .secret_key out/garage-key.json)" >/dev/null 2>&1 || true
kid=$(jq -r .access_key out/garage-key.json)
for b in repo1 repo2; do g bucket allow --read --write --owner "$b" --key "$kid" >/dev/null; done
echo "garage ready: buckets repo1, repo2"
