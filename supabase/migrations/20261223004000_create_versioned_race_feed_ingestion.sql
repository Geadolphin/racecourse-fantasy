-- 040 | Atomic, normalized race feed application (scratchings, promotions,
-- jockey/trainer changes, official results and cancellations). Fetch/parser
-- remains a separate worker; no network calls or cron are installed here.
BEGIN;
ALTER TABLE public.race_results ADD COLUMN result_rule_version_id uuid REFERENCES public.rule_versions(id) ON DELETE RESTRICT;

-- Legacy result finalisation must not mutate new-version race results.
-- New results are keyed to the associated carnival's rule version.
CREATE FUNCTION public.guard_versioned_race_result()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE old_version uuid; new_version uuid;
BEGIN
 IF TG_OP<>'INSERT' THEN
   SELECT c.rule_version_id INTO old_version FROM public.race_entries e JOIN public.races r ON r.id=e.race_id
   JOIN public.carnival_rounds q ON q.id=r.carnival_round_id JOIN public.carnivals c ON c.id=q.carnival_id
   JOIN public.rule_versions v ON v.id=c.rule_version_id WHERE e.id=OLD.race_entry_id AND v.code<>'2026-legacy';
   IF old_version IS NOT NULL AND (TG_OP='DELETE' OR (OLD.is_official AND OLD.result_rule_version_id IS DISTINCT FROM old_version)) THEN
     RAISE EXCEPTION 'Versioned race result deletion or legacy mutation is prohibited';
   END IF;
 END IF;
 IF TG_OP='DELETE' THEN RETURN OLD; END IF;
 SELECT c.rule_version_id INTO new_version FROM public.race_entries e JOIN public.races r ON r.id=e.race_id
 JOIN public.carnival_rounds q ON q.id=r.carnival_round_id JOIN public.carnivals c ON c.id=q.carnival_id
 JOIN public.rule_versions v ON v.id=c.rule_version_id WHERE e.id=NEW.race_entry_id AND v.code<>'2026-legacy';
 IF NEW.result_rule_version_id IS DISTINCT FROM new_version OR (TG_OP='UPDATE' AND OLD.race_entry_id IS DISTINCT FROM NEW.race_entry_id AND (old_version IS NOT NULL OR new_version IS NOT NULL)) THEN
   RAISE EXCEPTION 'Use the matching versioned race result importer';
 END IF;
 RETURN NEW;
END $fn$;
REVOKE ALL ON FUNCTION public.guard_versioned_race_result() FROM PUBLIC,anon,authenticated,service_role;
CREATE TRIGGER guard_versioned_race_result_trigger BEFORE INSERT OR UPDATE OR DELETE ON public.race_results
 FOR EACH ROW EXECUTE FUNCTION public.guard_versioned_race_result();

-- Add a version filter to the audited legacy 20-minute dispatcher, without
-- replacing its configuration or secret handling. Abort if its known query
-- has drifted instead of silently changing an unfamiliar implementation.
DO $legacy$
DECLARE d text; needle text:='where r.status in (''scheduled'', ''running'')';
BEGIN
 IF to_regprocedure('public.dispatch_due_race_result_checks()') IS NOT NULL THEN
   SELECT pg_get_functiondef('public.dispatch_due_race_result_checks()'::regprocedure) INTO d;
   IF position(needle IN d)=0 OR (length(d)-length(replace(d,needle,'')))/length(needle)<>1 THEN
     RAISE EXCEPTION 'Legacy dispatcher query differs from audited definition; review before installing';
   END IF;
   EXECUTE replace(d,needle,needle||' AND NOT public.is_versioned_competition_season((SELECT rr.season_id FROM public.rounds rr WHERE rr.id=r.round_id))');
 END IF;
END $legacy$;

CREATE TABLE public.versioned_race_feed_receipts (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 race_id uuid NOT NULL REFERENCES public.races(id) ON DELETE RESTRICT,
 carnival_round_id uuid NOT NULL REFERENCES public.carnival_rounds(id) ON DELETE RESTRICT,
 rule_version_id uuid NOT NULL REFERENCES public.rule_versions(id) ON DELETE RESTRICT,
 job_id uuid REFERENCES public.versioned_automation_jobs(id) ON DELETE RESTRICT,
 feed_kind text NOT NULL CHECK(feed_kind IN ('scratch_refresh','results_import')),
 source_type text NOT NULL CHECK(source_type IN ('racing_australia','admin_manual')),
 race_outcome text NOT NULL CHECK(race_outcome IN ('scheduled','official','cancelled','abandoned')),
 normalized_payload jsonb NOT NULL CHECK(jsonb_typeof(normalized_payload)='object'),
 entry_count integer NOT NULL CHECK(entry_count>=0),
 imported_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX versioned_race_feed_receipts_race_idx ON public.versioned_race_feed_receipts(race_id,feed_kind,imported_at DESC);
CREATE UNIQUE INDEX versioned_race_feed_receipts_job_idx ON public.versioned_race_feed_receipts(job_id) WHERE job_id IS NOT NULL;
ALTER TABLE public.versioned_race_feed_receipts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.versioned_race_feed_receipts FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT ON public.versioned_race_feed_receipts TO service_role;

CREATE FUNCTION public.apply_versioned_race_feed(
 p_race_id uuid,p_feed_kind text,p_payload jsonb,p_source_type text,p_job_id uuid DEFAULT NULL,p_lease_token uuid DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE cv public.carnivals%ROWTYPE; q public.carnival_rounds%ROWTYPE; r public.races%ROWTYPE;
 prior public.versioned_race_feed_receipts%ROWTYPE; receipt public.versioned_race_feed_receipts%ROWTYPE;
 entry public.race_entries%ROWTYPE; result_row record; v_lease jsonb; normalized jsonb; rows_json jsonb;
 v_outcome text; v_count integer; v_expected integer; v_now timestamptz; v_price integer; v_points integer;
 v_entry_status text; v_scratch_at timestamptz;
BEGIN
 IF p_feed_kind IS NULL OR p_feed_kind NOT IN ('scratch_refresh','results_import') OR p_source_type IS NULL
 OR p_source_type NOT IN ('racing_australia','admin_manual')
 OR jsonb_typeof(p_payload) IS DISTINCT FROM 'object' OR jsonb_typeof(p_payload->'entries') IS DISTINCT FROM 'array'
 OR (p_job_id IS NULL)<>(p_lease_token IS NULL) THEN RAISE EXCEPTION 'Invalid normalized feed envelope'; END IF;
 IF p_job_id IS NOT NULL THEN
   IF p_source_type<>'racing_australia' THEN RAISE EXCEPTION 'Scheduled worker requires the configured provider'; END IF;
   v_lease:=public.validate_versioned_external_automation_lease(p_job_id,p_lease_token);
   IF (v_lease->>'race_id')::uuid IS DISTINCT FROM p_race_id OR v_lease->>'job_kind' IS DISTINCT FROM p_feed_kind THEN RAISE EXCEPTION 'Job lease does not match race/feed'; END IF;
 END IF;
 SELECT * INTO STRICT r FROM public.races WHERE id=p_race_id;
 SELECT * INTO STRICT q FROM public.carnival_rounds WHERE id=r.carnival_round_id;
 SELECT * INTO STRICT cv FROM public.carnivals WHERE id=q.carnival_id FOR UPDATE;
 SELECT * INTO STRICT q FROM public.carnival_rounds WHERE id=q.id FOR UPDATE;
 SELECT * INTO STRICT r FROM public.races WHERE id=p_race_id FOR UPDATE;
 IF r.carnival_round_id IS DISTINCT FROM q.id OR cv.lifecycle_status<>'active' OR q.carnival_id<>cv.id
 OR NOT EXISTS(SELECT 1 FROM public.rule_versions v WHERE v.id=cv.rule_version_id AND v.status='published' AND v.code<>'2026-legacy')
 OR q.status='completed' OR r.scheduled_start IS NULL OR NOT isfinite(r.scheduled_start) OR q.lockout_at IS NULL THEN RAISE EXCEPTION 'Race must belong to an active new-version incomplete round'; END IF;
 v_outcome:=p_payload->>'status'; v_count:=jsonb_array_length(p_payload->'entries');
 IF v_outcome IS NULL OR (p_feed_kind='scratch_refresh' AND v_outcome<>'scheduled')
 OR (p_feed_kind='results_import' AND v_outcome NOT IN ('official','cancelled','abandoned')) THEN RAISE EXCEPTION 'Invalid feed outcome'; END IF;
 IF v_count>100 THEN RAISE EXCEPTION 'Unexpectedly large race field'; END IF;
 PERFORM 1 FROM public.race_entries WHERE race_id=r.id ORDER BY id FOR UPDATE;
 PERFORM 1 FROM public.race_results rr JOIN public.race_entries e ON e.id=rr.race_entry_id WHERE e.race_id=r.id ORDER BY rr.id FOR UPDATE OF rr;
 SELECT count(*) INTO v_expected FROM public.race_entries WHERE race_id=r.id;
 IF (v_outcome IN ('official','scheduled') AND (v_expected=0 OR v_count<>v_expected)) OR
 (v_outcome IN ('cancelled','abandoned') AND v_count<>0) THEN RAISE EXCEPTION 'Explicit state required for every race entry; cancelled races must have no result entries'; END IF;
 IF EXISTS(SELECT 1 FROM jsonb_to_recordset(p_payload->'entries') x(race_entry_id uuid,status text,jockey_id uuid,trainer_id uuid,finishing_position integer,is_dead_heat boolean)
 LEFT JOIN public.race_entries e ON e.id=x.race_entry_id AND e.race_id=r.id
 WHERE e.id IS NULL OR x.status IS NULL OR
 (p_feed_kind='scratch_refresh' AND (x.status NOT IN ('runner','scratched','emergency') OR x.finishing_position IS NOT NULL OR coalesce(x.is_dead_heat,false)))
 OR (p_feed_kind='results_import' AND (x.status NOT IN ('finished','non_finisher','scratched') OR (x.status='finished' AND (x.finishing_position IS NULL OR x.finishing_position<=0))
 OR (x.status<>'finished' AND (x.finishing_position IS NOT NULL OR coalesce(x.is_dead_heat,false)))))
 OR (x.status IN ('runner','finished','non_finisher') AND (x.jockey_id IS NULL OR x.trainer_id IS NULL))
 OR (x.jockey_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.carnival_participant_prices p WHERE p.carnival_id=cv.id AND p.jockey_id=x.jockey_id))
 OR (x.trainer_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.carnival_participant_prices p WHERE p.carnival_id=cv.id AND p.trainer_id=x.trainer_id))
 OR NOT EXISTS(SELECT 1 FROM public.carnival_participant_prices p WHERE p.carnival_id=cv.id AND p.horse_id=e.horse_id)
 ) THEN RAISE EXCEPTION 'Unknown entry, invalid result, or unregistered participant; review required'; END IF;
 IF (SELECT count(DISTINCT x.race_entry_id) FROM jsonb_to_recordset(p_payload->'entries') x(race_entry_id uuid))<>v_count THEN RAISE EXCEPTION 'Duplicate race entries'; END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_object('race_entry_id',x.race_entry_id,'status',x.status,'jockey_id',coalesce(x.jockey_id,e.jockey_id),
 'trainer_id',coalesce(x.trainer_id,e.trainer_id),'finishing_position',x.finishing_position,'is_dead_heat',coalesce(x.is_dead_heat,false)) ORDER BY x.race_entry_id),'[]'::jsonb)
 INTO rows_json FROM jsonb_to_recordset(p_payload->'entries') x(race_entry_id uuid,status text,jockey_id uuid,trainer_id uuid,finishing_position integer,is_dead_heat boolean)
 JOIN public.race_entries e ON e.id=x.race_entry_id;
 normalized:=jsonb_build_object('status',v_outcome,'entries',rows_json);
 SELECT * INTO prior FROM public.versioned_race_feed_receipts a WHERE a.race_id=r.id AND a.feed_kind=p_feed_kind ORDER BY a.imported_at DESC,a.id DESC LIMIT 1;
 -- Official repeat with the same normalized data is safe; corrections are
 -- explicit and will have their own replay path, never silently overwritten.
 IF r.status IN ('official','cancelled','abandoned') THEN
   IF p_feed_kind='results_import' AND prior.id IS NOT NULL AND prior.normalized_payload=normalized AND r.status=v_outcome
   AND (v_outcome<>'official' OR NOT EXISTS(
      SELECT 1 FROM jsonb_to_recordset(rows_json) x(race_entry_id uuid,status text,jockey_id uuid,trainer_id uuid,finishing_position integer,is_dead_heat boolean)
      LEFT JOIN public.race_results rr ON rr.race_entry_id=x.race_entry_id
      JOIN public.race_entries e ON e.id=x.race_entry_id
      WHERE rr.is_official IS DISTINCT FROM true OR rr.result_rule_version_id IS DISTINCT FROM cv.rule_version_id OR rr.result_status IS DISTINCT FROM x.status
      OR rr.finishing_position IS DISTINCT FROM x.finishing_position OR rr.is_dead_heat IS DISTINCT FROM x.is_dead_heat
      OR e.jockey_id IS DISTINCT FROM x.jockey_id OR e.trainer_id IS DISTINCT FROM x.trainer_id)) THEN
     RETURN jsonb_build_object('race_id',r.id,'changed',false,'receipt_id',prior.id,'status',r.status);
   END IF;
   RAISE EXCEPTION 'Resolved race cannot be changed by routine import; use explicit correction workflow';
 END IF;
 IF p_feed_kind='scratch_refresh' THEN
   IF q.status NOT IN ('draft','open','locked') OR r.status<>'scheduled' OR clock_timestamp()>=r.scheduled_start THEN RAISE EXCEPTION 'Scratch refresh requires a scheduled, not-yet-started race'; END IF;
 ELSE
   IF r.status NOT IN ('scheduled','running') OR
   (v_outcome='official' AND (q.status<>'locked' OR clock_timestamp()<r.scheduled_start))
   OR (v_outcome IN ('cancelled','abandoned') AND (q.status NOT IN ('draft','open','locked') OR (p_job_id IS NOT NULL AND q.status<>'locked'))) THEN RAISE EXCEPTION 'Result import requires an eligible race and round status'; END IF;
   IF v_outcome='official' AND NOT EXISTS(SELECT 1 FROM public.carnival_round_price_snapshots s WHERE s.carnival_round_id=q.id AND s.rule_version_id=cv.rule_version_id AND s.frozen_at IS NOT NULL) THEN RAISE EXCEPTION 'Frozen round prices required'; END IF;
 END IF;
 IF EXISTS(SELECT 1 FROM jsonb_to_recordset(rows_json) x(race_entry_id uuid,status text,jockey_id uuid,trainer_id uuid)
 JOIN public.race_entries e ON e.id=x.race_entry_id WHERE
 (x.status IN ('runner','finished','non_finisher') AND e.entry_status<>'runner' AND p_source_type<>'admin_manual')
 OR (x.status IN ('runner','finished','non_finisher') AND q.status='locked' AND NOT EXISTS(
 SELECT 1 FROM public.carnival_round_participant_price_snapshots ps JOIN public.carnival_participant_prices p ON p.id=ps.participant_price_id
 WHERE ps.carnival_round_id=q.id AND p.carnival_id=cv.id AND p.jockey_id=x.jockey_id))
 OR (x.status IN ('runner','finished','non_finisher') AND q.status='locked' AND NOT EXISTS(
 SELECT 1 FROM public.carnival_round_participant_price_snapshots ps JOIN public.carnival_participant_prices p ON p.id=ps.participant_price_id
 WHERE ps.carnival_round_id=q.id AND p.carnival_id=cv.id AND p.trainer_id=x.trainer_id))
 ) THEN RAISE EXCEPTION 'Reinstatement or participant missing frozen price requires manual review'; END IF;
 IF v_outcome='official' THEN
   IF EXISTS(SELECT 1 FROM (SELECT x.finishing_position,x.is_dead_heat,rank() OVER(ORDER BY x.finishing_position) expected,
    count(*) OVER(PARTITION BY x.finishing_position) tied FROM jsonb_to_recordset(rows_json) x(status text,finishing_position integer,is_dead_heat boolean) WHERE x.status='finished') z
    WHERE z.finishing_position<>z.expected OR z.is_dead_heat<>(z.tied>1)) THEN RAISE EXCEPTION 'Invalid placing sequence/dead heat flags'; END IF;
   IF EXISTS(SELECT 1 FROM jsonb_to_recordset(rows_json) x(status text,jockey_id uuid) WHERE x.status IN ('finished','non_finisher') GROUP BY x.jockey_id HAVING count(*)>1) THEN RAISE EXCEPTION 'Jockey cannot ride multiple actual runners in one race'; END IF;
   IF EXISTS(SELECT 1 FROM jsonb_to_recordset(rows_json) x(race_entry_id uuid,status text) JOIN public.race_entries e ON e.id=x.race_entry_id
   JOIN public.race_entries e2 ON e2.horse_id=e.horse_id AND e2.race_id<>r.id JOIN public.races r2 ON r2.id=e2.race_id AND r2.carnival_round_id=q.id
   JOIN public.race_results rr ON rr.race_entry_id=e2.id AND rr.is_official AND rr.result_status IN ('finished','non_finisher')
   WHERE x.status IN ('finished','non_finisher')) THEN RAISE EXCEPTION 'Horse already has another actual start in this shared round'; END IF;
   IF NOT EXISTS(SELECT 1 FROM jsonb_to_recordset(rows_json) x(status text) WHERE x.status IN ('finished','non_finisher')) THEN RAISE EXCEPTION 'Official race must have at least one actual starter'; END IF;
 END IF;
 IF EXISTS(SELECT 1 FROM public.race_results rr JOIN public.race_entries e ON e.id=rr.race_entry_id WHERE e.race_id=r.id AND rr.is_official) THEN RAISE EXCEPTION 'Unexpected existing official rows'; END IF;
 v_now:=clock_timestamp();
 FOR result_row IN SELECT * FROM jsonb_to_recordset(rows_json) x(race_entry_id uuid,status text,jockey_id uuid,trainer_id uuid,finishing_position integer,is_dead_heat boolean) LOOP
   SELECT * INTO STRICT entry FROM public.race_entries WHERE id=result_row.race_entry_id;
   v_entry_status:=CASE WHEN result_row.status='scratched' THEN
     CASE WHEN entry.entry_status IN ('scratched_before_lockout','scratched_after_lockout') THEN entry.entry_status
     WHEN v_now<q.lockout_at THEN 'scratched_before_lockout' ELSE 'scratched_after_lockout' END ELSE 'runner' END;
   v_scratch_at:=CASE WHEN result_row.status='scratched' THEN coalesce(entry.scratched_at,v_now) ELSE NULL END;
   UPDATE public.race_entries SET entry_status=v_entry_status,scratched_at=v_scratch_at,
   is_emergency=CASE WHEN result_row.status='emergency' THEN true WHEN result_row.status IN ('runner','finished','non_finisher') THEN false ELSE entry.is_emergency END,
   jockey_id=result_row.jockey_id,trainer_id=result_row.trainer_id,updated_at=v_now WHERE id=entry.id;
   IF v_outcome='official' THEN
     SELECT ps.underlying_price INTO STRICT v_price FROM public.carnival_round_participant_price_snapshots ps JOIN public.carnival_participant_prices p ON p.id=ps.participant_price_id
     WHERE ps.carnival_round_id=q.id AND p.carnival_id=cv.id AND p.horse_id=entry.horse_id;
     v_points:=public.calculate_versioned_participant_points(cv.rule_version_id,'horse',r.grade,result_row.finishing_position,result_row.status);
     -- Legacy price columns are neutral snapshots. Only the round-end ledger
     -- changes actual underlying prices; never call the old result finaliser.
     INSERT INTO public.race_results(race_entry_id,finishing_position,result_status,fantasy_points,price_change,price_before,price_after,is_dead_heat,is_official,recorded_at,updated_at,result_rule_version_id)
     VALUES(entry.id,result_row.finishing_position,result_row.status,v_points,0,v_price,v_price,result_row.is_dead_heat,true,v_now,v_now,cv.rule_version_id)
     ON CONFLICT(race_entry_id) DO UPDATE SET finishing_position=excluded.finishing_position,result_status=excluded.result_status,fantasy_points=excluded.fantasy_points,
     price_change=0,price_before=excluded.price_before,price_after=excluded.price_after,is_dead_heat=excluded.is_dead_heat,is_official=true,recorded_at=excluded.recorded_at,
     updated_at=excluded.updated_at,result_rule_version_id=excluded.result_rule_version_id;
   END IF;
 END LOOP;
 IF p_feed_kind='scratch_refresh' AND clock_timestamp()>=r.scheduled_start THEN RAISE EXCEPTION 'Race started during scratch update; no changes committed'; END IF;
 IF p_feed_kind='results_import' THEN
   UPDATE public.races SET status=v_outcome,official_result_declared_at=CASE WHEN v_outcome='official' THEN v_now ELSE NULL END,updated_at=v_now WHERE id=r.id;
 END IF;
 INSERT INTO public.versioned_race_feed_receipts(race_id,carnival_round_id,rule_version_id,job_id,feed_kind,source_type,race_outcome,normalized_payload,entry_count)
 VALUES(r.id,q.id,cv.rule_version_id,p_job_id,p_feed_kind,p_source_type,v_outcome,normalized,v_count) RETURNING * INTO receipt;
 IF p_job_id IS NOT NULL THEN PERFORM public.finish_versioned_external_automation_job(p_job_id,p_lease_token,true,NULL); END IF;
 RETURN jsonb_build_object('race_id',r.id,'status',v_outcome,'receipt_id',receipt.id,'entry_count',v_count,'changed',true);
END $fn$;
REVOKE ALL ON FUNCTION public.apply_versioned_race_feed(uuid,text,jsonb,text,uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.apply_versioned_race_feed(uuid,text,jsonb,text,uuid,uuid) TO service_role;
COMMIT;
