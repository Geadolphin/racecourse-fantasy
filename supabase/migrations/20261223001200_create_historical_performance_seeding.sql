-- 012 | Historical horse form and performance seeding.
-- Read-only preparation. No update to existing horses, results, or price histories.
-- Callers provide verified recent real-world starts from their source, most
-- recent first or unsorted; this routine orders by timestamp. An empty list and
-- zero career starts means a verified career debutant, not missing form.
BEGIN;

CREATE FUNCTION public.prepare_versioned_horse_history(
 p_rule_version_id uuid,
 p_cutoff timestamptz,
 p_verified_career_starts integer,
 p_runs jsonb
) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path = ''
AS $fn$
DECLARE
 row_data jsonb; source_key text; seen_keys text[] := ARRAY[]::text[];
 seen_times timestamptz[] := ARRAY[]::timestamptz[];
 perf_time timestamptz; grade_key text; result_key text; pos integer;
 pts integer; valid_count integer := 0;
 starts jsonb := '[]'::jsonb; recent jsonb; be_scores jsonb;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM public.rule_versions v WHERE v.id=p_rule_version_id)
 OR p_cutoff IS NULL OR NOT isfinite(p_cutoff)
 OR p_verified_career_starts IS NULL OR p_verified_career_starts<0
 OR jsonb_typeof(p_runs) IS DISTINCT FROM 'array' THEN
   RAISE EXCEPTION 'A valid rule version, cutoff, verified career count and history array are required';
 END IF;
 FOR row_data IN SELECT value FROM jsonb_array_elements(p_runs)
 LOOP
   IF jsonb_typeof(row_data) IS DISTINCT FROM 'object' THEN RAISE EXCEPTION 'History items must be objects'; END IF;
   source_key:=nullif(btrim(row_data->>'source_key'),'');
   IF source_key IS NULL OR source_key=ANY(seen_keys) THEN RAISE EXCEPTION 'Missing or duplicate history source key'; END IF;
   seen_keys:=array_append(seen_keys,source_key);
   -- Require a dated ISO timestamp with an explicit timezone. No undated
   -- form-order rows, or guesses about timezone/cutoff.
   IF coalesce(row_data->>'performance_at','') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?(Z|[+-][0-9]{2}:[0-9]{2})$' THEN
      RAISE EXCEPTION 'History requires a timestamp with an explicit timezone';
   END IF;
   perf_time:=(row_data->>'performance_at')::timestamptz;
   IF NOT isfinite(perf_time) OR perf_time>=p_cutoff THEN RAISE EXCEPTION 'History start must precede the cutoff'; END IF;
   grade_key:=CASE WHEN row_data->>'grade'='Listed' THEN 'L' ELSE row_data->>'grade' END;
   result_key:=row_data->>'result_status';
   IF grade_key IS NULL OR grade_key NOT IN ('G1','G2','G3','L','Other')
   OR result_key IS NULL OR result_key NOT IN ('finished','non_finisher','scratched') THEN
      RAISE EXCEPTION 'Invalid historical grade or result status';
   END IF;
   pos:=NULL;
   IF result_key='finished' THEN
     IF jsonb_typeof(row_data->'finishing_position') IS DISTINCT FROM 'number'
        OR coalesce(row_data->>'finishing_position','') !~ '^[1-9][0-9]*$' THEN
       RAISE EXCEPTION 'Finished historical start requires an integer placing';
     END IF;
     pos:=(row_data->>'finishing_position')::integer;
   ELSIF row_data->>'finishing_position' IS NOT NULL THEN
     RAISE EXCEPTION 'Scratch or non-finisher cannot have a placing';
   END IF;
   IF result_key='scratched' THEN CONTINUE; END IF;
   IF perf_time=ANY(seen_times) THEN RAISE EXCEPTION 'Duplicate historical start time; review source records'; END IF;
   seen_times:=array_append(seen_times,perf_time);
   pts:=public.calculate_versioned_participant_points(p_rule_version_id,'horse',grade_key,pos,result_key);
   starts:=starts||jsonb_build_array(jsonb_build_object(
     'source_key',source_key,'performance_at',perf_time,'grade',grade_key,
     'result_status',result_key,'finishing_position',pos,'fantasy_points',pts));
   valid_count:=valid_count+1;
 END LOOP;
 IF valid_count>p_verified_career_starts OR valid_count<least(2,p_verified_career_starts) THEN
   RAISE EXCEPTION 'Verified career count and supplied eligible history disagree or BE history is incomplete';
 END IF;
 SELECT coalesce(jsonb_agg(x ORDER BY (x->>'performance_at')::timestamptz DESC),'[]'::jsonb)
 INTO recent
 FROM (SELECT value x FROM jsonb_array_elements(starts) ORDER BY (value->>'performance_at')::timestamptz DESC LIMIT 3) s;
 SELECT coalesce(jsonb_agg((x->>'fantasy_points')::integer ORDER BY (x->>'performance_at')::timestamptz DESC),'[]'::jsonb)
 INTO be_scores
 FROM (SELECT value x FROM jsonb_array_elements(recent) ORDER BY (value->>'performance_at')::timestamptz DESC LIMIT 2) s;
 RETURN jsonb_build_object(
   'rule_version_id',p_rule_version_id,'cutoff',p_cutoff,
   'verified_career_starts',p_verified_career_starts,
   'valid_starts_supplied',valid_count,'recent_scores',be_scores,
   'recent_form',recent,'form_complete',valid_count>=least(3,p_verified_career_starts));
END $fn$;

-- Use only a specifically selected archived RF carnival for the opening-price
-- blend. Score official finishes anew, never reuse legacy fantasy_points.
-- Missing or duplicated official records are rejected, not treated as zero.
CREATE FUNCTION public.get_versioned_prior_carnival_horse_scores(
 p_rule_version_id uuid,p_prior_carnival_id uuid,p_horse_id uuid
) RETURNS integer[]
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path = ''
AS $fn$
DECLARE scores integer[];
BEGIN
 IF NOT EXISTS (SELECT 1 FROM public.rule_versions v WHERE v.id=p_rule_version_id)
 OR NOT EXISTS (SELECT 1 FROM public.carnivals c WHERE c.id=p_prior_carnival_id AND c.lifecycle_status='archived')
 OR NOT EXISTS (SELECT 1 FROM public.horses h WHERE h.id=p_horse_id) THEN
   RAISE EXCEPTION 'A known rule version, archived prior carnival and horse are required';
 END IF;
 IF NOT EXISTS (SELECT 1 FROM public.carnival_rounds cr WHERE cr.carnival_id=p_prior_carnival_id)
 OR EXISTS (SELECT 1 FROM public.carnival_rounds cr WHERE cr.carnival_id=p_prior_carnival_id AND cr.status<>'completed')
 OR EXISTS (SELECT 1 FROM public.races r JOIN public.carnival_rounds cr ON cr.id=r.carnival_round_id
     WHERE cr.carnival_id=p_prior_carnival_id AND r.status NOT IN ('official','abandoned','cancelled')) THEN
   RAISE EXCEPTION 'Prior carnival results are incomplete';
 END IF;
 IF EXISTS (
   SELECT 1 FROM public.races r
   JOIN public.carnival_rounds cr ON cr.id=r.carnival_round_id
   JOIN public.race_entries e ON e.race_id=r.id
   LEFT JOIN public.race_results rr ON rr.race_entry_id=e.id AND rr.is_official
   WHERE cr.carnival_id=p_prior_carnival_id AND r.status='official' AND e.horse_id=p_horse_id
   GROUP BY e.id
   HAVING count(rr.id)<>1
 ) THEN RAISE EXCEPTION 'Missing or duplicate official historical horse result'; END IF;
 SELECT coalesce(array_agg(
     public.calculate_versioned_participant_points(p_rule_version_id,'horse',r.grade,rr.finishing_position,rr.result_status)
     ORDER BY r.scheduled_start DESC,r.id DESC
   ),ARRAY[]::integer[])
 INTO scores
 FROM public.races r
 JOIN public.carnival_rounds cr ON cr.id=r.carnival_round_id
 JOIN public.race_entries e ON e.race_id=r.id
 JOIN public.race_results rr ON rr.race_entry_id=e.id AND rr.is_official
 WHERE cr.carnival_id=p_prior_carnival_id AND r.status='official'
 AND e.horse_id=p_horse_id AND rr.result_status IN ('finished','non_finisher');
 RETURN scores;
END $fn$;

REVOKE ALL ON FUNCTION public.prepare_versioned_horse_history(uuid,timestamptz,integer,jsonb) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.get_versioned_prior_carnival_horse_scores(uuid,uuid,uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.prepare_versioned_horse_history(uuid,timestamptz,integer,jsonb) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_versioned_prior_carnival_horse_scores(uuid,uuid,uuid) TO service_role;
-- Explicit minimum column reads for the invoker-only backend helper.
GRANT SELECT(id,lifecycle_status) ON public.carnivals TO service_role;
GRANT SELECT(id,carnival_id,status) ON public.carnival_rounds TO service_role;
GRANT SELECT(id,carnival_round_id,status,grade,scheduled_start) ON public.races TO service_role;
GRANT SELECT(id,race_id,horse_id) ON public.race_entries TO service_role;
GRANT SELECT(id,race_entry_id,is_official,result_status,finishing_position) ON public.race_results TO service_role;
GRANT SELECT(id) ON public.horses TO service_role;

COMMENT ON FUNCTION public.prepare_versioned_horse_history(uuid,timestamptz,integer,jsonb) IS
'Read-only validated seed preview: last two raw scores for BE, last three valid starts for form, newest first. Caller verifies source completeness and career count; no automatic imports.';
COMMENT ON FUNCTION public.get_versioned_prior_carnival_horse_scores(uuid,uuid,uuid) IS
'Rescores official valid starts in an explicitly selected archived carnival using the requested current rules; read-only. Caller must choose the immediately preceding carnival.';

DO $tests$
DECLARE v uuid; j jsonb; hist jsonb; sig text; rejected boolean; cutoff timestamptz:='2027-01-01T00:00:00Z';
BEGIN
 SELECT id INTO STRICT v FROM public.rule_versions WHERE code='2027-v1';
 hist:='[
 {"source_key":"oldest","performance_at":"2026-10-01T04:00:00Z","grade":"G2","result_status":"finished","finishing_position":1},
 {"source_key":"scratch","performance_at":"2026-12-20T04:00:00Z","grade":"G1","result_status":"scratched"},
 {"source_key":"dnf","performance_at":"2026-12-12T04:00:00Z","grade":"L","result_status":"non_finisher"},
 {"source_key":"nonstakes","performance_at":"2026-12-18T04:00:00Z","grade":"Other","result_status":"finished","finishing_position":2}
 ]'::jsonb;
 j:=public.prepare_versioned_horse_history(v,cutoff,5,hist);
 IF j->'recent_scores' IS DISTINCT FROM '[18,0]'::jsonb
 OR j->'recent_form'->2->>'fantasy_points' IS DISTINCT FROM '40'
 OR j->>'valid_starts_supplied' IS DISTINCT FROM '3'
 OR j->>'form_complete' IS DISTINCT FROM 'true' THEN
   RAISE EXCEPTION '012 ordered history, scratch, DNF or non-stakes test failed: %',j;
 END IF;
 j:=public.prepare_versioned_horse_history(v,cutoff,0,'[]');
 IF j->'recent_scores' IS DISTINCT FROM '[]'::jsonb OR j->>'form_complete' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION '012 debut test failed'; END IF;
 j:=public.prepare_versioned_horse_history(v,cutoff,5,hist-0);
 IF j->'recent_scores' IS DISTINCT FROM '[18,0]'::jsonb OR j->>'form_complete' IS DISTINCT FROM 'false' THEN RAISE EXCEPTION '012 missing third form start test failed'; END IF;
 rejected:=false;
 BEGIN PERFORM public.prepare_versioned_horse_history(v,cutoff,5,'[]');
 EXCEPTION WHEN raise_exception THEN rejected:=true; END;
 IF NOT rejected THEN RAISE EXCEPTION '012 missing BE history accepted'; END IF;
 rejected:=false;
 BEGIN PERFORM public.prepare_versioned_horse_history(v,cutoff,5,hist||jsonb_build_array(hist->0));
 EXCEPTION WHEN raise_exception THEN rejected:=true; END;
 IF NOT rejected THEN RAISE EXCEPTION '012 duplicate source accepted'; END IF;
 rejected:=false;
 BEGIN PERFORM public.prepare_versioned_horse_history(v,'2026-12-18T00:00:00Z'::timestamptz,5,hist);
 EXCEPTION WHEN raise_exception THEN rejected:=true; END;
 IF NOT rejected THEN RAISE EXCEPTION '012 future history accepted'; END IF;
 rejected:=false;
 BEGIN PERFORM public.prepare_versioned_horse_history(v,cutoff,0,'[{"source_key":"undated","grade":"G1","result_status":"finished","finishing_position":1}]');
 EXCEPTION WHEN raise_exception THEN rejected:=true; END;
 IF NOT rejected THEN RAISE EXCEPTION '012 undated history accepted'; END IF;
 FOREACH sig IN ARRAY ARRAY['public.prepare_versioned_horse_history(uuid,timestamptz,integer,jsonb)','public.get_versioned_prior_carnival_horse_scores(uuid,uuid,uuid)']
 LOOP
   IF has_function_privilege('anon',sig,'EXECUTE') OR has_function_privilege('authenticated',sig,'EXECUTE')
      OR NOT has_function_privilege('service_role',sig,'EXECUTE') THEN RAISE EXCEPTION '012 wrong grants: %',sig; END IF;
 END LOOP;
 RAISE NOTICE '012: historical seed calculation, invalid input and permissions tests passed';
END $tests$;
COMMIT;
