// Real app traffic through Supabase's own services (PostgREST, Auth, Storage), the way a
// Lovable / Bolt / v0 app produces it. Prints one JSON object with what each step returned.
// Usage: node flows.mjs <step>   (env: API_URL, PUBLISHABLE_KEY, SECRET_KEY)
import { createClient } from "@supabase/supabase-js";

const url = process.env.API_URL;
const anonKey = process.env.PUBLISHABLE_KEY;
const serviceKey = process.env.SECRET_KEY;
const step = process.argv[2];
const stamp = Date.now();

// The browser module's correlation header, stamped on every request of one "click".
function clientWithCorrelation(cid) {
  const fetchWithHeader = (input, init = {}) => {
    const headers = new Headers(init.headers);
    if (cid) headers.set("x-correlation-id", cid);
    return fetch(input, { ...init, headers });
  };
  return createClient(url, anonKey, { auth: { persistSession: false }, global: { fetch: fetchWithHeader } });
}

const out = {};
if (step === "user-flow") {
  const cid = `ezl_${stamp}_c0ffee01`;
  const sb = clientWithCorrelation(cid);
  const email = `ana.${stamp}@example.com`;
  const signUp = await sb.auth.signUp({ email, password: "Local-test-123!", options: { data: { full_name: "Ana Test" } } });
  out.userId = signUp.data.user?.id;
  out.email = email;
  out.cid = cid;
  out.signUp = signUp.error?.message || "ok";
  const ins = await sb.from("items").insert({ name: `item-${stamp}`, secret_token: "do-not-ship" }).select().single();
  out.insert = ins.status;
  out.itemId = ins.data?.id;
  out.update = (await sb.from("items").update({ name: `renamed-${stamp}` }).eq("id", ins.data.id)).status;
  out.rpc = (await sb.rpc("add_item", { p_name: `rpc-${stamp}` })).status;
  const up = await sb.storage.from("files").upload(`${out.userId}/brief-${stamp}.txt`, new Blob(["hello"], { type: "text/plain" }), { contentType: "text/plain" });
  out.upload = up.error?.message || "ok";
  out.remove = (await sb.storage.from("files").remove([`${out.userId}/brief-${stamp}.txt`])).error?.message || "ok";
  out.delete = (await sb.from("items").delete().eq("id", ins.data.id)).status;
  const dup = await sb.from("items").insert({ name: "fixed-duplicate-name" });
  const dup2 = await sb.from("items").insert({ name: "fixed-duplicate-name" });
  out.duplicate = [dup.status, dup2.status];
  out.signIn = (await sb.auth.signInWithPassword({ email, password: "Local-test-123!" })).error?.message || "ok";
} else if (step === "anon") {
  const sb = clientWithCorrelation(null);
  out.anon = (await sb.from("feedback").insert({ message: `hi ${stamp}` })).status;
} else if (step === "service") {
  const admin = createClient(url, serviceKey, { auth: { persistSession: false } });
  out.service = (await admin.from("items").insert({ name: `server-${stamp}` })).status;
} else if (step === "flood") {
  // An app user who writes as much as one request may (10 MB in one transaction), to fill the outbox.
  const sb = clientWithCorrelation(null);
  const email = `mallory.${stamp}@example.com`;
  const r = await sb.auth.signUp({ email, password: "Local-test-123!" });
  out.userId = r.data.user?.id;
  out.email = email;
  // Requests of 100 rows each (more in one statement are recorded as one bulk row), values that don't compress.
  const noise = () => Array.from(crypto.getRandomValues(new Uint8Array(1500)), (b) => b.toString(16).padStart(2, "0")).join("");
  const statuses = [];
  for (let n = 0; n < 5; n++) {
    statuses.push((await sb.from("items").insert(Array.from({ length: 100 }, (_, i) => ({ name: `flood-${stamp}-${n}-${i}`, notes: noise() })))).status);
  }
  out.flood = statuses.every((s) => s === 201) ? 201 : statuses;
} else if (step === "write-as") {
  const sb = clientWithCorrelation(null);
  out.signIn = (await sb.auth.signInWithPassword({ email: process.argv[3], password: "Local-test-123!" })).error?.message || "ok";
  out.insert = (await sb.from("items").insert({ name: process.argv[4] })).status;
} else if (step === "accounts") {
  // Accounts the app's server makes with the Admin API (a person's own sign-up: user-flow).
  const admin = createClient(url, serviceKey, { auth: { persistSession: false } }).auth.admin;
  const idOf = (r, key) => { out[key] = r.data?.user?.id; return r.error?.message || "ok"; };
  out.admin = idOf(await admin.createUser({ email: `made.${stamp}@example.com`, password: "Local-test-123!" }), "adminId");
  out.confirmed = idOf(await admin.createUser({ email: `ops.${stamp}@example.com`, password: "Local-test-123!", email_confirm: true }), "confirmedId");
  // A real invitation: Auth sends its email to the stack's own mail catcher.
  out.invite = idOf(await admin.inviteUserByEmail(`guest.${stamp}@example.com`), "inviteId");
  out.link = idOf(await admin.generateLink({ type: "magiclink", email: `link.${stamp}@example.com` }), "linkId");
} else if (step === "admin-only") {
  const admin = createClient(url, serviceKey, { auth: { persistSession: false } }).auth.admin;
  const r = await admin.createUser({ email: `made.${stamp}@example.com`, password: "Local-test-123!" });
  out.created = r.error?.message || "ok";
  out.userId = r.data?.user?.id;
} else if (step === "signup-only") {
  const sb = clientWithCorrelation(null);
  const r = await sb.auth.signUp({ email: `bob.${stamp}@example.com`, password: "Local-test-123!" });
  out.signUp = r.error?.message || "ok";
  out.userId = r.data.user?.id;
}
console.log(JSON.stringify(out));
