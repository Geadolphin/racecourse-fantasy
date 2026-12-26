-- 023 | Stable rolling salary cap calculation for the full owned roster.
-- Active and bench owned participants contribute 100% of their net movement.
-- No team/squad data changes. The caller must provide an immutable locked
-- ownership snapshot and verified price ledger movement for every member.
BEGIN;
CREATE FUNCTION public.calculate_versioned_stable_salary_cap(
 p_rule_version_id uuid,p_salary_cap integer,p_owned_participants jsonb
) RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=''
AS $fn$
DECLARE
 settings jsonb;
 horse_count integer;
 jockey_count integer;
 trainer_count integer;
 total_count integer;
 prices integer[];
 deltas integer[];
 result jsonb;
BEGIN
 SELECT s.settings INTO STRICT settings FROM public.versioned_competition_settings s
 WHERE s.rule_version_id=p_rule_version_id AND s.game_mode='stable';
 horse_count:=(settings->>'horse_starters')::integer+(settings->>'horse_bench')::integer;
 jockey_count:=(settings->>'jockey_starters')::integer+(settings->>'jockey_bench')::integer;
 trainer_count:=(settings->>'trainer_starters')::integer+(settings->>'trainer_bench')::integer;
 IF horse_count IS NULL OR jockey_count IS NULL OR trainer_count IS NULL
 OR horse_count<=0 OR jockey_count<=0 OR trainer_count<=0 THEN
   RAISE EXCEPTION 'Invalid Stable roster configuration';
 END IF;
 total_count:=horse_count+jockey_count+trainer_count;
 IF jsonb_typeof(p_owned_participants) IS DISTINCT FROM 'array'
 OR jsonb_array_length(p_owned_participants)<>total_count THEN RAISE EXCEPTION 'Complete Stable ownership snapshot required'; END IF;
 IF EXISTS(SELECT 1 FROM jsonb_array_elements(p_owned_participants) x(v)
 WHERE jsonb_typeof(x.v) IS DISTINCT FROM 'object'
 OR coalesce(x.v->>'participant_type','') NOT IN ('horse','jockey','trainer')
 OR coalesce(x.v->>'participant_price_id','') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
 OR jsonb_typeof(x.v->'owned_price') IS DISTINCT FROM 'number' OR coalesce(x.v->>'owned_price','') !~ '^[1-9][0-9]*$'
 OR jsonb_typeof(x.v->'round_price_change') IS DISTINCT FROM 'number' OR coalesce(x.v->>'round_price_change','') !~ '^-?[0-9]+$') THEN
   RAISE EXCEPTION 'Each owned member requires a verified price identity, type, positive price and signed movement';
 END IF;
 IF (SELECT count(DISTINCT (x.v->>'participant_price_id')::uuid) FROM jsonb_array_elements(p_owned_participants) x(v))<>total_count
 OR (SELECT count(*) FROM jsonb_array_elements(p_owned_participants) x(v) WHERE x.v->>'participant_type'='horse')<>horse_count
 OR (SELECT count(*) FROM jsonb_array_elements(p_owned_participants) x(v) WHERE x.v->>'participant_type'='jockey')<>jockey_count
 OR (SELECT count(*) FROM jsonb_array_elements(p_owned_participants) x(v) WHERE x.v->>'participant_type'='trainer')<>trainer_count THEN
   RAISE EXCEPTION 'Stable roster has duplicated participants or incorrect category counts';
 END IF;
 SELECT array_agg((x.v->>'owned_price')::integer ORDER BY x.ord),
        array_agg((x.v->>'round_price_change')::integer ORDER BY x.ord)
 INTO prices,deltas FROM jsonb_array_elements(p_owned_participants) WITH ORDINALITY x(v,ord);
 result:=public.calculate_versioned_salary_cap_movement(p_salary_cap,prices,deltas);
 RETURN result||jsonb_build_object('horse_count',horse_count,'jockey_count',jockey_count,'trainer_count',trainer_count);
END $fn$;
REVOKE ALL ON FUNCTION public.calculate_versioned_stable_salary_cap(uuid,integer,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.calculate_versioned_stable_salary_cap(uuid,integer,jsonb) TO service_role;
DO $tests$
DECLARE v uuid; roster jsonb; x jsonb; rejected boolean; sig text:='public.calculate_versioned_stable_salary_cap(uuid,integer,jsonb)';
BEGIN
 SELECT id INTO STRICT v FROM public.rule_versions WHERE code='2027-v1';
 IF public.get_versioned_starting_salary_cap(v,'stable')<>3000000 THEN RAISE EXCEPTION '023 Stable starting cap mismatch'; END IF;
 SELECT jsonb_agg(jsonb_build_object('participant_price_id',gen_random_uuid(),'participant_type',
   CASE WHEN n<=8 THEN 'horse' WHEN n<=12 THEN 'jockey' ELSE 'trainer' END,
   'owned_price',180000,'round_price_change',CASE n WHEN 1 THEN 30000 WHEN 9 THEN -12000 WHEN 15 THEN 20000 ELSE 0 END)
   ORDER BY n) INTO roster FROM generate_series(1,15) n;
 x:=public.calculate_versioned_stable_salary_cap(v,3000000,roster);
 IF (x->>'salary_cap_after')::integer<>3038000 OR (x->>'salary_used')::integer<>2700000
 OR (x->>'unspent_before')::integer<>300000 OR (x->>'participant_count')::integer<>15 THEN
   RAISE EXCEPTION '023 full owned roster movement test failed: %',x;
 END IF;
 rejected:=false;
 BEGIN PERFORM public.calculate_versioned_stable_salary_cap(v,3000000,roster-14);
 EXCEPTION WHEN raise_exception THEN rejected:=true; END;
 IF NOT rejected THEN RAISE EXCEPTION '023 incomplete roster accepted'; END IF;
 rejected:=false;
 BEGIN PERFORM public.calculate_versioned_stable_salary_cap(v,3000000,jsonb_set(roster,'{1,participant_price_id}',roster->0->'participant_price_id'));
 EXCEPTION WHEN raise_exception THEN rejected:=true; END;
 IF NOT rejected THEN RAISE EXCEPTION '023 duplicate ownership accepted'; END IF;
 rejected:=false;
 BEGIN PERFORM public.calculate_versioned_stable_salary_cap(v,3000000,jsonb_set(roster,'{0,participant_type}','"trainer"'));
 EXCEPTION WHEN raise_exception THEN rejected:=true; END;
 IF NOT rejected THEN RAISE EXCEPTION '023 invalid composition accepted'; END IF;
 rejected:=false;
 BEGIN PERFORM public.calculate_versioned_stable_salary_cap(v,2500000,roster);
 EXCEPTION WHEN raise_exception THEN rejected:=true; END;
 IF NOT rejected THEN RAISE EXCEPTION '023 over-budget Stable roster accepted'; END IF;
 IF has_function_privilege('anon',sig,'EXECUTE') OR has_function_privilege('authenticated',sig,'EXECUTE')
 OR NOT has_function_privilege('service_role',sig,'EXECUTE') THEN RAISE EXCEPTION '023 wrong grants'; END IF;
 RAISE NOTICE '023: Stable full-roster salary cap calculations and permissions passed';
END $tests$;
COMMIT;
