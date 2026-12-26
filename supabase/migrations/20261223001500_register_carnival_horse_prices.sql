-- 015 | Register a horse's underlying carnival salary and historical BE seeds.
-- Backend-only, transactional, idempotent. Existing prices are never reset.
-- No existing data changes when installing this migration.
BEGIN;

CREATE FUNCTION public.register_versioned_carnival_horse_price(
 p_carnival_id uuid,p_horse_id uuid,p_history_cutoff timestamptz,
 p_verified_career_starts integer,p_career_prize_money numeric,
 p_prize_money_source text,p_prize_money_as_of timestamptz,
 p_prior_carnival_id uuid,p_verified_no_prior_carnival boolean,
 p_verified_recent_runs jsonb
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $fn$
DECLARE
 cv public.carnivals%ROWTYPE;
 existing public.carnival_participant_prices%ROWTYPE;
 price_id uuid;
 tier_scores integer[];
 recent_scores integer[];
 seed jsonb;
 audit_inputs jsonb;
 opening integer; be numeric;
BEGIN
 -- Hold lifecycle and rules steady throughout creation (also protects against
 -- concurrent archival). No registration in completed/archived carnivals.
 SELECT * INTO STRICT cv FROM public.carnivals c WHERE c.id=p_carnival_id FOR SHARE;
 IF cv.lifecycle_status NOT IN ('draft','active') THEN
   RAISE EXCEPTION 'Only draft or active carnivals may register participant prices';
 END IF;
 IF NOT EXISTS(SELECT 1 FROM public.rule_versions v WHERE v.id=cv.rule_version_id AND v.status='published') THEN
   RAISE EXCEPTION 'Publish the carnival rule version before registering prices';
 END IF;
 IF p_horse_id IS NULL OR NOT EXISTS(SELECT 1 FROM public.horses h WHERE h.id=p_horse_id) THEN
   RAISE EXCEPTION 'Unknown horse';
 END IF;
 SELECT * INTO existing FROM public.carnival_participant_prices p
 WHERE p.carnival_id=p_carnival_id AND p.horse_id=p_horse_id;
 IF FOUND THEN
   IF existing.opening_inputs->>'rule_version_id' IS DISTINCT FROM cv.rule_version_id::text THEN
     RAISE EXCEPTION 'Existing price lacks matching rule-version provenance; review before importing';
   END IF;
   RETURN jsonb_build_object('created',false,'participant_price_id',existing.id,
     'opening_price',existing.opening_price,'current_price',existing.current_price,'break_even',existing.break_even);
 END IF;
 IF p_history_cutoff IS NULL OR NOT isfinite(p_history_cutoff)
 OR p_prize_money_as_of IS NULL OR NOT isfinite(p_prize_money_as_of)
 OR p_prize_money_as_of>p_history_cutoff OR p_prize_money_as_of>now()
 OR nullif(btrim(p_prize_money_source),'') IS NULL THEN
   RAISE EXCEPTION 'Verified prize-money source and timestamp at or before history cutoff required';
 END IF;
 IF p_verified_no_prior_carnival IS NULL
 OR (p_prior_carnival_id IS NULL AND NOT p_verified_no_prior_carnival)
 OR (p_prior_carnival_id IS NOT NULL AND p_verified_no_prior_carnival)
 OR p_prior_carnival_id=p_carnival_id THEN
   RAISE EXCEPTION 'Select a verified previous carnival or explicitly confirm none exists';
 END IF;
 IF p_prior_carnival_id IS NULL THEN tier_scores:=ARRAY[]::integer[];
 ELSE
   IF NOT EXISTS(SELECT 1 FROM public.carnivals c
     WHERE c.id=p_prior_carnival_id AND c.lifecycle_status='archived'
       AND c.ends_on < (p_history_cutoff AT TIME ZONE 'Australia/Sydney')::date) THEN
       RAISE EXCEPTION 'Prior carnival must be archived and end before the history cutoff date';
   END IF;
   tier_scores:=public.get_versioned_prior_carnival_horse_scores(cv.rule_version_id,p_prior_carnival_id,p_horse_id);
 END IF;
 IF p_verified_career_starts IS NULL OR cardinality(tier_scores)>p_verified_career_starts THEN
   RAISE EXCEPTION 'Prior carnival starts exceed verified career starts';
 END IF;
 -- Caller verifies provider history and supplies it before first RF start;
 -- reject future-dated entries even if the race cutoff itself is in future.
 seed:=public.prepare_versioned_horse_history(cv.rule_version_id,p_history_cutoff,p_verified_career_starts,p_verified_recent_runs);
 IF EXISTS(SELECT 1 FROM jsonb_array_elements(p_verified_recent_runs) x
      WHERE (x->>'performance_at')::timestamptz>now()) THEN
   RAISE EXCEPTION 'Future performances cannot seed an opening price';
 END IF;
 SELECT coalesce(array_agg(value::integer ORDER BY ord),ARRAY[]::integer[]) INTO recent_scores
 FROM jsonb_array_elements_text(seed->'recent_scores') WITH ORDINALITY s(value,ord);
 opening:=public.calculate_versioned_horse_opening_price(cv.rule_version_id,p_career_prize_money,tier_scores);
 be:=public.calculate_versioned_horse_break_even(cv.rule_version_id,opening,p_verified_career_starts,recent_scores);
 audit_inputs:=jsonb_build_object('rule_version_id',cv.rule_version_id,'history_cutoff',p_history_cutoff,
   'career_prize_money_aud',p_career_prize_money,'prize_money_source',btrim(p_prize_money_source),
   'prize_money_as_of',p_prize_money_as_of,'prior_carnival_id',p_prior_carnival_id,
   'verified_no_prior_carnival',p_verified_no_prior_carnival,'prior_carnival_scores',tier_scores,
   'verified_career_starts',p_verified_career_starts,'history_seed',seed);
 INSERT INTO public.carnival_participant_prices(carnival_id,horse_id,opening_price,current_price,break_even,opening_inputs)
 VALUES(p_carnival_id,p_horse_id,opening,opening,be,audit_inputs)
 ON CONFLICT(carnival_id,horse_id) WHERE horse_id IS NOT NULL DO NOTHING RETURNING id INTO price_id;
 IF price_id IS NULL THEN
   SELECT * INTO STRICT existing FROM public.carnival_participant_prices p
    WHERE p.carnival_id=p_carnival_id AND p.horse_id=p_horse_id;
   IF existing.opening_inputs->>'rule_version_id' IS DISTINCT FROM cv.rule_version_id::text THEN
     RAISE EXCEPTION 'Existing price lacks matching rule-version provenance';
   END IF;
   RETURN jsonb_build_object('created',false,'participant_price_id',existing.id,
     'opening_price',existing.opening_price,'current_price',existing.current_price,'break_even',existing.break_even);
 END IF;
 -- Seed exactly the newest two valid career starts. The third form start is
 -- retained in opening_inputs for projection logic, not in BE history.
 INSERT INTO public.participant_performance_history(participant_price_id,carnival_id,source_key,source_type,performance_at,fantasy_points,inputs)
 SELECT price_id,p_carnival_id,'historical_seed:'||(s.value->>'source_key'),'historical_seed',
        (s.value->>'performance_at')::timestamptz,(s.value->>'fantasy_points')::integer,s.value
 FROM jsonb_array_elements(seed->'recent_form') WITH ORDINALITY s(value,ord)
 WHERE s.ord<=2;
 RETURN jsonb_build_object('created',true,'participant_price_id',price_id,'opening_price',opening,
   'current_price',opening,'break_even',be,'form_complete',seed->'form_complete','historical_seed_count',cardinality(recent_scores));
END $fn$;

-- Once any participant salary is set, switching to a different rule version
-- would create a mixed-version ledger. Prevent this, even for draft carnivals.
CREATE FUNCTION public.guard_carnival_pricing_rule_version()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $fn$
BEGIN
 IF NEW.rule_version_id IS DISTINCT FROM OLD.rule_version_id
 AND EXISTS(SELECT 1 FROM public.carnival_participant_prices p WHERE p.carnival_id=OLD.id) THEN
   RAISE EXCEPTION 'Cannot change rule version after participant prices have been registered';
 END IF;
 RETURN NEW;
END $fn$;
CREATE TRIGGER protect_carnival_pricing_rule_version
 BEFORE UPDATE OF rule_version_id ON public.carnivals
 FOR EACH ROW EXECUTE FUNCTION public.guard_carnival_pricing_rule_version();

REVOKE ALL ON FUNCTION public.register_versioned_carnival_horse_price(uuid,uuid,timestamptz,integer,numeric,text,timestamptz,uuid,boolean,jsonb)
 FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.register_versioned_carnival_horse_price(uuid,uuid,timestamptz,integer,numeric,text,timestamptz,uuid,boolean,jsonb) TO service_role;
REVOKE ALL ON FUNCTION public.guard_carnival_pricing_rule_version() FROM PUBLIC,anon,authenticated,service_role;

DO $tests$
DECLARE sig text:='public.register_versioned_carnival_horse_price(uuid,uuid,timestamptz,integer,numeric,text,timestamptz,uuid,boolean,jsonb)';
BEGIN
 IF has_function_privilege('anon',sig,'EXECUTE') OR has_function_privilege('authenticated',sig,'EXECUTE')
 OR NOT has_function_privilege('service_role',sig,'EXECUTE') THEN RAISE EXCEPTION '015 incorrect registration grants'; END IF;
 IF NOT EXISTS(SELECT 1 FROM pg_catalog.pg_trigger WHERE tgrelid='public.carnivals'::regclass
 AND tgname='protect_carnival_pricing_rule_version' AND NOT tgisinternal AND tgenabled='O') THEN
   RAISE EXCEPTION '015 carnival rule-version protection missing';
 END IF;
 IF has_table_privilege('service_role','public.carnival_participant_prices','INSERT')
 OR has_table_privilege('authenticated','public.carnival_participant_prices','INSERT')
 OR has_table_privilege('anon','public.carnival_participant_prices','INSERT') THEN
   RAISE EXCEPTION '015 direct participant pricing writes must remain blocked';
 END IF;
 RAISE NOTICE '015: registration function, pricing rule protection and permissions passed';
END $tests$;
COMMIT;
