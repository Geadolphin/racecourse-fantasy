-- 028 | Versioned pre-race handicap and form inputs, with append-only provenance.
-- Existing race entries, results and 2026 projection functions are unchanged.
BEGIN;
CREATE TABLE public.race_entry_projection_inputs (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 race_entry_id uuid NOT NULL REFERENCES public.race_entries(id) ON DELETE RESTRICT,
 rule_version_id uuid NOT NULL REFERENCES public.rule_versions(id) ON DELETE RESTRICT,
 observed_at timestamptz NOT NULL,
 recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 source text NOT NULL CHECK(length(btrim(source)) BETWEEN 1 AND 1000),
 handicap_rating numeric CHECK(handicap_rating>0 AND handicap_rating<=200),
 form_rating numeric CHECK(form_rating BETWEEN -1000 AND 1000),
 form_start_count integer CHECK(form_start_count BETWEEN 0 AND 3),
 history_inputs jsonb,
 CHECK((form_start_count IS NULL)=(history_inputs IS NULL))
);
CREATE INDEX race_entry_projection_inputs_latest_idx
 ON public.race_entry_projection_inputs(race_entry_id,observed_at DESC,recorded_at DESC,id DESC);
ALTER TABLE public.race_entry_projection_inputs ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.race_entry_projection_inputs FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT ON public.race_entry_projection_inputs TO service_role;

CREATE FUNCTION public.record_versioned_projection_inputs(
 p_race_entry_id uuid,p_observed_at timestamptz,p_source text,
 p_handicap_rating numeric,p_verified_career_starts integer,p_runs jsonb
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE v_rule uuid; v_cutoff timestamptz; v_status text; v_round_status text;
 v_lifecycle text; v_history jsonb; v_count integer; v_rating numeric;
 v_missing integer; v_id uuid; v_previous timestamptz;
BEGIN
 -- Lock entry and hold its schedule and lifecycle steady until recording.
 SELECT c.rule_version_id,r.scheduled_start,r.status,cr.status,c.lifecycle_status
 INTO STRICT v_rule,v_cutoff,v_status,v_round_status,v_lifecycle
 FROM public.race_entries e JOIN public.races r ON r.id=e.race_id
 JOIN public.carnival_rounds cr ON cr.id=r.carnival_round_id
 JOIN public.carnivals c ON c.id=cr.carnival_id
 WHERE e.id=p_race_entry_id FOR UPDATE OF e FOR SHARE OF r,cr,c;
 IF v_lifecycle NOT IN ('draft','active') OR v_round_status NOT IN ('draft','open','locked')
 OR v_status<>'scheduled' OR v_cutoff<=clock_timestamp() THEN
   RAISE EXCEPTION 'Only upcoming scheduled races in draft or active carnivals may receive projection inputs';
 END IF;
 IF p_observed_at IS NULL OR NOT isfinite(p_observed_at)
 OR p_observed_at>clock_timestamp() OR p_observed_at>=v_cutoff
 OR nullif(btrim(p_source),'') IS NULL OR length(p_source)>1000
 OR (p_handicap_rating IS NOT NULL AND NOT(p_handicap_rating>0 AND p_handicap_rating<=200))
 OR ((p_verified_career_starts IS NULL)<>(p_runs IS NULL)) THEN
   RAISE EXCEPTION 'Invalid source, observation time, handicap rating or history inputs';
 END IF;
 SELECT max(observed_at) INTO v_previous FROM public.race_entry_projection_inputs WHERE race_entry_id=p_race_entry_id;
 IF p_observed_at<v_previous THEN RAISE EXCEPTION 'Observation precedes latest recorded inputs'; END IF;
 -- NULL history is explicitly unknown; verified zero starts is a debutant.
 IF p_runs IS NOT NULL THEN
   v_history:=public.prepare_versioned_horse_history(v_rule,p_observed_at,p_verified_career_starts,p_runs);
   IF NOT (v_history->>'form_complete')::boolean THEN
     RAISE EXCEPTION 'Provide the last three eligible starts, or all starts if fewer';
   END IF;
   v_count:=jsonb_array_length(v_history->'recent_form');
   -- Scratches have already been excluded. Non-finishers use the final
   -- 20th-position form band; this is a form estimate, not fantasy scoring.
   SELECT sum(f.form_rating*w.weight)/nullif(sum(w.weight),0),
     count(*) FILTER(WHERE f.form_rating IS NULL)
   INTO v_rating,v_missing
   FROM jsonb_array_elements(v_history->'recent_form') WITH ORDINALITY q(run,ord)
   JOIN (VALUES(1,0.50::numeric),(2,0.30::numeric),(3,0.20::numeric)) w(ord,weight) ON w.ord=q.ord
   LEFT JOIN public.versioned_projection_form_rules f
     ON f.rule_version_id=v_rule
    AND f.race_grade=CASE WHEN q.run->>'grade'='L' THEN 'Listed' ELSE q.run->>'grade' END
    AND f.finish_position=CASE WHEN q.run->>'result_status'='non_finisher' THEN 20
                              ELSE least((q.run->>'finishing_position')::integer,20) END;
   IF v_missing>0 THEN RAISE EXCEPTION 'Missing versioned form-rating band'; END IF;
 END IF;
 INSERT INTO public.race_entry_projection_inputs(race_entry_id,rule_version_id,observed_at,source,handicap_rating,form_rating,form_start_count,history_inputs)
 VALUES(p_race_entry_id,v_rule,p_observed_at,btrim(p_source),p_handicap_rating,v_rating,v_count,v_history)
 RETURNING id INTO v_id;
 RETURN jsonb_build_object('input_id',v_id,'race_entry_id',p_race_entry_id,'rule_version_id',v_rule,
 'form_rating',v_rating,'form_start_count',v_count,'handicap_rating',p_handicap_rating);
END $fn$;
REVOKE ALL ON FUNCTION public.record_versioned_projection_inputs(uuid,timestamptz,text,numeric,integer,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.record_versioned_projection_inputs(uuid,timestamptz,text,numeric,integer,jsonb) TO service_role;
COMMIT;
