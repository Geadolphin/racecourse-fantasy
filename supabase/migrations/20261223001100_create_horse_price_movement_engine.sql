-- 011 | Model D actual and projected price movements.
-- No writes, no temporary race-entry price, no multipliers from teams.
BEGIN;
CREATE FUNCTION public.calculate_versioned_horse_bonus_weight(
 p_rule_version_id uuid, p_current_price integer
) RETURNS numeric
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path = ''
AS $fn$
DECLARE lo public.versioned_bonus_weights%ROWTYPE; hi public.versioned_bonus_weights%ROWTYPE;
BEGIN
 IF p_current_price IS NULL OR p_current_price<=0 THEN RAISE EXCEPTION 'Invalid underlying price'; END IF;
 SELECT * INTO lo FROM public.versioned_bonus_weights w
 WHERE w.rule_version_id=p_rule_version_id AND w.price_threshold<=p_current_price
 ORDER BY w.price_threshold DESC LIMIT 1;
 SELECT * INTO hi FROM public.versioned_bonus_weights w
 WHERE w.rule_version_id=p_rule_version_id AND w.price_threshold>=p_current_price
 ORDER BY w.price_threshold ASC LIMIT 1;
 IF lo.price_threshold IS NULL AND hi.price_threshold IS NULL THEN RAISE EXCEPTION 'Missing bonus weights'; END IF;
 IF lo.price_threshold IS NULL THEN RETURN hi.weight; END IF;
 IF hi.price_threshold IS NULL OR hi.price_threshold=lo.price_threshold THEN RETURN lo.weight; END IF;
 RETURN lo.weight+(hi.weight-lo.weight)*(p_current_price-lo.price_threshold)::numeric/(hi.price_threshold-lo.price_threshold);
END $fn$;

CREATE FUNCTION public.calculate_versioned_horse_price_movement(
 p_rule_version_id uuid,p_current_price integer,p_prior_career_starts integer,
 p_recent_scores integer[],p_grade text,p_result_status text,p_finishing_position integer,
 p_projected_points numeric DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path = ''
AS $fn$
DECLARE
 c public.versioned_pricing_parameters%ROWTYPE;
 grade_key text; pt numeric; be numeric; base numeric; weight numeric;
 bonus_amount integer:=0; bonus_position integer; max_score integer;
 weighted_bonus numeric; raw_change numeric; rounded_change numeric; after_price integer;
BEGIN
 SELECT * INTO STRICT c FROM public.versioned_pricing_parameters v
 WHERE v.rule_version_id=p_rule_version_id AND v.participant_type='horse';
 IF mod(c.movement_limit,c.rounding_increment)<>0 THEN RAISE EXCEPTION 'Movement cap must be a multiple of rounding increment'; END IF;
 grade_key:=CASE WHEN p_grade='Listed' THEN 'L' ELSE p_grade END;
 IF grade_key IS NULL OR grade_key NOT IN ('G1','G2','G3','L') THEN RAISE EXCEPTION 'Price movement requires an eligible race grade'; END IF;
 IF p_result_status IS NULL OR p_result_status NOT IN ('finished','non_finisher','scratched','projected') THEN
   RAISE EXCEPTION 'Invalid pricing result status';
 END IF;
 be:=public.calculate_versioned_horse_break_even(p_rule_version_id,p_current_price,p_prior_career_starts,p_recent_scores);
 IF p_result_status='projected' THEN
   SELECT max(s.fantasy_points) INTO max_score FROM public.versioned_scoring_rules s
    WHERE s.rule_version_id=p_rule_version_id AND s.participant_type='horse' AND s.grade=grade_key;
   IF p_finishing_position IS NOT NULL OR p_projected_points IS NULL OR max_score IS NULL
      OR p_projected_points::text IN ('NaN','Infinity','-Infinity')
      OR p_projected_points<0 OR p_projected_points>max_score THEN RAISE EXCEPTION 'Invalid projected raw points'; END IF;
   pt:=p_projected_points;
   -- In a tie take the worse finishing position, only for choosing the bonus.
   SELECT s.finishing_position INTO STRICT bonus_position FROM public.versioned_scoring_rules s
   WHERE s.rule_version_id=p_rule_version_id AND s.participant_type='horse' AND s.grade=grade_key
   ORDER BY abs(s.fantasy_points-pt),s.finishing_position DESC LIMIT 1;
 ELSE
   IF p_projected_points IS NOT NULL THEN RAISE EXCEPTION 'Projected score only allowed in projected mode'; END IF;
   IF p_result_status<>'finished' AND p_finishing_position IS NOT NULL THEN RAISE EXCEPTION 'Non-finished results cannot have a placing'; END IF;
   pt:=public.calculate_versioned_participant_points(p_rule_version_id,'horse',grade_key,p_finishing_position,p_result_status);
   bonus_position:=CASE WHEN p_result_status='finished' THEN p_finishing_position ELSE NULL END;
 END IF;
 IF p_result_status='scratched' THEN
   RETURN jsonb_build_object('price_before',p_current_price,'price_after',p_current_price,'price_change',0,
   'break_even',be,'points',0,'counts_as_start',false,'base_movement',0,'weighted_bonus',0,'raw_movement',0,'result_status',p_result_status);
 END IF;
 weight:=public.calculate_versioned_horse_bonus_weight(p_rule_version_id,p_current_price);
 IF bonus_position BETWEEN 1 AND 3 THEN
   SELECT b.bonus INTO STRICT bonus_amount FROM public.versioned_finishing_bonuses b
   WHERE b.rule_version_id=p_rule_version_id AND b.grade=grade_key AND b.finishing_position=bonus_position;
 END IF;
 base:=(pt-be)*c.value_per_point*c.adjustment_rate/(cardinality(p_recent_scores)+1);
 weighted_bonus:=bonus_amount*weight;
 raw_change:=base+weighted_bonus;
 rounded_change:=round(least(c.movement_limit::numeric,greatest(-c.movement_limit::numeric,raw_change))/c.rounding_increment)*c.rounding_increment;
 after_price:=greatest(c.minimum_price::numeric,p_current_price::numeric+rounded_change)::integer;
 RETURN jsonb_build_object('price_before',p_current_price,'price_after',after_price,'price_change',after_price-p_current_price,
 'break_even',be,'points',pt,'counts_as_start',CASE WHEN p_result_status='projected' THEN NULL ELSE true END,
 'base_movement',base,'bonus_position',bonus_position,'bonus_weight',weight,'unweighted_bonus',bonus_amount,
 'weighted_bonus',weighted_bonus,'raw_movement',raw_change,'result_status',p_result_status);
END $fn$;
REVOKE ALL ON FUNCTION public.calculate_versioned_horse_bonus_weight(uuid,integer) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.calculate_versioned_horse_price_movement(uuid,integer,integer,integer[],text,text,integer,numeric) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.calculate_versioned_horse_bonus_weight(uuid,integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.calculate_versioned_horse_price_movement(uuid,integer,integer,integer[],text,text,integer,numeric) TO service_role;

DO $tests$
DECLARE v uuid;t record;j jsonb;w numeric; sig text;
BEGIN
 SELECT id INTO STRICT v FROM public.rule_versions WHERE code='2027-v1';
 FOR t IN SELECT * FROM (VALUES
  (30000,0.25::numeric),(50000,0.25),(75000,0.325),(100000,0.4),
  (150000,0.5),(200000,0.6),(250000,0.7),(300000,0.8),(350000,0.85),
  (400000,0.9),(450000,0.95),(500000,1),(900000,1)
 ) x(price,expected)
 LOOP w:=public.calculate_versioned_horse_bonus_weight(v,t.price);
 IF w IS DISTINCT FROM t.expected THEN RAISE EXCEPTION '011 interpolation at % expected % got %',t.price,t.expected,w; END IF;
 END LOOP;
 FOR t IN SELECT * FROM (VALUES
  ('actual G1 win',300000,3,ARRAY[30,25],'G1','finished',1,NULL::numeric,17000),
  ('projected 48',300000,3,ARRAY[30,25],'G1','projected',NULL,48,16000),
  ('projected tie goes worse',300000,3,ARRAY[30,25],'G1','projected',NULL,45,10000),
  ('DNF counts',300000,3,ARRAY[30,25],'G1','non_finisher',NULL,NULL,-12000),
  ('scratch unchanged',300000,3,ARRAY[30,25],'G1','scratched',NULL,NULL,0),
  ('career debut',30000,0,ARRAY[]::integer[],'G1','finished',1,NULL,36000),
  ('second career start',100000,1,ARRAY[20],'G1','finished',2,NULL,16000),
  ('floor',30000,0,ARRAY[]::integer[],'G1','non_finisher',NULL,NULL,0),
  ('positive movement cap',30000,3,ARRAY[50,50],'G1','finished',1,NULL,50000),
  ('negative movement cap',1000000,3,ARRAY[0,0],'G1','non_finisher',NULL,NULL,-50000)
 ) x(label,price,starts,scores,grade,status,pos,projected,expected)
 LOOP
   j:=public.calculate_versioned_horse_price_movement(v,t.price,t.starts,t.scores,t.grade,t.status,t.pos,t.projected);
   IF (j->>'price_change')::integer IS DISTINCT FROM t.expected THEN RAISE EXCEPTION '011 % expected %, got %',t.label,t.expected,j; END IF;
   IF t.status='scratched' AND (j->>'counts_as_start')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION '011 scratch treated as start'; END IF;
   IF t.status='non_finisher' AND (j->>'counts_as_start')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION '011 DNF not counted'; END IF;
   IF t.label='projected tie goes worse' AND (j->>'bonus_position')::integer IS DISTINCT FROM 2 THEN RAISE EXCEPTION '011 tie handling'; END IF;
 END LOOP;
 FOREACH sig IN ARRAY ARRAY['public.calculate_versioned_horse_bonus_weight(uuid,integer)','public.calculate_versioned_horse_price_movement(uuid,integer,integer,integer[],text,text,integer,numeric)']
 LOOP IF has_function_privilege('anon',sig,'EXECUTE') OR has_function_privilege('authenticated',sig,'EXECUTE') OR NOT has_function_privilege('service_role',sig,'EXECUTE') THEN RAISE EXCEPTION '011 incorrect grants %',sig; END IF; END LOOP;
 RAISE NOTICE '011: thirteen weight tests, ten movement tests and permission checks passed';
END $tests$;
COMMIT;
