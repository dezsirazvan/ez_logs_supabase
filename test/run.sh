#!/usr/bin/env bash
# End-to-end tests for sql/install.sql on a local Supabase stack (Docker + supabase CLI).
# Every check uses Supabase's real services: PostgREST, Auth, Storage, pg_net, pg_cron.
#   cd test && npm install && bash run.sh
set -uo pipefail
cd "$(dirname "$0")"
# Another Postgres major: SB_WORKDIR=pg15 bash run.sh (its own stack and ports, never the default one).
SB_WORKDIR="${SB_WORKDIR:-.}"
SB="npx supabase --workdir $SB_WORKDIR"
PROJECT="$(sed -n 's/^project_id = "\(.*\)"/\1/p' "$SB_WORKDIR/supabase/config.toml")"
case "$PROJECT" in ezlogs-supabase-test*) ;; *) echo "refusing: $SB_WORKDIR is not an ezlogs-supabase-test project" >&2; exit 1 ;; esac
HERE="$PWD"
INSTALL="$HERE/../sql/install.sql"
PORT="${RECEIVER_PORT:-8799}"
WORK="$(mktemp -d "$HOME/.ezlogs-supabase-test.XXXXXX")"   # under $HOME: shared with Docker
LOG="$WORK/received.jsonl"; STATUS="$WORK/status"
: > "$LOG"; echo 202 > "$STATUS"
PASS=0; FAIL=0

[ -d node_modules ] || npm install --silent
$SB status >/dev/null 2>&1 || $SB start -x studio,imgproxy,edge-runtime,logflare,vector,supavisor >/dev/null   # the mail catcher stays: a real invitation sends an email
eval "$($SB status -o env 2>/dev/null | grep -E '^(DB_URL|API_URL|PUBLISHABLE_KEY|SECRET_KEY)=')"
export API_URL PUBLISHABLE_KEY SECRET_KEY
DB="$DB_URL"
# Only this project's own stack (its own ports, 5532x): another project's stack is someone's dev data,
# and this script drops tables. The DB_URL port must be the one Docker publishes for our container.
OWN_PORT="$(docker port supabase_db_$PROJECT 5432/tcp 2>/dev/null | head -1 | sed 's/.*://')"
case "$DB_URL" in
  *"127.0.0.1:${OWN_PORT:-none}/"*) ;;
  *) echo "refusing: DB_URL is not the $PROJECT stack (port ${OWN_PORT:-not running})" >&2; exit 1 ;;
esac
q() { psql "$DB" -X -At -v ON_ERROR_STOP=1 -c "$1"; }

# The receiver runs in Supabase's own Docker network, as EZLogs would sit on the internet:
# Docker Desktop's host.docker.internal proxy cuts large uploads, which would test it, not us.
NET="$(docker network ls --format '{{.Name}}' | grep -m1 -x "supabase_network_$PROJECT")"
docker rm -f ezlogs-test-receiver >/dev/null 2>&1
docker run -d --rm --name ezlogs-test-receiver --network "$NET" -v "$HERE:/app:ro" -v "$WORK:/work" \
  python:3.12-alpine python -I /app/receiver.py /work/received.jsonl /work/status "$PORT" >/dev/null
ENDPOINT="http://ezlogs-test-receiver:$PORT/api/ingest/postgres"
trap 'docker rm -f ezlogs-test-receiver >/dev/null 2>&1; rm -rf "$WORK"' EXIT

ok()   { PASS=$((PASS + 1)); echo "  ok   $1"; }
bad()  { FAIL=$((FAIL + 1)); echo "  FAIL $1${2:+ ($2)}"; }
check() { local name="$1"; shift; if out="$("$@" 2>&1)"; then ok "$name"; else bad "$name" "$out"; fi; }
# Python assertion over every row received so far: `rows` (list of dicts), `posts` (bodies).
expect() {
  local name="$1" code="$2"
  check "$name" python3 -I -c "
import json, sys
posts = [json.loads(l)['body'] for l in open('$LOG') if l.strip()]
rows = [r for p in posts for r in p['rows']]
$code" "${@:3}"
}
wait_until() { for _ in $(seq 1 "${2:-30}"); do eval "$1" && return 0; sleep 1; done; return 1; }
received() { python3 -I -c "import json;print(sum(len(json.loads(l)['body']['rows']) for l in open('$LOG') if l.strip()))"; }
outbox() { q "select count(*) from ezlogs.outbox"; }
flush_job() { q "select count(*) from cron.job where jobname = 'ezlogs-flush'"; }
# 1 when the table has EZLogs capture (statement triggers, or the row trigger), else 0.
tracked() { q "select count(distinct tgrelid) from pg_trigger where tgname like 'ezlogs\\_capture%' and tgrelid = '$1'::regclass"; }
all_tracked() { q "select count(distinct tgrelid) from pg_trigger where tgname like 'ezlogs\\_capture%' and not tgisinternal"; }

echo "== same sensitive-column rules as ezlogs-nextjs"
NEXT_SQL="$HERE/../../ez_logs_agent_nextjs/sql/postgres/00_install.sql"
[ -f "$NEXT_SQL" ] || echo "  skip (ezlogs-nextjs not checked out next to this repo)"
[ -f "$NEXT_SQL" ] && check "is_sensitive_key patterns are identical" python3 -I -c "
import re, sys
def patterns(path):
    body = open(path).read().split('is_sensitive_key(k text)')[1].split('\$\$')[1]
    return re.findall(r\"'(\(.*?\))'\", body)
a, b = patterns('$INSTALL'), patterns('$NEXT_SQL')
assert a and a == b, (a, b)"

echo "== setup: a small app (tables, RLS, a storage bucket)"
q "select ezlogs.uninstall()" >/dev/null 2>&1
psql "$DB" -X -q -v ON_ERROR_STOP=1 <<'SQL' || { echo "app setup failed"; exit 1; }
DROP TABLE IF EXISTS public.items, public.feedback, public.later_table, public.pre_connect, public.api_tokens, public.wide, public.invoices, public.bills, public."order-items", public.docs15, public.bulk15, public.pairs15, public.vars15, public.keys15, public.orders15, public.purchases15, public.emb15, public.part15, public.pairs16, public.boxes, public.huge15, public.orphan15, public.schema_migrations_x, public.ar_internal_metadata, public.alias15, public.defer15, public.vc15, public.solo15, public.parent15, public.plain15, public.app_secrets15, public.stale15, public.big15, public.types15, public.ren16, public.inh16_child, public.inh16, public.inh17_child, public.inh17, public.bookings154, public.classes154, public.profiles154, public.contacts154, public.members, public.team_members, public.invitees, public.coach_bios154, public.athletes154, public.contacts16, public.phone_numbers, public.budget16, public.defer163, public.docs17, public.part17, public.wide17, public.bulk17, public.tiers172, public.links173, public.log173, public.keys173, public.old173, public.part173, public.inh173, public.jid173, public.jpk173, public.tid173, public.dom173 CASCADE;
DROP DOMAIN IF EXISTS public.doc173b, public.doc173;
DROP OPERATOR IF EXISTS public.= (public.plan_tier, public.plan_tier);
DROP FUNCTION IF EXISTS public.tier_eq_any(public.plan_tier, public.plan_tier);
DROP TYPE IF EXISTS public.plan_tier;
CREATE EXTENSION IF NOT EXISTS vector WITH SCHEMA extensions;
CREATE TABLE public.items (id bigserial PRIMARY KEY, name text UNIQUE NOT NULL, secret_token text,
                           settings jsonb, notes text, pairs jsonb[], created_by uuid DEFAULT auth.uid());
ALTER TABLE public.items ENABLE ROW LEVEL SECURITY;
CREATE POLICY items_team ON public.items FOR ALL TO authenticated USING (true) WITH CHECK (true);
GRANT ALL ON public.items TO authenticated, service_role;
GRANT USAGE ON SEQUENCE public.items_id_seq TO authenticated, service_role;
-- 1.7.1: a database function the app calls through PostgREST (supabase.rpc): its rows say which one.
CREATE OR REPLACE FUNCTION public.add_item(p_name text) RETURNS void LANGUAGE sql SECURITY INVOKER
  AS $fn$ INSERT INTO public.items(name) VALUES (p_name) $fn$;
GRANT EXECUTE ON FUNCTION public.add_item(text) TO authenticated;
NOTIFY pgrst, 'reload schema';
CREATE TABLE public.feedback (id bigserial PRIMARY KEY, message text NOT NULL);
ALTER TABLE public.feedback ENABLE ROW LEVEL SECURITY;
CREATE POLICY feedback_in ON public.feedback FOR INSERT TO anon WITH CHECK (true);
GRANT INSERT ON public.feedback TO anon; GRANT USAGE ON SEQUENCE public.feedback_id_seq TO anon;
INSERT INTO storage.buckets (id, name, public) VALUES ('files', 'files', false) ON CONFLICT DO NOTHING;
DROP POLICY IF EXISTS files_rw ON storage.objects;
CREATE POLICY files_rw ON storage.objects FOR ALL TO authenticated USING (bucket_id = 'files') WITH CHECK (bucket_id = 'files');
-- 1.5.4: rows that exist before the install. A class a booking points at; a profile (a person:
-- keyed by auth.users) a booking points at too; a contact list (a person's e-mail) the same.
DELETE FROM auth.users WHERE id = '00000000-0000-0000-0000-0000000001a4';
INSERT INTO auth.users (id, aud, role, email) VALUES ('00000000-0000-0000-0000-0000000001a4', 'authenticated', 'authenticated', 'member154@example.com');
CREATE TABLE public.profiles154 (id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE, name text, full_name text);
-- A row per sign-in account (its key is the account's id), named like nothing in particular.
CREATE TABLE public.coach_bios154 (id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE, title text);
-- One row per account through a unique user_id: a table of people under another name.
CREATE TABLE public.athletes154 (id bigserial PRIMARY KEY, user_id uuid UNIQUE REFERENCES auth.users(id), name text);
CREATE TABLE public.contacts154 (id bigserial PRIMARY KEY, name text, email text);
-- Made by an account (created_by -> auth.users): still a class, not a person.
CREATE TABLE public.classes154 (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), name text NOT NULL, coach_notes text, api_token text,
  created_by uuid REFERENCES auth.users(id));
-- Tables of people only by their name: no auth.users key, no e-mail column.
CREATE TABLE public.members (id bigserial PRIMARY KEY, name text, profile_id uuid REFERENCES public.profiles154(id));
CREATE TABLE public.team_members (id bigserial PRIMARY KEY, label text);
CREATE TABLE public.invitees (id bigserial PRIMARY KEY, name text);   -- a person role (1.6.4)
CREATE TABLE public.bookings154 (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), title text,
  class_id uuid REFERENCES public.classes154(id), member_id uuid REFERENCES public.profiles154(id),
  coach_id uuid REFERENCES public.coach_bios154(id), athlete_id bigint REFERENCES public.athletes154(id),
  contact_id bigint REFERENCES public.contacts154(id), member2_id bigint REFERENCES public.members(id),
  team_member_id bigint REFERENCES public.team_members(id), invitee_id bigint REFERENCES public.invitees(id));
INSERT INTO public.members (name) VALUES ('Mona Member');
INSERT INTO public.team_members (label) VALUES ('Tess Team');
INSERT INTO public.invitees (name) VALUES ('Ivy Invitee');
INSERT INTO public.profiles154 VALUES ('00000000-0000-0000-0000-0000000001a4', 'Maria Member', 'Maria Full');
INSERT INTO public.coach_bios154 VALUES ('00000000-0000-0000-0000-0000000001a4', 'Bianca Bio');
INSERT INTO public.athletes154 (user_id, name) VALUES ('00000000-0000-0000-0000-0000000001a4', 'Ari Athlete');
INSERT INTO public.contacts154 (name, email) VALUES ('Carl Contact', 'carl@example.com');
INSERT INTO public.classes154 (id, name, coach_notes, api_token, created_by)
  SELECT CASE WHEN g = 1 THEN 'ffffffff-0000-0000-0000-0000000001c1'::uuid ELSE gen_random_uuid() END,
         CASE WHEN g = 1 THEN 'Power Hour' WHEN g = 2 THEN '   ' ELSE 'Class ' || g END, 'private notes', 'tok_secret',
         '00000000-0000-0000-0000-0000000001a4'
    FROM generate_series(1, 1500) g;
INSERT INTO public.bookings154 (title, class_id, member_id) VALUES ('first', 'ffffffff-0000-0000-0000-0000000001c1', '00000000-0000-0000-0000-0000000001a4');
SQL

echo "== install"
check "install applies cleanly" psql "$DB" -X -q -v ON_ERROR_STOP=1 -f "$INSTALL"
check "re-applying (upgrade) is clean too" psql "$DB" -X -q -v ON_ERROR_STOP=1 -f "$INSTALL"
# 1.7.4: a database that already has the ezlogs-nextjs triggers is refused (two shippers would send every
# change twice), and told the command that removes them whole (their log table and functions too).
REFUSED="$(psql "$DB" -X -q -v ON_ERROR_STOP=1 -c "create table public.next174 (id int)" \
  -c "create function public.next174_fn() returns trigger language plpgsql as 'begin return null; end'" \
  -c "create trigger ezlogs_audit after insert on public.next174 for each row execute function public.next174_fn()" \
  -f "$INSTALL" 2>&1 >/dev/null)"
q "drop table public.next174; drop function public.next174_fn()" >/dev/null
check "1.7.4: the ezlogs-nextjs triggers are refused, naming uninstall-triggers" grep -q "already has the ezlogs-nextjs triggers.*npx ezlogs-nextjs@latest uninstall-triggers" <<< "$REFUSED"
# 1.6.3: a vacuum never truncates the outbox's or tx_marks' empty tail (it would lock out capture).
check "the outbox and tx_marks keep their empty pages (vacuum_truncate=false)" test "$(q "select count(*) from pg_class where oid in ('ezlogs.outbox'::regclass, 'ezlogs.tx_marks'::regclass) and 'vacuum_truncate=false' = any(reloptions)")" = 2
q "create table public.pre_connect (id bigserial primary key, label text); insert into public.pre_connect(label) values ('before connect')" >/dev/null
# Someone already signed in before the install: their session must be named once connect runs.
q "delete from auth.sessions where id = '00000000-0000-0000-0000-00000000005e'; delete from auth.users where id = '00000000-0000-0000-0000-0000000000ee';
   insert into auth.users (id, aud, role, email) values ('00000000-0000-0000-0000-0000000000ee', 'authenticated', 'authenticated', 'pre@example.com');
   insert into auth.sessions (id, user_id, created_at) values ('00000000-0000-0000-0000-00000000005e', '00000000-0000-0000-0000-0000000000ee', now())" >/dev/null
check "nothing is recorded before connect" test "$(q "select (select count(*) from ezlogs.outbox) + (select count(*) from pg_trigger where tgname like 'ezlogs\_capture%')")" = 0
# 1.5.3: a branch or preview that runs install.sql (and name_records) but never connects records nothing.
q "select ezlogs.name_records('public.pre_connect', NULL)" >/dev/null
q "insert into public.pre_connect(label) values ('never connected'); update public.pre_connect set label = 'still never connected'" >/dev/null
check "a table named before connect still records nothing until connect (no outbox that never ships)" test "$(q "select (select count(*) from ezlogs.outbox) + (select count(*) from ezlogs.tx_marks)")" = 0
q "CREATE OR REPLACE FUNCTION ezlogs.endpoint() RETURNS text LANGUAGE sql IMMUTABLE SET search_path = ezlogs, pg_temp AS \$\$ SELECT '$ENDPOINT' \$\$" >/dev/null
check "a bad key is refused with a clear message" bash -c "! psql '$DB' -X -At -c \"select ezlogs.connect('ezl_wrongkind', 'https://abc.supabase.co')\" 2>/dev/null"
check "a full API key in the SQL editor is told where the database key is" bash -c "psql '$DB' -X -At -c \"select ezlogs.connect('ezl_wrongkind', 'https://abc.supabase.co')\" 2>&1 | grep -q 'Install & keys, Lovable · Bolt · v0, Create install code'"
KEY="ezldb_$(python3 -c 'import secrets;print(secrets.token_urlsafe(32))')"
check "connect" q "select ezlogs.connect('$KEY', 'https://local-test.supabase.co')"
wait_until "python3 -I -c \"import json,sys; sys.exit(0 if any(json.loads(l)['body']['rows']==[] for l in open('$LOG') if l.strip()) else 1)\"" 15
expect "connect says hello at once (an empty post), before the app writes anything" "
assert any(p['rows']==[] and p['install_id'] for p in posts), len(posts)"
wait_until "[ \"\$(q \"select ezlogs.status()->>'hello'\")\" = 202 ]" 15
check "status shows EZLogs' answer to the hello" test "$(q "select ezlogs.status()->>'hello'")" = 202
wait_until "[ \"\$(tracked public.items)\" = 1 ] && [ \"\$(tracked public.pre_connect)\" = 1 ]" 30
check "the app's tables are attached by the flush job, not inside connect" test "$(tracked public.items)" = 1
check "statement capture: three triggers on a table with a one-column key" test "$(q "select string_agg(tgname, ',' order by tgname) from pg_trigger where tgrelid = 'public.items'::regclass and tgname like 'ezlogs%'")" = "ezlogs_capture_del,ezlogs_capture_ins,ezlogs_capture_upd"
check "the key is in Vault, not in a table" test "$(q "select count(*) from vault.decrypted_secrets where name = 'ezlogs_ingest_key' and decrypted_secret = '$KEY'")" = 1
check "public tables, auth.users and storage.objects are tracked" test "$(all_tracked)" -ge 4
q "create table public.api_tokens (id bigserial primary key, value text)" >/dev/null
check "a table named like a secret is not tracked" test "$(tracked public.api_tokens)" = 0

echo "== 1.5.4: the names of rows that existed before the install, once"
names_sent() { python3 -I -c "import json;print(sum(1 for l in open('$LOG') if l.strip() for r in json.loads(l)['body']['rows'] if r['schema']=='ezlogs'))"; }
wait_until "[ \"\$(q \"select names_sent_at is not null from ezlogs.state\")\" = t ] && [ \"\$(outbox)\" = 0 ]" 60
expect "only tables other tables point to are named (a class made by an account is; a table keyed by the account, named like people or with an email is not)" "
n=[r for r in rows if r['schema']=='ezlogs']
assert n and {r['table'] for r in n}=={'record_names'}, n[:3]
assert {r['new']['table'] for r in n}=={'classes154'}, {r['new']['table'] for r in n}"
expect "each carries only the key and the name, never another column" "
n=[r for r in rows if r['schema']=='ezlogs']
assert all(set(r['new'])=={'table','id','name'} and r['old'] is None and r['claims'] is None and r['resource_id']==r['new']['id'] for r in n)
assert not any(w in json.dumps(r) for r in rows for w in ('private notes', 'tok_secret', 'Maria', 'Carl', 'Mona', 'Tess', 'Ivy', 'Bianca', 'Ari Athlete'))"
expect "at most 1,000 rows per table, the highest keys first, empty names left out" "
n=[r for r in rows if r['schema']=='ezlogs']
assert 990 <= len(n) <= 1000, len(n)
assert all(r['new']['name'] and r['new']['name'].strip()==r['new']['name'] for r in n)
assert any(r['new']['id']=='ffffffff-0000-0000-0000-0000000001c1' and r['new']['name']=='Power Hour' for r in n)"
SENT="$(names_sent)"
psql "$DB" -X -q -v ON_ERROR_STOP=1 -f "$INSTALL" >/dev/null
q "CREATE OR REPLACE FUNCTION ezlogs.endpoint() RETURNS text LANGUAGE sql IMMUTABLE SET search_path = ezlogs, pg_temp AS \$\$ SELECT '$ENDPOINT' \$\$" >/dev/null
q "select ezlogs.connect('$KEY')" >/dev/null
q "select ezlogs.reconcile()" >/dev/null
check "re-applying the install and connecting again sends no names again" test "$(names_sent):$(q "select count(*) from ezlogs.outbox where schema_name = 'ezlogs'")" = "$SENT:0"
# 1.7.1: another key (a move to another EZLogs company, a new key) sends the names again, as a first connect does
# (looked at inside the connect's own transaction, then rolled back: nothing sent under the other key).
check "connecting with another key sends the names again" test "$(psql "$DB" -X -At -v ON_ERROR_STOP=1 -c "begin" -c "select ezlogs.connect('ezldb_another_company_key_000000000000') is not null" -c "select (names_sent_at is null)::text || ':' || (select count(*) from ezlogs.names_sent) from ezlogs.state" -c "rollback" | grep -E "^(true|false):")" = "true:0"
# A table a migration holds locked is tried again later; the others are not sent twice.
wait_until "[ \"\$(outbox)\" = 0 ]" 30
q "delete from ezlogs.names_sent; update ezlogs.state set names_sent_at = null, paused_until = now() + interval '2 minutes'" >/dev/null   # nothing ships meanwhile
psql "$DB" -X -q -c "begin; lock table public.classes154 in access exclusive mode; select pg_sleep(4); commit" >/dev/null &
LOCKER=$!
sleep 1
check "the call with a table locked still succeeds" psql "$DB" -X -q -v ON_ERROR_STOP=1 -c "set lock_timeout = '200ms'; select ezlogs.send_record_names()"
check "a locked table leaves the names unfinished, unmarked, and sends nothing for it" test "$(q "select (names_sent_at is null)::text || ':' || (select count(*) from ezlogs.outbox where schema_name = 'ezlogs') || ':' || (select count(*) from ezlogs.names_sent where table_oid = 'public.classes154'::regclass) from ezlogs.state")" = "true:0:0"
wait "$LOCKER"
q "select ezlogs.send_record_names()" >/dev/null
check "and it is sent once the lock is gone" test "$(q "select (names_sent_at is not null)::text || ':' || (select count(*) from ezlogs.outbox where schema_name = 'ezlogs' and new_row->>'table' = 'classes154') from ezlogs.state")" = "true:$SENT"
q "select ezlogs.send_record_names()" >/dev/null
check "and only once" test "$(q "select count(*) from ezlogs.outbox where schema_name = 'ezlogs'")" = "$SENT"
q "update ezlogs.state set paused_until = null" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 60

echo "== nothing is reachable through Supabase's HTTP API"
check "the ezlogs schema is not served" bash -c "! curl -sf '$API_URL/rest/v1/outbox' -H 'apikey: $PUBLISHABLE_KEY' -H 'Accept-Profile: ezlogs' >/dev/null"
check "connect can't be called over RPC" bash -c "! curl -sf -X POST '$API_URL/rest/v1/rpc/connect' -H 'apikey: $PUBLISHABLE_KEY' -H 'Content-Profile: ezlogs' -H 'Content-Type: application/json' -d '{}' >/dev/null"
check "api roles can't read the outbox" bash -c "! psql '$DB' -X -At -c 'set role authenticated; select count(*) from ezlogs.outbox' >/dev/null 2>&1"

echo "== a signed-in user's click (sign-up, insert, rename, upload, delete, a refused duplicate, sign-in)"
FLOW="$(node flows.mjs user-flow)"; echo "     $FLOW"
USER_ID="$(python3 -c "import json,sys;print(json.loads(sys.argv[1])['userId'])" "$FLOW")"
CID="$(python3 -c "import json,sys;print(json.loads(sys.argv[1])['cid'])" "$FLOW")"
check "the app's own requests all succeeded" python3 -I -c "
import json,sys; f=json.loads(sys.argv[1])
assert f['signUp']=='ok' and f['insert']==201 and f['update']==204 and f['upload']=='ok' and f['delete']==204 and f['rpc']==204, f
assert f['duplicate']==[201,409], f['duplicate']" "$FLOW"
wait_until "[ \"\$(outbox)\" = 0 ]" 30
check "everything was delivered and the outbox is empty" test "$(outbox)" = 0
expect "rows carry the user, verified by Supabase" "
mine=[r for r in rows if r['schema']=='public' and r['table']=='items' and (r.get('claims') or {}).get('sub')=='$USER_ID']
assert len(mine)>=3, len(mine)
c=mine[0]['claims']; assert c['role']=='authenticated' and c['email'].startswith('ana.') and c['name']=='Ana Test' and c['iss'].endswith('/auth/v1'), c
assert len(c.get('session_id',''))==36, c  # the login's session: names browser reports (1.5.0)"
expect "a row written by a database function the app called carries its name, and only that row (1.7.1)" "
by_rpc=[r for r in rows if r['table']=='items' and (r.get('new') or {}).get('name','').startswith('rpc-')]
assert by_rpc and all(r['claims'].get('rpc')=='add_item' for r in by_rpc), [r['claims'] for r in by_rpc]
plain=[r for r in rows if r['table']=='items' and (r.get('new') or {}).get('name','').startswith('item-')]
assert plain and all('rpc' not in r['claims'] for r in plain), [r['claims'] for r in plain]"
expect "the click's requests share the browser's correlation id" "
tagged={(r['table'],r['op']) for r in rows if r.get('correlation_id')=='$CID'}
assert {('items','INSERT'),('items','UPDATE'),('items','DELETE'),('objects','INSERT')} <= tagged, tagged"
expect "sensitive columns never leave the database" "
assert all('secret_token' not in (r.get('new') or {}) and 'secret_token' not in (r.get('old') or {}) for r in rows)"
expect "an update carries before and after" "
u=[r for r in rows if r['table']=='items' and r['op']=='UPDATE' and r.get('correlation_id')=='$CID'][0]
assert u['old']['name'].startswith('item-') and u['new']['name'].startswith('renamed-'), u"
expect "the refused duplicate wrote nothing" "
assert sum(1 for r in rows if (r.get('new') or {}).get('name')=='fixed-duplicate-name')==1"
expect "sign-up is captured from auth.users, with the allowed columns only" "
u=[r for r in rows if r['schema']=='auth' and r['table']=='users' and r['op']=='INSERT' and r['resource_id']=='$USER_ID']
assert u, 'no sign-up row'
assert set(u[0]['new']) <= {'id','email','phone','name','created_at','invited_at','email_confirmed_at','phone_confirmed_at','last_sign_in_at','banned_until','deleted_at','is_anonymous','created_by'}, u[0]['new']
assert u[0]['new']['name']=='Ana Test'
assert u[0]['new']['created_by']=='person', u[0]['new']  # Auth's audit entry names the account itself (1.7.6)"
expect "sign-in shows as last_sign_in_at changing" "
assert any(r['table']=='users' and r['op']=='UPDATE' and (r['old'] or {}).get('last_sign_in_at')!=(r['new'] or {}).get('last_sign_in_at') for r in rows)"
expect "a sign-in sends its new session: its id and user only" "
s=[r for r in rows if r['schema']=='auth' and r['table']=='sessions' and (r.get('new') or {}).get('user_id')=='$USER_ID']
assert s and all(r['op']=='INSERT' for r in s), s
assert all(set(r['new']) <= {'id','user_id','created_at'} for r in s), s[0]['new']"
expect "a session from before the install is sent once, id and user only" "
s=[r for r in rows if r['table']=='sessions' and r['resource_id']=='00000000-0000-0000-0000-00000000005e']
assert len(s)==1 and s[0]['new']=={'id':'00000000-0000-0000-0000-00000000005e','user_id':'00000000-0000-0000-0000-0000000000ee','created_at':s[0]['new']['created_at']}, s"
expect "an upload names the file and its owner" "
o=[r for r in rows if r['schema']=='storage' and r['op']=='INSERT'][0]['new']
assert o['bucket_id']=='files' and o['name'].startswith('$USER_ID/brief-') and o['owner_id']=='$USER_ID' and o['mimetype']=='text/plain', o"
expect "a file's upload and delete are the signed-in person's, from the token Storage checked (1.7.1)" "
f=[r for r in rows if r['schema']=='storage' and r['table']=='objects' and ((r.get('new') or r.get('old') or {}).get('name') or '').startswith('$USER_ID/brief-')]
assert sorted(r['op'] for r in f)==['DELETE','INSERT'], [r['op'] for r in f]
assert all(r['claims'].get('role')=='authenticated' and r['claims'].get('sub')=='$USER_ID' for r in f), [r['claims'] for r in f]
assert all(r.get('correlation_id')=='$CID' for r in f), [r.get('correlation_id') for r in f]"
check "a faked Storage header outside Storage's own login changes nothing" test "$(q "select ezlogs.request_claims()->>'role' from (select set_config('request.jwt.claims', '{\"role\":\"service_role\"}', true), set_config('storage.operation', 'storage.object.delete_many', true), set_config('request.headers', '{\"authorization\":\"Bearer eyJhbGciOiJIUzI1NiJ9.eyJyb2xlIjoiYXV0aGVudGljYXRlZCIsInN1YiI6ImZha2UifQ.x\"}', true)) s")" = "service_role"
expect "every post names the install and the version" "
assert all(p['version']=='1.7.6' and p['install_id'] and p['supabase_url']=='https://local-test.supabase.co' for p in posts)"
check "the key travels only in the Authorization header" python3 -I -c "
import json
for l in open('$LOG'):
    d=json.loads(l); assert d['auth']=='Bearer ezldb_', d['auth']; assert '$KEY' not in json.dumps(d['body'])"

echo "== anonymous visitor and the app server"
node flows.mjs anon >/dev/null; node flows.mjs service >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 20
expect "an anonymous write has role anon and no user" "
f=[r for r in rows if r['table']=='feedback'][0]; assert f['claims']['role']=='anon' and 'sub' not in f['claims'], f['claims']"
expect "a service-role write is marked service_role" "
s=[r for r in rows if r['table']=='items' and (r.get('new') or {}).get('name','').startswith('server-')][0]
assert s['claims']['role']=='service_role', s['claims']"

echo "== a pg_cron job's write says so; a write from psql says nothing"
q "insert into public.items(name) values ('from-psql')" >/dev/null
q "select cron.schedule('ezlogs-test-cron', '1 seconds', \$\$insert into public.items(name) select 'from-cron' where not exists (select 1 from public.items where name = 'from-cron')\$\$)" >/dev/null
cron_rows() { q "select count(*) from public.items where name = 'from-cron'"; }
wait_until "[ \"\$(cron_rows)\" = 1 ]" 20
q "select cron.unschedule('ezlogs-test-cron')" >/dev/null
wait_until "grep -q from-cron '$LOG' && [ \"\$(outbox)\" = 0 ]" 60
expect "a pg_cron job's write is marked scheduler pg_cron, and only that" "
c=[r for r in rows if (r.get('new') or {}).get('name')=='from-cron'][0]
assert c['claims']=={'scheduler': 'pg_cron'}, c['claims']
p=[r for r in rows if (r.get('new') or {}).get('name')=='from-psql'][0]
assert p.get('claims') is None, p['claims']"
check "the test job is gone" test "$(q "select count(*) from cron.job where jobname = 'ezlogs-test-cron'")" = 0

echo "== what never leaves the database"
q "insert into public.items(name, pairs, settings, notes) values ('json-secrets', ARRAY['{\"k\":\"v\",\"api_token\":\"t\"}'::jsonb], '{\"theme\":\"dark\",\"stripe_secret_key\":\"sk_live_x\",\"profile\":{\"password\":\"hunter2\",\"city\":\"Cluj\"}}', repeat('x', 50000))" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 20
expect "secrets inside a json column are removed at every level" "
r=[r for r in rows if (r.get('new') or {}).get('name')=='json-secrets'][0]['new']
assert r['settings']=={'theme':'dark','profile':{'city':'Cluj'}}, r['settings']"
expect "a huge value is replaced by its size, the rest of the row kept" "
r=[r for r in rows if (r.get('new') or {}).get('name')=='json-secrets'][0]['new']
assert r['notes'].endswith('bytes, not recorded]') and r['name']=='json-secrets', r['notes'][:60]"

expect "secrets inside an array of json values are removed too" "
r=[r for r in rows if (r.get('new') or {}).get('name')=='json-secrets'][0]['new']
assert r['pairs']==[{'k':'v'}], r['pairs']"

echo "== a one-time code never leaves the database (Better Auth keeps a reset token in identifier)"
q "create table public.verification (id text primary key, identifier text, value text, \"expiresAt\" timestamptz)" >/dev/null
q "insert into public.verification values ('v1', 'reset-password:Xk3tokenA', '278675:0', now())" >/dev/null
q "create table public.\"OTPCode\" (id bigserial primary key, code text, label text)" >/dev/null
q "insert into public.\"OTPCode\"(code, label) values ('482913', 'otp-row')" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 20
expect "a one-time code table's code and token never leave, its other columns do" "
v=[r for r in rows if r['table'] in ('verification', 'OTPCode')]
assert len(v)==2, v
s=json.dumps(v)
assert 'Xk3token' not in s and '278675' not in s and '482913' not in s, s[:300]
assert [r for r in v if r['table']=='verification'][0]['new'].get('expiresAt'), v"
q "drop table public.verification, public.\"OTPCode\"" >/dev/null

echo "== limits that keep every post under 64 KB (pg_net stalls on bigger bodies)"
q "create table public.wide (id bigserial primary key, $(python3 -c "print(', '.join(f'c{i} text' for i in range(250)))"))" >/dev/null
q "insert into public.wide ($(python3 -c "print(', '.join(f'c{i}' for i in range(250)))")) values ($(python3 -c "print(', '.join(\"repeat('w', 120)\" for i in range(250)))"))" >/dev/null
q "update public.wide set c0 = 'changed'" >/dev/null
q "begin; select set_config('request.jwt.claims', json_build_object('role','authenticated','sub','00000000-0000-0000-0000-00000000000a','user_metadata',json_build_object('full_name', repeat('N', 5000)))::text, true); insert into public.items(name) values ('huge-name'); commit;" >/dev/null
START=$(python3 -c 'import time;print(time.time())')
q "insert into public.items(name, settings) values ('huge-json', (select jsonb_agg(jsonb_build_object('i', g, 'v', repeat('z', 100))) from generate_series(1, 10000) g))" >/dev/null
END=$(python3 -c 'import time;print(time.time())')
check "a 1 MB json value doesn't slow the write" python3 -c "assert $END-$START < 1.0, $END-$START"
wait_until "[ \"\$(outbox)\" = 0 ]" 30
expect "a very wide row is recorded within the limit" "
w=[r for r in rows if r['table']=='wide']
assert len(w)==2 and all(len(json.dumps(r))<41000 for r in w), [len(json.dumps(r)) for r in w]"
expect "a huge user name is cut" "
h=[r for r in rows if (r.get('new') or {}).get('name')=='huge-name'][0]
assert len(h['claims']['name'])==200, len(h['claims']['name'])"
expect "a huge json value is replaced by its size" "
h=[r for r in rows if (r.get('new') or {}).get('name')=='huge-json'][0]['new']
assert h['settings'].endswith('bytes, not recorded]'), str(h['settings'])[:80]"

echo "== the actor follows the claims inside one transaction"
q "begin;
   select set_config('request.jwt.claims', '{\"role\":\"authenticated\",\"sub\":\"00000000-0000-0000-0000-0000000000a1\"}', true);
   insert into public.items(name) values ('as-a1');
   select set_config('request.jwt.claims', '{\"role\":\"authenticated\",\"sub\":\"00000000-0000-0000-0000-0000000000b2\"}', true);
   insert into public.items(name) values ('as-b2');
   commit;" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 20
expect "each row has the user who wrote it" "
a=[r for r in rows if (r.get('new') or {}).get('name')=='as-a1'][0]['claims']['sub']
b=[r for r in rows if (r.get('new') or {}).get('name')=='as-b2'][0]['claims']['sub']
assert a.endswith('a1') and b.endswith('b2'), (a, b)"

echo "== re-attaching an unchanged table takes no lock"
OID_BEFORE=$(q "select oid from pg_trigger where tgname='ezlogs_capture_ins' and tgrelid='public.items'::regclass")
q "select ezlogs.reconcile()" >/dev/null; q "select ezlogs.track('public.items')" >/dev/null
check "the trigger is left as it is" test "$(q "select oid from pg_trigger where tgname='ezlogs_capture_ins' and tgrelid='public.items'::regclass")" = "$OID_BEFORE"

echo "== transactions"
BEFORE=$(received)
q "begin; insert into public.items(name) values ('rolled-back'); rollback;" >/dev/null 2>&1
q "begin; insert into public.items(name) values ('tx-a'); insert into public.items(name) values ('tx-b'); update public.items set name = 'tx-b2' where name = 'tx-b'; commit;" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 20
expect "a rolled-back write is never sent" "assert not any((r.get('new') or {}).get('name')=='rolled-back' for r in rows)"
expect "one transaction's rows share its transaction id" "
t=[r for r in rows if (r.get('new') or {}).get('name','').startswith('tx-')]
assert len(t)==3 and len({r['txid'] for r in t})==1, t"

echo "== 1.5.1: password changes and reset requests (never the hash or a token)"
PW=00000000-0000-0000-0000-0000000000f1
q "delete from auth.users where id = '$PW'; insert into auth.users (id, aud, role, email, encrypted_password) values ('$PW', 'authenticated', 'authenticated', 'pw@example.com', 'hash-one-SECRETHASH');" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 20
BEFORE_PW=$(received)
q "update auth.users set confirmation_token = 'tok-a', recovery_token = 'tok-b' where id = '$PW'" >/dev/null   # tokens only
wait_until "[ \"\$(outbox)\" = 0 ]" 20
q "update auth.users set encrypted_password = 'hash-two-SECRETHASH' where id = '$PW'" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 20
q "update auth.users set recovery_sent_at = now(), recovery_token = 'tok-c' where id = '$PW'" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 20
expect "an update touching only tokens enqueues nothing; a password change and a reset request one each" "
u=[r for r in rows if r['schema']=='auth' and r['table']=='users' and r['op']=='UPDATE' and r['resource_id']=='$PW']
assert len(u)==2, u
p=[r for r in u if r['new'].get('pw_changed')]
assert len(p)==1 and p[0]['new']['pw_changed'] is True, u
s=[r for r in u if r['new'].get('recovery_sent_at')]
assert len(s)==1 and not s[0]['new'].get('pw_changed'), u"
expect "no hash, token or value derived from them is ever sent" "
raw=json.dumps(rows)
assert 'SECRETHASH' not in raw and 'tok-' not in raw and 'encrypted_password' not in raw and 'recovery_token' not in raw
for r in rows:
    if r['table']=='users' and r['resource_id']=='$PW':
        assert set(r['new'] or {}) <= {'id','email','phone','name','created_at','invited_at','email_confirmed_at','phone_confirmed_at','last_sign_in_at','recovery_sent_at','banned_until','deleted_at','is_anonymous','pw_changed','created_by'}, r"
q "delete from auth.users where id = '$PW'" >/dev/null

echo "== 1.7.6: who made an account: the person, the app's server (Admin API), an invitation, or not known"
ACCOUNTS="$(node flows.mjs accounts)"; echo "     $ACCOUNTS"
wait_until "[ \"\$(outbox)\" = 0 ]" 30
expect "each new account says who made it, from Auth's audit entry in its transaction" "
a=json.loads(sys.argv[1])
assert all(v=='ok' for k,v in a.items() if not k.endswith('Id')), a
def made(uid): return [r['new'].get('created_by') for r in rows if r['table']=='users' and r['resource_id']==uid and r['op']=='INSERT']
assert made(a['adminId'])==['app'], made(a['adminId'])            # auth.admin.createUser
assert made(a['confirmedId'])==['app'], made(a['confirmedId'])    # the same, confirmed at once
assert made(a['inviteId'])==['invite'], made(a['inviteId'])       # auth.admin.inviteUserByEmail
assert made(a['linkId'])==['unknown'], made(a['linkId'])          # generateLink: Auth writes no entry
# A later change of the account in the same transaction says the same (the confirmation is the app's).
later=[r['new'].get('created_by') for r in rows if r['table']=='users' and r['resource_id']==a['confirmedId'] and r['op']=='UPDATE' and (r['new'] or {}).get('email_confirmed_at')]
assert later==['app'], later
# A sign-in later, in its own transaction, carries nothing about it.
assert all('created_by' not in (r['new'] or {}) for r in rows if r['table']=='users' and r['op']=='UPDATE' and (r['old'] or {}).get('last_sign_in_at')!=(r['new'] or {}).get('last_sign_in_at') and r['resource_id']=='$USER_ID')" "$ACCOUNTS"
expect "an account inserted by SQL is not known to be anyone's sign-up" "
assert [r['new'].get('created_by') for r in rows if r['table']=='users' and r['resource_id']=='$PW' and r['op']=='INSERT']==['unknown']"
check "the audit trigger runs only for a new account: no function call on other entries" test "$(q "select pg_get_triggerdef(oid) like '%WHEN%new_account%' from pg_trigger where tgname = 'ezlogs_capture' and tgrelid = 'auth.audit_log_entries'::regclass")" = t

echo "== 1.5.0: what an update carries, and what is never read"
q "create table public.docs15 (id bigserial primary key, title text, status text, body text, blob bytea, seen_at timestamptz, settings jsonb);
   grant all on public.docs15 to service_role;" >/dev/null
wait_until "[ \"\$(tracked public.docs15)\" = 1 ]" 10
q "insert into public.docs15 (title, status, body, blob) values ('Plan', 'draft', (select string_agg(md5(random()::text), '') from generate_series(1, 400)), decode(repeat('ab', 20000), 'hex'))" >/dev/null
q "update public.docs15 set status = 'final' where title = 'Plan'" >/dev/null
q "update public.docs15 set status = 'final' where title = 'Plan'" >/dev/null   # changes nothing
wait_until "[ \"\$(outbox)\" = 0 ]" 20
expect "an update carries only what changed, plus the key and the name column" "
u=[r for r in rows if r['table']=='docs15' and r['op']=='UPDATE']
assert len(u)==1, u
assert set(u[0]['new'])=={'id','title','status'} and u[0]['old']['status']=='draft' and u[0]['new']['status']=='final', u[0]"
expect "binary and large values are replaced by their size, never read into the row" "
i=[r for r in rows if r['table']=='docs15' and r['op']=='INSERT'][0]['new']
assert i['blob'].endswith('bytes, not recorded]') and i['body'].endswith('bytes, not recorded]') and i['title']=='Plan', i"

echo "== 1.5.0: columns a person leaves out"
check "ignore_columns says what it set" test "$(q "select ezlogs.ignore_columns('public.docs15', ARRAY['seen_at'])")" = "public.docs15: leaving out seen_at"
check "ignore_columns refuses a column the table doesn't have" bash -c "psql '$DB' -X -At -c \"select ezlogs.ignore_columns('public.docs15', ARRAY['nope'])\" 2>&1 | grep -q 'has no column nope'"
q "update public.docs15 set seen_at = now()" >/dev/null
q "insert into public.docs15 (title, seen_at) values ('Second', now())" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 20
expect "an update that changed only a left-out column is not recorded" "
assert len([r for r in rows if r['table']=='docs15' and r['op']=='UPDATE'])==1"
expect "a left-out column is never sent" "
s=[r for r in rows if r['table']=='docs15' and (r.get('new') or {}).get('title')=='Second'][0]['new']
assert 'seen_at' not in s and s['title']=='Second', s"

echo "== 1.5.0: a statement over 100 rows is one bulk row"
q "create table public.bulk15 (id bigserial primary key, status text, n int, api_key text, meta jsonb); grant all on public.bulk15 to service_role;" >/dev/null
wait_until "[ \"\$(tracked public.bulk15)\" = 1 ]" 10
q "insert into public.bulk15 (status, n, api_key, meta) select 'todo', g, 'k' || g, '{\"api_token\":\"t\"}' from generate_series(1, 500) g" >/dev/null
q "update public.bulk15 set status = 'done', n = n + 1, meta = '{\"api_token\":\"t2\"}'" >/dev/null
q "update public.bulk15 set api_key = 'rotated'" >/dev/null   # only a secret column: nothing to record
q "delete from public.bulk15" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 20
expect "500 inserted rows are one row: how many, and a few ids" "
b=[r for r in rows if r['table']=='bulk15' and r['op']=='INSERT']
assert len(b)==1 and b[0]['row_count']==500 and len(b[0]['bulk']['sample_ids'])==5 and not b[0].get('new'), b"
expect "a bulk update says which columns changed, with the value every row got" "
b=[r for r in rows if r['table']=='bulk15' and r['op']=='UPDATE']
assert len(b)==1 and b[0]['row_count']==500, b
c=b[0]['bulk']['columns']
assert c=={'status':'done','n':{'changed':True},'meta':{'changed':True}}, c"
expect "a bulk delete is one row too" "
b=[r for r in rows if r['table']=='bulk15' and r['op']=='DELETE']
assert len(b)==1 and b[0]['row_count']==500, b"
expect "a bulk row never carries a secret column or a json value" "
b=json.dumps([r for r in rows if r['table']=='bulk15'])
assert 'api_key' not in b and 'rotated' not in b and 'api_token' not in b, b[:300]"
check "no transaction marks are left behind" test "$(q 'select count(*) from ezlogs.tx_marks')" = 0


echo "== 1.5.0: a schema change on a host without event triggers"
q "alter event trigger ezlogs_track_tables disable" >/dev/null
q "alter table public.docs15 drop column status" >/dev/null
q "insert into public.docs15 (title) values ('stale-list')" >/dev/null   # captured by the old triggers: fails safely
check "the app's write succeeded" test "$(q "select count(*) from public.docs15 where title = 'stale-list'")" = 1
q "select ezlogs.queue_reconcile()" >/dev/null
wait_until "[ \"\$(q \"select ezlogs.attach_needed('public.docs15')\")\" = f ]" 20
q "alter event trigger ezlogs_track_tables enable" >/dev/null
q "insert into public.docs15 (title) values ('after-reattach')" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 20
expect "reconcile sees the change and capture works again" "assert any((r.get('new') or {}).get('title')=='after-reattach' for r in rows)"

echo "== 1.5.0: columns named like the capture's own variables"
q "create table public.vars15 (id bigserial primary key, summary text, claims text, cid int, cnt int, found boolean, new text, old text, tg_op text);
   grant all on public.vars15 to service_role;" >/dev/null
wait_until "[ \"\$(tracked public.vars15)\" = 1 ]" 10
q "insert into public.vars15 (summary, claims, cid, cnt, found, new, old, tg_op) values ('s1', 'c1', 1, 1, true, 'n', 'o', 't')" >/dev/null
q "update public.vars15 set summary = 's2'" >/dev/null
q "insert into public.vars15 (summary) select 'bulk' from generate_series(1, 150); update public.vars15 set claims = 'all'" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 20
expect "a table with columns named summary, claims, new, found... is captured" "
v=[r for r in rows if r['table']=='vars15']
ops=[(r['op'], r.get('row_count')) for r in v]
assert ('INSERT', None) in ops and ('UPDATE', None) in ops and ('INSERT', 150) in ops and ('UPDATE', 151) in ops, ops
u=[r for r in v if r['op']=='UPDATE' and not r.get('row_count')][0]
assert u['new']['summary']=='s2' and u['old']['summary']=='s1', u
b=[r for r in v if r['op']=='UPDATE' and r.get('row_count')][0]
assert b['bulk']['columns']=={'claims':'all'}, b['bulk']"

echo "== 1.5.0: an update that changes keys is a count, never a wrong pairing"
q "create table public.keys15 (id int primary key, v text); grant all on public.keys15 to service_role; insert into public.keys15 values (1, 'one'), (2, 'two')" >/dev/null
wait_until "[ \"\$(tracked public.keys15)\" = 1 ]" 10
q "update public.keys15 set id = id + 10" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 20
expect "two rows whose keys moved are recorded as 2 rows updated, no values" "
k=[r for r in rows if r['table']=='keys15' and r['op']=='UPDATE']
assert len(k)==1 and k[0]['row_count']==2 and not k[0].get('new') and not k[0].get('old'), k"

echo "== a table with a deferrable key keeps one trigger per row (the row path the tests below use)"
q "create table public.pairs15 (a int, b int, note text, primary key (a, b) deferrable); grant all on public.pairs15 to service_role;" >/dev/null
wait_until "[ \"\$(tracked public.pairs15)\" = 1 ]" 10
check "it gets the row trigger" test "$(q "select tgname from pg_trigger where tgrelid='public.pairs15'::regclass and tgname like 'ezlogs%'")" = ezlogs_capture
q "insert into public.pairs15 values (1, 2, 'x'); update public.pairs15 set note = 'y'" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 20
expect "and its changes arrive" "
p=[r for r in rows if r['table']=='pairs15']
assert [r['op'] for r in p]==['INSERT','UPDATE'] and p[1]['new']['note']=='y', p"

echo "== 1.7.3: a table with a two-column key: inserts and deletes once per statement, updates row by row"
q "create table public.links173 (team_id int, user_id int, role text, note text, primary key (team_id, user_id)); grant all on public.links173 to service_role;" >/dev/null
wait_until "[ \"\$(tracked public.links173)\" = 1 ]" 10
check "1.7.3: statement triggers for inserts and deletes, a row trigger for updates" test "$(q "select string_agg(tgname || ':' || (tgtype & 1)::text, ',' order by tgname) from pg_trigger where tgrelid='public.links173'::regclass and tgname like 'ezlogs%'")" = "ezlogs_capture_del:0,ezlogs_capture_ins:0,ezlogs_capture_upd:1"
q "insert into public.links173 values (1, 1, 'member', 'a'), (1, 2, 'member', 'b'), (2, 1, 'admin', 'c')" >/dev/null
q "update public.links173 set role = 'owner' where team_id = 1 and user_id = 2" >/dev/null
q "update public.links173 set team_id = 3 where team_id = 2 and user_id = 1" >/dev/null
q "delete from public.links173 where team_id = 1 and user_id = 1" >/dev/null
q "insert into public.links173 (team_id, user_id, role) select 9, g, 'member' from generate_series(1, 150) g" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 20
expect "1.7.3: an update reads with both values, a member moved to another team too" "
u=[r for r in rows if r['table']=='links173' and r['op']=='UPDATE']
own=[r for r in u if (r['new'] or {}).get('role')=='owner']
assert len(own)==1 and own[0]['old']['role']=='member' and own[0]['new']['user_id']==2, own
moved=[r for r in u if (r['new'] or {}).get('team_id')==3]
assert len(moved)==1 and moved[0]['old']['team_id']==2 and moved[0]['new']['user_id']==1 and not moved[0].get('row_count'), moved
assert len(u)==2, u"
expect "1.7.3: inserts and deletes arrive whole, without a resource id (no id column), and 150 rows are one bulk row" "
l=[r for r in rows if r['table']=='links173']
ins=[r for r in l if r['op']=='INSERT' and not r.get('row_count')]
assert len(ins)==3 and all(r.get('resource_id') is None for r in ins), ins
d=[r for r in l if r['op']=='DELETE']
assert len(d)==1 and d[0]['old']=={'team_id':1,'user_id':1,'role':'member','note':'a'}, d
b=[(r['op'], r['row_count']) for r in l if r.get('row_count')]
assert b==[('INSERT',150)], b"

echo "== 1.7.3: a table without a key: inserts and deletes once per statement, updates row by row"
q "create table public.log173 (id bigint, title text, api_key text); grant all on public.log173 to service_role;" >/dev/null
wait_until "[ \"\$(tracked public.log173)\" = 1 ]" 10
check "1.7.3: statement triggers for inserts and deletes, a row trigger for updates" test "$(q "select string_agg(tgname || ':' || (tgtype & 1)::text, ',' order by tgname) from pg_trigger where tgrelid='public.log173'::regclass and tgname like 'ezlogs%'")" = "ezlogs_capture_del:0,ezlogs_capture_ins:0,ezlogs_capture_upd:1"
check "1.7.3: and it is attached as it should be" test "$(q "select ezlogs.attach_needed('public.log173')")" = f
q "insert into public.log173 values (7, 'first', 'secret-1'), (8, 'second', 'secret-2'); update public.log173 set title = 'changed' where id = 7; delete from public.log173 where id = 8" >/dev/null
q "insert into public.log173 (id, title) select g, 'bulk' from generate_series(100, 249) g" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 20
expect "1.7.3: rows named by their id column, never their secret column, the update paired by the row trigger" "
l=[r for r in rows if r['table']=='log173']
ins=sorted((r['resource_id'], r['new']['title']) for r in l if r['op']=='INSERT' and not r.get('row_count'))
assert ins==[('7','first'),('8','second')], ins
u=[r for r in l if r['op']=='UPDATE']
assert len(u)==1 and u[0]['resource_id']=='7' and u[0]['old']['title']=='first' and u[0]['new']['title']=='changed', u
d=[r for r in l if r['op']=='DELETE']
assert len(d)==1 and d[0]['resource_id']=='8', d
assert 'secret-' not in json.dumps(l) and 'api_key' not in json.dumps(l), 'secret sent'
b=[r for r in l if r.get('row_count')]
assert len(b)==1 and b[0]['op']=='INSERT' and b[0]['row_count']==150, b"
q "alter table public.log173 add primary key (id)" >/dev/null
wait_until "[ \"\$(q \"select count(*) from pg_trigger where tgrelid='public.log173'::regclass and tgname like 'ezlogs%' and tgfoid <> 'ezlogs.capture_row'::regproc\")\" = 3 ]" 10
check "1.7.3: given a key, its updates move to the statement trigger" test "$(q "select count(*) from pg_trigger where tgrelid='public.log173'::regclass and tgfoid = 'ezlogs.capture_row'::regproc")" = 0

echo "== 1.7.3: a row's name never carries a secret, and reads the same on every path"
q "create table public.jid173 (id jsonb, note text); create table public.jpk173 (id jsonb primary key, note text);
   create table public.tid173 (id text, note text);
   create domain public.doc173 as jsonb; create domain public.doc173b as public.doc173;
   create table public.dom173 (id public.doc173b, prefs public.doc173b);
   grant all on public.jid173, public.jpk173, public.tid173, public.dom173 to service_role;" >/dev/null
wait_until "[ \"\$(tracked public.jid173)\$(tracked public.jpk173)\$(tracked public.tid173)\$(tracked public.dom173)\" = 1111 ]" 10
q "insert into public.jid173 values ('{\"n\": 1, \"token\": \"SECRET-TOK\"}', 'a'); update public.jid173 set note = 'b'; delete from public.jid173" >/dev/null
q "insert into public.jid173 select jsonb_build_object('n', g, 'password', 'PW-' || g), 'bulk' from generate_series(1, 101) g" >/dev/null
q "insert into public.jpk173 values ('{\"n\": 2, \"api_key\": \"SECRET-KEY\"}', 'a'); update public.jpk173 set note = 'b'" >/dev/null
q "insert into public.tid173 select repeat('x', 5000) || g, 'big' from generate_series(1, 101) g" >/dev/null
q "insert into public.dom173 values ('{\"n\": 3, \"password\": \"SECRET-DOM\"}', '{\"theme\": \"dark\", \"api_key\": \"SECRET-PREF\"}'); update public.dom173 set prefs = prefs || '{\"theme\": \"light\"}'" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 20
expect "1.7.3: a json id names its row without its secret keys, the same on insert, update and delete (a domain over a domain over jsonb too)" "
j=[r for r in rows if r['table']=='jid173' and not r.get('row_count')]
assert sorted(r['op'] for r in j)==['DELETE','INSERT','UPDATE'] and len({r['resource_id'] for r in j})==1, j
assert json.loads(j[0]['resource_id'])=={'n':1}, j[0]['resource_id']
k=[r for r in rows if r['table']=='jpk173']
assert len(k)==2 and all(json.loads(r['resource_id'])=={'n':2} for r in k), k
d=[r for r in rows if r['table']=='dom173']
assert len(d)==2 and all(json.loads(r['resource_id'])=={'n':3} for r in d), d
all_=json.dumps([r for r in rows if r['table'] in ('jid173','jpk173','dom173')])
assert 'SECRET-' not in all_ and 'PW-' not in all_, 'secret sent'"
expect "1.7.3: a bulk row's sample ids are named the same way, at most 200 characters each" "
b=[r for r in rows if r['table'] in ('jid173','tid173') and r.get('row_count')]
assert len(b)==2, b
s=[x for r in b for x in r['bulk']['sample_ids']]
assert len(s)==10 and all(len(x)<=200 for x in s), [len(x) for x in s]"

echo "== 1.7.3: a table without a key whose every column is secret stays row by row"
q "create table public.keys173 (api_key text, password text); grant all on public.keys173 to service_role;" >/dev/null
wait_until "[ \"\$(tracked public.keys173)\" = 1 ]" 10
check "1.7.3: one row trigger" test "$(q "select string_agg(tgname, ',') from pg_trigger where tgrelid='public.keys173'::regclass and tgname like 'ezlogs%'")" = ezlogs_capture

echo "== 1.7.3: a two-column key attached row by row by 1.7.2 moves its inserts and deletes to statement capture on upgrade"
q "create table public.old173 (a int, b int, note text, primary key (a, b)); grant all on public.old173 to service_role;" >/dev/null
wait_until "[ \"\$(tracked public.old173)\" = 1 ]" 10
# What 1.7.2 left: one row trigger, signed with its shape (today's without the 1.7.3 'keys' part).
q "alter event trigger ezlogs_track_tables disable; select ezlogs.detach('public.old173');
   do \$\$ declare argv text[] := ezlogs.row_trigger_args('public.old173', NULL); begin
     argv[7] := md5(left(ezlogs.table_shape('public.old173'), -5));
     execute format('create trigger ezlogs_capture after insert or update or delete on public.old173 for each row execute function ezlogs.capture_row(%s)',
                    (select string_agg(quote_literal(a), ', ' order by n) from unnest(argv) with ordinality as u(a, n)));
   end \$\$; alter event trigger ezlogs_track_tables enable" >/dev/null
check "1.7.3: the upgrade sees it out of date" test "$(q "select ezlogs.attach_needed('public.old173')")" = t
q "select ezlogs.queue_reconcile()" >/dev/null
wait_until "[ \"\$(q \"select ezlogs.attach_needed('public.old173')\")\" = f ]" 20
check "1.7.3: and gives it the statement triggers for inserts and deletes" test "$(q "select string_agg(tgname || ':' || (tgtype & 1)::text, ',' order by tgname) from pg_trigger where tgrelid='public.old173'::regclass and tgname like 'ezlogs%'")" = "ezlogs_capture_del:0,ezlogs_capture_ins:0,ezlogs_capture_upd:1"
check "1.7.3: a table with a one-column key keeps its 1.7.2 signature (no lock on upgrade)" test "$(q "select right(ezlogs.table_shape('public.keys15'), 5) <> '|keys'")" = t
q "create table public.part173 (id bigint, d date, note text, primary key (id, d)) partition by range (d);
   create table public.part173_a partition of public.part173 for values from ('2020-01-01') to ('2030-01-01');
   create table public.inh173 (a int, b int, primary key (a, b)); create table public.inh173_child (c int) inherits (public.inh173)" >/dev/null
check "1.7.3: so does one that stays row by row (a deferrable, partitioned or INHERITS table with a two-column key)" test "$(q "select bool_and(right(ezlogs.table_shape(t), 5) <> '|keys') from unnest(array['public.pairs15', 'public.part173', 'public.part173_a', 'public.inh173', 'public.inh173_child']::regclass[]) t")" = t
q "drop table public.part173, public.inh173 cascade" >/dev/null

echo "== 1.5.0: a renamed table is recorded under its new name"
q "create table public.orders15 (id bigserial primary key, label text); grant all on public.orders15 to service_role;" >/dev/null
wait_until "[ \"\$(tracked public.orders15)\" = 1 ]" 10
q "alter event trigger ezlogs_track_tables disable; alter table public.orders15 rename to purchases15; alter event trigger ezlogs_track_tables enable" >/dev/null
q "select ezlogs.queue_reconcile()" >/dev/null
wait_until "[ \"\$(q \"select ezlogs.attach_needed('public.purchases15')\")\" = f ]" 20
q "insert into public.purchases15 (label) values ('renamed')" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 20
expect "rows arrive as purchases15" "
p=[r for r in rows if (r.get('new') or {}).get('label')=='renamed']
assert p and p[0]['table']=='purchases15', p"

echo "== 1.5.0: vectors, partitions, left-out columns on any table, name columns"
q "create table public.emb15 (id bigserial primary key, title text, embedding extensions.vector(3)); grant all on public.emb15 to service_role;" >/dev/null
wait_until "[ \"\$(tracked public.emb15)\" = 1 ]" 10
q "insert into public.emb15 (title, embedding) select 'e' || g, '[1,2,3]' from generate_series(1, 150) g; update public.emb15 set embedding = '[3,2,1]'" >/dev/null
q "create table public.part15 (id bigint primary key, note text) partition by range (id); create table public.part15_a partition of public.part15 for values from (0) to (1000);
   grant all on public.part15, public.part15_a to service_role;" >/dev/null
wait_until "[ \"\$(tracked public.part15)\" = 1 ]" 10
q "insert into public.part15_a values (5, 'direct'); insert into public.part15 values (6, 'parent')" >/dev/null
q "create table public.pairs16 (a int, b int, note text, seen_at timestamptz, primary key (a, b)); grant all on public.pairs16 to service_role;" >/dev/null
wait_until "[ \"\$(tracked public.pairs16)\" = 1 ]" 10
check "ignore_columns refuses a key column" bash -c "psql '$DB' -X -At -c \"select ezlogs.ignore_columns('public.pairs16', ARRAY['a'])\" 2>&1 | grep -q 'part of the primary key'"
q "select ezlogs.ignore_columns('public.pairs16', ARRAY['seen_at'])" >/dev/null
q "insert into public.pairs16 values (1, 1, 'x', now()); update public.pairs16 set seen_at = now()" >/dev/null
q "create table public.boxes (id bigserial primary key, \"Name\" text, box_number text, qty int); grant all on public.boxes to service_role;" >/dev/null
wait_until "[ \"\$(tracked public.boxes)\" = 1 ]" 10
q "insert into public.boxes (\"Name\", box_number, qty) values ('Big', 'B-7', 1); update public.boxes set qty = 2" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 20
expect "a bulk update of a vector column is recorded" "
e=[r for r in rows if r['table']=='emb15' and r['op']=='UPDATE']
assert len(e)==1 and e[0]['bulk']['columns']=={'embedding':{'changed':True}}, e"
expect "a write made straight to a partition is recorded, under the parent's name" "
p=sorted((r['new'] or {}).get('note') for r in rows if r['table']=='part15')
assert p==['direct','parent'], p"
expect "a left-out column is never sent by a table without a one-column key, and its own update is dropped" "
p=[r for r in rows if r['table']=='pairs16']
assert [r['op'] for r in p]==['INSERT'] and 'seen_at' not in p[0]['new'], p"
expect "an update keeps the name columns the server reads (any case, <record>_number)" "
u=[r for r in rows if r['table']=='boxes' and r['op']=='UPDATE'][0]['new']
assert u.get('Name')=='Big' and u.get('box_number')=='B-7' and u['qty']==2, u"

echo "== 1.5.0: a very large update is a count, quickly"
q "create table public.huge15 (id bigserial primary key, a text, b text, c int); grant all on public.huge15 to service_role;" >/dev/null
wait_until "[ \"\$(tracked public.huge15)\" = 1 ]" 10
q "insert into public.huge15 (a, b, c) select 'a', 'b', g from generate_series(1, 20000) g" >/dev/null
q "update public.huge15 set c = c + 1" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 20
expect "20,000 rows updated: the count and a few ids, no per-column summary" "
h=[r for r in rows if r['table']=='huge15' and r['op']=='UPDATE']
assert len(h)==1 and h[0]['row_count']==20000 and 'columns' not in h[0]['bulk'] and len(h[0]['bulk']['sample_ids'])==5, h"

echo "== 1.5.0: capture functions left by a restore never stop the job"
q "create function ezlogs.cap_1_ins_deadbeef() returns trigger language plpgsql as \$\$ begin return null; end \$\$;
   create table public.orphan15 (id bigserial primary key); grant all on public.orphan15 to service_role;
   create function ezlogs.cap_2_ins_deadbeef() returns trigger language plpgsql as \$\$ begin return null; end \$\$;
   create trigger rv_other after insert on public.orphan15 for each statement execute function ezlogs.cap_2_ins_deadbeef();" >/dev/null
check "cleanup runs without an error" q "select ezlogs.drop_orphan_captures()"
check "an unused one is removed, one a trigger still uses is kept" test "$(q "select string_agg(proname, ',' order by proname) from pg_proc where proname like 'cap\\_%deadbeef'")" = "cap_2_ins_deadbeef"
q "drop table public.orphan15; select ezlogs.drop_orphan_captures()" >/dev/null

echo "== 1.5.0: a table a person tracked is refreshed after a schema change"
q "create table public.schema_migrations_x (id bigserial primary key, v text, w text)" >/dev/null
q "create table public.ar_internal_metadata (id bigserial primary key, v text, w text); grant all on public.ar_internal_metadata to service_role;" >/dev/null
q "select ezlogs.track('public.ar_internal_metadata')" >/dev/null
q "alter table public.ar_internal_metadata drop column w" >/dev/null
q "insert into public.ar_internal_metadata (v) values ('tracked-by-person')" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 20
expect "its rows still arrive" "assert any((r.get('new') or {}).get('v')=='tracked-by-person' for r in rows)"

echo "== 1.5.0: second review"
q "create table public.alias15 (id bigserial primary key, s text, od text, nw text); grant all on public.alias15 to service_role;" >/dev/null
wait_until "[ \"\$(tracked public.alias15)\" = 1 ]" 10
q "insert into public.alias15 (s, od, nw) values ('sv', 'ov', 'nv'); update public.alias15 set s = 's2'" >/dev/null
q "create table public.defer15 (id int primary key deferrable initially immediate, v text); grant all on public.defer15 to service_role; insert into public.defer15 values (1, 'one'), (2, 'two')" >/dev/null
wait_until "[ \"\$(tracked public.defer15)\" = 1 ]" 10
check "a table with a deferrable key gets the row trigger" test "$(q "select tgname from pg_trigger where tgrelid='public.defer15'::regclass and tgname like 'ezlogs%'")" = ezlogs_capture
q "create table public.vc15 (code varchar(20) primary key, label text); grant all on public.vc15 to service_role;" >/dev/null
wait_until "[ \"\$(tracked public.vc15)\" = 1 ]" 10
check "a varchar key keeps statement capture" test "$(q "select count(*) from pg_trigger where tgrelid='public.vc15'::regclass and tgname like 'ezlogs\\_capture\\_%'")" = 3
q "insert into public.vc15 values ('A-1', 'first'); update public.vc15 set label = 'second'" >/dev/null
# 1.7.2: an enum key pairs by its own equality (enum_ops' anyenum "="), even with another "=" declared on the type.
q "create type public.plan_tier as enum ('free', 'pro'); create function public.tier_eq_any(public.plan_tier, public.plan_tier) returns boolean language sql immutable as 'select true'; create operator public.= (leftarg = public.plan_tier, rightarg = public.plan_tier, function = public.tier_eq_any)" >/dev/null
q "create table public.tiers172 (tier public.plan_tier primary key, label text); grant all on public.tiers172 to service_role;" >/dev/null
wait_until "[ \"\$(tracked public.tiers172)\" = 1 ]" 10
check "1.7.2: an enum key keeps statement capture" test "$(q "select count(*) from pg_trigger where tgrelid='public.tiers172'::regclass and tgname like 'ezlogs\\_capture\\_%'")" = 3
check "1.7.2: paired by the key index's equality, never another = on the type" test "$(q "select ezlogs.key_eq_op(indclass[0]) from pg_index where indrelid = 'public.tiers172'::regclass and indisprimary")" = 'OPERATOR(pg_catalog.=)'
q "insert into public.tiers172 values ('free', 'Free'), ('pro', 'Pro'); update public.tiers172 set label = label || '!'" >/dev/null
check "ignore_columns refuses a missing (NULL) name" bash -c "psql '$DB' -X -At -c \"select ezlogs.ignore_columns('public.vc15', ARRAY['label', NULL])\" 2>&1 | grep -q 'is missing (NULL)'"
q "create table public.solo15 (id bigint primary key, note text); grant all on public.solo15 to service_role;" >/dev/null
wait_until "[ \"\$(tracked public.solo15)\" = 1 ]" 10
q "create table public.parent15 (id bigint primary key, note text) partition by range (id); grant all on public.parent15 to service_role;" >/dev/null
wait_until "[ \"\$(tracked public.parent15)\" = 1 ]" 10
check "attaching a table with its own capture as a partition works (the customer's migration)" q "alter table public.parent15 attach partition public.solo15 for values from (0) to (100)"
q "insert into public.solo15 values (7, 'once')" >/dev/null
q "create table public.plain15 (id bigserial primary key, v text); grant all on public.plain15 to service_role;" >/dev/null
wait_until "[ \"\$(tracked public.plain15)\" = 1 ]" 10
q "alter table public.plain15 rename to app_secrets15" >/dev/null
check "a table renamed to a secret-like name stops being recorded" test "$(tracked public.app_secrets15)" = 0
wait_until "[ \"\$(outbox)\" = 0 ]" 20
expect "columns named s, od, nw are recorded as columns" "
a=[r for r in rows if r['table']=='alias15']
assert [x['op'] for x in a]==['INSERT','UPDATE'] and a[0]['new']['s']=='sv' and a[0]['new']['od']=='ov' and a[1]['new']['s']=='s2', a"
expect "a varchar key's changes arrive" "
v=[r for r in rows if r['table']=='vc15']
assert [x['op'] for x in v]==['INSERT','UPDATE'] and v[1]['new']['label']=='second' and v[1]['resource_id']=='A-1', v"
expect "1.7.2: an enum-keyed update pairs each row with itself" "
t=[r for r in rows if r['table']=='tiers172' and r['op']=='UPDATE']
assert sorted((x['old']['label'], x['new']['label']) for x in t)==[('Free','Free!'),('Pro','Pro!')], t"
expect "a row written to a table that became a partition is recorded once, under its parent" "
p=[r for r in rows if (r.get('new') or {}).get('note')=='once']
assert len(p)==1 and p[0]['table']=='parent15', p"

echo "== 1.5.0: a capture that fails asks for the table to be attached again"
q "alter event trigger ezlogs_track_tables disable" >/dev/null
q "create table public.stale15 (id bigserial primary key, note text); grant all on public.stale15 to service_role;" >/dev/null
q "select ezlogs.attach('public.stale15'::regclass)" >/dev/null
q "update ezlogs.state set last_reconciled = now()" >/dev/null
q "alter table public.stale15 rename column note to remark" >/dev/null
q "insert into public.stale15 (remark) values ('lost one')" >/dev/null 2>&1
check "the failure asks the job to look again" test -z "$(q 'select last_reconciled from ezlogs.state')"
q "select ezlogs.ensure_flush_job()" >/dev/null
wait_until "[ \"\$(q \"select ezlogs.attach_needed('public.stale15')\")\" = f ]" 20
q "alter event trigger ezlogs_track_tables enable" >/dev/null
q "insert into public.stale15 (remark) values ('back again')" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 20
expect "and capture works again within seconds" "assert any((r.get('new') or {}).get('remark')=='back again' for r in rows)"

echo "== 1.5.0: a bulk update over large rows stays fast"
q "create table public.big15 (id bigserial primary key, status text, body text, doc jsonb); grant all on public.big15 to service_role;" >/dev/null
wait_until "[ \"\$(tracked public.big15)\" = 1 ]" 10
q "insert into public.big15 (status, body, doc)
   select 'a', (select string_agg(md5(random()::text || x.i || g.i), '') from generate_series(1, 1000) x(i)),
          jsonb_build_object('k', (select string_agg(md5(random()::text || y.i || g.i), '') from generate_series(1, 900) y(i)))
     from generate_series(1, 1000) g(i)" >/dev/null
q "alter table public.big15 disable trigger ezlogs_capture_upd" >/dev/null
T0=$(python3 -c 'import time;print(time.time())'); q "update public.big15 set status = 'b'" >/dev/null; T1=$(python3 -c 'import time;print(time.time())')
q "alter table public.big15 enable trigger ezlogs_capture_upd" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 60
T2=$(python3 -c 'import time;print(time.time())'); q "update public.big15 set status = 'c'" >/dev/null; T3=$(python3 -c 'import time;print(time.time())')
check "1,000 rows of 60 KB: capture adds less than the update itself" python3 -c "base=$T1-$T0; withc=$T3-$T2; assert withc < 2*base + 0.3, (base, withc)"
wait_until "[ \"\$(outbox)\" = 0 ]" 60
expect "and says what it set" "
b=[r for r in rows if r['table']=='big15' and r['op']=='UPDATE'][-1]
assert b['bulk']['columns']=={'status':'c'}, b['bulk']"

echo "== 1.5.0: third review"
q "create table public.types15 (id bigserial primary key, doc xml, b box, d interval, big text); grant all on public.types15 to service_role;" >/dev/null
wait_until "[ \"\$(tracked public.types15)\" = 1 ]" 10
q "insert into public.types15 (doc, b, d, big) select '<a/>', '((0,0),(1,1))', '1 day', (select string_agg(md5(random()::text || x.i || g.i), '') from generate_series(1, 400) x(i)) from generate_series(1, 150) g(i)" >/dev/null
q "update public.types15 set doc = '<b/>'" >/dev/null
q "update public.types15 set b = '((5,5),(6,6))'" >/dev/null
q "update public.types15 set d = '24 hours'" >/dev/null
q "update public.types15 set big = big || ''" >/dev/null
q "update public.types15 set big = big where id <= 3" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 30
expect "bulk updates of xml, box and interval columns are each recorded with what they set" "
u=[r['bulk']['columns'] for r in rows if r['table']=='types15' and r['op']=='UPDATE']
assert u==[{'doc':'<b/>'}, {'b':'(6,6),(5,5)'}, {'d':'24:00:00'}], u"
expect "a large value sent again unchanged is not a change, in bulk or row by row" "
assert len([r for r in rows if r['table']=='types15' and r['op']=='UPDATE'])==3"

echo "== 1.5.0: the outbox can never fill the database"
echo 503 > "$STATUS"
q "update ezlogs.state set outbox_cap_bytes = 20000" >/dev/null
for i in $(seq 1 30); do echo "insert into public.items(name) values ('fill-$i-' || repeat('f', 900));"; done | psql "$DB" -X -q
q "update ezlogs.state set paused_until = null" >/dev/null
wait_until "[ -n \"\$(q 'select capture_paused_at from ezlogs.state')\" ]" 20
check "capture pauses past the cap, with the reason" test "$(q "select capture_paused_reason from ezlogs.state")" = "the outbox reached its size limit (EZLogs could not keep up)"
BEFORE_PAUSED=$(q "select coalesce(max(id), 0) from ezlogs.outbox")
check "the app writes while paused" q "insert into public.items(name) values ('while-paused')"
check "1.7.2: and it is counted, one small row without the row's values" test "$(q "select count(*) || ':' || min(row_count) || ':' || bool_and(new_row is null and bulk = '{}') from ezlogs.outbox where id > $BEFORE_PAUSED")" = "1:1:true"
check "status reports the pause" python3 -I -c "import json,sys; s=json.loads(sys.argv[1]); assert s['capture_paused'] and s['capture_paused']['reason'].startswith('the outbox'), s" "$(q 'select ezlogs.status()')"
echo 202 > "$STATUS"
q "update ezlogs.state set paused_until = null, failures = 0" >/dev/null
wait_until "[ -z \"\$(q 'select capture_paused_at from ezlogs.state')\" ]" 30
check "it resumes once the outbox is under a quarter of the cap" test -z "$(q 'select capture_paused_at from ezlogs.state')"
wait_until "[ \"\$(outbox)\" = 0 ]" 30
q "update ezlogs.state set outbox_cap_bytes = 52428800" >/dev/null
expect "posts sent while paused said so" "assert any((p.get('capture_paused') or {}).get('reason','').startswith('the outbox') for p in posts)"
expect "the write made while paused was not recorded" "assert not any((r.get('new') or {}).get('name')=='while-paused' for r in rows)"

echo "== 1.7.2: an app user who fills the outbox is still recorded, by name"
echo 503 > "$STATUS"
q "update ezlogs.state set paused_until = now() + interval '1 hour'" >/dev/null
# Ids rolled-back transactions took are gaps, never rows: writes that roll back can't fill it.
q "insert into public.items(name) values ('gap-floor')" >/dev/null
for i in $(seq 1 40); do echo "begin; insert into public.items(name, notes) select 'gap-$i-' || g, md5(g::text) || repeat('g', 2000) from generate_series(1, 100) g; rollback;"; done | psql "$DB" -X -q
q "insert into public.items(name) values ('gap-ceiling')" >/dev/null
q "update ezlogs.state set outbox_cap_bytes = 200000, paused_until = null" >/dev/null; q "select ezlogs.flush()" >/dev/null
check "1.7.2: ids rolled-back writes took are gaps, never read as a full outbox" test -z "$(q 'select capture_paused_at from ezlogs.state')"
q "update ezlogs.state set outbox_cap_bytes = 52428800, paused_until = now() + interval '1 hour'" >/dev/null
FLOOD="$(node flows.mjs flood)"
check "a signed-in user writes 500 large rows, 100 per request" python3 -I -c "import json,sys; assert json.loads(sys.argv[1])['flood']==201, sys.argv[1]" "$FLOOD"
MALLORY_ID="$(python3 -I -c "import json,sys; print(json.loads(sys.argv[1])['userId'])" "$FLOOD")"
MALLORY="$(python3 -I -c "import json,sys; print(json.loads(sys.argv[1])['email'])" "$FLOOD")"
q "update ezlogs.state set outbox_cap_bytes = 200000, paused_until = null" >/dev/null; q "select ezlogs.flush()" >/dev/null
check "one request fills a small app's outbox past its limit" test "$(q "select capture_paused_reason from ezlogs.state")" = "the outbox reached its size limit (EZLogs could not keep up)"
BEFORE_FLOOD=$(q "select max(id) from ezlogs.outbox")
WROTE="$(node flows.mjs write-as "$MALLORY" while-counted)"
check "the same user writes again meanwhile" python3 -I -c "import json,sys; assert json.loads(sys.argv[1])['insert']==201, sys.argv[1]" "$WROTE"
check "and that write is counted under their name, without its values" test "$(q "select count(*) || ':' || min(row_count) || ':' || bool_and(claims->>'sub' = '$MALLORY_ID') || ':' || bool_and(new_row is null) from ezlogs.outbox where id > $BEFORE_FLOOD and table_name = 'items'")" = "1:1:true:true"
SIGNED_UP="$(node flows.mjs signup-only)"
SIGNED_UP_ID="$(python3 -I -c "import json,sys; print(json.loads(sys.argv[1])['userId'])" "$SIGNED_UP")"
check "a sign-up meanwhile is recorded whole: Auth's rows name their person from the row" test "$(q "select count(*) from ezlogs.outbox where id > $BEFORE_FLOOD and schema_name = 'auth' and table_name = 'users' and op = 'INSERT' and resource_id = '$SIGNED_UP_ID' and new_row is not null and row_count is null")" = 1
BEFORE_BULK=$(q "select max(id) from ezlogs.outbox")
q "insert into auth.users (id, aud, role, email) select gen_random_uuid(), 'authenticated', 'authenticated', 'cnt-' || gen_random_uuid() || '@example.com' from generate_series(1, 20000)" >/dev/null
check "but a bulk write to Auth meanwhile is counted past one budget of its own, never queued whole" test "$(q "select (count(*) filter (where row_count is null) between 1000 and 15000 and coalesce(sum(row_count), 0) > 0)::int from ezlogs.outbox where id > $BEFORE_BULK and schema_name = 'auth' and table_name = 'users'")" = 1
q "delete from auth.users where email like 'cnt-%'" >/dev/null
q "update ezlogs.state set outbox_cap_bytes = 1000, paused_until = now() + interval '1 hour'" >/dev/null; q "update ezlogs.state set paused_until = null" >/dev/null; q "select ezlogs.flush()" >/dev/null
check "at twice the limit the outbox is full" test "$(q "select capture_paused_reason from ezlogs.state")" = "the outbox is full (EZLogs could not keep up)"
BEFORE_FULL=$(q "select max(id) from ezlogs.outbox")
check "the app still writes while it is full" q "insert into public.items(name) values ('while-full')"
check "and only then is a change skipped" test "$(q "select count(*) from ezlogs.outbox where id > $BEFORE_FULL")" = 0
echo 202 > "$STATUS"
q "update ezlogs.state set outbox_cap_bytes = 52428800, paused_until = null, failures = 0" >/dev/null
wait_until "[ -z \"\$(q 'select capture_paused_at from ezlogs.state')\" ]" 30
check "it resumes once the outbox drains" test -z "$(q 'select capture_paused_at from ezlogs.state')"
wait_until "[ \"\$(outbox)\" = 0 ]" 60
expect "the counted write reached EZLogs with its person and count" "
c=[r for r in rows if r['table']=='items' and r.get('row_count')==1 and (r.get('claims') or {}).get('sub')=='$MALLORY_ID']
assert len(c)==1 and not c[0].get('new'), c"
q "insert into public.items(name) values ('after-resume')" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 60
expect "writes are recorded again after it resumes" "assert any((r.get('new') or {}).get('name')=='after-resume' for r in rows)"

echo "== 1.5.3: a renamed column, and an old-style INHERITS table"
q "create table public.ren16 (id bigserial primary key, title text); grant all on public.ren16 to service_role;" >/dev/null
wait_until "[ \"\$(tracked public.ren16)\" = 1 ]" 10
q "alter table public.ren16 rename column title to headline" >/dev/null
q "insert into public.ren16 (headline) values ('after column rename')" >/dev/null
q "create table public.inh16 (id bigint primary key, note text); create table public.inh16_child (extra text) inherits (public.inh16);
   grant all on public.inh16, public.inh16_child to service_role;" >/dev/null
wait_until "[ \"\$(tracked public.inh16_child)\" = 1 ] && [ \"\$(q \"select ezlogs.attach_needed('public.inh16')\")\" = f ]" 10
q "insert into public.inh16 values (1, 'parent row'); insert into public.inh16_child values (2, 'child row', 'x'); update public.inh16 set note = note || ' changed'; delete from public.inh16" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 20
expect "a column renamed after attach is recorded under its new name at once" "
r=[r for r in rows if r['table']=='ren16']
assert len(r)==1 and r[0]['new'].get('headline')=='after column rename', r"
expect "a write through an INHERITS parent records each row once, under its own table" "
got=sorted((r['table'], r['op'], r['resource_id']) for r in rows if r['table'] in ('inh16', 'inh16_child'))
assert got==sorted([('inh16','INSERT','1'),('inh16_child','INSERT','2'),('inh16','UPDATE','1'),('inh16_child','UPDATE','2'),('inh16','DELETE','1'),('inh16_child','DELETE','2')]), got"
# A new child of a parent that is busy (an open write holds it): the child is tracked at once, the
# parent moves to row capture on the flush job's next run, not 10 minutes later.
q "create table public.inh17 (id bigint primary key, note text); grant all on public.inh17 to service_role;" >/dev/null
wait_until "[ \"\$(tracked public.inh17)\" = 1 ]" 10
psql "$DB" -X -q -c "begin; insert into public.inh17 values (100, 'held'); select pg_sleep(4); commit;" >/dev/null 2>&1 &
HOLDER=$!
sleep 1
q "create table public.inh17_child (extra text) inherits (public.inh17); grant all on public.inh17_child to service_role;" >/dev/null 2>&1
check "a new INHERITS child is tracked at once, even while its parent is busy" test "$(tracked public.inh17_child)" = 1
wait $HOLDER
wait_until "[ \"\$(q \"select ezlogs.attach_needed('public.inh17')\")\" = f ]" 30
check "the busy parent is re-attached on the flush job's next runs" test "$(q "select ezlogs.attach_needed('public.inh17')")" = f
q "insert into public.inh17_child values (101, 'child', 'x'); update public.inh17 set note = note || ' changed' where id = 101" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 20
expect "after the retry, a write through the busy parent records the child's row once" "
got=sorted((r['table'], r['op']) for r in rows if r['resource_id']=='101' and r['table'] in ('inh17', 'inh17_child'))
assert got==[('inh17_child','INSERT'),('inh17_child','UPDATE')], got"

echo "== new tables are tracked as soon as they are created"
q "create table public.later_table (id bigserial primary key, label text); grant all on public.later_table to service_role;" >/dev/null
q "insert into public.later_table(label) values ('born later')" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 20
expect "a row in a table created after connect is captured" "assert any(r['table']=='later_table' for r in rows)"

echo "== a person's untrack holds"
q "select ezlogs.untrack('public.later_table')" >/dev/null
q "update ezlogs.state set last_reconciled = null" >/dev/null       # force the next reconcile
q "insert into public.items(name) values ('reconcile-now')" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 20
check "reconcile does not re-attach an untracked table" test "$(tracked public.later_table)" = 0
q "select ezlogs.track('public.later_table')" >/dev/null
check "track brings it back" test "$(tracked public.later_table)" = 1

echo "== naming records by a column"
q "create table public.invoices (id bigserial primary key, reference text, amount_cents int, api_token text); grant all on public.invoices to service_role; grant usage on sequence public.invoices_id_seq to service_role;" >/dev/null
check "name_records refuses a table that doesn't exist" bash -c "psql '$DB' -X -At -c \"select ezlogs.name_records('public.nope', 'reference')\" 2>&1 | grep -q 'there is no table public.nope'"
check "name_records refuses a column that doesn't exist" bash -c "psql '$DB' -X -At -c \"select ezlogs.name_records('public.invoices', 'nope')\" 2>&1 | grep -q 'invoices has no column nope'"
check "name_records refuses a table that isn't the app's own" bash -c "psql '$DB' -X -At -c \"select ezlogs.name_records('auth.users', 'email')\" 2>&1 | grep -q 'not one of the app'"
q "create table public.\"order-items\" (id bigserial primary key, \"Item No\" text, sku text)" >/dev/null
check "name_records refuses names EZLogs would not use, rather than silently naming nothing" bash -c "psql '$DB' -X -At -c \"select ezlogs.name_records('public.\\\"order-items\\\"', 'sku')\" 2>&1 | grep -q 'plain table and column name'"
check "name_records refuses a column named like a secret" bash -c "psql '$DB' -X -At -c \"select ezlogs.name_records('public.invoices', 'api_token')\" 2>&1 | grep -q 'named like a secret'"
check "name_records says what it set" test "$(q "select ezlogs.name_records('public.invoices', 'reference')")" = "public.invoices rows are named by reference"
check "name_records can't be called over the API, signed in or not" bash -c "! curl -sf -X POST '$API_URL/rest/v1/rpc/name_records' -H 'apikey: $PUBLISHABLE_KEY' -H 'Content-Profile: ezlogs' -H 'Content-Type: application/json' -d '{\"target\":\"public.invoices\",\"column_name\":\"amount_cents\"}' >/dev/null && ! curl -sf -X POST '$API_URL/rest/v1/rpc/name_records' -H 'apikey: $PUBLISHABLE_KEY' -H 'Content-Type: application/json' -d '{\"target\":\"public.invoices\",\"column_name\":\"amount_cents\"}' >/dev/null"
check "and the setting is unchanged by those attempts" test "$(q "select column_name from ezlogs.record_names")" = reference
check "the guarded migration form runs, and runs again" q "DO \$\$ BEGIN IF to_regprocedure('ezlogs.name_records(text,text)') IS NOT NULL AND to_regclass('public.invoices') IS NOT NULL THEN PERFORM ezlogs.name_records('public.invoices', 'reference'); END IF; END \$\$;"
check "the guarded form skips a table the project doesn't have" q "DO \$\$ BEGIN IF to_regprocedure('ezlogs.name_records(text,text)') IS NOT NULL AND to_regclass('public.missing') IS NOT NULL THEN PERFORM ezlogs.name_records('public.missing', 'reference'); END IF; END \$\$;"
check "status lists it" test "$(q "select ezlogs.status()->'record_names'->>'public.invoices'")" = reference
q "insert into public.invoices(reference, amount_cents) values ('INV-0042', 1200)" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 20
expect "each post says how its tables' rows are named" "assert any(p.get('names', {}).get('public.invoices') == 'reference' and any(r['table'] == 'invoices' for r in p['rows']) for p in posts)"
check "a NULL column goes back to the default" bash -c "psql '$DB' -X -At -c \"select ezlogs.name_records('public.invoices', NULL)\" | grep -q 'default columns again'"
check "and leaves no setting" test "$(q "select ezlogs.status()->'record_names'")" = "{}"
q "select ezlogs.name_records('public.invoices', 'reference')" >/dev/null
q "alter table public.invoices rename to bills" >/dev/null
check "a renamed table keeps its setting under its new name" test "$(q "select ezlogs.status()->'record_names'->>'public.bills'")" = reference
q "alter table public.bills rename to invoices; select ezlogs.name_records('public.invoices', NULL)" >/dev/null

echo "== EZLogs down, then back"
echo 503 > "$STATUS"
for i in 1 2 3; do q "insert into public.items(name) values ('while-down-$i')" >/dev/null; done
sleep 3
check "rows wait in the outbox" test "$(outbox)" -ge 1
check "the flush job exists while rows wait" test "$(flush_job)" = 1
echo 202 > "$STATUS"
q "update ezlogs.state set paused_until = null" >/dev/null   # skip the backoff wait in the test
wait_until "[ \"\$(outbox)\" = 0 ]" 40
check "all delivered once EZLogs answers" test "$(outbox)" = 0
wait_until "[ \"\$(flush_job)\" = 0 ]" 15
check "the flush job removed itself" test "$(flush_job)" = 0

echo "== key revoked (401)"
echo 401 > "$STATUS"
q "insert into public.items(name) values ('after-revoke')" >/dev/null
wait_until "[ \"\$(q 'select coalesce(last_status,0) from ezlogs.state')\" = 401 ]" 20
check "shipping pauses for an hour" test "$(q "select (paused_until > now() + interval '50 minutes')::int from ezlogs.state")" = 1
wait_until "[ \"\$(flush_job)\" = 0 ]" 15
check "no job keeps an idle project awake while paused" test "$(flush_job)" = 0
check "the row is kept for later" test "$(outbox)" -ge 1
echo 202 > "$STATUS"
q "select ezlogs.connect('$KEY')" >/dev/null   # reconnecting resumes (the project URL is optional and kept)
check "reconnecting without the URL keeps it" test "$(q "select supabase_url from ezlogs.state")" = "https://local-test.supabase.co"
q "insert into public.items(name) values ('after-reconnect')" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 30
check "reconnecting resumes and sends what waited" test "$(outbox)" = 0

echo "== a batch EZLogs refuses for good (413) is dropped and counted, not retried forever"
echo 413 > "$STATUS"
q "insert into public.items(name) values ('refused-batch')" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 30
check "the refused rows left the outbox" test "$(outbox)" = 0
check "and were counted as dropped" test "$(q 'select dropped_total from ezlogs.state')" -ge 1
echo 202 > "$STATUS"
q "insert into public.items(name) values ('after-refused')" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 30
expect "the next post reports the dropped count" "assert posts[-1]['dropped_rows']>=1, posts[-1]['dropped_rows']"

echo "== a SERIALIZABLE transaction still gets shipped"
q "begin isolation level serializable; insert into public.items(name) values ('serializable-tx'); commit;" >/dev/null
q "select ezlogs.ensure_flush_job()" >/dev/null   # in an idle app the next write or a running job does this
wait_until "[ \"\$(outbox)\" = 0 ]" 30
expect "its row arrives" "assert any((r.get('new') or {}).get('name')=='serializable-tx' for r in rows)"

echo "== a burst of 1,000 transactions"
: > "$LOG"
for i in $(seq 1 1000); do echo "insert into public.items(name) values ('burst-$i');"; done | psql "$DB" -X -q
wait_until "[ \"\$(outbox)\" = 0 ]" 120
expect "1,000 rows delivered, each once, in posts under 64 KB" "
b=[r for r in rows if (r.get('new') or {}).get('name','').startswith('burst-')]
assert len(b)==1000 and len({r['id'] for r in b})==1000, (len(b), len({r['id'] for r in b}))
assert len(posts) <= 60 and all(len(json.dumps(p)) < 64000 for p in posts), len(posts)"

echo "== it never breaks the app"
q "alter table ezlogs.outbox rename to outbox_gone" >/dev/null
check "an app write succeeds with the outbox broken" q "insert into public.items(name) values ('outbox-broken')"
SIGNUP="$(node flows.mjs signup-only)"
check "a sign-up succeeds with the outbox broken" python3 -I -c "import json,sys; assert json.loads(sys.argv[1])['signUp']=='ok', sys.argv[1]" "$SIGNUP"
check "a write captured row by row succeeds with the outbox broken" q "insert into public.pairs15 values (900, 900, 'outbox-broken')"
q "alter table ezlogs.outbox_gone rename to outbox" >/dev/null
# 1.7.6: noting who made an account never fails Auth's audit entry, and with it the sign-up or invitation.
q "create function public.fail_outbox_update() returns trigger language plpgsql as \$\$ begin raise exception 'outbox broken on purpose'; end \$\$;
   create trigger fail_outbox_update before update on ezlogs.outbox for each row execute function public.fail_outbox_update();" >/dev/null
MADE="$(node flows.mjs admin-only)"
check "an account the Admin API creates is still created when noting who made it fails" python3 -I -c "import json,sys; assert json.loads(sys.argv[1])['created']=='ok', sys.argv[1]" "$MADE"
MADE_ID="$(python3 -c "import json,sys;print(json.loads(sys.argv[1])['userId'])" "$MADE")"
check "and Auth's audit entry for it is there" test "$(q "select count(*) from auth.audit_log_entries where payload->'traits'->>'user_id' = '$MADE_ID'")" = 1
q "drop trigger fail_outbox_update on ezlogs.outbox; drop function public.fail_outbox_update()" >/dev/null
check "a garbage setting never fails an audit entry or an account insert" q "begin;
  select set_config('ezlogs.new_account', 'not-a-number 00000000-0000-0000-0000-0000000000f9 unknown', true);
  insert into auth.audit_log_entries (id, payload) values (gen_random_uuid(), '{\"action\": \"user_signedup\", \"actor_id\": \"00000000-0000-0000-0000-0000000000f9\"}');
  select set_config('ezlogs.new_account', 'x y z w unknown', true);
  insert into auth.audit_log_entries (id, payload) values (gen_random_uuid(), '{\"action\": \"user_invited\", \"traits\": {\"user_id\": \"y\"}}');
  insert into auth.users (id, aud, role, email) values ('00000000-0000-0000-0000-0000000000f9', 'authenticated', 'authenticated', 'garbage@example.com');
  commit;"
q "delete from auth.users where id = '00000000-0000-0000-0000-0000000000f9'" >/dev/null
# 1.6.3: the outbox held by someone else (a VACUUM FULL, an upgrade) under the app's lock_timeout.
psql "$DB" -X -q -c "begin; lock table ezlogs.outbox in access exclusive mode; select pg_sleep(3); commit;" >/dev/null 2>&1 &
HOLDER=$!; sleep 1
check "an app write with a lock_timeout succeeds while the outbox is locked" q "set lock_timeout = '200ms'; insert into public.items(name) values ('outbox-locked')"
wait "$HOLDER"
# Supabase's roles wait for a lock forever by default: capture never waits for its tables (NOWAIT).
psql "$DB" -X -q -c "begin; lock table ezlogs.outbox in access exclusive mode; select pg_sleep(4); commit;" >/dev/null 2>&1 &
HOLDER=$!; sleep 1
T0=$(python3 -c 'import time;print(time.time())')
check "an app write that would wait forever (lock_timeout 0) succeeds at once while the outbox is held" q "set lock_timeout = 0; set statement_timeout = '2s'; insert into public.items(name) values ('outbox-held-nowait')"
T1=$(python3 -c 'import time;print(time.time())')
check "and does not wait for it" python3 -c "assert $T1-$T0 < 1, $T1-$T0"
wait "$HOLDER"
psql "$DB" -X -q -c "begin; lock table ezlogs.outbox in access exclusive mode; select pg_sleep(4); commit;" >/dev/null 2>&1 &
HOLDER=$!; sleep 1
HELD="$(psql "$DB" -X -q -v ON_ERROR_STOP=1 -c "begin" -c "insert into public.pairs15 select g, g, 'held' from generate_series(950, 1149) g" \
          -c "insert into public.items(name) values ('held-1')" -c "insert into public.items(name) values ('held-2')" -c "commit" 2>&1)"
check "while the outbox is held, a 200-row statement and two more warn once, not once per row" test "$(echo "$HELD" | grep -c WARNING)" = 1
wait "$HOLDER"
q "delete from public.pairs15 where note = 'held'; delete from public.items where name like 'held-%'" >/dev/null

echo "== 1.6.3: capture never takes a subtransaction id"
# The probe reads a backend's subtransaction cache, which Postgres shows from 16 on.
if [ "$(q 'show server_version_num')" -ge 160000 ]; then
# This backend's subtransaction cache (PG 16+), read once, before the commit: count and overflowed.
SUBX="select s.subxact_count || ':' || s.subxact_overflowed from pg_stat_get_backend_idset() b cross join lateral pg_stat_get_backend_subxact(b) s where pg_stat_get_backend_pid(b) = pg_backend_pid()"
check "the probe sees a subtransaction that writes (a control: what every capture cost before 1.6.3)" test "$(psql "$DB" -X -At -q -v ON_ERROR_STOP=1 -c "begin" -c "do \$\$ begin begin insert into public.feedback(message) values ('subx-probe'); exception when others then null; end; end \$\$" -c "$SUBX" -c "rollback")" = "1:false"
SUBX_OUT="$(psql "$DB" -X -At -q -v ON_ERROR_STOP=1 -c "begin" \
  -c "do \$\$ begin for i in 1..100 loop insert into public.items(name) values ('subx-' || i); end loop; end \$\$" \
  -c "do \$\$ begin for i in 1..100 loop update public.items set notes = 'subx ' || i where name = 'subx-1'; end loop; end \$\$" \
  -c "insert into public.pairs15 select g, g, 'subx' from generate_series(1000, 1099) g" \
  -c "insert into auth.users (id, aud, role, email) select gen_random_uuid(), 'authenticated', 'authenticated', 'subx-' || gen_random_uuid() || '@example.com' from generate_series(1, 70)" \
  -c "$SUBX" -c "commit" 2>&1)"
check "200 captured statements and 170 rows captured row by row in one transaction: no subtransaction id" test "$SUBX_OUT" = "0:false"
wait_until "[ \"\$(outbox)\" = 0 ]" 60
expect "and every one of them arrives" "
assert len([r for r in rows if (r.get('new') or {}).get('name','').startswith('subx-') and r['op']=='INSERT'])==100
assert len([r for r in rows if r['table']=='items' and r['op']=='UPDATE' and (r.get('new') or {}).get('notes','').startswith('subx ')])==100
assert len([r for r in rows if r['table']=='pairs15' and (r.get('new') or {}).get('note')=='subx'])==100
assert len([r for r in rows if r['table']=='users' and (r.get('new') or {}).get('email','').startswith('subx-')])==70"

else
  echo "  skip (pg_stat_get_backend_subxact needs Postgres 16+; capture is the same code on 15)"
fi
echo "== 1.6.3: one transaction records at most 10,000 rows one by one, then counts"
# nk and ok: columns named like the aliases the over-budget update count reads its rows by.
q "create table public.budget16 (id bigserial primary key, note text, nk int, ok int); grant all on public.budget16 to service_role;" >/dev/null
wait_until "[ \"\$(tracked public.budget16)\" = 1 ]" 10
q "update ezlogs.state set paused_until = now() + interval '5 minutes'" >/dev/null   # nothing ships while counted here
# 120 statements of 99 rows (captured per statement), then updates past the budget: rows written back
# as they were are not counted, real changes are. Then rows captured one by one (a table without a
# one-column key), the same, and the last 100 by another person; then 20,000 sign-ups.
psql "$DB" -X -q -v ON_ERROR_STOP=1 -c "begin" \
  -c "do \$\$ begin for i in 1..120 loop insert into public.budget16 (note) select 'b' from generate_series(1, 99); end loop; end \$\$" \
  -c "update public.budget16 set note = note where id <= 50" \
  -c "update public.budget16 set note = 'c' where id <= 20" \
  -c "commit" >/dev/null
psql "$DB" -X -q -v ON_ERROR_STOP=1 -c "begin" \
  -c "select set_config('request.jwt.claims', '{\"sub\":\"00000000-0000-0000-0000-0000000000a1\",\"role\":\"authenticated\"}', true)" \
  -c "insert into public.pairs15 select g, g, 'bud' from generate_series(10000, 22499) g" \
  -c "update public.pairs15 set note = note where a between 10000 and 10099" \
  -c "update public.pairs15 set note = 'bud2' where a between 10100 and 10129" \
  -c "commit" -c "begin" \
  -c "select set_config('request.jwt.claims', '{\"sub\":\"00000000-0000-0000-0000-0000000000a1\",\"role\":\"authenticated\"}', true)" \
  -c "insert into public.pairs15 select g, g, 'mix' from generate_series(30000, 40499) g" \
  -c "select set_config('request.jwt.claims', '{\"sub\":\"00000000-0000-0000-0000-0000000000b2\",\"role\":\"authenticated\"}', true)" \
  -c "insert into public.pairs15 select g, g, 'mix' from generate_series(40500, 40599) g" \
  -c "commit" >/dev/null
T0=$(python3 -c 'import time;print(time.time())')
psql "$DB" -X -q -v ON_ERROR_STOP=1 -c "begin" \
  -c "insert into auth.users (id, aud, role, email) select gen_random_uuid(), 'authenticated', 'authenticated', 'bud-' || gen_random_uuid() || '@example.com' from generate_series(1, 20000)" \
  -c "commit" >/dev/null
T1=$(python3 -c 'import time;print(time.time())')
# One row per table, operation (and the 'mix' transaction): rows recorded one by one, and the counted rest.
BUDGET="$(q "select coalesce(json_agg(x), '[]') from (select table_name as t, op, count(*) filter (where row_count is null) as rows, coalesce(sum(row_count), 0) as counted,
                    count(*) filter (where row_count is not null) as bulk, (array_agg(claims->>'sub') filter (where row_count is not null))[1] as bulk_sub,
                    count(distinct txid) as txs
               from ezlogs.outbox where table_name in ('budget16', 'pairs15', 'users') and (table_name <> 'users' or new_row->>'email' like 'bud-%' or row_count is not null)
              group by table_name, op, (coalesce(new_row->>'note', '') = 'mix' or (row_count is not null and claims is null and table_name = 'pairs15'))) x")"
check "statements past the budget: 10,098 rows (102 statements) one by one, the other 1,782 as one bulk row" python3 -I -c "
import json, sys
b = [x for x in json.loads(sys.argv[1]) if x['t'] == 'budget16' and x['op'] == 'INSERT']
assert b == [{'t': 'budget16', 'op': 'INSERT', 'rows': 10098, 'counted': 1782, 'bulk': 1, 'bulk_sub': None, 'txs': 1}], b" "$BUDGET"
check "an update past the budget counts the rows it changed, not the ones written back as they were (statement)" python3 -I -c "
import json, sys
b = [x for x in json.loads(sys.argv[1]) if x['t'] == 'budget16' and x['op'] == 'UPDATE']
assert b == [{'t': 'budget16', 'op': 'UPDATE', 'rows': 0, 'counted': 20, 'bulk': 1, 'bulk_sub': None, 'txs': 1}], b" "$BUDGET"
check "rows captured one by one: 10,000, then the other 2,500 as one bulk row with its actor" python3 -I -c "
import json, sys
b = [x for x in json.loads(sys.argv[1]) if x['t'] == 'pairs15' and x['op'] == 'INSERT' and x['rows'] == 10000 and x['txs'] == 1 and x['bulk_sub']]
assert b == [{'t': 'pairs15', 'op': 'INSERT', 'rows': 10000, 'counted': 2500, 'bulk': 1, 'bulk_sub': '00000000-0000-0000-0000-0000000000a1', 'txs': 1}], json.loads(sys.argv[1])" "$BUDGET"
check "an update past the budget counts the rows it changed, not the ones written back as they were (row by row)" python3 -I -c "
import json, sys
b = [x for x in json.loads(sys.argv[1]) if x['t'] == 'pairs15' and x['op'] == 'UPDATE']
assert b == [{'t': 'pairs15', 'op': 'UPDATE', 'rows': 0, 'counted': 30, 'bulk': 1, 'bulk_sub': '00000000-0000-0000-0000-0000000000a1', 'txs': 1}], b" "$BUDGET"
check "counted rows from two people say neither (unknown, never the wrong one)" python3 -I -c "
import json, sys
b = [x for x in json.loads(sys.argv[1]) if x['t'] == 'pairs15' and x['bulk'] == 1 and not x['bulk_sub']]
assert len(b) == 1 and b[0]['counted'] == 600, json.loads(sys.argv[1])" "$BUDGET"
check "20,000 sign-ups in one transaction: 10,000 recorded, the other 10,000 counted in one row" python3 -I -c "
import json, sys
b = [x for x in json.loads(sys.argv[1]) if x['t'] == 'users']
assert b == [{'t': 'users', 'op': 'INSERT', 'rows': 10000, 'counted': 10000, 'bulk': 1, 'bulk_sub': None, 'txs': 1}], b" "$BUDGET"
check "and the sign-ups past the budget cost little (20,000 in under 15 s)" python3 -c "assert $T1-$T0 < 15, $T1-$T0"
# The commit's sending fails (pg_net, Vault, a lock): the counted rows are recorded all the same.
q "CREATE OR REPLACE FUNCTION ezlogs.send_batch(max_rows int DEFAULT 500) RETURNS int LANGUAGE plpgsql SET search_path = ezlogs, pg_temp AS \$f\$ BEGIN RAISE EXCEPTION 'send failed (test)'; END \$f\$;
   update ezlogs.state set last_sent_at = null" >/dev/null
q "insert into public.pairs15 select g, g, 'sendfail' from generate_series(60000, 70049) g" >/dev/null 2>&1
check "a failed send at commit never undoes the counted rows" test "$(q "with t as (select txid from ezlogs.outbox where new_row->>'note' = 'sendfail' limit 1)
  select (select count(*) from ezlogs.outbox where row_count is null and txid = (select txid from t)) + (select coalesce(sum(row_count), 0) from ezlogs.outbox where row_count is not null and txid = (select txid from t))
         || ':' || (select count(*) from ezlogs.outbox where row_count is not null and txid = (select txid from t))")" = "10050:1"
# Done with that transaction: its counted rows never reach a later check (which one arrives first is timing).
q "with t as (select txid from ezlogs.outbox where new_row->>'note' = 'sendfail' limit 1) delete from ezlogs.outbox where txid in (select txid from t)" >/dev/null
psql "$DB" -X -q -v ON_ERROR_STOP=1 -f "$INSTALL" >/dev/null   # today's send_batch again, and the endpoint
q "CREATE OR REPLACE FUNCTION ezlogs.endpoint() RETURNS text LANGUAGE sql IMMUTABLE SET search_path = ezlogs, pg_temp AS \$\$ SELECT '$ENDPOINT' \$\$" >/dev/null
q "delete from ezlogs.outbox where table_name = 'pairs15' and txid in (select txid from ezlogs.outbox where new_row->>'note' = 'sendfail')" >/dev/null
# The app's own deferred trigger writes past the budget after EZLogs shipped at commit.
q "drop table if exists public.defer163; create table public.defer163 (id bigserial primary key, note text);
   create or replace function public.defer163_fill() returns trigger language plpgsql as \$f\$ begin insert into public.pairs15 select g, g, 'late' from generate_series(80000, 90049) g; return null; end \$f\$;
   create constraint trigger defer163_fill after insert on public.defer163 deferrable initially deferred for each row execute function public.defer163_fill();" >/dev/null
wait_until "[ \"\$(tracked public.defer163)\" = 1 ]" 10
# This section holds more rows than the size cap allows (nothing ships): lift the cap for it, once the
# background job's reconcile (which sets the cap) has run after the install above.
wait_until "[ \"\$(q 'select last_reconciled is not null from ezlogs.state')\" = t ]" 30
q "update ezlogs.state set outbox_cap_bytes = 1073741824, capture_paused_at = null, capture_paused_reason = null" >/dev/null
q "begin; insert into public.items(name) values ('late-first'); insert into public.defer163(note) values ('x'); commit;" >/dev/null
LATE=$(q "select (select count(*) from ezlogs.outbox where table_name = 'pairs15' and new_row->>'note' = 'late') + (select coalesce(sum(row_count), 0) from ezlogs.outbox where table_name = 'pairs15' and row_count is not null and op = 'INSERT' and txid = (select txid from ezlogs.outbox where new_row->>'note' = 'late' limit 1)) || ':' || (select count(*) from ezlogs.tx_marks where txid = (select txid from ezlogs.outbox where new_row->>'note' = 'late' limit 1))")
check "rows counted after the commit's shipping ran (the app's deferred triggers) are recorded too" python3 -c "assert '$LATE' == '10050:0', '$LATE'"
q "delete from ezlogs.outbox where table_name = 'pairs15' and row_count is null and new_row->>'note' = 'late'" >/dev/null
# The rows recorded one by one are known to arrive (above): send only the counted ones.
q "delete from ezlogs.outbox where row_count is null and (table_name in ('budget16', 'pairs15') or new_row->>'email' like 'bud-%');
   update ezlogs.state set paused_until = null" >/dev/null
q "select ezlogs.ensure_flush_job()" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 60
expect "the counted rows arrive as bulk rows, the shape a statement over 100 rows has" "
b = sorted((r['table'], r['op'], r['row_count']) for r in rows if r.get('row_count') and r['table'] in ('budget16', 'pairs15', 'users') and r['bulk'] == {})
late = [x for x in b if x[0] == 'pairs15' and x[2] not in (600, 2500, 30)]
assert [x for x in b if x not in late] == [('budget16', 'INSERT', 1782), ('budget16', 'UPDATE', 20), ('pairs15', 'INSERT', 600), ('pairs15', 'INSERT', 2500), ('pairs15', 'UPDATE', 30), ('users', 'INSERT', 10000)], b
assert len(late) == 1, b"
q "update ezlogs.state set capture_paused_at = now(), capture_paused_reason = 'test'" >/dev/null
q "delete from auth.users where email like 'bud-%' or email like 'subx-%'; delete from public.pairs15 where a >= 1000; drop table public.budget16, public.defer163; drop function public.defer163_fill()" >/dev/null
q "update ezlogs.state set capture_paused_at = null, capture_paused_reason = null, outbox_cap_bytes = 52428800" >/dev/null

echo "== concurrent writers don't wait for each other"
START=$(python3 -c 'import time;print(time.time())')
WRITERS=()
for w in $(seq 1 20); do (for i in $(seq 1 25); do echo "insert into public.items(name) values ('par-$w-$i');"; done | psql "$DB" -X -q) & WRITERS+=($!); done
wait "${WRITERS[@]}"   # only the writers: a bare `wait` would also wait for the receiver
END=$(python3 -c 'import time;print(time.time())')
check "500 inserts from 20 connections finish in under 10 s" python3 -c "assert $END-$START < 10, $END-$START"
wait_until "[ \"\$(outbox)\" = 0 ]" 60
check "and all of them are delivered" test "$(outbox)" = 0

check "no post ever went over 64 KB" python3 -I -c "
import json
sizes=[len(json.dumps(json.loads(l)['body'])) for l in open('$LOG') if l.strip()]
assert sizes and max(sizes) < 65536, max(sizes)"

echo "== one of Supabase's tables can't be tracked: the others still are"
q "drop trigger ezlogs_capture on auth.users; drop trigger ezlogs_capture on storage.objects; drop trigger ezlogs_capture on auth.sessions;
   drop function ezlogs.capture_auth_session()" >/dev/null
q "select ezlogs.attach_platform()" >/dev/null 2>&1
check "accounts and files are tracked though sessions could not be" test "$(q "select string_agg(tgrelid::regclass::text, ',' order by tgrelid::regclass::text) from pg_trigger where tgname='ezlogs_capture' and tgrelid in ('auth.users'::regclass, 'storage.objects'::regclass, 'auth.sessions'::regclass)")" = "auth.users,storage.objects"
psql "$DB" -X -q -v ON_ERROR_STOP=1 -f "$INSTALL" >/dev/null   # restores the function, and the endpoint
q "CREATE OR REPLACE FUNCTION ezlogs.endpoint() RETURNS text LANGUAGE sql IMMUTABLE SET search_path = ezlogs, pg_temp AS \$\$ SELECT '$ENDPOINT' \$\$" >/dev/null
check "and sessions are tracked once they can be" test "$(q "select count(*) from pg_trigger where tgname='ezlogs_capture' and tgrelid='auth.sessions'::regclass")" = 1

echo "== upgrade from a version without sessions"
echo 202 > "$STATUS"                          # EZLogs answers normally again
q "select ezlogs.connect('$KEY')" >/dev/null   # resume after the 401 drill above
wait_until "[ \"\$(outbox)\" = 0 ]" 30
q "drop trigger ezlogs_capture on auth.sessions" >/dev/null
check "re-applying the install (no connect) starts reading sessions" bash -c "psql '$DB' -X -q -v ON_ERROR_STOP=1 -f '$INSTALL' && test \"\$(psql '$DB' -X -At -c \"select count(*) from pg_trigger where tgname='ezlogs_capture' and tgrelid='auth.sessions'::regclass\")\" = 1"
# Re-applying restores the real endpoint (app.ezlogs.io, which refuses this test key): point it
# back at the test receiver and resume.
q "CREATE OR REPLACE FUNCTION ezlogs.endpoint() RETURNS text LANGUAGE sql IMMUTABLE SET search_path = ezlogs, pg_temp AS \$\$ SELECT '$ENDPOINT' \$\$" >/dev/null
q "select ezlogs.connect('$KEY')" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 30
check "an upgrade sends the sessions still valid again (EZLogs keeps one per id)" test "$(outbox)" = 0

echo "== 1.6.0: personal fields never leave the database"
check "the same personal column names as the server and both agents (shared list)" python3 -I -c "
import json, subprocess, sys
v = json.load(open('$HERE/personal_key_vectors.json'))
keys = v['personal'] + v['not_personal']
sql = 'select json_agg(ezlogs.is_personal_key(k) order by n) from unnest(%s::text[]) with ordinality t(k, n)' % (\"'{\" + ','.join('\"' + k + '\"' for k in keys) + \"}'\")
got = json.loads(subprocess.check_output(['psql', '$DB', '-X', '-At', '-c', sql]))
want = [True] * len(v['personal']) + [False] * len(v['not_personal'])
bad = [k for k, g, w in zip(keys, got, want) if g != w]
assert not bad, bad"
check "a list of phones or addresses is personal, a table that only mentions one is not" test "$(q "select string_agg(t || '=' || ezlogs.is_personal_table(t), ',' order by t) from unnest(array['phone_numbers','user_addresses','phone_calls','address_books','orders']) t")" = "address_books=false,orders=false,phone_calls=false,phone_numbers=true,user_addresses=true"
q "create table public.contacts16 (id bigserial primary key, name text, email text, phone text, street_address text, phone_verified boolean, city text, profile jsonb);
   create table public.phone_numbers (id bigserial primary key, number text, label text, contact_id bigint, verified_at timestamptz);
   grant all on public.contacts16, public.phone_numbers to service_role;" >/dev/null
wait_until "[ \"\$(tracked public.contacts16)\" = 1 ] && [ \"\$(tracked public.phone_numbers)\" = 1 ]" 10
q "insert into public.contacts16 (name, email, phone, street_address, phone_verified, city, profile) values ('Ana', 'ana@x.io', '0721 000 333', 'Main 4', false, 'Cluj', '{\"mobile\": \"0722\", \"plan\": \"pro\"}')" >/dev/null
q "update public.contacts16 set phone = '0721 999 111', city = 'Iasi' where name = 'Ana'" >/dev/null
q "update public.contacts16 set city = 'Brasov' where name = 'Ana'" >/dev/null
q "update public.contacts16 set profile = '{\"mobile\": \"0733\", \"plan\": \"pro\"}', phone_verified = true where name = 'Ana'" >/dev/null
q "update public.contacts16 set phone = '' where name = 'Ana'" >/dev/null
q "insert into public.phone_numbers (number, label, contact_id) values ('0721 000 333', 'Home', 1)" >/dev/null
q "insert into public.contacts16 (name, phone) select 'C' || g, '07' || g from generate_series(1, 150) g" >/dev/null
q "update public.contacts16 set phone = '0700 000 000' where name like 'C%'" >/dev/null
q "delete from public.contacts16 where name = 'Ana'" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 30
expect "no phone, address or other personal value was sent" "
sent = [r for r in rows if r['table'] in ('contacts16', 'phone_numbers')]
# Everything but the row's own numbers (id, txid, the two timestamps): their digits can hold '0733' by chance.
data = json.dumps([{k: v for k, v in r.items() if k not in ('id', 'txid', 'captured_at', 'tx_started_at')} for r in sent])
hits = [s for s in ('0721', '0722', '0733', '0700', 'Main 4', '\"07') if s in data]
assert not hits, (hits, data)"
expect "a new row keeps its email, booleans and other columns; its personal values are masked" "
i=[r for r in rows if r['table']=='contacts16' and r['op']=='INSERT' and r['new'] and r['new'].get('name')=='Ana'][0]['new']
assert i['phone']=='[redacted]' and i['street_address']=='[redacted]' and i['email']=='ana@x.io' and i['phone_verified'] is False and i['city']=='Cluj', i
assert i['profile']=={'mobile': '[redacted]', 'plan': 'pro'}, i"
expect "a personal change is sent masked on both sides; an unchanged one is left out of both" "
u=[r for r in rows if r['table']=='contacts16' and r['op']=='UPDATE' and r.get('new')]
assert u[0]['old']['phone']=='[redacted]' and u[0]['new']['phone']=='[redacted]' and u[0]['new']['city']=='Iasi', u[0]
assert 'phone' not in u[1]['new'] and 'phone' not in u[1]['old'] and u[1]['new']['city']=='Brasov', u[1]
assert u[2]['old']['profile']=={'mobile': '[redacted]', 'plan': 'pro'} and u[2]['new']['profile']=={'mobile': '[redacted]', 'plan': 'pro'} and u[2]['new']['phone_verified'] is True, u[2]
assert u[3]['old']['phone']=='[redacted]' and u[3]['new']['phone']=='', u[3]"
expect "a list of phones has its values masked, never its links or times" "
p=[r for r in rows if r['table']=='phone_numbers'][0]['new']
assert p['number']=='[redacted]' and p['label']=='[redacted]' and p['contact_id']==1, p"
expect "a bulk update says a personal column changed, never the value" "
b=[r for r in rows if r['table']=='contacts16' and r.get('bulk') and r['op']=='UPDATE']
assert b and b[-1]['bulk']['columns']['phone']=={'changed': True}, b"
expect "a deleted row's personal values are masked" "
d=[r for r in rows if r['table']=='contacts16' and r['op']=='DELETE' and r.get('old')]
assert d and d[-1]['old']['phone']=='' and d[-1]['old']['street_address']=='[redacted]', d[-1]"
check "name_records refuses a personal column" bash -c "psql '$DB' -X -At -c \"select ezlogs.name_records('public.contacts16', 'phone')\" 2>&1 | grep -q 'holds personal data'"
check "the raw values stay in this database's outbox only until sent (nothing waits)" test "$(outbox)" = 0

echo "== 1.7.0: a large value is never converted to text on the app's update"
q "create table public.docs17 (id bigserial primary key, title text, doc jsonb, body text);
   create table public.part17 (id bigint, title text, doc jsonb, primary key (id)) partition by range (id);
   create table public.part17_a partition of public.part17 for values from (0) to (1000);
   grant all on public.docs17, public.part17 to service_role;" >/dev/null
wait_until "[ \"\$(tracked public.docs17)\" = 1 ] && [ \"\$(tracked public.part17)\" = 1 ]" 10
q "insert into public.docs17 (title, doc, body)
   select 'd' || g.i, jsonb_build_object('k', (select string_agg(md5(random()::text || x.i || g.i), '') from generate_series(1, 32768) x(i))),
          (select string_agg(md5(random()::text || y.i || g.i), '') from generate_series(1, 400) y(i))
     from generate_series(1, 50) g(i);
   insert into public.part17 select g.i, 'p' || g.i, jsonb_build_object('k', (select string_agg(md5(random()::text || x.i || g.i), '') from generate_series(1, 700) x(i))) from generate_series(1, 3) g(i)" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 60
q "alter table public.docs17 disable trigger ezlogs_capture_upd" >/dev/null
T0=$(python3 -c 'import time;print(time.time())'); q "update public.docs17 set title = title || '!'" >/dev/null; T1=$(python3 -c 'import time;print(time.time())')
q "alter table public.docs17 enable trigger ezlogs_capture_upd" >/dev/null
T2=$(python3 -c 'import time;print(time.time())'); q "update public.docs17 set title = title || '?'" >/dev/null; T3=$(python3 -c 'import time;print(time.time())')
check "50 rows holding 1 MB of json each: capture adds well under a second (was seconds: each value converted to text twice)" python3 -c "base=$T1-$T0; withc=$T3-$T2; assert withc < base + 0.5, (base, withc)"
q "update public.docs17 set doc = doc::text::jsonb where id <= 5" >/dev/null                      # sent again, unchanged
q "update public.docs17 set doc = jsonb_set(doc, '{k}', to_jsonb(overlay(doc->>'k' placing 'Z' from 10 for 1))) where id = 1" >/dev/null   # same size
q "update public.part17 set title = title || '!' where id = 1" >/dev/null
q "update public.part17 set doc = doc::text::jsonb where id = 2" >/dev/null
q "update public.part17 set doc = jsonb_set(doc, '{k}', to_jsonb(overlay(doc->>'k' placing 'Z' from 10 for 1))) where id = 3" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 60
expect "an update of other columns carries no large value, and one sent again unchanged is no change" "
u=[r for r in rows if r['table']=='docs17' and r['op']=='UPDATE']
assert len(u)==51, len(u)   # 50 titles (the first update ran without capture, as the baseline), none for the 5 sent again, 1 same-size change
assert all('doc' not in r['new'] and 'body' not in r['new'] for r in u[:50]), [r['new'] for r in u[:50] if 'doc' in r['new']][:1]"
expect "a large value changed to one of the same size reads as changed, never as nothing" "
r=[r for r in rows if r['table']=='docs17' and r['op']=='UPDATE'][-1]
assert r['new']['doc'].endswith('not recorded]') and r['new']['doc']!=r['old']['doc'], r"
expect "row by row too (a partitioned table): other columns only; sent again is nothing; same size is changed" "
u=[r for r in rows if r['table'] in ('part17', 'part17_a') and r['op']=='UPDATE']
assert len(u)==2, u
assert u[0]['new']['title']=='p1!' and u[0]['new']['doc']==u[0]['old']['doc'], u[0]
assert u[1]['new']['doc'].endswith('not recorded]') and u[1]['new']['doc']!=u[1]['old']['doc'], u[1]"
q "create table public.wide17 (id bigserial primary key, title text, doc jsonb); grant all on public.wide17 to service_role;" >/dev/null
wait_until "[ \"\$(tracked public.wide17)\" = 1 ]" 10
q "insert into public.wide17 (title, doc) select 'w' || g.i, jsonb_build_object('k', (select string_agg(md5(random()::text || x.i || g.i), '') from generate_series(1, 700) x(i))) from generate_series(1, 150) g(i)" >/dev/null
q "update public.wide17 set title = 'same'" >/dev/null
q "update public.wide17 set doc = doc::text::jsonb" >/dev/null
q "update public.wide17 set doc = jsonb_set(doc, '{k}', to_jsonb(overlay(doc->>'k' placing 'Z' from 10 for 1)))" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 60
expect "in bulk: what an update set, never a value sent again, and a same-size change" "
b=[r['bulk']['columns'] for r in rows if r['table']=='wide17' and r['op']=='UPDATE']
assert b==[{'title': 'same'}, {'doc': {'changed': True}}], b"
q "create table public.bulk17 (id bigserial primary key, status text, doc jsonb); grant all on public.bulk17 to service_role;" >/dev/null
wait_until "[ \"\$(tracked public.bulk17)\" = 1 ]" 10
q "insert into public.bulk17 (status, doc) select 'a', jsonb_build_object('k', (select string_agg(md5(random()::text || x.i || g.i), '') from generate_series(1, 16384) x(i))) from generate_series(1, 120) g(i)" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 60
q "alter table public.bulk17 disable trigger ezlogs_capture_upd" >/dev/null
T0=$(python3 -c 'import time;print(time.time())'); q "update public.bulk17 set status = 'b'" >/dev/null; T1=$(python3 -c 'import time;print(time.time())')
q "alter table public.bulk17 enable trigger ezlogs_capture_upd" >/dev/null
T2=$(python3 -c 'import time;print(time.time())'); q "update public.bulk17 set status = 'c'" >/dev/null; T3=$(python3 -c 'import time;print(time.time())')
check "a bulk update of another column never reads 120 rows' 500 KB values (they kept their stored form)" python3 -c "base=$T1-$T0; withc=$T3-$T2; assert withc < 1.5 * base + 0.3, (base, withc)"
q "drop table public.docs17, public.part17, public.wide17, public.bulk17" >/dev/null

echo "== 1.7.0: connect never makes sign-ins wait"
q "drop trigger ezlogs_capture on auth.users" >/dev/null
psql "$DB" -X -q -c "begin; lock table auth.users in share mode; select pg_sleep(3); commit;" >/dev/null 2>&1 &
HOLDER=$!; sleep 1
T0=$(python3 -c 'import time;print(time.time())'); q "select ezlogs.attach_platform()" >/dev/null 2>&1; T1=$(python3 -c 'import time;print(time.time())')
check "a busy auth.users is waited for at most 100 ms (sign-ins queue behind a waiting trigger), then retried" python3 -c "assert $T1-$T0 < 0.8, $T1-$T0"
wait "$HOLDER"
q "select ezlogs.attach_platform()" >/dev/null
check "and tracked once free" test "$(q "select count(*) from pg_trigger where tgname='ezlogs_capture' and tgrelid='auth.users'::regclass")" = 1
check "the sessions read comes before any trigger is made, so no sign-in waits for it" python3 -I -c "
src = open('$INSTALL').read().split('FUNCTION ezlogs.attach_platform()')[1].split('\$\$;')[0]
assert src.index('FROM auth.sessions se') < src.index('ON auth.users') < src.index('ON storage.objects'), 'order'"

echo "== 1.7.0: the size cap counts the outbox's real size, never the space a drained backlog left"
echo 503 > "$STATUS"
q "update ezlogs.state set paused_until = now() + interval '1 hour'" >/dev/null
q "update ezlogs.state set outbox_cap_bytes = greatest(1, pg_total_relation_size('ezlogs.outbox') / 2)" >/dev/null
q "insert into public.items(name) values ('small-1'), ('small-2')" >/dev/null
q "update ezlogs.state set paused_until = null" >/dev/null; q "select ezlogs.flush()" >/dev/null
check "an outbox big on disk but nearly empty does not pause capture" test -z "$(q 'select capture_paused_at from ezlogs.state')"
q "update ezlogs.state set paused_until = now() + interval '1 hour'" >/dev/null
for i in $(seq 1 30); do echo "insert into public.items(name) values ('fill17-$i-' || repeat('f', 900));"; done | psql "$DB" -X -q
EST="(select coalesce((b.hi - b.lo + 1) * (select coalesce(sum(pg_column_size(o.*)), 0)::numeric / count(*) from (select distinct b.lo + (b.hi - b.lo) * g / 99 as pid from generate_series(0, 99) g) p left join ezlogs.outbox o on o.id = p.pid), 0) from (select min(id) lo, max(id) hi from ezlogs.outbox) b)"
q "update ezlogs.state set outbox_cap_bytes = ($EST * 1.5)::bigint, paused_until = null" >/dev/null; q "select ezlogs.flush()" >/dev/null
check "rows past half the cap on an outbox past the cap on disk pause it (before 1.7.0: only past the whole cap)" test "$(q "select capture_paused_reason from ezlogs.state")" = "the outbox reached its size limit (EZLogs could not keep up)"
q "delete from ezlogs.outbox where id in (select id from ezlogs.outbox order by id limit 12); update ezlogs.state set paused_until = now() + interval '1 hour'" >/dev/null
q "select ezlogs.flush()" >/dev/null
check "and stays paused while they are over a quarter of it" test -n "$(q 'select capture_paused_at from ezlogs.state')"
echo 202 > "$STATUS"
q "update ezlogs.state set paused_until = null, failures = 0" >/dev/null
wait_until "[ -z \"\$(q 'select capture_paused_at from ezlogs.state')\" ]" 30
check "it resumes once the rows are under a quarter of the cap" test -z "$(q 'select capture_paused_at from ezlogs.state')"
q "update ezlogs.state set outbox_cap_bytes = 52428800" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 30

echo "== 1.7.0: shipping at commit"
check "tx_marks is unlogged: no WAL, never in a publication of all tables" test "$(q "select relpersistence from pg_class where oid = 'ezlogs.tx_marks'::regclass")" = u
q "select cron.unschedule('ezlogs-flush') where exists (select 1 from cron.job where jobname = 'ezlogs-flush')" >/dev/null
q "update ezlogs.state set last_sent_at = clock_timestamp()" >/dev/null
RR=$(psql "$DB" -X -q -v ON_ERROR_STOP=1 2>&1 <<SQL
begin isolation level repeatable read;
select 1;
\! psql "$DB" -X -q -c "update ezlogs.state set last_sent_at = clock_timestamp() - interval '1 minute'"
insert into public.items(name) values ('repeatable-read');
commit;
SQL
)
printf '%s' "$RR" > "$WORK/rr.out"
check "a REPEATABLE READ transaction commits without a warning, after the state changed" bash -c "! grep -qiE 'warning|error' '$WORK/rr.out'"
check "and the flush job is asked for" test "$(flush_job)" = 1
wait_until "[ \"\$(outbox)\" = 0 ]" 30
expect "and its row arrives" "assert any((r.get('new') or {}).get('name')=='repeatable-read' for r in rows)"
q "update ezlogs.state set paused_until = now() + interval '1 hour'" >/dev/null
q "do \$\$ begin for i in 1..120 loop insert into public.items(name) values ('backlog-' || i); end loop; end \$\$" >/dev/null
q "select cron.unschedule('ezlogs-flush') where exists (select 1 from cron.job where jobname = 'ezlogs-flush')" >/dev/null
q "update ezlogs.state set paused_until = null, last_sent_at = null" >/dev/null
q "insert into public.items(name) values ('ships-the-backlog')" >/dev/null
SENT_AT_COMMIT=$(q "select count(*) from ezlogs.outbox where request_id is not null")
check "a commit posts at most 50 waiting rows; the flush job sends the rest" python3 -c "assert 1 <= $SENT_AT_COMMIT <= 50, $SENT_AT_COMMIT"
wait_until "[ \"\$(outbox)\" = 0 ]" 30
check "and all of them arrive" test "$(outbox)" = 0

echo "== 1.7.0: a copy restored into another project (its key can't be read) disconnects itself"
q "delete from vault.secrets where name = 'ezlogs_ingest_key'" >/dev/null
q "insert into public.items(name) values ('key-gone')" >/dev/null
q "select ezlogs.flush()" >/dev/null
check "a key that can't be read is waited out first (never a passing failure)" test "$(q "select (connected_at is not null)::text || ':' || (select count(*) from ezlogs.key_watch) from ezlogs.state")" = "true:1"
q "update ezlogs.key_watch set missing_since = now() - interval '11 minutes'" >/dev/null
q "select ezlogs.flush()" >/dev/null
check "after 10 minutes it is disconnected, says why, and its job is gone" test "$(q "select (connected_at is null)::text || ':' || (last_error like 'The EZLogs key can''t be read%')::text from ezlogs.state"):$(flush_job)" = "true:true:0"
BEFORE_COPY=$(outbox)
q "insert into public.items(name) values ('written-in-the-copy')" >/dev/null
check "and records nothing more" test "$(outbox)" = "$BEFORE_COPY"
q "select ezlogs.connect('$KEY')" >/dev/null
wait_until "[ \"\$(outbox)\" = 0 ]" 30
check "connecting again sends what waited" test "$(q "select (connected_at is not null)::text || ':' || (select count(*) from ezlogs.key_watch) from ezlogs.state"):$(outbox)" = "true:0:0"

echo "== status and uninstall"
check "connect says which version is running" bash -c "psql '$DB' -X -At -c \"select ezlogs.connect('$KEY')\" | grep -q '^Connected (EZLogs 1.7.6)\. Now recording changes to [0-9][0-9]* tables\?, '"
check "status reports the connection" python3 -I -c "import json,sys; s=json.loads(sys.argv[1]); assert s['connected'] and s['version']=='1.7.6' and s['waiting_rows']==0 and s['dropped_total']>=1, s" "$(q 'select ezlogs.status()')"
check "the table created before connect is tracked since" test "$(tracked public.pre_connect)" = 1
echo "== 1.5.5: Security Advisor, credential names, a busy table"
check "every ezlogs function pins its search_path (Advisor lint function_search_path_mutable)" test "$(q "select count(*) from pg_proc where pronamespace = 'ezlogs'::regnamespace and not exists (select 1 from unnest(coalesce(proconfig, '{}')) c where c like 'search_path=%')")" = 0
check "credential names are left out" test "$(q "select bool_and(ezlogs.is_sensitive_key(k)) from unnest(array['webhook_url','slackWebhookUrl','database_url','DATABASE_URL','connection_string','dsn','sentry_dsn','jwt','access_key','aws_access_key_id','license_key','seed_phrase','invite_code','magic_link']) k")" = t
check "a one-time code table's code column is left out, a setting's value or a discount code is not" test "$(q "select ezlogs.is_one_time_code_column('verification','value') and ezlogs.is_one_time_code_column('verification','identifier') and ezlogs.is_one_time_code_column('otp_codes','code') and ezlogs.is_one_time_code_column('EmailVerifications','value') and ezlogs.is_one_time_code_column('login_codes','code') and ezlogs.is_one_time_code_column('OTPCode','code') and not ezlogs.is_one_time_code_column('verification','expiresAt') and not ezlogs.is_one_time_code_column('settings','value') and not ezlogs.is_one_time_code_column('discount_codes','code')")" = t
check "ordinary names are still recorded" test "$(q "select bool_or(ezlogs.is_sensitive_key(k)) from unnest(array['key_results','cookies','webhooks','stripe_webhook_events','webhook_id','authorizations','title','status','sort_key','monkey','dsnap']) k")" = f
psql "$DB" -X -q -c "begin; lock table public.items in access exclusive mode; select pg_sleep(6); commit;" >/dev/null 2>&1 &
HOLDER=$!; sleep 1
T0=$(python3 -c 'import time;print(time.time())')
check "uninstall waits at most 100 ms for a busy table and removes nothing" bash -c "out=\$(psql '$DB' -X -At -c 'select ezlogs.uninstall()' 2>&1); echo \"\$out\" | grep -q 'busy right now, so nothing was removed' && test \"\$(psql '$DB' -X -At -c \"select count(*) from pg_namespace where nspname='ezlogs'\")\" = 1"
T1=$(python3 -c 'import time;print(time.time())')
check "and gives up at once" python3 -c "assert $T1-$T0 < 1.0, $T1-$T0"
wait "$HOLDER"
# The app's own object over an ezlogs table: uninstall names it and removes nothing (never a cascade).
q "create view public.my_outbox_view as select count(*) as n from ezlogs.outbox" >/dev/null
check "uninstall never cascades into the app's own objects: it names them and removes nothing" bash -c "out=\$(psql '$DB' -X -At -c 'select ezlogs.uninstall()' 2>&1); echo \"\$out\" | grep -q 'nothing was removed: your own objects depend on EZLogs (view public.my_outbox_view)' && test \"\$(psql '$DB' -X -At -c \"select count(*) from pg_namespace where nspname='ezlogs'\")\" = 1 && test \"\$(psql '$DB' -X -At -c \"select count(*) from pg_trigger where tgname like 'ezlogs_capture%'\")\" -gt 0 && psql '$DB' -X -At -c 'select n from public.my_outbox_view' >/dev/null"
q "drop view public.my_outbox_view" >/dev/null
# A default calling an ezlogs function, and an extension put in the ezlogs schema: named, nothing removed.
q "create table public.my_defaults (id int, v text default ezlogs.version())" >/dev/null
check "a default of the app's calling an ezlogs function blocks the uninstall too" bash -c "psql '$DB' -X -At -c 'select ezlogs.uninstall()' 2>&1 | grep -q 'default value for column v of table public.my_defaults'"
q "drop table public.my_defaults" >/dev/null
q "create extension if not exists tablefunc schema ezlogs" >/dev/null
check "an extension installed in the ezlogs schema is named, never dropped with it" bash -c "psql '$DB' -X -At -c 'select ezlogs.uninstall()' 2>&1 | grep -q 'extension tablefunc' && test \"\$(psql '$DB' -X -At -c \"select count(*) from pg_extension where extname='tablefunc'\")\" = 1"
q "drop extension tablefunc" >/dev/null
check "uninstall" q "select ezlogs.uninstall()"
check "no triggers, no schema, no key, no job are left" test "$(q "select (select count(*) from pg_trigger where tgname like 'ezlogs\_capture%') + (select count(*) from pg_namespace where nspname='ezlogs') + (select count(*) from vault.secrets where name='ezlogs_ingest_key') + (select count(*) from cron.job where jobname='ezlogs-flush') + (select count(*) from pg_event_trigger where evtname='ezlogs_track_tables')")" = 0
check "the app still writes after uninstall" q "insert into public.items(name) values ('after-uninstall')"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
