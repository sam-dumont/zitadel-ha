#!/bin/bash
# Patroni's post_bootstrap: the roles and databases ZITADEL and the audit
# shipper use. Idempotent: it also runs after a restore from backup.
set -euo pipefail
trap 'echo "zitadel-pg-bootstrap: stopped at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR
. /etc/patroni/secrets.env
export PG_ZITADEL PG_AUDIT
# The passwords reach psql through its environment (\getenv), never its
# command line: a process list shows argv to every user on the box.
psql -X -v ON_ERROR_STOP=1 "$1" <<'SQL'
\getenv zpw PG_ZITADEL
\getenv apw PG_AUDIT
select format('create role zitadel login createdb password %L', :'zpw')
  where not exists (select from pg_roles where rolname = 'zitadel') \gexec
select 'create database zitadel owner zitadel'
  where not exists (select from pg_database where datname = 'zitadel') \gexec
select format('create role zitadel_audit login password %L', :'apw')
  where not exists (select from pg_roles where rolname = 'zitadel_audit') \gexec
select 'create database zitadel_audit owner zitadel_audit'
  where not exists (select from pg_database where datname = 'zitadel_audit') \gexec
revoke all on database zitadel_audit from public;
\connect zitadel_audit
set role zitadel_audit;
create table if not exists cursor (id int primary key, position numeric not null);
alter table cursor add column if not exists in_tx_order int not null default 0;
SQL
