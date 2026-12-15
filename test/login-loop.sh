#!/bin/sh
# login-loop.sh <seconds> <out>: real logins (ZITADEL's session API, a
# password check, through Caddy) once a second, the way a client with two
# A records behaves: node a first, node b when a doesn't answer. Writes one
# line per attempt: "<epoch> <node> <http code>" and a summary. Runs in
# client-admin (inside the admin allowlist: the session API is admin-only).
# Needs /tmp/pat (the login-client token) and /tmp/login.json (the body).
end=$(( $(date +%s) + $1 )); out=$2
: > "$out"
while [ "$(date +%s)" -lt "$end" ]; do
  for n in 11 12; do
    c=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 --cacert /pki/web-ca.crt \
      --resolve "id.zitadel.test:443:192.0.2.$n" -H "Authorization: Bearer $(cat /tmp/pat)" \
      -H 'Content-Type: application/json' --data @/tmp/login.json https://id.zitadel.test/v2/sessions)
    [ "$c" = 000 ] && continue
    break
  done
  echo "$(date +%s) $n $c" >> "$out"
  sleep 1
done
total=$(wc -l < "$out"); ok=$(grep -c ' 201$' "$out")
echo "logins: $total, created: $ok, failed: $((total - ok))"
