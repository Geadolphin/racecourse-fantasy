"use client";
import { useEffect, useRef, useState } from "react";
type Prompt = {question?:string; options?:string[]; clues?:string[]; image?:string; emoji?:string; flag?:string; flag_emoji?:string; known_image?:string; unknown_image?:string; items?:string[]; tiles?:string[]; excerpt?:string; lyrics?:string; known_abv?:number; known_drink?:string; unknown_drink?:string};
type PuzzleState = {guesses?:{guess:string;tiles:string[]}[];solved_groups?:{label:string;words:string[]}[];mistakes?:number};
type Challenge = {id:string;name:string;round_id:number;position:number;reward_cents:number;max_attempts:number};
type Game = {status:string;balance_cents:number;challenge:Challenge|null;attempt:{id:string;attempt_number:number;status:string;score:number;state:PuzzleState}|null;question:{id:string;position:number;prompt:Prompt}|null;next_submission_number:number;completed_challenges:number};
type Feedback = {answer?:string|null;submitted_answer?:string|null;revealed_abv?:number;reference_value?:number;range_min?:number;range_max?:number;tolerance_percent?:number;one_away?:boolean;group?:{label:string;words:string[]}|null;solution_groups?:{label:string;words:string[]}[];correct_order?:string[]};
type Result = {correct:boolean;score:number;status:string;balance_cents:number;amount_cents?:number;feedback?:Feedback;state?:PuzzleState};
const counts:Record<string,number>={pub_quiz:10,name_that_tune:5,name_the_year:5,higher_lower:5,wordle:6,connections:4,mystery_code:6,family:23,flags:10,logos:10,order:5,estimator:5,ultimate_quiz:15,perfect_ten:10,price_right:5,last_question:1};
const instructions:Record<string,string>={pub_quiz:'Answer at least 8 of 10 questions correctly.',name_that_tune:'Identify at least 4 of 5 song titles.',name_the_year:'Identify at least 4 of 5 years.',higher_lower:'Get at least 4 of 5 alcohol percentage comparisons correct.',wordle:'Guess the five-letter word in six guesses.',connections:'Find four groups of four. You have three lives.',mystery_code:'Guess the five-digit code in six guesses. Digits may repeat.',family:'Earn 25¢ per correct answer and a bonus 25¢ for a perfect score.',flags:'Identify at least 8 of 10 flags.',logos:'Identify at least 8 of 10 logos.',order:'Get at least 4 of 5 sequences completely correct.',estimator:'Get at least 4 of 5 estimates within 10%.',ultimate_quiz:'Answer at least 12 of 15 correctly.',perfect_ten:'Get ten consecutive answers correct. One mistake ends the challenge.',price_right:'Get at least 4 of 5 prices within 15%.',last_question:'Name two correctly for 50¢ or all three for $1.'};
const pad=(n:number)=>String(n).padStart(2,'0');
const imagePath=(value:unknown,fallback:string)=>typeof value==='string'&&value.startsWith('/christmas/')&&!value.includes('..')?value:fallback;
function QuestionPhoto({src,alt,className='cc-question-image',onLoaded,onFailed}:{src:string;alt:string;className?:string;onLoaded?:()=>void;onFailed?:()=>void}){
 const [failed,setFailed]=useState(false);
 if(failed)return <div className="cc-image-error" role="status">Image unavailable. Check the installed Christmas assets.</div>;
 return <img className={className} src={src} alt={alt} width={400} height={400} onLoad={onLoaded} onError={()=>{setFailed(true);onFailed?.();}}/>;
}
function DrinkComparison({prompt,attempt,position,revealed}:{prompt:Prompt;attempt:number;position:number;revealed?:number}){
 const known=imagePath(prompt.known_image,`/christmas/drinks/a${attempt}-${position}.webp`);
 const unknown=imagePath(prompt.unknown_image,`/christmas/drinks/a${attempt}-${position+1}.webp`);
 return <div className="cc-drink-comparison">
  <div className="cc-drink-card"><QuestionPhoto key={known} src={known} alt={prompt.known_drink||'First drink'} className="cc-drink-image"/><strong>{prompt.known_drink}</strong><span className="cc-drink-abv">{prompt.known_abv==null?'—':`${prompt.known_abv}%`}</span></div>
  <div className="cc-drink-card"><QuestionPhoto key={unknown} src={unknown} alt={prompt.unknown_drink||'Second drink'} className="cc-drink-image"/><strong>{prompt.unknown_drink}</strong><span className="cc-drink-abv">{revealed==null?'?%':`${revealed}%`}</span></div>
 </div>;
}
const money=(n:number)=>`$${(n/100).toFixed(2)}`;
export default function Gameplay({onBalance,onRoadmap}:{onBalance:(n:number)=>void;onRoadmap:()=>void}) {
 const [game,setGame]=useState<Game|null>(null),[error,setError]=useState(''),[busy,setBusy]=useState(false),[result,setResult]=useState<Result|null>(null);
 const [answer,setAnswer]=useState(''),[selected,setSelected]=useState<string[]>([]),[order,setOrder]=useState<string[]>([]),[three,setThree]=useState(['','','']);
 const [flagLoaded,setFlagLoaded]=useState("");
 const [submitted,setSubmitted]=useState<unknown>(null);
 const lock=useRef(false);
 async function request(body?:object) {const r=await fetch('/api/christmas/game',body?{method:'POST',credentials:'same-origin',headers:{'Content-Type':'application/json'},body:JSON.stringify(body)}:{cache:'no-store',credentials:'same-origin'}); const d=await r.json(); if(!r.ok) throw new Error(d.error||'Unable to access challenge.'); return d;}
 async function refresh(){const d:Game=await request();setGame(d);onBalance(d.balance_cents);setAnswer('');setSelected([]);setThree(['','','']);setOrder(d.question?.prompt.items??[]);}
 useEffect(()=>{void refresh().catch(e=>setError(e.message));},[]);
 async function perform(fn:()=>Promise<void>){if(lock.current)return;lock.current=true;setBusy(true);setError('');try{await fn();}catch(e){setError(e instanceof Error?e.message:'Unable to save.');}finally{lock.current=false;setBusy(false);}}
 const start=()=>perform(async()=>{await request({action:'start'});await refresh();});
 const submit=(response:unknown)=>perform(async()=>{if(!game?.attempt||!game.question)return;if(game.challenge?.id==='flags'&&flagLoaded!==game.question.id)throw new Error('Flag unavailable. Your answer was not submitted.');const d:Result=await request({action:'answer',attempt_id:game.attempt.id,question_id:game.question.id,submission_number:game.next_submission_number,response});setSubmitted(response);setResult(d);onBalance(d.balance_cents);});
 const next=()=>perform(async()=>{await refresh();setResult(null);});
 const c=game?.challenge,a=game?.attempt,q=game?.question,p=q?.prompt,id=c?.id??'';
 const state=result?.state??a?.state??{};
 const move=(i:number,dir:number)=>setOrder(old=>{const copy=[...old],j=i+dir;if(j>=0&&j<copy.length)[copy[i],copy[j]]=[copy[j],copy[i]];return copy;});
 const button=(label:string,fn:()=>void,disabled=false)=><button className="cc-primary" disabled={busy||disabled} onClick={fn}>{label}</button>;
 return <section className="cc-panel" aria-busy={busy}>
 {error&&<p className="cc-error" role="alert">{error} {button('Reload saved progress',()=>void perform(async()=>{await refresh();setResult(null);}))}</p>}
 {!game?<p>Loading challenge…</p>:!c?<><h1>Five rounds completed!</h1><p>Your progress is saved.</p>{button('Continue',onRoadmap)}</>:<>
 <div className="cc-date">ROUND {c.round_id} · CHALLENGE {c.position}</div><h1>{c.name}</h1>
 {result?<>{id==='higher_lower'&&p&&q&&a&&<DrinkComparison prompt={p} attempt={a.attempt_number} position={q.position} revealed={result.feedback?.revealed_abv}/>}<AnswerFeedback result={result} challengeId={id} prompt={p} submitted={submitted}/>{(id==='wordle'||id==='mystery_code')&&<GuessGrid state={state}/>} {button(result.status==='in_progress'?'Continue':result.status==='failed'&&a&&a.attempt_number<c.max_attempts?'Continue to retry':'Continue',()=>void next())}</>:a?.status!=='in_progress'?<><div className="cc-prize"><small>AVAILABLE REWARD</small><strong>{money(c.reward_cents)}</strong></div><p>{instructions[id]}</p><p className="cc-muted">Attempt {a?.status==='failed'?a.attempt_number+1:1} of {c.max_attempts}</p>{button(a?.status==='failed'?'Start second attempt':'Start challenge',()=>void start())}</>:!q||!p?<p>Question content is not ready.</p>:<>
 <p className="cc-muted">Attempt {a.attempt_number} of {c.max_attempts} · {id==='connections'?`${a.score}/4 groups`: `${game.next_submission_number}/${counts[id]}`}</p>
 {p.question&&<h2>{p.question}</h2>}
 {id==='flags'?<QuestionPhoto key={q.id} src={`/christmas/flags/a${a.attempt_number}-${pad(q.position)}.svg`} alt="Identify this flag" onLoaded={()=>setFlagLoaded(q.id)} onFailed={()=>setFlagLoaded("")}/>:
 id==='logos'?<QuestionPhoto key={q.id} src={`/christmas/logos/a${a.attempt_number}-${pad(q.position)}.webp`} alt="Identify this logo"/>:
 id==='price_right'?<QuestionPhoto key={q.id} src={`/christmas/prices/${pad(q.position)}.webp`} alt="Product to estimate"/>:
 id==='higher_lower'?<DrinkComparison prompt={p} attempt={a.attempt_number} position={q.position}/>:
 p.image&&<QuestionPhoto key={q.id} src={p.image} alt="Question image"/>}{p.clues&&<ul className="cc-clues">{p.clues.map(x=><li key={x}>{x}</li>)}</ul>}{(p.excerpt||p.lyrics)&&<p className="cc-clues">{p.excerpt||p.lyrics}</p>}
 {id==='higher_lower'?<div className="cc-options cc-higher-lower">{['Higher','Lower'].map(x=><button key={x} disabled={busy} onClick={()=>void submit(x.toLowerCase())}>{x==='Higher'?'↑ Higher':'↓ Lower'}</button>)}</div>:p.options?<div className="cc-options">{p.options.map((x,i)=><button key={i} disabled={busy} onClick={()=>void submit(i)}>{x}</button>)}</div>:id==='perfect_ten'?<div className="cc-options">{[true,false].map(x=><button key={String(x)} disabled={busy} onClick={()=>void submit(x)}>{x?'True':'False'}</button>)}</div>:id==='connections'?<><p>Lives remaining: {3-(state.mistakes??0)}</p>{state.solved_groups?.map(g=><div className="cc-solved" key={g.label}><strong>{g.label}</strong><div>{g.words.join(' · ')}</div></div>)}<div className="cc-tiles">{p.tiles?.filter(t=>!state.solved_groups?.some(g=>g.words.includes(t))).map(t=><button key={t} aria-pressed={selected.includes(t)} disabled={busy} onClick={()=>setSelected(s=>s.includes(t)?s.filter(x=>x!==t):s.length<4?[...s,t]:s)}>{t}</button>)}</div>{button('Submit group',()=>void submit(selected),selected.length!==4)}</>:id==='order'?<><div className="cc-order">{order.map((x,i)=><div key={x}><span>{i+1}. {x}</span><button disabled={busy||i===0} aria-label={`Move ${x} up`} onClick={()=>move(i,-1)}>↑</button><button disabled={busy||i===order.length-1} aria-label={`Move ${x} down`} onClick={()=>move(i,1)}>↓</button></div>)}</div>{button('Submit order',()=>void submit(order),order.length!==4)}</>:id==='last_question'?<>{three.map((x,i)=><input key={i} className="cc-input" aria-label={`Answer ${i+1}`} placeholder={`Answer ${i+1}`} value={x} disabled={busy} onChange={e=>setThree(old=>old.map((v,j)=>i===j?e.target.value:v))}/>)}{button('Submit answers',()=>void submit(three))}</>:<>
 {(id==='wordle'||id==='mystery_code')&&<GuessGrid state={state}/>}
 <form onSubmit={e=>{e.preventDefault();void submit(answer.trim());}}><input className="cc-input" aria-label="Your answer" placeholder="Your answer" value={answer} disabled={busy} autoComplete="off" inputMode={['mystery_code','name_the_year'].includes(id)?'numeric':['estimator','price_right'].includes(id)?'decimal':'text'} maxLength={['wordle','mystery_code'].includes(id)?5:200} onChange={e=>setAnswer(e.target.value)}/><button className="cc-primary" disabled={busy||(id==='flags'&&flagLoaded!==q.id)||!answer.trim()||(['wordle','mystery_code'].includes(id)&&answer.trim().length!==5)}>Submit answer</button></form>
 {id==='wordle'&&<div className="cc-keyboard">{'QWERTYUIOP ASDFGHJKL ZXCVBNM'.split(' ').map(row=><div key={row}>{row.split('').map(k=><button key={k} disabled={busy} onClick={()=>setAnswer(v=>(v+k).slice(0,5))}>{k}</button>)}</div>)}<button disabled={busy} onClick={()=>setAnswer(v=>v.slice(0,-1))}>Delete</button></div>}</>}
 </>}
 <button className="cc-secondary" disabled={busy} onClick={onRoadmap}>Return to roadmap</button></>}
 </section>;
}
function GuessGrid({state}:{state:PuzzleState}){return <div className="cc-guess-grid">{Array.from({length:6},(_,i)=><div key={i}>{Array.from({length:5},(_,j)=><span key={j} className={state.guesses?.[i]?.tiles[j]??''}>{state.guesses?.[i]?.guess[j]??''}</span>)}</div>)}</div>}

function formatFigure(value:number,price:boolean){
 return new Intl.NumberFormat('en-AU',price?{style:'currency',currency:'AUD',currencyDisplay:'symbol',minimumFractionDigits:2,maximumFractionDigits:8}:{maximumFractionDigits:8}).format(value);
}
function responseText(response:unknown,prompt?:Prompt){
 if(typeof response==='number'&&prompt?.options)return prompt.options[response]??String(response);
 if(typeof response==='boolean')return response?'True':'False';
 if(Array.isArray(response))return response.join(' · ');
 return typeof response==='string'?response:typeof response==='number'?String(response):'';
}
function AnswerFeedback({result,challengeId,prompt,submitted}:{result:Result;challengeId:string;prompt?:Prompt;submitted:unknown}){
 const f=result.feedback??{};
 const puzzle=['wordle','connections','mystery_code'].includes(challengeId);
 const ended=['passed','failed','completed'].includes(result.status);
 const numerical=challengeId==='estimator'||challengeId==='price_right';
 const price=challengeId==='price_right';
 const guess=f.submitted_answer??responseText(submitted,prompt);
 const numericGuess=typeof guess==='string'&&guess.trim()!==''?Number(guess):NaN;
 const heading=numerical?(result.correct?'Within the range!':'Outside the range!'):result.correct?'Correct!':challengeId==='last_question'?`${result.score} of 3 correct`:puzzle&&!ended?(f.one_away?'One away!':'Not quite'):'Incorrect!';
 const detail=(label:string,value:string)=><div style={{margin:'15px 0',paddingTop:10,borderTop:'1px solid #263c3220'}}><p style={{fontSize:12,opacity:.85,margin:'0 0 4px',fontWeight:700}}>{label}</p><strong style={{fontSize:22,lineHeight:1.35,whiteSpace:'pre-line',overflowWrap:'anywhere'}}>{value}</strong></div>;
 return <div className={`cc-feedback ${result.correct?'cc-good':'cc-bad'}`} role="status">
  <strong>{heading}</strong>
  {(!result.correct||numerical)&&!puzzle&&guess!==''&&detail(numerical?'Your estimate':'Your answer',numerical&&Number.isFinite(numericGuess)?formatFigure(numericGuess,price):guess)}
  {numerical?<>
   {typeof f.reference_value==='number'&&detail(price?'Actual price':'Correct figure',formatFigure(f.reference_value,price))}
   {typeof f.range_min==='number'&&typeof f.range_max==='number'&&detail(`Accepted range (±${f.tolerance_percent??(price?15:10)}%)`,`${formatFigure(f.range_min,price)} – ${formatFigure(f.range_max,price)}`)}
  </>:puzzle&&ended&&f.solution_groups?.length?<>
   <p style={{fontWeight:700,marginTop:14}}>Correct groups</p>
   {f.solution_groups.map(g=><div key={g.label} className="cc-solved" style={{textAlign:'left',margin:'8px 0'}}><strong style={{fontSize:16}}>{g.label}</strong><p>{g.words.join(' · ')}</p></div>)}
  </>:(!puzzle||ended)&&f.answer?detail(puzzle?'Correct solution':challengeId==='order'?'Correct order':'Correct answer',f.answer):null}
  {f.revealed_abv!=null&&detail('Actual alcohol percentage',`${f.revealed_abv}%`)}
  {f.group&&!ended&&<p>{f.group.label}: {f.group.words.join(' · ')}</p>}
  {result.status==='passed'&&<p><b>Challenge passed!</b></p>}
  {result.status==='failed'&&<p><b>Attempt unsuccessful</b></p>}
  {result.status==='completed'&&<p><b>Challenge completed</b></p>}
  {!!result.amount_cents&&<p>{result.amount_cents>0?'+':'−'}{money(Math.abs(result.amount_cents))}</p>}
  <p>Score: {result.score}</p>
 </div>;
}
