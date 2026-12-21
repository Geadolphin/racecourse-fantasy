import { NextRequest } from 'next/server';
import { context, progress, reply } from '../../../../lib/christmasGame';
export const runtime = 'nodejs';
export const dynamic = 'force-dynamic';
const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const counts: Record<string,number> = {pub_quiz:10,name_that_tune:5,name_the_year:5,higher_lower:5,wordle:1,connections:1,mystery_code:1,family:23,flags:10,logos:10,order:5,estimator:5,ultimate_quiz:15,perfect_ten:10,price_right:5,last_question:1};
const puzzles = ['wordle','connections','mystery_code'];
export async function GET(request: NextRequest) {
  try {
    const ctx = await context(request);
    if(!ctx) return reply({authenticated:false},401);
    const p = await progress(ctx);
    const challenge = ctx.session.status==='playing' ? p.next : null;
    const attempt = challenge ? p.attempts.find(a=>a.challenge_id===challenge.id) ?? null : null;
    let question = null;
    let answers: unknown[] = [];
    if(attempt?.status==='in_progress' && challenge) {
      const result = await ctx.db.from('christmas_answers').select('submission_number,question_id,response,is_correct').eq('attempt_id',attempt.id).order('submission_number');
      if(result.error) throw result.error;
      answers = result.data;
      const q = await ctx.db.from('christmas_questions').select('id,position,prompt').eq('challenge_id',challenge.id).eq('attempt_number',attempt.attempt_number).eq('position',puzzles.includes(challenge.id)?1:answers.length+1).maybeSingle();
      if(q.error) throw q.error;
      question = q.data;
    }
    return reply({status:ctx.session.status,balance_cents:ctx.session.balance_cents,challenge,attempt,question,answers,next_submission_number:answers.length+1,completed_challenges:p.done.length});
  } catch { return reply({error:'Unable to load challenge'},503); }
}
export async function POST(request: NextRequest) {
  try {
    if(request.headers.get('origin') !== request.nextUrl.origin) return reply({error:'Invalid origin'},403);
    const ctx = await context(request);
    if(!ctx) return reply({authenticated:false},401);
    const body = await request.json();
    if(body?.action==='start') {
      const p = await progress(ctx);
      if(ctx.session.status!=='playing' || !p.next) return reply({error:'No available challenge'},409);
      const prior = p.attempts.find(a=>a.challenge_id===p.next!.id);
      const number = prior ? prior.attempt_number+(prior.status==='failed'?1:0) : 1;
      const q = await ctx.db.from('christmas_questions').select('position').eq('challenge_id',p.next.id).eq('attempt_number',number);
      if(q.error) throw q.error;
      if(q.data.length!==counts[p.next.id] || !Array.from({length:counts[p.next.id]},(_,i)=>i+1).every(i=>q.data.some(x=>x.position===i))) return reply({error:'Challenge content is not ready'},409);
      const r = await ctx.db.rpc('christmas_start_attempt',{p_session_id:ctx.session.id});
      if(r.error) return reply({error:'Unable to start challenge'},409);
      return reply(r.data);
    }
    if(body?.action!=='answer' || typeof body.attempt_id!=='string' || !uuid.test(body.attempt_id) || typeof body.question_id!=='string' || !uuid.test(body.question_id) || !Number.isInteger(body.submission_number) || body.submission_number<1 || body.response==null || JSON.stringify(body.response).length>4000) return reply({error:'Invalid submission'},400);
    const a = await ctx.db.from('christmas_attempts').select('challenge_id').eq('id',body.attempt_id).eq('session_id',ctx.session.id).maybeSingle();
    if(a.error) throw a.error;
    if(!a.data) return reply({error:'Invalid attempt'},404);
    const base = {p_session_id:ctx.session.id,p_attempt_id:body.attempt_id,p_question_id:body.question_id};
    if(a.data.challenge_id==='pub_quiz' && (!Number.isInteger(body.response)||body.response<0||body.response>3)) return reply({error:'Invalid option'},400);
    const r = await ctx.db.rpc('christmas_submit_with_feedback',{...base,p_submission_number:body.submission_number,p_response:body.response});
    if(r.error) return reply({error:'Answer could not be accepted'},409);
    return reply(r.data);
  } catch { return reply({error:'Unable to process request'},503); }
}
