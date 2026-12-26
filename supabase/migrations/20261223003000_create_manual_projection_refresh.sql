-- 030 | Explicit server-side refresh of future race projections.
-- Records complete inputs and precise outputs; publishes only integer display
-- values to existing race_entries columns. No cron, automatic recalculation,
-- or changes to any existing data when this migration is installed.
BEGIN;

CREATE TABLE public.race_projection_refreshes (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 race_id uuid NOT NULL REFERENCES public.races(id) ON DELETE RESTRICT,
 rule_version_id uuid NOT NULL REFERENCES public.rule_versions(id) ON DELETE RESTRICT,
 calculated_at timestamptz NOT NULL,
 algorithm_version text NOT NULL,
 request_reason text NOT NULL CHECK(length(btrim(request_reason)) BETWEEN 1 AND 1000),
 race_inputs jsonb NOT NULL CHECK(jsonb_typeof(race_inputs)='array'),
 projection_result jsonb NOT NULL CHECK(jsonb_typeof(projection_result)='object')
);
CREATE INDEX race_projection_refreshes_latest_idx
 ON public.race_projection_refreshes(race_id,calculated_at DESC,id DESC);
ALTER TABLE public.race_projection_refreshes ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.race_projection_refreshes FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT ON TABLE public.race_projection_refreshes TO service_role;

CREATE FUNCTION public.refresh_versioned_race_projections(p_race_id uuid,p_reason text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE
 v_grade text; v_race_status text; v_round_status text; v_lifecycle text;
 v_rule uuid; v_rule_status text; v_code text; v_start timestamptz;
 v_inputs jsonb; v_result jsonb; v_at timestamptz; v_id uuid; v_seed text;
 v_rows integer;
BEGIN
 IF nullif(btrim(p_reason),'') IS NULL OR length(p_reason)>1000 THEN
   RAISE EXCEPTION 'A refresh reason is required (maximum 1000 characters)';
 END IF;
 -- Race lock serializes refreshes and prevents concurrent entry insertion
 -- via the race foreign key. NOWAIT avoids lock-order deadlocks with imports.
 SELECT r.grade,r.status,cr.status,c.lifecycle_status,c.rule_version_id,v.status,v.code,r.scheduled_start
 INTO STRICT v_grade,v_race_status,v_round_status,v_lifecycle,v_rule,v_rule_status,v_code,v_start
 FROM public.races r
 JOIN public.carnival_rounds cr ON cr.id=r.carnival_round_id
 JOIN public.carnivals c ON c.id=cr.carnival_id
 JOIN public.rule_versions v ON v.id=c.rule_version_id
 WHERE r.id=p_race_id
 FOR UPDATE OF r NOWAIT FOR SHARE OF cr,c,v NOWAIT;
 IF v_lifecycle NOT IN ('draft','active')
 OR v_round_status NOT IN ('draft','open','locked')
 OR v_race_status<>'scheduled' OR v_start<=clock_timestamp()
 OR v_code='2026-legacy' OR (v_lifecycle='active' AND v_rule_status<>'published') THEN
   RAISE EXCEPTION 'New-version projections may only be refreshed for an upcoming scheduled race in a draft or active carnival';
 END IF;
 PERFORM 1 FROM public.race_entries e WHERE e.race_id=p_race_id ORDER BY e.id FOR UPDATE NOWAIT;
 v_at:=clock_timestamp();
 -- Snapshot the latest matching-version input, never silently reuse a
 -- previous rule version. NULL indicates unavailable input (neutral fallback).
 -- Retain existing explicit admin form override, including its provenance.
 SELECT coalesce(jsonb_agg(jsonb_build_object(
    'race_entry_id',e.id,'entry_status',e.entry_status,'is_emergency',e.is_emergency,
    'decimal_odds',e.starting_odds,'form_rating',coalesce(e.form_rating_override,i.form_rating),
    'form_rating_override',e.form_rating_override,'form_start_count',i.form_start_count,
    'handicap_rating',i.handicap_rating,'input_snapshot_id',i.id,
    'input_observed_at',i.observed_at,'input_source',i.source
 ) ORDER BY e.id),'[]'::jsonb)
 INTO v_inputs
 FROM public.race_entries e
 LEFT JOIN LATERAL (
    SELECT s.* FROM public.race_entry_projection_inputs s
    WHERE s.race_entry_id=e.id AND s.observed_at<=v_at
    ORDER BY s.observed_at DESC,s.recorded_at DESC,s.id DESC LIMIT 1
 ) i ON i.rule_version_id=v_rule
 WHERE e.race_id=p_race_id;

 -- A fixed seed per race allows repeatable comparisons after input changes.
 v_seed:=p_race_id::text||'|'||v_rule::text;
 v_result:=public.calculate_versioned_race_projection(v_rule,v_grade,v_inputs,v_seed);
 IF clock_timestamp()>=v_start THEN
   RAISE EXCEPTION 'Race start was reached during calculation; no projections published';
 END IF;

 INSERT INTO public.race_projection_refreshes(race_id,rule_version_id,calculated_at,algorithm_version,request_reason,race_inputs,projection_result)
 VALUES(p_race_id,v_rule,v_at,v_result->>'algorithm_version',btrim(p_reason),v_inputs,v_result)
 RETURNING id INTO v_id;

 UPDATE public.race_entries e
 SET projected_points=(p.runner->>'display_points')::integer,
     projection_calculated_at=v_at,updated_at=v_at
 FROM jsonb_array_elements(v_result->'runners') p(runner)
 WHERE e.id=(p.runner->>'race_entry_id')::uuid AND e.race_id=p_race_id;
 GET DIAGNOSTICS v_rows=ROW_COUNT;
 IF v_rows<>(v_result->>'eligible_count')::integer THEN
   RAISE EXCEPTION 'Projection update count mismatch; all changes rolled back';
 END IF;
 -- Clear obsolete projections for ineligible runners only after a successful
 -- full calculation; incomplete odds never cause a partial update.
 UPDATE public.race_entries e SET projected_points=NULL,projection_calculated_at=NULL,updated_at=v_at
 WHERE e.race_id=p_race_id AND (e.entry_status<>'runner' OR e.is_emergency)
 AND (e.projected_points IS NOT NULL OR e.projection_calculated_at IS NOT NULL);
 RETURN v_result||jsonb_build_object('refresh_id',v_id,'race_id',p_race_id,'calculated_at',v_at);
END $fn$;
REVOKE ALL ON FUNCTION public.refresh_versioned_race_projections(uuid,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.refresh_versioned_race_projections(uuid,text) TO service_role;
COMMIT;
