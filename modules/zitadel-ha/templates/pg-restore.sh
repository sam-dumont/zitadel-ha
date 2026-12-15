#!/bin/bash
# Patroni's bootstrap when db.generation > 1: the newest backup from the
# first repo that has one (pgBackRest tries them in order), WAL replayed to
# the end of the archive.
set -euo pipefail
trap 'echo "zitadel-pg-restore: stopped at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR
stanza=$(jq -r .stanza /etc/zitadel-ha/node.json)
exec pgbackrest --stanza="$stanza" --delta restore
