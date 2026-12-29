import { supabaseServer, supabasePublic, currentUser } from "./supabase/server.js";
import { mergeFields } from "./schema.js";

// Every owner-side query pulls the same columns, so they live in one place.
const FORM_COLS =
  "id, user_id, workspace_id, title, description, submit_label, thank_you, fields, " +
  "is_open, closes_at, response_count, accent, logo_url, created_at";

// The database stores snake_case columns; the rest of the app speaks camelCase.
function toForm(row) {
  if (!row) return null;
  return {
    id: row.id,
    userId: row.user_id,
    workspaceId: row.workspace_id,
    title: row.title,
    description: row.description || "",
    submitLabel: row.submit_label || "Submit",
    thankYou: row.thank_you || "",
    fields: Array.isArray(row.fields) ? row.fields : [],
    open: row.is_open !== false,
    closesAt: row.closes_at || null,
    accent: row.accent || "",
    logoUrl: row.logo_url || "",
    createdAt: row.created_at,
    responseCount: Array.isArray(row.responses)
      ? row.responses[0]?.count ?? 0
      : row.response_count ?? undefined,
  };
}

function toWorkspace(row) {
  return { id: row.id, name: row.name, createdAt: row.created_at };
}

export class NotSignedIn extends Error {
  constructor() {
    super("Not signed in.");
    this.code = "not_signed_in";
  }
}

async function authed() {
  const supabase = await supabaseServer();
  if (!supabase) throw new NotSignedIn();
  const user = await currentUser();
  if (!user) throw new NotSignedIn();
  return { supabase, user };
}

// --- workspaces -------------------------------------------------------------

export async function listWorkspaces() {
  const { supabase } = await authed();
  const { data, error } = await supabase
    .from("workspaces")
    .select("id, name, created_at")
    .order("created_at", { ascending: true });
  if (error) throw new Error(error.message);
  return (data || []).map(toWorkspace);
}

export async function createWorkspace(name) {
  const { supabase, user } = await authed();
  const clean = String(name || "").trim().slice(0, 60);
  if (!clean) throw new Error("Give the section a name.");
  const { data, error } = await supabase
    .from("workspaces")
    .insert({ user_id: user.id, name: clean })
    .select("id, name, created_at")
    .single();
  if (error) {
    if (/too_many_sections/.test(error.message)) throw new Error("That is the most sections one account can have (100).");
    throw new Error(error.message);
  }
  return toWorkspace(data);
}

export async function renameWorkspace(id, name) {
  const { supabase } = await authed();
  const clean = String(name || "").trim().slice(0, 60);
  if (!clean) throw new Error("Give the section a name.");
  const { data, error } = await supabase
    .from("workspaces")
    .update({ name: clean })
    .eq("id", id)
    .select("id, name, created_at")
    .single();
  if (error) throw new Error(error.message);
  return toWorkspace(data);
}

// Forms inside a deleted workspace are kept — they just become unfiled.
export async function deleteWorkspace(id) {
  const { supabase } = await authed();
  const { error } = await supabase.from("workspaces").delete().eq("id", id);
  if (error) throw new Error(error.message);
}

// --- forms ------------------------------------------------------------------

export async function listForms() {
  const { supabase, user } = await authed();
  const { data, error } = await supabase
    .from("forms")
    // The answer count comes from forms.response_count, which the database
    // keeps true with a trigger. It used to be counted here by joining the
    // responses table, which made the whole "My forms" page depend on that
    // join working — and on 28 Dec 2026 a permissions change broke the join
    // and the page showed "0 forms" to a teacher whose forms were all fine.
    .select(FORM_COLS)
    .eq("user_id", user.id)
    .order("created_at", { ascending: false });
  if (error) throw new Error(error.message);
  return (data || []).map(toForm);
}

export async function createForm(form, workspaceId, id) {
  const { supabase, user } = await authed();

  let targetWorkspace = null;
  if (workspaceId) {
    // Make sure the workspace really is theirs before filing anything in it.
    const { data: ws } = await supabase
      .from("workspaces")
      .select("id")
      .eq("id", workspaceId)
      .maybeSingle();
    if (ws) targetWorkspace = ws.id;
  }

  const { data, error } = await supabase
    .from("forms")
    .insert({
      id,
      user_id: user.id,
      workspace_id: targetWorkspace,
      title: form.title,
      description: form.description,
      submit_label: form.submitLabel,
      thank_you: form.thankYou,
      fields: form.fields,
      is_open: true,
      closes_at: form.closesAt ? new Date(form.closesAt).toISOString() : null,
    })
    .select(`${FORM_COLS}`)
    .single();
  if (error) {
    if (/too_many_forms/.test(error.message)) throw new Error("That is the most forms one account can have (500). Delete an old one first.");
    if (/forms_size_sane/.test(error.message)) throw new Error("This form is too big to save. Remove some questions or shorten the text.");
    throw new Error(error.message);
  }
  return toForm(data);
}

export async function getOwnForm(id) {
  const { supabase, user } = await authed();
  const { data, error } = await supabase
    .from("forms")
    .select(`${FORM_COLS}`)
    .eq("id", id)
    .eq("user_id", user.id)
    .maybeSingle();
  if (error) throw new Error(error.message);
  return toForm(data);
}

export async function updateForm(id, patch) {
  const { supabase, user } = await authed();
  const row = {};
  if (patch.workspaceId !== undefined) {
    // Same check createForm makes: the section has to be one of theirs. RLS
    // does not cover a foreign key, so without this a form could be filed
    // under somebody else's section id.
    if (!patch.workspaceId) {
      row.workspace_id = null;
    } else {
      const { data: ws } = await supabase
        .from("workspaces")
        .select("id")
        .eq("id", String(patch.workspaceId))
        .maybeSingle();
      if (!ws) throw new Error("That section does not exist.");
      row.workspace_id = ws.id;
    }
  }
  if (patch.open !== undefined) row.is_open = Boolean(patch.open);
  if (patch.title !== undefined) row.title = String(patch.title).slice(0, 120);
  if (patch.thankYou !== undefined) row.thank_you = String(patch.thankYou).slice(0, 300);

  // An empty string means "no deadline", which is different from not sending
  // the field at all — that is why these compare against undefined.
  if (patch.closesAt !== undefined) {
    const raw = String(patch.closesAt || "").trim();
    if (!raw) {
      row.closes_at = null;
    } else {
      const when = new Date(raw);
      if (Number.isNaN(when.getTime())) throw new Error("That closing date does not look right.");
      row.closes_at = when.toISOString();
    }
  }

  // Only a URL inside this project's own storage is accepted, so a form can
  // never be made to hotlink an image from somewhere else.
  if (patch.logoUrl !== undefined) {
    const raw = String(patch.logoUrl || "").trim();
    if (!raw) {
      row.logo_url = null;
    } else {
      const base = process.env.NEXT_PUBLIC_SUPABASE_URL || "";
      if (base && raw.startsWith(`${base}/storage/v1/object/public/form-logos/`)) {
        row.logo_url = raw.slice(0, 500);
      } else {
        throw new Error("That image link is not one of ours.");
      }
    }
  }

  if (patch.accent !== undefined) {
    const raw = String(patch.accent || "").trim();
    if (!raw) row.accent = null;
    else if (/^#[0-9a-f]{6}$/i.test(raw)) row.accent = raw.toLowerCase();
    else throw new Error("Pick a colour from the list.");
  }

  if (Object.keys(row).length === 0) return null;

  const { data, error } = await supabase
    .from("forms")
    .update(row)
    .eq("id", id)
    .eq("user_id", user.id)
    .select(`${FORM_COLS}`)
    .single();
  if (error) throw new Error(error.message);
  return toForm(data);
}

export async function deleteForm(id) {
  const { supabase, user } = await authed();
  const { error } = await supabase
    .from("forms")
    .delete()
    .eq("id", id)
    .eq("user_id", user.id);
  if (error) throw new Error(error.message);
}

// --- responses --------------------------------------------------------------

// Pass { all: true } to pull every row (CSV export, the summary charts).
// Otherwise it hands back one page at a time, so a form with thousands of
// answers still opens instantly.
export async function listResponses(formId, { page = 1, size = 25, all = false } = {}) {
  const { supabase } = await authed();

  const form = await getOwnForm(formId);
  if (!form) return null;

  const perPage = Math.min(Math.max(Number(size) || 25, 5), 200);
  const pageNo = Math.max(Number(page) || 1, 1);

  let query = supabase
    .from("responses")
    .select("id, answers, submitted_at", { count: "exact" })
    .eq("form_id", formId)
    .order("submitted_at", { ascending: true });

  if (!all) {
    const from = (pageNo - 1) * perPage;
    query = query.range(from, from + perPage - 1);
  }

  const { data, error, count } = await query;
  if (error) throw new Error(error.message);

  // The headline numbers — how many came in today, the week's bars, when the
  // last one arrived — must describe ALL the answers, not whichever page is on
  // screen. Page 1 is the oldest 25, so working them out from the page meant
  // "today" was wrong on every form with more than 25 answers. Two small
  // queries instead: the newest timestamp, and the timestamps from the last
  // eight days (bucketed into days in the browser, which knows the time zone).
  const since = new Date(Date.now() - 8 * 86400000).toISOString();
  const [{ data: newest }, { data: recent }] = await Promise.all([
    supabase.from("responses").select("submitted_at").eq("form_id", formId)
      .order("submitted_at", { ascending: false }).limit(1),
    supabase.from("responses").select("submitted_at").eq("form_id", formId)
      .gte("submitted_at", since).order("submitted_at", { ascending: false }).limit(10000),
  ]);

  return {
    form,
    latestAt: newest?.[0]?.submitted_at || null,
    recentTimes: (recent || []).map((r) => r.submitted_at),
    total: count ?? (data || []).length,
    page: all ? 1 : pageNo,
    size: all ? (count ?? (data || []).length) : perPage,
    responses: (data || []).map((r) => ({
      id: r.id,
      answers: r.answers || {},
      submittedAt: r.submitted_at,
    })),
  };
}

// Deleting answers. The database's own rules already refuse a delete on a form
// somebody does not own, but we check first anyway so the caller gets an honest
// "not found" rather than a silent no-op that looks like success.
export async function deleteResponses(formId, ids) {
  const { supabase } = await authed();

  const form = await getOwnForm(formId);
  if (!form) return null;

  const wanted = (Array.isArray(ids) ? ids : []).filter((id) => typeof id === "string");
  if (wanted.length === 0) return { deleted: 0 };

  const { error, count } = await supabase
    .from("responses")
    .delete({ count: "exact" })
    .eq("form_id", formId)
    .in("id", wanted.slice(0, 500));

  if (error) throw new Error(error.message);
  return { deleted: count ?? wanted.length };
}

// Emptying a form completely. Separate from the above so that "delete these
// three" can never turn into "delete everything" through an empty array.
export async function deleteAllResponses(formId) {
  const { supabase } = await authed();

  const form = await getOwnForm(formId);
  if (!form) return null;

  const { error, count } = await supabase
    .from("responses")
    .delete({ count: "exact" })
    .eq("form_id", formId);

  if (error) throw new Error(error.message);
  return { deleted: count ?? 0 };
}

// --- public (no login) ------------------------------------------------------

// The public key can no longer read the forms table — if it could, anyone
// could LIST every form. One form is read by its exact id through the
// get_public_form() database function instead (supabase/2026-12-security.sql).
//
// Until that SQL has been run, the function does not exist yet, so this falls
// back to the old direct read. That way deploying the code first, and running
// the SQL a minute later, never takes the forms down in between.
export async function readPublicFormRow(id) {
  const client = supabasePublic();
  if (!client) return null;

  const { data, error } = await client.rpc("get_public_form", { p_id: id });
  if (!error) return Array.isArray(data) ? data[0] || null : data || null;

  const missing = error.code === "PGRST202" || error.code === "42883" || /function .*does not exist|Could not find the function/i.test(error.message || "");
  if (!missing) return null;

  const old = await client
    .from("forms")
    .select("id, title, description, submit_label, thank_you, fields, is_open, closes_at, accent, logo_url")
    .eq("id", id)
    .maybeSingle();
  return old.error ? null : old.data || null;
}

// What the fill-in page gets. Runs as an ordinary logged-out visitor: the
// database's own rules keep it honest, not any secret key.
export async function getPublicForm(id) {
  if (!/^[a-z0-9_-]{4,40}$/i.test(String(id || ""))) return null;
  const data = await readPublicFormRow(id);
  if (!data) return null;

  let closedReason = "";
  if (data.is_open === false) {
    closedReason = "closed";
  } else if (data.closes_at && new Date(data.closes_at).getTime() <= Date.now()) {
    closedReason = "deadline";
  }

  // Deliberately does not include user_id or workspace_id — a stranger filling
  // the form has no business knowing who owns it.
  return {
    id: data.id,
    title: data.title,
    description: data.description || "",
    submitLabel: data.submit_label || "Submit",
    thankYou: data.thank_you || "",
    fields: Array.isArray(data.fields) ? data.fields : [],
    open: !closedReason,
    closedReason,
    closesAt: data.closes_at || null,
    accent: data.accent || "",
    logoUrl: data.logo_url || "",
  };
}

export async function addPublicResponse(formId, answers, ipHash = null) {
  const client = supabasePublic();
  if (!client) throw new Error("Storage is not connected yet.");

  const { error } = await client
    .from("responses")
    .insert({ form_id: formId, answers, ip_hash: ipHash });

  // The database itself refuses a response to a form that is shut, past its
  // deadline, or full. Those come back as our own error names.
  if (error) {
    const raw = String(error.message || "");
    if (raw.includes("form_not_found")) throw new Error("Form not found.");
    if (raw.includes("form_closed")) throw new Error("This form is closed and isn't taking answers.");
    if (raw.includes("form_past_deadline")) throw new Error("The deadline for this form has passed.");
    if (raw.includes("too_many_from_you"))
      throw new Error("You have sent a lot of answers in a short time. Try again in a little while.");
    if (raw.includes("too_fast"))
      throw new Error("This form is getting an unusual number of answers right now. Try again in a minute.");
    if (raw.includes("already_sent"))
      throw new Error("We already have this response — it looks like it was sent twice.");
    if (raw.includes("file_not_uploaded"))
      throw new Error("Your file did not finish uploading. Attach it again and send.");
    if (raw.includes("answers_too_big"))
      throw new Error("One of your answers is too long. Please shorten it and send again.");
    if (raw.includes("bad_answers"))
      throw new Error("The form changed while you were filling it in. Reload the page and send again.");
    // Anything else is a database message, which can name tables and rules.
    // Log it for us; tell the person something they can act on.
    console.error("addPublicResponse:", raw);
    throw new Error("Something went wrong saving your answers. Wait a moment and send again.");
  }
}

// Editing the questions of a form that is already out in the world. The rules
// themselves live in lib/schema.js so they can be tested on their own and so the
// browser can warn before saving instead of after.
export async function updateFormFields(id, incoming) {
  const { supabase, user } = await authed();

  const form = await getOwnForm(id);
  if (!form) return null;

  const { fields, error: refusal } = mergeFields(
    form.fields,
    incoming,
    (form.responseCount || 0) > 0
  );
  if (refusal) throw new Error(refusal);

  const { data, error } = await supabase
    .from("forms")
    .update({ fields })
    .eq("id", id)
    .eq("user_id", user.id)
    .select(`${FORM_COLS}`)
    .maybeSingle();

  if (error) throw new Error(error.message);
  return toForm(data);
}
