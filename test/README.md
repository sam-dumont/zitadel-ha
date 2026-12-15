# The test lab

Two nodes that boot the way a Scaleway instance does, in Docker, plus
everything around them. Run it with `test/run.sh` (about an hour for every
scenario), or one scenario at a time: `test/run.sh up bypass`. `test/run.sh
down` removes it.

Use a disposable Docker host with Terraform 1.10 or later, Bash, jq,
OpenSSL, WireGuard tools and Python 3 with PyYAML. The nodes and witness
network run in privileged containers. Use only the generated test keys.
The lab uses the Compose project `zitadel-ha-test` and recreates its
volumes on a fresh run. The generated credentials and local state stay on
disk after `down`, so discard the test checkout when you're done.

## What's real and what isn't

Real, the same files a Scaleway node gets:

- The rendered metadata (`render/` calls the module's own `render`
  submodule), served by a stand-in metadata server on `192.0.2.5`.
- cloud-init's `zitadel-sync` units, then `zitadel-ops` and every script it
  installs: WireGuard, nftables, etcd and `etcd-join`, Patroni and the scope
  guard, pgBackRest to both repo kinds, Caddy, ZITADEL's init and setup, the
  release canary, the reboot gate, the metrics.
- ZITADEL itself (`init`, `setup`, the login UI) and real logins: ZITADEL's
  session API with the admin's password, through Caddy and its allowlist.
- A witness: etcd behind its own WireGuard, with a peer and a server
  certificate only (no client certificate), started like the lab's
  Kubernetes witnesses.
- Garage behind an HTTPS front (repo1, like Scaleway Object Storage) and
  Garage plain (repo2, like the NAS over WireGuard, through Caddy's shim).

Not real:

- The machines: systemd containers (`node.Dockerfile`) capped at 2 vCPU and
  2 GB, a DEV1-S. Debian trixie, as the module's image.
- The certificate: a lab CA (`certificate = { static = ... }`). The ACME path
  (lego, HTTP-01) needs a real zone and isn't exercised here.
- `terraform apply -replace` is `docker stop` (systemd shuts down cleanly)
  and a new container with an empty disk, on the same address.
- DNS: the nodes resolve through 9.9.9.9 directly (Docker's own resolver
  lives on NAT rules the node's nftables replaces).
- repo2 is plain HTTP on the lab network rather than over WireGuard, so the
  lab opens its port (`egress_tcp_ports`).

## Scenarios

| Scenario | What it does | What must hold |
|---|---|---|
| `up` | A new cluster from nothing (`etcd.bootstrap = true`), then the login token into the runtime key and bootstrap off | 3 etcd members, a Patroni leader and a sync standby, ZITADEL init + setup once, both nodes ready through Caddy, discovery and the login page public, a real login on each node, the session API and asset uploads refused outside the allowlist, booted hash = desired, full backups to both repos |
| `bypass` | POSTs from outside to the login app's API proxy paths (`/ui/v2/login/{assets,oauth,oidc,saml,.well-known,idps}/...`), in other case, with doubled slashes, `%2f`, `%61`, `..`, a backslash; the per-node name | every one refused (404 from the login rule, 403 when Caddy's path cleaning lands it under the admin allowlist); the login page, its static files and a real login still work; `zitadel-a.<domain>` serves discovery, keys and the login page from a's own upstreams, and nothing else |
| `peerdown` | b stopped, then a new release | a keeps the old release while b is down (its journal says why), still serves; once b is back a takes it, b follows after the soak, the release is `ok` |
| `loginpat` | A login token that doesn't work | marked `failed` on the canary, a back on the good token, b never takes it, both login pages work |
| `canary` | A release whose Caddy can't start (busybox) | marked `failed` after 3 checks, the canary back on the previous release, b never runs it, the metric says failed; then b rebuilt while the release is failed comes up on the previous release |
| `witnesslate` | A new cluster with the witness down for 3 minutes; b's Patroni without its start gate (the old unit) | the two nodes make quorum but etcd stays at cluster version 3.0; a's Patroni waits and says why, never a 404; b's gets 404s; once the witness is up the version moves to 3.5, Patroni gets a leader and a synchronous standby without a hand, b's watchdog restarts its Patroni; then a running Patroni keeps its process and gets no 404 through a 90 s loss of quorum |
| `joinfail` | b rebuilt while the witness and a's etcd are down | b's etcd doesn't start and makes no new cluster; once quorum is back b joins the same cluster |
| `roll` | The Patroni replica replaced, then the leader after the roll's own Patroni switchover (one leader change), while a client logs in every second (a first, b when a doesn't answer, like a browser with two A records) | failed logins only in one window, at the leader change, at most 10 s (`ROLL_MAX_FAIL_S`) |
| `restore` | Everything lost: both nodes and the witness wiped, `db.generation` and `etcd.generation` bumped, restore from repo1; then again from repo2 alone | ready, every event back, login works, both nodes ready |
| `gate` | Both nodes need a reboot at once; the "reboot" stops Patroni and the converge, like a boot that takes its time | exactly one reboots, the other refuses; the hold stays in etcd after the gate exits, the metric shows it, the other node can't take the lock; once the node serves again it deletes the hold, then the other node reboots; the module refuses both nodes on the same reboot day |
| `memory` | Steady state after the logins | reported, not checked |

## Last results

One local run on 2026-12-11, before the current changes to the bootstrap guard, on a 2-CPU,
2 GB-per-node lab (Docker on a Mac): **84 checks, 0 failed.** Every scenario
had passed on its own first; the numbers below are all from that one run.

| scenario | checks | notes |
|---|---|---|
| `up` | 20/20 | includes port 80: every boot file unpacked from the three grouped keys; a token only a has, fetched through a and through b (b's Caddy asks a over WireGuard); a missing token asked of b is a 404 after one hop; a marked request is answered locally only; other paths redirect to HTTPS |
| `bypass` | 20/20 | |
| `peerdown` | 7/7 | |
| `loginpat` | 4/4 | |
| `canary` | 7/7 | |
| `joinfail` | 5/5 | |
| `roll` | 5/5 | 213 logins, 0 failed; it switches over only once Patroni names the new node its synchronous standby, before replacing the old primary |
| `gate` | 9/9 | |
| `restore` | 7/7 | repo1: 3058 events back; repo2 alone: 3117 |
| `memory` | reported | a 599 MiB, b 461 MiB of 2 GiB |

Not exercised here: lego against a real ACME server (the lab uses a static certificate; the challenge forwarding is tested with a hand-written token), Scaleway's own stop
during a replace, the Kubernetes witnesses, `archive-push-queue-max`
overflow, the etcd defrag timer, a release refused for not being in
`images_allowed`, the schema-ahead alert path.

Bugs the lab found, all fixed: the scope guard read `/service/` instead of
`/patroni/`; a first release had no `current` to roll back to; Caddy started
before its allowlist file existed and crash-looped; `/debug/ready` is 404 through
Caddy; `stanza-create` has no `--repo`; no backup after a Patroni role change;
the reboot gate exited silently under `set -e`, then `etcdctl lock` read the
gate's re-exec marker as its own flag; with serverAuth-only member
certificates, etcd's JSON gateway (Patroni's only API) was refused by its own
member until it got the client certificate; the release guard ran a script
from a noexec `/tmp` and failed forever; ZITADEL picked its instance from
`X-Forwarded-Host` on the per-node name; init's trailing newline on the
login token read as a token change.
