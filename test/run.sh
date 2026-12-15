#!/bin/bash
# The test lab: two systemd nodes that boot the way a Scaleway instance
# does (cloud-init's zitadel-sync units fetch the metadata, then the
# module's own zitadel-ops does everything else), a witness behind its own
# WireGuard, Garage behind an HTTPS front (repo1) and Garage plain (repo2).
# The nodes run the same scripts as production; the lab only replaces the
# metadata server, the CA and the hardware (2 vCPU / 2 GB containers).
#
#   ./run.sh                 every scenario, in order (about an hour)
#   ./run.sh <scenario>...   some: witnesslate up bypass peerdown loginpat canary joinfail roll restore gate memory
#   ./run.sh down            remove the lab
#
# Needs docker, terraform, openssl, jq, wg, python3 with PyYAML. Results in
# out/results.md. test/README.md says what each scenario proves.
set -uo pipefail
cd "$(dirname "$0")" || exit 1
if [ "${1:-}" = down ]; then docker compose -f out/compose.lab.yaml down -v; exit 0; fi
# shellcheck source=lab.sh source-path=SCRIPTDIR
. ./lab.sh
DOMAIN=id.zitadel.test
LOGIN=bootstrap-admin@admin.$DOMAIN
caddy_of() { on "$1" docker inspect -f '{{.Config.Image}}' zitadel-caddy-1 2>/dev/null; }
# ready <node>: what the roll checks: discovery and the login page, each
# answered by the node's own ZITADEL and login UI (not through its peer).
hdr() { curl_as public "$1" -o /dev/null -D - "https://$DOMAIN$2" | tr -d '\r' | awk -F': ' -v h="$3" 'tolower($1)==h{print $2}'; }
# Plus its own Postgres running under Patroni (ZITADEL's DSN would reach
# the peer's otherwise, and the node would look ready without a database).
ready() { [ "$(pstate "$1" health)" = 200 ] &&
  [ "$(hdr "$1" /.well-known/openid-configuration x-zitadel-upstream)" = 127.0.0.1:8080 ] &&
  [ "$(hdr "$1" /ui/v2/login/loginname x-zitadel-login-upstream)" = 127.0.0.1:3000 ]; }
both_ready() { ready a && ready b; }
three_healthy() { [ "$(ectl endpoint health 2>&1 | grep -c 'is healthy')" = 3 ]; }
cluster_id() { ectl endpoint status -w json 2>/dev/null | jq -r '.[0].Status.header.cluster_id'; }
has_leader() { [ "$(leader)" != none ]; }
sync_replica() { [ "$(psqln "$(leader)" -c "select count(*) from pg_stat_replication where sync_state = 'sync'" 2>/dev/null)" = 1 ]; }
events() { psqln "$(leader)" -d zitadel -c 'select count(*) from eventstore.events2' 2>/dev/null; }
# The login body, written once into the admin client (password from the
# lab's own secrets, never printed).
login_body() {
  jq -n --arg u "$LOGIN" --arg p "$(jq -r .secrets.admin_password out/secrets.json)" \
    '{checks: {user: {loginName: $u}, password: {password: $p}}}' | lab exec -T client-admin sh -c 'cat > /tmp/login.json'
  jq -r .login_pat out/lab-vars.json | tr -d '\n' | lab exec -T client-admin sh -c 'cat > /tmp/pat'
}
session_as() { curl_as "$1" "$2" -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $(lab exec -T client-admin cat /tmp/pat)" \
  -H 'Content-Type: application/json' --data "$(lab exec -T client-admin cat /tmp/login.json)" "https://$DOMAIN/v2/sessions"; }
login_ok() { [ "$(session_as admin "$1")" = 201 ]; }
# graceful_rebuild <node>: what the roll's `terraform apply -replace` does
# (the instance is stopped, then a new one boots from the same metadata).
graceful_rebuild() { lab stop -t 120 "node-$1" >/dev/null 2>&1; rebuild "$1"; }
runtime_of() { lab exec -T md cat "/md/$(ip_of "$1")/runtime"; }
rel_state() { ectl get --print-value-only "/zitadel-ha/release/$1" | jq -r .state; }
cur_sha() { runtime_of a | jq -cS .images | sha1sum | cut -c1-40; }
# switchover <from> <to>: switch before replacing the
# leader (the REST password on stdin, from the lab's secrets).
switchover() {
  jq -r .secrets.patroni_rest out/secrets.json | awk '{printf "user = \"patroni:%s\"\n", $0}' |
    on "$1" curl -sf --max-time 30 -K - -X POST "http://$(wg_of "$1"):8008/switchover" -H 'Content-Type: application/json' \
      -d "{\"leader\": \"zitadel-$1\", \"candidate\": \"zitadel-$2\"}" >/dev/null
}
is_primary() { [ "$(pstate "$1" primary)" = 200 ]; }
# Patroni's own view (its sync key), as the roll checks it:
# pg_stat_replication says 'sync' a few seconds earlier, and a switchover
# to a node Patroni doesn't yet name is refused.
patroni_sync() { [ "$(pstate "$1" sync)" = 200 ]; }

scenario_up() {
  echo "== bring-up: a new cluster from the rendered metadata"
  [ -f out/compose.lab.yaml ] && lab down -v >/dev/null 2>&1
  [ -f out/secrets.json ] || ./gen-secrets.sh
  terraform -chdir=render init -input=false >/dev/null
  docker image inspect zitadel-ha-test-node >/dev/null 2>&1 || docker build -q -t zitadel-ha-test-node -f node.Dockerfile . >/dev/null
  rm -f out/lab-vars.json; render etcd_bootstrap=true && python3 make-lab.py >/dev/null && up_all
  wait_for 600 three_healthy; check "etcd: three members (etcd-join, bootstrap allowed)" three_healthy
  wait_for 600 has_leader; wait_for 600 sync_replica
  check "Patroni: a leader and a synchronous standby" sync_replica
  for node in a b; do
    check "node $node reserves privileged ports" test "$(on "$node" sysctl -n net.ipv4.ip_unprivileged_port_start)" = 1024
  done
  # init runs on whichever node leads; only that node has the login token
  # until it's in the runtime key, so only it is fully ready first.
  either_ready() { ready a || ready b; }
  wait_for 1200 either_ready; check "ZITADEL init and setup, the init node ready through Caddy" either_ready
  # The login-client token: the first setup writes it on the node that ran
  # it; the owner then puts it in SOPS (login_pat) and both nodes get it.
  pat=$(on a cat /var/lib/zitadel/bootstrap/login-client.pat 2>/dev/null || on b cat /var/lib/zitadel/bootstrap/login-client.pat 2>/dev/null)
  check "the login-client token written by the first setup" test -n "$pat"
  render etcd_bootstrap=false "login_pat=$pat"; unset pat
  wait_for 900 ready b; check "node b ready (login token from the runtime key)" ready b
  # Both nodes before the per-node checks: the init node serves first, the
  # other one converge later.
  wait_for 600 both_ready
  check "OIDC discovery, public client (a)" test "$(code_as public a /.well-known/openid-configuration)" = 200
  check "OIDC discovery, public client (b)" test "$(code_as public b /.well-known/openid-configuration)" = 200
  check "login page, public client" test "$(code_as public a /ui/v2/login/loginname)" = 200
  login_body
  check "real login: session API with the password, admin client (a)" login_ok a
  check "real login: session API with the password, admin client (b)" login_ok b
  check "session API refused outside the admin allowlist" test "$(session_as public a)" = 403
  check "asset upload refused outside the admin allowlist" test "$(code_as public a /assets/v1/org/policy/label/logo -X POST)" = 403
  check "config hash: booted = desired on both" \
    bash -c ". ./lab.sh; for n in a b; do on \$n cat /var/lib/prometheus/node-exporter/zitadel_run.prom | grep -q '^zitadel_ha_config_current{.*} 1' || exit 1; done"
  echo "   ACME HTTP-01 on port 80: a token only a has, asked of either node"
  tok=lab$(openssl rand -hex 8)
  on a sh -c "install -d /var/lib/zitadel-acme/webroot/.well-known/acme-challenge && echo $tok > /var/lib/zitadel-acme/webroot/.well-known/acme-challenge/$tok"
  h80() { local n=$1 p=$2; shift 2; lab exec -T client-public curl -s --max-time 10 --resolve "$DOMAIN:80:$(ip_of "$n")" "$@" "http://$DOMAIN$p"; }
  check "challenge token asked of a (it has it)" test "$(h80 a "/.well-known/acme-challenge/$tok")" = "$tok"
  check "challenge token asked of b (fetched from a over WireGuard)" test "$(h80 b "/.well-known/acme-challenge/$tok")" = "$tok"
  check "a token neither has, asked of b: 404 after one hop, no loop" test "$(h80 b /.well-known/acme-challenge/nope -o /dev/null -w '%{http_code}')" = 404
  check "a marked request to b for a's token: 404 (answered locally only)" \
    test "$(h80 b "/.well-known/acme-challenge/$tok" -H 'X-Zitadel-Acme-Forwarded: 1' -o /dev/null -w '%{http_code}')" = 404
  check "anything else on port 80 redirects to HTTPS" test "$(h80 a /ui/console -o /dev/null -w '%{http_code}')" = 308
  wait_for 600 pb "$(leader)" --repo=2 info; l=$(leader)
  check "pgBackRest full backup, repo1 (HTTPS)" pb "$l" --repo=1 --type=full backup
  check "pgBackRest full backup, repo2 (plain HTTP through Caddy's shim)" pb "$l" --repo=2 --type=full backup
}

# A new etcd cluster with a member out of reach stays at cluster version 3.0
# (etcd raises it only once every member has reported its own version);
# Patroni started then speaks /v3alpha, a 404 for the life of the process
# (2026-12-11). Patroni's gate waits for 3.4+, its watchdog restarts one
# that started anyway (b here, its gate taken out by a lab drop-in).
cver() { on "${1:-a}" curl -s --max-time 5 --cacert /etc/etcd-tls/ca.crt --cert /etc/etcd-tls/client.crt \
  --key /etc/etcd-tls/client.key "https://$(wg_of "${1:-a}"):2379/version" | jq -r .etcdcluster; }
two_healthy() { [ "$(ectl endpoint health 2>&1 | grep -c 'is healthy')" -ge 2 ]; }
p404() { on "$1" journalctl -u patroni-zitadel --no-pager -o cat ${2:+--since "$2"} | grep -c '404 page not found'; }
scenario_witnesslate() {
  echo "== a new cluster with the witness down: Patroni waits for etcd's cluster version, then starts by itself"
  [ -f out/compose.lab.yaml ] && lab down -v >/dev/null 2>&1
  [ -f out/secrets.json ] || ./gen-secrets.sh
  terraform -chdir=render init -input=false >/dev/null
  docker image inspect zitadel-ha-test-node >/dev/null 2>&1 || docker build -q -t zitadel-ha-test-node -f node.Dockerfile . >/dev/null
  rm -f out/lab-vars.json; render etcd_bootstrap=true && python3 make-lab.py >/dev/null
  lab up -d garage s3-front md client-admin client-public >/dev/null 2>&1 && ./garage-setup.sh >/dev/null 2>&1
  # shellcheck disable=SC2046 # one service name per word
  lab up -d $(lab config --services | grep -vx witness-1) >/dev/null 2>&1
  lab stop witness-1 >/dev/null 2>&1
  # b runs Patroni the old way (no gate), long before its first start.
  on b sh -c 'mkdir -p /etc/systemd/system/patroni-zitadel.service.d && printf "[Service]\nExecStartPre=\nExecStartPre=/usr/local/sbin/zitadel-pg-scope-guard\n" > /etc/systemd/system/patroni-zitadel.service.d/lab-nogate.conf'
  t0=$(date +%s)
  wait_for 600 two_healthy; check "witness down: the two nodes make quorum" two_healthy
  check "the cluster version stays 3.0 without the witness" test "$(cver a)" = 3.0
  w=$(( 180 - ($(date +%s) - t0) )); [ "$w" -le 0 ] || sleep "$w"
  check "a's Patroni waits (gate), says why" bash -c ". ./lab.sh; on a journalctl -u patroni-zitadel --no-pager -o cat | grep -q 'Patroni waits for etcd: .*cluster version 3.0'"
  check "a's Patroni never asked etcd anything (no 404)" test "$(p404 a)" = 0
  check "b's Patroni without the gate: 404s (the 2026-12-11 failure)" test "$(p404 b)" -gt 0
  echo "   the witness comes up, 3 minutes late"
  lab up -d witness-1 >/dev/null 2>&1
  wait_for 600 three_healthy; check "etcd: three members" three_healthy
  v35() { [ "$(cver a)" = 3.5 ]; }
  wait_for 300 v35; check "the cluster version moves to 3.5" v35
  wait_for 900 sync_replica; check "Patroni: a leader and a synchronous standby, without a hand" sync_replica
  check "b's watchdog restarted its Patroni" bash -c ". ./lab.sh; on b journalctl -u zitadel-patroni-watchdog --no-pager -o cat | grep -q 'restarting it'"
  on b sh -c 'rm -f /etc/systemd/system/patroni-zitadel.service.d/lab-nogate.conf; systemctl daemon-reload'
  echo "   a running Patroni through a loss of quorum"
  l=$(leader); o=b; [ "$l" = b ] && o=a
  pid=$(on "$l" systemctl show -p MainPID --value patroni-zitadel); since=$(on "$l" date '+%Y-%m-%d %H:%M:%S')
  lab stop witness-1 >/dev/null 2>&1; on "$o" systemctl stop etcd
  sleep 90
  on "$o" systemctl start etcd; lab start witness-1 >/dev/null 2>&1
  wait_for 600 three_healthy; wait_for 900 sync_replica
  check "after quorum came back: a leader and a synchronous standby" sync_replica
  check "the leader's Patroni kept running (same process)" test "$(on "$l" systemctl show -p MainPID --value patroni-zitadel)" = "$pid"
  check "no 404 since (its API version still right)" test "$(p404 "$l" "$since")" = 0
}

scenario_canary() {
  echo "== canary: a broken release fails on a, goes back, b never runs it"
  good=$(caddy_of a)
  # The way back must be listed (images_previous), or the canary refuses it.
  render "images_previous=[$(runtime_of a | jq -c .images)]" caddy_image=docker.io/library/busybox:1.37.0-musl@sha256:f6a95d611e0a8780fabdb2aec43e31275b2720dfefa3e41b16835bfc42454478
  failed() { [ "$(rel_state "$(cur_sha)")" = failed ]; }
  wait_for 900 failed; check "the release is marked failed after 3 checks" failed
  wait_for 300 ready a; check "the canary is back on the previous release and ready" ready a
  check "the canary runs the previous Caddy" test "$(caddy_of a)" = "$good"
  check "b never ran the broken release" test "$(caddy_of b)" = "$good"
  check "metric: zitadel_ha_release_state{state=failed}" bash -c ". ./lab.sh; on a grep -q 'zitadel_ha_release_state{.*state=\"failed\"} 1' /var/lib/prometheus/node-exporter/zitadel_run.prom"
  echo "   a fresh node while the release is failed"
  graceful_rebuild b
  wait_for 1200 ready b; check "a rebuilt b honours failed: serves on the previous release" ready b
  check "rebuilt b runs the previous Caddy" test "$(caddy_of b)" = "$good"
  render caddy_image="$good"; wait_for 300 both_ready
}

scenario_joinfail() {
  echo "== etcd-join fails closed: b rebuilt while the witness and a's etcd are down"
  before=$(cluster_id)
  lab stop witness-1 >/dev/null 2>&1; on a systemctl stop etcd
  graceful_rebuild b
  sleep 240
  check "b's etcd isn't running (no quorum to join)" bash -c ". ./lab.sh; ! on b systemctl is-active --quiet etcd"
  check "b made no new cluster (no member data dir)" bash -c ". ./lab.sh; ! on b sh -c 'ls /var/lib/etcd/*/member' >/dev/null 2>&1"
  on a systemctl start etcd; lab start witness-1 >/dev/null 2>&1
  wait_for 900 three_healthy; check "with quorum back, b joins: three members" three_healthy
  check "same cluster as before (no split)" test "$(cluster_id)" = "$before"
  wait_for 900 both_ready; check "both nodes ready again" both_ready
}

# The roll's contract: failed logins only around the one leader change (the
# old leader drains and hands over), in a single window of at most
# ROLL_MAX_FAIL_S seconds; none while the replica is replaced.
ROLL_MAX_FAIL_S=${ROLL_MAX_FAIL_S:-10}
scenario_roll() {
  echo "== roll: each node replaced in turn while a client logs in every second"
  login_body
  lab exec -T client-admin sh /test/login-loop.sh 1500 /tmp/logins.txt > /dev/null &
  loop=$!
  sleep 20
  # Replace the Patroni replica first, the leader last.
  l=$(leader); first=b; [ "$l" = b ] && first=a; second=a; [ "$first" = a ] && second=b
  for n in $first $second; do
    if [ "$n" = "$second" ]; then
      echo "$(date +%s) leader-change" > out/roll-marks.txt
      # The roll hands the database over itself (it doesn't count on the
      # drain), then replaces the old leader.
      switchover "$n" "$first"; wait_for 120 is_primary "$first"
      check "the roll's switchover: $first is the primary" is_primary "$first"
    fi
    graceful_rebuild "$n"
    wait_for 1200 ready "$n"; wait_for 600 sync_replica
    is_primary "$n" || wait_for 120 patroni_sync "$n"
    # A node that isn't back stops the roll there.
    check "node $n replaced, ready, database redundant again" bash -c ". ./lab.sh; $(declare -f hdr ready sync_replica); DOMAIN=$DOMAIN; ready $n && sync_replica" || break
  done
  sleep 20; kill "$loop" 2>/dev/null; wait "$loop" 2>/dev/null
  lab exec -T client-admin cat /tmp/logins.txt > out/roll-logins-all.txt
  # Failure windows: failed attempts less than 30 s apart are one window.
  grep -v ' 201$' out/roll-logins-all.txt | awk '{print $1}' |
    awk 'NR==1{s=$1;e=$1;next} $1-e>30{print s, e; s=$1} {e=$1} END{if (NR) print s, e}' > out/roll-windows.txt
  total=$(wc -l < out/roll-logins-all.txt); bad=$(grep -vc ' 201$' out/roll-logins-all.txt)
  echo "   logins: $total, failed: $bad, failure windows (start end):"; sed 's/^/     /' out/roll-windows.txt
  check "the client recorded logins" test "$total" -gt 0
  lc=$(cut -d' ' -f1 out/roll-marks.txt)
  check "failed logins only in one window, at the leader change" \
    awk -v lc="$lc" '$1 < lc {bad=1} END{exit (bad || NR > 1)}' out/roll-windows.txt
  check "that window at most ${ROLL_MAX_FAIL_S} s" awk -v m="$ROLL_MAX_FAIL_S" '{if ($2-$1+1 > m) exit 1}' out/roll-windows.txt
}

scenario_restore() {
  echo "== full rebuild: everything lost, restore from repo1, then from repo2 alone"
  # Counted before the backups: what they must hold. Writes after the
  # last archived segment are the RPO (archive_timeout), not a restore bug.
  n0=$(events)
  l=$(leader); pb "$l" --repo=1 --type=full backup >/dev/null; pb "$l" --repo=2 --type=full backup >/dev/null
  psqln "$l" -c 'select pg_switch_wal()' >/dev/null; sleep 30
  restore_from() { # db generation, etcd generation, repos (HCL list)
    lab rm -sf node-a node-b witness-1 >/dev/null 2>&1
    docker volume rm -f zitadel-ha-test_varlib-a zitadel-ha-test_varlib-b zitadel-ha-test_witness-1 >/dev/null
    render "db_generation=$1" "etcd_generation=$2" etcd_bootstrap=true "repos=$3"
    python3 make-lab.py >/dev/null; lab up -d >/dev/null 2>&1
    wait_for 900 three_healthy; wait_for 1500 ready a
  }
  restore_from 2 2 '["s3","private"]'
  check "restored from repo1: ready" ready a
  check "restored from repo1: every event back ($n0)" test "$(events)" -ge "$n0"
  check "restored from repo1: login works" login_ok a
  render etcd_bootstrap=false
  wait_for 600 sync_replica; l=$(leader)
  n1=$(events)
  pb "$l" --repo=2 --type=full backup >/dev/null; psqln "$l" -c 'select pg_switch_wal()' >/dev/null; sleep 30
  restore_from 3 3 '["private"]'
  check "restored from repo2 alone: ready" ready a
  check "restored from repo2 alone: every event back ($n1)" test "$(events)" -ge "$n1"
  check "restored from repo2 alone: login works" login_ok a
  wait_for 900 both_ready; check "both nodes ready after the restore" both_ready
}

scenario_gate() {
  echo "== reboot gate: both want a reboot at once; one goes, its hold outlives a slow boot"
  for n in a b; do on "$n" sh -c 'echo linux-image > /run/reboot-required; rm -f /run/lab-rebooted'; done
  # A "reboot" that doesn't come back by itself: the node's converge and
  # Patroni stop, as if it were still booting.
  # (A script: the gate runs the command as words, not through a shell.)
  for n in a b; do
    on "$n" sh -c 'printf "#!/bin/sh\ntouch /run/lab-rebooted\nsystemctl stop zitadel-sync.timer patroni-zitadel\n" > /usr/local/sbin/lab-slow-reboot && chmod 0755 /usr/local/sbin/lab-slow-reboot'
  done
  for n in a b; do
    on "$n" env ZITADEL_HA_REBOOT_CMD=/usr/local/sbin/lab-slow-reboot timeout 400 /usr/local/sbin/zitadel-reboot-gate > "out/gate-$n.log" 2>&1 &
  done
  sleep 360; wait
  rebooted=; for n in a b; do on "$n" test -f /run/lab-rebooted && rebooted="$rebooted$n"; done
  sed 's/^/   /' out/gate-a.log out/gate-b.log | tail -8
  check "exactly one node rebooted (the maintenance lock)" test "${#rebooted}" = 1
  r=${rebooted:-a}; o=b; [ "$r" = b ] && o=a
  check "the other gate refused (lock busy or the hold)" grep -qE 'not rebooting' "out/gate-$o.log"
  check "the hold is in etcd after the gate exited ($r still booting)" test -n "$(ectl get --print-value-only /zitadel-ha/maintenance/zz-reboot-zitadel-$r)"
  on "$o" /usr/local/sbin/zitadel-metrics >/dev/null 2>&1
  check "metric: zitadel_ha_maintenance_hold_seconds{holder=zitadel-$r}" \
    bash -c ". ./lab.sh; on $o grep -rq 'zitadel_ha_maintenance_hold_seconds{holder=\"zitadel-$r\"}' /var/lib/prometheus/node-exporter/"
  # Anything on o that wants the lock (a gate, a release restart, a defrag)
  # waits behind the hold: 60 s here, nothing acquired.
  lock_try() { on "$1" timeout 60 env ETCDCTL_API=3 ETCDCTL_CACERT=/etc/etcd-tls/ca.crt ETCDCTL_CERT=/etc/etcd-tls/client.crt \
    ETCDCTL_KEY=/etc/etcd-tls/client.key ETCDCTL_ENDPOINTS="https://$(wg_of "$1"):2379" etcdctl lock --ttl=10 /zitadel-ha/maintenance /bin/true; }
  check "$o can't take the maintenance lock while $r's hold stands" bash -c "$(declare -f lock_try on wg_of); LAB='$LAB'; ! lock_try $o"
  echo "   $r finishes booting"
  on "$r" systemctl start patroni-zitadel zitadel-sync.timer
  hold_gone() { [ -z "$(ectl get --print-value-only "/zitadel-ha/maintenance/zz-reboot-zitadel-$1")" ]; }
  wait_for 900 hold_gone "$r"; check "$r serves again and released its hold" hold_gone "$r"
  wait_for 600 both_ready; wait_for 600 sync_replica
  on "$o" env ZITADEL_HA_REBOOT_CMD='touch /run/lab-rebooted' timeout 400 /usr/local/sbin/zitadel-reboot-gate > "out/gate-$o-3.log" 2>&1
  check "then $o reboots" bash -c ". ./lab.sh; on $o test -f /run/lab-rebooted"
  wait_for 300 hold_gone "$o"; check "$o (it never went down) released its hold" hold_gone "$o"
  for n in a b; do on "$n" rm -f /run/reboot-required /run/lab-rebooted; done
  check "same reboot day on both nodes refused at plan time" \
    bash -c "! terraform -chdir=render plan -input=false -var-file=../out/lab-vars.json -var 'same_reboot_day=true' >/dev/null 2>&1"
}

# The login app proxies some of its paths to ZITADEL's API: through Caddy
# they must never answer, however the path is spelled (README "Who reaches
# what"). The asset upload is the one that matters (admin-only at the root).
scenario_bypass() {
  echo "== login-path bypass: the login app's API proxy paths answer 404 from outside"
  p() { curl_as public a --path-as-is -o /dev/null -w '%{http_code}' "$@"; }
  for path in /ui/v2/login/assets/v1/org/policy/label/logo /ui/v2/login/oauth/v2/keys /ui/v2/login/oidc/v1/userinfo \
      /ui/v2/login/saml/v2/metadata /ui/v2/login/.well-known/openid-configuration /ui/v2/login/idps/callback \
      /UI/V2/Login/Assets/v1/org/policy/label/logo //ui//v2//login//assets/v1/org/policy/label/logo \
      /ui/v2/login%2fassets/v1/org/policy/label/logo /ui/v2/login/%61ssets/v1/org/policy/label/logo \
      /ui/v2/login/x/..%2f..%2fassets/v1/org/policy/label/logo '/ui/v2/login/x/../assets/v1/org/policy/label/logo' \
      '/ui/v2/login\assets/v1/org/policy/label/logo'; do
    c=$(p -X POST "https://$DOMAIN$path")
    # 404 from the login rule, or 403 from the admin allowlist when Caddy's
    # path cleaning takes it out of /ui/v2/login (x/../..): refused either way.
    check "POST $path from outside: refused (got $c)" bash -c "[ '$c' = 404 ] || [ '$c' = 403 ]"
  done
  check "the login page still answers" test "$(code_as public a /ui/v2/login/loginname)" = 200
  check "its static files too" test "$(curl_as public a -o /dev/null -w '%{http_code}' "https://$DOMAIN$(curl_as public a "https://$DOMAIN/ui/v2/login/loginname" | grep -oE '/ui/v2/login/_next/static/[^"]+\.js' | head -1)")" = 200
  login_body; check "a real login still works" login_ok a
  echo "   the per-node name"
  nh() { lab exec -T client-public curl -s --max-time 10 --cacert /pki/web-ca.crt --resolve "zitadel-a.$DOMAIN:443:$(ip_of a)" \
    -o /dev/null -w '%{http_code}' "https://zitadel-a.$DOMAIN$1"; }
  check "zitadel-a.<domain>: discovery (its own ZITADEL)" test "$(nh /.well-known/openid-configuration)" = 200
  check "zitadel-a.<domain>: signing keys" test "$(nh /oauth/v2/keys)" = 200
  check "zitadel-a.<domain>: login page (its own login UI)" test "$(nh /ui/v2/login/loginname)" = 200
  check "zitadel-a.<domain>: nothing else (console 404)" test "$(nh /ui/console)" = 404
}

# A release restart never takes down the last node that serves: with b
# stopped, the canary waits; it takes the release once b is back.
scenario_peerdown() {
  echo "== peer down: a new release waits while b doesn't serve"
  old=$(caddy_of a)
  new="docker.io/library/caddy@${old#*@}"
  lab stop -t 120 node-b >/dev/null 2>&1
  render "images_previous=[$(runtime_of a | jq -c .images)]" "caddy_image=$new"
  sleep 300
  check "a still runs the old release with b down" test "$(caddy_of a)" = "$old"
  check "a's journal says why (peer not serving)" bash -c ". ./lab.sh; journal a 200 | grep -q \"peer isn't serving\""
  check "a still serves" ready a
  lab start node-b >/dev/null 2>&1
  a_new() { [ "$(caddy_of a)" = "$new" ]; }
  b_new() { [ "$(caddy_of b)" = "$new" ]; }
  wait_for 900 a_new; check "b back: the canary takes the release" a_new
  wait_for 1500 b_new; check "after the soak, b follows" b_new
  check "the release is ok" test "$(rel_state "$(cur_sha)")" = ok
  wait_for 600 both_ready; check "both ready" both_ready
}

# A new login token goes canary first; one that doesn't work never leaves it.
scenario_loginpat() {
  echo "== login token: a bad one fails on the canary, b never takes it"
  good_sha=$(on b sh -c 'tr -d "\n" < /var/lib/zitadel/bootstrap/login-client.pat | sha256sum' | cut -d' ' -f1)
  bad="bad-$(openssl rand -hex 16)"
  bad_sha=$(printf '%s' "$bad" | sha256sum | cut -d' ' -f1)
  cp out/lab-vars.json out/lab-vars.good.json
  render "login_pat=$bad"; unset bad
  pat_failed() { [ "$(ectl get --print-value-only "/zitadel-ha/login-pat/$bad_sha")" = failed ]; }
  wait_for 900 pat_failed; check "the bad token is marked failed on the canary" pat_failed
  check "b kept the good token" test "$(on b sh -c 'tr -d "\n" < /var/lib/zitadel/bootstrap/login-client.pat | sha256sum' | cut -d' ' -f1)" = "$good_sha"
  check "a is back on the good token" test "$(on a sh -c 'tr -d "\n" < /var/lib/zitadel/bootstrap/login-client.pat | sha256sum' | cut -d' ' -f1)" = "$good_sha"
  wait_for 300 both_ready; check "both login pages work" both_ready
  mv out/lab-vars.good.json out/lab-vars.json; render
}

scenario_memory() {
  echo "== memory: steady state after init and logins (DEV1-S has 2 GB)"
  for n in a b; do
    used=$(docker stats --no-stream --format '{{.MemUsage}}' "zitadel-ha-test-node-$n-1")
    echo "   node $n: $used"; echo "node $n: $used" >> out/memory.txt
    on "$n" docker stats --no-stream --format '   {{.Name}} {{.MemUsage}}'
  done
}

umask 077
mkdir -p out
: > out/memory.txt
[ $# -gt 0 ] || set -- witnesslate up bypass peerdown loginpat canary joinfail roll gate restore memory
# LAB_STOP_ON_FAIL=1: stop after the first scenario with a failed check.
for s in "$@"; do
  declare -F "scenario_$s" >/dev/null || { echo "Unknown scenario $s" >&2; exit 2; }
  failures_before=$fail
  "scenario_$s" || { [ "$fail" -gt "$failures_before" ] || fail=$((fail + 1)); }
  [ -z "${LAB_STOP_ON_FAIL:-}" ] || [ "$fail" = 0 ] || break
done
{
  echo "| result | check |"; echo "|---|---|"
  for r in "${results[@]}"; do echo "| ${r%%|*} | ${r#*|} |"; done
} > out/results.md
echo "passed: $pass, failed: $fail (out/results.md)"
[ "$fail" = 0 ]
