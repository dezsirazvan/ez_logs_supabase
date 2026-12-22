-- EZLogs for Supabase: the database records what changed, who did it, and ships it to EZLogs.
--
-- Your editor may warn that this contains DELETE or DROP. Every one of them touches only EZLogs'
-- own things: its own waiting rows in the `ezlogs` schema (once EZLogs received them, or the oldest
-- when too many wait), its own job's run history, older versions of its own functions, and (only if
-- you run ezlogs.uninstall()) its own triggers, key and schema. Nothing here changes or deletes
-- your app's data.
--
-- Apply once as a migration (Lovable, Bolt, the Supabase SQL editor, `supabase db push`).
-- Re-applying upgrades in place and keeps anything still waiting to be sent.
-- Then, once, in the SQL editor (NEVER in a migration: migrations end up in git):
--
--   select ezlogs.connect('ezldb_...your database key...', 'https://<project>.supabase.co');
--
-- Nothing is recorded until connect() runs.
--
-- What it does:
--   * on every table in `public` (new tables are picked up): capture once per statement (three
--     statement triggers and functions made for that table; a table without a one-column key has
--     one row trigger), on auth.users (sign-ups, sign-ins, account changes; who made a new account from
--     the entry Auth writes for it in auth.audit_log_entries, its action and actor only), on auth.sessions (a
--     new session's id and user only) and on storage.objects (files), writing into ezlogs.outbox
--     with sensitive and ignored columns removed (inside json too) and large values replaced by
--     their size; an update carries what changed; a statement over 100 rows is one bulk row; one
--     transaction records at most 10 MB of rows one by one (at most 10,000 rows, plus the rest of
--     the statement that crosses it), and past that each table's changes are one bulk row with
--     their count (the rows written, less updates that wrote a row back as it was);
--   * once, after connect: the id and name of existing rows of the tables other tables point at
--     (classes a booking names), so a new booking reads "for class 'Power Hour'" even if that
--     class never changes; never tables tied to sign-in accounts or named like people or
--     accounts; ezlogs.untrack() leaves any other table out (ezlogs.send_record_names);
--   * who did it comes from the login Supabase already verified (request.jwt.claims);
--   * when a writing transaction commits, at most once a second, the database posts what is
--     waiting to EZLogs with pg_net; rows leave the outbox only after EZLogs confirmed them;
--   * a pg_cron job (`ezlogs-flush`) exists only while rows wait or await confirmation, and
--     removes itself, so an idle project runs nothing of ours and still pauses normally.
--
-- Guarantees:
--   * it never blocks or breaks a write: the work that can fail (reading the row, the login, the
--     tags) swallows its own errors and writes nothing, so it never costs a subtransaction id
--     (more than 64 in one transaction slow every session of the database); the only writes are
--     plain inserts into EZLogs' own tables, which fail only where the app's write fails too
--     (disk full); the work at commit is bounded, index-only, takes no lock anyone waits for
--     and swallows its own errors; everything else (confirmations, cleanup, attaching tables)
--     runs in the flush job, with short lock timeouts;
--   * it never fills the database: once the outbox passes 50 MB on disk (or 5% of the database)
--     with its rows past half of that, capture pauses until they drain to a quarter, and no single
--     transaction adds more than 10 MB plus at most
--     one statement's rows (at most 100 rows, under 80 KB each);
--   * nothing here is reachable through Supabase's HTTP API (own schema, no grants);
--   * data only ever goes to app.ezlogs.io (hard-coded, not a setting);
--   * the key lives in Supabase Vault (readable there by the database owner and service_role,
--     as every Vault secret is; it is an ingest-only key that can never read data back).
--
-- Limits: about 45,000 changed rows a minute shipped (posts stay under 48 KB: pg_net stalls on
-- bigger bodies); past 500,000 waiting rows or 7 days the oldest are dropped (and counted).
--
-- Remove everything with: select ezlogs.uninstall();

-- Robust on any Supabase host, now and when the host changes things:
-- * functions are not checked against other objects at creation (what pg_dump does), so an
--   optional extension or a changed Supabase table can't stop the install;
-- * only extensions every host allows are named (Lovable's SQL editor refuses a whole script
--   naming one outside its list); Supabase Vault ships installed on Supabase and Lovable Cloud,
--   so it is not created here, and ezlogs.connect() says what is missing, if anything;
-- * in the Supabase SQL editor the script is one transaction (it applies completely or not
--   at all); running it again is always safe either way.
SET check_function_bodies = false;

-- In the `extensions` schema, as Supabase recommends (else its Security Advisor warns about an
-- extension in public); plain if a project has no such schema.
DO $$
BEGIN
  BEGIN
    CREATE EXTENSION IF NOT EXISTS pg_net WITH SCHEMA extensions;
  EXCEPTION WHEN others THEN
    CREATE EXTENSION IF NOT EXISTS pg_net;
  END;
EXCEPTION WHEN others THEN
  RAISE NOTICE '[ezlogs] pg_net not available (%); enable it before ezlogs.connect()', SQLERRM;
END $$;

-- pg_cron runs the flush job (confirmations, retries, cleanup). connect() requires it.
DO $$
BEGIN
  CREATE EXTENSION IF NOT EXISTS pg_cron;
EXCEPTION WHEN others THEN
  RAISE NOTICE '[ezlogs] pg_cron not available (%); enable it before ezlogs.connect()', SQLERRM;
END $$;

-- The older Next.js trigger install (public.ezlogs_audit_log) ships rows through the app
-- server. Two shippers on one database would send every change twice.
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'ezlogs_audit' AND NOT tgisinternal) THEN
    RAISE EXCEPTION '[ezlogs] this database already has the ezlogs-nextjs triggers (public.ezlogs_audit_log). '
      'Remove them first: in the app''s folder run npx ezlogs-nextjs@latest uninstall-triggers (it reads DATABASE_URL), '
      'or paste the SQL that npx ezlogs-nextjs@latest uninstall-triggers --print prints here; then run this file again.';
  END IF;
END $$;

CREATE SCHEMA IF NOT EXISTS ezlogs;
REVOKE ALL ON SCHEMA ezlogs FROM PUBLIC;
DO $$
DECLARE r text;
BEGIN
  FOREACH r IN ARRAY ARRAY['anon', 'authenticated', 'service_role'] LOOP
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN
      EXECUTE format('REVOKE ALL ON SCHEMA ezlogs FROM %I', r);
    END IF;
  END LOOP;
END $$;

-- Re-applying this file (an upgrade) must never take a lock on a table every captured write
-- uses unless something is really missing: ALTER TABLE ... ADD COLUMN IF NOT EXISTS and CREATE
-- INDEX IF NOT EXISTS lock the table even when there is nothing to do. These check the catalog
-- first, and wait at most half a second for the lock when a change is needed (the install then
-- stops with a message; run it again), so the app's writes never queue behind it for long.
CREATE OR REPLACE FUNCTION ezlogs.ensure_column(tbl text, col text, def text) RETURNS void
  LANGUAGE plpgsql
  SET search_path = ezlogs, pg_temp
AS $$
DECLARE
  prev text := current_setting('lock_timeout');
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid = tbl::regclass AND attname = col AND attnum > 0 AND NOT attisdropped) THEN
    PERFORM set_config('lock_timeout', '500ms', true);
    EXECUTE format('ALTER TABLE %s ADD COLUMN IF NOT EXISTS %I %s', tbl, col, def);
    PERFORM set_config('lock_timeout', prev, true);
  END IF;
EXCEPTION WHEN lock_not_available THEN
  RAISE EXCEPTION '[ezlogs] % is busy right now, so this upgrade stopped without changing anything. Run it again in a moment.', tbl;
END;
$$;

CREATE OR REPLACE FUNCTION ezlogs.ensure_index(name text, ddl text) RETURNS void
  LANGUAGE plpgsql
  SET search_path = ezlogs, pg_temp
AS $$
DECLARE
  prev text := current_setting('lock_timeout');
BEGIN
  IF to_regclass('ezlogs.' || quote_ident(name)) IS NULL THEN
    PERFORM set_config('lock_timeout', '500ms', true);
    EXECUTE ddl;
    PERFORM set_config('lock_timeout', prev, true);
  END IF;
EXCEPTION WHEN lock_not_available THEN
  RAISE EXCEPTION '[ezlogs] the outbox is busy right now, so this upgrade stopped without changing anything. Run it again in a moment.';
END;
$$;

-- ---------------------------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS ezlogs.outbox (
  id             bigserial   PRIMARY KEY,
  schema_name    text        NOT NULL,
  table_name     text        NOT NULL,
  op             text        NOT NULL CHECK (op IN ('INSERT', 'UPDATE', 'DELETE')),
  old_row        jsonb,
  new_row        jsonb,
  resource_id    text,
  -- Who: a subset of the verified JWT claims (and our server agent's actor id, if set).
  -- EZLogs turns it into an actor, so that rule can improve without re-running this file.
  claims         jsonb,
  correlation_id text,
  txid           bigint      NOT NULL DEFAULT txid_current(),
  -- With txid, names the transaction even after a restore reuses transaction ids.
  tx_started_at  timestamptz NOT NULL DEFAULT transaction_timestamp(),
  captured_at    timestamptz NOT NULL DEFAULT clock_timestamp(),
  -- The pg_net request carrying this row, and when it was sent, until EZLogs confirms it.
  request_id     bigint,
  sent_at        timestamptz
);

-- One row. Shipping state and what status() shows.
CREATE TABLE IF NOT EXISTS ezlogs.state (
  one              boolean     PRIMARY KEY DEFAULT true CHECK (one),
  install_id       uuid        NOT NULL DEFAULT gen_random_uuid(),
  supabase_url     text,
  connected_at     timestamptz,
  last_sent_at     timestamptz,
  last_status      int,
  last_error       text,
  failures         int         NOT NULL DEFAULT 0,
  paused_until     timestamptz,
  last_reconciled  timestamptz,
  -- Rows dropped since install (too old, too many, or refused by EZLogs). Only grows.
  dropped_total    bigint      NOT NULL DEFAULT 0,
  -- The empty post connect() sends, so EZLogs shows "Connected" at once; status() reads its reply.
  hello_request_id bigint
);
-- Columns added by later versions: ensure_column, near the end of this file.
INSERT INTO ezlogs.state (one) VALUES (true) ON CONFLICT DO NOTHING;

-- Tables a person took out with ezlogs.untrack(); nothing puts them back but ezlogs.track().
CREATE TABLE IF NOT EXISTS ezlogs.excluded (table_oid oid PRIMARY KEY);

-- Tables a person recorded with ezlogs.track() though their name is one EZLogs skips.
CREATE TABLE IF NOT EXISTS ezlogs.tracked (table_oid oid PRIMARY KEY);

-- The column a person recognises a table's rows by, set with ezlogs.name_records() when the
-- table has no name, title, number or label column. Copied to ezlogs.state.record_names, which
-- each post carries: EZLogs names each row from that column of the row it already got.
CREATE TABLE IF NOT EXISTS ezlogs.record_names (table_oid oid PRIMARY KEY, column_name text NOT NULL);

-- Columns a person told EZLogs to leave out (ezlogs.ignore_columns): a heartbeat such as
-- last_seen_at. Never sent; an update that changed only these is not recorded.
CREATE TABLE IF NOT EXISTS ezlogs.ignored_columns (table_oid oid PRIMARY KEY, columns text[] NOT NULL);

-- One row per writing transaction (1.5.0): its deferred trigger ships at commit, once, however
-- many rows the transaction wrote. Cleared at commit and by the flush job.
-- Tables whose rows' names ezlogs.send_record_names already sent (1.5.4), and how many: a table
-- skipped because it was locked is tried again, and none is sent twice.
CREATE TABLE IF NOT EXISTS ezlogs.names_sent (table_oid oid PRIMARY KEY, row_count int NOT NULL);

-- Since when the EZLogs key can't be read (1.7.0, ezlogs.flush step 0a); empty while it can. Its own
-- table, so the flush job never depends on a column an interrupted upgrade did not add.
CREATE TABLE IF NOT EXISTS ezlogs.key_watch (
  one           boolean     PRIMARY KEY DEFAULT true CHECK (one),
  missing_since timestamptz NOT NULL
);

CREATE UNLOGGED TABLE IF NOT EXISTS ezlogs.tx_marks (
  txid      bigint      PRIMARY KEY DEFAULT txid_current(),
  marked_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

-- The outbox and tx_marks are emptied by DELETE all the time, and a vacuum then truncates their
-- empty tail holding an ACCESS EXCLUSIVE lock (seconds on a large drained outbox). It gives way
-- only to a lock request that waits, and capture never waits (ezlogs.capture_mode, NOWAIT), so
-- every capture in that window would be skipped. vacuum_truncate = false (Postgres 12+) keeps
-- the empty pages for the next rows instead. Only when not set yet, so a re-run takes no lock;
-- busy now (at most 2 s, SHARE UPDATE EXCLUSIVE, which writes never wait for): the next run of
-- reconcile sets it. ezlogs.state is never deleted from (one row), so it has no empty tail.
CREATE OR REPLACE FUNCTION ezlogs.keep_tail() RETURNS void
  LANGUAGE plpgsql
  SET search_path = ezlogs, pg_temp
AS $$
DECLARE
  t    regclass;
  prev text := current_setting('lock_timeout');
BEGIN
  IF current_setting('server_version_num')::int < 120000 THEN
    RETURN;
  END IF;
  FOR t IN SELECT c.oid::regclass FROM pg_class c
            WHERE c.oid IN (to_regclass('ezlogs.outbox'), to_regclass('ezlogs.tx_marks'))
              AND NOT 'vacuum_truncate=false' = ANY(COALESCE(c.reloptions, '{}')) LOOP
    BEGIN
      PERFORM set_config('lock_timeout', '2s', true);
      EXECUTE format('ALTER TABLE %s SET (vacuum_truncate = false)', t);
    EXCEPTION WHEN others THEN
      RAISE NOTICE '[ezlogs] % is busy right now; it is set up on the next run (%)', t, SQLERRM;
    END;
    PERFORM set_config('lock_timeout', prev, true);
  END LOOP;
END;
$$;

-- ezlogs.tx_marks holds one row per writing transaction for a moment (until its commit ships it):
-- unlogged (1.7.0), so it writes no WAL (no backup or replica traffic) and no publication of all
-- tables picks it up. After a crash it starts empty, which loses nothing: the transactions it marked
-- ended with the crash, and the flush job sends what waits in the outbox. Converting it rewrites the
-- (tiny) table under a lock captures never wait for (they skip): at most 100 ms, else next run.
CREATE OR REPLACE FUNCTION ezlogs.unlog_marks() RETURNS void
  LANGUAGE plpgsql
  SET search_path = ezlogs, pg_temp
AS $$
DECLARE
  prev text := current_setting('lock_timeout');
BEGIN
  IF EXISTS (SELECT 1 FROM pg_class WHERE oid = to_regclass('ezlogs.tx_marks') AND relpersistence = 'p') THEN
    BEGIN
      PERFORM set_config('lock_timeout', '100ms', true);
      ALTER TABLE ezlogs.tx_marks SET UNLOGGED;
    EXCEPTION WHEN others THEN
      RAISE NOTICE '[ezlogs] ezlogs.tx_marks is busy right now; it is set up on the next run (%)', SQLERRM;
    END;
    PERFORM set_config('lock_timeout', prev, true);
  END IF;
END;
$$;
SELECT ezlogs.keep_tail();

-- ---------------------------------------------------------------------------------------
-- Constants
-- ---------------------------------------------------------------------------------------

-- ezlogs.version() is defined near the end of this file (1.7.0): applied statement by statement, a
-- capture function made in between is still tagged with the version it was made by.

-- Where data goes. A constant, never a setting: nothing inside the database can point the
-- capture at another host.
CREATE OR REPLACE FUNCTION ezlogs.endpoint() RETURNS text LANGUAGE sql IMMUTABLE SET search_path = ezlogs, pg_temp AS $$
  SELECT 'https://app.ezlogs.io/api/ingest/postgres'
$$;

CREATE OR REPLACE FUNCTION ezlogs.connected() RETURNS boolean LANGUAGE sql STABLE SET search_path = ezlogs, pg_temp AS $$
  SELECT EXISTS (SELECT 1 FROM ezlogs.state WHERE one AND connected_at IS NOT NULL)
$$;

-- ---------------------------------------------------------------------------------------
-- What a trigger knows about the row and the request
-- ---------------------------------------------------------------------------------------

-- Sensitive names never enter the outbox. Same lists as ezlogs-nextjs
-- (sql/postgres/00_install.sql, ezlogs_is_sensitive_key); a test keeps them identical.
CREATE OR REPLACE FUNCTION ezlogs.is_sensitive_key(k text) RETURNS boolean
  LANGUAGE sql IMMUTABLE
  SET search_path = ezlogs, pg_temp
AS $$
  SELECT s ~ '(password|token|secret|api_key|credit_card|ssn|social_security|encrypted|private_key|public_key|signing_key|pem|cipher|nonce|salt|digest|signature|hmac|credential|passwd|passcode|apikey|card_number|cardnumber|cvv|cvc|verification_code|recovery_code|backup_code|one_time_code|login_code|jwt|webhook_url|connection_string|database_url|access_key|auth_key|session_key|license_key|encryption_key|ssh_key|master_key|mnemonic|seed_phrase|auth_code|reset_code|invite_code|magic_link)'
      OR lower(k) ~ '(password|token|secret|api_key|credit_card|ssn|social_security|encrypted|private_key|public_key|signing_key|pem|cipher|nonce|salt|digest|signature|hmac|credential|passwd|passcode|apikey|card_number|cardnumber|cvv|cvc|verification_code|recovery_code|backup_code|one_time_code|login_code|jwt|webhook_url|connection_string|database_url|access_key|auth_key|session_key|license_key|encryption_key|ssh_key|master_key|mnemonic|seed_phrase|auth_code|reset_code|invite_code|magic_link)'
      OR s ~ '(^|[^a-z0-9])(pin|otp|totp|iban|mfa|passphrase|jti|dsn)([^a-z0-9]|$)'
    FROM (SELECT lower(regexp_replace(k, '([a-z0-9])([A-Z])', '\1_\2', 'g')) AS s) AS words
$$;

-- A table of one-time codes and links: by a word of its name ("verification", "email_verifications",
-- "otp_codes", "magic_links"), or a table of codes named for signing in ("login_codes", "sms_codes",
-- "two_factor_codes"). Its code column is a secret whatever it is called: Better Auth's "verification"
-- keeps the emailed code in "value" and a reset, magic-link or one-time token in "identifier". Same rule
-- and word split (acronyms, then camelCase) as ezlogs-nextjs (ezlogs_is_one_time_code_column), the Rails
-- agent and the server (SensitiveFieldRedactor).
CREATE OR REPLACE FUNCTION ezlogs.is_one_time_code_column(tbl text, k text) RETURNS boolean
  LANGUAGE sql IMMUTABLE
  SET search_path = ezlogs, pg_temp
AS $$
  SELECT COALESCE(
           (t && ARRAY['verification', 'verifications', 'otp', 'otps', 'passcode', 'passcodes', 'magic']
             OR (t[cardinality(t)] IN ('code', 'codes')
                 AND t && ARRAY['login', 'signin', 'sign', 'sms', 'auth', 'email', 'phone', 'mfa', 'factor', 'time', 'verify']))
           AND c[cardinality(c)] = ANY (ARRAY['value', 'code', 'identifier']),
           false)
    FROM (SELECT array_remove(regexp_split_to_array(lower(regexp_replace(regexp_replace(COALESCE(tbl, ''),
                   '([A-Z]+)([A-Z][a-z])', '\1_\2', 'g'), '([a-z0-9])([A-Z])', '\1_\2', 'g')), '[^a-z0-9]+'), '') AS t,
                 array_remove(regexp_split_to_array(lower(regexp_replace(regexp_replace(COALESCE(k, ''),
                   '([A-Z]+)([A-Z][a-z])', '\1_\2', 'g'), '([a-z0-9])([A-Z])', '\1_\2', 'g')), '[^a-z0-9]+'), '') AS c) AS words
$$;

-- Bump whenever is_sensitive_key or is_one_time_code_column changes: triggers attached under another version fall back
-- to checking every key and are re-attached by the next reconcile.
CREATE OR REPLACE FUNCTION ezlogs.patterns_version() RETURNS text LANGUAGE sql IMMUTABLE SET search_path = ezlogs, pg_temp AS $$ SELECT 'p4' $$;

CREATE OR REPLACE FUNCTION ezlogs.strip_sensitive(r jsonb) RETURNS jsonb
  LANGUAGE sql IMMUTABLE
  SET search_path = ezlogs, pg_temp
AS $$
  SELECT CASE WHEN r IS NULL THEN NULL ELSE COALESCE(
    (SELECT jsonb_object_agg(key, value) FROM jsonb_each(r) WHERE NOT ezlogs.is_sensitive_key(key)),
    '{}'::jsonb) END
$$;

-- Personal fields (1.6.0): phone numbers, postal addresses, precise locations, birth dates, IP
-- addresses and identity-document numbers. Their values never leave the database; a change to one
-- still does ("changed the phone"). Captured rows keep them in ezlogs.outbox (this database), and
-- ezlogs.row_json masks them as a row is sent. Same rule as the EZLogs server, the Rails agent and
-- ezlogs-nextjs (one shared list of column names; test/run.sh checks it here).
CREATE OR REPLACE FUNCTION ezlogs.personal_words(k text) RETURNS text[]
  LANGUAGE plpgsql IMMUTABLE
  SET search_path = ezlogs, pg_temp
AS $$
BEGIN
  -- plpgsql (not sql): its plans are cached, and a send calls these for every key of every row.
  RETURN array_remove(regexp_split_to_array(
           lower(regexp_replace(regexp_replace(COALESCE(k, ''), '([A-Z]+)([A-Z][a-z])', '\1_\2', 'g'),
                                '([a-z0-9])([A-Z])', '\1_\2', 'g')),
           '[^a-z0-9]+'), '');
END;
$$;

-- A key is personal by its words. Not a key ending in a link, a kind, a count, a time or a state
-- (address_id, phone_confirmed_at, phone_status), nor one naming an email (unless a phone shares it).
-- ezlogs.is_personal_key runs this only for a key holding one of the words' letters (most don't).
CREATE OR REPLACE FUNCTION ezlogs.is_personal_key_words(k text) RETURNS boolean
  LANGUAGE plpgsql IMMUTABLE
  SET search_path = ezlogs, pg_temp
AS $$
DECLARE
  w      text[] := ezlogs.personal_words(k);
  joined text;
  last   text;
  phrase boolean;
BEGIN
  IF cardinality(w) = 0 THEN
    RETURN false;
  END IF;
  joined := array_to_string(w, '_');
  last := w[cardinality(w)];
  phrase := joined ~ ('(^|_)((tax|vat|national|passport|id_card|id|document|personal|fiscal)_(id|number|no|code)'
                      '|drivers?_licen[cs]e|national_insurance|social_insurance|fiscal_code|tax_code'
                      '|(tel|cell|mobile)_(number|no|phone)|cell_phone|house_number|remote_addr|forwarded_for|post_code)(_|$)');
  IF w && ARRAY['email', 'mail'] AND NOT w && ARRAY['phone', 'phones', 'mobile', 'telephone'] THEN
    RETURN false;
  END IF;
  IF phrase AND NOT last = ANY(ARRAY['id', 'ids', 'uuid', 'type', 'kind', 'count', 'at', 'status', 'state', 'verified', 'confirmed']) THEN
    RETURN true;
  END IF;
  IF joined ~ '(^|_)(tax|vat|national|passport|id_card)_(id|number|no)$' THEN
    RETURN true;
  END IF;
  IF last = ANY(ARRAY['id', 'ids', 'uuid', 'type', 'kind', 'count', 'at', 'status', 'state', 'verified', 'confirmed']) THEN
    RETURN false;
  END IF;
  RETURN w && ARRAY['phone', 'phones', 'phonenumber', 'telephone', 'cellphone', 'msisdn', 'fax', 'address', 'addresses',
                    'addr', 'street', 'postcode', 'postal', 'zipcode', 'birth', 'birthday', 'birthdate', 'born', 'dob',
                    'passport', 'ip', 'ips', 'ipv4', 'ipv6', 'latitude', 'longitude', 'lat', 'lng', 'geolocation']
      OR EXISTS (SELECT 1 FROM unnest(w) x WHERE x ~ '^(phone|address|addr|line)[0-9]+$')
      OR phrase
      OR w IN (ARRAY['tel'], ARRAY['mobile'], ARRAY['cell'])
      OR ('zip' = ANY(w) AND (cardinality(w) = 1 OR 'code' = ANY(w)));
END;
$$;

-- Every personal key contains one of these (a necessary condition, never a sufficient one): a send
-- reads every key of every row, and this keeps the word rule to the few that may be personal.
CREATE OR REPLACE FUNCTION ezlogs.is_personal_key(k text) RETURNS boolean
  LANGUAGE plpgsql IMMUTABLE
  SET search_path = ezlogs, pg_temp
AS $$
BEGIN
  RETURN lower(k) ~ ('phone|tel|cell|mobile|msisdn|fax|addr|street|post|zip|birth|born|dob|passport|ip|lat|lng|longitude'
                     '|geolocation|line|tax|vat|national|id[^a-z0-9]*(card|number|no|code)|document|personal|fiscal|licen|insurance'
                     '|house|forwarded')
         AND ezlogs.is_personal_key_words(k);
END;
$$;

-- A table that is a list of phones, addresses or IPs (user_addresses, phone_numbers), not one that
-- only mentions one (phone_calls, address_books): its value columns are personal.
CREATE OR REPLACE FUNCTION ezlogs.is_personal_table(t text) RETURNS boolean
  LANGUAGE plpgsql IMMUTABLE
  SET search_path = ezlogs, pg_temp
AS $$
DECLARE
  w text[];
  n int;
BEGIN
  -- Ends in one of the words (necessary, cheap) before the words are read.
  IF lower(COALESCE(t, '')) !~ '(phones?|address|addresses|ips?|numbers?)[^a-z0-9]*$' THEN
    RETURN false;
  END IF;
  w := ezlogs.personal_words(t);
  n := cardinality(w);
  RETURN n > 0 AND (w[n] = ANY(ARRAY['phone', 'phones', 'telephone', 'telephones', 'address', 'addresses', 'ip', 'ips'])
                    OR (w[n] IN ('number', 'numbers') AND n > 1 AND w[n - 1] IN ('phone', 'telephone', 'mobile')));
END;
$$;

CREATE OR REPLACE FUNCTION ezlogs.is_personal_column(k text, t text) RETURNS boolean
  LANGUAGE plpgsql IMMUTABLE
  SET search_path = ezlogs, pg_temp
AS $$
DECLARE
  w text[];
BEGIN
  IF ezlogs.is_personal_key(k) THEN
    RETURN true;
  END IF;
  IF NOT ezlogs.is_personal_table(t) THEN
    RETURN false;
  END IF;
  w := ezlogs.personal_words(k);
  RETURN cardinality(w) > 0
     AND NOT w[cardinality(w)] = ANY(ARRAY['id', 'ids', 'uuid', 'type', 'kind', 'count', 'at', 'status', 'state', 'verified', 'confirmed'])
     AND NOT w && ARRAY['email', 'mail'];
END;
$$;

-- Null, blank and booleans say nothing about the person ("removed the phone" stays readable).
CREATE OR REPLACE FUNCTION ezlogs.mask_personal_value(v jsonb) RETURNS jsonb
  LANGUAGE plpgsql IMMUTABLE
  SET search_path = ezlogs, pg_temp
AS $$
BEGIN
  IF v IS NULL OR jsonb_typeof(v) IN ('null', 'boolean') OR (jsonb_typeof(v) = 'string' AND btrim(v #>> '{}') = '') THEN
    RETURN v;
  END IF;
  RETURN '"[redacted]"'::jsonb;
END;
$$;

-- A value with every personal key inside it masked, at any depth.
CREATE OR REPLACE FUNCTION ezlogs.mask_personal_nested(j jsonb, depth int DEFAULT 0) RETURNS jsonb
  LANGUAGE plpgsql IMMUTABLE
  SET search_path = ezlogs, pg_temp
AS $$
BEGIN
  IF j IS NULL THEN
    RETURN j;
  ELSIF depth > 8 THEN
    -- Deeper than anything captured keeps (strip_nested stops at 6): hidden whole, never sent unread.
    RETURN CASE WHEN jsonb_typeof(j) IN ('object', 'array') THEN '"[redacted]"'::jsonb ELSE j END;
  ELSIF jsonb_typeof(j) = 'object' THEN
    RETURN COALESCE((SELECT jsonb_object_agg(key, CASE WHEN ezlogs.is_personal_key(key) THEN ezlogs.mask_personal_value(value)
                                                       WHEN jsonb_typeof(value) IN ('object', 'array') THEN ezlogs.mask_personal_nested(value, depth + 1)
                                                       ELSE value END)
                       FROM jsonb_each(j)), '{}'::jsonb);
  ELSIF jsonb_typeof(j) = 'array' THEN
    RETURN COALESCE((SELECT jsonb_agg(CASE WHEN jsonb_typeof(value) IN ('object', 'array') THEN ezlogs.mask_personal_nested(value, depth + 1)
                                           ELSE value END ORDER BY n)
                       FROM jsonb_array_elements(j) WITH ORDINALITY AS a(value, n)), '[]'::jsonb);
  END IF;
  RETURN j;
END;
$$;

-- The columns of a table that are personal, among the given keys (the keys a batch of rows holds):
-- a send checks each table's columns once, not every key of every row.
CREATE OR REPLACE FUNCTION ezlogs.personal_columns(tbl text, keys text[]) RETURNS text[]
  LANGUAGE plpgsql IMMUTABLE
  SET search_path = ezlogs, pg_temp
AS $$
BEGIN
  RETURN COALESCE((SELECT array_agg(k) FROM unnest(keys) k WHERE ezlogs.is_personal_column(k, tbl)), '{}');
END;
$$;

-- A row's two images (either may be null) with personal values masked. An update's personal value
-- that did not change leaves both sides, one that did is masked on each, so two masked sides always
-- mean it changed (the server reads them so). pcols: the row's personal columns
-- (ezlogs.personal_columns); inside json values only key names count (ezlogs.is_personal_key).
-- Only personal columns and json values are touched: every other value is copied as it is.
CREATE OR REPLACE FUNCTION ezlogs.mask_personal_pair(old_j jsonb, new_j jsonb, pcols text[], depth int DEFAULT 0,
                                                     OUT old_out jsonb, OUT new_out jsonb)
  LANGUAGE plpgsql IMMUTABLE
  SET search_path = ezlogs, pg_temp
AS $$
DECLARE
  k    text;
  a    jsonb;
  b    jsonb;
  pair record;
BEGIN
  -- Most rows: no personal column and no json value (read from the text: a '{' after the first
  -- character or any '[' may be one; a string holding one only takes the longer way).
  IF depth = 0 AND COALESCE(cardinality(pcols), 0) = 0
     AND (old_j IS NULL OR (strpos(substr(old_j::text, 2), '{') = 0 AND strpos(old_j::text, '[') = 0))
     AND (new_j IS NULL OR (strpos(substr(new_j::text, 2), '{') = 0 AND strpos(new_j::text, '[') = 0)) THEN
    old_out := old_j;
    new_out := new_j;
    RETURN;
  END IF;
  IF jsonb_typeof(old_j) IS DISTINCT FROM 'object' OR jsonb_typeof(new_j) IS DISTINCT FROM 'object' OR depth > 8 THEN
    -- One image (an insert, a delete), or values that are not both objects.
    old_out := CASE WHEN depth = 0 THEN ezlogs.mask_personal_row(old_j, pcols) ELSE ezlogs.mask_personal_nested(old_j, depth) END;
    new_out := CASE WHEN depth = 0 THEN ezlogs.mask_personal_row(new_j, pcols) ELSE ezlogs.mask_personal_nested(new_j, depth) END;
    RETURN;
  END IF;
  old_out := old_j;
  new_out := new_j;
  FOR k IN SELECT key FROM jsonb_each(old_j) WHERE (depth = 0 AND key = ANY(pcols)) OR (depth > 0 AND ezlogs.is_personal_key(key))
                                                   OR jsonb_typeof(value) IN ('object', 'array')
           UNION
           SELECT key FROM jsonb_each(new_j) WHERE (depth = 0 AND key = ANY(pcols)) OR (depth > 0 AND ezlogs.is_personal_key(key))
                                                   OR jsonb_typeof(value) IN ('object', 'array') LOOP
    a := old_j -> k;
    b := new_j -> k;
    IF (depth = 0 AND k = ANY(pcols)) OR (depth > 0 AND ezlogs.is_personal_key(k)) THEN
      IF old_j ? k AND new_j ? k AND a = b THEN   -- it did not change: out of both sides
        old_out := old_out - k;
        new_out := new_out - k;
      ELSE
        IF old_j ? k THEN old_out := jsonb_set(old_out, ARRAY[k], ezlogs.mask_personal_value(a)); END IF;
        IF new_j ? k THEN new_out := jsonb_set(new_out, ARRAY[k], ezlogs.mask_personal_value(b)); END IF;
      END IF;
    ELSE
      SELECT * INTO pair FROM ezlogs.mask_personal_pair(a, b, NULL, depth + 1);
      IF old_j ? k THEN old_out := jsonb_set(old_out, ARRAY[k], COALESCE(pair.old_out, 'null')); END IF;
      IF new_j ? k THEN new_out := jsonb_set(new_out, ARRAY[k], COALESCE(pair.new_out, 'null')); END IF;
    END IF;
  END LOOP;
END;
$$;

-- One row image (an insert's, a delete's) with its personal values masked.
CREATE OR REPLACE FUNCTION ezlogs.mask_personal_row(j jsonb, pcols text[]) RETURNS jsonb
  LANGUAGE plpgsql IMMUTABLE
  SET search_path = ezlogs, pg_temp
AS $$
DECLARE
  k text;
  v jsonb;
BEGIN
  IF jsonb_typeof(j) IS DISTINCT FROM 'object' THEN
    RETURN j;
  END IF;
  FOR k, v IN SELECT key, value FROM jsonb_each(j) WHERE key = ANY(pcols) OR jsonb_typeof(value) IN ('object', 'array') LOOP
    j := jsonb_set(j, ARRAY[k], CASE WHEN k = ANY(pcols) THEN ezlogs.mask_personal_value(v) ELSE ezlogs.mask_personal_nested(v, 1) END);
  END LOOP;
  RETURN j;
END;
$$;

-- A bulk update's summary: a personal column says it changed, never its value.
CREATE OR REPLACE FUNCTION ezlogs.mask_personal_bulk(bulk jsonb, pcols text[]) RETURNS jsonb
  LANGUAGE plpgsql IMMUTABLE
  SET search_path = ezlogs, pg_temp
AS $$
BEGIN
  IF jsonb_typeof(bulk -> 'columns') IS DISTINCT FROM 'object' THEN
    RETURN bulk;
  END IF;
  RETURN jsonb_set(bulk, '{columns}', COALESCE((
           SELECT jsonb_object_agg(key, CASE WHEN key = ANY(pcols) AND jsonb_typeof(value) NOT IN ('object', 'null')
                                             THEN '{"changed": true}'::jsonb ELSE value END)
             FROM jsonb_each(bulk -> 'columns')), '{}'::jsonb));
END;
$$;

-- A value too big to record: its size instead (never walked, never sent).
CREATE OR REPLACE FUNCTION ezlogs.size_marker(v jsonb) RETURNS jsonb
  LANGUAGE sql IMMUTABLE
  SET search_path = ezlogs, pg_temp
AS $$ SELECT to_jsonb(format('[%s bytes, not recorded]', pg_column_size(v))) $$;   -- 1.7.0: measured, never converted to text

-- The same note from a stored size (pg_column_size), so a large value is never read.
CREATE OR REPLACE FUNCTION ezlogs.size_note(bytes int) RETURNS jsonb
  LANGUAGE sql IMMUTABLE
  SET search_path = ezlogs, pg_temp
AS $$ SELECT to_jsonb(format('[%s bytes, not recorded]', bytes)) $$;

-- More rows than this in one statement are recorded as one bulk row (the server reads it as one
-- bulk step, like Rails' update_all), never one row each.
CREATE OR REPLACE FUNCTION ezlogs.bulk_threshold() RETURNS int LANGUAGE sql IMMUTABLE SET search_path = ezlogs, pg_temp AS $$ SELECT 100 $$;

-- What one transaction records row by row (1.6.3): 10 MB of row data, each row counted as at least
-- 1,000 bytes, so at most 10,000 rows. Past it, changes are only counted (ezlogs.count_overflow)
-- and recorded at commit as one bulk row per table, operation and actor (ezlogs.write_overflow), so
-- one transaction (an import of millions of rows, a loop of single-row writes) can never fill the
-- database before the flush job's size cap sees it.
CREATE OR REPLACE FUNCTION ezlogs.tx_budget() RETURNS bigint LANGUAGE sql IMMUTABLE SET search_path = ezlogs, pg_temp AS $$ SELECT 10000000::bigint $$;

-- Whether capture is paused (see state). begin_capture reads the flag itself since 1.5.3; kept for a
-- begin_capture from an older version that still calls it while an upgrade runs.
CREATE OR REPLACE FUNCTION ezlogs.capture_paused() RETURNS boolean
  LANGUAGE sql STABLE
  SET search_path = ezlogs, pg_temp
AS $$ SELECT EXISTS (SELECT 1 FROM ezlogs.state WHERE one AND capture_paused_at IS NOT NULL) $$;

-- ---------------------------------------------------------------------------------------
-- The capture contract (1.6.3), kept by every capture function:
--   * it never breaks the app's write: everything that can fail (reading the row, the login, the
--     tags, masking) runs in an exception block that WRITES NOTHING. Such a block is a
--     subtransaction, but one that only reads takes no transaction id (set_config(..., true) is
--     not a write). A block that writes would take one per row or statement, and more than 64 in
--     one transaction overflow each session's subtransaction cache and slow every session of the
--     database (SubtransSLRU, worst on read replicas);
--   * the writes (ezlogs.write_capture) run outside any exception block: plain inserts into
--     ezlogs.outbox (no constraint but its own key, filled from its own sequence, and an op CHECK
--     that only ever gets INSERT, UPDATE or DELETE) and ezlogs.tx_marks (ON CONFLICT DO NOTHING on
--     its key, the only constraint), each skipped if the table was removed by hand. Their locks
--     are taken inside the block first (ezlogs.capture_mode), so they never wait. They can only
--     fail where the app's own write fails too: disk full, out of memory.
-- ---------------------------------------------------------------------------------------

-- Whether this capture records ('record'), and whether it is the transaction's first, which must
-- mark the transaction ('mark+record'; 'mark' while capture is paused: the commit still wakes the
-- flush job, which resumes capture). While the outbox is over its size limit (1.7.2) the transaction
-- records, but as if its budget were spent: every change is counted per table, operation and person
-- (ezlogs.count_overflow), one small row each at commit, never its row images. So a person who fills
-- the outbox (a request that writes 10 MB, many times) is still recorded by name meanwhile; capture
-- stops altogether only once the outbox is full (twice its limit). 'skip': paused or never connected (1.5.3: a branch, a preview
-- or a `db reset` that runs this file but never ezlogs.connect() records nothing, so nothing waits
-- in the outbox that nobody ships). Later calls in a transaction read a transaction-local setting,
-- never a table. Writes nothing: callers run it inside their exception block and the mark itself
-- is written by ezlogs.write_capture. The first call takes its tables' locks here, inside that
-- block, with NOWAIT: a table someone holds (a VACUUM FULL, pg_repack, an upgrade) skips the capture
-- at once instead of making the app's write wait (Supabase's roles wait forever by default, until a
-- statement_timeout cancels the write itself), and the inserts after it never wait.
CREATE OR REPLACE FUNCTION ezlogs.capture_mode() RETURNS text
  LANGUAGE plpgsql
  SET search_path = ezlogs, pg_temp
AS $$
DECLARE
  tx     text := txid_current()::text;
  cached text := current_setting('ezlogs.tx', true);
  live   boolean;
  paused boolean;
  counts boolean;
BEGIN
  IF cached LIKE tx || ':%' THEN
    RETURN CASE WHEN cached = tx || ':record' THEN 'record' ELSE 'skip' END;
  END IF;
  -- Once per transaction. A table held by someone else (or removed by hand): this transaction's
  -- changes are skipped, with one warning, never one per row of a large statement.
  BEGIN
    LOCK TABLE ezlogs.state IN ACCESS SHARE MODE NOWAIT;
    SELECT connected_at IS NOT NULL, capture_paused_at IS NOT NULL,
           capture_paused_reason LIKE 'the outbox reached its size limit%'
      INTO live, paused, counts FROM ezlogs.state WHERE one;
    IF live IS TRUE THEN
      LOCK TABLE ezlogs.outbox, ezlogs.tx_marks IN ROW EXCLUSIVE MODE NOWAIT;
    END IF;
  EXCEPTION WHEN others THEN
    RAISE WARNING '[ezlogs] this transaction''s changes are not recorded (the write continues): %', SQLERRM;
    PERFORM set_config('ezlogs.tx', tx || ':busy', true);
    RETURN 'skip';
  END;
  IF live IS NOT TRUE THEN
    PERFORM set_config('ezlogs.tx', tx || ':off', true);
    RETURN 'skip';
  END IF;
  IF counts IS TRUE THEN
    PERFORM set_config('ezlogs.tx_bytes', ezlogs.tx_budget()::text, true);
    PERFORM set_config('ezlogs.counting', tx, true);
    paused := false;
  END IF;
  PERFORM set_config('ezlogs.tx', tx || CASE WHEN paused THEN ':paused' ELSE ':record' END, true);
  RETURN CASE WHEN paused THEN 'mark' ELSE 'mark+record' END;
END;
$$;

-- After a capture failed (its block rolled back, and with it the setting capture_mode keeps): note
-- it, so the commit asks for the tables to be attached again (most often the table changed and its
-- capture function is out of date), and say whether the transaction still needs its mark.
-- Writes nothing, never raises.
CREATE OR REPLACE FUNCTION ezlogs.mode_after_failure() RETURNS text
  LANGUAGE plpgsql
  SET search_path = ezlogs, pg_temp
AS $$
BEGIN
  PERFORM set_config('ezlogs.capture_failed', '1', true);
  RETURN CASE WHEN ezlogs.capture_mode() LIKE 'mark%' THEN 'mark' ELSE 'skip' END;
EXCEPTION WHEN others THEN
  RETURN 'skip';
END;
$$;

-- The budget spent so far is the transaction-local setting ezlogs.tx_bytes (no write), read and
-- added to inline where it is used: a helper with its own search_path costs each capture ~15 µs.

-- Changes past the budget: counted per table and operation in transaction-local settings (no
-- write), with the actor of the first one; a change by another actor (claims or correlation id)
-- makes the count's actor unknown rather than wrong. ezlogs.write_overflow records them at commit.
-- What is counted: rows written, less an update that wrote a row back exactly as it was. (An update
-- of only left-out columns, a heartbeat, is counted: telling it apart means reading the row.)
-- True when the commit's shipping already ran (the app's own deferred triggers write after it):
-- the caller then marks the transaction again, so the commit records these counts too.
DROP FUNCTION IF EXISTS ezlogs.count_overflow(text, text, text, bigint);
CREATE OR REPLACE FUNCTION ezlogs.count_overflow(p_schema text, p_table text, p_op text, n bigint) RETURNS boolean
  LANGUAGE plpgsql
  SET search_path = ezlogs, pg_temp
AS $$
DECLARE
  claims jsonb := ezlogs.request_claims();
  cid    text := ezlogs.request_correlation_id();
  who    text := COALESCE(claims::text, '') || '|' || COALESCE(cid, '');
  k      text := md5(p_schema || '.' || p_table || '|' || p_op);
  cur    text := NULLIF(current_setting('ezlogs.over_' || k, true), '');
  remark boolean := false;
BEGIN
  IF n <= 0 THEN
    RETURN false;
  END IF;
  IF cur IS NULL THEN
    remark := current_setting('ezlogs.shipped_tx', true) = txid_current()::text;
    PERFORM set_config('ezlogs.over',
      (COALESCE(NULLIF(current_setting('ezlogs.over', true), ''), '[]')::jsonb
       || jsonb_build_array(jsonb_build_object('k', k, 'schema', p_schema, 'table', p_table, 'op', p_op,
                                               'claims', claims, 'cid', cid)))::text, true);
    PERFORM set_config('ezlogs.overwho_' || k, who, true);
  ELSIF current_setting('ezlogs.overwho_' || k, true) IS DISTINCT FROM who THEN
    PERFORM set_config('ezlogs.overwho_' || k, '?', true);
  END IF;
  PERFORM set_config('ezlogs.over_' || k, (COALESCE(cur::bigint, 0) + n)::text, true);
  RETURN remark;
END;
$$;

-- At commit (ezlogs.ship_at_commit): the counted changes, one bulk row each, the shape a statement
-- over ezlogs.bulk_threshold() rows has (row_count, and bulk without columns: a count only).
CREATE OR REPLACE FUNCTION ezlogs.write_overflow() RETURNS void
  LANGUAGE plpgsql
  SET search_path = ezlogs, pg_temp
AS $$
DECLARE
  e     jsonb;
  mixed boolean;
BEGIN
  FOR e IN SELECT value FROM jsonb_array_elements(COALESCE(NULLIF(current_setting('ezlogs.over', true), ''), '[]')::jsonb) LOOP
    mixed := current_setting('ezlogs.overwho_' || (e->>'k'), true) = '?';
    INSERT INTO ezlogs.outbox (schema_name, table_name, op, row_count, bulk, claims, correlation_id)
    VALUES (e->>'schema', e->>'table', e->>'op', NULLIF(current_setting('ezlogs.over_' || (e->>'k'), true), '')::bigint,
            '{}'::jsonb, CASE WHEN NOT mixed THEN NULLIF(e->'claims', 'null'::jsonb) END, CASE WHEN NOT mixed THEN e->>'cid' END);
    PERFORM set_config('ezlogs.over_' || (e->>'k'), '', true);
  END LOOP;
  PERFORM set_config('ezlogs.over', '', true);
END;
$$;

-- The only writes a capture makes, outside any exception block (see the contract above): the
-- transaction's mark when mode asks for it, then its rows (olds, news and rids, one element per
-- row) or one bulk row (row_count, bulk). No exception block here, on purpose.
CREATE OR REPLACE FUNCTION ezlogs.write_capture(mode text, p_schema text, p_table text, p_op text,
                                                olds jsonb[], news jsonb[], rids text[], p_claims jsonb, p_cid text,
                                                p_count bigint DEFAULT NULL, p_bulk jsonb DEFAULT NULL)
  RETURNS void
  LANGUAGE plpgsql
  SET search_path = ezlogs, pg_temp
AS $$
BEGIN
  IF mode IS NULL OR mode = 'skip' THEN
    RETURN;
  END IF;
  IF mode LIKE 'mark%' AND to_regclass('ezlogs.tx_marks') IS NOT NULL THEN
    INSERT INTO ezlogs.tx_marks (txid) VALUES (txid_current()) ON CONFLICT DO NOTHING;
  END IF;
  IF mode NOT LIKE '%record' OR to_regclass('ezlogs.outbox') IS NULL THEN
    RETURN;
  END IF;
  IF p_bulk IS NOT NULL THEN
    INSERT INTO ezlogs.outbox (schema_name, table_name, op, row_count, bulk, claims, correlation_id)
    VALUES (p_schema, p_table, p_op, p_count, p_bulk, p_claims, p_cid);
  ELSIF rids IS NOT NULL THEN
    INSERT INTO ezlogs.outbox (schema_name, table_name, op, old_row, new_row, resource_id, claims, correlation_id)
    SELECT p_schema, p_table, p_op, u.o, u.n, u.r, p_claims, p_cid FROM unnest(olds, news, rids) AS u(o, n, r);
  END IF;
END;
$$;

-- 1.5.0 to 1.6.2's way to start a capture (it writes the mark itself): kept only for a capture
-- function made by 1.6.2 that runs until the flush job replaces its body (seconds after an upgrade).
CREATE OR REPLACE FUNCTION ezlogs.begin_capture() RETURNS boolean
  LANGUAGE plpgsql
  SET search_path = ezlogs, pg_temp
AS $$
DECLARE
  tx     text := txid_current()::text;
  cached text := current_setting('ezlogs.tx', true);
  live   boolean;
  paused boolean;
BEGIN
  IF cached LIKE tx || ':%' THEN
    RETURN cached = tx || ':record';
  END IF;
  SELECT connected_at IS NOT NULL, capture_paused_at IS NOT NULL INTO live, paused FROM ezlogs.state WHERE one;
  IF live IS NOT TRUE THEN
    PERFORM set_config('ezlogs.tx', tx || ':off', true);
    RETURN false;
  END IF;
  INSERT INTO ezlogs.tx_marks (txid) VALUES (tx::bigint) ON CONFLICT DO NOTHING;
  PERFORM set_config('ezlogs.tx', tx || CASE WHEN paused THEN ':paused' ELSE ':record' END, true);
  RETURN NOT paused;
END;
$$;

-- Inside a nested value (json, composite, array): drop sensitive keys at every level (a
-- `settings` column holding {"stripe_secret_key": ...}). Depth-limited; values over 16 KB are
-- replaced by their size without being walked (a big json document must not slow the write).
CREATE OR REPLACE FUNCTION ezlogs.strip_nested(j jsonb, depth int DEFAULT 0) RETURNS jsonb
  LANGUAGE plpgsql IMMUTABLE
  SET search_path = ezlogs, pg_temp
AS $$
BEGIN
  IF j IS NULL THEN
    RETURN NULL;
  ELSIF pg_column_size(j) > 16384 AND depth > 0 THEN
    RETURN ezlogs.size_marker(j);
  ELSIF jsonb_typeof(j) = 'object' THEN
    IF depth >= 6 THEN RETURN '"[nested too deep]"'::jsonb; END IF;
    RETURN COALESCE((SELECT jsonb_object_agg(key, ezlogs.strip_nested(value, depth + 1))
                       FROM jsonb_each(j) WHERE NOT ezlogs.is_sensitive_key(key)), '{}'::jsonb);
  ELSIF jsonb_typeof(j) = 'array' THEN
    IF depth >= 6 THEN RETURN '"[nested too deep]"'::jsonb; END IF;
    RETURN COALESCE((SELECT jsonb_agg(ezlogs.strip_nested(value, depth + 1)) FROM jsonb_array_elements(j)),
                    '[]'::jsonb);
  END IF;
  RETURN j;
END;
$$;

-- Every row must fit in one post (see send_batch), and an image in a text column must not
-- fill the disk. A row image over 16 KB keeps its small values and replaces bigger ones with
-- their size: first values over 1 KB, then, if still over 24 KB, values over 128 bytes.
CREATE OR REPLACE FUNCTION ezlogs.cap_values(r jsonb, max_bytes int) RETURNS jsonb
  LANGUAGE sql IMMUTABLE
  SET search_path = ezlogs, pg_temp
AS $$
  SELECT jsonb_object_agg(key, CASE WHEN pg_column_size(value) > max_bytes THEN ezlogs.size_marker(value)
                                    ELSE value END)
    FROM jsonb_each(r)
$$;

CREATE OR REPLACE FUNCTION ezlogs.cap_size(r jsonb) RETURNS jsonb
  LANGUAGE plpgsql IMMUTABLE
  SET search_path = ezlogs, pg_temp
AS $$
BEGIN
  IF r IS NULL OR pg_column_size(r) <= 16384 THEN
    RETURN r;
  END IF;
  r := ezlogs.cap_values(r, 1024);
  IF octet_length(r::text) > 24576 THEN
    r := ezlogs.cap_values(r, 128);
  END IF;
  RETURN r;
END;
$$;

-- A row trigger's update (1.7.0): a large value recorded as its size on both sides with the same
-- size, but changed, says so on the new side, so the change is neither dropped nor shown as nothing.
-- Only top-level values recorded as their size are compared (old_raw, new_raw: the row as read).
CREATE OR REPLACE FUNCTION ezlogs.mark_large_changes(old_j jsonb, new_j jsonb, old_raw jsonb, new_raw jsonb) RETURNS jsonb
  LANGUAGE sql IMMUTABLE
  SET search_path = ezlogs, pg_temp
AS $$
  SELECT CASE WHEN new_j IS NULL OR old_j IS NULL THEN new_j
              ELSE COALESCE(new_j || (SELECT jsonb_object_agg(e.key, to_jsonb(replace(e.value #>> '{}', ' bytes, not recorded]',
                                                                                       ' bytes, changed, not recorded]')))
                                        FROM jsonb_each(new_j) e
                                       WHERE jsonb_typeof(e.value) = 'string' AND e.value #>> '{}' ~ '^\[[0-9]+ bytes, not recorded\]$'
                                         AND old_j -> e.key = e.value
                                         AND (old_raw -> e.key) IS DISTINCT FROM (new_raw -> e.key)), new_j) END
$$;

-- Who made this write, from what Supabase verified (PostgREST sets request.jwt.claims per request
-- after checking the JWT; Storage, which writes under its own service-role claims, keeps the caller's
-- token in request.headers after checking it, 1.7.1): role, user id, email, name, the
-- OAuth client (an AI connected through Supabase's OAuth server), the issuer, anonymous or not. Auth's own
-- writes (sign-up, sign-in) carry none. A write with neither, made by a pg_cron job (its sessions are
-- named 'pg_cron'), says so: {"scheduler": "pg_cron"} (1.5.2). Parsed once per transaction.
CREATE OR REPLACE FUNCTION ezlogs.request_claims() RETURNS jsonb
  LANGUAGE plpgsql VOLATILE
  SET search_path = ezlogs, pg_temp
AS $$
DECLARE
  raw    text := current_setting('request.jwt.claims', true);
  aid    text := NULLIF(current_setting('ezlogs.actor_id', true), '');
  app    text := current_setting('application_name', true);
  path   text := current_setting('request.path', true);
  src    text := COALESCE(raw, '') || '|' || COALESCE(aid, '') || '|' || COALESCE(app, '')
                 || '|' || COALESCE(current_setting('storage.operation', true), '') || '|' || COALESCE(path, '');
  c      jsonb;
  tok    text;
  bearer jsonb;
  result jsonb;
BEGIN
  -- Same claims as the last row of this session: reuse the parsed result (no json parse per
  -- row). Keyed on the raw values, so a change of user within one transaction is seen.
  IF current_setting('ezlogs.claims_src', true) = src THEN
    RETURN NULLIF(current_setting('ezlogs.claims', true), '')::jsonb;   -- our own JSON
  END IF;
  BEGIN
    c := NULLIF(raw, '')::jsonb;
    -- Storage (its own login, supabase_storage_admin, which no app user can take) writes a file under
    -- service-role claims; whose request it was is the bearer token Storage verified before writing.
    -- Its claims are read the same way as PostgREST's. A server's own service key reads as before.
    IF c->>'role' = 'service_role' AND session_user = 'supabase_storage_admin'
       AND current_setting('storage.operation', true) <> '' THEN
      tok := substring(current_setting('request.headers', true)
                       from '"authorization"\s*:\s*"[Bb]earer [A-Za-z0-9_-]+\.([A-Za-z0-9_-]+)\.');
      IF tok IS NOT NULL THEN
        tok := translate(tok, '-_', '+/');
        tok := tok || repeat('=', (4 - length(tok) % 4) % 4);
        bearer := convert_from(decode(tok, 'base64'), 'UTF8')::jsonb;
        IF jsonb_typeof(bearer) = 'object' AND bearer->>'role' IN ('authenticated', 'anon') THEN
          c := bearer;
        END IF;
      END IF;
    END IF;
  EXCEPTION WHEN others THEN
    c := NULLIF(c, 'null'::jsonb);
  END;
  IF jsonb_typeof(c) IS DISTINCT FROM 'object' THEN
    c := NULL;
  END IF;
  IF aid IS NOT NULL OR c IS NOT NULL THEN
    result := NULLIF(jsonb_strip_nulls(jsonb_build_object(
      'actor_id',     left(aid, 200),
      'role',         left(c->>'role', 50),
      'sub',          left(c->>'sub', 100),
      'email',        left(c->>'email', 200),
      'name',         left(COALESCE(c->'user_metadata'->>'full_name', c->'user_metadata'->>'name'), 200),
      'client_id',    left(c->>'client_id', 200),
      -- The login's session (auth.sessions id): names the person behind a browser report even when
      -- auth.sessions can't be read or the session began before the install (1.5.0).
      'session_id',   CASE WHEN c->>'session_id' ~ '^[0-9a-f-]{36}$' THEN c->>'session_id' END,
      -- The project's own auth address, from a token it signed: which Supabase project this is.
      'iss',          left(c->>'iss', 200),
      'is_anonymous', CASE WHEN jsonb_typeof(c->'is_anonymous') = 'boolean' THEN c->'is_anonymous' END,
      -- The database function the app called through PostgREST (`supabase.rpc('borrow_tool')`, path
      -- "/rpc/borrow_tool"): its name only, never its arguments (they travel in the body) (1.7.1).
      'rpc',          substring(path from '^/rpc/([A-Za-z_][A-Za-z0-9_]{0,62})$')
    )), '{}'::jsonb);
  ELSIF app = 'pg_cron' THEN
    result := jsonb_build_object('scheduler', 'pg_cron');
  END IF;
  PERFORM set_config('ezlogs.claims', COALESCE(result::text, ''), true);
  PERFORM set_config('ezlogs.claims_src', src, true);
  RETURN result;
END;
$$;

-- The correlation id of this request: our server agent's setting, or the x-correlation-id
-- header the EZLogs browser module or server agent adds. Only our own id format counts.
-- (A browser can tag its own requests with any such id; the actor still comes from its JWT.)
CREATE OR REPLACE FUNCTION ezlogs.request_correlation_id() RETURNS text
  LANGUAGE plpgsql STABLE
  SET search_path = ezlogs, pg_temp
AS $$
DECLARE
  cid  text := NULLIF(current_setting('ezlogs.correlation_id', true), '');
  raw  text;
BEGIN
  IF cid IS NULL THEN
    raw := NULLIF(current_setting('request.headers', true), '');
    IF raw IS NULL THEN
      RETURN NULL;
    END IF;
    -- No json parse (and no subtransaction) per row: pull the header with a pattern.
    cid := substring(raw from '"x-(?:ezlogs-)?correlation-id"\s*:\s*"(ezl_[0-9]{1,16}_[0-9a-f]{8})"');
  END IF;
  IF cid ~ '^ezl_[0-9]{1,16}_[0-9a-f]{8}$' THEN
    RETURN cid;
  END IF;
  RETURN NULL;
END;
$$;

-- A row trigger's change as it is stored (1.6.3: what ezlogs.enqueue did before it wrote): every
-- outbox row fits in one post, so after cap_size a change whose before and after images still
-- exceed 40 KB keeps only a note (a 250-column row can). Its size (at least 1,000 bytes) is spent
-- from the transaction's budget. Writes nothing.
DROP FUNCTION IF EXISTS ezlogs.enqueue(text, text, text, jsonb, jsonb, text);
CREATE OR REPLACE FUNCTION ezlogs.prepare_row(INOUT old_j jsonb, INOUT new_j jsonb)
  LANGUAGE plpgsql
  SET search_path = ezlogs, pg_temp
AS $$
BEGIN
  old_j := ezlogs.cap_size(old_j);
  new_j := ezlogs.cap_size(new_j);
  IF octet_length(COALESCE(old_j::text, '')) + octet_length(COALESCE(new_j::text, '')) > 40960 THEN
    old_j := CASE WHEN old_j IS NOT NULL THEN jsonb_build_object('note', 'row too large to record') END;
    new_j := CASE WHEN new_j IS NOT NULL THEN jsonb_build_object('note', 'row too large to record') END;
  END IF;
  PERFORM set_config('ezlogs.tx_bytes', (COALESCE(NULLIF(current_setting('ezlogs.tx_bytes', true), '')::bigint, 0)
                     + greatest(1000, COALESCE(pg_column_size(old_j), 0) + COALESCE(pg_column_size(new_j), 0)))::text, true);
END;
$$;

-- Where a row trigger starts (inside its exception block, writing nothing): capture_mode, and past
-- the transaction's budget the change is counted (ezlogs.count_overflow), never read, and the
-- answer drops 'record' ('mark' when the transaction must be marked again). unchanged: an update
-- that wrote the row back exactly as it was (OLD *= NEW), which is not counted.
DROP FUNCTION IF EXISTS ezlogs.row_mode(text, text, text);
CREATE OR REPLACE FUNCTION ezlogs.row_mode(p_schema text, p_table text, p_op text, unchanged boolean) RETURNS text
  LANGUAGE plpgsql
  SET search_path = ezlogs, pg_temp
AS $$
DECLARE
  m text := ezlogs.capture_mode();
BEGIN
  -- While the outbox is over its limit (ezlogs.capture_mode) Auth's and Storage's rows stay whole: they
  -- name their person from the row itself (a sign-up, a session, a file's owner), never from claims, and
  -- Auth limits how fast they come. capture_mode set the spent bytes to one budget, so they have one budget
  -- of their own (up to two in all); past it they are counted like any other (a bulk delete of files).
  IF m LIKE '%record' AND COALESCE(NULLIF(current_setting('ezlogs.tx_bytes', true), '')::bigint, 0) >= ezlogs.tx_budget()
     AND NOT (p_schema IN ('auth', 'storage') AND COALESCE(current_setting('ezlogs.counting', true), '') = txid_current()::text
              AND COALESCE(NULLIF(current_setting('ezlogs.tx_bytes', true), '')::bigint, 0) < 2 * ezlogs.tx_budget()) THEN
    IF ezlogs.count_overflow(p_schema, p_table, p_op, CASE WHEN unchanged THEN 0 ELSE 1 END) OR m LIKE 'mark%' THEN
      RETURN 'mark';
    END IF;
    RETURN 'skip';
  END IF;
  RETURN m;
END;
$$;

-- ---------------------------------------------------------------------------------------
-- Triggers
-- ---------------------------------------------------------------------------------------

-- App tables in `public`. Arguments (set by ezlogs.attach): primary key column, sensitive
-- column names, all column names in jsonb key order, patterns version, table name, json
-- column names.
CREATE OR REPLACE FUNCTION ezlogs.capture_row() RETURNS trigger
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = ezlogs, pg_temp
AS $$
DECLARE
  pk       text := COALESCE(NULLIF(TG_ARGV[0], ''), 'id');
  tbl      text := COALESCE(NULLIF(TG_ARGV[4], ''), TG_TABLE_NAME);
  mode     text;
  ready    boolean := false;
  old_raw  jsonb;
  new_raw  jsonb;
  old_json jsonb;
  new_json jsonb;
  rid      text;
  claims   jsonb;
  cid      text;
  col      text;
BEGIN
  -- The capture contract (see ezlogs.write_capture): this block writes nothing.
  BEGIN
    mode := ezlogs.row_mode(TG_TABLE_SCHEMA, tbl, TG_OP, TG_OP = 'UPDATE' AND OLD *= NEW);
    IF mode LIKE '%record' THEN
      IF TG_OP <> 'INSERT' THEN old_raw := to_jsonb(OLD); END IF;
      IF TG_OP <> 'DELETE' THEN new_raw := to_jsonb(NEW); END IF;

      -- Fast path: drop the precomputed sensitive columns. If the columns changed since the
      -- trigger was attached, check every key by name instead.
      IF TG_NARGS >= 6
         AND TG_ARGV[3] = ezlogs.patterns_version()
         AND ARRAY(SELECT jsonb_object_keys(COALESCE(new_raw, old_raw))) = TG_ARGV[2]::text[] THEN
        old_json := old_raw - TG_ARGV[1]::text[];
        new_json := new_raw - TG_ARGV[1]::text[];
        FOREACH col IN ARRAY TG_ARGV[5]::text[] LOOP
          IF old_json ? col THEN old_json := jsonb_set(old_json, ARRAY[col], COALESCE(ezlogs.strip_nested(old_json->col, 1), 'null')); END IF;
          IF new_json ? col THEN new_json := jsonb_set(new_json, ARRAY[col], COALESCE(ezlogs.strip_nested(new_json->col, 1), 'null')); END IF;
        END LOOP;
      ELSE
        old_json := ezlogs.strip_nested(old_raw);
        new_json := ezlogs.strip_nested(new_raw);
        IF TG_NARGS >= 2 THEN   -- left-out columns too (secret-named ones are already gone)
          old_json := old_json - TG_ARGV[1]::text[];
          new_json := new_json - TG_ARGV[1]::text[];
        END IF;
        -- And the code column of a table of one-time codes (a trigger attached before the rule knew it).
        old_json := old_json - ARRAY(SELECT k FROM jsonb_object_keys(COALESCE(new_raw, old_raw)) AS k
                                      WHERE ezlogs.is_one_time_code_column(tbl, k) OR ezlogs.is_one_time_code_column(TG_TABLE_NAME, k));
        new_json := new_json - ARRAY(SELECT k FROM jsonb_object_keys(COALESCE(new_raw, old_raw)) AS k
                                      WHERE ezlogs.is_one_time_code_column(tbl, k) OR ezlogs.is_one_time_code_column(TG_TABLE_NAME, k));
      END IF;

      IF TG_OP = 'UPDATE' THEN
        new_json := ezlogs.mark_large_changes(old_json, new_json, old_raw, new_raw);
      END IF;
      IF NOT (TG_OP = 'UPDATE' AND old_json = new_json) THEN
        rid := left(COALESCE(new_json->>pk, old_json->>pk), 200);
        SELECT * INTO old_json, new_json FROM ezlogs.prepare_row(old_json, new_json);
        IF TG_OP = 'UPDATE' THEN
          new_json := ezlogs.mark_large_changes(old_json, new_json, old_raw, new_raw);
        END IF;
        claims := ezlogs.request_claims();
        cid := ezlogs.request_correlation_id();
        ready := true;
      END IF;
    END IF;
  EXCEPTION WHEN others THEN
    -- Never break the app's write. Losing one change is recoverable; a failed save is not.
    RAISE WARNING '[ezlogs] capture on %.% failed (write continues): %', TG_TABLE_SCHEMA, TG_TABLE_NAME, SQLERRM;
    mode := NULL;   -- the block's settings rolled back with it: the next capture marks the transaction
    ready := false;
  END;
  PERFORM ezlogs.write_capture(mode, TG_TABLE_SCHEMA, tbl, TG_OP, ARRAY[old_json], ARRAY[new_json], CASE WHEN ready THEN ARRAY[rid] END,
                               claims, cid);
  RETURN NULL;
END;
$$;

-- 1.5.0: app tables with a one-column primary key are captured once per statement, not per row
-- (three triggers: Postgres allows a transition table only on a single-event trigger), each by a
-- function made for that table at attach (ezlogs.capture_source): one read-only exception block
-- and one INSERT outside it (the capture contract), whatever the row count. Its select list leaves
-- sensitive and ignored columns out and replaces bytea, vector, tsvector and any value over 8 KB by
-- its stored size, never reading it.

-- A captured row as it is stored: sensitive keys dropped inside json columns, oversized values
-- replaced by their size, and a row that still would not fit in a post replaced by a note.
CREATE OR REPLACE FUNCTION ezlogs.finish_row(j jsonb, jcols text[]) RETURNS jsonb
  LANGUAGE plpgsql IMMUTABLE
  SET search_path = ezlogs, pg_temp
AS $$
DECLARE
  col text;
BEGIN
  IF j IS NULL THEN
    RETURN NULL;
  END IF;
  FOREACH col IN ARRAY COALESCE(jcols, '{}') LOOP
    IF j ? col THEN
      j := jsonb_set(j, ARRAY[col], COALESCE(ezlogs.strip_nested(j->col, 1), 'null'));
    END IF;
  END LOOP;
  IF pg_column_size(j) <= 8192 THEN
    RETURN j;   -- small: nothing to cut (the common case, measured without serialising)
  END IF;
  j := ezlogs.cap_size(j);
  IF octet_length(j::text) > 40960 THEN
    RETURN jsonb_build_object('note', 'row too large to record');
  END IF;
  RETURN j;
END;
$$;

-- An update's two images reduced to what changed, plus the columns it always keeps (its key and
-- name columns); nothing (NULLs) when nothing changed.
CREATE OR REPLACE FUNCTION ezlogs.diff_rows(old_j jsonb, new_j jsonb, keep text[], OUT old_out jsonb, OUT new_out jsonb)
  LANGUAGE plpgsql IMMUTABLE
  SET search_path = ezlogs, pg_temp
AS $$
DECLARE
  keys text[];
BEGIN
  SELECT array_agg(e.key) INTO keys FROM jsonb_each(new_j) e WHERE (old_j -> e.key) IS DISTINCT FROM e.value;
  IF keys IS NULL THEN
    RETURN;
  END IF;
  SELECT jsonb_object_agg(k, old_j -> k) FILTER (WHERE old_j ? k),
         jsonb_object_agg(k, new_j -> k) FILTER (WHERE new_j ? k)
    INTO old_out, new_out
    FROM (SELECT DISTINCT unnest(keys || COALESCE(keep, '{}')) AS k) u;
END;
$$;

-- An update over this many rows is recorded with its row count only: summarising every column of
-- every row would add seconds to a very large statement (and to the app's statement timeout).
CREATE OR REPLACE FUNCTION ezlogs.bulk_summary_max() RETURNS int LANGUAGE sql IMMUTABLE SET search_path = ezlogs, pg_temp AS $$ SELECT 10000 $$;

-- The equality of a primary key, schema-qualified (citext's and pgvector's live outside pg_catalog,
-- and capture runs with search_path = ezlogs): the one its index's operator class defines (btree
-- strategy 3), which is exactly what makes the key unique, so pairing an update's old and new rows
-- by it pairs each row with itself. 1.7.2: it was looked up by the key's type, which missed an enum
-- key (its "=" is declared on anyenum) and could pick any other "=" declared on that type. NULL
-- when the class has none (the table is then captured row by row).
DROP FUNCTION IF EXISTS ezlogs.eq_op(oid);
CREATE OR REPLACE FUNCTION ezlogs.key_eq_op(opclass oid) RETURNS text
  LANGUAGE sql STABLE
  SET search_path = ezlogs, pg_temp
AS $$
  SELECT format('OPERATOR(%I.%s)', n.nspname, o.oprname)
    FROM pg_opclass c
    JOIN pg_amop a ON a.amopfamily = c.opcfamily AND a.amopmethod = c.opcmethod AND a.amopstrategy = 3
                  AND a.amoplefttype = c.opcintype AND a.amoprighttype = c.opcintype
    JOIN pg_operator o ON o.oid = a.amopopr
    JOIN pg_namespace n ON n.oid = o.oprnamespace
   WHERE c.oid = opclass AND c.opcmethod = (SELECT oid FROM pg_am WHERE amname = 'btree')
$$;

-- Whether a column is unchanged between an update's old (o) and new (n) row, never converted to text
-- (1.7.0: a 1 MB json value was converted on both sides, which could push the app's update past its
-- statement timeout). A value the update did not touch keeps its stored form: on Postgres 17 the same
-- TOAST value on both sides (pg_column_toast_chunk_id), before 17 the same stored size for a large one;
-- either way it is never read. Otherwise the stored binary images are compared (record_image_eq, the
-- comparison REFRESH MATERIALIZED VIEW CONCURRENTLY uses): exact for every type (a type's own "=" can
-- call different values equal: box by area, interval '1 day' and '24 hours', citext by case).
CREATE OR REPLACE FUNCTION ezlogs.unchanged_expr(col text, typlen int) RETURNS text
  LANGUAGE sql STABLE
  SET search_path = ezlogs, pg_temp
AS $$
  SELECT CASE
    WHEN typlen <> -1 THEN format('record_image_eq(ROW(n.%1$I), ROW(o.%1$I))', col)
    WHEN current_setting('server_version_num')::int >= 170000
      THEN format('(CASE WHEN pg_column_toast_chunk_id(n.%1$I) = pg_column_toast_chunk_id(o.%1$I) '
                  'AND pg_column_size(n.%1$I) = pg_column_size(o.%1$I) THEN true '
                  'ELSE record_image_eq(ROW(n.%1$I), ROW(o.%1$I)) END)', col)
    ELSE format('(CASE WHEN (pg_column_size(n.%1$I) > 8192 OR pg_column_size(o.%1$I) > 8192) '
                'AND pg_column_size(n.%1$I) = pg_column_size(o.%1$I) THEN true '
                'ELSE record_image_eq(ROW(n.%1$I), ROW(o.%1$I)) END)', col)
  END
$$;

-- Whether a column differs between an update's old (o) and new (n) row (ezlogs.unchanged_expr).
CREATE OR REPLACE FUNCTION ezlogs.changed_expr(col text, typ oid) RETURNS text
  LANGUAGE sql STABLE
  SET search_path = ezlogs, pg_temp
AS $$
  SELECT format('(NOT %s)', ezlogs.unchanged_expr(col, (SELECT typlen FROM pg_type WHERE oid = typ)))
$$;

-- One column of an update's image on one side (me: n or o; the other side is the other), for an
-- update of at most bulk_threshold() rows. A large value (over 8 KB stored on either side) or a binary
-- one is recorded as its stored size: the same note on both sides when it did not change
-- (ezlogs.unchanged_expr), so a value the statement only sent again never reads as changed; a change
-- whose two sizes are equal says so. NULL by its size (a composite of NULLs is not NULL here).
CREATE OR REPLACE FUNCTION ezlogs.upd_col(col text, is_pk boolean, typname text, typlen int, me text) RETURNS text
  LANGUAGE sql STABLE
  SET search_path = ezlogs, pg_temp
AS $$
  SELECT CASE
    WHEN is_pk OR typlen <> -1 THEN format('%1$s.%2$I AS %2$I', me, col)
    ELSE format('CASE WHEN pg_column_size(%1$s.%2$I) IS NULL THEN NULL '
                'WHEN %3$s THEN CASE WHEN %5$s THEN ezlogs.size_note(pg_column_size(o.%2$I)) '
                '%4$s'
                'ELSE ezlogs.size_note(pg_column_size(%1$s.%2$I)) END '
                'ELSE to_jsonb(%1$s.%2$I) END AS %2$I',
                me, col,
                CASE WHEN typname IN ('bytea', 'vector', 'halfvec', 'sparsevec', 'tsvector', 'tsquery') THEN 'true'
                     ELSE format('pg_column_size(n.%1$I) > 8192 OR pg_column_size(o.%1$I) > 8192', col) END,
                CASE WHEN me = 'n'
                     THEN format('WHEN pg_column_size(n.%1$I) IS NOT DISTINCT FROM pg_column_size(o.%1$I) '
                                 'THEN to_jsonb(format(''[%%s bytes, changed, not recorded]'', pg_column_size(n.%1$I))) ', col)
                     ELSE '' END,
                ezlogs.unchanged_expr(col, typlen))
  END
$$;

-- The expression naming a row (resource_id, and a bulk row's sample ids) in a capture function: the
-- column col of the row alias, at most 200 characters. A json, composite or array column (nested) with its
-- secret-named keys dropped first, as the row trigger drops them (ezlogs.capture_row); for a table
-- without a one-column key (json_text) as json text, as its row trigger reads it (a timestamp reads
-- the same on insert and update); a one-column key as text, as before 1.7.3.
CREATE OR REPLACE FUNCTION ezlogs.row_name_expr(alias text, col text, nested boolean, json_text boolean) RETURNS text
  LANGUAGE sql IMMUTABLE
  SET search_path = ezlogs, pg_temp
AS $$
  SELECT CASE WHEN col IS NULL THEN 'NULL::text'   -- a table with nothing that names its rows
              WHEN nested THEN format('left(ezlogs.strip_nested(to_jsonb(%I.%I), 1) #>> ''{}'', 200)', alias, col)
              WHEN json_text THEN format('left(to_jsonb(%I.%I) #>> ''{}'', 200)', alias, col)
              ELSE format('left(%I.%I::text, 200)', alias, col) END
$$;

-- The body of one table's capture function for one operation (ezlogs.attach creates it as
-- ezlogs.cap_<table oid>_<ins|upd|del>_<suffix>). Static SQL, so Postgres plans it once per
-- connection, not once per statement. Every name and value is quoted here. Variables are always
-- written fn.<name> and columns win any other clash (#variable_conflict use_column), so a column
-- named like a variable (summary, claims, new, found) can't break it. pk_eq: the key type's
-- equality operator (ezlogs.key_eq_op). pk NULL (1.7.3): a table without a one-column key, its
-- inserts and deletes only (its updates stay row by row, ezlogs.attach); rid_col then names its
-- rows (resource_id) as its row trigger does (ezlogs.capture_row: a column named id, as json text).
DROP FUNCTION IF EXISTS ezlogs.capture_source(text, text, text, text, text, text[], text[], text);
DROP FUNCTION IF EXISTS ezlogs.capture_source(text, text, text, text, text, text[], text[], text, text);
CREATE OR REPLACE FUNCTION ezlogs.capture_source(op text, tbl text, pk text, pk_eq text, sel text, jcols text[], keep text[],
                                                 summary text, sel_old text DEFAULT NULL, rid_col text DEFAULT NULL)
  RETURNS text
  LANGUAGE plpgsql IMMUTABLE
  SET search_path = ezlogs, pg_temp
AS $$
DECLARE
  tr      text := CASE op WHEN 'DELETE' THEN 'o' ELSE 'n' END;   -- the transition table read
  rc      text := COALESCE(pk, rid_col);
  samples text := CASE WHEN rc IS NULL THEN 'NULL::jsonb'
                       ELSE format('(SELECT jsonb_agg(x) FROM (SELECT %s AS x FROM %s t LIMIT 5) s)',
                                   ezlogs.row_name_expr('t', rc, rc = ANY(jcols), pk IS NULL), tr) END;
  bulk    text;
  rows_q  text;
BEGIN
  -- Each part fills fn.summary (one bulk row; NULL when nothing changed) or fn.olds, fn.news and
  -- fn.rids (one element per row), and writes nothing: ezlogs.write_capture writes them.
  IF op = 'UPDATE' THEN
    -- A statement that changed keys: its old and new rows can't be paired, so it is recorded as a
    -- count (never as one row's values moved onto another).
    rows_q := format(
      'IF EXISTS (SELECT 1 FROM n nk WHERE NOT EXISTS (SELECT 1 FROM o ok WHERE ok.%1$I %4$s nk.%1$I)) THEN '
      '  fn.summary := jsonb_build_object(''columns'', jsonb_build_object(%1$L, ''{"changed": true}''::jsonb), ''sample_ids'', %2$s); '
      'ELSE '
      '  SELECT array_agg(d.old_out), array_agg(d.new_out), array_agg(%8$s), '
      '         sum(greatest(1000, COALESCE(pg_column_size(d.old_out), 0) + pg_column_size(d.new_out))) INTO fn.olds, fn.news, fn.rids, fn.cost '
      '  %7$s '
      '  CROSS JOIN LATERAL ezlogs.diff_rows(ezlogs.finish_row(to_jsonb(od.*), %5$L::text[]), ezlogs.finish_row(to_jsonb(nw.*), %5$L::text[]), %6$L::text[]) d '
      '  WHERE d.new_out IS NOT NULL; '
      'END IF;',
      pk, samples, sel, pk_eq, jcols, keep,
      -- Each side read with the other at hand (ezlogs.upd_col). Without sel_old (an older ezlogs.attach
      -- still running while this file is applied statement by statement), its per-side list as before.
      CASE WHEN sel_old IS NULL
           THEN format('FROM (SELECT %1$s FROM n) nw JOIN (SELECT %1$s FROM o) od ON od.%2$I %3$s nw.%2$I', sel, pk, pk_eq)
           ELSE format('FROM n JOIN o ON o.%1$I %2$s n.%1$I CROSS JOIN LATERAL (SELECT %3$s) nw CROSS JOIN LATERAL (SELECT %4$s) od',
                       pk, pk_eq, sel, sel_old) END,
      ezlogs.row_name_expr('nw', rc, rc = ANY(jcols), pk IS NULL));
    bulk := format(
      'IF fn.cnt <= ezlogs.bulk_summary_max() AND NOT EXISTS (SELECT nk.%1$I FROM n nk EXCEPT ALL SELECT ok.%1$I FROM o ok) THEN '
      '  SELECT jsonb_build_object(''columns'', %2$s, ''sample_ids'', %3$s) INTO fn.summary FROM n JOIN o ON o.%1$I %4$s n.%1$I; '
      '  IF fn.summary->''columns'' = ''{}''::jsonb THEN fn.summary := NULL; END IF; '
      'ELSE '
      '  fn.summary := jsonb_build_object(''sample_ids'', %3$s); '
      'END IF;',
      pk, COALESCE(NULLIF(summary, ''), '''{}''::jsonb'), samples, pk_eq);
  ELSE
    bulk := format('fn.summary := jsonb_build_object(''sample_ids'', %s);', samples);
    -- The row's name read from the transition table (in the recorded image a large value is replaced by
    -- its size).
    rows_q := format(
      'SELECT array_agg(NULL::jsonb), array_agg(r.j), array_agg(r.id), sum(greatest(1000, pg_column_size(r.j))) INTO %2$s, fn.rids, fn.cost '
      'FROM (SELECT ezlogs.finish_row(to_jsonb(s.*), %1$L::text[]) AS j, %3$s AS id FROM %5$s ezlogs_row CROSS JOIN LATERAL (SELECT %4$s) s) r;',
      jcols, CASE op WHEN 'DELETE' THEN 'fn.news, fn.olds' ELSE 'fn.olds, fn.news' END,
      ezlogs.row_name_expr('ezlogs_row', rc, rc = ANY(jcols), pk IS NULL),
      sel, tr);
  END IF;
  -- The first line names the version that made it: ezlogs.attach_needed replaces an older body
  -- (CREATE OR REPLACE, no lock on the table), so an upgrade never re-attaches a table.
  RETURN format($body$-- ezlogs capture %4$s
#variable_conflict use_column
<<fn>>
DECLARE
  cnt     bigint;
  mode    text;
  claims  jsonb;
  cid     text;
  summary jsonb;
  olds    jsonb[];
  news    jsonb[];
  rids    text[];
  cost    bigint;
BEGIN
  -- The capture contract (see ezlogs.write_capture): this block writes nothing.
  BEGIN
    SELECT count(*) INTO fn.cnt FROM %1$s;
    IF fn.cnt > 0 THEN
      fn.mode := ezlogs.capture_mode();
    END IF;
    IF fn.mode LIKE '%%record' THEN
      fn.claims := ezlogs.request_claims();
      fn.cid := ezlogs.request_correlation_id();
      IF COALESCE(NULLIF(current_setting('ezlogs.tx_bytes', true), '')::bigint, 0) >= ezlogs.tx_budget() THEN
        IF ezlogs.count_overflow('public', %5$L, %6$L, %7$s) THEN
          fn.mode := 'mark';   -- the commit's shipping already ran: mark the transaction again
        END IF;
      ELSIF fn.cnt > ezlogs.bulk_threshold() THEN
        %2$s
      ELSE
        %3$s
      END IF;
      IF fn.summary IS NOT NULL OR fn.cost IS NOT NULL THEN
        PERFORM set_config('ezlogs.tx_bytes', (COALESCE(NULLIF(current_setting('ezlogs.tx_bytes', true), '')::bigint, 0)
                                               + CASE WHEN fn.summary IS NOT NULL THEN 1000 ELSE fn.cost END)::text, true);
      END IF;
    END IF;
  EXCEPTION WHEN others THEN
    -- Never break the app's write. Losing one statement's changes is recoverable; a failed save is not.
    RAISE WARNING '[ezlogs] capture on %%.%% failed (write continues): %%', TG_TABLE_SCHEMA, TG_TABLE_NAME, SQLERRM;
    fn.summary := NULL;
    fn.rids := NULL;
    -- Most often the table changed and this function is out of date (a host without event triggers):
    -- at commit, the flush job is asked to re-attach tables (ezlogs.ship_at_commit).
    fn.mode := ezlogs.mode_after_failure();
  END;
  -- ezlogs.write_capture's writes, inline (a call would cost each statement ~15 µs).
  IF fn.mode LIKE 'mark%%' AND to_regclass('ezlogs.tx_marks') IS NOT NULL THEN
    INSERT INTO ezlogs.tx_marks (txid) VALUES (txid_current()) ON CONFLICT DO NOTHING;
  END IF;
  IF fn.mode LIKE '%%record' AND to_regclass('ezlogs.outbox') IS NOT NULL THEN
    IF fn.summary IS NOT NULL THEN
      INSERT INTO ezlogs.outbox (schema_name, table_name, op, row_count, bulk, claims, correlation_id)
      VALUES ('public', %5$L, %6$L, fn.cnt, fn.summary, fn.claims, fn.cid);
    ELSIF fn.rids IS NOT NULL THEN
      INSERT INTO ezlogs.outbox (schema_name, table_name, op, old_row, new_row, resource_id, claims, correlation_id)
      SELECT 'public', %5$L, %6$L, u.o, u.n, u.r, fn.claims, fn.cid FROM unnest(fn.olds, fn.news, fn.rids) AS u(o, n, r);
    END IF;
  END IF;
  RETURN NULL;
END;
$body$, tr, bulk, rows_q, ezlogs.version(), tbl, op,
  -- What a statement past the budget counts: its rows, less (an update of at most
  -- bulk_summary_max() rows) the ones written back exactly as they were.
  CASE WHEN op = 'UPDATE'
       THEN format('CASE WHEN fn.cnt <= ezlogs.bulk_summary_max() THEN fn.cnt - (SELECT count(*) FROM n nk JOIN o ok ON ok.%1$I %2$s nk.%1$I WHERE nk.* *= ok.*) ELSE fn.cnt END', pk, pk_eq)
       ELSE 'fn.cnt' END);
END;
$$;

DROP FUNCTION IF EXISTS ezlogs.auth_user_view(auth.users);
DROP FUNCTION IF EXISTS ezlogs.storage_object_view(storage.objects);

-- auth.users: a fixed list of columns, never the whole row (password hash, tokens and
-- metadata stay out). Auth's own server writes this table; the row itself is the user.
-- Read through to_jsonb, never by column, so a column Supabase adds, renames or drops can't
-- break the install or the capture (a missing column is simply absent).
CREATE OR REPLACE FUNCTION ezlogs.auth_user_view(j jsonb) RETURNS jsonb
  LANGUAGE sql IMMUTABLE
  SET search_path = ezlogs, pg_temp
AS $$
  SELECT jsonb_strip_nulls(jsonb_build_object(
    'id',                 j->'id',
    'email',              j->'email',
    'phone',              j->'phone',
    'name',               left(COALESCE(j->'raw_user_meta_data'->>'full_name', j->'raw_user_meta_data'->>'name'), 200),
    'created_at',         j->'created_at',
    'invited_at',         j->'invited_at',
    'email_confirmed_at', j->'email_confirmed_at',
    'phone_confirmed_at', j->'phone_confirmed_at',
    'last_sign_in_at',    j->'last_sign_in_at',
    'recovery_sent_at',   j->'recovery_sent_at',
    'banned_until',       j->'banned_until',
    'deleted_at',         j->'deleted_at',
    'is_anonymous',       j->'is_anonymous'))
$$;

CREATE OR REPLACE FUNCTION ezlogs.capture_auth_user() RETURNS trigger
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = ezlogs, pg_temp
AS $$
DECLARE
  mode     text;
  ready    boolean := false;
  old_json jsonb;
  new_json jsonb;
  rid      text;
  claims   jsonb;
  cid      text;
BEGIN
  -- The capture contract (see ezlogs.write_capture): this block writes nothing.
  BEGIN
    mode := ezlogs.row_mode('auth', 'users', TG_OP, TG_OP = 'UPDATE' AND OLD *= NEW);
    IF mode LIKE '%record' THEN
      IF TG_OP <> 'INSERT' THEN old_json := ezlogs.auth_user_view(to_jsonb(OLD)); END IF;
      IF TG_OP <> 'DELETE' THEN new_json := ezlogs.auth_user_view(to_jsonb(NEW)); END IF;
      -- A password change is only a fact: that the hash differs. Nothing derived from it is kept.
      IF TG_OP = 'UPDATE' AND to_jsonb(OLD)->>'encrypted_password' IS DISTINCT FROM to_jsonb(NEW)->>'encrypted_password' THEN
        new_json := new_json || '{"pw_changed": true}'::jsonb;
      END IF;
      IF NOT (TG_OP = 'UPDATE' AND old_json = new_json) THEN
        rid := left(COALESCE(new_json->>'id', old_json->>'id'), 200);
        SELECT * INTO old_json, new_json FROM ezlogs.prepare_row(old_json, new_json);
        -- Who made a new account (1.7.6): "unknown" until Auth's audit entry in the same transaction
        -- says (ezlogs.capture_account_origin); a later change of it in that transaction says the same.
        IF TG_OP = 'INSERT' THEN
          new_json := new_json || '{"created_by": "unknown"}'::jsonb;
        ELSIF TG_OP = 'UPDATE' AND split_part(current_setting('ezlogs.new_account', true), ' ', 2) = rid THEN
          new_json := new_json || jsonb_build_object('created_by', split_part(current_setting('ezlogs.new_account', true), ' ', 3));
        END IF;
        claims := ezlogs.request_claims();
        cid := ezlogs.request_correlation_id();
        ready := true;
      END IF;
    END IF;
  EXCEPTION WHEN others THEN
    -- An error here must never block a sign-up or sign-in.
    RAISE WARNING '[ezlogs] capture on auth.users failed (write continues): %', SQLERRM;
    mode := NULL;
    ready := false;
  END;
  PERFORM ezlogs.write_capture(mode, 'auth', 'users', TG_OP, ARRAY[old_json], ARRAY[new_json], CASE WHEN ready THEN ARRAY[rid] END,
                               claims, cid);
  -- The new account's outbox row, for its audit entry to complete (the sequence's value in this session: the row
  -- write_capture just wrote; a stale one names another row, which the update's conditions then skip).
  IF ready AND TG_OP = 'INSERT' AND mode LIKE '%record' THEN
    BEGIN
      PERFORM set_config('ezlogs.new_account', concat_ws(' ', currval('ezlogs.outbox_id_seq'), rid, 'unknown'), true);
    EXCEPTION WHEN others THEN
      NULL;   -- no outbox row (removed by hand): the account stays "unknown"
    END;
  END IF;
  RETURN NULL;
END;
$$;

-- Who made a new account, from the entry Supabase Auth writes to auth.audit_log_entries in the same
-- transaction, after the account's row (1.7.6). Auth writes every account on its own connection, with no
-- caller's claims, so the row alone can't tell a person signing up from the app's server creating them.
-- The entry can: the account itself as its actor (a sign-up by email, phone, OTP, OAuth or SSO, confirmed
-- or not) is the person; 'user_signedup' by another actor (the Admin API: auth.admin.createUser, the
-- dashboard's "Add user") is the app; 'user_invited' is an invitation. No such entry (an anonymous
-- sign-in, an admin generateLink, a row inserted by SQL, or a project that keeps its audit log out of the
-- database) leaves "unknown", and EZLogs then names no one. Only the first entry that names the account
-- counts. Reads the entry's action and actor id only.
CREATE OR REPLACE FUNCTION ezlogs.capture_account_origin() RETURNS trigger
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = ezlogs, pg_temp
  SET lock_timeout = '50ms'
AS $$
DECLARE
  pending text[];
  row_id  bigint;
  origin  text;
BEGIN
  -- The capture contract (see ezlogs.write_capture): this block writes nothing.
  BEGIN
    pending := string_to_array(current_setting('ezlogs.new_account', true), ' ');
    IF cardinality(pending) = 3 AND pending[3] = 'unknown' THEN
      row_id := pending[1]::bigint;
      IF NEW.payload->>'actor_id' = pending[2] THEN
        origin := 'person';
      ELSIF NEW.payload->'traits'->>'user_id' = pending[2] THEN
        origin := CASE NEW.payload->>'action' WHEN 'user_signedup' THEN 'app' WHEN 'user_invited' THEN 'invite' END;
      END IF;
      IF origin IS NOT NULL THEN
        PERFORM set_config('ezlogs.new_account', concat_ws(' ', pending[1], pending[2], origin), true);
      END IF;
    END IF;
  EXCEPTION WHEN others THEN
    RAISE WARNING '[ezlogs] reading who made an account failed (sign-up continues): %', SQLERRM;
    origin := NULL;
  END;
  -- This transaction's own row, by its key (capture_mode already took the outbox's lock, and the function's
  -- lock_timeout bounds any wait). Unlike a capture's writes, this one sits in its own exception block: it
  -- runs at most once per new account (one subtransaction id, never 64), and an outbox removed or changed
  -- by hand, or anything else that fails here, must never fail Auth's audit entry and with it the sign-up
  -- or invitation. The account then stays "unknown".
  IF origin IS NOT NULL THEN
    BEGIN
      UPDATE ezlogs.outbox SET new_row = new_row || jsonb_build_object('created_by', origin)
       WHERE id = row_id AND schema_name = 'auth' AND table_name = 'users' AND op = 'INSERT'
         AND resource_id = pending[2] AND request_id IS NULL;
    EXCEPTION WHEN others THEN
      RAISE WARNING '[ezlogs] noting who made an account failed (sign-up continues): %', SQLERRM;
    END;
  END IF;
  RETURN NULL;
END;
$$;

-- auth.sessions: only a new session's id and whose it is, never anything else (no tokens, no IP,
-- no user agent). EZLogs keeps them apart, never as actions: they let a failure the person's
-- browser reports (@ezlogs/browser sends only the session id, never a token) be named from what
-- this database recorded.
CREATE OR REPLACE FUNCTION ezlogs.capture_auth_session() RETURNS trigger
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = ezlogs, pg_temp
AS $$
DECLARE
  mode     text;
  ready    boolean := false;
  j        jsonb;
  new_json jsonb;
  claims   jsonb;
  cid      text;
BEGIN
  -- The capture contract (see ezlogs.write_capture): this block writes nothing.
  BEGIN
    mode := ezlogs.row_mode('auth', 'sessions', 'INSERT', false);
    IF mode LIKE '%record' THEN
      j := to_jsonb(NEW);
      new_json := (ezlogs.prepare_row(NULL, jsonb_strip_nulls(jsonb_build_object('id', j->'id', 'user_id', j->'user_id',
                                                                                 'created_at', j->'created_at')))).new_j;
      claims := ezlogs.request_claims();
      cid := ezlogs.request_correlation_id();
      ready := true;
    END IF;
  EXCEPTION WHEN others THEN
    -- An error here must never block a sign-in.
    RAISE WARNING '[ezlogs] capture on auth.sessions failed (sign-in continues): %', SQLERRM;
    mode := NULL;
    ready := false;
  END;
  PERFORM ezlogs.write_capture(mode, 'auth', 'sessions', 'INSERT', ARRAY[NULL::jsonb], ARRAY[new_json],
                               CASE WHEN ready THEN ARRAY[left(j->>'id', 200)] END, claims, cid);
  RETURN NULL;
END;
$$;

-- storage.objects: which file, where, how big, whose. Storage writes as service_role, so the
-- uploader is owner_id.
CREATE OR REPLACE FUNCTION ezlogs.storage_object_view(j jsonb) RETURNS jsonb
  LANGUAGE sql IMMUTABLE
  SET search_path = ezlogs, pg_temp
AS $$
  SELECT jsonb_strip_nulls(jsonb_build_object(
    'id',         j->'id',
    'bucket_id',  j->'bucket_id',
    'name',       left(j->>'name', 500),
    'owner_id',   COALESCE(NULLIF(j->'owner_id', 'null'::jsonb), NULLIF(j->'owner', 'null'::jsonb)),
    'size',       j->'metadata'->>'size',
    'mimetype',   j->'metadata'->>'mimetype',
    'created_at', j->'created_at'))
$$;

CREATE OR REPLACE FUNCTION ezlogs.capture_storage_object() RETURNS trigger
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = ezlogs, pg_temp
AS $$
DECLARE
  mode     text;
  ready    boolean := false;
  old_json jsonb;
  new_json jsonb;
  rid      text;
  claims   jsonb;
  cid      text;
BEGIN
  -- The capture contract (see ezlogs.write_capture): this block writes nothing.
  BEGIN
    mode := ezlogs.row_mode('storage', 'objects', TG_OP, TG_OP = 'UPDATE' AND OLD *= NEW);
    IF mode LIKE '%record' THEN
      IF TG_OP <> 'INSERT' THEN old_json := ezlogs.storage_object_view(to_jsonb(OLD)); END IF;
      IF TG_OP <> 'DELETE' THEN new_json := ezlogs.storage_object_view(to_jsonb(NEW)); END IF;
      IF NOT (TG_OP = 'UPDATE' AND old_json = new_json) THEN
        rid := left(COALESCE(new_json->>'id', old_json->>'id'), 200);
        SELECT * INTO old_json, new_json FROM ezlogs.prepare_row(old_json, new_json);
        claims := ezlogs.request_claims();
        cid := ezlogs.request_correlation_id();
        ready := true;
      END IF;
    END IF;
  EXCEPTION WHEN others THEN
    RAISE WARNING '[ezlogs] capture on storage.objects failed (write continues): %', SQLERRM;
    mode := NULL;
    ready := false;
  END;
  PERFORM ezlogs.write_capture(mode, 'storage', 'objects', TG_OP, ARRAY[old_json], ARRAY[new_json], CASE WHEN ready THEN ARRAY[rid] END,
                               claims, cid);
  RETURN NULL;
END;
$$;

-- ---------------------------------------------------------------------------------------
-- Which tables are tracked
-- ---------------------------------------------------------------------------------------

-- Never business activity: framework bookkeeping, and tables named like secrets (their rows
-- are the secrets: `api_tokens`, `user_secrets`). A person can still track them.
CREATE OR REPLACE FUNCTION ezlogs.skipped(table_name text) RETURNS boolean
  LANGUAGE sql IMMUTABLE
  SET search_path = ezlogs, pg_temp
AS $$
  SELECT table_name ~ '^(ezlogs_audit_log|_prisma_migrations|schema_migrations|ar_internal_metadata)$'
      OR table_name ~ '^(pg_|_litestream|solid_(queue|cache|cable)|active_storage_)'
      OR ezlogs.is_sensitive_key(table_name)
$$;

-- A plain table with old-style INHERITS parents or children (not partitions): captured row by
-- row (1.5.3). A statement on the parent hands its trigger the children's rows too, while each
-- row trigger fires only for its own table's rows, so every row is recorded once, under its table.
CREATE OR REPLACE FUNCTION ezlogs.in_inheritance(target regclass) RETURNS boolean
  LANGUAGE sql STABLE
  SET search_path = ezlogs, pg_temp
AS $$
  SELECT EXISTS (SELECT 1 FROM pg_inherits i JOIN pg_class c ON c.oid = i.inhrelid
                  WHERE (i.inhparent = target OR i.inhrelid = target) AND NOT c.relispartition)
$$;

-- Attach (or refresh) the capture trigger on one public table, unless it is skipped or a
-- person excluded it. Leaves a table whose trigger already has the current arguments alone.
-- Never waits for a table lock: a busy table is attached on a later run.
-- What a table's capture triggers were built from: its columns and their types, its key, the
-- columns left out or naming its rows, and the rules version. Stored as the triggers' last
-- argument, so a schema change (even on a host without event triggers) re-attaches the table.
-- Not the EZLogs version (1.6.3): an upgrade replaces the capture functions' bodies, never the
-- triggers, so it takes no lock on the app's tables (ezlogs.attach).
CREATE OR REPLACE FUNCTION ezlogs.table_shape(target regclass) RETURNS text
  LANGUAGE sql STABLE
  SET search_path = ezlogs, pg_temp
AS $$
  SELECT concat_ws('|', ezlogs.patterns_version(),
    (SELECT relname FROM pg_class WHERE oid = target),   -- a renamed table is recorded under its new name
    (SELECT string_agg(a.attnum || ':' || a.attname || ':' || a.atttypid, ',' ORDER BY a.attnum)
       FROM pg_attribute a WHERE a.attrelid = target AND a.attnum > 0 AND NOT a.attisdropped),
    (SELECT string_agg(i.indkey::text, ',') FROM pg_index i WHERE i.indrelid = target AND i.indisprimary),
    (SELECT string_agg(c.condeferrable::text, ',') FROM pg_constraint c WHERE c.conrelid = target AND c.contype = 'p'),
    (SELECT columns::text FROM ezlogs.ignored_columns WHERE table_oid = target),
    (SELECT column_name FROM ezlogs.record_names WHERE table_oid = target),
    (SELECT 'inherits' WHERE ezlogs.in_inheritance(target)),
    -- 1.7.3: a table without a one-column key records its inserts and deletes once per statement now
    -- (ezlogs.attach), so its triggers are made again once. Every other table keeps its signature, and
    -- its triggers (no lock on upgrade): one with such a key, and one that stays row by row (partitioned
    -- or a partition, INHERITS, a deferrable key; each already part of this shape).
    (SELECT 'keys' WHERE NOT EXISTS (SELECT 1 FROM pg_index i WHERE i.indrelid = target AND i.indisprimary AND i.indnkeyatts = 1)
                     AND (SELECT relkind <> 'p' AND NOT relispartition FROM pg_class WHERE oid = target) AND NOT ezlogs.in_inheritance(target)
                     AND NOT EXISTS (SELECT 1 FROM pg_constraint c WHERE c.conrelid = target AND c.contype = 'p' AND c.condeferrable)))
$$;

CREATE OR REPLACE FUNCTION ezlogs.table_signature(target regclass) RETURNS text
  LANGUAGE sql STABLE
  SET search_path = ezlogs, pg_temp
AS $$ SELECT md5(ezlogs.table_shape(target)) $$;

-- The signature 1.6.2 stored (its version in front). A trigger carrying it is current too, so
-- upgrading from 1.6.2 re-attaches no table either.
CREATE OR REPLACE FUNCTION ezlogs.signature_1_6_2(target regclass) RETURNS text
  LANGUAGE sql STABLE
  SET search_path = ezlogs, pg_temp
AS $$ SELECT md5('1.6.2|' || ezlogs.table_shape(target)) $$;

CREATE OR REPLACE FUNCTION ezlogs.signature_current(sig text, target regclass) RETURNS boolean
  LANGUAGE sql STABLE
  SET search_path = ezlogs, pg_temp
AS $$ SELECT sig IN (ezlogs.table_signature(target), ezlogs.signature_1_6_2(target)) $$;

-- A trigger's arguments as pg_trigger.tgargs stores them.
CREATE OR REPLACE FUNCTION ezlogs.trigger_args(argv text[]) RETURNS bytea
  LANGUAGE sql IMMUTABLE
  SET search_path = ezlogs, pg_temp
AS $$ SELECT string_agg(convert_to(a, 'UTF8') || '\x00'::bytea, ''::bytea ORDER BY n) FROM unnest(argv) WITH ORDINALITY AS u(a, n) $$;

-- A column's name as EZLogs' server compares it (lowercase, no underscores), and the table's
-- `<record>number` column in that form: the same rules as EventIngest::PostgresRows#singular_norm.
CREATE OR REPLACE FUNCTION ezlogs.name_norm(name text) RETURNS text
  LANGUAGE sql IMMUTABLE
  SET search_path = ezlogs, pg_temp
AS $$ SELECT lower(replace(name, '_', '')) $$;

CREATE OR REPLACE FUNCTION ezlogs.numbered_norm(table_name text) RETURNS text
  LANGUAGE sql IMMUTABLE
  SET search_path = ezlogs, pg_temp
AS $$
  SELECT CASE WHEN t ~ 'ies$' THEN left(t, -3) || 'y'
              WHEN t ~ '(ss|us|is)$' THEN t
              WHEN t ~ '(xes|ches|shes|sses)$' THEN left(t, -2)
              WHEN t ~ 's$' THEN left(t, -1)
              ELSE t END || 'number'
    FROM (SELECT ezlogs.name_norm(table_name) AS t) n
$$;

-- The type a column's values really are: a domain resolved to its base, through every level (a domain
-- over a domain over jsonb is json, its secret-named keys dropped like any json column's; one level
-- missed it before 1.7.3).
CREATE OR REPLACE FUNCTION ezlogs.base_type(typ oid) RETURNS oid
  LANGUAGE sql STABLE
  SET search_path = ezlogs, pg_temp
AS $$
  WITH RECURSIVE b(oid, typtype, base) AS (
    SELECT t.oid, t.typtype, t.typbasetype FROM pg_type t WHERE t.oid = typ
    UNION ALL
    SELECT t.oid, t.typtype, t.typbasetype FROM pg_type t JOIN b ON t.oid = b.base WHERE b.typtype = 'd')
  SELECT oid FROM b WHERE typtype <> 'd'
$$;

-- The arguments of a table's row trigger (ezlogs.capture_row): its key column (or ''), the columns
-- dropped from every row (secret-named ones and those a person left out), every column name in jsonb
-- key order, the rules version, the table's name, its json columns and its signature.
CREATE OR REPLACE FUNCTION ezlogs.row_trigger_args(target regclass, pk text) RETURNS text[]
  LANGUAGE sql STABLE
  SET search_path = ezlogs, pg_temp
AS $$
  SELECT ARRAY[COALESCE(pk, ''),
               COALESCE(array_agg(a.attname::text) FILTER (
                 WHERE ezlogs.is_sensitive_key(a.attname)
                    OR ezlogs.is_one_time_code_column((SELECT relname::text FROM pg_class WHERE oid = target), a.attname)
                    OR a.attname = ANY(COALESCE((SELECT columns FROM ezlogs.ignored_columns WHERE table_oid = target), '{}'))), '{}')::text,
               ARRAY(SELECT jsonb_object_keys(jsonb_object_agg(a.attname, NULL::int)))::text,
               ezlogs.patterns_version(),
               (SELECT relname::text FROM pg_class WHERE oid = target),
               COALESCE(array_agg(a.attname::text) FILTER (
                 WHERE NOT ezlogs.is_sensitive_key(a.attname)
                   AND (bt.typname IN ('json', 'jsonb', 'hstore') OR bt.typtype = 'c' OR bt.typcategory = 'A')), '{}')::text,
               ezlogs.table_signature(target)]
    FROM pg_attribute a
    JOIN pg_type t ON t.oid = a.atttypid
    JOIN pg_type bt ON bt.oid = ezlogs.base_type(t.oid)
   WHERE a.attrelid = target AND a.attnum > 0 AND NOT a.attisdropped
$$;

CREATE OR REPLACE FUNCTION ezlogs.attach(target regclass, by_person boolean DEFAULT false) RETURNS boolean
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = ezlogs, pg_temp
  SET lock_timeout = '100ms'
AS $$
DECLARE
  rel      pg_class%ROWTYPE;
  pk       text;
  pk_eq    text;
  jcols    text[];
  ignored  text[];
  sig      text;
  op       text;
  fname    text;
  sel      text;
  sel_upd  text;
  sel_old  text;
  keep     text[];
  summary  text;
  suffix   text;
  rid_col  text;
  ops      text[];
  row_argv text[];
BEGIN
  SELECT * INTO rel FROM pg_class WHERE oid = target;
  IF NOT FOUND THEN
    RETURN false;
  END IF;
  -- A partition is captured by its parent's row trigger (cloned onto it): a table attached as a
  -- partition after it was tracked on its own loses its own triggers, so nothing is recorded twice.
  IF rel.relispartition THEN
    IF EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = target AND tgname LIKE 'ezlogs\_capture%' AND tgparentid = 0) THEN
      PERFORM ezlogs.detach(target);
    END IF;
    RETURN false;
  END IF;
  -- A table whose name is skipped is recorded only when a person tracked it (ezlogs.track).
  IF rel.relnamespace <> 'public'::regnamespace OR rel.relkind NOT IN ('r', 'p')
     OR (NOT by_person AND ezlogs.skipped(rel.relname) AND NOT EXISTS (SELECT 1 FROM ezlogs.tracked k WHERE k.table_oid = target))
     OR EXISTS (SELECT 1 FROM ezlogs.excluded e WHERE e.table_oid = target) THEN
    IF EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = target AND tgname LIKE 'ezlogs\_capture%' AND tgparentid = 0)
       AND rel.relnamespace = 'public'::regnamespace THEN
      PERFORM ezlogs.detach(target);   -- renamed to a name EZLogs skips (a secrets table): stop recording it
    END IF;
    RETURN false;
  END IF;

  SELECT a.attname, ezlogs.key_eq_op(i.indclass[0]) INTO pk, pk_eq
    FROM pg_index i JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = i.indkey[0]
   WHERE i.indrelid = target AND i.indisprimary AND i.indnkeyatts = 1
   LIMIT 1;
  SELECT columns INTO ignored FROM ezlogs.ignored_columns WHERE table_oid = target;
  ignored := COALESCE(ignored, '{}');

  -- One trigger per row, as before 1.5.0, for a partitioned table (a statement trigger on the parent
  -- misses writes made to a partition directly; a row trigger is cloned onto every partition), an
  -- INHERITS parent or child (ezlogs.in_inheritance), a deferrable key (it can be swapped within one
  -- statement, id = 3 - id, which would pair rows wrongly), and a key whose equality is unknown or
  -- that is named like a secret.
  IF rel.relkind = 'p' OR ezlogs.in_inheritance(target)
     OR EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = target AND contype = 'p' AND condeferrable)
     OR (pk IS NOT NULL AND (pk_eq IS NULL OR ezlogs.is_sensitive_key(pk) OR ezlogs.is_one_time_code_column(rel.relname, pk))) THEN
    RETURN ezlogs.attach_rows(target, rel, pk);
  END IF;
  -- 1.7.3: a table without a one-column key (a join table's (team_id, user_id), or no key at all)
  -- records its inserts and deletes once per statement too: they pair nothing. Its updates stay row by
  -- row, the only way to know which old row became which new one, so moving a member to another team
  -- still reads with both values.
  ops := CASE WHEN pk IS NULL THEN ARRAY['INSERT', 'DELETE'] ELSE ARRAY['INSERT', 'UPDATE', 'DELETE'] END;
  -- What names such a table's row (resource_id), as its row trigger reads it: a column named id it records.
  IF pk IS NULL THEN
    rid_col := (SELECT 'id' FROM pg_attribute WHERE attrelid = target AND attname = 'id' AND attnum > 0
                  AND NOT attisdropped AND NOT 'id' = ANY(ignored));
  END IF;

  -- The select list: each column EZLogs may record, large values replaced by their stored size.
  SELECT string_agg(
           CASE
             WHEN a.attname = pk THEN format('%I', a.attname)   -- the key as it is: it names the row
             WHEN bt.typname IN ('bytea', 'vector', 'halfvec', 'sparsevec', 'tsvector', 'tsquery') THEN
               format('CASE WHEN %1$I IS NULL THEN NULL ELSE ezlogs.size_note(pg_column_size(%1$I)) END AS %1$I', a.attname)
             WHEN t.typlen = -1 THEN
               format('CASE WHEN pg_column_size(%1$I) > 8192 THEN ezlogs.size_note(pg_column_size(%1$I)) ELSE to_jsonb(%1$I) END AS %1$I', a.attname)
             ELSE format('%I', a.attname)
           END, ', ' ORDER BY a.attnum),
         COALESCE(array_agg(a.attname::text ORDER BY a.attnum) FILTER (
           WHERE bt.typname IN ('json', 'jsonb', 'hstore') OR bt.typtype = 'c' OR bt.typcategory = 'A'), '{}'),
         -- An update's rows (at most bulk_threshold() of them), new (n) and old (o) side, each read with
         -- the other at hand (ezlogs.upd_col): a large value is never converted to text.
         string_agg(ezlogs.upd_col(a.attname, a.attname = pk, bt.typname, t.typlen, 'n'), ', ' ORDER BY a.attnum),
         string_agg(ezlogs.upd_col(a.attname, a.attname = pk, bt.typname, t.typlen, 'o'), ', ' ORDER BY a.attnum),
         -- An update's summary when it changed more than bulk_threshold() rows: each changed column,
         -- with its new value (as text, at most 200 bytes) when every row got the same one, else
         -- {"changed": true}. Nested types (json: secrets inside) and large ones never carry a value.
         -- Compared by their stored binary images (ezlogs.changed_expr: exact, never converted to text).
         string_agg(
           CASE WHEN a.attname = pk THEN NULL   -- rows are paired by it: it never changes here
           ELSE format('CASE WHEN bool_or(%2$s) THEN jsonb_build_object(%1$L, %3$s) ELSE ''{}''::jsonb END',
                  a.attname,
                  ezlogs.changed_expr(a.attname, bt.oid),
                  CASE WHEN bt.typname IN ('bytea', 'vector', 'halfvec', 'sparsevec', 'tsvector', 'tsquery', 'json', 'jsonb', 'hstore')
                         OR bt.typtype = 'c' OR bt.typcategory = 'A'
                       THEN '''{"changed": true}''::jsonb'
                       ELSE format('CASE WHEN count(n.%1$I) = 0 THEN ''null''::jsonb '
                                   'WHEN count(n.%1$I) FILTER (WHERE pg_column_size(n.%1$I) <= 256) = count(*) '
                                   'AND min(n.%1$I::text) FILTER (WHERE pg_column_size(n.%1$I) <= 256) '
                                   '  = max(n.%1$I::text) FILTER (WHERE pg_column_size(n.%1$I) <= 256) '
                                   'AND octet_length(min(n.%1$I::text) FILTER (WHERE pg_column_size(n.%1$I) <= 256)) <= 200 '
                                   'THEN to_jsonb(min(n.%1$I::text) FILTER (WHERE pg_column_size(n.%1$I) <= 256)) '
                                   'ELSE ''{"changed": true}''::jsonb END', a.attname) END)
           END, ' || ' ORDER BY a.attnum)
    INTO sel, jcols, sel_upd, sel_old, summary
    FROM pg_attribute a
    JOIN pg_type t ON t.oid = a.atttypid
    JOIN pg_type bt ON bt.oid = ezlogs.base_type(t.oid)
   WHERE a.attrelid = target AND a.attnum > 0 AND NOT a.attisdropped
     AND NOT ezlogs.is_sensitive_key(a.attname) AND (a.attname = pk OR NOT a.attname = ANY(ignored))
     AND NOT ezlogs.is_one_time_code_column((SELECT relname::text FROM pg_class WHERE oid = target), a.attname);

  -- What an update always carries besides its changes: the key, and the columns that name a row,
  -- matched as the server matches them (name, title, number, label, <record>_number, any case or
  -- underscores) and the one set with ezlogs.name_records.
  SELECT array_agg(a.attname::text) INTO keep
    FROM pg_attribute a
   WHERE a.attrelid = target AND a.attnum > 0 AND NOT a.attisdropped AND NOT ezlogs.is_sensitive_key(a.attname)
     AND NOT ezlogs.is_one_time_code_column(rel.relname, a.attname)
     AND NOT a.attname = ANY(ignored)
     AND (a.attname = pk OR ezlogs.name_norm(a.attname) IN ('name', 'title', 'number', 'label', ezlogs.numbered_norm(rel.relname))
          OR a.attname = (SELECT column_name FROM ezlogs.record_names WHERE table_oid = target));
  IF pk IS NOT NULL THEN
    keep := array_append(array_remove(keep, pk), pk);
  END IF;
  -- A table without a one-column key whose every column is left out (secret-named or ignored): row by
  -- row, as before.
  IF sel IS NULL THEN
    RETURN ezlogs.attach_rows(target, rel, pk);
  END IF;

  sig := ezlogs.table_signature(target);
  -- A table without a one-column key: its updates' row trigger, with the arguments it is made with.
  IF pk IS NULL THEN
    row_argv := ezlogs.row_trigger_args(target, NULL);
  END IF;
  -- Already attached for these columns: leave the triggers (no lock, no catalog churn), and give a
  -- capture function made by another version today's body (CREATE OR REPLACE locks no table).
  IF (SELECT count(*) FROM pg_trigger t JOIN pg_proc f ON f.oid = t.tgfoid
       WHERE t.tgrelid = target AND t.tgparentid = 0
         AND t.tgname IN ('ezlogs_capture_ins', 'ezlogs_capture_upd', 'ezlogs_capture_del')
         AND f.pronamespace = 'ezlogs'::regnamespace AND f.proname ~ '^cap_[0-9]+_(ins|upd|del)_[0-9a-f]{8}$'
         AND t.tgnargs = 1 AND ezlogs.signature_current(convert_from(rtrim(t.tgargs, '\x00'::bytea), 'UTF8'), target)) = cardinality(ops)
     AND (row_argv IS NULL OR EXISTS (SELECT 1 FROM pg_trigger t
                                       WHERE t.tgrelid = target AND t.tgparentid = 0 AND t.tgname = 'ezlogs_capture_upd'
                                         AND t.tgfoid = 'ezlogs.capture_row'::regproc AND t.tgargs = ezlogs.trigger_args(row_argv)))
     AND NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname IN ('ezlogs_capture', 'ezlogs_capture_part') AND tgrelid = target) THEN
    -- Only the functions made for this table (cap_…): never ezlogs.capture_row, the update trigger of a
    -- table without a one-column key.
    FOR fname, op IN SELECT f.proname, CASE t.tgname WHEN 'ezlogs_capture_ins' THEN 'INSERT' WHEN 'ezlogs_capture_upd' THEN 'UPDATE' ELSE 'DELETE' END
                       FROM pg_trigger t JOIN pg_proc f ON f.oid = t.tgfoid
                      WHERE t.tgrelid = target AND t.tgparentid = 0 AND t.tgname LIKE 'ezlogs\_capture\_%'
                        AND f.pronamespace = 'ezlogs'::regnamespace AND f.proname ~ '^cap_'
                        AND f.prosrc NOT LIKE '-- ezlogs capture ' || ezlogs.version() || E'\n%' LOOP
      EXECUTE format('CREATE OR REPLACE FUNCTION ezlogs.%I() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER '
                     'SET search_path = ezlogs, pg_temp AS %L', fname,
                     ezlogs.capture_source(op, rel.relname, pk, pk_eq, CASE op WHEN 'UPDATE' THEN sel_upd ELSE sel END,
                                           jcols, keep, summary, sel_old, rid_col));
    END LOOP;
    RETURN true;
  END IF;

  PERFORM ezlogs.detach(target);
  -- Function names carry a fresh suffix, so they never collide with functions a restore brought
  -- back under another table's old oid.
  suffix := left(md5(sig || clock_timestamp()::text || random()::text), 8);
  FOREACH op IN ARRAY ops LOOP
    fname := format('cap_%s_%s_%s', target::oid, lower(left(op, 3)), suffix);
    EXECUTE format('CREATE FUNCTION ezlogs.%I() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER '
                   'SET search_path = ezlogs, pg_temp AS %L', fname,
                   ezlogs.capture_source(op, rel.relname, pk, pk_eq, CASE op WHEN 'UPDATE' THEN sel_upd ELSE sel END,
                                         jcols, keep, summary, sel_old, rid_col));
    EXECUTE format('REVOKE ALL ON FUNCTION ezlogs.%I() FROM PUBLIC', fname);
    EXECUTE format('CREATE TRIGGER %I AFTER %s ON %s REFERENCING %s FOR EACH STATEMENT EXECUTE FUNCTION ezlogs.%I(%L)',
                   'ezlogs_capture_' || lower(left(op, 3)), op, target,
                   CASE op WHEN 'INSERT' THEN 'NEW TABLE AS n' WHEN 'DELETE' THEN 'OLD TABLE AS o'
                           ELSE 'OLD TABLE AS o NEW TABLE AS n' END,
                   fname, sig);
  END LOOP;
  IF row_argv IS NOT NULL THEN
    EXECUTE format('CREATE TRIGGER ezlogs_capture_upd AFTER UPDATE ON %s FOR EACH ROW EXECUTE FUNCTION ezlogs.capture_row(%s)', target,
                   (SELECT string_agg(quote_literal(a), ', ' ORDER BY n) FROM unnest(row_argv) WITH ORDINALITY AS u(a, n)));
  END IF;
  RETURN true;
END;
$$;

-- Every EZLogs capture trigger of a table, whichever kind (row or statement; a partition's clones
-- go with its parent's), and the capture functions those triggers used.
CREATE OR REPLACE FUNCTION ezlogs.detach(target regclass) RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = ezlogs, pg_temp
AS $$
DECLARE
  tg    record;
  funcs oid[];
BEGIN
  SELECT array_agg(DISTINCT tgfoid) INTO funcs
    FROM pg_trigger WHERE tgrelid = target AND tgname LIKE 'ezlogs\_capture%' AND NOT tgisinternal AND tgparentid = 0;
  FOR tg IN SELECT tgname FROM pg_trigger
             WHERE tgrelid = target AND tgname LIKE 'ezlogs\_capture%' AND NOT tgisinternal AND tgparentid = 0 LOOP
    EXECUTE format('DROP TRIGGER IF EXISTS %I ON %s', tg.tgname, target);
  END LOOP;
  FOR tg IN SELECT p.oid::regprocedure AS f FROM pg_proc p
             WHERE p.oid = ANY(COALESCE(funcs, '{}')) AND p.pronamespace = 'ezlogs'::regnamespace AND p.proname ~ '^cap_'
               AND NOT EXISTS (SELECT 1 FROM pg_trigger t WHERE t.tgfoid = p.oid) LOOP
    EXECUTE format('DROP FUNCTION IF EXISTS %s', tg.f);
  END LOOP;
END;
$$;

-- A table recorded row by row (ezlogs.capture_row): a partitioned table, an INHERITS parent or child,
-- a deferrable key, a key whose equality is unknown or that is named like a secret, a table without a
-- one-column key whose every column is left out (ezlogs.attach).
CREATE OR REPLACE FUNCTION ezlogs.attach_rows(target regclass, rel pg_class, pk text) RETURNS boolean
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = ezlogs, pg_temp
AS $$
DECLARE
  argv      text[] := ezlogs.row_trigger_args(target, pk);
  trig_name text;
  part      regclass;
BEGIN
  -- A partitioned table's trigger is cloned onto every partition: its own name, so attaching a table
  -- that has its own capture as a partition never fails on a name clash.
  trig_name := CASE WHEN rel.relkind = 'p' THEN 'ezlogs_capture_part' ELSE 'ezlogs_capture' END;
  IF rel.relkind = 'p' THEN
    FOR part IN SELECT inhrelid::regclass FROM pg_inherits WHERE inhparent = target LOOP
      IF EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = part AND tgname LIKE 'ezlogs\_capture%' AND tgparentid = 0) THEN
        PERFORM ezlogs.detach(part);
      END IF;
    END LOOP;
  END IF;
  IF EXISTS (SELECT 1 FROM pg_trigger t
              WHERE t.tgname = trig_name AND t.tgrelid = target
                AND t.tgfoid = 'ezlogs.capture_row'::regproc
                AND t.tgargs IN (ezlogs.trigger_args(argv),   -- or as 1.6.2 attached it (ezlogs.signature_current)
                                 ezlogs.trigger_args(argv[1:6] || ezlogs.signature_1_6_2(target))))
     AND NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname LIKE 'ezlogs\_capture%' AND tgname <> trig_name
                      AND tgrelid = target AND tgparentid = 0) THEN
    RETURN true;
  END IF;
  PERFORM ezlogs.detach(target);
  EXECUTE format('CREATE TRIGGER %I AFTER INSERT OR UPDATE OR DELETE ON %s '
                 'FOR EACH ROW EXECUTE FUNCTION ezlogs.capture_row(%s)', trig_name, target,
                 (SELECT string_agg(quote_literal(a), ', ' ORDER BY n) FROM unnest(argv) WITH ORDINALITY AS u(a, n)));
  RETURN true;
END;
$$;

-- For people: record a table again (also one ezlogs.skipped() leaves out by name).
CREATE OR REPLACE FUNCTION ezlogs.track(target regclass) RETURNS boolean
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = ezlogs, pg_temp
AS $$
BEGIN
  DELETE FROM ezlogs.excluded WHERE table_oid = target;
  INSERT INTO ezlogs.tracked (table_oid) VALUES (target) ON CONFLICT DO NOTHING;
  RETURN ezlogs.attach(target, by_person => true);
END;
$$;

-- For people: name a table's rows by one of its columns, for a table with no name, title, number
-- or label column (those already name rows): select ezlogs.name_records('public.<table>', '<column>');
-- (for example ('public.invoices', 'reference')). A NULL column goes back to the default. Refuses a
-- table or column that doesn't exist, and a column named like a secret (never sent, so it can't
-- name anything). Safe in a migration, one IF block per table:
--   DO $$ BEGIN IF to_regprocedure('ezlogs.name_records(text,text)') IS NOT NULL
--     AND to_regclass('public.<table>') IS NOT NULL THEN
--     PERFORM ezlogs.name_records('public.<table>', '<column>'); END IF; END $$;
CREATE OR REPLACE FUNCTION ezlogs.name_records(target text, column_name text) RETURNS text
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = ezlogs, pg_temp
AS $$
DECLARE
  t   regclass := to_regclass(target);
  rel pg_class%ROWTYPE;
BEGIN
  IF t IS NULL THEN
    RAISE EXCEPTION 'ezlogs.name_records: there is no table %', target
      USING HINT = 'Write it as schema.table, for example ''public.invoices''.';
  END IF;
  SELECT * INTO rel FROM pg_class WHERE oid = t;
  -- The tables EZLogs records (as ezlogs.attach): the app's own, in public, never one partition.
  IF rel.relnamespace <> 'public'::regnamespace OR rel.relkind NOT IN ('r', 'p') OR rel.relispartition THEN
    RAISE EXCEPTION 'ezlogs.name_records: % is not one of the app''s tables EZLogs records (a table in public)', t;
  END IF;
  IF column_name IS NULL THEN
    DELETE FROM ezlogs.record_names WHERE table_oid = t;
    PERFORM ezlogs.refresh_record_names();
    PERFORM ezlogs.attach(t);
    RETURN format('%s rows are named by their default columns again (name, title, number, label)', t);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_attribute
                  WHERE attrelid = t AND attname = column_name AND attnum > 0 AND NOT attisdropped) THEN
    RAISE EXCEPTION 'ezlogs.name_records: % has no column %', t, column_name;
  END IF;
  -- EZLogs takes plain names only (letters, digits, _), so a setting never silently names nothing.
  IF rel.relname !~ '^[A-Za-z_][A-Za-z0-9_$]{0,62}$' OR column_name !~ '^[A-Za-z_][A-Za-z0-9_$]{0,62}$' THEN
    RAISE EXCEPTION 'ezlogs.name_records: EZLogs names rows only by a plain table and column name (letters, digits and _)';
  END IF;
  IF ezlogs.is_sensitive_key(column_name) OR ezlogs.is_one_time_code_column(rel.relname, column_name) THEN
    RAISE EXCEPTION 'ezlogs.name_records: % is named like a secret, so EZLogs never receives it and it can''t name rows', column_name;
  END IF;
  IF ezlogs.is_personal_column(column_name, t::text) THEN
    RAISE EXCEPTION 'ezlogs.name_records: % holds personal data (a phone, an address, …), which never leaves the database, so it can''t name rows', column_name;
  END IF;
  INSERT INTO ezlogs.record_names (table_oid, column_name) VALUES (t, column_name)
    ON CONFLICT (table_oid) DO UPDATE SET column_name = EXCLUDED.column_name;
  PERFORM ezlogs.refresh_record_names();
  PERFORM ezlogs.attach(t); -- an update always carries the name column
  RETURN format('%s rows are named by %s', t, column_name);
END;
$$;

-- {"public.invoices": "number"}, for the tables that still exist (at most 200).
CREATE OR REPLACE FUNCTION ezlogs.record_names_json() RETURNS jsonb
  LANGUAGE sql STABLE
  SECURITY DEFINER
  SET search_path = ezlogs, pg_temp
AS $$
  SELECT COALESCE(jsonb_object_agg(k, v), '{}'::jsonb) FROM (
    SELECT n.nspname || '.' || c.relname AS k, r.column_name AS v
      FROM ezlogs.record_names r
      JOIN pg_class c ON c.oid = r.table_oid
      JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE NOT ezlogs.is_personal_column(r.column_name, c.relname)   -- chosen before 1.6.0: never sent now
     ORDER BY 1 LIMIT 200) named;
$$;

-- Copy the names to ezlogs.state (by current table name: a rename is a schema change, which
-- refreshes them). Never called while the app writes.
CREATE OR REPLACE FUNCTION ezlogs.refresh_record_names() RETURNS void
  LANGUAGE sql
  SECURITY DEFINER
  SET search_path = ezlogs, pg_temp
AS $$
  UPDATE ezlogs.state SET record_names = ezlogs.record_names_json() WHERE one;
$$;

-- For people: leave a table's noisy columns out (a heartbeat such as last_seen_at), never sent;
-- an update that changed only these is not recorded. select ezlogs.ignore_columns('public.profiles',
-- ARRAY['last_seen_at']); an empty array or NULL forgets the setting. Safe in a migration, guarded
-- like name_records. Refuses a table EZLogs doesn't record or a column it doesn't have.
CREATE OR REPLACE FUNCTION ezlogs.ignore_columns(target text, column_names text[]) RETURNS text
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = ezlogs, pg_temp
AS $$
DECLARE
  t       regclass := to_regclass(target);
  rel     pg_class%ROWTYPE;
  missing text;
BEGIN
  IF t IS NULL THEN
    RAISE EXCEPTION 'ezlogs.ignore_columns: there is no table %', target
      USING HINT = 'Write it as schema.table, for example ''public.profiles''.';
  END IF;
  SELECT * INTO rel FROM pg_class WHERE oid = t;
  IF rel.relnamespace <> 'public'::regnamespace OR rel.relkind NOT IN ('r', 'p') OR rel.relispartition THEN
    RAISE EXCEPTION 'ezlogs.ignore_columns: % is not one of the app''s tables EZLogs records (a table in public)', t;
  END IF;
  IF array_position(column_names, NULL) IS NOT NULL THEN
    RAISE EXCEPTION 'ezlogs.ignore_columns: a column name is missing (NULL) in the list';
  END IF;
  IF COALESCE(cardinality(column_names), 0) = 0 THEN
    DELETE FROM ezlogs.ignored_columns WHERE table_oid = t;
    PERFORM ezlogs.attach(t);
    RETURN format('%s: no columns left out', t);
  END IF;
  SELECT c INTO missing FROM unnest(column_names) c
   WHERE NOT EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid = t AND attname = c AND attnum > 0 AND NOT attisdropped)
   LIMIT 1;
  IF missing IS NOT NULL THEN
    RAISE EXCEPTION 'ezlogs.ignore_columns: % has no column %', t, missing;
  END IF;
  SELECT a.attname INTO missing
    FROM pg_index i JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = ANY(i.indkey)
   WHERE i.indrelid = t AND i.indisprimary AND a.attname = ANY(column_names)
   LIMIT 1;
  IF missing IS NOT NULL THEN
    RAISE EXCEPTION 'ezlogs.ignore_columns: % is part of the primary key of %, which names each row, so it can''t be left out', missing, t;
  END IF;
  INSERT INTO ezlogs.ignored_columns (table_oid, columns) VALUES (t, column_names)
    ON CONFLICT (table_oid) DO UPDATE SET columns = EXCLUDED.columns;
  PERFORM ezlogs.attach(t);
  RETURN format('%s: leaving out %s', t, array_to_string(column_names, ', '));
END;
$$;

-- For people: stop recording a table, for good (until ezlogs.track). Survives renames.
CREATE OR REPLACE FUNCTION ezlogs.untrack(target regclass) RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = ezlogs, pg_temp
AS $$
BEGIN
  INSERT INTO ezlogs.excluded (table_oid) VALUES (target) ON CONFLICT DO NOTHING;
  DELETE FROM ezlogs.tracked WHERE table_oid = target;
  PERFORM ezlogs.detach(target);
END;
$$;

-- Track every public table (new ones, and ones whose columns changed). Runs at connect, on
-- schema changes, and from the flush job at most every 10 minutes. Nothing before connect().
-- Supabase's own tables (accounts, sessions, files), each when it exists. Called by connect and by
-- reconcile, so re-applying this file to upgrade also adds a table a newer version reads.
CREATE OR REPLACE FUNCTION ezlogs.attach_platform() RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = ezlogs, pg_temp
  -- A trigger waits for its table's lock at most this long, then the table is retried later: while it
  -- waits, sign-ins and uploads queue behind it (1.7.0: was 2 s).
  SET lock_timeout = '100ms'
AS $$
BEGIN
  -- Each table on its own: one that can't be tracked now never undoes the others.
  BEGIN
    IF to_regclass('auth.sessions') IS NOT NULL
       AND has_table_privilege('auth.sessions', 'TRIGGER')
       AND NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'ezlogs_capture' AND tgrelid = 'auth.sessions'::regclass) THEN
      -- People already signed in keep their session for weeks: send the newest sessions once (id and
      -- user only, at most 20,000). Read before any trigger here exists (1.7.0: this came after
      -- auth.users' trigger, whose lock made sign-ins wait for the read), so the read holds up no
      -- sign-in; the triggers' locks then last until the caller commits (well under a second). A
      -- sign-in that commits between the read and the trigger is missed: that person is named again
      -- from their next sign-in.
      INSERT INTO ezlogs.outbox (schema_name, table_name, op, old_row, new_row, resource_id)
      SELECT 'auth', 'sessions', 'INSERT', NULL,
             jsonb_strip_nulls(jsonb_build_object('id', se.id, 'user_id', se.user_id, 'created_at', se.created_at)), se.id::text
        FROM auth.sessions se
       ORDER BY se.created_at DESC NULLS LAST
       LIMIT 20000;
      CREATE TRIGGER ezlogs_capture AFTER INSERT ON auth.sessions
        FOR EACH ROW EXECUTE FUNCTION ezlogs.capture_auth_session();
    END IF;
  EXCEPTION WHEN others THEN
    RAISE WARNING '[ezlogs] could not track auth.sessions now (retried later): %', SQLERRM;
  END;
  BEGIN
    IF to_regclass('auth.users') IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'ezlogs_capture' AND tgrelid = 'auth.users'::regclass) THEN
      CREATE TRIGGER ezlogs_capture AFTER INSERT OR UPDATE OR DELETE ON auth.users
        FOR EACH ROW EXECUTE FUNCTION ezlogs.capture_auth_user();
    END IF;
  EXCEPTION WHEN others THEN
    RAISE WARNING '[ezlogs] could not track auth.users now (retried later): %', SQLERRM;
  END;
  BEGIN
    -- Only while a new account waits for its entry (the setting above): every other entry (sign-ins, token
    -- refreshes) skips the function call.
    IF to_regclass('auth.audit_log_entries') IS NOT NULL
       AND has_table_privilege('auth.audit_log_entries', 'TRIGGER')
       AND NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'ezlogs_capture' AND tgrelid = 'auth.audit_log_entries'::regclass) THEN
      CREATE TRIGGER ezlogs_capture AFTER INSERT ON auth.audit_log_entries
        FOR EACH ROW WHEN (current_setting('ezlogs.new_account', true) LIKE '% unknown')
        EXECUTE FUNCTION ezlogs.capture_account_origin();
    END IF;
  EXCEPTION WHEN others THEN
    RAISE WARNING '[ezlogs] could not read who made accounts now (retried later): %', SQLERRM;
  END;
  BEGIN
    IF to_regclass('storage.objects') IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'ezlogs_capture' AND tgrelid = 'storage.objects'::regclass) THEN
      CREATE TRIGGER ezlogs_capture AFTER INSERT OR UPDATE OR DELETE ON storage.objects
        FOR EACH ROW EXECUTE FUNCTION ezlogs.capture_storage_object();
    END IF;
  EXCEPTION WHEN others THEN
    RAISE WARNING '[ezlogs] could not track storage.objects now (retried later): %', SQLERRM;
  END;
END;
$$;

-- A name column's value as EZLogs names a row by it (EventIngest::PostgresRows#display_name_for):
-- a string or a number, trimmed, never empty; at most 120 characters.
CREATE OR REPLACE FUNCTION ezlogs.name_value(v jsonb) RETURNS text
  LANGUAGE sql IMMUTABLE
  SET search_path = ezlogs, pg_temp
AS $$
  SELECT CASE WHEN jsonb_typeof(v) IN ('string', 'number') THEN NULLIF(left(btrim(v #>> '{}'), 120), '') END
$$;

-- A table of people or of the accounts they belong to, by its name (whole, or its last word:
-- team_members), singular: the person, tenant and person-role nouns (recipients, invitees,
-- approvers, parents: 1.6.4). The server's RecordNameSnapshot::PEOPLE_TABLE_NOUNS is the same list
-- (a server spec keeps them the same) and drops these names from any install, older ones too.
CREATE OR REPLACE FUNCTION ezlogs.people_table(table_name text) RETURNS boolean
  LANGUAGE sql IMMUTABLE
  SET search_path = ezlogs, pg_temp
AS $$
  SELECT EXISTS (SELECT 1 FROM unnest(ARRAY[table_name, regexp_replace(table_name, '^.*_', '')]) n
                  WHERE left(ezlogs.numbered_norm(n), -6)
                        ~ '^(user|owner|author|creator|assignee|reporter|account|company|tenant|organization|org|team|workspace|member|customer|client|profile|person|contact|employee|recipient|invitee|inviter|sender|approver|reviewer|requester|actor|parent|people)$')
$$;

-- Once per install (1.5.4), from the flush job after connect: the names of rows that existed before
-- the install. Names are otherwise learned only from captured changes, so a row nobody changes
-- since (a class) stays unnamed where another row points at it ("Created booking #67ab…").
-- What leaves: for each tracked table another app table points at by a foreign key, its rows' key
-- and the value of the one column EZLogs names its rows by (the same choice as the server:
-- ezlogs.name_records, else name, title, number, label, <record>number), nothing else.
-- Left out: a table with one row per sign-in account (a foreign key to auth.users on a column that
-- is unique on its own: profiles.id, athletes.user_id UNIQUE; a created_by is not), one named like
-- people or the accounts they belong to (members, customers, team_members, companies:
-- ezlogs.people_table), or with a column of a person's name, e-mail or phone; a table a person
-- untracked (ezlogs.untrack). A name list can't recognise every table of people: untrack one. Never a column
-- named like a secret or one a person left out.
-- Bounded: the 1,000 rows with the highest keys per table (read backwards through the primary key
-- index: newest for a serial key), 10,000 in all (about 2 MB queued, well under the outbox's 10 MB
-- floor), small tables first, so the most tables are named in full. Sent as outbox rows
-- (schema 'ezlogs', table 'record_names'), which EZLogs stores as names, never as changes.
CREATE OR REPLACE FUNCTION ezlogs.send_record_names() RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = ezlogs, pg_temp
AS $$
DECLARE
  t      record;
  pk     text;
  names  text;
  room    int := 10000 - (SELECT COALESCE(sum(row_count), 0) FROM ezlogs.names_sent);
  n       int;
  pending boolean := false;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM ezlogs.state WHERE one AND connected_at IS NOT NULL AND names_sent_at IS NULL
                                               AND capture_paused_at IS NULL) THEN
    RETURN;
  END IF;
  FOR t IN SELECT c.oid::regclass AS rel, c.relname FROM pg_class c
            WHERE c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r', 'p') AND NOT c.relispartition
              AND (NOT ezlogs.skipped(c.relname) OR EXISTS (SELECT 1 FROM ezlogs.tracked k WHERE k.table_oid = c.oid))
              AND NOT EXISTS (SELECT 1 FROM ezlogs.excluded e WHERE e.table_oid = c.oid)
              AND NOT EXISTS (SELECT 1 FROM ezlogs.names_sent d WHERE d.table_oid = c.oid)
              AND EXISTS (SELECT 1 FROM pg_constraint f JOIN pg_class r ON r.oid = f.conrelid
                           WHERE f.contype = 'f' AND f.confrelid = c.oid AND f.conrelid <> c.oid
                             AND r.relnamespace = 'public'::regnamespace)
              AND NOT ezlogs.people_table(c.relname)
              AND NOT ezlogs.is_personal_table(c.relname)   -- a list of phones or addresses: named by them (1.6.0)
              -- one row per sign-in account: a foreign key to auth.users on a column unique on its own
              AND NOT EXISTS (SELECT 1 FROM pg_constraint f JOIN pg_index i ON i.indrelid = f.conrelid AND i.indisunique
                               WHERE f.contype = 'f' AND f.conrelid = c.oid AND f.confrelid = to_regclass('auth.users')
                                 AND i.indnkeyatts = 1 AND f.conkey = ARRAY[i.indkey[0]])
              AND NOT EXISTS (SELECT 1 FROM pg_attribute a WHERE a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
                               AND ezlogs.name_norm(a.attname) ~ '(firstname|lastname|fullname|givenname|familyname|displayname|email|phone)')
            ORDER BY greatest(c.reltuples, 0), c.oid
  LOOP
    EXIT WHEN room <= 0;
    BEGIN
      pk := NULL;
      SELECT a.attname INTO pk
        FROM pg_index i JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = ANY(i.indkey)
       WHERE i.indrelid = t.rel AND i.indisprimary AND array_length(i.indkey, 1) = 1;
      IF pk IS NULL OR ezlogs.is_sensitive_key(pk) OR ezlogs.is_one_time_code_column(t.relname, pk) THEN
        INSERT INTO ezlogs.names_sent VALUES (t.rel, 0);
        CONTINUE;
      END IF;
      -- The name columns in the server's order: the one set with name_records, then name, title,
      -- number, label, <record>number (any case or underscores).
      SELECT string_agg(format('ezlogs.name_value(to_jsonb(%I))', a.attname),
                        ', ' ORDER BY CASE WHEN a.attname = r.column_name THEN 0
                                           ELSE array_position(ARRAY['name', 'title', 'number', 'label', ezlogs.numbered_norm(t.relname)],
                                                               ezlogs.name_norm(a.attname)) END, a.attnum)
        INTO names
        FROM pg_attribute a LEFT JOIN ezlogs.record_names r ON r.table_oid = t.rel
       WHERE a.attrelid = t.rel AND a.attnum > 0 AND NOT a.attisdropped AND a.attname <> pk
         AND NOT ezlogs.is_sensitive_key(a.attname)
         AND NOT ezlogs.is_one_time_code_column(t.relname, a.attname)
         AND NOT ezlogs.is_personal_column(a.attname, t.relname)   -- a phone or an address never names a row (1.6.0)
         AND NOT a.attname = ANY(COALESCE((SELECT columns FROM ezlogs.ignored_columns WHERE table_oid = t.rel), '{}'))
         AND (ezlogs.name_norm(a.attname) IN ('name', 'title', 'number', 'label', ezlogs.numbered_norm(t.relname))
              OR a.attname = r.column_name);
      IF names IS NULL THEN
        INSERT INTO ezlogs.names_sent VALUES (t.rel, 0);
        CONTINUE;
      END IF;
      EXECUTE format('INSERT INTO ezlogs.outbox (schema_name, table_name, op, new_row, resource_id) '
                     'SELECT ''ezlogs'', ''record_names'', ''INSERT'', jsonb_build_object(''table'', %L, ''id'', s.id, ''name'', s.name), s.id '
                     'FROM (SELECT %I::text AS id, COALESCE(%s) AS name FROM %s ORDER BY %I DESC LIMIT %s) s '
                     'WHERE s.name IS NOT NULL AND length(s.id) <= 200',
                     t.relname, pk, names, t.rel, pk, least(1000, room));
      GET DIAGNOSTICS n = ROW_COUNT;
      room := room - n;
      INSERT INTO ezlogs.names_sent VALUES (t.rel, n);
    EXCEPTION
      WHEN lock_not_available THEN
        -- Locked by a migration right now: tried again at the next reconcile.
        pending := true;
      WHEN others THEN
        RAISE WARNING '[ezlogs] could not read the names of % (left unnamed): %', t.rel, SQLERRM;
        INSERT INTO ezlogs.names_sent VALUES (t.rel, 0) ON CONFLICT DO NOTHING;
    END;
  END LOOP;
  IF NOT pending THEN
    UPDATE ezlogs.state SET names_sent_at = now() WHERE one;
  END IF;
END;
$$;

-- Capture functions (cap_<oid>_*) whose table is gone: at most 100 per call.
CREATE OR REPLACE FUNCTION ezlogs.drop_orphan_captures() RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = ezlogs, pg_temp
AS $$
DECLARE
  f regprocedure;
BEGIN
  -- Only functions no trigger uses (whatever table or oid their name mentions: a restore can
  -- change oids), each on its own: one that can't be dropped never stops the others or the job.
  FOR f IN SELECT p.oid::regprocedure FROM pg_proc p
            WHERE p.pronamespace = 'ezlogs'::regnamespace AND p.proname ~ '^cap_[0-9]+_(ins|upd|del)'
              AND NOT EXISTS (SELECT 1 FROM pg_trigger t WHERE t.tgfoid = p.oid)
            LIMIT 100 LOOP
    BEGIN
      EXECUTE format('DROP FUNCTION IF EXISTS %s', f);
    EXCEPTION WHEN others THEN
      RAISE WARNING '[ezlogs] could not remove % (retried later): %', f, SQLERRM;
    END;
  END LOOP;
END;
$$;

CREATE OR REPLACE FUNCTION ezlogs.reconcile() RETURNS int
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = ezlogs, pg_temp
AS $$
DECLARE
  t       regclass;
  n       int := 0;
  pending boolean := false;
  prev_timeout text := current_setting('lock_timeout');
BEGIN
  IF NOT ezlogs.connected() THEN
    RETURN 0;
  END IF;
  PERFORM ezlogs.keep_tail();   -- an install that found the outbox busy (1.6.3)
  -- Once per install (1.5.4); its own block, so it never stops tables being attached.
  BEGIN
    PERFORM ezlogs.send_record_names();
  EXCEPTION WHEN others THEN
    RAISE WARNING '[ezlogs] could not send record names (retried later): %', SQLERRM;
  END;
  -- At most 10 tables (re)attached per run, each holding its lock only until this run commits,
  -- so an install or an upgrade on a large schema never blocks the app's writes for long; the
  -- rest wait for the next run (5 seconds later).
  FOR t IN SELECT c.oid::regclass FROM pg_class c
            WHERE c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r', 'p') AND NOT c.relispartition
            ORDER BY c.oid
  LOOP
    IF n >= 10 THEN
      pending := true;
      EXIT;
    END IF;
    BEGIN
      -- Only a table this run now holds a lock on counts (its triggers were made again): a body-only
      -- refresh after an upgrade (CREATE OR REPLACE, ezlogs.attach) locks nothing and is not limited.
      IF ezlogs.attach_needed(t) AND ezlogs.attach(t)
         AND EXISTS (SELECT 1 FROM pg_locks WHERE pid = pg_backend_pid() AND locktype = 'relation' AND relation = t
                      AND mode IN ('ShareRowExclusiveLock', 'AccessExclusiveLock') AND granted) THEN
        n := n + 1;
      END IF;
    EXCEPTION WHEN others THEN
      -- A busy table (its lock not taken in 100 ms): tried again next run, 5 seconds later.
      pending := true;
      RAISE WARNING '[ezlogs] could not track % now (retried later): %', t, SQLERRM;
    END;
  END LOOP;
  -- A table attached as a partition after it was tracked on its own: its parent's trigger covers it.
  -- Dropping a trigger locks the table: wait at most 100 ms, else next run.
  PERFORM set_config('lock_timeout', '100ms', true);
  FOR t IN SELECT DISTINCT tg.tgrelid::regclass FROM pg_trigger tg JOIN pg_class c ON c.oid = tg.tgrelid
            WHERE c.relispartition AND tg.tgname LIKE 'ezlogs\_capture%' AND tg.tgparentid = 0 LIMIT 10 LOOP
    BEGIN
      PERFORM ezlogs.detach(t);
    EXCEPTION WHEN others THEN
      RAISE WARNING '[ezlogs] could not update % now (retried later): %', t, SQLERRM;
    END;
  END LOOP;
  PERFORM set_config('lock_timeout', prev_timeout, true);
  -- Capture functions left by dropped tables (their triggers went with the table).
  PERFORM ezlogs.drop_orphan_captures();
  -- The outbox's cap: 5% of the database, between 10 MB (so a small app rides out a short outage)
  -- and 50 MB.
  UPDATE ezlogs.state
     SET last_reconciled = CASE WHEN pending THEN NULL ELSE now() END,
         outbox_cap_bytes = greatest(10485760, least(52428800, pg_database_size(current_database()) / 20))
   WHERE one;
  -- Supabase's own tables last (1.7.0), and only in a run that locked none of the app's tables: a
  -- trigger made here holds its table's lock (sign-ins, uploads) until this run commits, a moment
  -- later, and its sessions read never runs while the app's tables are held.
  IF n = 0 THEN
    PERFORM ezlogs.attach_platform();
  ELSIF NOT pending THEN
    UPDATE ezlogs.state SET last_reconciled = NULL WHERE one;   -- the next run does it
  END IF;
  -- A database installed before 1.7.0: tx_marks made unlogged, last, so captures skip (never wait)
  -- only for the moment until this run commits.
  PERFORM ezlogs.unlog_marks();
  RETURN n;
END;
$$;

-- Whether a table's triggers are missing or out of date (a cheap catalog check, before attach
-- builds anything): no EZLogs trigger yet, ones made for another shape of the table, or a capture
-- function made by another version (ezlogs.attach then replaces only its body).
CREATE OR REPLACE FUNCTION ezlogs.attach_needed(target regclass) RETURNS boolean
  LANGUAGE sql STABLE
  SET search_path = ezlogs, pg_temp
AS $$
  SELECT NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = target AND tgname LIKE 'ezlogs\_capture%')
      OR EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = target AND tgname LIKE 'ezlogs\_capture%'
                  AND position(convert_to(ezlogs.table_signature(target), 'UTF8') in tgargs) = 0
                  AND position(convert_to(ezlogs.signature_1_6_2(target), 'UTF8') in tgargs) = 0)
      OR EXISTS (SELECT 1 FROM pg_trigger t JOIN pg_proc f ON f.oid = t.tgfoid
                  WHERE t.tgrelid = target AND t.tgname LIKE 'ezlogs\_capture%' AND f.proname ~ '^cap_'
                    AND f.prosrc NOT LIKE '-- ezlogs capture ' || ezlogs.version() || E'\n%')
$$;

-- Attach (or refresh) every table: through the flush job when pg_cron is there (10 tables per run,
-- never a long lock), else here and now.
CREATE OR REPLACE FUNCTION ezlogs.queue_reconcile() RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = ezlogs, pg_temp
AS $$
DECLARE
  i int;
BEGIN
  IF NOT ezlogs.connected() THEN
    RETURN;
  END IF;
  UPDATE ezlogs.state SET last_reconciled = NULL WHERE one;
  IF to_regclass('cron.job') IS NOT NULL THEN
    PERFORM ezlogs.ensure_flush_job();
  ELSE
    FOR i IN 1..1000 LOOP
      PERFORM ezlogs.reconcile();
      EXIT WHEN (SELECT last_reconciled IS NOT NULL FROM ezlogs.state WHERE one);
    END LOOP;
  END IF;
END;
$$;

-- New and altered tables are tracked as soon as the migration creates them.
CREATE OR REPLACE FUNCTION ezlogs.on_ddl() RETURNS event_trigger
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = ezlogs, pg_temp
AS $$
DECLARE
  r      record;
  missed boolean := false;
BEGIN
  IF NOT ezlogs.connected() THEN
    RETURN;
  END IF;
  -- ALTER TABLE ... RENAME COLUMN reports a 'table column' (objid is still the table): 1.5.3.
  -- A new INHERITS child re-attaches its parents too (they move to row capture, ezlogs.in_inheritance).
  FOR r IN SELECT DISTINCT t.objid FROM pg_event_trigger_ddl_commands() d
            CROSS JOIN LATERAL (SELECT d.objid UNION
                                SELECT i.inhparent FROM pg_inherits i JOIN pg_class c ON c.oid = i.inhrelid
                                 WHERE i.inhrelid = d.objid AND NOT c.relispartition) t
            WHERE d.command_tag IN ('CREATE TABLE', 'ALTER TABLE', 'CREATE TABLE AS', 'SELECT INTO')
              AND d.object_type IN ('table', 'table column') AND d.schema_name = 'public'
  LOOP
    -- Each table on its own: a busy parent (its lock not taken in 100 ms) never undoes its new child.
    BEGIN
      PERFORM ezlogs.attach(r.objid::regclass);
    EXCEPTION WHEN others THEN
      missed := true;
      RAISE WARNING '[ezlogs] could not track % now (retried in a few seconds): %', r.objid::regclass, SQLERRM;
    END;
  END LOOP;
  -- What was missed is attached by the flush job's next run (5 seconds), not in 10 minutes.
  IF missed THEN
    BEGIN
      UPDATE ezlogs.state SET last_reconciled = NULL WHERE one;
      PERFORM ezlogs.ensure_flush_job();
    EXCEPTION WHEN others THEN
      RAISE WARNING '[ezlogs] could not ask for a retry (the flush job picks it up later): %', SQLERRM;
    END;
  END IF;
  -- A renamed table keeps its name setting under its new name. Its own block: a failure here
  -- never undoes the tracking above.
  BEGIN
    IF EXISTS (SELECT 1 FROM ezlogs.record_names) THEN
      PERFORM ezlogs.refresh_record_names();
    END IF;
  EXCEPTION WHEN others THEN
    RAISE WARNING '[ezlogs] could not refresh record names (the next name_records does): %', SQLERRM;
  END;
EXCEPTION WHEN others THEN
  RAISE WARNING '[ezlogs] could not track a new table (it is picked up later): %', SQLERRM;
END;
$$;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_event_trigger WHERE evtname = 'ezlogs_track_tables') THEN
    CREATE EVENT TRIGGER ezlogs_track_tables ON ddl_command_end EXECUTE FUNCTION ezlogs.on_ddl();
  END IF;
EXCEPTION WHEN others THEN
  -- Not every host lets this role create event triggers; the flush job's reconcile covers it.
  RAISE NOTICE '[ezlogs] event trigger not available (%); new tables are picked up by the flush job', SQLERRM;
END $$;

-- ---------------------------------------------------------------------------------------
-- Shipping
-- ---------------------------------------------------------------------------------------

-- Post one batch of unsent rows: oldest first, read through the unsent index only, up to 500
-- rows and 48 KB of row data. pg_net (0.20) stalls on request bodies over ~64 KB (it sends the
-- first 64 KB and waits until the timeout), so posts stay well under that. A transaction
-- bigger than one post spans several; EZLogs joins its rows. The caller holds the state row.
-- The personal columns of each table among the rows a post sends: {table: [columns]}. Each
-- distinct column is checked once per post, not once per row.
CREATE OR REPLACE FUNCTION ezlogs.personal_map(ids bigint[]) RETURNS jsonb
  LANGUAGE plpgsql STABLE
  SET search_path = ezlogs, pg_temp
AS $$
BEGIN
  RETURN COALESCE((
    SELECT jsonb_object_agg(t, to_jsonb(ezlogs.personal_columns(t, keys)))
      FROM (SELECT x.table_name AS t, array_agg(DISTINCT x.k) AS keys
              FROM (SELECT o.table_name, k
                      FROM (SELECT table_name, schema_name, old_row, new_row, bulk FROM ezlogs.outbox
                             WHERE id = ANY(ids)) o
                      CROSS JOIN LATERAL jsonb_object_keys(
                        CASE WHEN jsonb_typeof(o.new_row) = 'object' THEN o.new_row ELSE '{}' END
                        || CASE WHEN jsonb_typeof(o.old_row) = 'object' THEN o.old_row ELSE '{}' END
                        || CASE WHEN jsonb_typeof(o.bulk -> 'columns') = 'object' THEN o.bulk -> 'columns' ELSE '{}' END) k
                     WHERE o.schema_name <> 'ezlogs') x
             GROUP BY x.table_name) y), '{}'::jsonb);
END;
$$;

-- One outbox row as it is posted. personal: {table: [its personal columns]} for the rows being sent
-- (ezlogs.personal_map).
CREATE OR REPLACE FUNCTION ezlogs.row_json(o ezlogs.outbox, personal jsonb) RETURNS jsonb
  LANGUAGE sql STABLE
  SET search_path = ezlogs, pg_temp
AS $$
  -- Personal values are masked here, as the row leaves (ezlogs.mask_personal_pair); a pre-install
  -- record name (schema ezlogs) is already a name, never a personal column (ezlogs.send_record_names).
  SELECT jsonb_build_object(
    'id', o.id, 'schema', o.schema_name, 'table', o.table_name, 'op', o.op,
    'old', p.old_out, 'new', p.new_out, 'resource_id', o.resource_id,
    'claims', o.claims, 'correlation_id', o.correlation_id, 'txid', o.txid,
    'tx_started_at', o.tx_started_at, 'captured_at', o.captured_at)
    || CASE WHEN o.row_count IS NOT NULL THEN jsonb_build_object('row_count', o.row_count, 'bulk', ezlogs.mask_personal_bulk(o.bulk, c.pcols)) ELSE '{}'::jsonb END
    FROM (SELECT ARRAY(SELECT jsonb_array_elements_text(COALESCE(personal -> o.table_name, '[]'))) AS pcols) c
    CROSS JOIN LATERAL ezlogs.mask_personal_pair(o.old_row, o.new_row, c.pcols) p
   WHERE o.schema_name <> 'ezlogs'
  UNION ALL
  SELECT jsonb_build_object(
    'id', o.id, 'schema', o.schema_name, 'table', o.table_name, 'op', o.op,
    'old', o.old_row, 'new', o.new_row, 'resource_id', o.resource_id,
    'claims', o.claims, 'correlation_id', o.correlation_id, 'txid', o.txid,
    'tx_started_at', o.tx_started_at, 'captured_at', o.captured_at)
   WHERE o.schema_name = 'ezlogs'
$$;

-- A row's size as captured, to choose how many rows a post takes before any is serialised (its
-- sent form, masked, is about the same; send_batch checks the post itself). Never sent.
CREATE OR REPLACE FUNCTION ezlogs.row_bytes(o ezlogs.outbox) RETURNS int
  LANGUAGE sql STABLE
  SET search_path = ezlogs, pg_temp
AS $$
  SELECT 200 + octet_length(COALESCE(o.old_row::text, '')) + octet_length(COALESCE(o.new_row::text, ''))
       + octet_length(COALESCE(o.claims::text, '')) + octet_length(COALESCE(o.bulk::text, ''))
       + octet_length(COALESCE(o.resource_id, '')) + octet_length(COALESCE(o.correlation_id, ''))
$$;

-- 1.5.x's signature, for a send already running while this file is re-applied: masks too.
CREATE OR REPLACE FUNCTION ezlogs.row_json(o ezlogs.outbox) RETURNS jsonb
  LANGUAGE sql STABLE
  SET search_path = ezlogs, pg_temp
AS $$
  SELECT ezlogs.row_json(o, ezlogs.personal_map(ARRAY[o.id]))
$$;

-- max_rows: at most this many rows (the flush job 500; a commit fewer, ezlogs.ship_at_commit).
DROP FUNCTION IF EXISTS ezlogs.send_batch();
CREATE OR REPLACE FUNCTION ezlogs.send_batch(max_rows int DEFAULT 500) RETURNS int
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = ezlogs, pg_temp
AS $$
DECLARE
  st      ezlogs.state%ROWTYPE;
  key     text;
  ids     bigint[];
  payload jsonb;
  rid     bigint;
  names   jsonb;
  personal jsonb;
BEGIN
  SELECT * INTO st FROM ezlogs.state WHERE one;
  IF st.connected_at IS NULL OR (st.paused_until IS NOT NULL AND st.paused_until > clock_timestamp()) THEN
    RETURN 0;
  END IF;
  SELECT decrypted_secret INTO key FROM vault.decrypted_secrets WHERE name = 'ezlogs_ingest_key' LIMIT 1;
  IF key IS NULL THEN
    RETURN 0;
  END IF;

  -- The names ride in every post (read from state, already loaded): their bytes come out of the
  -- rows' 48 KB. When even the oldest row fits only alone, that post goes without names.
  names := st.record_names;
  LOOP
    SELECT array_agg(id ORDER BY id) INTO ids FROM (
      SELECT c.id, c.bytes, sum(c.bytes) OVER (ORDER BY c.id) AS running
        FROM (SELECT o.id, ezlogs.row_bytes(o) + 2 AS bytes
                FROM ezlogs.outbox o WHERE o.request_id IS NULL ORDER BY o.id LIMIT least(max_rows, 500)) c) s
     WHERE s.running <= 49152 - octet_length(names::text);
    EXIT WHEN ids IS NOT NULL OR names = '{}'::jsonb;
    names := '{}'::jsonb;
  END LOOP;
  IF ids IS NULL THEN
    -- The oldest row alone is over the limit (capture keeps rows under 41 KB, so only a row
    -- written by an older version can be): drop and count it rather than block everything.
    WITH gone AS (
      DELETE FROM ezlogs.outbox WHERE id = (SELECT id FROM ezlogs.outbox WHERE request_id IS NULL ORDER BY id LIMIT 1)
      RETURNING 1)
    UPDATE ezlogs.state SET dropped_total = dropped_total + (SELECT count(*) FROM gone) WHERE one;
    RETURN 0;
  END IF;

  -- Personal values are masked only for the rows this post sends. A masked value can be a few bytes
  -- longer than the one it hides: a post that grew past the limit sends half its rows (the rest
  -- wait for the next post).
  LOOP
    personal := ezlogs.personal_map(ids);
    SELECT jsonb_build_object(
             'install_id',   st.install_id,
             'version',      ezlogs.version(),
             'supabase_url', st.supabase_url,
             'dropped_rows', st.dropped_total,
             'names',        names,
             -- About how many wait (ids run in order; read from the unsent index, never counted).
             'waiting_rows', (SELECT COALESCE(max(id) - min(id) + 1, 0) FROM ezlogs.outbox WHERE request_id IS NULL),
             'capture_paused', CASE WHEN st.capture_paused_at IS NOT NULL
                                    THEN jsonb_build_object('since', st.capture_paused_at, 'reason', st.capture_paused_reason) END,
             'rows', jsonb_agg(ezlogs.row_json(o, personal) ORDER BY o.id))
      INTO payload
      FROM ezlogs.outbox o WHERE o.id = ANY(ids);
    EXIT WHEN octet_length(payload::text) <= 53248 OR (cardinality(ids) = 1 AND names = '{}'::jsonb);
    IF cardinality(ids) = 1 THEN
      names := '{}'::jsonb;   -- one row: try it without the names before giving up on it
    ELSE
      ids := ids[1:cardinality(ids) / 2];
    END IF;
  END LOOP;
  IF octet_length(payload::text) > 53248 THEN
    -- One row still over the limit once masked (a long json of tiny personal values): dropped and
    -- counted, as a row over the limit always was, rather than stall every post behind it.
    WITH gone AS (DELETE FROM ezlogs.outbox WHERE id = ids[1] RETURNING 1)
    UPDATE ezlogs.state SET dropped_total = dropped_total + (SELECT count(*) FROM gone) WHERE one;
    RETURN 0;
  END IF;

  SELECT net.http_post(
           url                  := ezlogs.endpoint(),
           body                 := payload,
           headers              := jsonb_build_object('Authorization', 'Bearer ' || key,
                                                      'Content-Type', 'application/json'),
           timeout_milliseconds := 10000)
    INTO rid;

  UPDATE ezlogs.outbox SET request_id = rid, sent_at = clock_timestamp() WHERE id = ANY(ids);
  UPDATE ezlogs.state SET last_sent_at = clock_timestamp() WHERE one;
  RETURN array_length(ids, 1);
END;
$$;

-- Whether the flush job is scheduled. cron.job is read only once it is known to exist: in one
-- expression (to_regclass(...) IS NOT NULL AND EXISTS (SELECT ... FROM cron.job)) Postgres resolves
-- the table before it evaluates anything, so a database without pg_cron failed there (1.7.3).
CREATE OR REPLACE FUNCTION ezlogs.flush_scheduled() RETURNS boolean
  LANGUAGE plpgsql STABLE
  SET search_path = ezlogs, pg_temp
AS $$
DECLARE
  found boolean;
BEGIN
  IF to_regclass('cron.job') IS NULL THEN
    RETURN false;
  END IF;
  EXECUTE 'SELECT EXISTS (SELECT 1 FROM cron.job WHERE jobname = ''ezlogs-flush'')' INTO found;
  RETURN found;
END;
$$;

-- The flush job exists only while rows wait or await confirmation. Scheduled only by the
-- transaction holding the state row, so writers never wait on each other here.
CREATE OR REPLACE FUNCTION ezlogs.ensure_flush_job() RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = ezlogs, pg_temp
AS $$
BEGIN
  IF to_regclass('cron.job') IS NULL OR ezlogs.flush_scheduled() THEN
    RETURN;
  END IF;
  PERFORM cron.schedule('ezlogs-flush', '5 seconds', 'SELECT ezlogs.flush()');
END;
$$;

-- Runs once per writing transaction, at commit (a deferred constraint trigger on the outbox).
-- Bounded: if no other transaction is shipping and a second has passed, post one batch (at
-- most 50 rows read in id order through the unsent index); then make sure the flush job
-- exists to confirm it. Never raises, never waits for a lock. A SERIALIZABLE transaction ships
-- nothing itself: its rows go with the next other write or a running flush job (an app whose
-- every write is SERIALIZABLE should run `select ezlogs.ensure_flush_job()` after writes).
CREATE OR REPLACE FUNCTION ezlogs.ship_at_commit() RETURNS trigger
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = ezlogs, pg_temp
  SET lock_timeout = '50ms'
AS $$
DECLARE
  st ezlogs.state%ROWTYPE;
BEGIN
  -- 1. The changes past the transaction's budget, one bulk row each (also in a SERIALIZABLE
  --    transaction), in their own block, so nothing that fails in step 2 can undo them. Only at
  --    commit (trigger depth 1): fired at once inside a capture (the app ran SET CONSTRAINTS ALL
  --    IMMEDIATE), the counts are not final, and are never written (rows stay counted, not sent).
  --    Writes only when something was counted, so it costs one subtransaction id only then.
  BEGIN
    IF pg_trigger_depth() = 1 THEN
      PERFORM ezlogs.write_overflow();
    END IF;
  EXCEPTION
    WHEN query_canceled THEN
      RETURN NULL;
    WHEN others THEN
      RAISE WARNING '[ezlogs] recording the counted changes failed: %', SQLERRM;
  END;
  -- Fired again by a mark written after shipping (ezlogs.count_overflow): step 1 was the point.
  IF current_setting('ezlogs.shipped_tx', true) = txid_current()::text THEN
    BEGIN
      DELETE FROM ezlogs.tx_marks WHERE txid = txid_current();
    EXCEPTION WHEN others THEN
      NULL;   -- a leftover mark is cleared by the flush job within a minute
    END;
    RETURN NULL;
  END IF;
  PERFORM set_config('ezlogs.shipped_tx', txid_current()::text, true);
  -- 2. Shipping: one subtransaction id, once per transaction, at its commit.
  BEGIN
    DELETE FROM ezlogs.tx_marks WHERE txid = txid_current();
    -- A SERIALIZABLE transaction would take on our reads as conflicts: leave its rows to the
    -- next writer or the flush job.
    IF current_setting('transaction_isolation') = 'serializable' THEN
      RETURN NULL;
    END IF;
    -- REPEATABLE READ (1.7.0): locking the state row, which changes every second, fails with a
    -- serialization error once it changed after this transaction began (it was caught, but the
    -- flush job was then never asked for, and the app got a warning). Only make sure the job runs.
    IF current_setting('transaction_isolation') <> 'read committed' THEN
      -- One committer at a time schedules it (never waiting on another's), silently: a conflict here
      -- is no concern of the app's (the next write or the running job covers it).
      BEGIN
        IF ezlogs.connected() AND pg_try_advisory_xact_lock(hashtext('ezlogs-flush-job')) THEN
          PERFORM ezlogs.ensure_flush_job();
        END IF;
      EXCEPTION WHEN others THEN
        NULL;
      END;
      RETURN NULL;
    END IF;
    SELECT * INTO st FROM ezlogs.state WHERE one FOR UPDATE SKIP LOCKED;
    IF NOT FOUND OR st.connected_at IS NULL THEN
      RETURN NULL;
    END IF;
    -- A capture failed in this transaction: re-attach tables on the next flush run.
    IF current_setting('ezlogs.capture_failed', true) = '1' AND st.last_reconciled IS NOT NULL THEN
      UPDATE ezlogs.state SET last_reconciled = NULL WHERE one;
    END IF;
    -- At most once a second, and a small post (1.7.0: up to 500 rows, tens of milliseconds on the
    -- commit that happened to ship, a sign-in perhaps): a backlog goes with the flush job.
    IF st.last_sent_at IS NULL OR st.last_sent_at < clock_timestamp() - interval '1 second' THEN
      PERFORM ezlogs.send_batch(50);
    END IF;
    PERFORM ezlogs.ensure_flush_job();
  EXCEPTION
    WHEN query_canceled THEN
      -- The app's own statement timeout firing during our part: give up our part, keep its commit.
      RETURN NULL;
    WHEN others THEN
      RAISE WARNING '[ezlogs] ship at commit failed (rows stay queued): %', SQLERRM;
  END;
  RETURN NULL;
END;
$$;

DO $$
DECLARE
  prev text := current_setting('lock_timeout');
BEGIN
  -- 1.5.0 ships once per transaction from ezlogs.tx_marks (one deferred event per transaction,
  -- not one per captured row). The 1.4.0 trigger on the outbox is removed if the outbox can be
  -- locked for a moment; if not, it stays harmlessly (shipping already runs once per transaction).
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'ezlogs_ship_at_commit' AND tgrelid = 'ezlogs.tx_marks'::regclass) THEN
    CREATE CONSTRAINT TRIGGER ezlogs_ship_at_commit AFTER INSERT ON ezlogs.tx_marks
      DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION ezlogs.ship_at_commit();
  END IF;
  IF EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'ezlogs_ship_at_commit' AND tgrelid = 'ezlogs.outbox'::regclass) THEN
    BEGIN
      PERFORM set_config('lock_timeout', '500ms', true);
      DROP TRIGGER ezlogs_ship_at_commit ON ezlogs.outbox;
    EXCEPTION WHEN lock_not_available THEN
      RAISE NOTICE '[ezlogs] the outbox was busy: its 1.4.0 trigger stays until the next upgrade';
    END;
    PERFORM set_config('lock_timeout', prev, true);
  END IF;
END $$;

-- Whether the EZLogs key can be read here (1.7.0): 'ok', 'missing' (no secret, or it decrypts to
-- nothing or fails to decrypt: Vault's secrets decrypt only in the project that made them, so a copy
-- restored into another project sees this) or 'unknown' (any other failure, a passing one perhaps,
-- which is never acted on).
CREATE OR REPLACE FUNCTION ezlogs.key_state() RETURNS text
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = ezlogs, pg_temp
AS $$
DECLARE
  k text;
BEGIN
  SELECT decrypted_secret INTO k FROM vault.decrypted_secrets WHERE name = 'ezlogs_ingest_key' LIMIT 1;
  RETURN CASE WHEN k IS NOT NULL THEN 'ok' ELSE 'missing' END;
EXCEPTION WHEN others THEN
  -- A decryption failure only: a right taken away or Vault missing (SQLSTATE class 42) is not one.
  RETURN CASE WHEN SQLSTATE NOT LIKE '42%' AND SQLERRM ~* '(decrypt|ciphertext)' THEN 'missing' ELSE 'unknown' END;
END;
$$;

-- The flush job, every 5 seconds while it exists: read EZLogs' replies, retry what failed,
-- keep the outbox bounded, pick up new tables, send what is waiting, and remove itself once
-- nothing is waiting or shipping is paused for something only a person can fix.
CREATE OR REPLACE FUNCTION ezlogs.flush() RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = ezlogs, pg_temp
  SET lock_timeout = '2s'
AS $$
DECLARE
  st      ezlogs.state%ROWTYPE;
  resp    record;
  dropped bigint;
  i       int;
  waiting_bytes numeric;
  key_seen      text;
  probe_status  int;
  probe_key     text;
  posts         int;
BEGIN
  SELECT * INTO st FROM ezlogs.state WHERE one FOR UPDATE;

  -- 0a. Connected, but the key is missing (1.7.0): this database is a copy restored into another
  --     project (Vault's secrets decrypt only where they were made), or the key was removed by hand.
  --     After 10 minutes of that it is disconnected, so it neither captures nor runs this job forever;
  --     the rows it holds wait (bounded as always) and go once ezlogs.connect is run again. Meanwhile,
  --     and when the key can't be told either way, the job runs as always.
  IF st.connected_at IS NOT NULL THEN
    key_seen := ezlogs.key_state();
    IF key_seen = 'missing' THEN
      INSERT INTO ezlogs.key_watch (missing_since) VALUES (clock_timestamp()) ON CONFLICT DO NOTHING;
      IF (SELECT missing_since FROM ezlogs.key_watch) < clock_timestamp() - interval '10 minutes' THEN
        DELETE FROM ezlogs.key_watch;
        UPDATE ezlogs.state
           SET connected_at = NULL,
               last_error = 'The EZLogs key can''t be read in this database (a copy restored into another project, or the key was removed). Run select ezlogs.connect(''<key>''); again to connect it.'
         WHERE one;
        IF ezlogs.flush_scheduled() THEN
          PERFORM cron.unschedule('ezlogs-flush');
        END IF;
        RETURN;
      END IF;
    ELSE
      DELETE FROM ezlogs.key_watch;   -- only 10 minutes of 'missing' in a row count
    END IF;
  END IF;

  -- 0. pg_net's request ids restart after a database restart: rows sent before it can never
  --    be matched to a reply safely, so they go again (EZLogs drops the duplicates).
  UPDATE ezlogs.outbox SET request_id = NULL, sent_at = NULL
   WHERE request_id IS NOT NULL AND sent_at < pg_postmaster_start_time();

  -- 1. Replies, oldest first, so the newest decides the state. A reply only counts for rows
  --    sent before it. Read through the reply table's index on created.
  FOR resp IN
    SELECT r.id, r.status_code, r.timed_out, r.error_msg, r.created
      FROM net._http_response r
     WHERE r.created >= (SELECT min(sent_at) FROM ezlogs.outbox WHERE request_id IS NOT NULL)
       AND r.id IN (SELECT DISTINCT request_id FROM ezlogs.outbox WHERE request_id IS NOT NULL)
     ORDER BY r.created
  LOOP
    IF resp.status_code BETWEEN 200 AND 299 THEN
      DELETE FROM ezlogs.outbox WHERE request_id = resp.id AND sent_at <= resp.created;
      UPDATE ezlogs.state SET last_status = resp.status_code, last_error = NULL, failures = 0, paused_until = NULL,
                              blocked_since = NULL
       WHERE one;
    ELSIF resp.status_code IN (400, 413, 422) THEN
      -- Refused for good: retrying the same rows would block everything behind them.
      WITH gone AS (DELETE FROM ezlogs.outbox WHERE request_id = resp.id AND sent_at <= resp.created RETURNING 1)
      UPDATE ezlogs.state SET dropped_total = dropped_total + (SELECT count(*) FROM gone),
                              last_status = resp.status_code, last_error = 'EZLogs refused a batch (HTTP ' || resp.status_code || ')'
       WHERE one;
    ELSIF st.connected_at IS NOT NULL AND EXISTS (SELECT 1 FROM ezlogs.outbox
                       WHERE request_id = resp.id AND sent_at <= resp.created AND sent_at < st.connected_at) THEN
      -- Sent before the last connect() (a revoked key reconnected): send its rows again, but this
      -- answer was for the old connection and never pauses the new one.
      UPDATE ezlogs.outbox SET request_id = NULL, sent_at = NULL WHERE request_id = resp.id AND sent_at <= resp.created;
    ELSE
      UPDATE ezlogs.outbox SET request_id = NULL, sent_at = NULL WHERE request_id = resp.id AND sent_at <= resp.created;
      UPDATE ezlogs.state
         SET last_status = resp.status_code,
             last_error  = left(COALESCE(resp.error_msg, CASE WHEN resp.timed_out THEN 'timed out' END,
                                         'HTTP ' || resp.status_code), 300),
             failures    = failures + 1,
             blocked_since = CASE WHEN resp.status_code IN (401, 402, 403, 423) THEN COALESCE(blocked_since, clock_timestamp())
                                  ELSE blocked_since END,
             -- Key revoked / account stopped: an hour. Rate limited: 5 minutes.
             -- Anything else: back off 2^failures seconds, at most 10 minutes.
             paused_until = clock_timestamp() + CASE
               WHEN resp.status_code IN (401, 402, 403, 423) THEN interval '1 hour'
               WHEN resp.status_code = 429 THEN interval '5 minutes'
               ELSE least(interval '10 minutes', make_interval(secs => power(2, least(failures + 1, 10))))
             END
       WHERE one;
    END IF;
  END LOOP;

  -- 2. A request pg_net lost (its queue is unlogged) never gets a reply: retry after 2 minutes.
  UPDATE ezlogs.outbox o SET request_id = NULL, sent_at = NULL
   WHERE o.request_id IS NOT NULL AND o.sent_at < clock_timestamp() - interval '2 minutes'
     AND NOT EXISTS (SELECT 1 FROM net._http_response r WHERE r.id = o.request_id AND r.created >= o.sent_at)
     AND NOT EXISTS (SELECT 1 FROM net.http_request_queue q WHERE q.id = o.request_id);

  -- 3. Bounded outbox: at most 500,000 rows, none older than 7 days. Ids grow with time, so
  --    both are id ranges (primary key), never a scan.
  WITH gone AS (
    DELETE FROM ezlogs.outbox WHERE id < (SELECT max(id) - 500000 FROM ezlogs.outbox) RETURNING 1)
  SELECT count(*) INTO dropped FROM gone;
  FOR i IN 1..10 LOOP
    EXIT WHEN NOT EXISTS (SELECT 1 FROM (SELECT captured_at FROM ezlogs.outbox ORDER BY id LIMIT 1) h
                           WHERE h.captured_at < clock_timestamp() - interval '7 days');
    WITH gone AS (
      DELETE FROM ezlogs.outbox WHERE id IN (SELECT id FROM ezlogs.outbox ORDER BY id LIMIT 10000)
                                  AND captured_at < clock_timestamp() - interval '7 days' RETURNING 1)
    SELECT dropped + count(*) INTO dropped FROM gone;
  END LOOP;
  IF dropped > 0 THEN
    UPDATE ezlogs.state SET dropped_total = dropped_total + dropped WHERE one;
  END IF;

  -- 3b. Never fill the database (1.5.0). The waiting rows' size, estimated from 100 rows spread
  --     over the whole outbox (index reads, constant time; 1.7.2: the newest 100 alone, which a
  --     burst of small rows made read as almost empty), against the cap measured at reconcile.
  --     Past it the outbox is over its limit: once its real size on disk (its indexes, large values
  --     and empty space included, 1.7.0: the estimate alone could be half of it) is past the cap and
  --     its rows over half of it (space a drained backlog left empty is reused first, so it never
  --     keeps capture paused), changes are only counted (ezlogs.capture_mode, 1.7.2); at twice the
  --     cap the outbox is full and changes are skipped; and after an hour of refusals only a person
  --     can fix. It resumes once the rows are under a quarter of the cap, or once EZLogs accepts again.
  SELECT * INTO st FROM ezlogs.state WHERE one;
  --     Ids a rolled-back transaction took leave gaps: each probe that finds no row counts as none, so
  --     the estimate is the id span times the bytes found per probe (1.7.2), never gaps read as rows.
  SELECT COALESCE((b.hi - b.lo + 1) * (SELECT COALESCE(sum(pg_column_size(o.*)), 0)::numeric / count(*)
                                         FROM (SELECT DISTINCT b.lo + (b.hi - b.lo) * g / 99 AS pid FROM generate_series(0, 99) g) p
                                         LEFT JOIN ezlogs.outbox o ON o.id = p.pid), 0)
    INTO waiting_bytes
    FROM (SELECT min(id) AS lo, max(id) AS hi FROM ezlogs.outbox) b;
  IF st.capture_paused_reason LIKE 'the outbox reached its size limit%'
     AND waiting_bytes > COALESCE(st.outbox_cap_bytes, 52428800) * 2
     AND pg_total_relation_size('ezlogs.outbox') > COALESCE(st.outbox_cap_bytes, 52428800) * 2 THEN
    UPDATE ezlogs.state SET capture_paused_at = clock_timestamp(),
                            capture_paused_reason = 'the outbox is full (EZLogs could not keep up)' WHERE one;
  ELSIF st.capture_paused_at IS NULL THEN
    IF waiting_bytes > COALESCE(st.outbox_cap_bytes, 52428800) / 2
       AND pg_total_relation_size('ezlogs.outbox') > COALESCE(st.outbox_cap_bytes, 52428800) THEN
      UPDATE ezlogs.state SET capture_paused_at = clock_timestamp(),
                              capture_paused_reason = 'the outbox reached its size limit (EZLogs could not keep up)'
       WHERE one;
    ELSIF st.blocked_since < clock_timestamp() - interval '1 hour' THEN
      UPDATE ezlogs.state SET capture_paused_at = clock_timestamp(),
                              capture_paused_reason = 'EZLogs refused for an hour: ' || COALESCE(st.last_error, 'HTTP ' || st.last_status),
                              hello_request_id = NULL -- an older hello's answer must not end this pause
       WHERE one;
    END IF;
  ELSIF st.capture_paused_reason LIKE 'the outbox%' AND waiting_bytes < COALESCE(st.outbox_cap_bytes, 52428800) / 4 THEN
    UPDATE ezlogs.state SET capture_paused_at = NULL, capture_paused_reason = NULL WHERE one;
  ELSIF st.capture_paused_reason LIKE 'EZLogs refused%' AND st.blocked_since IS NULL THEN
    UPDATE ezlogs.state SET capture_paused_at = NULL, capture_paused_reason = NULL WHERE one;
  ELSIF st.capture_paused_reason LIKE 'EZLogs refused%' THEN
    -- Paused by refusals: ask again with an empty post (as connect does), at most once an hour;
    -- an accepting answer resumes capture.
    IF st.hello_request_id IS NOT NULL THEN
      EXECUTE 'SELECT status_code FROM net._http_response WHERE id = $1' INTO probe_status USING st.hello_request_id;
    END IF;
    IF probe_status BETWEEN 200 AND 299 THEN
      UPDATE ezlogs.state SET blocked_since = NULL, capture_paused_at = NULL, capture_paused_reason = NULL,
                              paused_until = NULL, failures = 0, last_status = probe_status, last_error = NULL, hello_request_id = NULL
       WHERE one;
    ELSIF st.paused_until IS NULL OR st.paused_until <= clock_timestamp() THEN
      SELECT decrypted_secret INTO probe_key FROM vault.decrypted_secrets WHERE name = 'ezlogs_ingest_key' LIMIT 1;
      IF probe_key IS NOT NULL THEN
        UPDATE ezlogs.state s
           SET paused_until = clock_timestamp() + interval '1 hour',
               hello_request_id = net.http_post(
                 url                  := ezlogs.endpoint(),
                 body                 := jsonb_build_object('install_id', s.install_id, 'version', ezlogs.version(),
                                                            'supabase_url', s.supabase_url, 'dropped_rows', s.dropped_total,
                                                            'capture_paused', jsonb_build_object('since', s.capture_paused_at, 'reason', s.capture_paused_reason),
                                                            'rows', '[]'::jsonb),
                 headers              := jsonb_build_object('Authorization', 'Bearer ' || probe_key, 'Content-Type', 'application/json'),
                 timeout_milliseconds := 10000)
         WHERE one;
      END IF;
    END IF;
  END IF;
  DELETE FROM ezlogs.tx_marks WHERE marked_at < clock_timestamp() - interval '1 minute';

  -- 4. Send what waits: more posts in flight the longer the backlog (10 to 25 posts of at most
  --    48 KB every 5 seconds, about 45,000 rows a minute), so an outage's backlog drains in
  --    minutes, and stays under EZLogs' limit of 600 posts a minute per key. Its own block: a
  --    failure here never undoes the confirmations and bounds above.
  BEGIN
    SELECT CASE WHEN w > 20000 THEN 25 WHEN w > 2000 THEN 15 ELSE 10 END INTO posts
      FROM (SELECT COALESCE(max(id) - min(id) + 1, 0) AS w FROM ezlogs.outbox WHERE request_id IS NULL) b;
    FOR i IN 1..posts LOOP
      EXIT WHEN ezlogs.send_batch() = 0;
    END LOOP;
  EXCEPTION WHEN others THEN
    RAISE WARNING '[ezlogs] sending failed (retried next run): %', SQLERRM;
  END;

  -- 5. Every 10 minutes (and while tables wait to be attached): new or changed tables, and the
  --    job's own run history (it would grow by 17,000 rows a day while the job runs). Last, so
  --    the table locks attaching takes are held only until this run commits, a moment later; its
  --    own block, so a failure never undoes the steps above.
  IF st.last_reconciled IS NULL OR st.last_reconciled < clock_timestamp() - interval '10 minutes' THEN
    -- The run history first: cron.job_run_details has no index on jobid, so this reads the whole
    -- table, and must not do it while this run holds the locks attaching takes.
    -- By the command, never by the job that exists now: the job is unscheduled whenever the
    -- outbox empties and scheduled again (a new jobid) on the next write, and unscheduling
    -- keeps a job's history, so matching today's jobid left every earlier job's runs behind
    -- (up to ~17,000 rows a day, enough to fill a Free-plan database over months). Batched.
    BEGIN
      DELETE FROM cron.job_run_details
       WHERE runid IN (SELECT runid FROM cron.job_run_details
                        WHERE command = 'SELECT ezlogs.flush()' AND end_time < now() - interval '1 hour'
                        LIMIT 50000);
    EXCEPTION WHEN others THEN
      NULL;
    END;
    BEGIN
      PERFORM ezlogs.reconcile();
    EXCEPTION WHEN others THEN
      RAISE WARNING '[ezlogs] attaching tables failed (retried next run): %', SQLERRM;
    END;
  END IF;

  -- 6. Remove the job when nothing waits, when not connected, or when paused for a person.
  --    (A write that commits right after this check waits for the next write to ship.)
  SELECT * INTO st FROM ezlogs.state WHERE one;
  -- Never before every table is attached. While EZLogs refuses, an idle project keeps no job: the
  -- app's next write brings it back (captures mark their transaction even while paused), and
  -- that run checks the cap and asks EZLogs again once the hour is over.
  IF st.last_reconciled IS NOT NULL
     AND (st.connected_at IS NULL OR NOT EXISTS (SELECT 1 FROM ezlogs.outbox)
          OR (st.blocked_since IS NOT NULL AND st.paused_until > clock_timestamp())) THEN
    PERFORM cron.unschedule('ezlogs-flush');
  END IF;
EXCEPTION WHEN others THEN
  RAISE WARNING '[ezlogs] flush failed: %', SQLERRM;
END;
$$;

-- ---------------------------------------------------------------------------------------
-- Connect, status, uninstall
-- ---------------------------------------------------------------------------------------

-- Run once in the SQL editor with the database key from EZLogs (the install code EZLogs gives
-- you ends with this line, key filled in). The project URL is optional.
DROP FUNCTION IF EXISTS ezlogs.connect(text, text);
CREATE OR REPLACE FUNCTION ezlogs.connect(p_key text, p_supabase_url text DEFAULT NULL) RETURNS text
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = ezlogs, pg_temp
AS $$
DECLARE
  url       text := NULLIF(rtrim(trim(p_supabase_url), '/'), '');
  secret_id uuid;
  new_key   boolean := true;
BEGIN
  IF p_key IS NULL OR p_key !~ '^ezldb_[A-Za-z0-9_-]{20,}$' THEN
    RAISE EXCEPTION 'That is not an EZLogs database key (they start with ezldb_). Copy the install code from EZLogs: Install & keys, Lovable · Bolt · v0, Create install code. A key that starts with ezl_ is for the Rails or Next.js agent, not for a database.';
  END IF;
  IF to_regclass('vault.secrets') IS NULL THEN
    RAISE EXCEPTION 'Supabase Vault is not installed in this database; EZLogs keeps its key there.';
  END IF;
  IF to_regclass('cron.job') IS NULL THEN
    RAISE EXCEPTION 'EZLogs needs the pg_cron extension (Database, Extensions, pg_cron) to confirm deliveries.';
  END IF;
  IF to_regprocedure('net.http_post(text,jsonb,jsonb,jsonb,integer)') IS NULL THEN
    RAISE EXCEPTION 'EZLogs needs the pg_net extension (Database, Extensions, pg_net) to send changes.';
  END IF;
  IF url IS NOT NULL AND url !~ '^https://[a-z0-9-]+\.(supabase\.co|lovable\.cloud)$' THEN
    RAISE EXCEPTION 'Use the project URL, like https://abcd.supabase.co (Lovable Cloud: the VITE_SUPABASE_URL value).';
  END IF;

  SELECT id INTO secret_id FROM vault.secrets WHERE name = 'ezlogs_ingest_key';
  IF secret_id IS NULL THEN
    PERFORM vault.create_secret(p_key, 'ezlogs_ingest_key', 'EZLogs database key (ingest only)');
  ELSE
    new_key := (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE id = secret_id) IS DISTINCT FROM p_key;
    PERFORM vault.update_secret(secret_id, p_key);
  END IF;
  -- Another key (another EZLogs company, or a new key): the existing rows' names go again, as on a first connect (1.7.1).
  IF new_key THEN
    DELETE FROM ezlogs.names_sent;
    UPDATE ezlogs.state SET names_sent_at = NULL WHERE one;
  END IF;

  UPDATE ezlogs.state
     SET supabase_url = COALESCE(url, supabase_url), connected_at = now(), paused_until = NULL, failures = 0, last_error = NULL,
         blocked_since = NULL,
         capture_paused_at     = CASE WHEN capture_paused_reason LIKE 'EZLogs refused%' THEN NULL ELSE capture_paused_at END,
         capture_paused_reason = CASE WHEN capture_paused_reason LIKE 'EZLogs refused%' THEN NULL ELSE capture_paused_reason END
   WHERE one;

  DELETE FROM ezlogs.key_watch;   -- the key was just stored
  PERFORM ezlogs.attach_platform();
  PERFORM ezlogs.queue_reconcile();

  -- Say hello: an empty post, so EZLogs shows this database as connected before the app writes.
  UPDATE ezlogs.state s
     SET hello_request_id = net.http_post(
           url                  := ezlogs.endpoint(),
           body                 := jsonb_build_object('install_id', s.install_id, 'version', ezlogs.version(),
                                                      'supabase_url', s.supabase_url, 'dropped_rows', s.dropped_total,
                                                      'rows', '[]'::jsonb),
           headers              := jsonb_build_object('Authorization', 'Bearer ' || p_key, 'Content-Type', 'application/json'),
           timeout_milliseconds := 10000)
   WHERE one;

  RETURN (SELECT format('Connected (EZLogs %s). Now recording changes to %s %s, sign-ups, sign-ins and files.',
                        ezlogs.version(), n, CASE WHEN n = 1 THEN 'table' ELSE 'tables' END)
            FROM (SELECT count(*) AS n FROM pg_class c
                   WHERE c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r', 'p') AND NOT c.relispartition
                     AND NOT ezlogs.skipped(c.relname)
                     AND NOT EXISTS (SELECT 1 FROM ezlogs.excluded e WHERE e.table_oid = c.oid)) tables);
END;
$$;

-- What the install page and a person debugging need. Works whatever is missing.
CREATE OR REPLACE FUNCTION ezlogs.status() RETURNS jsonb
  LANGUAGE plpgsql STABLE
  SECURITY DEFINER
  SET search_path = ezlogs, pg_temp
AS $$
DECLARE
  s     ezlogs.state%ROWTYPE;
  hello text;
BEGIN
  SELECT * INTO s FROM ezlogs.state WHERE one;
  IF to_regclass('net._http_response') IS NULL THEN
    hello := 'pg_net not installed';
  ELSIF s.hello_request_id IS NOT NULL THEN
    -- EZLogs' answer to connect()'s hello: 202 = connected; 401 = wrong or revoked key.
    EXECUTE 'SELECT COALESCE(status_code::text, error_msg) FROM net._http_response WHERE id = $1'
       INTO hello USING s.hello_request_id;
  END IF;
  RETURN jsonb_build_object(
    'version',        ezlogs.version(),
    'connected',      s.connected_at IS NOT NULL,
    'supabase_url',   s.supabase_url,
    'waiting_rows',   (SELECT COALESCE(max(id) - min(id) + 1, 0) FROM ezlogs.outbox),
    'tracked_tables', (SELECT count(DISTINCT tgrelid) FROM pg_trigger WHERE tgname LIKE 'ezlogs\_capture%' AND NOT tgisinternal AND tgparentid = 0),
    'last_sent_at',   s.last_sent_at,
    'last_status',    s.last_status,
    'last_error',     s.last_error,
    'paused_until',   s.paused_until,
    'capture_paused', CASE WHEN s.capture_paused_at IS NOT NULL
                           THEN jsonb_build_object('since', s.capture_paused_at, 'reason', s.capture_paused_reason) END,
    'outbox_cap_bytes', s.outbox_cap_bytes,
    'dropped_total',  s.dropped_total,
    'flush_job',      CASE WHEN to_regclass('cron.job') IS NULL THEN 'pg_cron not installed' END,
    'hello',          hello,
    'record_names',   s.record_names);
END;
$$;

CREATE OR REPLACE FUNCTION ezlogs.uninstall() RETURNS text
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = ezlogs, pg_temp
  -- A table someone holds: give up at once (nothing is removed; run it again), so the app's queries
  -- on the tables already passed never queue behind it (1.7.0: was 2 s).
  SET lock_timeout = '100ms'
AS $$
DECLARE
  r record;
  found text[];
  theirs text;
BEGIN
  -- Never a cascade into the app's own objects: if anything outside ezlogs depends on it (a view over
  -- ezlogs.outbox, a default or a trigger calling an ezlogs function), remove nothing and name it.
  -- Checked before any step, so a refusal leaves EZLogs whole.
  SELECT array_agg(name ORDER BY name) INTO found
    FROM (
  SELECT DISTINCT CASE WHEN d.classid = 'pg_rewrite'::regclass   -- a view, by its name
                       THEN (SELECT CASE WHEN rulename = '_RETURN' THEN pg_describe_object('pg_class'::regclass, ev_class, 0)
                                         ELSE pg_describe_object(d.classid, d.objid, d.objsubid) END FROM pg_rewrite WHERE oid = d.objid)
                       ELSE pg_describe_object(d.classid, d.objid, d.objsubid) END AS name
    FROM pg_depend d
   WHERE d.deptype IN ('n', 'a')
     AND ((d.refclassid = 'pg_namespace'::regclass AND d.refobjid = 'ezlogs'::regnamespace)   -- an extension, a publication of the schema
       OR (d.refclassid = 'pg_class'::regclass AND d.refobjid IN (SELECT oid FROM pg_class WHERE relnamespace = 'ezlogs'::regnamespace))
       OR (d.refclassid = 'pg_proc'::regclass AND d.refobjid IN (SELECT oid FROM pg_proc WHERE pronamespace = 'ezlogs'::regnamespace))
       OR (d.refclassid = 'pg_type'::regclass AND d.refobjid IN (SELECT oid FROM pg_type WHERE typnamespace = 'ezlogs'::regnamespace)))
     -- The dependent object's schema: by its table for a rule, default, constraint, policy or trigger
     -- (pg_identify_object gives none for a default); ours are the ezlogs_* triggers on the app's tables.
     AND COALESCE(CASE d.classid
           WHEN 'pg_class'::regclass THEN (SELECT relnamespace FROM pg_class WHERE oid = d.objid)
           WHEN 'pg_proc'::regclass THEN (SELECT pronamespace FROM pg_proc WHERE oid = d.objid)
           WHEN 'pg_type'::regclass THEN (SELECT typnamespace FROM pg_type WHERE oid = d.objid)
           WHEN 'pg_rewrite'::regclass THEN (SELECT c.relnamespace FROM pg_rewrite w JOIN pg_class c ON c.oid = w.ev_class WHERE w.oid = d.objid)
           WHEN 'pg_attrdef'::regclass THEN (SELECT c.relnamespace FROM pg_attrdef a JOIN pg_class c ON c.oid = a.adrelid WHERE a.oid = d.objid)
           WHEN 'pg_constraint'::regclass THEN (SELECT c.relnamespace FROM pg_constraint k JOIN pg_class c ON c.oid = k.conrelid WHERE k.oid = d.objid)
           WHEN 'pg_policy'::regclass THEN (SELECT c.relnamespace FROM pg_policy y JOIN pg_class c ON c.oid = y.polrelid WHERE y.oid = d.objid)
           WHEN 'pg_trigger'::regclass THEN (SELECT CASE WHEN t.tgname LIKE 'ezlogs\_capture%' THEN 'ezlogs'::regnamespace ELSE c.relnamespace END
                                               FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid WHERE t.oid = d.objid)
           WHEN 'pg_event_trigger'::regclass THEN (SELECT CASE WHEN evtname = 'ezlogs_track_tables' THEN 'ezlogs'::regnamespace END FROM pg_event_trigger WHERE oid = d.objid)
         END, 0) <> 'ezlogs'::regnamespace
    ) listed;
  IF found IS NOT NULL THEN
    theirs := array_to_string(found[1:20], ', ')
              || CASE WHEN cardinality(found) > 20 THEN format(' and %s more', cardinality(found) - 20) ELSE '' END;
    RAISE EXCEPTION '[ezlogs] nothing was removed: your own objects depend on EZLogs (%). Drop or change them first, then run select ezlogs.uninstall(); again.', theirs;
  END IF;

  -- The job's run history first: that delete reads the whole table, before any app table is locked.
  BEGIN
    DELETE FROM cron.job_run_details WHERE command = 'SELECT ezlogs.flush()';   -- every past job's runs too
  EXCEPTION WHEN others THEN
    NULL;   -- no pg_cron, or no right to it: nothing of ours there
  END;
  FOR r IN SELECT DISTINCT tgrelid::regclass AS rel FROM pg_trigger
            WHERE tgname LIKE 'ezlogs\_capture%' AND NOT tgisinternal AND tgparentid = 0 LOOP   -- clones go with their parent
    PERFORM ezlogs.detach(r.rel);
  END LOOP;
  DROP EVENT TRIGGER IF EXISTS ezlogs_track_tables;
  IF ezlogs.flush_scheduled() THEN
    PERFORM cron.unschedule('ezlogs-flush');
  END IF;
  DELETE FROM vault.secrets WHERE name = 'ezlogs_ingest_key';
  DROP SCHEMA ezlogs CASCADE;
  RETURN 'EZLogs removed: triggers, job, key and the ezlogs schema are gone. Your data is untouched. pg_cron and pg_net stay enabled (other features may use them).';
EXCEPTION WHEN lock_not_available THEN
  RAISE EXCEPTION '[ezlogs] one of your tables is busy right now, so nothing was removed. Run select ezlogs.uninstall(); again in a moment.';
END;
$$;

-- The running version, defined once every function of it exists (see the note under Constants).
CREATE OR REPLACE FUNCTION ezlogs.version() RETURNS text LANGUAGE sql IMMUTABLE SET search_path = ezlogs, pg_temp AS $$ SELECT '1.7.6' $$;

-- Columns and indexes a later version added, for a database installed before it. Here, near the end
-- (1.7.0): adding one locks its table (the outbox or the state, which every captured write uses)
-- until this script commits, so the lock is held only for the last few statements, never while
-- the functions above are created (captures are skipped, never queued, while it is held).
-- A statement over ezlogs.bulk_threshold() rows is one row here (1.5.0): how many, and what it set.
SELECT ezlogs.ensure_column('ezlogs.outbox', 'row_count', 'int');
SELECT ezlogs.ensure_column('ezlogs.outbox', 'bulk', 'jsonb');
SELECT ezlogs.ensure_index('outbox_unsent_idx', 'CREATE INDEX IF NOT EXISTS outbox_unsent_idx ON ezlogs.outbox (id) WHERE request_id IS NULL');
SELECT ezlogs.ensure_index('outbox_request_idx', 'CREATE INDEX IF NOT EXISTS outbox_request_idx ON ezlogs.outbox (request_id) WHERE request_id IS NOT NULL');
SELECT ezlogs.ensure_column('ezlogs.state', 'hello_request_id', 'bigint');
-- {"public.invoices": "reference"}: ezlogs.record_names as each post sends it, kept here so sending
-- (which also runs at commit) reads no other table. Refreshed by name_records and schema changes.
SELECT ezlogs.ensure_column('ezlogs.state', 'record_names', 'jsonb NOT NULL DEFAULT ''{}''::jsonb');
-- Capture paused so the outbox can never fill the database (1.5.0): since when and why
-- ('outbox full', or 'EZLogs refused for an hour: <reason>'). The flush job resumes it.
SELECT ezlogs.ensure_column('ezlogs.state', 'capture_paused_at', 'timestamptz');
SELECT ezlogs.ensure_column('ezlogs.state', 'capture_paused_reason', 'text');
-- Since when EZLogs has refused for something only a person can fix (401, 402, 403, 423).
SELECT ezlogs.ensure_column('ezlogs.state', 'blocked_since', 'timestamptz');
-- The outbox's size cap in bytes, measured at reconcile: 50 MB or 5% of the database, the smaller.
SELECT ezlogs.ensure_column('ezlogs.state', 'outbox_cap_bytes', 'bigint');
-- When the names of rows that existed before the install were sent (1.5.4, ezlogs.send_record_names):
-- once per install, never again on a re-run or a re-connect.
SELECT ezlogs.ensure_column('ezlogs.state', 'names_sent_at', 'timestamptz');

-- Re-applying this file keeps the names each post carries in step with ezlogs.record_names.
SELECT ezlogs.refresh_record_names();

-- Nothing in this schema is callable by the API roles. The capture and ship functions run
-- from triggers as their owner; connect / status / uninstall are for the SQL editor.
DO $$
DECLARE r text;
BEGIN
  REVOKE ALL ON ALL TABLES IN SCHEMA ezlogs FROM PUBLIC;
  REVOKE ALL ON ALL SEQUENCES IN SCHEMA ezlogs FROM PUBLIC;
  REVOKE ALL ON ALL FUNCTIONS IN SCHEMA ezlogs FROM PUBLIC;
  FOREACH r IN ARRAY ARRAY['anon', 'authenticated', 'service_role'] LOOP
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN
      EXECUTE format('REVOKE ALL ON ALL TABLES IN SCHEMA ezlogs FROM %I', r);
      EXECUTE format('REVOKE ALL ON ALL SEQUENCES IN SCHEMA ezlogs FROM %I', r);
      EXECUTE format('REVOKE ALL ON ALL FUNCTIONS IN SCHEMA ezlogs FROM %I', r);
    END IF;
  END LOOP;
END $$;

-- Already connected (re-applying the migration to upgrade): Supabase's own tables a newer version
-- reads are added now; the flush job refreshes the app tables' triggers, a few per run, so the
-- upgrade itself never holds a lock on the app's tables.
-- Upgrading from 1.4.0, which kept no list: a table whose name EZLogs skips but that has capture
-- triggers was tracked by a person (ezlogs.track). Remember it, so it keeps being recorded.
INSERT INTO ezlogs.tracked (table_oid)
SELECT DISTINCT t.tgrelid FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid
 WHERE c.relnamespace = 'public'::regnamespace AND ezlogs.skipped(c.relname)
   AND t.tgname = 'ezlogs_capture' AND t.tgnargs = 6   -- 1.4.0's own trigger (1.5.0's carry a signature too)
   -- never a table named like a secret: 1.4.0 kept recording a table renamed to such a name, which
   -- is no sign a person chose it (hide more when unsure; ezlogs.track records it again)
   AND NOT ezlogs.is_sensitive_key(c.relname)
   AND NOT t.tgisinternal AND t.tgparentid = 0
ON CONFLICT DO NOTHING;

SELECT ezlogs.attach_platform() WHERE ezlogs.connected();
SELECT ezlogs.queue_reconcile();

RESET check_function_bodies;
