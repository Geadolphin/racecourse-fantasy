import { createClient } from "@supabase/supabase-js";

export function getChristmasSupabase() {
  if (typeof window !== "undefined") {
    throw new Error("Christmas database access is server-only.");
  }

  const url = process.env.NEXT_PUBLIC_SUPABASE_URL;
  const key = process.env.SUPABASE_SERVICE_ROLE_KEY;

  if (!url || !key) {
    throw new Error("Christmas database configuration is missing.");
  }

  return createClient(url, key, {
    auth: {
      persistSession: false,
      autoRefreshToken: false,
      detectSessionInUrl: false,
    },
  });
}
