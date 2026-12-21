import { NextRequest } from 'next/server';
import { context, progress, reply } from '../../../../lib/christmasGame';
export const runtime = 'nodejs';
export const dynamic = 'force-dynamic';
export async function GET(request: NextRequest) {
  try {
    const ctx = await context(request);
    if(!ctx) return reply({authenticated:false},401);
    const p = await progress(ctx);
    return reply({authenticated:true,status:ctx.session.status,balance_cents:ctx.session.balance_cents,current_round:p.next?.round_id ?? null,completed_challenges:p.done.length,total_challenges:p.challenges.length});
  } catch { return reply({error:'Unable to load progress'},503); }
}
