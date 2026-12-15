#!/bin/bash
# Exercise the exact script installed on the nodes, with a temporary data
# directory and no etcd or S3 connections.
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed -n '/^cat > .*scope-guard.*GUARD/,$p' ../modules/zitadel-ha/templates/zitadel-ops.sh |
  sed -e '1d' -e '/^GUARD$/,$d' -e "s|/etc/zitadel-ha/node.json|$tmp/node.json|g" \
      -e "s|/var/lib/postgresql/17|$tmp|g" > "$tmp/guard"
test -s "$tmp/guard"
echo '{"scope":"test","stanza":"test","db_restore":false,"repos":[{"index":1},{"index":2}]}' > "$tmp/node.json"
etcdctl() { return 0; }
timeout() {
  case "$*" in
    *--repo=2*)
      case "$case_name" in
        unavailable) return 1 ;;
        invalid) echo '[]'; return ;;
        error) echo '[{"repo":[{"status":{"code":99}}]}]'; return ;;
        populated) echo '[{"repo":[{"status":{"code":0}}],"backup":[{}]}]'; return ;;
      esac ;;
  esac
  echo '[{"repo":[{"status":{"code":1}}],"backup":[]}]'
}
export -f etcdctl timeout
export case_name
for case_name in unavailable invalid error populated; do
  if bash "$tmp/guard" >/dev/null; then echo "Unsafe initdb with $case_name repo" >&2; exit 1; fi
  test ! -f "$tmp/zitadel-ha.scope"
done
case_name=fresh
bash "$tmp/guard"
test "$(cat "$tmp/zitadel-ha.scope")" = test
echo "Scope guard passed all five cases"
