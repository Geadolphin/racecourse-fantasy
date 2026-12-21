import { NextRequest } from "next/server";
import { context, reply } from "../../../../lib/christmasGame";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

const actions = ["state", "decision", "category", "answer"];
const categories = [
  "AFL", "Gaming", "Music", "Family",
  "General Knowledge", "Languages", "Farming", "Urban Planning",
];

export async function POST(request: NextRequest) {
  if (request.headers.get("origin") !== request.nextUrl.origin) {
    return reply({ error: "Invalid origin" }, 403);
  }

  try {
    const ctx = await context(request);
    if (!ctx) return reply({ authenticated: false }, 401);

    let body: unknown;
    try {
      body = await request.json();
    } catch {
      return reply({ error: "Invalid request" }, 400);
    }
    if (!body || typeof body !== "object" || Array.isArray(body)) {
      return reply({ error: "Invalid request" }, 400);
    }
    const { action, value } = body as { action?: unknown; value?: unknown };
    if (typeof action !== "string" || !actions.includes(action)) {
      return reply({ error: "Invalid action" }, 400);
    }
    if (action === "decision" && value !== "cash_out" && value !== "risk") {
      return reply({ error: "Choose cash out or double or nothing" }, 400);
    }
    if (action === "category" && (typeof value !== "string" || !categories.includes(value))) {
      return reply({ error: "Invalid category" }, 400);
    }
    if (action === "answer" && (typeof value !== "string" || !value.trim() || value.length > 200)) {
      return reply({ error: "Enter an answer" }, 400);
    }
    const { data, error } = await ctx.db.rpc("christmas_finale_action", {
      p_session_id: ctx.session.id,
      p_action: action,
      p_value: action === "state" || typeof value !== "string" ? null : value,
    });
    if (error) {
      return reply({ error: "The finale is unavailable or your choice is already locked. Reload your saved progress." }, 409);
    }
    if (!data || typeof data !== "object") {
      return reply({ error: "Unable to load the finale" }, 503);
    }
    return reply(data);
  } catch {
    return reply({ error: "Unable to access the finale. Please try again." }, 503);
  }
}
