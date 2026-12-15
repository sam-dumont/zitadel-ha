#!/bin/bash
# zitadel-caddy-allow <node.json> <state dir>: prints Caddy's matchers for
# requests from addresses outside the admin allowlist: @refused (anything
# outside the public paths) and @refused_write (the public asset paths with
# anything but GET or HEAD: uploads are admin work). DNS names are resolved
# now; one that doesn't resolve keeps its last addresses for a day (kept in
# the state dir), so a resolver hiccup doesn't lock the admins out and a
# name that's gone stops opening the door.
set -euo pipefail
trap 'echo "zitadel-caddy-allow: stopped at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR
node=$1 st=$2
allowed=$(
  printf 'not remote_ip 127.0.0.1/32'
  jq -r '.admin_cidrs[]' "$node" | while read -r c; do printf ' %s' "$c"; done
  for n in $(jq -r '.admin_dns_names[]' "$node"); do
    f="$st/dns-$n"
    if ips=$(getent ahosts "$n" | awk '{print $1}' | sort -u) && [ -n "$ips" ]; then
      echo "$ips" > "$f"
    elif [ -f "$f" ] && [ -n "$(find "$f" -mmin +1440)" ]; then
      : > "$f"
    fi
    if [ -s "$f" ]; then
      while read -r ip; do
        case "$ip" in *:*) printf ' %s/128' "$ip" ;; *) printf ' %s/32' "$ip" ;; esac
      done < "$f"
    fi
  done
)
echo "# Written by zitadel-ops: what isn't the login flow, from anyone else, gets 403."
echo "@refused {"
printf '\tnot path'; jq -r '.public_paths[]' "$node" | while read -r p; do printf ' %s' "$p"; done; echo
printf '\t%s\n' "$allowed"
echo "}"
echo "@refused_write {"
printf '\tpath /assets/*\n\tnot method GET HEAD\n'
printf '\t%s\n' "$allowed"
echo "}"
