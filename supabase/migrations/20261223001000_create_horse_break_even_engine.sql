-- 010 | Horse break-even. All prices are unscaled underlying salaries.
-- History: newest first, raw fantasy scores from valid starts only.
-- Prior career starts is a verified count, not the number of RF appearances.
-- This migration creates calculation functions only.
BEGIN;
CREATE FUNCTION public.calculate_versioned_horse_break_even(
    p_rule_version_id uuid, p_current_price integer,
    p_prior_career_starts integer, p_recent_scores integer[]
) RETURNS numeric
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path = ''
AS $fn$
DECLARE
    c public.versioned_pricing_parameters%ROWTYPE;
    n integer;
    premium numeric;
    total numeric;
BEGIN
    SELECT * INTO STRICT c FROM public.versioned_pricing_parameters v
    WHERE v.rule_version_id=p_rule_version_id AND v.participant_type='horse';
    IF c.rolling_window<>3 OR c.adjustment_rate IS NULL OR c.adjustment_rate<=0
       OR c.adjustment_rate::text IN ('NaN','Infinity','-Infinity') THEN
       RAISE EXCEPTION 'Unsupported horse pricing configuration';
    END IF;
    IF p_current_price IS NULL OR p_current_price<c.minimum_price
       OR p_prior_career_starts IS NULL OR p_prior_career_starts<0 THEN
       RAISE EXCEPTION 'Valid underlying price and verified prior career starts required';
    END IF;
    n := least(p_prior_career_starts,c.rolling_window-1);
    IF p_recent_scores IS NULL
       OR coalesce(array_ndims(p_recent_scores),1)<>1
       OR cardinality(p_recent_scores)<>n
       OR EXISTS (SELECT 1 FROM unnest(p_recent_scores) AS s(x) WHERE x IS NULL OR x<0) THEN
       RAISE EXCEPTION 'Expected % verified previous start scores', n;
    END IF;
    premium := CASE n WHEN 0 THEN (c.opening_parameters->>'debut_premium')::numeric
                      WHEN 1 THEN (c.opening_parameters->>'second_start_premium')::numeric
                      ELSE 0 END;
    IF premium IS NULL OR premium<0 OR premium::text IN ('NaN','Infinity','-Infinity') THEN
       RAISE EXCEPTION 'Missing or invalid career-start premium';
    END IF;
    SELECT coalesce(sum(x::numeric),0) INTO total FROM unnest(p_recent_scores) AS s(x);
    RETURN (n+1)*(p_current_price::numeric+premium)/c.value_per_point-total;
END;
$fn$;
REVOKE ALL ON FUNCTION public.calculate_versioned_horse_break_even(uuid,integer,integer,integer[]) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.calculate_versioned_horse_break_even(uuid,integer,integer,integer[]) TO service_role;
COMMENT ON FUNCTION public.calculate_versioned_horse_break_even(uuid,integer,integer,integer[]) IS
'Unrounded break-even; zero is a valid score, negative BE is allowed. Rejects missing verified history.';

DO $tests$
DECLARE v uuid; t record; actual numeric; rejected boolean;
BEGIN
 SELECT id INTO STRICT v FROM public.rule_versions WHERE code='2027-v1';
 FOR t IN SELECT * FROM (VALUES
   (600000,5,ARRAY[50,50],80::numeric),
   (600000,5,ARRAY[10,12],158),
   (30000,0,ARRAY[]::integer[],18),
   (100000,1,ARRAY[20],15),
   (30000,2,ARRAY[50,50],-91),
   (101000,2,ARRAY[20,10],0.3),
   (100000,3,ARRAY[0,0],30)
 ) x(price,starts,scores,expected)
 LOOP
   actual:=public.calculate_versioned_horse_break_even(v,t.price,t.starts,t.scores);
   IF actual IS DISTINCT FROM t.expected THEN
     RAISE EXCEPTION '010 BE expected %, obtained %',t.expected,actual;
   END IF;
 END LOOP;
 rejected:=false;
 BEGIN PERFORM public.calculate_versioned_horse_break_even(v,30000,4,ARRAY[10]);
 EXCEPTION WHEN raise_exception THEN rejected:=true; END;
 IF NOT rejected THEN RAISE EXCEPTION '010 incomplete history accepted'; END IF;
 IF has_function_privilege('anon','public.calculate_versioned_horse_break_even(uuid,integer,integer,integer[])','EXECUTE')
 OR has_function_privilege('authenticated','public.calculate_versioned_horse_break_even(uuid,integer,integer,integer[])','EXECUTE')
 OR NOT has_function_privilege('service_role','public.calculate_versioned_horse_break_even(uuid,integer,integer,integer[])','EXECUTE')
 THEN RAISE EXCEPTION '010 function grants incorrect'; END IF;
 RAISE NOTICE '010: seven BE examples, incomplete history and permissions passed';
END $tests$;
COMMIT;
