import { createHash } from 'node:crypto';
import { NextRequest, NextResponse } from 'next/server';
import { getChristmasSupabase } from './christmasSupabase';
export const headers = { 'Cache-Control': 'private, no-store', 'Referrer-Policy': 'no-referrer' };
export const reply = (body: unknown, status = 200) => NextResponse.json(body, { status, headers });
export async function context(request: NextRequest) {
  const key = request.cookies.get('christmas_access')?.value ?? '';
  if (!/^[a-f0-9]{64}$/.test(key)) return null;
  const db = getChristmasSupabase();
  const {data: session,error} = await db.from('christmas_sessions').select('id,status,balance_cents,current_challenge_id').eq('token_hash',createHash('sha256').update(key).digest('hex')).maybeSingle();
  if (error) throw error;
  return session ? {db,session} : null;
}
export async function progress(ctx: NonNullable<Awaited<ReturnType<typeof context>>>) {
  const {db,session} = ctx;
  const [ch,at] = await Promise.all([
    db.from('christmas_challenges').select('id,round_id,position,name,reward_cents,max_attempts').order('round_id').order('position'),
    db.from('christmas_attempts').select('id,challenge_id,attempt_number,status,score,state').eq('session_id',session.id).order('attempt_number',{ascending:false})
  ]);
  if(ch.error || at.error) throw new Error('Progress unavailable');
  const done = ch.data.filter(c => at.data.some(a => a.challenge_id===c.id && (['passed','completed'].includes(a.status) || (a.status==='failed' && a.attempt_number===c.max_attempts))));
  const next = ch.data.find(c => !done.some(d=>d.id===c.id)) ?? null;
  return {next, done, challenges:ch.data, attempts:at.data};
}
