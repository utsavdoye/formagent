import { supabaseServer } from "./supabase/server.js";

// Per-account limits on the AI calls, kept by the database (take_ai_quota in
// supabase/2026-12-security.sql) so they hold across every server instance.
// The AI key is shared by everyone, so without this one account — or one
// script with a free sign-up — could use up the whole day's quota and leave
// every teacher staring at "could not be reached".
//
// Fails open: if the database function is missing (SQL not run yet) or the
// database blips, the call goes ahead. A teacher mid-sentence matters more
// than a perfect count.
export async function takeAiQuota(kind) {
  const supabase = await supabaseServer();
  if (!supabase) return true;
  const { data, error } = await supabase.rpc("take_ai_quota", { p_kind: kind });
  if (error) {
    const missing = error.code === "PGRST202" || error.code === "42883";
    if (!missing) console.error("take_ai_quota:", error.message);
    return true;
  }
  return data === true;
}
