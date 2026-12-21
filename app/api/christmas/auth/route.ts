import { createHash } from "node:crypto";
import { NextRequest, NextResponse } from "next/server";
import { getChristmasSupabase } from "../../../../lib/christmasSupabase";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

export async function GET(request: NextRequest) {
  const key = request.nextUrl.searchParams.get("key") ?? "";
  const headers = { "Cache-Control": "no-store", "Referrer-Policy": "no-referrer" };
  if (!/^[a-f0-9]{64}$/.test(key)) {
    return NextResponse.json({ error: "Invalid access link" }, { status: 403, headers });
  }
  try {
    const hash = createHash("sha256").update(key).digest("hex");
    const db = getChristmasSupabase();
    const { data, error } = await db.from("christmas_sessions")
      .select("id").eq("token_hash", hash).maybeSingle();
    if (error) {
      return NextResponse.json({ error: "Unable to verify access" }, { status: 503, headers });
    }
    if (!data) {
      return NextResponse.json({ error: "Invalid access link" }, { status: 403, headers });
    }
    const response = NextResponse.redirect(new URL("/christmas", request.url), { status: 303, headers });
    response.cookies.set("christmas_access", key, {
      httpOnly: true,
      secure: process.env.NODE_ENV === "production",
      sameSite: "lax",
      path: "/",
      maxAge: 60 * 60 * 24 * 30,
    });
    return response;
  } catch {
    return NextResponse.json({ error: "Unable to verify access" }, { status: 503, headers });
  }
}
