-- 014 | Jockey and trainer BE and price movement, pure versioned calculators.
-- All scores are raw ACTIVE-round totals, most recent first. Include zero
-- for an active round without points; do not include inactive rounds.
-- For fewer than two verified active rounds, use price-only BE (provisional
-- initial-history policy); do not invent prior scores.
-- Apply movement once per completed round, never during racing.
BEGIN;

CREATE FUNCTION public.calculate_versioned_jockey_trainer_break_even(
 p_rule_version_id uuid,p_participant_type text,p_current_price integer,
 p_recent_active_scores integer[]
) RETURNS numeric
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path = ''
AS $fn$
DECLARE
 c public.versioned_pricing_parameters%ROWTYPE;
 price_be numeric; rolling_be numeric; total numeric;
BEGIN
 IF p_participant_type IS NULL OR p_participant_type NOT IN ('jockey','trainer') THEN
   RAISE EXCEPTION 'Participant type must be jockey or trainer';
 END IF;
 SELECT * INTO STRICT c FROM public.versioned_pricing_parameters v
 WHERE v.rule_version_id=p_rule_version_id AND v.participant_type=p_participant_type;
 IF c.rolling_window<>3 OR c.price_be_weight IS NULL
 OR c.price_be_weight::text IN ('NaN','Infinity','-Infinity')
 OR c.price_be_weight<0 OR c.price_be_weight>1 THEN
   RAISE EXCEPTION 'Unsupported jockey/trainer break-even configuration';
 END IF;
 IF p_current_price IS NULL OR p_current_price<c.minimum_price
 OR p_recent_active_scores IS NULL OR coalesce(array_ndims(p_recent_active_scores),1)<>1
 OR cardinality(p_recent_active_scores)>c.rolling_window-1
 OR EXISTS (SELECT 1 FROM unnest(p_recent_active_scores) s(points) WHERE s.points IS NULL OR s.points<0) THEN
   RAISE EXCEPTION 'Valid underlying price and up to two verified active-round scores required';
 END IF;
 price_be:=p_current_price::numeric/c.value_per_point;
 IF cardinality(p_recent_active_scores)<2 THEN RETURN price_be; END IF;
 SELECT sum(s.points::numeric) INTO total FROM unnest(p_recent_active_scores) s(points);
 rolling_be:=c.rolling_window*price_be-total;
 RETURN greatest(0::numeric,c.price_be_weight*price_be+(1-c.price_be_weight)*rolling_be);
END $fn$;

CREATE FUNCTION public.calculate_versioned_jockey_trainer_price_movement(
 p_rule_version_id uuid,p_participant_type text,p_current_price integer,
 p_recent_active_scores integer[],p_participated boolean,p_round_points integer
) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path = ''
AS $fn$
DECLARE
 c public.versioned_pricing_parameters%ROWTYPE;
 be numeric; raw_change numeric; capped_change numeric; rounded_change numeric;
 after_price integer; next_scores integer[]; next_be numeric;
BEGIN
 be:=public.calculate_versioned_jockey_trainer_break_even(p_rule_version_id,p_participant_type,p_current_price,p_recent_active_scores);
 SELECT * INTO STRICT c FROM public.versioned_pricing_parameters v
 WHERE v.rule_version_id=p_rule_version_id AND v.participant_type=p_participant_type;
 IF c.movement_per_point IS NULL OR c.movement_per_point<=0 OR mod(c.movement_limit,c.rounding_increment)<>0 THEN
   RAISE EXCEPTION 'Unsupported jockey/trainer movement configuration';
 END IF;
 IF p_participated IS NULL
 OR (p_participated AND (p_round_points IS NULL OR p_round_points<0))
 OR (NOT p_participated AND p_round_points IS NOT NULL) THEN
   RAISE EXCEPTION 'Explicit participation required; active round needs nonnegative points, inactive round needs NULL';
 END IF;
 IF NOT p_participated THEN
   RETURN jsonb_build_object('price_before',p_current_price,'price_after',p_current_price,'price_change',0,
     'break_even',be,'next_break_even',be,'points',NULL,'participated',false,'counts_as_active_round',false,
     'raw_movement',0,'capped_movement',0,'rounded_movement',0,'next_recent_active_scores',to_jsonb(p_recent_active_scores));
 END IF;
 raw_change:=(p_round_points::numeric-be)*c.movement_per_point;
 capped_change:=least(c.movement_limit::numeric,greatest(-c.movement_limit::numeric,raw_change));
 rounded_change:=round(capped_change/c.rounding_increment)*c.rounding_increment;
 after_price:=greatest(c.minimum_price::numeric,p_current_price::numeric+rounded_change)::integer;
 SELECT array_agg(s.points ORDER BY s.ord) INTO next_scores
 FROM (SELECT t.points,t.ord FROM unnest(array_prepend(p_round_points,p_recent_active_scores))
 WITH ORDINALITY t(points,ord) ORDER BY t.ord LIMIT 2) s;
 next_be:=public.calculate_versioned_jockey_trainer_break_even(p_rule_version_id,p_participant_type,after_price,next_scores);
 RETURN jsonb_build_object('price_before',p_current_price,'price_after',after_price,
   'price_change',after_price-p_current_price,'break_even',be,'next_break_even',next_be,
   'points',p_round_points,'participated',true,'counts_as_active_round',true,
   'raw_movement',raw_change,'capped_movement',capped_change,'rounded_movement',rounded_change,
   'next_recent_active_scores',to_jsonb(next_scores));
END $fn$;

REVOKE ALL ON FUNCTION public.calculate_versioned_jockey_trainer_break_even(uuid,text,integer,integer[]) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.calculate_versioned_jockey_trainer_price_movement(uuid,text,integer,integer[],boolean,integer) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.calculate_versioned_jockey_trainer_break_even(uuid,text,integer,integer[]) TO service_role;
GRANT EXECUTE ON FUNCTION public.calculate_versioned_jockey_trainer_price_movement(uuid,text,integer,integer[],boolean,integer) TO service_role;
COMMENT ON FUNCTION public.calculate_versioned_jockey_trainer_break_even(uuid,text,integer,integer[]) IS
'Unrounded weighted BE, floor zero. Price-only fallback until two verified active-round scores; no fabricated scoring history.';
COMMENT ON FUNCTION public.calculate_versioned_jockey_trainer_price_movement(uuid,text,integer,integer[],boolean,integer) IS
'Read-only completed-round pricing preview. Includes next price, BE and recent active scores. No price changes for inactive rounds.';

DO $tests$
DECLARE v uuid; t record; actual numeric; j jsonb; rejected boolean; sig text;
BEGIN
 SELECT id INTO STRICT v FROM public.rule_versions WHERE code='2027-v1';
 FOR t IN SELECT * FROM (VALUES
 ('trainer',1106000,ARRAY[117,25],75.1::numeric),
 ('jockey',300000,ARRAY[10,20],22.5),
 ('trainer',300000,ARRAY[80,80],0),
 ('jockey',300000,ARRAY[]::integer[],20),
 ('trainer',300000,ARRAY[100],20),
 ('trainer',300000,ARRAY[0,0],30)
 ) x(kind,price,scores,expected)
 LOOP
   actual:=public.calculate_versioned_jockey_trainer_break_even(v,t.kind,t.price,t.scores);
   IF abs(actual-t.expected)>0.000000001 THEN RAISE EXCEPTION '014 BE expected %, got %',t.expected,actual; END IF;
 END LOOP;
 FOR t IN SELECT * FROM (VALUES
 ('Waller', 'trainer',1106000,ARRAY[117,25],true,100,50000),
 ('jockey cap','jockey',1106000,ARRAY[117,25],true,100,30000),
 ('normal positive','jockey',300000,ARRAY[10,20],true,30,15000),
 ('normal negative','trainer',300000,ARRAY[10,20],true,20,-5000),
 ('trainer negative cap','trainer',600000,ARRAY[0,0],true,0,-50000),
 ('jockey negative cap','jockey',600000,ARRAY[0,0],true,0,-30000),
 ('floor','jockey',51000,ARRAY[0,0],true,0,-1000),
 ('inactive','trainer',300000,ARRAY[10,20],false,NULL::integer,0),
 ('active zero','trainer',300000,ARRAY[10,20],true,0,-45000),
 ('new participant','jockey',60000,ARRAY[]::integer[],true,10,12000),
 ('one active score','trainer',300000,ARRAY[100],true,20,0),
 ('rounding','trainer',300000,ARRAY[10,19],true,30,15000),
 ('no upper ceiling','trainer',2000000,ARRAY[100,100],true,200,50000)
 ) x(label,kind,price,scores,active,points,expected)
 LOOP
   j:=public.calculate_versioned_jockey_trainer_price_movement(v,t.kind,t.price,t.scores,t.active,t.points);
   IF (j->>'price_change')::integer IS DISTINCT FROM t.expected OR (j->>'counts_as_active_round')::boolean IS DISTINCT FROM t.active THEN
     RAISE EXCEPTION '014 % expected %, got %',t.label,t.expected,j;
   END IF;
   IF t.active AND (j->'next_recent_active_scores'->>0)::integer IS DISTINCT FROM t.points THEN
     RAISE EXCEPTION '014 active score not retained';
   ELSIF NOT t.active AND j->'next_recent_active_scores' IS DISTINCT FROM to_jsonb(t.scores) THEN
     RAISE EXCEPTION '014 inactive changed history';
   END IF;
 END LOOP;
 rejected:=false;
 BEGIN PERFORM public.calculate_versioned_jockey_trainer_price_movement(v,'jockey',300000,ARRAY[10,20],false,0);
 EXCEPTION WHEN raise_exception THEN rejected:=true; END;
 IF NOT rejected THEN RAISE EXCEPTION '014 inactive zero accepted'; END IF;
 rejected:=false;
 BEGIN PERFORM public.calculate_versioned_jockey_trainer_price_movement(v,'jockey',300000,ARRAY[10,20],true,NULL);
 EXCEPTION WHEN raise_exception THEN rejected:=true; END;
 IF NOT rejected THEN RAISE EXCEPTION '014 missing active points accepted'; END IF;
 rejected:=false;
 BEGIN PERFORM public.calculate_versioned_jockey_trainer_break_even(v,'trainer',300000,ARRAY[NULL::integer,10]);
 EXCEPTION WHEN raise_exception THEN rejected:=true; END;
 IF NOT rejected THEN RAISE EXCEPTION '014 inactive score included in active history'; END IF;
 FOREACH sig IN ARRAY ARRAY['public.calculate_versioned_jockey_trainer_break_even(uuid,text,integer,integer[])','public.calculate_versioned_jockey_trainer_price_movement(uuid,text,integer,integer[],boolean,integer)']
 LOOP
   IF has_function_privilege('anon',sig,'EXECUTE') OR has_function_privilege('authenticated',sig,'EXECUTE') OR NOT has_function_privilege('service_role',sig,'EXECUTE') THEN
     RAISE EXCEPTION '014 incorrect grants %',sig;
   END IF;
 END LOOP;
 RAISE NOTICE '014: six BE tests, thirteen movement tests, three invalid-input tests and permission checks passed';
END $tests$;
COMMIT;
