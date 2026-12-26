-- 022 | Classic salary cap calculations and a read-only locked-team preview.
-- Uses 100% of the net participant price movement. No captain multiplier,
-- no artificial cap ceiling, no scaled entry salary. No legacy data writes.
BEGIN;

CREATE FUNCTION public.get_versioned_starting_salary_cap(p_rule_version_id uuid,p_game_mode text)
RETURNS integer LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=''
AS $fn$
DECLARE cap integer;
BEGIN
 IF p_game_mode IS NULL OR p_game_mode NOT IN ('classic','stable') THEN RAISE EXCEPTION 'Invalid game mode'; END IF;
 SELECT (s.settings->>'starting_salary_cap')::integer INTO STRICT cap FROM public.versioned_competition_settings s
 WHERE s.rule_version_id=p_rule_version_id AND s.game_mode=p_game_mode;
 IF cap IS NULL OR cap<=0 THEN RAISE EXCEPTION 'Missing or invalid starting salary cap'; END IF;
 RETURN cap;
END $fn$;

-- Shared pure budget calculator; the caller validates composition and identity.
CREATE FUNCTION public.calculate_versioned_salary_cap_movement(
 p_salary_cap integer,p_owned_prices integer[],p_round_price_changes integer[]
) RETURNS jsonb LANGUAGE plpgsql IMMUTABLE SECURITY INVOKER SET search_path=''
AS $fn$
DECLARE cost bigint; movement bigint; after_cap bigint; n integer;
BEGIN
 IF p_salary_cap IS NULL OR p_salary_cap<=0 OR p_owned_prices IS NULL OR p_round_price_changes IS NULL
 OR coalesce(array_ndims(p_owned_prices),1)<>1 OR coalesce(array_ndims(p_round_price_changes),1)<>1
 OR cardinality(p_owned_prices)=0 OR cardinality(p_owned_prices)<>cardinality(p_round_price_changes)
 OR EXISTS(SELECT 1 FROM unnest(p_owned_prices) x(v) WHERE x.v IS NULL OR x.v<=0)
 OR EXISTS(SELECT 1 FROM unnest(p_round_price_changes) x(v) WHERE x.v IS NULL) THEN
   RAISE EXCEPTION 'Positive cap, owned prices and one verified movement per participant required';
 END IF;
 n:=cardinality(p_owned_prices);
 SELECT sum(x.v) INTO cost FROM unnest(p_owned_prices) x(v);
 SELECT sum(x.v) INTO movement FROM unnest(p_round_price_changes) x(v);
 IF cost>p_salary_cap THEN RAISE EXCEPTION 'Roster exceeds salary cap'; END IF;
 after_cap:=p_salary_cap::bigint+movement;
 IF after_cap<=0 OR after_cap>2147483647 THEN RAISE EXCEPTION 'Resulting salary cap out of supported range; review required'; END IF;
 RETURN jsonb_build_object('salary_cap_before',p_salary_cap,'salary_used',cost,'unspent_before',p_salary_cap-cost,
  'net_price_change',movement,'salary_cap_after',after_cap,'participant_count',n);
END $fn$;

CREATE FUNCTION public.calculate_versioned_classic_salary_cap(
 p_rule_version_id uuid,p_salary_cap integer,p_horse_ids uuid[],p_selected_prices integer[],p_round_price_changes integer[]
) RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=''
AS $fn$
DECLARE n integer;
BEGIN
 SELECT (s.settings->>'team_size')::integer INTO STRICT n FROM public.versioned_competition_settings s
 WHERE s.rule_version_id=p_rule_version_id AND s.game_mode='classic';
 IF n IS NULL OR n<=0 OR p_horse_ids IS NULL OR coalesce(array_ndims(p_horse_ids),1)<>1
 OR cardinality(p_horse_ids)<>n OR cardinality(p_selected_prices) IS DISTINCT FROM n
 OR cardinality(p_round_price_changes) IS DISTINCT FROM n
 OR (SELECT count(DISTINCT x.v) FROM unnest(p_horse_ids) x(v))<>n THEN
   RAISE EXCEPTION 'Complete roster with unique horses and matching price movements required';
 END IF;
 RETURN public.calculate_versioned_salary_cap_movement(p_salary_cap,p_selected_prices,p_round_price_changes);
END $fn$;

-- Read-only preview of the cap produced by a completed shared round. Uses
-- the team's locked cap and validates selection prices against frozen round
-- snapshots. The finalisation layer will own the authoritative cap chain.
CREATE FUNCTION public.preview_versioned_classic_team_salary_cap(p_team_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE
 t public.teams%ROWTYPE;
 cv public.carnivals%ROWTYPE;
 cr public.carnival_rounds%ROWTYPE;
 receipt public.carnival_round_pricing_runs%ROWTYPE;
 snap public.carnival_round_price_snapshots%ROWTYPE;
 ids uuid[];
 prices integer[];
 deltas integer[];
 result jsonb;
BEGIN
 SELECT * INTO STRICT t FROM public.teams q WHERE q.id=p_team_id;
 SELECT c.* INTO STRICT cv FROM public.rounds r JOIN public.seasons s ON s.id=r.season_id
 JOIN public.carnivals c ON c.id=s.carnival_id WHERE r.id=t.round_id AND s.game_mode='classic';
 SELECT q.* INTO STRICT cr FROM public.rounds r JOIN public.carnival_rounds q ON q.id=r.carnival_round_id
 WHERE r.id=t.round_id AND q.carnival_id=cv.id;
 IF cv.lifecycle_status<>'active' OR cr.status<>'completed' OR t.status NOT IN ('locked','scored') OR t.locked_at IS NULL
 OR coalesce(t.auto_filled,false) OR coalesce(t.autofilled_horse_count,0)<>0 THEN
   RAISE EXCEPTION 'A manually selected locked Classic team in a completed active-carnival round is required';
 END IF;
 SELECT * INTO STRICT receipt FROM public.carnival_round_pricing_runs x WHERE x.carnival_round_id=cr.id;
 SELECT * INTO STRICT snap FROM public.carnival_round_price_snapshots x WHERE x.carnival_round_id=cr.id;
 IF snap.frozen_at IS NULL OR snap.rule_version_id<>cv.rule_version_id OR receipt.rule_version_id<>cv.rule_version_id THEN
   RAISE EXCEPTION 'Matching frozen prices and completed pricing receipt required';
 END IF;
 IF EXISTS(SELECT 1 FROM public.team_selections ts
  LEFT JOIN public.race_entries e ON e.id=ts.race_entry_id
  LEFT JOIN public.races r ON r.id=e.race_id
  LEFT JOIN public.carnival_participant_prices p ON p.carnival_id=cv.id AND p.horse_id=e.horse_id
  LEFT JOIN public.carnival_round_participant_price_snapshots s ON s.carnival_round_id=cr.id AND s.participant_price_id=p.id
  LEFT JOIN public.participant_price_history h ON h.carnival_round_id=cr.id AND h.participant_price_id=p.id
  WHERE ts.team_id=t.id AND (r.carnival_round_id IS DISTINCT FROM cr.id OR e.horse_id IS NULL
    OR s.participant_price_id IS NULL OR ts.selected_price IS DISTINCT FROM s.underlying_price
    OR h.id IS NULL OR h.rule_version_id<>cv.rule_version_id)) THEN
   RAISE EXCEPTION 'Selection lacks a matching frozen price, eligible round entry or official price movement';
 END IF;
 SELECT array_agg(e.horse_id ORDER BY ts.id), array_agg(ts.selected_price ORDER BY ts.id),
    array_agg(h.price_change ORDER BY ts.id)
 INTO ids,prices,deltas FROM public.team_selections ts JOIN public.race_entries e ON e.id=ts.race_entry_id
 JOIN public.carnival_participant_prices p ON p.carnival_id=cv.id AND p.horse_id=e.horse_id
 JOIN public.participant_price_history h ON h.carnival_round_id=cr.id AND h.participant_price_id=p.id
 WHERE ts.team_id=t.id;
 result:=public.calculate_versioned_classic_salary_cap(cv.rule_version_id,t.salary_cap,ids,prices,deltas);
 IF t.salary_used IS DISTINCT FROM (result->>'salary_used')::integer THEN RAISE EXCEPTION 'Locked team salary used does not match frozen selection costs'; END IF;
 RETURN result||jsonb_build_object('team_id',t.id,'carnival_round_id',cr.id,'rule_version_id',cv.rule_version_id,
   'pricing_receipt_completed_at',receipt.completed_at,'preview_only',true);
END $fn$;

REVOKE ALL ON FUNCTION public.get_versioned_starting_salary_cap(uuid,text) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.calculate_versioned_salary_cap_movement(integer,integer[],integer[]) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.calculate_versioned_classic_salary_cap(uuid,integer,uuid[],integer[],integer[]) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.preview_versioned_classic_team_salary_cap(uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_versioned_starting_salary_cap(uuid,text),public.calculate_versioned_salary_cap_movement(integer,integer[],integer[]),
 public.calculate_versioned_classic_salary_cap(uuid,integer,uuid[],integer[],integer[]),public.preview_versioned_classic_team_salary_cap(uuid) TO service_role;
DO $tests$
DECLARE v uuid; ids uuid[]; x jsonb; rejected boolean; sig text;
BEGIN
 SELECT id INTO STRICT v FROM public.rule_versions WHERE code='2027-v1';
 SELECT array_agg(gen_random_uuid()) INTO ids FROM generate_series(1,10);
 IF public.get_versioned_starting_salary_cap(v,'classic')<>2000000 THEN RAISE EXCEPTION '022 Classic starting cap mismatch'; END IF;
 x:=public.calculate_versioned_classic_salary_cap(v,2000000,ids,array_fill(190000,ARRAY[10]),ARRAY[37000,0,0,0,0,0,0,0,0,0]);
 IF (x->>'salary_cap_after')::integer<>2037000 OR (x->>'unspent_before')::integer<>100000 THEN RAISE EXCEPTION '022 positive movement test failed'; END IF;
 x:=public.calculate_versioned_classic_salary_cap(v,2000000,ids,array_fill(200000,ARRAY[10]),ARRAY[-12000,0,0,0,0,0,0,0,0,0]);
 IF (x->>'salary_cap_after')::integer<>1988000 THEN RAISE EXCEPTION '022 negative movement test failed'; END IF;
 rejected:=false;
 BEGIN PERFORM public.calculate_versioned_classic_salary_cap(v,2000000,array_fill(ids[1],ARRAY[10]),array_fill(190000,ARRAY[10]),array_fill(0,ARRAY[10]));
 EXCEPTION WHEN raise_exception THEN rejected:=true; END;
 IF NOT rejected THEN RAISE EXCEPTION '022 duplicate horses accepted'; END IF;
 rejected:=false;
 BEGIN PERFORM public.calculate_versioned_classic_salary_cap(v,2000000,ids,array_fill(201000,ARRAY[10]),array_fill(0,ARRAY[10]));
 EXCEPTION WHEN raise_exception THEN rejected:=true; END;
 IF NOT rejected THEN RAISE EXCEPTION '022 over-budget team accepted'; END IF;
 FOREACH sig IN ARRAY ARRAY['public.get_versioned_starting_salary_cap(uuid,text)','public.calculate_versioned_salary_cap_movement(integer,integer[],integer[])',
 'public.calculate_versioned_classic_salary_cap(uuid,integer,uuid[],integer[],integer[])','public.preview_versioned_classic_team_salary_cap(uuid)']
 LOOP
  IF has_function_privilege('anon',sig,'EXECUTE') OR has_function_privilege('authenticated',sig,'EXECUTE')
   OR NOT has_function_privilege('service_role',sig,'EXECUTE') THEN RAISE EXCEPTION '022 incorrect function grants'; END IF;
 END LOOP;
 RAISE NOTICE '022: Classic salary cap calculators, preview and tests passed';
END $tests$;
COMMIT;
