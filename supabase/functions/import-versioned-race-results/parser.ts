import {load} from "npm:cheerio@1.0.0";
export type Kind = "scratch_refresh" | "results_import";
export type Identity = { id: string; name: string };
export type Entry = {
  race_entry_id: string; horse_id: string; horse_name: string;
  saddlecloth_number: number | null; entry_status: string; is_emergency: boolean;
  jockey_id: string | null; trainer_id: string | null;
};
export type Context = {
  job_id: string; race_id: string; job_kind: Kind; source_url: string;
  meeting_date: string; racecourse_name: string; race_number: number;
  entries: Entry[]; jockeys: Identity[]; trainers: Identity[];
};
export type SourceRow = {
  number: number; emergencySuffix: boolean; horse: string; jockey: string;
  trainer: string; finish: string; status: string;
};
export type NormalEntry = {
  race_entry_id: string; status: "runner" | "scratched" | "emergency" | "finished" | "non_finisher";
  jockey_id: string | null; trainer_id: string | null;
  finishing_position: number | null; is_dead_heat: boolean;
};
export type Code = "source_unavailable" | "result_not_official" | "source_incomplete" |
  "identity_review" | "invalid_response" | "timeout" | "state_changed" | "worker_error";
export class FeedError extends Error {
  constructor(public code: Code, message: string = code) { super(message); }
}
export const fail = (code: Code, message?: string): never => { throw new FeedError(code, message); };
const clean = (s: string) => s.replace(/\u00a0/g, " ").replace(/\s+/g," ").trim();
const norm = (s: string) => clean(s).normalize("NFKD").replace(/[\u0300-\u036f]/g,"").replace(/[^a-z0-9]/gi,"").toUpperCase();
const horseNorm = (s: string) => norm(s.replace(/\s*\([A-Za-z]{2,3}\)\s*$/, ""));
function personNorm(s: string): string {
  // Strip only a documented apprentice-style trailing claim, not arbitrary names.
  return norm(s.replace(/\s*\(a\s*\d+(?:\.\d+)?\s*(?:kg)?\)\s*$/i,""));
}
function canonicalCourse(name: string): string {
  const n = norm(name);
  const aliases: Record<string,string> = {
    ROYALRANDWICK:"RANDWICK", ROSEHILLGARDENS:"ROSEHILL",
    SANDOWNHILLSIDE:"SANDOWN", SPORTSBETSANDOWNHILLSIDE:"SANDOWN",
    SANDOWNLAKESIDE:"SANDOWN", LADBROKESPARK:"SANDOWN",
    LADBROKESPARKHILLSIDE:"SANDOWN", LADBROKESPARKLAKESIDE:"SANDOWN",
    SOUTHSIDECRANBOURNE:"CRANBOURNE", SPORTSBETBALLART:"BALLARAT",
    SOUTHSIDEPAKENHAM:"PAKENHAM",
  };
  return aliases[n] ?? n;
}
export function validatedSource(ctx: Context): URL {
  let u: URL;
  try { u = new URL(ctx.source_url); } catch { throw new FeedError("invalid_response"); }
  const expected = ctx.job_kind === "scratch_refresh" ? "/FreeFields/Form.aspx" : "/FreeFields/Results.aspx";
  const parts = (u.searchParams.get("Key") ?? "").split(",");
  const [year,month,day] = ctx.meeting_date.split("-");
  const mon = ["Jan","Feb","Mar","Apr","May","Jun","Jul","Aug","Sep","Oct","Nov","Dec"][Number(month)-1];
  if (u.protocol !== "https:" || !["www.racingaustralia.horse","racingaustralia.horse"].includes(u.hostname)
      || u.port || u.username || u.password || u.hash || u.pathname !== expected
      || [...u.searchParams.keys()].length !== 1 || parts.length !== 3
      || parts[0].toLowerCase() !== (year+mon+day).toLowerCase()
      || !["VIC","NSW","WA","QLD","SA","TAS","ACT","NT"].includes(parts[1].toUpperCase())
      || !canonicalCourse(parts[2]) || canonicalCourse(parts[2]) !== canonicalCourse(ctx.racecourse_name)) {
    fail("identity_review", "Source URL does not identify the configured meeting");
  }
  return u;
}
function numberCell(raw: string): {number:number; emergencySuffix:boolean} | null {
  const m = clean(raw).match(/^(\d+)\s*(e|emergency)?\s*[.)]?$/i);
  if (!m || Number(m[1]) < 1 || Number(m[1]) > 999) return null;
  return {number:Number(m[1]), emergencySuffix:Boolean(m[2])};
}
const isScratch = (s: string) => /^(?:SCR|SCRATCHED|SCRATCHING|LATE SCRATCHING|L\/S|LS)$/i.test(clean(s));
const isNonFinisher = (s: string) => /^(?:DNF|FELL|F|PU|PULLED UP|UR|UNSEATED(?: RIDER)?|LR|LOST RIDER|BD|BROUGHT DOWN|RO|RAN OFF)$/i.test(clean(s));
function finishingPosition(s:string):number|null {
  const m = clean(s).match(/^(\d+)(?:\s*(?:DH|\(DH\)))?$/i);
  const n = m ? Number(m[1]) : 0;
  return n > 0 && n <= 100 ? n : null;
}
function matchPerson(value:string, list:Identity[]):string {
  const key = personNorm(value);
  const matches = list.filter(p => personNorm(p.name) === key);
  if (!key || matches.length !== 1) fail("identity_review","Missing or ambiguous jockey/trainer");
  return matches[0].id;
}
// Convert only explicit source states. Never assume an omitted horse is scratched,
// or treat interim/blank/non-numeric placings as official finishers.
export function normaliseRows(ctx:Context, rows:SourceRow[], official:boolean):{status:"scheduled"|"official";entries:NormalEntry[]} {
  if (ctx.job_kind === "results_import" && !official) fail("result_not_official");
  if (!ctx.entries.length || rows.length !== ctx.entries.length || rows.length > 100) fail("source_incomplete");
  const byNo = new Map<number,SourceRow>();
  for (const row of rows) {
    if (byNo.has(row.number) || !horseNorm(row.horse)) fail("identity_review");
    byNo.set(row.number,row);
  }
  const used = new Set<number>();
  const out:NormalEntry[] = [];
  for (const e of ctx.entries) {
    const row = e.saddlecloth_number === null ? undefined : byNo.get(e.saddlecloth_number);
    if (!row || used.has(row.number) || horseNorm(row.horse) !== horseNorm(e.horse_name)) {
      throw new FeedError("identity_review","Saddlecloth/horse mismatch");
    }
    used.add(row.number);
    const explicitScratch = isScratch(row.finish) || isScratch(row.status);
    let status:NormalEntry["status"];
    let pos:number|null = null;
    if (ctx.job_kind === "results_import") {
      pos = finishingPosition(row.finish);
      if (explicitScratch && (pos !== null || /^(?:RUNNER|STARTER|FINISHED)$/i.test(row.status))) fail("identity_review","Conflicting placing and scratching");
      if (explicitScratch) status = "scratched";
      else if (pos !== null) status = "finished";
      else if (isNonFinisher(row.finish) || isNonFinisher(row.status)) status = "non_finisher";
      else throw new FeedError("source_incomplete","Unrecognised official placing");
    } else {
      if (explicitScratch && /^(?:RUNNER|ACCEPTED|STARTER|PROMOTED)$/i.test(row.status))
        fail("identity_review","Conflicting scratching and runner state");
      if (explicitScratch) status = "scratched";
      else if (/^(?:EMERGENCY|EMERG|E)$/i.test(row.status)) status = "emergency";
      else if (/^(?:RUNNER|ACCEPTED|STARTER|PROMOTED)$/i.test(row.status)) status = "runner";
      else if (!row.status && !row.emergencySuffix && !e.is_emergency) status = "runner";
      else throw new FeedError("source_incomplete","Emergency or status requires explicit confirmation");
    }
    const active = ["runner","finished","non_finisher"].includes(status);
    const jockey_id = row.jockey ? matchPerson(row.jockey,ctx.jockeys) : (active ? fail("identity_review") : null);
    const trainer_id = row.trainer ? matchPerson(row.trainer,ctx.trainers) : (active ? fail("identity_review") : null);
    out.push({race_entry_id:e.race_entry_id,status,jockey_id,trainer_id,finishing_position:pos,is_dead_heat:false});
  }
  if (ctx.job_kind === "results_import") {
    const placed = out.filter(x=>x.finishing_position!==null).sort((a,b)=>a.finishing_position!-b.finishing_position!);
    if (!placed.length || placed[0].finishing_position !== 1) fail("source_incomplete");
    for (let i=0;i<placed.length;) {
      let j=i+1;
      while(j<placed.length && placed[j].finishing_position===placed[i].finishing_position) j++;
      if (placed[i].finishing_position!==i+1) fail("source_incomplete","Invalid finishing order");
      for(let k=i;k<j;k++) placed[k].is_dead_heat=j-i>1;
      i=j;
    }
  }
  return {status:ctx.job_kind==="scratch_refresh"?"scheduled":"official",entries:out};
}

// Provider layout verified against the uploaded Flemington Form and Results pages.
// Race scope is bounded by consecutive provider race-title tables, not nearby text.
export function readRacePage(html:string,ctx:Context):{rows:SourceRow[];official:boolean;interim:boolean;cancelled:boolean;abandoned:boolean} {
  const $=load(html);
  $("script,style,nav,header,footer").remove();
  const venue=$(".race-venue h2");
  const date=$(".race-venue .race-venue-date");
  if(venue.length!==1||date.length!==1) fail("identity_review","Meeting heading missing");
  const venueCopy=venue.clone(); venueCopy.find(".race-venue-date").remove();
  const course=clean(venueCopy.text()).split(":")[0];
  const [year,month,day]=ctx.meeting_date.split("-");
  const mon=["January","February","March","April","May","June","July","August","September","October","November","December"][Number(month)-1];
  const dateText=clean(date.text()).replace(/^[A-Za-z]+,\s*/,"");
  if(canonicalCourse(course)!==canonicalCourse(ctx.racecourse_name)||dateText!==Number(day)+" "+mon+" "+year)
    fail("identity_review","HTML meeting name or date does not match");
  const active=$(".active-tab a").filter((_,a)=>{
    const href=$(a).attr("href")??"";
    return href.startsWith(ctx.job_kind==="scratch_refresh"?"/FreeFields/Form.aspx?":"/FreeFields/Results.aspx?");
  });
  if(active.length!==1) fail("identity_review","Unexpected provider page type");
  const titles=$("table.race-title").filter((_,el)=>{
    const m=clean($(el).find("th").first().text()).match(/^Race\s+(\d+)\s*[-–:]\s*\d{1,2}:\d{2}/i);
    return Boolean(m && Number(m[1])===ctx.race_number);
  });
  if(titles.length!==1) fail("source_incomplete","Expected one race heading");
  const section=titles.first().nextUntil("table.race-title");
  const tables=section.filter("table.race-strip-fields");
  if(tables.length!==1) fail("source_incomplete","Expected one race field table");
  let official=false,interim=false,cancelled=false,abandoned=false;
  // Inspect only exact status labels within this race's heading or sibling section.
  titles.add(section).find("span,div,p,td,th,strong,b").each((_,node)=>{
    const el=$(node);
    if(el.find("table").length) return;
    const raw=clean(el.text());
    if(/^OFFICIAL\s+RESULTS:?$/i.test(raw))official=true;
    if(/^INTERIM\s+RESULTS:?$/i.test(raw))interim=true;
    if(/^(?:RACE\s+)?CANCELLED$/i.test(raw))cancelled=true;
    if(/^(?:RACE\s+)?ABANDONED$/i.test(raw))abandoned=true;
  });
  const table=tables.first();
  const trs=table.find("tr").filter((_,tr)=>$(tr).closest("table").get(0)===table.get(0));
  const h=trs.first().children("th,td").map((_,x)=>clean($(x).text()).toLowerCase()).get();
  const find=(re:RegExp)=>h.findIndex(x=>re.test(x));
  const indices={number:find(/^(?:no\.?|number|saddlecloth)$/),horse:find(/^horse(?: name)?$/),
    jockey:find(/^jockey(?: name)?$/),trainer:find(/^trainer(?: name)?$/),
    finish:find(/^(?:finish|finishing position|position|pos\.?)$/),status:find(/^(?:status|runner status)$/)};
  if(indices.number<0||indices.horse<0||indices.jockey<0||indices.trainer<0||
     (ctx.job_kind==="results_import"&&indices.finish<0)) fail("source_incomplete","Unrecognised result header");
  const rows:SourceRow[]=[];
  trs.slice(1).each((_,tr)=>{
    const row=$(tr),cells=row.children("td");
    if(!cells.length)return;
    const get=(i:number)=>i>=0?clean(cells.eq(i).text()):"";
    const linked=(i:number)=>i>=0?clean(cells.eq(i).find("a").first().text()||get(i)):"";
    if(!get(indices.horse)&&!get(indices.number))return;
    const num=numberCell(get(indices.number));
    if(!num||!linked(indices.horse))throw new FeedError("source_incomplete","Unrecognised field row");
    let status=get(indices.status);
    // Real RA pages use capitalised Scratched in the row class.
    if((row.attr("class")??"").split(/\s+/).some(c=>c.toLowerCase()==="scratched")){
      if(status&&!isScratch(status))fail("identity_review","Conflicting scratching markers");
      status="SCRATCHED";
    }
    rows.push({...num,horse:linked(indices.horse),jockey:linked(indices.jockey),trainer:linked(indices.trainer),finish:get(indices.finish),status});
  });
  if(!rows.length)fail("source_incomplete");
  return {rows,official,interim,cancelled,abandoned};
}
export function parseRacePage(html:string,ctx:Context):{status:string;entries:NormalEntry[]} {
  const source=readRacePage(html,ctx);
  if(ctx.job_kind==="results_import"&&(source.cancelled||source.abandoned))
    fail("identity_review","Cancellation/abandonment requires administrator review");
  // A meeting-wide Results Last Published timestamp is not an official race-level label.
  return normaliseRows(ctx,source.rows,source.official&&!source.interim);
}
