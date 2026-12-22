// Supabase Edge Function: import-race-results (interim-or-official auto-finalisation)
// Required environment: SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY; CRON_SECRET required for scheduled imports.
import { createClient } from "npm:@supabase/supabase-js@2";
import { load } from "npm:cheerio@1.0.0";

const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
  auth: { autoRefreshToken: false, persistSession: false },
});

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, x-supabase-api-version",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Access-Control-Max-Age": "86400",
};
const json = (value: unknown, status = 200) => new Response(JSON.stringify(value), {
  status,
  headers: { ...corsHeaders, "Content-Type": "application/json" },
});
const norm = (s: string) => s.normalize("NFKD").replace(/[\u0300-\u036f]/g, "")
  .replace(/\([^)]*\)/g, " ").replace(/[^a-z0-9]/gi, "").toUpperCase();

// Match known racecourse aliases without weakening state validation.
function canonicalCourse(name: string): string {
  const n = norm(name);
  const aliases: Record<string, string> = {
    RANDWICK: "RANDWICK", ROYALRANDWICK: "RANDWICK",
    ROSEHILL: "ROSEHILL", ROSEHILLGARDENS: "ROSEHILL",
    FLEMINGTON: "FLEMINGTON", CAULFIELD: "CAULFIELD",
    SANDOWN: "SANDOWN", SANDOWNHILLSIDE: "SANDOWN", SPORTSBETSANDOWNHILLSIDE: "SANDOWN",
    SANDOWNLAKESIDE: "SANDOWN", LADBROKESPARK: "SANDOWN",
    LADBROKESPARKHILLSIDE: "SANDOWN", LADBROKESPARKLAKESIDE: "SANDOWN",
    MOONEEVALLEY: "MOONEEVALLEY",
    SOUTHSIDECRANBOURNE: "CRANBOURNE",
    SPORTSBETBALLART: "BALLARAT",
    SOUTHSIDEPAKENHAM: "PAKENHAM",
  };
  return aliases[n] ?? n;
}

type SourceRow = { position: number | null; saddlecloth: number; name: string };
function parseMeeting(html: string): Map<number, SourceRow[]> {
  const $ = load(html);
  const result = new Map<number, SourceRow[]>();
  $("table").each((_, table) => {
    const headers = $(table).find("tr").first().find("th,td")
      .map((_, c) => $(c).text().trim().toLowerCase()).get();
    const finish = headers.findIndex(h => h === "finish");
    const number = headers.findIndex(h => h === "no." || h === "no");
    const horse = headers.findIndex(h => h === "horse");
    if (finish < 0 || number < 0 || horse < 0) return;
    const context = $(table).prevAll().slice(0, 12).map((_, e) => $(e).text()).get().join(" ")
      + " " + $(table).parent().prevAll().slice(0, 5).map((_, e) => $(e).text()).get().join(" ");
    const match = context.match(/Race\s+(\d+)\s*[-–]\s*\d{1,2}:\d{2}/i);
    if (!match) return;
    const raceNumber = Number(match[1]);
    const rows: SourceRow[] = [];
    $(table).find("tr").slice(1).each((_, tr) => {
      const cells = $(tr).children("td");
      // Racing Australia marks emergency runners with an "e" suffix (e.g. 17e).
      // Strip only that suffix; do not accept arbitrary non-numeric identifiers.
      const noText = $(cells[number]).text().replace(/\u00a0/g, " ").trim();
      // Supports 17, 17e, 17 e, and emergency markers rendered as superscripts.
      // Reject unrelated identifiers instead of silently matching the wrong horse.
      const noMatch = noText.match(/^(\d+)\s*(?:e|emergency)?\s*[.)]?$/i);
      const no = noMatch ? Number(noMatch[1]) : NaN;
      const name = $(cells[horse]).text().trim();
      const posText = $(cells[finish]).text().trim();
      const position = /^\d+$/.test(posText) ? Number(posText) : null;
      if (Number.isInteger(no) && no > 0 && name) rows.push({ saddlecloth: no, name, position });
    });
    if (rows.length) result.set(raceNumber, rows);
  });
  return result;
}

// Only explicit race-level INTERIM RESULTS or OFFICIAL RESULTS labels authorise finalisation.
// Meeting-level "Finalised" text does NOT count. An unrecognised status needs review.
function raceResultStatus(html: string, raceNumber: number): "official" | "interim" | "unknown" {
  const $ = load(html);
  $("script, style, nav, header, footer").remove();
  const text = $("body").text().replace(/\s+/g, " ");
  const headings = [...text.matchAll(/\bRace\s+(\d+)\s*[-–]\s*\d{1,2}:\d{2}\s*(?:AM|PM)?\b/gi)];
  const idx = headings.findIndex(m => Number(m[1]) === raceNumber);
  if (idx < 0) return "unknown";
  const start = headings[idx].index! + headings[idx][0].length;
  const end = idx + 1 < headings.length ? headings[idx + 1].index! : text.length;
  const section = text.slice(start, end);
  if (/\bINTERIM\s+RESULTS\b/i.test(section)) return "interim";
  if (/\bOFFICIAL\s+RESULTS\b/i.test(section)) return "official";
  return "unknown";
}

async function log(race_id: string, status: string, message: string) {
  const { data: old } = await db.from("race_result_import_logs").select("attempts")
    .eq("race_id", race_id).maybeSingle();
  await db.from("race_result_import_logs").upsert({
    race_id, status, message,
    checked_at: new Date().toISOString(), updated_at: new Date().toISOString(),
    attempts: (old?.attempts ?? 0) + 1,
  });
}

async function processRace(race: any, manual: boolean) {
  const raceId = race.id as string;
  if (race.status === "official" || race.status === "cancelled" || race.status === "abandoned") return "Skipped resolved race";
  const due = new Date(race.scheduled_start).getTime() + 20 * 60_000;
  if (!manual && Date.now() < due) return "Not due";
  const course = race.racecourse?.name;
  const courseId = race.racecourse?.id;
  const state = race.racecourse?.state?.trim().toUpperCase();
  if (!courseId || !course || !state || race.racecourse?.country !== "Australia") {
    await log(raceId, "needs_review", "Australian racecourse and state required for Racing Australia imports");
    return "Manual results required";
  }
  const { data: config, error: configError } = await db.from("round_results_sources").select("results_url")
    .eq("round_id", race.round_id).eq("racecourse_id", courseId).eq("enabled", true).maybeSingle();
  if (configError) throw new Error(configError.message);
  if (!config) { await log(raceId, "waiting", `No ${course} URL saved`); return "Waiting for URL"; }
  let url: URL;
  try { url = new URL(config.results_url); }
  catch { await log(raceId, "needs_review", "Invalid results URL"); return "Needs review"; }
  if (url.protocol !== "https:" || url.hostname !== "www.racingaustralia.horse" ||
      url.pathname !== "/FreeFields/Results.aspx" || !url.searchParams.get("Key")) {
    await log(raceId, "needs_review", "Invalid results URL"); return "Needs review";
  }
  const key = url.searchParams.get("Key")!.split(",");
  if (key.length !== 3 || key[1].trim().toUpperCase() !== state ||
      canonicalCourse(key[2]) !== canonicalCourse(course)) {
    await log(raceId, "needs_review", "Meeting URL does not match racecourse"); return "Needs review";
  }
  const response = await fetch(url.toString(), {
    headers: { "user-agent": "RacecourseFantasyResultsImporter/1.0" },
    signal: AbortSignal.timeout(12000),
  });
  if (!response.ok) { await log(raceId, "error", `Source returned HTTP ${response.status}`); return "Fetch error"; }
  const html = await response.text();
  const sourceStatus = raceResultStatus(html, race.race_number);
  const parsed = parseMeeting(html).get(race.race_number);
  if (!parsed?.some(r => r.position === 1)) {
    await log(raceId, "waiting", "Results not yet published or parser could not identify race"); return "Waiting";
  }
  const { data: entries, error } = await db.from("race_entries")
    .select("id, saddlecloth_number, entry_status, horse:horses(name)").eq("race_id", raceId);
  if (error || !entries?.length) throw new Error(error?.message ?? "No race entries");
  const byNumber = new Map<number, SourceRow>();
  for (const r of parsed) {
    if (byNumber.has(r.saddlecloth)) { await log(raceId, "needs_review", "Duplicate saddlecloth on source"); return "Needs review"; }
    byNumber.set(r.saddlecloth, r);
  }
  const used = new Set<number>();
  const payload: { race_entry_id: string; finishing_position: number | null; result_status: string; is_dead_heat: boolean }[] = [];
  for (const entry of entries as any[]) {
    const r = byNumber.get(entry.saddlecloth_number);
    if (r && norm(r.name) !== norm(entry.horse?.name ?? "")) {
      await log(raceId, "needs_review", `Horse mismatch: #${entry.saddlecloth_number}: ${r.name}`);
      return "Needs review";
    }
    if (r) used.add(r.saddlecloth);
    if (!r && entry.entry_status === "runner") {
      const sourceNumbers = [...byNumber.keys()].sort((a, b) => a - b).join(", ");
      const sameName = parsed.find(row => norm(row.name) === norm(entry.horse?.name ?? ""));
      const detail = sameName
        ? `Source lists ${sameName.name} as #${sameName.saddlecloth}, database expects #${entry.saddlecloth_number}`
        : `Source saddlecloths: ${sourceNumbers || "none"}`;
      await log(raceId, "needs_review", `Missing runner: ${entry.horse?.name} (#${entry.saddlecloth_number}). ${detail}`);
      return "Needs review";
    }
    if (r?.position && entry.entry_status !== "runner") {
      await log(raceId, "needs_review", `Scratched entry appears as finisher: ${r.name}`); return "Needs review";
    }
    payload.push({ race_entry_id: entry.id,
      finishing_position: r?.position ?? null,
      result_status: !r || !r.position ? "scratched" : "finished",
      is_dead_heat: false });
  }
  if (parsed.some(r => r.position === null && used.has(r.saddlecloth) &&
      (entries as any[]).some(e => e.saddlecloth_number === r.saddlecloth && e.entry_status === "runner"))) {
    await log(raceId, "needs_review", "Unplaced runner: scratching/non-finisher requires review"); return "Needs review";
  }
  if (parsed.length !== entries.length) {
    await log(raceId, "needs_review", `Source has ${parsed.length} rows; database has ${entries.length} entries`);
    return "Needs review";
  }
  const positions = payload.filter(p => p.finishing_position !== null).map(p => p.finishing_position!);
  for (const p of payload) if (p.finishing_position !== null)
    p.is_dead_heat = positions.filter(x => x === p.finishing_position).length > 1;
  if (positions.length < 2 || !positions.includes(1)) {
    await log(raceId, "waiting", "Incomplete results"); return "Waiting";
  }
  if (sourceStatus !== "official" && sourceStatus !== "interim") {
    const message = `Preview matched ${payload.length} entries; no explicit race-level INTERIM RESULTS or OFFICIAL RESULTS label found`;
    await log(raceId, "needs_review", message);
    return { status: "preview_ready", message, preview: payload };
  }

  // Reuse the existing atomic database function for points, prices, and leaderboards.
  // Never permit automated corrections to a race that is already official.
  const { data: finalised, error: finaliseError } = await db.rpc("finalise_race_results", {
    p_race_id: raceId,
    p_results: payload,
    p_allow_official_edit: false,
  });
  if (finaliseError || !finalised?.success) {
    await log(raceId, "needs_review", `${sourceStatus} source matched, but finalisation failed: ${finaliseError?.message ?? "Unknown response"}`);
    return { status: "needs_review", message: "Finalisation failed; requires review" };
  }
  await log(raceId, "official", `Automatically finalised ${payload.length} verified entries from ${sourceStatus} results`);
  return { status: "official", message: `Automatically finalised ${payload.length} entries from ${sourceStatus} results` };
}

Deno.serve(async (req) => {
  // Browser CORS preflight must succeed without a user token.
  if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: corsHeaders });
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405);
  try {
    const authHeader = req.headers.get("authorization") ?? "";
    const cronSecret = Deno.env.get("CRON_SECRET");
    const isCron = Boolean(cronSecret && req.headers.get("x-cron-secret") === cronSecret);
    if (!isCron) {
      const token = authHeader.replace(/^Bearer\s+/i, "");
      if (!token || token === authHeader) return json({ error: "Unauthorized" }, 401);
      const { data: { user }, error } = await db.auth.getUser(token);
      if (error || !user) return json({ error: "Unauthorized" }, 401);
      const { data: admin } = await db.from("profiles").select("is_admin").eq("id", user.id).single();
      if (!admin?.is_admin) return json({ error: "Admin access required" }, 403);
    }
    const body = await req.json().catch(() => ({}));
    const manual = Boolean(body.race_id);
    let query = db.from("races")
      .select("id,round_id,race_number,scheduled_start,status,racecourse:racecourses(id,name,state,country)")
      .in("status", ["scheduled", "running"]);
    if (manual) query = query.eq("id", body.race_id);
    else query = query.lte("scheduled_start", new Date(Date.now() - 20 * 60_000).toISOString()).limit(100);
    const { data: races, error } = await query;
    if (error) throw error;
    const results = [];
    for (const race of races ?? []) {
      try {
        const outcome = await processRace(race, manual);
        results.push({ race_id: race.id, ...(typeof outcome === "string" ? { message: outcome } : outcome) });
      }
      catch (e) { await log(race.id, "error", String(e)); results.push({ race_id: race.id, error: String(e) }); }
    }
    return json({ message: `Checked ${results.length} races`, results });
  } catch (e) {
    return json({ error: String(e) }, 500);
  }
});