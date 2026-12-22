# Changelog

## 1.7.6

- **An account the app's server creates no longer reads as the person signing up.** Supabase Auth writes
  every account on its own connection, without the caller's login, so the account's row alone can't tell
  a person's sign-up from `auth.admin.createUser` or `inviteUserByEmail` in server code, an Edge Function or
  the dashboard's "Add user": EZLogs read all of them as "Signed up" by the new person. A new account's row
  now says who made it, from the entry Auth writes to `auth.audit_log_entries` in the same transaction (a
  trigger there runs only while a new account waits for it, and reads the entry's action and actor id,
  nothing else): `person` (the account itself is the actor: a sign-up by email, phone, one-time code, OAuth
  or SSO, confirmed or not), `app` (`user_signedup` by the Admin API), `invite` (`user_invited`), or `unknown`
  (no entry: an anonymous sign-in, `generateLink`, a row inserted by SQL, or a project that keeps its audit
  log out of the database). EZLogs reads them as "Signed up" by the person, "Account created" by App server,
  "Invited a user" by App server, and "Account created" by no one. The account's other changes in that
  transaction (`email_confirm: true` confirming it at once) say the same, so they are the app's too.
- A project with Auth's "Disable writing auth audit logs to project database" turned on (it is off by default)
  has no entry to read: every new account there reads "Account created" with no one named. Less detail,
  never a false sign-up. Noting who made an account never fails the sign-up or invitation: if it fails (the
  outbox changed by hand, anything else), the account stays "unknown".

## 1.7.5

- **A one-time code never leaves the database.** A table of one-time codes and links, by a word of its name
  (Better Auth's `verification`, `verification_tokens`, `email_verifications`, `otp_codes`, `magic_links`) or a
  table of codes named for signing in (`login_codes`, `sms_codes`, `two_factor_codes`), is recorded without
  its `value`, `code` or `identifier` column, whatever it is called there: Better Auth keeps the emailed code
  in `value` and a reset, magic-link or one-time token in `identifier`. The column never names a row or
  serves as its id either. A business table of codes (`discount_codes`) keeps its `code`. Every captured
  table is re-attached on the next reconcile (rules version p4); a table too busy to lock then keeps its
  old capture until a later reconcile, and the EZLogs server masks the column at ingest meanwhile.

## 1.7.4

- A database that already has the ezlogs-nextjs triggers (`public.ezlogs_audit_log`) is still refused, and
  the message now names the command that removes them whole: `npx ezlogs-nextjs@latest uninstall-triggers`
  in the app's folder, or the SQL its `--print` prints, pasted into the SQL editor. The query it named before
  removed the triggers but left their log table and functions behind.

## 1.7.3

- **Tables without a one-column primary key record their inserts and deletes statement by statement.** A
  join table (`team_members` keyed by `team_id` and `user_id`) or a table with no key at all used to record
  every write row by row, which added one to three seconds to an insert or delete of 20,000 rows; it now
  adds about what a one-column key adds. Their updates stay row by row, with both values: without a
  one-column key only a row trigger knows which old row became which new one (moving a member to another
  team), and EZLogs never guesses. Rows are still named by an `id` column when the table has one.
- An update past a transaction's budget is counted on a table with a column named `nk` or `ok` too (that
  count failed there, and the write went through uncounted).
- **A row's name never carries a secret.** A row named by a json (or composite, or array) column, its key or
  its `id`, read it whole, secret-named keys inside included (`{"n": 1, "token": "…"}`); it now drops them
  as the row itself does. The sample ids of a bulk row are named the same way, and at most 200 characters each
  (a very long id no longer made the bulk row too large to send).
- A column whose type is a domain over a domain over json, jsonb, hstore or a composite type is treated as
  json: its secret-named keys are dropped from rows and names (one level of domain was resolved before).
- `select ezlogs.uninstall();` works on a database without pg_cron (it failed there before removing
  anything).
- On upgrade, the tables this changes get their triggers made again, a few per run, each locked for at most
  100 ms. Every other table keeps its triggers: one with a one-column key, and one that stays row by row
  (partitioned, INHERITS, a deferrable key).

## 1.7.2

- **Nobody can switch recording off by filling the queue.** When the database's queue of changes waiting for
  EZLogs passes its size limit (50 MB, or 10 MB on a small app), changes are no longer skipped: each one is
  counted, with who made it, the table and how many rows, without the row's values. So a person who writes
  large rows over and over to fill the queue is still recorded by name meanwhile. Sign-ups, sign-ins and files
  stay recorded whole. Only at twice the limit is a change skipped, so the queue still never fills your database.
  The queue's size is now estimated from rows across the whole queue, not only the newest, and writes that were
  rolled back no longer count toward it.
- **A table whose key is an enum is recorded statement by statement**, like any other table with a
  one-column key, so its large writes stay fast. Old and new rows are now always paired by the key's own
  equality (the one its unique index uses), never by another `=` someone declared for the same type. A key
  with `INCLUDE` columns is a one-column key too.

## 1.7.1

- **Connecting with another key sends the records' names again.** A database moved to another EZLogs company (or given
  a new key) kept the mark that its existing rows' names were already sent, so the new company read every record by its
  id. `ezlogs.connect` now notices a different key and sends the names again (the same names a first connect sends, up
  to 10,000 rows; a new key for the same company sends them once more, harmlessly).
- **A change made by a database function says which one.** When the app calls a function through Supabase
  (`supabase.rpc('borrow_tool', …)`), each row it writes now carries the function's name (from the request
  path PostgREST sets; never its arguments), so the activity reads "Borrowed tool" rather than only the rows
  it wrote.
- **A file you delete is yours in the activity log.** Supabase Storage now writes files under its own
  service-role login, and keeps the person's token (which it has already checked) in the request's
  headers. A deleted file was recorded without a person, and an upload was named only through the file's
  owner. Now every write Storage makes (upload, replace, move, delete) carries the signed-in person, read
  from that checked token exactly as PostgREST's are. Only Storage's own login can take this path: a
  header set by anyone else changes nothing.

## 1.7.0

- **A large value is never converted to text while your update runs.** Deciding whether a column changed
  converted large values (a 1 MB JSON document) to text on both sides of each updated row, which could
  push your update past its statement timeout (and the statement timeout cancels your write). Now a value
  the update didn't touch is never read (on Postgres 17 the same stored value on both sides; before 17 the
  same stored size, as before), and the others are compared by their stored binary form (what `REFRESH
  MATERIALIZED VIEW CONCURRENTLY` uses), exact for every type. On Postgres 17 a large value changed to one
  of the same size now reads as changed (it read as nothing before); one only sent again never reads as a
  change. Large values in rows captured row by row (partitioned tables, tables without a one-column key)
  are measured, never converted, too.
- **Connecting never makes sign-ins wait.** `connect` read the existing sessions after it had created the
  trigger on `auth.users`, whose lock made sign-ins and sign-ups wait for that read (seconds on millions
  of sessions). The read now comes first; the background job creates Supabase's own triggers last, and
  only in a run that locked none of your tables (their locks then last only until it commits); each waits
  at most 100 ms for a busy table (2 s before), then tries again later.
- **The size cap counts the outbox's real size.** Capture paused on an estimate of the waiting rows,
  which left out the outbox's indexes and large values (up to half its real size). It now pauses once the
  outbox's size on disk is past the cap and its rows past half of it (space a drained backlog left empty
  is reused, so it never keeps capture paused), and resumes under a quarter of the cap.
- **A commit ships at most 50 rows.** The commit that happened to ship (one a second, maybe a sign-in)
  posted up to 500 waiting rows: tens of milliseconds on that commit during a backlog. The flush job
  sends the rest.
- **REPEATABLE READ transactions**: shipping at their commit failed once the shipping state had changed
  since they began (caught, but the app got a warning and the flush job was not asked for). They now only
  make sure the job runs, one committer at a time, silently.
- **A copy restored into another project disconnects itself.** Its key can't be decrypted there (Vault's
  secrets decrypt only in the project that made them), so it kept capturing and ran the flush job every
  5 seconds forever. After 10 minutes with the key missing (gone, or failing to decrypt) the database is
  disconnected, says why in `ezlogs.status()`, and its rows wait for `ezlogs.connect`. Any other failure to
  read Vault is never acted on.
- **`ezlogs.tx_marks` is unlogged** (converted last in a background run, so captures skip only for that
  moment): no WAL, so no backup or replica traffic, and no publication of all tables picks it up. (A publication `FOR ALL TABLES` still includes `ezlogs.outbox`; publish
  `FOR TABLES IN SCHEMA public` instead if a subscriber doesn't have it.)
- **Upgrades lock the outbox only at their very end**: a version that adds a column or index now adds it
  near the end of the script, so captures skipped while it holds the lock (never queued) are a moment's,
  not the whole script's.
- **Uninstall waits at most 100 ms for a busy table** (2 s before), so your queries on the tables it
  already passed never queue behind it; nothing is removed then, run it again.

## 1.6.4

- **More tables of people keep their names at home.** The names of rows that already exist, sent
  once after `connect`, leave out a table named like people or the accounts they belong to. That
  list now also has the roles a person plays (recipients, invitees, inviters, senders, approvers,
  reviewers, requesters, actors) and parents. It applies to names not sent yet; EZLogs itself no
  longer keeps names from these tables, whichever version sent them. As before, a name list can't
  recognise every table of people: leave any table out with `select ezlogs.untrack('public.<table>');`.

## 1.6.3

- **Capture never uses a subtransaction id.** Every capture used to wrap its insert into
  `ezlogs.outbox` in an exception block that swallowed its errors. A block that catches errors is a
  subtransaction, and one that writes takes its own transaction id: a transaction that ran more
  than 64 captured statements (or wrote more than 64 rows into a table captured row by row,
  `auth.users`, `storage.objects`) overflowed Postgres's per-session subtransaction cache, which
  slows every session of the database (worst on read replicas). Now the work that can fail
  (reading the row, the login, the tags) runs in a block that writes nothing, and the inserts run
  after it: plain inserts into EZLogs' own tables, which have no constraint that can refuse them, so
  they can only fail where your own write fails too (disk full). Their locks are taken inside that
  block first, without waiting (NOWAIT): while the outbox is held (a VACUUM FULL, pg_repack, an
  upgrade) the change is skipped at once, instead of your write waiting for it (Supabase's roles
  wait forever by default, until a statement timeout cancels your write); that transaction's
  changes are then skipped with one warning, not one per row. So that a vacuum never holds these
  tables, `ezlogs.outbox` and `ezlogs.tx_marks` are set to `vacuum_truncate = false` (Postgres 12
  and later; set once, at install, upgrade or the background job's next pass): a vacuum no longer
  locks them to give back their emptied pages, which the next rows reuse. A removed outbox still
  never fails a write. The commit's own shipping step keeps one such block, once per transaction
  (two when it records counted changes, below).
- **One transaction can no longer fill the database.** The size cap was only checked by the
  background job, every 5 seconds, so one transaction (a 5-million-row import into a partitioned
  table, 200,000 sign-ups in a script) wrote one outbox row per row until it ended. Now a
  transaction records at most 10 MB of rows one by one (each row counts as at least 1,000 bytes,
  so at most 10,000 rows; the statement that crosses the limit, at most 100 rows, is still recorded
  whole), in every capture path. Further changes are counted, not read, and
  recorded at commit as one bulk row per table and operation with the exact count, the same shape
  as a statement over 100 rows, so EZLogs shows them as one bulk step with how many rows. The count is
  the rows written, less updates that wrote a row back exactly as it was (an update of a column you
  left out, such as a heartbeat, is still counted). If two people's changes share one count, the
  count names neither. The counts are written in their own step at commit, so a failed send never
  loses them, and changes your own deferred triggers make after EZLogs shipped are counted and
  recorded too. Under `SET CONSTRAINTS ALL IMMEDIATE` the counts are never final, so they are not
  recorded.
- **Upgrades take no lock on your tables.** A table's capture triggers carried the EZLogs version
  in their signature, so every upgrade dropped and re-created each table's triggers (a short
  exclusive lock per table). The signature now only describes the table, and an upgrade replaces
  the capture functions' bodies (no lock); a table is attached again only when its columns, key or
  settings change. Triggers attached by 1.6.2 are kept as they are. Replacing a body locks nothing,
  so the background job's limit of 10 tables per run applies only to tables it attaches again.

- **The connect message counts tables in plain English:** "Now recording changes to 1 table" (was
  "1 tables"). Nothing else changes.

## 1.6.1

- **Uninstalling never removes your own objects.** `ezlogs.uninstall()` used to end with
  `DROP SCHEMA ezlogs CASCADE`, which also dropped anything of yours built on EZLogs (a view over
  `ezlogs.outbox`, a trigger or a default calling an `ezlogs` function). It now checks first: if
  anything outside the `ezlogs` schema depends on it, nothing is removed and the error names each
  object ("view public.my_outbox_view"), so you can drop or change it and run the uninstall again.
  Also checked: an extension or a publication you put in the `ezlogs` schema. Only EZLogs's own
  capture triggers and its table-tracking event trigger are treated as ours; the message lists at
  most 20 objects. Installs with nothing of yours on top uninstall exactly as before.

## 1.6.0

- **Phone numbers, addresses, birth dates, IP addresses and identity-document numbers never leave
  the database.** A change to one is still sent, without its values, so EZLogs reads "Ana changed
  her phone" (or "set", "removed"), never the number. The same rule runs on the EZLogs server
  (which masks these on arrival for older installs too), in the Rails agent 0.2.24 and in
  ezlogs-nextjs 0.4.18, checked against one shared list of column names
  (`test/personal_key_vectors.json`):
  - **By name** (`ezlogs.is_personal_key`): a column or json key with the word `phone`,
    `telephone`, `mobile` (alone or as a number), `fax`, `msisdn`, `address` (not `email_address`),
    `addr`, `street`, `line1`…, `house_number`, `postcode` / `postal_code` / `zip` / `zip_code`,
    `birth` / `birthday` / `born` / `dob`, `passport`, `ip` / `ips` / `ipv4` / `ipv6` /
    `remote_addr` / `forwarded_for`, `latitude` / `longitude` / `lat` / `lng`, or a tax, VAT,
    national, ID-card, document, fiscal or driver's licence number. Not a column that ends in `id`,
    `ids`, `uuid`, `type`, `kind`, `count`, `at`, `status`, `state`, `verified` or `confirmed`
    (`address_id`, `phone_confirmed_at`, `phone_status` stay), nor one naming an email (unless a
    phone shares it: `email_or_phone`). `auth.users`' `phone` too.
  - **By table** (`ezlogs.is_personal_table`): a table that is a list of phones, addresses or IPs
    (`phone_numbers`, `user_addresses`) has its value columns treated the same way (its `number` is
    the phone), its rows are never named by their values, and its pre-install names are not sent.
  - **Values** become `[redacted]`; `null`, blank strings and booleans are kept. In an update, a
    personal value that did not change is left out of both sides, so two masked sides always mean
    it changed; inside json values, the same at every depth. A bulk update's summary says a personal
    column `{"changed": true}`, never its value.
  - **Where:** as each row is sent (`ezlogs.row_json`). Capture is unchanged: the raw value sits only
    in this database's own `ezlogs.outbox` until its row is sent, and no table re-attaches on upgrade.
    A post is now sized from the rows as captured (`ezlogs.row_bytes`) and masked only for the rows it
    sends; one that grew past the limit sends half its rows.
  - `ezlogs.name_records` refuses a personal column ("holds personal data"); one chosen with an
    earlier version is no longer sent, and those rows are named by their default columns again.
  What this costs, on purpose: a business's own address or phone (a venue's street) is hidden too,
  since the rule reads names, not intent; searching EZLogs for a phone number finds nothing. Leave
  out more with `ezlogs.ignore_columns` or `ezlogs.untrack`; there is no switch to send these values.

## 1.5.5

- **More credential names are never sent.** A column (or a key inside json) whose name contains
  `jwt`, `webhook_url` (a Slack or Discord webhook), `connection_string`, `database_url`, `access_key`, `auth_key`, `session_key`, `license_key`, `encryption_key`, `ssh_key`, `master_key`, `mnemonic`, `seed_phrase`, `auth_code`, `reset_code`, `invite_code`, `magic_link`, and `dsn` as a whole word is left out, as `password` and `token` always were; a table named like one is not
  recorded. Same list as ezlogs-nextjs 0.4.17, the Rails agent 0.2.23 and the EZLogs server, which
  masks them on arrival for older installs too. Tables re-attach on their own (`patterns_version`
  `p3`), a few per flush run.
- **No warnings in Supabase's Security Advisor.** Every `ezlogs` function now pins its
  `search_path` (lint `function_search_path_mutable`); nothing was reachable before (the schema is
  closed to the API roles), but the Advisor listed about 30 warnings.
- **Attaching tables never waits behind the cron history.** The flush job trims its own run history
  (`cron.job_run_details` has no index on `jobid`, so that reads the whole table) before it takes
  the locks attaching tables needs, not while holding them.
- **`ezlogs.uninstall()` and tracking `auth.users` / `storage.objects` wait at most 2 seconds for a
  busy table.** Uninstall then stops without removing anything ("run it again in a moment"); a
  platform table is tried again later. Before, they could wait as long as the table was held, and
  the app's queries on it queued behind them.
- **`ezlogs.uninstall()` also removes its own job's run history** (`cron.job_run_details` rows of
  `ezlogs-flush`), and says what stays: your data, and pg_cron and pg_net (other features may use them).
- `connect()` with a key that isn't a database key names the page by its new name (Install & keys).
- The file says at the top why your editor warns about DELETE and DROP: each one touches only
  EZLogs' own rows, job history, functions, triggers, key and schema.

## 1.5.4

- Rows that existed before the install are named. EZLogs learned a row's name only from a change
  it captured, so a new booking of a class nobody changed since read "Created booking #67ab…6d59".
  Once, from the flush job after `connect()`, the install sends the id and name of existing rows
  of each tracked table another app table points to by a foreign key (the classes bookings point
  to), as rows of schema `ezlogs`, table `record_names`: `{table, id, name}`, nothing else. The
  name is the column EZLogs names that table's rows by (`ezlogs.name_records`, else `name`,
  `title`, `number`, `label`, `<record>_number`), never a column named like a secret or one left
  out with `ignore_columns`. Left out: a table with one row per sign-in account (a foreign key to
  `auth.users` on a column unique on its own: `profiles.id`, a `user_id UNIQUE`; a plain
  `created_by` pointing there does not count), one named like people or the accounts they belong to (whole name or last word, singular:
  the server's person and tenant nouns, `members`, `customers`, `team_members`, `companies`), and
  one with a column for a person's name, email or phone. A name list can't recognise every table
  of people (`coaches`, `students`): leave any table out with `select ezlogs.untrack('public.<table>');`.
  At most 1,000 rows per table (the highest keys, read through the primary key) and 10,000 in
  all, small tables first. Sent once per install (`ezlogs.names_sent`, `ezlogs.state.names_sent_at`):
  a table a migration holds locked is tried again at the next reconcile, and re-applying the
  file or running `connect` again sends nothing more; an install upgraded from 1.5.3 sends them
  once, at its next flush. EZLogs keeps them, until the account is deleted, only to name those rows from that moment on
  (the newest name it knows at the time of an action wins): no action, no Timeline entry, no alert,
  no count, and an action before the install is never renamed. Servers older than this skip
  such rows.

## 1.5.3

- A database that never ran `ezlogs.connect()` records nothing. A Supabase branch, a preview, a
  `db reset` or a staging copy that applies this file (and `name_records`, `ignore_columns` or
  `track`) but never connects used to fill `ezlogs.outbox` with rows nothing would ship or trim.
- Renaming a column re-attaches its table at once. The schema-change trigger missed
  `ALTER TABLE ... RENAME COLUMN` (reported as a 'table column'), so the table's capture failed
  (the write still succeeded) until the flush job's next re-attach.
- A table with old-style INHERITS parents or children is captured row by row. Since 1.5.0 a write
  through the parent recorded a child's rows twice, or under the parent's name (the parent's
  statement capture sees them, and so may the child's own capture); now each row is recorded once,
  under its own table. A table the schema-change trigger or the flush job could not lock at once
  is tried again on the flush job's next run (5 seconds), not 10 minutes later.

## 1.5.2

- A change made by a pg_cron job now shows who made it: EZLogs names it "Scheduled job"
  instead of nobody. A write with no login and no server-agent actor, made in a pg_cron
  session (`application_name` 'pg_cron'), sends `claims: {"scheduler": "pg_cron"}`. Writes
  with a login are unchanged; other writes without one still send no claims.

## 1.5.1

- A password change and a password-reset request now show in EZLogs. `auth.users` keeps its
  fixed column list (still no hash, no token); an update of the password sends only
  `pw_changed: true`, and `recovery_sent_at` (when Auth sent a reset email) joins the list.
  An update touching only tokens still records nothing.
