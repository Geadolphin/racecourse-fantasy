-- 029 | Deterministic 10,000-draw Plackett-Luce horse projection engine.
-- Pure calculation; no writes, automatic refresh, or legacy score changes.
BEGIN;
CREATE FUNCTION public.calculate_versioned_race_projection(
 p_rule_version_id uuid,p_grade text,p_runners jsonb,p_seed text
) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=''
AS $fn$
DECLARE runner jsonb; ids uuid[]:=ARRAY[]::uuid[]; v_id uuid; v_n integer:=0;
 v_odds numeric; v_form numeric; v_handicap numeric; v_output jsonb;
 v_grade text:=CASE WHEN p_grade='Listed' THEN 'L' ELSE p_grade END;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM public.rule_versions WHERE id=p_rule_version_id AND code<>'2026-legacy')
 OR v_grade IS NULL OR v_grade NOT IN ('G1','G2','G3','L','Other')
 OR jsonb_typeof(p_runners) IS DISTINCT FROM 'array' OR jsonb_array_length(p_runners)>60
 OR nullif(btrim(p_seed),'') IS NULL OR length(p_seed)>1000 THEN
   RAISE EXCEPTION 'Valid new rule version, grade, seed and field of up to 60 entries required';
 END IF;
 IF NOT EXISTS(SELECT 1 FROM public.versioned_scoring_rules WHERE rule_version_id=p_rule_version_id AND participant_type='horse' AND grade=v_grade AND finishing_position=1) THEN
   RAISE EXCEPTION 'Missing versioned horse scoring rules';
 END IF;
 FOR runner IN SELECT value FROM jsonb_array_elements(p_runners) LOOP
   IF jsonb_typeof(runner) IS DISTINCT FROM 'object'
   OR coalesce(runner->>'entry_status','') NOT IN ('runner','scratched_before_lockout','scratched_after_lockout')
   OR jsonb_typeof(runner->'is_emergency') IS DISTINCT FROM 'boolean' THEN
     RAISE EXCEPTION 'Every entry needs explicit valid status and emergency flag';
   END IF;
   v_id:=(runner->>'race_entry_id')::uuid;
   IF v_id IS NULL OR v_id=ANY(ids) THEN RAISE EXCEPTION 'Missing or duplicate entry ID'; END IF;
   ids:=array_append(ids,v_id);
   IF runner->>'entry_status'<>'runner' OR (runner->>'is_emergency')::boolean THEN CONTINUE; END IF;
   v_n:=v_n+1;
   -- No guess or silent redistribution if an eligible runner lacks odds.
   IF jsonb_typeof(runner->'decimal_odds') IS DISTINCT FROM 'number' THEN
     RAISE EXCEPTION 'Every eligible runner requires valid decimal odds';
   END IF;
   v_odds:=(runner->>'decimal_odds')::numeric;
   v_form:=(runner->>'form_rating')::numeric;
   v_handicap:=(runner->>'handicap_rating')::numeric;
   IF NOT(v_odds>1 AND v_odds<=1000000)
   OR (v_form IS NOT NULL AND NOT(v_form BETWEEN -1000 AND 1000))
   OR (v_handicap IS NOT NULL AND NOT(v_handicap>0 AND v_handicap<=200)) THEN
     RAISE EXCEPTION 'Invalid odds, form or handicap rating';
   END IF;
 END LOOP;
 IF v_n=0 THEN RAISE EXCEPTION 'No eligible runners'; END IF;
 WITH field AS MATERIALIZED (
   SELECT (x->>'race_entry_id')::uuid id,
      1::numeric/(x->>'decimal_odds')::numeric market,
      (x->>'form_rating')::numeric form,
      (x->>'handicap_rating')::numeric handicap
   FROM jsonb_array_elements(p_runners) x
   WHERE x->>'entry_status'='runner' AND NOT (x->>'is_emergency')::boolean
 ), raw AS (
   SELECT id,market,exp(coalesce(form,avg(form) OVER (),50)/52::numeric) form,
          coalesce(handicap,avg(handicap) OVER (),1) handicap
   FROM field
 ), components AS (
   SELECT id,market/sum(market) OVER () market,
    form/sum(form) OVER () form,handicap/sum(handicap) OVER () handicap FROM raw
 ), strengths AS MATERIALIZED (
   SELECT *,market*0.65+form*0.25+handicap*0.10 strength FROM components
 ), scoring AS MATERIALIZED (
   SELECT p,public.calculate_versioned_participant_points(p_rule_version_id,'horse',v_grade,p,'finished') pts
   FROM generate_series(1,v_n) p
 ), rankings AS (
   -- Independent exponential clocks generate a Plackett-Luce ordering.
   -- Stable hash and UUID tie-break provide repeatable, order-independent draws.
   SELECT s.id,row_number() OVER(PARTITION BY sim ORDER BY
     -ln((('x'||substr(md5(p_seed||'|'||sim::text||'|'||s.id::text),1,8))::bit(32)::bigint+0.5)/4294967296.0)/s.strength,
     s.id) pos
   FROM strengths s CROSS JOIN generate_series(1,10000) sim
 ), averages AS (
   SELECT r.id,avg(sc.pts) expected_points,avg((r.pos=1)::integer) simulated_win_probability
   FROM rankings r JOIN scoring sc ON sc.p=r.pos GROUP BY r.id
 )
 SELECT jsonb_agg(jsonb_build_object('race_entry_id',s.id,'market_probability',s.market,
    'form_probability',s.form,'handicap_probability',s.handicap,'combined_strength',s.strength,
    'projected_points',a.expected_points,'display_points',round(a.expected_points),
    'simulated_win_probability',a.simulated_win_probability) ORDER BY s.id)
 INTO v_output FROM strengths s JOIN averages a USING(id);
 RETURN jsonb_build_object('algorithm_version','pl-hash-65-25-10-v1','rule_version_id',p_rule_version_id,
   'grade',v_grade,'simulations',10000,'seed',p_seed,'eligible_count',v_n,
   'excluded_count',jsonb_array_length(p_runners)-v_n,
   'weights',jsonb_build_object('market',0.65,'form',0.25,'handicap',0.10),'runners',v_output);
END $fn$;
REVOKE ALL ON FUNCTION public.calculate_versioned_race_projection(uuid,text,jsonb,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.calculate_versioned_race_projection(uuid,text,jsonb,text) TO service_role;
COMMIT;
