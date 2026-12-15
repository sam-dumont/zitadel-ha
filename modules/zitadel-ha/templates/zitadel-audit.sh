#!/bin/bash
# zitadel-audit: ZITADEL's security events to the journal, one JSON line each
# (SYSLOG_IDENTIFIER zitadel-audit), which Vector ships with kind=audit when
# logs are on. Delivered by zitadel-ops; a loop under systemd.
#
# It reads the event store straight from the local Postgres, as the
# read-only role zitadel_audit (SELECT on eventstore.events2, nothing else),
# rather than the admin events API: no API token on the box, the store's
# global position as the cursor (the API's sequence counts per aggregate),
# and it works while ZITADEL itself is down.
#
# Only the Patroni leader ships, so each event goes out once; the cursor sits
# in the zitadel_audit database, replicated synchronously, so the new leader
# picks up where the old one stopped (a batch in flight at a failover can go
# out twice). Events younger than 10 s wait for the next round: positions are
# given before commit, so a slow transaction can land behind a later one.
# The late-commit window: an event whose transaction commits more than 10 s
# after its position was given can land behind the cursor and is never
# shipped. ZITADEL's pushes are short; a commit that slow means a database
# in trouble, which its own alerts cover.
#
# The scan is bounded by created_at (ZITADEL's es_active_instances index):
# position is the push's clock_timestamp() in epoch seconds, created_at the
# transaction's start, so an event past the cursor has created_at after the
# cursor's time minus that transaction's length; an hour of margin.
#
# Fields are picked one by one (never the payload): no password hash, code
# or key leaves the database. Events verified on ZITADEL v4.22.0:
# every type listed; the client address is in session.added (from the login
# UI's X-Forwarded-For, which Caddy sets) and oidc_session.added. A failed
# check on a user carries no address: it is taken from that user's latest
# session (ip_source=session), started at most 15 minutes before.
#
# Login v2 goes through the Session API: a password check writes the user's
# password.check.* event as well as session.password.checked, but a passkey
# or TOTP login writes only session.<factor>.checked (on the session, whose
# user is in its session.user.checked). Credentials (passkeys, U2F, TOTP,
# OTP SMS/email, recovery codes, password) ship when added, verified and
# removed. An unknown login name writes nothing at all (Caddy's log has it).
#
# A type added to the list is backfilled once, 24 hours back up to the
# cursor (table shipped_types): the cursor had already gone past its events.
# They keep their own time, so a log rule's window won't fire on them.
set -euo pipefail
trap 'echo "zitadel-audit: stopped at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR
export PGHOST=127.0.0.1 PGUSER=zitadel_audit PGCONNECT_TIMEOUT=5
# PGPASSWORD from the unit's EnvironmentFile (/etc/zitadel/audit.env).
self=${ZITADEL_AUDIT_SELF:?}
interval=${ZITADEL_AUDIT_INTERVAL:-20}

types="{user.human.password.check.failed,user.human.password.check.succeeded,\
user.human.mfa.otp.check.failed,user.human.mfa.otp.sms.check.failed,user.human.mfa.otp.email.check.failed,\
user.human.mfa.u2f.token.check.failed,user.human.passwordless.token.check.failed,\
user.human.mfa.recoverycode.check.failed,user.human.mfa.otp.check.reused,\
user.human.mfa.otp.check.succeeded,user.human.mfa.otp.sms.check.succeeded,user.human.mfa.otp.email.check.succeeded,\
user.human.mfa.u2f.token.check.succeeded,user.human.passwordless.token.check.succeeded,\
user.human.mfa.recoverycode.check.succeeded,user.locked,user.unlocked,\
user.human.password.code.added,user.human.password.changed,\
user.human.passwordless.token.added,user.human.passwordless.token.verified,\
user.human.passwordless.initialization.code.added,\
user.human.mfa.u2f.token.added,user.human.mfa.u2f.token.verified,\
user.human.mfa.otp.added,user.human.mfa.otp.verified,\
user.human.mfa.otp.sms.added,user.human.mfa.otp.email.added,\
user.human.mfa.recoverycode.added,user.human.mfa.recoverycode.removed,\
session.password.checked,session.webAuthN.checked,session.totp.checked,\
session.otp.sms.checked,session.otp.email.checked,session.recoveryCode.checked,\
session.intent.checked,\
user.human.added,user.human.selfregistered,user.machine.added,user.removed,user.deactivated,\
user.human.externalidp.added,user.pat.added,user.machine.key.added,user.machine.secret.set,\
user.human.mfa.otp.removed,user.human.mfa.otp.sms.removed,user.human.mfa.otp.email.removed,\
user.human.mfa.u2f.token.removed,user.human.passwordless.token.removed,\
instance.member.added,instance.member.changed,instance.member.removed,\
org.member.added,org.member.changed,project.member.added,project.member.changed,\
oidc_session.added}"

# batch <position> <in_tx_order> [types] [upto]: the events after the cursor,
# of the given types (all by default), before position upto (none by default).
batch() {
  psql -d zitadel -X -At -v ON_ERROR_STOP=1 -v cursor="$1" -v cursor_order="$2" \
    -v types="${3:-$types}" -v upto="${4:-Infinity}" <<'SQL'
with ev as (
  select e.position, e.in_tx_order, e.created_at, e.event_type, e.aggregate_type,
         e.aggregate_id, e.owner, e.creator, e.payload,
         case
           when e.aggregate_type = 'user' then e.aggregate_id
           when e.event_type = 'oidc_session.added' then e.payload->>'userID'
           when e.event_type like '%.member.%' then e.payload->>'userId'
           when e.aggregate_type = 'session' then (
             select c.payload->>'userID' from eventstore.events2 c
             where c.aggregate_type = 'session' and c.aggregate_id = e.aggregate_id
               and c.event_type = 'session.user.checked' and c.position <= e.position
             order by c.position desc limit 1)
         end as user_id
  from eventstore.events2 e
  where (e.position, e.in_tx_order) > (:'cursor'::numeric, :'cursor_order'::int)
    and e.created_at >= to_timestamp(:'cursor'::numeric) - interval '1 hour'
    and e.created_at < now() - interval '10 seconds'
    and e.position < :'upto'::numeric
    and e.event_type = any(:'types'::text[])
  order by e.position, e.in_tx_order
  limit 500
),
console as (
  select payload->>'clientId' as client_id from eventstore.events2
  where aggregate_type = 'instance' and event_type = 'instance.iam.console.set'
  order by position desc limit 1
)
select json_strip_nulls(json_build_object(
  'ts', to_char(ev.created_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
  'position', ev.position::text,
  'in_tx_order', ev.in_tx_order,
  'event', ev.event_type,
  'aggregate', ev.aggregate_type,
  'org_id', ev.owner,
  'user_id', ev.user_id,
  'user', un.name,
  'actor_id', ev.creator,
  'actor', an.name,
  'outcome', case
    when ev.event_type like '%.check.failed' or ev.event_type like '%.check.reused' then 'failure'
    when ev.event_type like '%.check.succeeded' or ev.event_type = 'oidc_session.added'
      or ev.event_type like 'session.%.checked' then 'success' end,
  'src_ip', coalesce(nullif(ev.payload->'userAgent'->>'ip', ''), nullif(sa.ua->>'ip', ''), nullif(ss.ua->>'ip', '')),
  'ip_source', case
    when nullif(ev.payload->'userAgent'->>'ip', '') is not null then 'oidc_session'
    when nullif(sa.ua->>'ip', '') is not null or nullif(ss.ua->>'ip', '') is not null then 'session' end,
  'user_agent', coalesce(ev.payload->'userAgent'->>'description', sa.ua->>'description', sa.ua->'header'->'user-agent'->>0,
    ss.ua->>'description', ss.ua->'header'->'user-agent'->>0),
  'client_id', ev.payload->>'clientID',
  'console', case when ev.event_type = 'oidc_session.added'
    then coalesce(ev.payload->>'clientID' = (select client_id from console), false) end,
  'auth_methods', ev.payload->'authMethods',
  'roles', ev.payload->'roles',
  'idp_id', coalesce(ev.payload->>'idpConfigId', ev.payload->>'idpConfigID'),
  'admin', case when ev.user_id is not null then coalesce(adm.is_admin, false) end
))
from ev
left join lateral (
  select payload->>'userName' as name from eventstore.events2 u
  where u.aggregate_type = 'user' and u.aggregate_id = ev.user_id
    and u.event_type in ('user.human.added', 'user.human.selfregistered', 'user.machine.added', 'user.username.changed')
  order by u.position desc limit 1
) un on true
left join lateral (
  select payload->>'userName' as name from eventstore.events2 u
  where u.aggregate_type = 'user' and u.aggregate_id = ev.creator
    and u.event_type in ('user.human.added', 'user.human.selfregistered', 'user.machine.added', 'user.username.changed')
  order by u.position desc limit 1
) an on true
left join lateral (
  select s.payload->'user_agent' as ua
  from eventstore.events2 c
  join eventstore.events2 s on s.aggregate_type = 'session' and s.aggregate_id = c.aggregate_id
    and s.event_type = 'session.added'
  where ev.aggregate_type = 'user'
    and c.aggregate_type = 'session' and c.event_type = 'session.user.checked'
    and c.payload->>'userID' = ev.aggregate_id
    and c.created_at between ev.created_at - interval '15 minutes' and ev.created_at + interval '5 seconds'
  order by c.created_at desc limit 1
) ss on true
left join lateral (
  -- A session event's own session.
  select s.payload->'user_agent' as ua from eventstore.events2 s
  where ev.aggregate_type = 'session'
    and s.aggregate_type = 'session' and s.aggregate_id = ev.aggregate_id and s.event_type = 'session.added'
  limit 1
) sa on true
left join lateral (
  select m.event_type in ('instance.member.added', 'instance.member.changed') as is_admin
  from eventstore.events2 m
  where m.aggregate_type = 'instance' and m.event_type like 'instance.member.%'
    and m.payload->>'userId' = ev.user_id
    -- As of the event: a key made before the user became an admin is not
    -- an admin's key.
    and (m.position, m.in_tx_order) < (ev.position, ev.in_tx_order)
  order by m.position desc, m.in_tx_order desc limit 1
) adm on true
order by ev.position, ev.in_tx_order;
SQL
}

# The cursor is (position, in_tx_order): one transaction's events share a
# position, and a batch can stop in the middle of one.
cursor() { psql -d zitadel_audit -X -At -F ' ' -v ON_ERROR_STOP=1 -c "select position, in_tx_order from cursor where id = 1"; }
save() {
  psql -d zitadel_audit -X -At -v ON_ERROR_STOP=1 -v p="$1" -v o="$2" >/dev/null <<'SQL'
insert into cursor (id, position, in_tx_order) values (1, :'p', :'o')
on conflict (id) do update set position = excluded.position, in_tx_order = excluded.in_tx_order;
SQL
}
head_position() {
  [ "$(psql -d zitadel -X -At -c "select to_regclass('eventstore.events2') is not null")" = t ] || return 1
  psql -d zitadel -X -At -v ON_ERROR_STOP=1 -c "select coalesce(max(position), 0) from eventstore.events2"
}
types_before="user.human.password.check.failed,user.human.password.check.succeeded,\
user.human.mfa.otp.check.failed,user.human.mfa.otp.sms.check.failed,\
user.human.mfa.otp.email.check.failed,\
user.human.mfa.u2f.token.check.failed,\
user.human.passwordless.token.check.failed,\
user.human.mfa.recoverycode.check.failed,user.locked,user.unlocked,\
user.human.password.code.added,user.human.password.changed,\
user.human.added,user.human.selfregistered,user.machine.added,\
user.removed,user.deactivated,user.human.externalidp.added,\
user.pat.added,user.machine.key.added,user.machine.secret.set,\
user.human.mfa.otp.removed,user.human.mfa.otp.sms.removed,\
user.human.mfa.otp.email.removed,user.human.mfa.u2f.token.removed,\
user.human.passwordless.token.removed,instance.member.added,\
instance.member.changed,instance.member.removed,org.member.added,\
org.member.changed,project.member.added,project.member.changed,\
oidc_session.added"
# The types already shipped from the cursor on; a new one is backfilled.
shipped() {
  psql -d zitadel_audit -X -At -v ON_ERROR_STOP=1 -q <<'SQL'
set client_min_messages = warning;
create table if not exists shipped_types (type text primary key);
select coalesce(string_agg(type, ','), '') from shipped_types;
SQL
}
mark_shipped() {
  psql -d zitadel_audit -X -At -v ON_ERROR_STOP=1 -q -v types="$1" <<'SQL'
insert into shipped_types select unnest(:'types'::text[]) on conflict do nothing;
SQL
}
# Ship the events of types not yet shipped, from 24 hours back to the cursor.
backfill() {
  local cur=$1 have new from out
  have=$(shipped) || return 1
  # Before shipped_types existed the list was this; its
  # events went out already.
  [ -n "$have" ] || have=$types_before
  have=",$have,"
  new=$(tr -d '{}' <<<"$types" | tr ',' '\n' | while read -r t; do
    case "$have" in *",$t,"*) ;; *) printf '%s,' "$t" ;; esac
  done)
  [ -n "$new" ] || return 0
  new="{${new%,}}"
  from=$(( $(date +%s) - 86400 ))
  local p=$from o=0
  # A failed query leaves the types unmarked: the next round tries again.
  while :; do
    out=$(batch "$p" "$o" "$new" "${cur% *}") || return 1
    [ -n "$out" ] || break
    printf '%s\n' "$out"
    p=$(jq -rs 'last | .position' <<<"$out"); o=$(jq -rs 'last | .in_tx_order' <<<"$out")
  done
  # Every listed type now goes out from the cursor on.
  mark_shipped "$types" || return 1
  echo "{\"event\":\"zitadel-audit.backfilled\",\"note\":\"types $new from $from\"}"
}
leader() { [ "$(curl -s -o /dev/null -w '%{http_code}' "http://$self:8008/primary")" = 200 ]; }

backfilled=
while :; do
  if leader; then
    cur=$(cursor)
    if [ -z "$cur" ]; then
      # First run: from the head, never the history (the Cloud import would
      # replay as new events).
      # No event store yet (before ZITADEL's init): wait for it.
      if head=$(head_position 2>/dev/null) && [ -n "$head" ]; then
        save "$head" 2147483647
        shipped >/dev/null && mark_shipped "$types"
        echo '{"event":"zitadel-audit.started","note":"cursor set at the head of the event store"}'
      fi
    else
      [ -n "$backfilled" ] || { backfill "$cur" && backfilled=1; }
      out=$(batch "${cur% *}" "${cur#* }")
      if [ -n "$out" ]; then
        printf '%s\n' "$out"
        save "$(jq -rs 'last | .position' <<<"$out")" "$(jq -rs 'last | .in_tx_order' <<<"$out")"
      fi
    fi
  fi
  sleep "$interval"
done
