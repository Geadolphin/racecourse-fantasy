-- 047 | Meeting opt-in, provider source validation, lease-bound worker context.
-- No network calls, Edge Function deployment or cron activation in this migration.
BEGIN;
CREATE FUNCTION public.valid_versioned_racing_australia_url(p_url text,p_kind text,p_date date,p_state text)
RETURNS boolean LANGUAGE sql STABLE SET search_path=''
AS $fn$
 SELECT coalesce(p_kind IN ('scratch_refresh','results_import')
 AND p_state IN ('VIC','NSW','WA','QLD','SA','TAS','ACT','NT')
 AND length(p_url)<=2048
 AND p_url ~ ('^https://(www[.])?racingaustralia[.]horse/FreeFields/'||
 CASE WHEN p_kind='scratch_refresh' THEN 'Form' ELSE 'Results' END||'[.]aspx[?]Key=[A-Za-z0-9%_,.+~-]+$')
 AND split_part(lower(regexp_replace(split_part(p_url,'Key=',2),'%2c',',','gi')),',',1)=lower(to_char(p_date,'YYYYMonDD'))
 AND split_part(upper(regexp_replace(split_part(p_url,'Key=',2),'%2c',',','gi')),',',2)=p_state
 AND length(split_part(regexp_replace(split_part(p_url,'Key=',2),'%2c',',','gi'),',',3))>0
 AND split_part(regexp_replace(split_part(p_url,'Key=',2),'%2c',',','gi'),',',4)='',false)
$fn$;
REVOKE ALL ON FUNCTION public.valid_versioned_racing_australia_url(text,text,date,text) FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION public.versioned_meeting_feed_ready(p_race_id uuid,p_kind text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=''
AS $fn$
 SELECT EXISTS(SELECT 1 FROM public.races r JOIN public.race_meetings m ON m.id=r.meeting_id
 JOIN public.racecourses rc ON rc.id=m.racecourse_id
 WHERE r.id=p_race_id AND m.carnival_round_id=r.carnival_round_id AND m.racecourse_id=r.racecourse_id
 AND rc.country='Australia' AND m.automation_enabled
 AND public.valid_versioned_racing_australia_url(CASE WHEN p_kind='scratch_refresh' THEN m.form_url ELSE m.results_url END,p_kind,m.meeting_date,rc.state))
$fn$;
REVOKE ALL ON FUNCTION public.versioned_meeting_feed_ready(uuid,text) FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION public.configure_versioned_meeting_feed(p_meeting_id uuid,p_form_url text,p_results_url text,p_enabled boolean)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE actor uuid:=public.require_versioned_administrator();
 m public.race_meetings%ROWTYPE; q public.carnival_rounds%ROWTYPE; c public.carnivals%ROWTYPE; rc public.racecourses%ROWTYPE;
 f text:=nullif(trim(p_form_url),''); r text:=nullif(trim(p_results_url),'');
BEGIN
 SELECT * INTO STRICT m FROM public.race_meetings WHERE id=p_meeting_id;
 SELECT * INTO STRICT q FROM public.carnival_rounds WHERE id=m.carnival_round_id;
 SELECT * INTO STRICT c FROM public.carnivals WHERE id=q.carnival_id FOR UPDATE;
 SELECT * INTO STRICT q FROM public.carnival_rounds WHERE id=q.id FOR UPDATE;
 SELECT * INTO STRICT m FROM public.race_meetings WHERE id=p_meeting_id FOR UPDATE;
 SELECT * INTO STRICT rc FROM public.racecourses WHERE id=m.racecourse_id;
 IF c.lifecycle_status NOT IN ('draft','active') OR q.status='completed' OR p_enabled IS NULL
 OR NOT EXISTS(SELECT 1 FROM public.rule_versions WHERE id=c.rule_version_id AND code<>'2026-legacy') THEN RAISE EXCEPTION 'Only new incomplete meetings may be configured'; END IF;
 IF (f IS NOT NULL OR r IS NOT NULL OR p_enabled) AND rc.country IS DISTINCT FROM 'Australia' THEN RAISE EXCEPTION 'Only Racing Australia sources are supported'; END IF;
 IF (f IS NOT NULL AND NOT public.valid_versioned_racing_australia_url(f,'scratch_refresh',m.meeting_date,rc.state))
 OR (r IS NOT NULL AND NOT public.valid_versioned_racing_australia_url(r,'results_import',m.meeting_date,rc.state))
 OR (p_enabled AND (f IS NULL OR r IS NULL)) THEN RAISE EXCEPTION 'Valid form and results URLs for this local meeting date and state required'; END IF;
 IF EXISTS(SELECT 1 FROM public.versioned_automation_jobs j JOIN public.races ra ON ra.id=j.race_id
 WHERE ra.meeting_id=m.id AND j.job_kind IN ('scratch_refresh','results_import') AND j.status='running' AND j.lease_until>clock_timestamp())
 AND (f IS DISTINCT FROM m.form_url OR r IS DISTINCT FROM m.results_url) THEN RAISE EXCEPTION 'Wait for the current worker lease before changing source URLs'; END IF;
 UPDATE public.race_meetings SET form_url=f,results_url=r,automation_enabled=p_enabled,updated_at=clock_timestamp() WHERE id=m.id;
 INSERT INTO public.versioned_admin_actions(actor_id,action,target_id) VALUES(actor,'configure_meeting_feed',m.id);
 RETURN jsonb_build_object('meeting_id',m.id,'automation_enabled',p_enabled);
END $fn$;
REVOKE ALL ON FUNCTION public.configure_versioned_meeting_feed(uuid,text,text,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.configure_versioned_meeting_feed(uuid,text,text,boolean) TO authenticated;

CREATE OR REPLACE FUNCTION public.versioned_automation_ineligible_reason(p_job_id uuid)
RETURNS text LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE j public.versioned_automation_jobs%ROWTYPE; q public.carnival_rounds%ROWTYPE; r public.races%ROWTYPE; v_active boolean;
BEGIN
 SELECT * INTO STRICT j FROM public.versioned_automation_jobs WHERE id=p_job_id;
 SELECT * INTO STRICT q FROM public.carnival_rounds WHERE id=j.carnival_round_id;
 SELECT EXISTS(SELECT 1 FROM public.carnivals c JOIN public.rule_versions v ON v.id=c.rule_version_id
 WHERE c.id=q.carnival_id AND c.lifecycle_status='active' AND v.status='published' AND v.code<>'2026-legacy') INTO v_active;
 IF NOT v_active OR NOT q.automation_enabled OR q.manual_status_override THEN RETURN 'Automation disabled, paused, or not a new active carnival'; END IF;
 IF EXISTS(SELECT 1 FROM public.rounds WHERE carnival_round_id=q.id AND manual_status_override) THEN RETURN 'Competition manually paused'; END IF;
 IF j.job_kind IN ('lock','finalise') AND j.due_at IS DISTINCT FROM q.lockout_at THEN RETURN 'Round lockout rescheduled'; END IF;
 IF j.job_kind='lock' THEN
   IF q.status<>'open' THEN RETURN 'Round no longer open'; END IF;
 ELSIF j.job_kind='finalise' THEN
   IF q.status<>'locked' OR NOT EXISTS(SELECT 1 FROM public.races WHERE carnival_round_id=q.id)
   OR EXISTS(SELECT 1 FROM public.races WHERE carnival_round_id=q.id AND status NOT IN ('official','cancelled','abandoned')) THEN RETURN 'Round no longer ready for finalisation'; END IF;
 ELSE
   SELECT * INTO STRICT r FROM public.races WHERE id=j.race_id;
   IF r.carnival_round_id IS DISTINCT FROM q.id OR r.scheduled_start IS NULL THEN RETURN 'Race relationship or schedule invalid'; END IF;
   IF j.job_kind IN ('scratch_refresh','results_import') AND NOT public.versioned_meeting_feed_ready(r.id,j.job_kind) THEN RETURN 'Meeting feed disabled or source missing'; END IF;
   IF j.job_kind='scratch_refresh' THEN
     IF q.status NOT IN ('open','locked') OR r.status<>'scheduled' OR j.due_at IS DISTINCT FROM r.scheduled_start-interval '2 minutes'
     OR clock_timestamp()>=r.scheduled_start THEN RETURN 'Scratch refresh superseded or race already started'; END IF;
   ELSIF j.job_kind='results_import' THEN
     IF q.status<>'locked' OR r.status NOT IN ('scheduled','running') OR j.due_at IS DISTINCT FROM r.scheduled_start+interval '15 minutes' THEN RETURN 'Results import superseded or race resolved'; END IF;
   ELSE
     IF q.status<>'locked' OR r.status NOT IN ('official','cancelled','abandoned') OR j.due_at IS DISTINCT FROM r.scheduled_start THEN RETURN 'Race scoring superseded or round not locked'; END IF;
   END IF;
 END IF;
 RETURN NULL;
END $fn$;

CREATE OR REPLACE FUNCTION public.enqueue_versioned_automation_jobs()
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE n integer;
BEGIN
 -- Derive UTC due times from timestamptz values. Distinct schedule revisions
 -- create different jobs; stale ones cannot execute. Pauses never run work.
 WITH enabled AS (
 SELECT q.* FROM public.carnival_rounds q JOIN public.carnivals c ON c.id=q.carnival_id JOIN public.rule_versions v ON v.id=c.rule_version_id
 WHERE q.automation_enabled AND NOT q.manual_status_override AND q.status IN ('open','locked')
 AND c.lifecycle_status='active' AND v.status='published' AND v.code<>'2026-legacy'
 AND NOT EXISTS(SELECT 1 FROM public.rounds rd WHERE rd.carnival_round_id=q.id AND rd.manual_status_override)
 ), due AS (
 SELECT q.id round_id,NULL::uuid race_id,'lock' kind,q.lockout_at due_at FROM enabled q WHERE q.status='open'
 UNION ALL SELECT q.id,r.id,'scratch_refresh',r.scheduled_start-interval '2 minutes' FROM enabled q JOIN public.races r ON r.carnival_round_id=q.id
 WHERE r.status='scheduled' AND r.scheduled_start>clock_timestamp() AND public.versioned_meeting_feed_ready(r.id,'scratch_refresh')
 UNION ALL SELECT q.id,r.id,'results_import',r.scheduled_start+interval '15 minutes' FROM enabled q JOIN public.races r ON r.carnival_round_id=q.id WHERE r.status IN ('scheduled','running') AND public.versioned_meeting_feed_ready(r.id,'results_import')
 UNION ALL SELECT q.id,r.id,'refresh_scores',r.scheduled_start FROM enabled q JOIN public.races r ON r.carnival_round_id=q.id WHERE q.status='locked' AND r.status IN ('official','cancelled','abandoned')
 UNION ALL SELECT q.id,NULL::uuid,'finalise',q.lockout_at FROM enabled q WHERE q.status='locked'
 AND EXISTS(SELECT 1 FROM public.races r WHERE r.carnival_round_id=q.id)
 AND NOT EXISTS(SELECT 1 FROM public.races r WHERE r.carnival_round_id=q.id AND r.status NOT IN ('official','cancelled','abandoned'))
 )
 INSERT INTO public.versioned_automation_jobs(carnival_round_id,race_id,job_kind,due_at,available_at)
 SELECT round_id,race_id,kind,due_at,due_at FROM due WHERE due_at IS NOT NULL AND isfinite(due_at)
 ON CONFLICT(carnival_round_id,race_id,job_kind,due_at) DO NOTHING;
 GET DIAGNOSTICS n=ROW_COUNT;
 RETURN jsonb_build_object('enqueued',n);
END $fn$;

CREATE OR REPLACE FUNCTION public.claim_versioned_automation_job(p_worker_kind text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE j public.versioned_automation_jobs%ROWTYPE; token uuid; reason text; at_time timestamptz; outcome text;
BEGIN
 IF p_worker_kind IS NULL OR p_worker_kind NOT IN ('internal','external') THEN RAISE EXCEPTION 'Invalid worker kind'; END IF;
 -- Recover expired leases; SKIP LOCKED means a running SQL operation is
 -- never interrupted or double-executed by the recovery scan.
 FOR j IN SELECT * FROM public.versioned_automation_jobs WHERE status='running' AND lease_until<=clock_timestamp()
 AND ((p_worker_kind='external')=(job_kind IN ('scratch_refresh','results_import'))) ORDER BY lease_until LIMIT 50 FOR UPDATE SKIP LOCKED LOOP
   outcome:=CASE WHEN j.attempts>=j.max_attempts THEN 'failed' ELSE 'queued' END;
   UPDATE public.versioned_automation_jobs SET status=outcome,lease_token=NULL,lease_until=NULL,available_at=clock_timestamp()+interval '1 minute',last_error='lease_expired',updated_at=clock_timestamp() WHERE id=j.id;
   INSERT INTO public.versioned_automation_attempts(job_id,attempt_number,event,message) VALUES(j.id,j.attempts,CASE WHEN outcome='failed' THEN 'failed' ELSE 'retry_scheduled' END,'lease_expired');
 END LOOP;
 FOR j IN SELECT a.* FROM public.versioned_automation_jobs a JOIN public.carnival_rounds q ON q.id=a.carnival_round_id
 JOIN public.carnivals c ON c.id=q.carnival_id JOIN public.rule_versions v ON v.id=c.rule_version_id
 WHERE a.status='queued' AND a.available_at<=clock_timestamp() AND a.attempts<a.max_attempts
 AND q.automation_enabled AND NOT q.manual_status_override AND c.lifecycle_status='active' AND v.status='published' AND v.code<>'2026-legacy'
 AND NOT EXISTS(SELECT 1 FROM public.rounds rd WHERE rd.carnival_round_id=q.id AND rd.manual_status_override)
 AND (a.job_kind<>'results_import' OR q.status<>'open')
 AND (a.job_kind NOT IN ('scratch_refresh','results_import') OR public.versioned_meeting_feed_ready(a.race_id,a.job_kind))
 AND ((p_worker_kind='external')=(a.job_kind IN ('scratch_refresh','results_import')))
 ORDER BY CASE a.job_kind WHEN 'lock' THEN 0 WHEN 'scratch_refresh' THEN 1 WHEN 'results_import' THEN 2 WHEN 'refresh_scores' THEN 3 ELSE 4 END,
 a.available_at,a.id LIMIT 50 FOR UPDATE OF a SKIP LOCKED LOOP
   reason:=public.versioned_automation_ineligible_reason(j.id);
   IF reason IS NOT NULL THEN
     -- Pausing is reversible: keep current jobs queued, avoiding noisy failures.
     IF reason IN ('Automation disabled, paused, or not a new active carnival','Competition manually paused','Meeting feed disabled or source missing') THEN CONTINUE; END IF;
     UPDATE public.versioned_automation_jobs SET status='skipped',last_error=reason,updated_at=clock_timestamp() WHERE id=j.id;
     INSERT INTO public.versioned_automation_attempts(job_id,attempt_number,event,message) VALUES(j.id,j.attempts,'skipped',reason);
     CONTINUE;
   END IF;
   at_time:=clock_timestamp();token:=gen_random_uuid();
   UPDATE public.versioned_automation_jobs SET status='running',attempts=attempts+1,lease_token=token,lease_until=at_time+interval '5 minutes',updated_at=at_time WHERE id=j.id RETURNING * INTO j;
   INSERT INTO public.versioned_automation_attempts(job_id,attempt_number,event) VALUES(j.id,j.attempts,'claimed');
   RETURN to_jsonb(j);
 END LOOP;
 RETURN NULL;
END $fn$;
-- A service worker obtains the exact provider URL and identities only after
-- verifying its active lease. No client access to source URLs or worker tokens.
CREATE FUNCTION public.get_versioned_external_feed_context(p_job_id uuid,p_lease_token uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE lease jsonb; r public.races%ROWTYPE; m public.race_meetings%ROWTYPE; c_id uuid; kind text; names jsonb;
BEGIN
 lease:=public.validate_versioned_external_automation_lease(p_job_id,p_lease_token);
 kind:=lease->>'job_kind';
 SELECT * INTO STRICT r FROM public.races WHERE id=(lease->>'race_id')::uuid;
 SELECT * INTO STRICT m FROM public.race_meetings WHERE id=r.meeting_id FOR SHARE;
 SELECT carnival_id INTO STRICT c_id FROM public.carnival_rounds WHERE id=r.carnival_round_id;
 SELECT coalesce(jsonb_agg(jsonb_build_object('race_entry_id',e.id,'horse_id',e.horse_id,'horse_name',h.name,
 'saddlecloth_number',e.saddlecloth_number,'entry_status',e.entry_status,'is_emergency',e.is_emergency,
 'jockey_id',e.jockey_id,'trainer_id',e.trainer_id) ORDER BY e.saddlecloth_number NULLS LAST,e.id),'[]')
 INTO names FROM public.race_entries e JOIN public.horses h ON h.id=e.horse_id WHERE e.race_id=r.id;
 RETURN lease||jsonb_build_object('source_url',CASE WHEN kind='scratch_refresh' THEN m.form_url ELSE m.results_url END,
 'meeting_id',m.id,'meeting_date',m.meeting_date,'timezone',m.timezone,
 'racecourse_name',(SELECT name FROM public.racecourses WHERE id=m.racecourse_id),'race_number',r.race_number,
 'race_name',r.race_name,'scheduled_start',r.scheduled_start,'entries',names,
 'jockeys',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',j.id,'name',j.name) ORDER BY j.name,j.id),'[]') FROM public.carnival_participant_prices p JOIN public.jockeys j ON p.jockey_id=j.id WHERE p.carnival_id=c_id),
 'trainers',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',t.id,'name',t.name) ORDER BY t.name,t.id),'[]') FROM public.carnival_participant_prices p JOIN public.trainers t ON p.trainer_id=t.id WHERE p.carnival_id=c_id));
END $fn$;
REVOKE ALL ON FUNCTION public.get_versioned_external_feed_context(uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_versioned_external_feed_context(uuid,uuid) TO service_role;
COMMIT;
