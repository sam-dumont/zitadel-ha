# shellcheck shell=bash
# Helpers for run.sh and for poking at the lab by hand: . ./lab.sh
HERE_LAB=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
LAB="docker compose -f $HERE_LAB/out/compose.lab.yaml"
lab() { $LAB "$@"; }
# on <node> <command...>: a command on a node (root).
on() { local n=$1; shift; $LAB exec -T "node-$n" "$@"; }
ectl() { on "${ECTL_NODE:-a}" env ETCDCTL_API=3 ETCDCTL_CACERT=/etc/etcd-tls/ca.crt ETCDCTL_CERT=/etc/etcd-tls/client.crt \
  ETCDCTL_KEY=/etc/etcd-tls/client.key ETCDCTL_DIAL_TIMEOUT=3s \
  ETCDCTL_ENDPOINTS=https://10.77.0.11:2379,https://10.77.0.12:2379,https://10.77.0.21:2379 etcdctl "$@"; }
pb() { local n=$1; shift; on "$n" runuser -u postgres -- pgbackrest --stanza=zitadel --log-level-console=warn "$@"; }
psqln() { local n=$1; shift; on "$n" runuser -u postgres -- psql -X -At "$@"; }
wg_of() { [ "$1" = a ] && echo 10.77.0.11 || echo 10.77.0.12; }
ip_of() { [ "$1" = a ] && echo 192.0.2.11 || echo 192.0.2.12; }
pstate() { on a curl -s -o /dev/null --max-time 3 -w '%{http_code}' "http://$(wg_of "$1"):8008/$2"; }
leader() { for n in a b; do [ "$(pstate "$n" primary 2>/dev/null)" = 200 ] && { echo "$n"; return; }; done; echo none; }
# curl_as <admin|public> <node> args...: from a client, to one node's 443.
curl_as() { local who=$1 node=$2; shift 2; $LAB exec -T "client-$who" curl -s --max-time 10 --cacert /pki/web-ca.crt --resolve "id.zitadel.test:443:$(ip_of "$node")" "$@"; }
code_as() { local who=$1 node=$2 path=$3; shift 3; curl_as "$who" "$node" -o /dev/null -w '%{http_code}' "$@" "https://id.zitadel.test$path"; }
# wait_for <seconds> <command...>: until it succeeds.
wait_for() { local t=$1; shift; local end=$(( $(date +%s) + t )); until "$@" >/dev/null 2>&1; do [ "$(date +%s)" -ge "$end" ] && return 1; sleep 5; done; }
journal() { on "$1" journalctl -u zitadel-sync --no-pager -o cat -n "${2:-40}"; }
pass=0 fail=0
results=()
check() { local name=$1; shift; if "$@"; then echo "  ok    $name"; pass=$((pass+1)); results+=("ok|$name"); else echo "  FAIL  $name"; fail=$((fail+1)); results+=("FAIL|$name"); return 1; fi; }
# rebuild <node>: a new instance (fresh disk) on the same address, with
# whatever its metadata says now: what `terraform apply -replace` does.
rebuild() { $LAB rm -sf "node-$1" >/dev/null 2>&1; docker volume rm -f "zitadel-ha-test_varlib-$1" >/dev/null; $LAB up -d "node-$1" >/dev/null 2>&1; }
# render [var=value...]: the module's render with those inputs, into the
# metadata server (running nodes keep their boot keys; only runtime moves).
render() {
  # The inputs stick between calls (out/lab-vars.json), like a module's
  # variables between applies.
  local f="$HERE_LAB/out/lab-vars.json" v k val
  [ -s "$f" ] || echo '{}' > "$f"
  for v in "$@"; do
    k=${v%%=*}; val=${v#*=}
    if jq -e . >/dev/null 2>&1 <<<"$val" && [[ "$val" =~ ^[\[\{0-9tf] ]]; then
      jq --arg k "$k" --argjson v "$val" '.[$k] = $v' "$f" > "$f.new"
    else
      jq --arg k "$k" --arg v "$val" '.[$k] = $v' "$f" > "$f.new"
    fi && mv "$f.new" "$f"
  done
  terraform -chdir="$HERE_LAB/render" apply -input=false -auto-approve -var-file="$f" >/dev/null && python3 "$HERE_LAB/make-lab.py" md
}
up_all() {
  $LAB up -d garage s3-front md client-admin client-public >/dev/null 2>&1 && "$HERE_LAB/garage-setup.sh" >/dev/null 2>&1 && $LAB up -d >/dev/null 2>&1
}
