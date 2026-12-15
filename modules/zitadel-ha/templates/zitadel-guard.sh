#!/bin/bash
# zitadel-guard: when this node's HTTPS can't serve OIDC discovery (Caddy
# hung, the box overloaded) while the other node's can, refuse new
# connections here with a TCP reset, so clients move to the other DNS
# address at once instead of waiting on a node that accepts and stalls.
# Never refuses when the other node is down too: a slow node beats none.
#
# Three failed checks in a row to start refusing, three good ones to stop.
set -uo pipefail
node=/etc/zitadel-ha/node.json
domain=$(jq -r .domain "$node") peer=$(jq -r .peer_wg "$node")
textfile=$(jq -r .textfile "$node")
check() { curl -sf -o /dev/null --max-time 4 --connect-to "$domain:443:$1:8443" "https://$domain/.well-known/openid-configuration"; }
refusing() { nft list table inet zitadel_guard >/dev/null 2>&1; }
refuse() {
  nft -f - <<'EOF'
table inet zitadel_guard {
  chain input {
    type filter hook input priority -10; policy accept;
    # Clients only: this guard and the other node still reach it, so they
    # see when it recovers.
    iif != lo iifname != "wg0" tcp dport 8443 ct state new reject with tcp reset
  }
}
EOF
}
fails=0 goods=0 state=0
while true; do
  if check 127.0.0.1; then fails=0; goods=$((goods + 1)); else goods=0; fails=$((fails + 1)); fi
  if [ "$fails" -ge 3 ] && check "$peer"; then
    if ! refusing; then refuse && echo "zitadel-guard: this node can't serve, the other can: refusing new connections"; fi
    state=1
  elif [ "$goods" -ge 3 ] || ! check "$peer"; then
    # Healthy again, or the other node is down too: take clients.
    if refusing; then nft delete table inet zitadel_guard && echo "zitadel-guard: taking clients again"; fi
    state=0
  fi
  printf '# TYPE zitadel_ha_guard_refusing gauge\nzitadel_ha_guard_refusing %s\n' "$state" > "$textfile/zitadel_guard.prom.tmp" &&
    mv "$textfile/zitadel_guard.prom.tmp" "$textfile/zitadel_guard.prom"
  sleep 5
done
