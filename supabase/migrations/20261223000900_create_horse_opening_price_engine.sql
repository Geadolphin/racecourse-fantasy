-- Racecourse Fantasy 2027 | Migration 009
-- Pure opening-price calculation; does not change prices, scores or history.
-- Input: verified career prize money in AUD and one raw, 2027-rescored
-- horse score for each valid start in the immediately previous RF carnival.
-- Include non-finishers as zero; exclude scratches. Empty array = no starts.
-- Do not pass captain multipliers, team totals, or general external form.
-- NULL earnings/history are unknown, not zero or empty.

CREATE FUNCTION public.calculate_versioned_horse_opening_price(
    p_rule_version_id uuid,
    p_career_prize_money numeric,
    p_previous_carnival_scores integer[]
)
RETURNS integer
LANGUAGE plpgsql
STABLE
SECURITY INVOKER
SET search_path = ''
AS $function$
DECLARE
    v_minimum integer;
    v_increment integer;
    v_weight numeric;
    v_historical_multiplier numeric;
    v_base integer;
    v_starts integer;
    v_total_points numeric;
    v_price numeric;
BEGIN
    IF p_rule_version_id IS NULL THEN
        RAISE EXCEPTION 'A rule version is required';
    END IF;
    IF p_career_prize_money IS NULL
       OR p_career_prize_money::text IN ('NaN', 'Infinity', '-Infinity')
       OR p_career_prize_money < 0 THEN
        RAISE EXCEPTION 'Verified nonnegative AUD career prize money is required';
    END IF;
    IF p_previous_carnival_scores IS NULL
       OR coalesce(array_ndims(p_previous_carnival_scores), 1) <> 1 THEN
        RAISE EXCEPTION 'A one-dimensional prior-carnival score array is required (empty if no starts)';
    END IF;
    IF EXISTS (
        SELECT 1 FROM unnest(p_previous_carnival_scores) AS s(points)
        WHERE s.points IS NULL OR s.points < 0
    ) THEN
        RAISE EXCEPTION 'Prior-carnival scores must be nonnegative and non-null';
    END IF;

    SELECT pp.minimum_price, pp.rounding_increment,
           (pp.opening_parameters ->> 'prize_money_weight')::numeric,
           (pp.opening_parameters ->> 'historical_value_per_point')::numeric
      INTO v_minimum, v_increment, v_weight, v_historical_multiplier
      FROM public.versioned_pricing_parameters AS pp
     WHERE pp.rule_version_id = p_rule_version_id
       AND pp.participant_type = 'horse';

    IF NOT FOUND
       OR v_minimum IS NULL OR v_minimum <= 0
       OR v_increment IS NULL OR v_increment <= 0
       OR v_weight IS NULL OR v_weight <= 0
       OR v_historical_multiplier IS NULL OR v_historical_multiplier <= 0
       OR v_weight::text IN ('NaN', 'Infinity', '-Infinity')
       OR v_historical_multiplier::text IN ('NaN', 'Infinity', '-Infinity') THEN
        RAISE EXCEPTION 'Missing or invalid horse opening-price configuration for rule version %',
            p_rule_version_id;
    END IF;

    SELECT t.base_price
      INTO v_base
      FROM public.versioned_prize_money_tiers AS t
     WHERE t.rule_version_id = p_rule_version_id
       AND t.minimum_prize_money <= p_career_prize_money
     ORDER BY t.minimum_prize_money DESC
     LIMIT 1;

    IF NOT FOUND OR v_base IS NULL OR v_base <= 0 THEN
        RAISE EXCEPTION 'No valid prize-money tier for rule version %', p_rule_version_id;
    END IF;

    -- (wP + nF) / (w+n), where nF equals sum(scores) * multiplier.
    -- No prior starts: prize-money base only. Career debut: zero earnings,
    -- empty score history gives the minimum price.
    SELECT count(*)::integer, coalesce(sum(s.points::numeric), 0)
      INTO v_starts, v_total_points
      FROM unnest(p_previous_carnival_scores) AS s(points);

    v_price := (v_weight * v_base + v_total_points * v_historical_multiplier)
               / (v_weight + v_starts);

    -- No upper price ceiling. Do not apply ongoing movement caps here.
    RETURN greatest(v_minimum, round(v_price / v_increment) * v_increment)::integer;
END;
$function$;

REVOKE ALL ON FUNCTION public.calculate_versioned_horse_opening_price(uuid,numeric,integer[])
    FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.calculate_versioned_horse_opening_price(uuid,numeric,integer[])
    TO service_role;

COMMENT ON FUNCTION public.calculate_versioned_horse_opening_price(uuid,numeric,integer[]) IS
    'Pure horse opening valuation from versioned tiers and raw previous RF carnival scores. Does not collect history, persist a price or change the legacy calculator.';

-- Fail the migration if the live development configuration produces an
-- unexpected answer. No fixtures or data modifications are required.
DO $tests$
DECLARE
    v_id uuid;
    v_case record;
    v_actual integer;
    v_tiers integer;
    v_checks integer := 0;
    v_failed boolean;
BEGIN
    SELECT rv.id INTO STRICT v_id
      FROM public.rule_versions AS rv WHERE rv.code = '2027-v1';

    SELECT count(*) INTO v_tiers
      FROM public.versioned_prize_money_tiers AS t WHERE t.rule_version_id = v_id;
    IF v_tiers <> 49 THEN
        RAISE EXCEPTION 'Expected 49 2027 prize-money tiers, found %', v_tiers;
    END IF;

    -- Independent 2026 legacy tier function is the approved base reference.
    -- Check every boundary and one dollar below each positive boundary.
    FOR v_case IN
        SELECT t.minimum_prize_money AS earnings, t.base_price AS expected
          FROM public.versioned_prize_money_tiers AS t WHERE t.rule_version_id = v_id
        UNION ALL
        SELECT t.minimum_prize_money - 1,
               public.calculate_horse_price(t.minimum_prize_money - 1)
          FROM public.versioned_prize_money_tiers AS t
         WHERE t.rule_version_id = v_id AND t.minimum_prize_money > 0
    LOOP
        v_actual := public.calculate_versioned_horse_opening_price(v_id, v_case.earnings, ARRAY[]::integer[]);
        IF v_actual IS DISTINCT FROM v_case.expected
           OR v_actual IS DISTINCT FROM public.calculate_horse_price(v_case.earnings) THEN
            RAISE EXCEPTION 'Tier test failed: earnings %, expected %, actual %',
                v_case.earnings, v_case.expected, v_actual;
        END IF;
        v_checks := v_checks + 1;
    END LOOP;

    FOR v_case IN
        SELECT * FROM (VALUES
            ('Career debut',             0::numeric, ARRAY[]::integer[], 30000),
            ('No previous RF history', 1500000, ARRAY[]::integer[], 450000),
            ('Autumn Glow example',    12000000, ARRAY[50,50,45,45], 673000),
            ('Two starts',               700000, ARRAY[50,40], 450000),
            ('Half-thousand rounding',  1000000, ARRAY[50], 503000),
            ('Zero-score valid start',  1000000, ARRAY[0], 315000),
            ('Minimum price floor',           0, ARRAY[0,0], 30000),
            ('Above top prize tier',   40000000, ARRAY[]::integer[], 800000),
            ('No blended ceiling',     30000000, ARRAY[60,60,60], 850000)
        ) AS x(label, earnings, scores, expected)
    LOOP
        v_actual := public.calculate_versioned_horse_opening_price(v_id, v_case.earnings, v_case.scores);
        IF v_actual IS DISTINCT FROM v_case.expected THEN
            RAISE EXCEPTION 'Opening price test failed: %, expected %, actual %',
                v_case.label, v_case.expected, v_actual;
        END IF;
        v_checks := v_checks + 1;
    END LOOP;

    FOR v_case IN
        SELECT * FROM (VALUES
            (NULL::numeric, ARRAY[]::integer[], 'Verified nonnegative AUD career prize money is required'),
            (-1, ARRAY[]::integer[], 'Verified nonnegative AUD career prize money is required'),
            (0, NULL::integer[], 'A one-dimensional prior-carnival score array is required (empty if no starts)'),
            (0, ARRAY[-1], 'Prior-carnival scores must be nonnegative and non-null'),
            (0, ARRAY[NULL::integer], 'Prior-carnival scores must be nonnegative and non-null'),
            (0, ARRAY[[1,2],[3,4]], 'A one-dimensional prior-carnival score array is required (empty if no starts)')
        ) AS x(earnings, scores, expected_error)
    LOOP
        v_failed := false;
        BEGIN
            PERFORM public.calculate_versioned_horse_opening_price(v_id, v_case.earnings, v_case.scores);
        EXCEPTION WHEN raise_exception THEN
            IF SQLERRM <> v_case.expected_error THEN RAISE; END IF;
            v_failed := true;
        END;
        IF NOT v_failed THEN RAISE EXCEPTION 'Invalid input was accepted'; END IF;
        v_checks := v_checks + 1;
    END LOOP;

    IF has_function_privilege('anon', 'public.calculate_versioned_horse_opening_price(uuid,numeric,integer[])', 'EXECUTE')
       OR has_function_privilege('authenticated', 'public.calculate_versioned_horse_opening_price(uuid,numeric,integer[])', 'EXECUTE')
       OR NOT has_function_privilege('service_role', 'public.calculate_versioned_horse_opening_price(uuid,numeric,integer[])', 'EXECUTE') THEN
        RAISE EXCEPTION 'Opening price engine privileges are incorrect';
    END IF;
    RAISE NOTICE 'Migration 009: % calculation/input checks and 3 privilege checks passed', v_checks;
END;
$tests$;
