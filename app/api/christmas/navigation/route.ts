import { createHash } from "node:crypto";
import { NextRequest, NextResponse } from "next/server";
import { getChristmasSupabase } from "../../../../lib/christmasSupabase";

export const runtime = "nodejs";
const headers = { "Cache-Control": "private, no-store" };
export async function POST(request: NextRequest) {
  const reply = (body: object, status = 200) => NextResponse.json(body, { status, headers });
  if (request.headers.get("origin") !== request.nextUrl.origin) return reply({ error: "Invalid origin" }, 403);
  const key = request.cookies.get("christmas_access")?.value ?? "";
  if (!/^[a-f0-9]{64}$/.test(key)) return reply({ error: "Unauthorized" }, 401);
  try {
    const body = await request.json();
    const transitions: Record<string, [string, string]> = {
      start: ["welcome", "rules"],
      continue: ["rules", "playing"],
      back: ["rules", "welcome"],
    };
    const action = body?.action;
    if (typeof action !== "string" || !Object.prototype.hasOwnProperty.call(transitions, action)) return reply({ error: "Invalid action" }, 400);
    const [from, to] = transitions[action];
    const db = getChristmasSupabase();
    const hash = createHash("sha256").update(key).digest("hex");
    const { data, error } = await db.from("christmas_sessions")
      .update({ status: to, updated_at: new Date().toISOString() })
      .eq("token_hash", hash).eq("status", from).is("current_challenge_id", null)
      .select("status").maybeSingle();
    if (error) return reply({ error: "Unable to save progress" }, 503);
    if (data) return reply({ status: data.status });
    const current = await db.from("christmas_sessions").select("status").eq("token_hash", hash).maybeSingle();
    if (current.error) return reply({ error: "Unable to load progress" }, 503);
    if (!current.data) return reply({ error: "Unauthorized" }, 401);
    if (current.data.status === to) return reply({ status: to });
    return reply({ error: "Screen has changed", status: current.data.status }, 409);
  } catch {
    return reply({ error: "Unable to save progress" }, 503);
  }
}
