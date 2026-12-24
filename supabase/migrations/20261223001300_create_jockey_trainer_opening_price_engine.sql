-- 013 | Versioned jockey and trainer opening prices (2027).
-- One element per scheduled round of the immediately previous carnival,
-- using the target rule version's raw summed official eligible-race points.
-- A zero is an active round scoring no points; NULL element is a VERIFIED
-- inactive round. A NULL array means unknown history and is rejected.
-- An empty array is reserved for a verified newcomer/no prior carnival.
-- No writes to participants, salaries, histories, or archived results.
BEGIN;

CREATE FUNCTION public.calculate_versioned_jockey_trainer_opening_price(
 p_rule_version_id uuid,
 p_participant_type text,
 p_prior_round_scores integer[]
) RETURNS integer
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path = ''
AS $fn$
DECLARE
 c public.versioned_pricing_parameters%ROWTYPE;
 active_weight numeric;
 all_weight numeric;
 scheduled_rounds integer;
 active_rounds integer;
 total_points numeric;
 active_average numeric;
 all_average numeric;
 unrounded_price numeric;
BEGIN
 IF p_participant_type IS NULL OR p_participant_type NOT IN ('jockey','trainer') THEN
   RAISE EXCEPTION 'Participant type must be jockey or trainer';
 END IF;
 SELECT * INTO STRICT c FROM public.versioned_pricing_parameters v
 WHERE v.rule_version_id=p_rule_version_id AND v.participant_type=p_participant_type;
 active_weight:=(c.opening_parameters->>'active_round_weight')::numeric;
 all_weight:=(c.opening_parameters->>'all_round_weight')::numeric;
 IF active_weight IS NULL OR all_weight IS NULL
 OR active_weight::text IN ('NaN','Infinity','-Infinity')
 OR all_weight::text IN ('NaN','Infinity','-Infinity')
 OR active_weight<0 OR active_weight>1 OR all_weight<0 OR all_weight>1
 OR active_weight+all_weight<>1 THEN
   RAISE EXCEPTION 'Invalid opening-price weights';
 END IF;
 IF p_prior_round_scores IS NULL OR coalesce(array_ndims(p_prior_round_scores),1)<>1
 OR EXISTS (SELECT 1 FROM unnest(p_prior_round_scores) AS s(points) WHERE s.points<0) THEN
   RAISE EXCEPTION 'Verified one-dimensional round history required; use NULL elements only for verified inactive rounds';
 END IF;
 scheduled_rounds:=cardinality(p_prior_round_scores);
 SELECT count(s.points)::integer,coalesce(sum(s.points::numeric),0)
 INTO active_rounds,total_points
 FROM unnest(p_prior_round_scores) AS s(points);
 -- No participation or confirmed newcomer: use the configured floor.
 -- Unknown/incomplete inputs must be reviewed rather than filled with zeros.
 IF active_rounds=0 THEN RETURN c.minimum_price; END IF;
 active_average:=total_points/active_rounds;
 all_average:=total_points/scheduled_rounds;
 unrounded_price:=c.value_per_point*(active_weight*active_average+all_weight*all_average);
 RETURN greatest(c.minimum_price::numeric,round(unrounded_price/c.rounding_increment)*c.rounding_increment)::integer;
END $fn$;

REVOKE ALL ON FUNCTION public.calculate_versioned_jockey_trainer_opening_price(uuid,text,integer[]) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.calculate_versioned_jockey_trainer_opening_price(uuid,text,integer[]) TO service_role;

COMMENT ON FUNCTION public.calculate_versioned_jockey_trainer_opening_price(uuid,text,integer[]) IS
'Opening price with versioned active and all-round weights. NULL elements are verified absences, zero is active. Empty history is a confirmed newcomer and uses floor. Read-only; caller must supply complete prior-carnival data rescored under target rules.';

DO $tests$
DECLARE
 v uuid; t record; kind text; actual integer; rejected boolean;
BEGIN
 SELECT id INTO STRICT v FROM public.rule_versions WHERE code='2027-v1';
 FOREACH kind IN ARRAY ARRAY['jockey','trainer']
 LOOP
   FOR t IN SELECT * FROM (VALUES
     ('all active',ARRAY[20,40],450000),
     ('active and inactive',ARRAY[40,NULL,20,NULL],405000),
     ('zero active round',ARRAY[40,0,NULL],280000),
     ('active score zero',ARRAY[0,0],50000),
     ('all inactive',ARRAY[NULL::integer,NULL],50000),
     ('confirmed newcomer',ARRAY[]::integer[],50000),
     ('minimum floor',ARRAY[1],50000),
     ('rounding',ARRAY[10,11,11],160000),
     ('Waller example',ARRAY[74,74,74,74,74,74,74,74,74,74,74,74,74,70],1106000),
     ('no salary ceiling',ARRAY[200,200],3000000)
   ) x(label,scores,expected)
   LOOP
     actual:=public.calculate_versioned_jockey_trainer_opening_price(v,kind,t.scores);
     IF actual IS DISTINCT FROM t.expected THEN
       RAISE EXCEPTION '013 % % expected %, got %',kind,t.label,t.expected,actual;
     END IF;
   END LOOP;
 END LOOP;

 rejected:=false;
 BEGIN PERFORM public.calculate_versioned_jockey_trainer_opening_price(v,'horse',ARRAY[10]);
 EXCEPTION WHEN raise_exception THEN rejected:=true; END;
 IF NOT rejected THEN RAISE EXCEPTION '013 wrong participant type accepted'; END IF;

 rejected:=false;
 BEGIN PERFORM public.calculate_versioned_jockey_trainer_opening_price(v,'jockey',NULL);
 EXCEPTION WHEN raise_exception THEN rejected:=true; END;
 IF NOT rejected THEN RAISE EXCEPTION '013 unknown history accepted'; END IF;

 rejected:=false;
 BEGIN PERFORM public.calculate_versioned_jockey_trainer_opening_price(v,'trainer',ARRAY[10,-1]);
 EXCEPTION WHEN raise_exception THEN rejected:=true; END;
 IF NOT rejected THEN RAISE EXCEPTION '013 negative score accepted'; END IF;

 rejected:=false;
 BEGIN PERFORM public.calculate_versioned_jockey_trainer_opening_price(v,'trainer',ARRAY[[10,20],[30,40]]);
 EXCEPTION WHEN raise_exception THEN rejected:=true; END;
 IF NOT rejected THEN RAISE EXCEPTION '013 multidimensional history accepted'; END IF;

 IF has_function_privilege('anon','public.calculate_versioned_jockey_trainer_opening_price(uuid,text,integer[])','EXECUTE')
 OR has_function_privilege('authenticated','public.calculate_versioned_jockey_trainer_opening_price(uuid,text,integer[])','EXECUTE')
 OR NOT has_function_privilege('service_role','public.calculate_versioned_jockey_trainer_opening_price(uuid,text,integer[])','EXECUTE') THEN
   RAISE EXCEPTION '013 incorrect function grants';
 END IF;
 RAISE NOTICE '013: 20 opening-price calculation tests, 4 input tests and permission checks passed';
END $tests$;
COMMIT;
