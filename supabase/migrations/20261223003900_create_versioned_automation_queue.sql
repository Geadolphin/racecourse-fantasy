-- 039 | Opt-in automation, leased work queue, retry controls and execution history.
-- Does not install or enable any cron jobs or external result/scratching fetcher.
BEGIN;
CREATE TABLE public.versioned_automation_jobs (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 carnival_round_id uuid NOT NULL REFERENCES public.carnival_rounds(id) ON DELETE RESTRICT,
 race_id uuid REFERENCES public.races(id) ON DELETE RESTRICT,
 job_kind text NOT NULL CHECK(job_kind IN ('lock','scratch_refresh','results_import','refresh_scores','finalise')),
 due_at timestamptz NOT NULL,
 available_at timestamptz NOT NULL,
 status text NOT NULL DEFAULT 'queued' CHECK(status IN ('queued','running','succeeded','failed','skipped')),
 attempts integer NOT NULL DEFAULT 0 CHECK(attempts>=0),
 max_attempts integer NOT NULL DEFAULT 6 CHECK(max_attempts BETWEEN 1 AND 20),
 lease_token uuid,
 lease_until timestamptz,
 last_error text,
 created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 UNIQUE NULLS NOT DISTINCT(carnival_round_id,race_id,job_kind,due_at),
 CHECK((race_id IS NULL)=(job_kind IN ('lock','finalise'))),
 CHECK((status='running')=(lease_token IS NOT NULL AND lease_until IS NOT NULL))
);
CREATE INDEX versioned_automation_ready_idx ON public.versioned_automation_jobs(available_at,job_kind) WHERE status='queued';
CREATE INDEX versioned_automation_running_idx ON public.versioned_automation_jobs(lease_until) WHERE status='running';
CREATE TABLE public.versioned_automation_attempts (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),job_id uuid NOT NULL REFERENCES public.versioned_automation_jobs(id) ON DELETE RESTRICT,
 attempt_number integer NOT NULL CHECK(attempt_number>=0),
 event text NOT NULL CHECK(event IN ('claimed','succeeded','retry_scheduled','failed','skipped','manual_retry')),
 occurred_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 message text CHECK(char_length(message)<=500),
 result jsonb
);
CREATE INDEX versioned_automation_attempts_job_idx ON public.versioned_automation_attempts(job_id,occurred_at);
ALTER TABLE public.versioned_automation_jobs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.versioned_automation_attempts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.versioned_automation_jobs,public.versioned_automation_attempts FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT ON public.versioned_automation_jobs,public.versioned_automation_attempts TO service_role;

-- Return why a queued job is no longer applicable (including rescheduled races);
-- NULL means eligible. The queue never dispatches archived/legacy targets.
CREATE FUNCTION public.versioned_automation_ineligible_reason(p_job_id uuid)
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
REVOKE ALL ON FUNCTION public.versioned_automation_ineligible_reason(uuid) FROM PUBLIC,anon,authenticated,service_role;

-- Explicit opt-in; installation does not change any shared automation settings.
-- Open/close still require the 038 coordinator; this only toggles processing.
CREATE FUNCTION public.set_versioned_round_automation(p_round_id uuid,p_enabled boolean)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE q public.carnival_rounds%ROWTYPE; c public.carnivals%ROWTYPE;
BEGIN
 IF p_enabled IS NULL THEN RAISE EXCEPTION 'Automation preference required'; END IF;
 SELECT * INTO STRICT q FROM public.carnival_rounds WHERE id=p_round_id;
 SELECT * INTO STRICT c FROM public.carnivals WHERE id=q.carnival_id FOR UPDATE;
 SELECT * INTO STRICT q FROM public.carnival_rounds WHERE id=p_round_id FOR UPDATE;
 IF c.lifecycle_status<>'active' OR q.status='completed' OR NOT EXISTS(SELECT 1 FROM public.rule_versions v WHERE v.id=c.rule_version_id AND v.status='published' AND v.code<>'2026-legacy') THEN
   RAISE EXCEPTION 'Only active new-version incomplete rounds can change automation';
 END IF;
 UPDATE public.carnival_rounds SET automation_enabled=p_enabled,updated_at=clock_timestamp() WHERE id=q.id;
 RETURN jsonb_build_object('carnival_round_id',q.id,'automation_enabled',p_enabled);
END $fn$;

CREATE FUNCTION public.enqueue_versioned_automation_jobs()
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
 WHERE r.status='scheduled' AND r.scheduled_start>clock_timestamp()
 UNION ALL SELECT q.id,r.id,'results_import',r.scheduled_start+interval '15 minutes' FROM enabled q JOIN public.races r ON r.carnival_round_id=q.id WHERE r.status IN ('scheduled','running')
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

-- Private completion helper, guarded by exact lease token.
-- External failure descriptions are generic codes, never raw HTTP responses,
-- JWTs, keys or supplied error text.
CREATE FUNCTION public.settle_versioned_automation_job(p_job_id uuid,p_lease_token uuid,p_success boolean,p_code text,p_internal_result jsonb DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE j public.versioned_automation_jobs%ROWTYPE; outcome text; event_name text; next_at timestamptz; detail text; at_time timestamptz:=clock_timestamp();
BEGIN
 SELECT * INTO STRICT j FROM public.versioned_automation_jobs WHERE id=p_job_id FOR UPDATE;
 IF j.status<>'running' OR j.lease_token IS DISTINCT FROM p_lease_token OR j.lease_until<=at_time OR p_success IS NULL THEN RAISE EXCEPTION 'Invalid, expired or replaced job lease'; END IF;
 IF p_success THEN
   outcome:='succeeded';event_name:='succeeded';next_at:=j.available_at;detail:=NULL;
 ELSE
   detail:=left(coalesce(p_code,'worker_error'),500);
   IF j.attempts>=j.max_attempts THEN outcome:='failed';event_name:='failed';next_at:=j.available_at;
   ELSE outcome:='queued';event_name:='retry_scheduled';next_at:=at_time+make_interval(mins=>least(15,power(2,least(j.attempts-1,4))::integer)); END IF;
 END IF;
 UPDATE public.versioned_automation_jobs SET status=outcome,available_at=next_at,lease_token=NULL,lease_until=NULL,last_error=detail,updated_at=at_time WHERE id=j.id;
 INSERT INTO public.versioned_automation_attempts(job_id,attempt_number,event,message,result) VALUES(j.id,j.attempts,event_name,detail,p_internal_result);
 RETURN jsonb_build_object('job_id',j.id,'status',outcome,'attempts',j.attempts,'available_at',next_at);
END $fn$;
REVOKE ALL ON FUNCTION public.settle_versioned_automation_job(uuid,uuid,boolean,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION public.claim_versioned_automation_job(p_worker_kind text)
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
 AND ((p_worker_kind='external')=(a.job_kind IN ('scratch_refresh','results_import')))
 ORDER BY CASE a.job_kind WHEN 'lock' THEN 0 WHEN 'scratch_refresh' THEN 1 WHEN 'results_import' THEN 2 WHEN 'refresh_scores' THEN 3 ELSE 4 END,
 a.available_at,a.id LIMIT 50 FOR UPDATE OF a SKIP LOCKED LOOP
   reason:=public.versioned_automation_ineligible_reason(j.id);
   IF reason IS NOT NULL THEN
     -- Pausing is reversible: keep current jobs queued, avoiding noisy failures.
     IF reason IN ('Automation disabled, paused, or not a new active carnival','Competition manually paused') THEN CONTINUE; END IF;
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

CREATE FUNCTION public.run_versioned_internal_automation_job(p_job_id uuid,p_lease_token uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE j public.versioned_automation_jobs%ROWTYPE; reason text; result jsonb; message text; state_code text;
BEGIN
 SELECT * INTO STRICT j FROM public.versioned_automation_jobs WHERE id=p_job_id FOR UPDATE;
 IF j.status<>'running' OR j.lease_token IS DISTINCT FROM p_lease_token OR j.lease_until<=clock_timestamp()
 OR j.job_kind NOT IN ('lock','refresh_scores','finalise') THEN RAISE EXCEPTION 'Invalid internal job lease'; END IF;
 reason:=public.versioned_automation_ineligible_reason(j.id);
 IF reason IS NOT NULL THEN
   IF reason IN ('Automation disabled, paused, or not a new active carnival','Competition manually paused') THEN
     UPDATE public.versioned_automation_jobs SET status='queued',attempts=greatest(attempts-1,0),lease_token=NULL,lease_until=NULL,available_at=clock_timestamp()+interval '1 minute',updated_at=clock_timestamp() WHERE id=j.id;
     INSERT INTO public.versioned_automation_attempts(job_id,attempt_number,event,message) VALUES(j.id,j.attempts,'retry_scheduled',reason);
     RETURN jsonb_build_object('job_id',j.id,'status','queued','paused',true);
   END IF;
   UPDATE public.versioned_automation_jobs SET status='skipped',lease_token=NULL,lease_until=NULL,last_error=reason,updated_at=clock_timestamp() WHERE id=j.id;
   INSERT INTO public.versioned_automation_attempts(job_id,attempt_number,event,message) VALUES(j.id,j.attempts,'skipped',reason);
   RETURN jsonb_build_object('job_id',j.id,'status','skipped');
 END IF;
 -- Hold shared round lock across eligibility recheck and operation, so a pause
 -- cannot interleave. Keep lock hierarchy identical to 038.
 PERFORM 1 FROM public.carnivals c JOIN public.carnival_rounds q ON q.carnival_id=c.id WHERE q.id=j.carnival_round_id FOR UPDATE OF c;
 PERFORM 1 FROM public.carnival_rounds WHERE id=j.carnival_round_id FOR UPDATE;
 IF public.versioned_automation_ineligible_reason(j.id) IS NOT NULL THEN
   RETURN public.settle_versioned_automation_job(j.id,p_lease_token,false,'state_changed',NULL);
 END IF;
 BEGIN
   result:=public.advance_versioned_carnival_round(j.carnival_round_id,j.job_kind);
 EXCEPTION WHEN OTHERS THEN
   GET STACKED DIAGNOSTICS message=MESSAGE_TEXT,state_code=RETURNED_SQLSTATE;
   -- Roll back failed coordinator operation; preserve the queue attempt.
   RETURN public.settle_versioned_automation_job(j.id,p_lease_token,false,left(state_code||': '||message,500),NULL);
 END;
 RETURN public.settle_versioned_automation_job(j.id,p_lease_token,true,NULL,result);
END $fn$;

-- External importer MUST call this inside its result/scratch write transaction.
-- Locks queue, carnival and shared round in the same order as internal jobs.
CREATE FUNCTION public.validate_versioned_external_automation_lease(p_job_id uuid,p_lease_token uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE j public.versioned_automation_jobs%ROWTYPE; reason text;
BEGIN
 SELECT * INTO STRICT j FROM public.versioned_automation_jobs WHERE id=p_job_id FOR UPDATE;
 IF j.status<>'running' OR j.lease_token IS DISTINCT FROM p_lease_token OR j.lease_until<=clock_timestamp()
 OR j.job_kind NOT IN ('scratch_refresh','results_import') THEN RAISE EXCEPTION 'Invalid external work lease'; END IF;
 PERFORM 1 FROM public.carnivals c JOIN public.carnival_rounds q ON q.carnival_id=c.id WHERE q.id=j.carnival_round_id FOR UPDATE OF c;
 PERFORM 1 FROM public.carnival_rounds WHERE id=j.carnival_round_id FOR UPDATE;
 PERFORM 1 FROM public.races WHERE id=j.race_id FOR UPDATE;
 reason:=public.versioned_automation_ineligible_reason(j.id);
 IF reason IS NOT NULL THEN RAISE EXCEPTION 'External job no longer eligible: %',reason; END IF;
 RETURN jsonb_build_object('job_id',j.id,'race_id',j.race_id,'carnival_round_id',j.carnival_round_id,'job_kind',j.job_kind);
END $fn$;

CREATE FUNCTION public.finish_versioned_external_automation_job(p_job_id uuid,p_lease_token uuid,p_success boolean,p_error_code text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE j public.versioned_automation_jobs%ROWTYPE; resolved boolean;
BEGIN
 SELECT * INTO STRICT j FROM public.versioned_automation_jobs WHERE id=p_job_id FOR UPDATE;
 IF j.job_kind NOT IN ('scratch_refresh','results_import') OR j.status<>'running' OR j.lease_token IS DISTINCT FROM p_lease_token OR j.lease_until<=clock_timestamp() THEN RAISE EXCEPTION 'Invalid external job lease'; END IF;
 IF p_success IS NULL THEN RAISE EXCEPTION 'External outcome required'; END IF;
 IF j.job_kind='results_import' AND p_success THEN
   SELECT EXISTS(SELECT 1 FROM public.races r WHERE r.id=j.race_id AND r.carnival_round_id=j.carnival_round_id AND r.status IN ('official','cancelled','abandoned')) INTO resolved;
   IF NOT resolved THEN p_success:=false;p_error_code:='result_not_official'; END IF;
 END IF;
 IF NOT p_success AND coalesce(p_error_code,'worker_error') NOT IN ('worker_error','source_unavailable','result_not_official','source_incomplete','identity_review','invalid_response','timeout','state_changed') THEN
   p_error_code:='worker_error';
 END IF;
 RETURN public.settle_versioned_automation_job(j.id,p_lease_token,p_success,coalesce(p_error_code,'worker_error'),NULL);
END $fn$;

CREATE FUNCTION public.retry_versioned_automation_job(p_job_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE j public.versioned_automation_jobs%ROWTYPE; reason text;
BEGIN
 SELECT * INTO STRICT j FROM public.versioned_automation_jobs WHERE id=p_job_id FOR UPDATE;
 IF j.status NOT IN ('failed','skipped','queued') THEN RAISE EXCEPTION 'Only failed, skipped or pending work can be retried'; END IF;
 reason:=public.versioned_automation_ineligible_reason(j.id);
 IF reason IS NOT NULL THEN RAISE EXCEPTION 'Job cannot be retried: %',reason; END IF;
 -- Preserve attempt numbering and log history while granting six more attempts.
 IF j.attempts>=20 THEN RAISE EXCEPTION 'Attempt safety ceiling reached; investigate before creating replacement work'; END IF;
 UPDATE public.versioned_automation_jobs SET status='queued',max_attempts=least(20,greatest(max_attempts,attempts+6)),
 available_at=greatest(clock_timestamp(),due_at),last_error=NULL,updated_at=clock_timestamp() WHERE id=j.id;
 INSERT INTO public.versioned_automation_attempts(job_id,attempt_number,event) VALUES(j.id,j.attempts,'manual_retry');
 RETURN jsonb_build_object('job_id',j.id,'status','queued');
END $fn$;

-- Single bounded scheduler tick. The cron definition is intentionally not
-- created here; a development worker may invoke this manually.
CREATE FUNCTION public.tick_versioned_round_automation(p_limit integer DEFAULT 5)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE queued jsonb; j jsonb; outcome jsonb; runs jsonb:='[]'::jsonb; n integer;
BEGIN
 IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 10 THEN RAISE EXCEPTION 'Tick limit must be 1-10'; END IF;
 IF NOT pg_catalog.pg_try_advisory_xact_lock(pg_catalog.hashtextextended('racecourse-versioned-automation-tick',0)) THEN
   RETURN jsonb_build_object('busy',true,'runs','[]'::jsonb);
 END IF;
 queued:=public.enqueue_versioned_automation_jobs();
 FOR n IN 1..p_limit LOOP
   j:=public.claim_versioned_automation_job('internal');
   EXIT WHEN j IS NULL;
   outcome:=public.run_versioned_internal_automation_job((j->>'id')::uuid,(j->>'lease_token')::uuid);
   runs:=runs||jsonb_build_array(outcome);
 END LOOP;
 RETURN queued||jsonb_build_object('busy',false,'runs',runs);
END $fn$;

REVOKE ALL ON FUNCTION public.set_versioned_round_automation(uuid,boolean),public.enqueue_versioned_automation_jobs(),public.claim_versioned_automation_job(text),
 public.run_versioned_internal_automation_job(uuid,uuid),public.validate_versioned_external_automation_lease(uuid,uuid),public.finish_versioned_external_automation_job(uuid,uuid,boolean,text),public.retry_versioned_automation_job(uuid),public.tick_versioned_round_automation(integer)
 FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.set_versioned_round_automation(uuid,boolean),public.enqueue_versioned_automation_jobs(),public.claim_versioned_automation_job(text),
 public.run_versioned_internal_automation_job(uuid,uuid),public.validate_versioned_external_automation_lease(uuid,uuid),public.finish_versioned_external_automation_job(uuid,uuid,boolean,text),public.retry_versioned_automation_job(uuid),public.tick_versioned_round_automation(integer)
 TO service_role;
COMMIT;
