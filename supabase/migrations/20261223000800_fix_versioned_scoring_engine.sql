BEGIN;

CREATE OR REPLACE FUNCTION public.calculate_versioned_participant_points(
    p_rule_version_id uuid,
    p_participant_type text,
    p_grade text,
    p_finishing_position integer,
    p_result_status text DEFAULT 'finished'
) RETURNS integer
LANGUAGE plpgsql STABLE SECURITY INVOKER
SET search_path = ''
AS $$
DECLARE
    v_points integer;
    v_grade text;
BEGIN
    IF p_participant_type IS NULL OR p_participant_type NOT IN ('horse','jockey','trainer') THEN
        RAISE EXCEPTION 'Invalid participant type';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.rule_versions WHERE id = p_rule_version_id) THEN
        RAISE EXCEPTION 'Unknown rule version';
    END IF;
    IF p_result_status IN ('scratched','non_finisher') THEN RETURN 0; END IF;
    IF p_result_status IS DISTINCT FROM 'finished' OR p_finishing_position IS NULL OR p_finishing_position < 1 THEN
        RAISE EXCEPTION 'Invalid finished result';
    END IF;
    v_grade := CASE WHEN p_grade = 'Listed' THEN 'L' ELSE p_grade END;
    IF v_grade IS NULL OR v_grade NOT IN ('G1','G2','G3','L','Other') THEN
        RAISE EXCEPTION 'Invalid race grade';
    END IF;
    SELECT fantasy_points INTO v_points
    FROM public.versioned_scoring_rules
    WHERE rule_version_id = p_rule_version_id
      AND participant_type = p_participant_type
      AND grade = v_grade
      AND (finishing_position = p_finishing_position OR
           (applies_to_later_positions AND finishing_position <= p_finishing_position))
    ORDER BY finishing_position DESC LIMIT 1;
    IF FOUND THEN RETURN v_points; END IF;
    -- Legacy scoring has no tail rows; preserve its zero-point fallback.
    IF EXISTS (SELECT 1 FROM public.rule_versions WHERE id = p_rule_version_id AND status = 'published')
       AND EXISTS (SELECT 1 FROM public.versioned_scoring_rules WHERE rule_version_id = p_rule_version_id AND participant_type = p_participant_type AND grade = v_grade)
       AND NOT EXISTS (SELECT 1 FROM public.versioned_scoring_rules WHERE rule_version_id = p_rule_version_id AND participant_type = p_participant_type AND grade = v_grade AND applies_to_later_positions)
       AND p_finishing_position > (SELECT max(finishing_position) FROM public.versioned_scoring_rules WHERE rule_version_id = p_rule_version_id AND participant_type = p_participant_type AND grade = v_grade) THEN
        RETURN 0;
    END IF;
    RAISE EXCEPTION 'Missing scoring rule for %, %, position %', p_participant_type, v_grade, p_finishing_position;
END;
$$;
REVOKE ALL ON FUNCTION public.calculate_versioned_participant_points(uuid,text,text,integer,text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.calculate_versioned_participant_points(uuid,text,text,integer,text) TO service_role;
DO $$
DECLARE
    v_id uuid;
BEGIN
    SELECT id INTO STRICT v_id FROM public.rule_versions WHERE code = '2027-v1';
    IF public.calculate_versioned_participant_points(v_id,'horse','G1',1,'finished') IS DISTINCT FROM 50
       OR public.calculate_versioned_participant_points(v_id,'horse','G1',30,'finished') IS DISTINCT FROM 4
       OR public.calculate_versioned_participant_points(v_id,'jockey','G1',9,'finished') IS DISTINCT FROM 0 THEN
        RAISE EXCEPTION 'Scoring smoke test failed';
    END IF;
END;
$$;
COMMIT;
