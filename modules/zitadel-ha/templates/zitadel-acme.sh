#!/bin/bash
# zitadel-acme: this node's own certificate by ACME HTTP-01 with lego (pinned
# image, no capabilities), for two names: the domain and this node's own
# name (zitadel-a.<domain>). The pair is this node's alone, so each node's
# renewals count against their own Let's Encrypt limit (5 identical name
# sets a week) and outside checks can reach one node by name. lego's `run`
# gets the certificate or renews it when due; daily, and at every converge
# run until one exists.
#
# lego writes the token to a webroot that Caddy serves on port 80; the
# domain's A records name both nodes, so Let's Encrypt may ask the other
# node, whose Caddy fetches a token it doesn't have from here over
# WireGuard. No DNS key on the node. Only once the runtime key says
# acme_enabled (the records exist: no early lookup gets cached as missing).
#
# A failure backs off (10 minutes, doubling, at most 6 hours), so a missing
# record or a dead peer never hammers the ACME server; --force skips the
# wait. A renewal while the other node is down can fail on the domain (Let's
# Encrypt may ask the dead node): the 30-day margin covers the retries.
#
# A rebuilt node doesn't ask again: lego's account and the certificate go to
# the backup bucket (acme.json .store: the first HTTPS pgBackRest repo,
# tls/<node>/lego.tar.enc, aes-256-cbc with the pgBackRest cipher: no
# plaintext in the bucket) after every issue or renewal, and a node without
# a certificate restores them first. It keeps the copy only when it is for
# both names, matches its key and has more than 30 days left (lego's
# renewal margin, so lego then leaves it alone); otherwise it issues, with
# the restored account when there is one. Each path logs one line.
set -euo pipefail
trap 'echo "zitadel-acme: stopped at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR
cfg=/etc/zitadel/acme.json
[ "$(jq -r .mode "$cfg")" = acme ] || exit 0
[ "$(cat /etc/zitadel/acme-enabled 2>/dev/null)" = true ] || { echo "zitadel-acme: acme_enabled is off in the runtime key: not asking yet"; exit 0; }
domain=$(jq -r .domain /etc/zitadel-ha/node.json)
node_host=$(jq -r .node_host /etc/zitadel-ha/node.json)
data=/var/lib/zitadel-acme
install -d -m 0700 "$data"
backoff=$data/backoff
now=$(date +%s)
tmp=$(mktemp -d); trap 'rm -rf -- "$tmp"' EXIT

# --- The bucket copy (acme.json .store; absent: every rebuild issues).
store=$(jq -c '.store // empty' "$cfg")
object="tls/$(jq -r .name /etc/zitadel-ha/node.json)/lego.tar.enc"
saved=$data/saved.sha256
# s3 GET|PUT <file>: one signed request (curl's SigV4), the HTTP code on
# stdout ("000": no answer). The key goes to curl on stdin, never argv.
s3() {
  local method=$1 file=$2 sum=e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855 io
  if [ "$method" = PUT ]; then sum=$(sha256sum "$file" | cut -d' ' -f1); io=(-T "$file" -o /dev/null); else io=(-o "$file"); fi
  jq -r '"user = \"\(.access_key):\(.secret_key)\"\naws-sigv4 = \"aws:amz:\(.region):s3\""' <<<"$store" |
    curl -sS -K - --max-time 60 -H "x-amz-content-sha256: $sum" -w '%{http_code}' "${io[@]}" "$(jq -r .url <<<"$store")/$object" 2>/dev/null || true
}
crypt() { openssl enc -aes-256-cbc -pbkdf2 -iter 200000 -md sha256 "$@" -pass fd:3 3< <(jq -j .cipher <<<"$store"); }
# usable <dir>: its certificate is for both names, matches its key and has
# more than 30 days left.
usable() {
  local c=$1/certificates/$domain.crt k=$1/certificates/$domain.key sans
  [ -s "$c" ] && [ -s "$k" ] || return 1
  openssl x509 -noout -checkend 2592000 -in "$c" >/dev/null 2>&1 || return 1
  sans=$(openssl x509 -noout -ext subjectAltName -in "$c" 2>/dev/null | tr ', ' '\n\n')
  grep -Fxq "DNS:$domain" <<<"$sans" && grep -Fxq "DNS:$node_host" <<<"$sans" || return 1
  cmp -s <(openssl x509 -noout -pubkey -in "$c") <(openssl pkey -pubout -in "$k" 2>/dev/null)
}
if [ -n "$store" ] && [ ! -s "$data/certificates/$domain.crt" ]; then
  code=$(s3 GET "$tmp/saved.enc")
  case "$code" in
    200)
      rm -f "$data/store-unreachable"
      install -d -m 0700 "$tmp/r"
      if crypt -d -in "$tmp/saved.enc" -out "$tmp/saved.tar" 2>/dev/null &&
         names=$(tar -tf "$tmp/saved.tar") &&
         ! grep -qvE '^(accounts|certificates)(/[^/]+)*/?$' <<<"$names" &&
         ! grep -qF '..' <<<"$names" &&
         tar -C "$tmp/r" --no-same-owner -xf "$tmp/saved.tar"; then
        if usable "$tmp/r"; then
          cp -a "$tmp/r/accounts" "$tmp/r/certificates" "$data/"
          sha256sum "$data/certificates/$domain.crt" | cut -d' ' -f1 > "$saved"
          echo "zitadel-acme: restored the certificate for $domain and $node_host from the bucket (expires $(openssl x509 -noout -enddate -in "$data/certificates/$domain.crt" | cut -d= -f2)): no new issuance"
        elif [ -d "$tmp/r/accounts" ]; then
          cp -a "$tmp/r/accounts" "$data/"
          echo "zitadel-acme: the bucket's certificate is unusable (other names, another key or 30 days or less left): issuing, with the restored account"
        else
          echo "zitadel-acme: the bucket's copy holds nothing usable: issuing"
        fi
      else
        echo "zitadel-acme: the bucket's copy doesn't decrypt or holds unexpected paths: issuing" >&2
      fi ;;
    404)
      rm -f "$data/store-unreachable"
      echo "zitadel-acme: no saved certificate in the bucket: issuing" ;;
    000|5??)
      # Unreachable: retry rather than spend an issuance, for an hour; past
      # that a node serving beats a node waiting on the bucket.
      [ -s "$data/store-unreachable" ] || echo "$now" > "$data/store-unreachable"
      if [ $(( now - $(cat "$data/store-unreachable") )) -lt 3600 ]; then
        echo "zitadel-acme: the bucket didn't answer (HTTP $code): retrying before issuing" >&2
        exit 1
      fi
      echo "zitadel-acme: the bucket has been unreachable for an hour (HTTP $code): issuing" >&2 ;;
    *)
      # A refusal (signature, key, policy) won't fix itself on a retry.
      echo "zitadel-acme: the bucket refused the read (HTTP $code): issuing" >&2 ;;
  esac
fi

if [ "${1:-}" != --force ] && [ -s "$backoff" ]; then
  read -r n at < "$backoff"
  wait_s=$(( 600 << (n > 6 ? 6 : n - 1) )); [ "$wait_s" -gt 21600 ] && wait_s=21600
  if [ $(( now - at )) -lt "$wait_s" ]; then
    echo "zitadel-acme: backing off after $n failure(s), next try in $(( (wait_s - now + at) / 60 )) min" >&2
    exit 1
  fi
fi
webroot=$data/webroot
# Issuing needs Caddy on port 80 (nftables sends 80 to its :8880). On a new
# node the first converge run gets here before Caddy starts, and Let's
# Encrypt's "connection refused" cost a failed validation and the 10-minute
# backoff (2026-12-11). Without a certificate to renew, wait for Caddy; a
# restored certificate needs no port 80, lego leaves it alone.
if [ ! -s "$data/certificates/$domain.crt" ] && ! curl -s -o /dev/null --max-time 5 http://127.0.0.1:8880/; then
  echo "zitadel-acme: nothing answers on port 80 yet (Caddy): asking once it does" >&2
  exit 1
fi
install -d -m 0755 "$webroot"
args=(run --accept-tos --server "$(jq -r .server "$cfg")"
      --http --http.webroot /webroot --domains "$domain" --domains "$node_host" --force-cert-domains
      --path /data --renew-days 30 --no-random-sleep)
# No email is fine: Let's Encrypt sends no expiry mail any more, and the
# node's expiry metric is the alert.
email=$(jq -r '.email // ""' "$cfg"); [ -n "$email" ] && args+=(--email "$email")
if ! docker run --rm --network host --cap-drop ALL --security-opt no-new-privileges:true --read-only \
     -v "$data:/data" -v "$webroot:/webroot" "$(jq -r .lego_image "$cfg")" "${args[@]}" >"$tmp/out" 2>&1; then
  n=1; [ -s "$backoff" ] && n=$(( $(cut -d' ' -f1 "$backoff") + 1 ))
  echo "$n $now" > "$backoff"
  echo "zitadel-acme: lego failed (attempt $n): $(grep -m1 -iE 'error|fail' "$tmp/out" || tail -1 "$tmp/out")" >&2
  exit 1
fi
rm -f "$backoff"
crt=$data/certificates/$domain.crt
key=${crt%.crt}.key
[ -s "$crt" ] && [ -s "$key" ] || { echo "zitadel-acme: lego wrote no certificate for $domain" >&2; exit 1; }
if ! cmp -s "$crt" /etc/zitadel/tls/tls.crt; then
  install -m 0644 "$crt" /etc/zitadel/tls/tls.crt
  install -m 0600 "$key" /etc/zitadel/tls/tls.key
  # The HTTPS sites, now that there's a certificate for them.
  cmp -s /etc/zitadel/caddy-tls.caddy /etc/zitadel/caddy/tls/sites.caddy ||
    install -D -m 0644 /etc/zitadel/caddy-tls.caddy /etc/zitadel/caddy/tls/sites.caddy
  echo "zitadel-acme: certificate for $domain and $node_host installed, expires $(openssl x509 -noout -enddate -in "$crt" | cut -d= -f2)"
  if docker inspect zitadel-caddy-1 >/dev/null 2>&1; then
    docker exec zitadel-caddy-1 caddy reload --config /etc/caddy/Caddyfile --address unix//run/caddy-admin/admin.sock >/dev/null 2>&1 \
      && echo "zitadel-acme: caddy reloaded" || echo "zitadel-acme: caddy reload failed" >&2
  fi
fi

# Save what lego holds now (account and certificate) when the certificate
# isn't the one already in the bucket. A failure doesn't fail the run: the
# certificate is installed, and the next run tries again.
sum=$(sha256sum "$crt" | cut -d' ' -f1)
if [ -n "$store" ] && [ "$(cat "$saved" 2>/dev/null)" != "$sum" ]; then
  if tar -C "$data" -cf - accounts certificates | crypt -salt -out "$tmp/save.enc" &&
     code=$(s3 PUT "$tmp/save.enc") && [ "$code" = 200 ]; then
    echo "$sum" > "$saved"
    echo "zitadel-acme: account and certificate saved to the bucket ($object)"
  else
    echo "zitadel-acme: saving to the bucket failed (HTTP ${code:-none}): next run retries" >&2
  fi
fi
