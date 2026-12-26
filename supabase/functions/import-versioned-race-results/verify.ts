// Offline test. Does not import the HTTP server or connect to Supabase.
import { readRacePage, parseRacePage, normaliseRows, validatedSource, FeedError, type Context, type SourceRow } from "./parser.ts";
const form=await Deno.readTextFile(Deno.args[0]??"../flemington-form.html");
const results=await Deno.readTextFile(Deno.args[1]??"../flemington-results.html");
const fieldCounts=[11,10,11,13,8,14,20,12,17];
const formScratch=[0,2,0,2,0,3,4,0,0];
const resultScratch=[1,4,0,3,0,3,4,0,2];
function check(ok:boolean,message:string){if(!ok)throw new Error(message);}
let horses=0,officialPreviews=0,formAccepted=0,emergencyReviews=0,unlabelledBlocked=0;
for(let i=0;i<9;i++){
  const common={job_id:"offline",race_id:"offline",meeting_date:"2026-10-24",racecourse_name:"Flemington",race_number:i+1,entries:[],jockeys:[],trainers:[]};
  const f:Context={...common,job_kind:"scratch_refresh",source_url:"https://www.racingaustralia.horse/FreeFields/Form.aspx?Key=2026Oct24,VIC,Flemington"};
  const r:Context={...common,job_kind:"results_import",source_url:"https://www.racingaustralia.horse/FreeFields/Results.aspx?Key=2026Oct24,VIC,Flemington"};
  validatedSource(f);validatedSource(r);
  const fr=readRacePage(form,f),rr=readRacePage(results,r);
  check(fr.rows.length===fieldCounts[i]&&rr.rows.length===fieldCounts[i],"Field count mismatch");
  check(fr.rows.filter(x=>x.status==="SCRATCHED").length===formScratch[i],"Form scratch count mismatch");
  check(rr.rows.filter(x=>x.status==="SCRATCHED").length===resultScratch[i],"Results scratch count mismatch");
  const identities=(key:"jockey"|"trainer")=>Array.from(new Set([...fr.rows,...rr.rows].map(x=>x[key]).filter(Boolean))).map((name,n)=>({id:key+n,name}));
  const entries=fr.rows.map(x=>({race_entry_id:"entry-"+x.number,horse_id:"horse-"+x.number,horse_name:x.horse,saddlecloth_number:x.number,entry_status:"runner",is_emergency:x.emergencySuffix,jockey_id:null,trainer_id:null}));
  Object.assign(f,{entries,jockeys:identities("jockey"),trainers:identities("trainer")});
  Object.assign(r,{entries,jockeys:f.jockeys,trainers:f.trainers});
  horses+=entries.length;
  try{parseRacePage(form,f);formAccepted++;}catch(e){if(i!==6||!(e instanceof FeedError)||e.code!=="source_incomplete")throw e;emergencyReviews++;}
  // Explicitly offline diagnostic only: demonstrate row-level integrity, NOT official status.
  const preview=normaliseRows(r,rr.rows,true);check(preview.entries.length===fieldCounts[i],"Preview mismatch");officialPreviews++;
  try{parseRacePage(results,r);throw new Error("Unlabelled race was accepted");}catch(e){if(!(e instanceof FeedError)||e.code!=="result_not_official")throw e;unlabelledBlocked++;}
  console.log("Race "+(i+1)+": "+entries.length+" entries; "+resultScratch[i]+" result scratchings; result preview valid; unlabelled automatic result blocked");
}
console.log(JSON.stringify({horses,officialPreviews,formAccepted,emergencyReviews,unlabelledBlocked},null,2));
