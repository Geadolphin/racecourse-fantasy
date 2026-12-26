-- 016 | Register jockey/trainer carnival prices and verified active-round seeds.
-- Verified prior round totals MUST be rescored under the target rule version.
-- Input object keys = prior carnival round UUIDs; values = integer points
-- (including active zero) or JSON null (verified inactivity).
-- No automatic imports or changes to existing data on install.
BEGIN;

CREATE FUNCTION public.register_versioned_carnival_jockey_trainer_price(
 p_carnival_id uuid,p_participant_type text,p_participant_id uuid,
 p_history_cutoff timestamptz,p_prior_carnival_id uuid,
 p_verified_no_prior_carnival boolean,p_verified_round_scores jsonb,
 p_history_source text,p_history_verified_at timestamptz
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $fn$
DECLARE
 cv public.carnivals%ROWTYPE;
 existing public.carnival_participant_prices%ROWTYPE;
 price_id uuid;
 round_scores integer[];
 recent_scores integer[];
 seed jsonb;
 audit_inputs jsonb;
 opening integer;
 be numeric;
 n integer;
BEGIN
 SELECT * INTO STRICT cv FROM public.carnivals c WHERE c.id=p_carnival_id FOR SHARE;
 IF cv.lifecycle_status NOT IN ('draft','active') THEN
   RAISE EXCEPTION 'Only draft or active carnivals may register participant prices';
 END IF;
 IF NOT EXISTS(SELECT 1 FROM public.rule_versions v WHERE v.id=cv.rule_version_id AND v.status='published') THEN
   RAISE EXCEPTION 'Publish the carnival rule version before registering prices';
 END IF;
 IF p_participant_type IS NULL OR p_participant_type NOT IN ('jockey','trainer') OR p_participant_id IS NULL
 OR (p_participant_type='jockey' AND NOT EXISTS(SELECT 1 FROM public.jockeys j WHERE j.id=p_participant_id))
 OR (p_participant_type='trainer' AND NOT EXISTS(SELECT 1 FROM public.trainers t WHERE t.id=p_participant_id)) THEN
   RAISE EXCEPTION 'Unknown jockey or trainer';
 END IF;
 SELECT * INTO existing FROM public.carnival_participant_prices p
 WHERE p.carnival_id=p_carnival_id AND
 ((p_participant_type='jockey' AND p.jockey_id=p_participant_id) OR
  (p_participant_type='trainer' AND p.trainer_id=p_participant_id));
 IF FOUND THEN
   IF existing.opening_inputs->>'rule_version_id' IS DISTINCT FROM cv.rule_version_id::text THEN
     RAISE EXCEPTION 'Existing price lacks matching rule-version provenance';
   END IF;
   RETURN jsonb_build_object('created',false,'participant_price_id',existing.id,
     'opening_price',existing.opening_price,'current_price',existing.current_price,'break_even',existing.break_even);
 END IF;

 IF p_history_cutoff IS NULL OR NOT isfinite(p_history_cutoff)
 OR p_history_verified_at IS NULL OR NOT isfinite(p_history_verified_at)
 OR p_history_verified_at>now() OR p_history_verified_at>p_history_cutoff
 OR nullif(btrim(p_history_source),'') IS NULL THEN
   RAISE EXCEPTION 'Verified history source and verification date at or before cutoff required';
 END IF;
 IF p_verified_no_prior_carnival IS NULL
 OR (p_prior_carnival_id IS NULL AND NOT p_verified_no_prior_carnival)
 OR (p_prior_carnival_id IS NOT NULL AND p_verified_no_prior_carnival)
 OR p_prior_carnival_id=p_carnival_id THEN
   RAISE EXCEPTION 'Select a verified previous carnival or explicitly confirm none exists';
 END IF;
 IF p_verified_round_scores IS NULL OR jsonb_typeof(p_verified_round_scores)<>'object' THEN
   RAISE EXCEPTION 'Verified round score object required';
 END IF;
 IF EXISTS(SELECT 1 FROM jsonb_each(p_verified_round_scores) s(key,value)
 WHERE jsonb_typeof(s.value)<>'null' AND
 (jsonb_typeof(s.value)<>'number' OR s.value::text !~ '^[0-9]+$')) THEN
   RAISE EXCEPTION 'Each round score must be a nonnegative integer or null for verified inactivity';
 END IF;
 IF p_prior_carnival_id IS NULL THEN
   IF p_verified_round_scores<>'{}'::jsonb THEN RAISE EXCEPTION 'No prior carnival requires empty round scores'; END IF;
   round_scores:=ARRAY[]::integer[];
   seed:='[]'::jsonb;
 ELSE
   IF NOT EXISTS(SELECT 1 FROM public.carnivals c WHERE c.id=p_prior_carnival_id
      AND c.lifecycle_status='archived'
      AND c.ends_on < (p_history_cutoff AT TIME ZONE 'Australia/Sydney')::date
      AND c.ends_on <= (p_history_verified_at AT TIME ZONE 'Australia/Sydney')::date) THEN
      RAISE EXCEPTION 'Prior carnival must be archived and end before cutoff and verification';
   END IF;
   SELECT count(*) INTO n FROM public.carnival_rounds r WHERE r.carnival_id=p_prior_carnival_id;
   IF n=0 OR n<>(SELECT count(*) FROM jsonb_object_keys(p_verified_round_scores))
   OR EXISTS(SELECT 1 FROM public.carnival_rounds r WHERE r.carnival_id=p_prior_carnival_id
     AND (r.status<>'completed' OR r.round_date IS NULL OR NOT isfinite(r.round_date)
          OR r.round_date >= (p_history_cutoff AT TIME ZONE 'Australia/Sydney')::date
          OR r.round_date > (p_history_verified_at AT TIME ZONE 'Australia/Sydney')::date
          OR NOT (p_verified_round_scores ? r.id::text))) THEN
     RAISE EXCEPTION 'Verified history must cover every completed prior carnival round exactly once';
   END IF;
   SELECT array_agg((p_verified_round_scores->>r.id::text)::integer ORDER BY r.round_date DESC,r.round_number DESC,r.id)
     INTO round_scores FROM public.carnival_rounds r WHERE r.carnival_id=p_prior_carnival_id;
   SELECT coalesce(jsonb_agg(jsonb_build_object('round_id',s.id,'round_date',s.round_date,
       'fantasy_points',s.points) ORDER BY s.round_date DESC,s.round_number DESC,s.id),'[]'::jsonb) INTO seed
   FROM (SELECT r.id,r.round_date,r.round_number,(p_verified_round_scores->>r.id::text)::integer AS points
     FROM public.carnival_rounds r WHERE r.carnival_id=p_prior_carnival_id
       AND p_verified_round_scores->>r.id::text IS NOT NULL
     ORDER BY r.round_date DESC,r.round_number DESC,r.id LIMIT 2) s;
 END IF;
 SELECT coalesce(array_agg((s.value->>'fantasy_points')::integer ORDER BY s.ord),ARRAY[]::integer[])
 INTO recent_scores FROM jsonb_array_elements(seed) WITH ORDINALITY s(value,ord);
 opening:=public.calculate_versioned_jockey_trainer_opening_price(cv.rule_version_id,p_participant_type,round_scores);
 be:=public.calculate_versioned_jockey_trainer_break_even(cv.rule_version_id,p_participant_type,opening,recent_scores);
 audit_inputs:=jsonb_build_object('rule_version_id',cv.rule_version_id,'history_cutoff',p_history_cutoff,
   'prior_carnival_id',p_prior_carnival_id,'verified_no_prior_carnival',p_verified_no_prior_carnival,
   'round_scores',p_verified_round_scores,'history_source',btrim(p_history_source),
   'history_verified_at',p_history_verified_at,'recent_active_rounds',seed);

 INSERT INTO public.carnival_participant_prices(carnival_id,jockey_id,trainer_id,opening_price,current_price,break_even,opening_inputs)
 VALUES(p_carnival_id,CASE WHEN p_participant_type='jockey' THEN p_participant_id END,
   CASE WHEN p_participant_type='trainer' THEN p_participant_id END,opening,opening,be,audit_inputs)
 ON CONFLICT DO NOTHING RETURNING id INTO price_id;
 IF price_id IS NULL THEN
   SELECT * INTO STRICT existing FROM public.carnival_participant_prices p
   WHERE p.carnival_id=p_carnival_id AND
    ((p_participant_type='jockey' AND p.jockey_id=p_participant_id) OR
     (p_participant_type='trainer' AND p.trainer_id=p_participant_id));
   IF existing.opening_inputs->>'rule_version_id' IS DISTINCT FROM cv.rule_version_id::text THEN
     RAISE EXCEPTION 'Existing price lacks matching rule-version provenance';
   END IF;
   RETURN jsonb_build_object('created',false,'participant_price_id',existing.id,
     'opening_price',existing.opening_price,'current_price',existing.current_price,'break_even',existing.break_even);
 END IF;
 -- Prior-round dates are date-only historical markers, not exact race times.
 INSERT INTO public.participant_performance_history(participant_price_id,carnival_id,source_key,source_type,performance_at,fantasy_points,inputs)
 SELECT price_id,p_carnival_id,'historical_seed:'||(s.value->>'round_id'),'historical_seed',
    (s.value->>'round_date')::date::timestamp AT TIME ZONE 'Australia/Sydney',
    (s.value->>'fantasy_points')::integer,
    s.value||jsonb_build_object('prior_carnival_id',p_prior_carnival_id,'date_only',true,'rule_version_id',cv.rule_version_id)
 FROM jsonb_array_elements(seed) s(value);
 RETURN jsonb_build_object('created',true,'participant_price_id',price_id,'opening_price',opening,
   'current_price',opening,'break_even',be,'historical_seed_count',cardinality(recent_scores));
END $fn$;

REVOKE ALL ON FUNCTION public.register_versioned_carnival_jockey_trainer_price(uuid,text,uuid,timestamptz,uuid,boolean,jsonb,text,timestamptz)
 FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.register_versioned_carnival_jockey_trainer_price(uuid,text,uuid,timestamptz,uuid,boolean,jsonb,text,timestamptz)
 TO service_role;

DO $tests$
DECLARE sig text:='public.register_versioned_carnival_jockey_trainer_price(uuid,text,uuid,timestamptz,uuid,boolean,jsonb,text,timestamptz)';
BEGIN
 IF has_function_privilege('anon',sig,'EXECUTE') OR has_function_privilege('authenticated',sig,'EXECUTE')
 OR NOT has_function_privilege('service_role',sig,'EXECUTE') THEN RAISE EXCEPTION '016 incorrect registration grants'; END IF;
 IF NOT EXISTS(SELECT 1 FROM pg_catalog.pg_trigger WHERE tgrelid='public.carnivals'::regclass
 AND tgname='protect_carnival_pricing_rule_version' AND NOT tgisinternal AND tgenabled='O') THEN
   RAISE EXCEPTION '016 requires migration 015 carnival rule-version protection'; END IF;
 IF has_table_privilege('service_role','public.carnival_participant_prices','INSERT')
 OR has_table_privilege('authenticated','public.carnival_participant_prices','INSERT')
 OR has_table_privilege('anon','public.carnival_participant_prices','INSERT')
 OR has_table_privilege('service_role','public.participant_performance_history','INSERT') THEN
   RAISE EXCEPTION '016 direct pricing and history inserts must remain blocked'; END IF;
 RAISE NOTICE '016: registration, rule protection and permissions passed';
END $tests$;
COMMIT;
