-- 031 | Read-only, server-side Classic team selection validation.
-- All costs use prepared UNSCALED round prices, not supplied client prices.
-- No existing team, selection, season, or history data is altered.
BEGIN;

CREATE FUNCTION public.validate_versioned_classic_team_selection(
 p_round_id uuid,p_user_id uuid,p_entry_ids uuid[],
 p_captain_entry_id uuid,p_vice_captain_entry_id uuid,p_status text
) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE
 cv public.carnivals%ROWTYPE; cr public.carnival_rounds%ROWTYPE;
 snap public.carnival_round_price_snapshots%ROWTYPE;
 config jsonb; v_team_size integer; v_n integer; v_cap integer;
 v_competition_status text; v_players jsonb; v_cost bigint;
 v_row record; v_limit integer;
BEGIN
 IF p_status IS NULL OR p_status NOT IN ('draft','submitted')
 OR p_entry_ids IS NULL OR coalesce(array_ndims(p_entry_ids),1)<>1
 OR p_user_id IS NULL OR p_round_id IS NULL THEN
   RAISE EXCEPTION 'Round, player, selection array and draft/submitted status required';
 END IF;
 SELECT r.status INTO STRICT v_competition_status FROM public.rounds r
 JOIN public.seasons s ON s.id=r.season_id
 WHERE r.id=p_round_id AND s.game_mode='classic';
 SELECT c.* INTO STRICT cv FROM public.rounds r JOIN public.seasons s ON s.id=r.season_id
 JOIN public.carnivals c ON c.id=s.carnival_id WHERE r.id=p_round_id;
 SELECT q.* INTO STRICT cr FROM public.rounds r JOIN public.carnival_rounds q
 ON q.id=r.carnival_round_id AND q.carnival_id=cv.id WHERE r.id=p_round_id;
 IF cv.lifecycle_status<>'active' OR cr.status<>'open' OR v_competition_status<>'open'
 OR cr.lockout_at IS NULL OR clock_timestamp()>=cr.lockout_at
 OR NOT EXISTS(SELECT 1 FROM public.rule_versions v WHERE v.id=cv.rule_version_id AND v.status='published' AND v.code<>'2026-legacy') THEN
   RAISE EXCEPTION 'Selection is only available before shared lockout in an open new-version Classic round';
 END IF;
 IF EXISTS(SELECT 1 FROM public.teams t WHERE t.round_id=p_round_id AND t.user_id=p_user_id AND t.status IN ('locked','scored')) THEN
   RAISE EXCEPTION 'This team is already locked';
 END IF;

 SELECT settings INTO STRICT config FROM public.versioned_competition_settings
 WHERE rule_version_id=cv.rule_version_id AND game_mode='classic';
 v_team_size:=(config->>'team_size')::integer;
 IF v_team_size IS NULL OR v_team_size<=0 OR jsonb_typeof(config->'race_limits') IS DISTINCT FROM 'array' THEN
   RAISE EXCEPTION 'Missing versioned Classic team size or race limits';
 END IF;
 v_n:=cardinality(p_entry_ids);
 IF v_n>v_team_size OR (p_status='submitted' AND v_n<>v_team_size) THEN
   RAISE EXCEPTION 'Submitted teams require exactly % horses; drafts may have fewer',v_team_size;
 END IF;
 IF (SELECT count(DISTINCT u.id) FROM unnest(p_entry_ids) u(id))<>v_n THEN
   RAISE EXCEPTION 'Duplicate or null race entries are not allowed';
 END IF;
 IF (p_captain_entry_id IS NOT NULL AND NOT(p_captain_entry_id=ANY(p_entry_ids)))
 OR (p_vice_captain_entry_id IS NOT NULL AND NOT(p_vice_captain_entry_id=ANY(p_entry_ids)))
 OR (p_captain_entry_id IS NOT NULL AND p_captain_entry_id=p_vice_captain_entry_id) THEN
   RAISE EXCEPTION 'Captain and vice-captain must be different selected horses';
 END IF;
 v_cap:=public.get_versioned_classic_salary_cap_for_round(p_round_id,p_user_id);
 SELECT * INTO STRICT snap FROM public.carnival_round_price_snapshots x WHERE x.carnival_round_id=cr.id;
 IF snap.carnival_id<>cv.id OR snap.rule_version_id<>cv.rule_version_id
 OR snap.frozen_at IS NOT NULL OR snap.lockout_at IS DISTINCT FROM cr.lockout_at THEN
   RAISE EXCEPTION 'Current prepared round prices required';
 END IF;

 -- A scratched horse already selected by this player may be retained for
 -- zero points; it cannot be newly selected. No automatic replacement.
 -- Unpromoted emergencies cannot be selected.
 IF EXISTS(
 SELECT 1 FROM unnest(p_entry_ids) u(id)
 LEFT JOIN public.race_entries e ON e.id=u.id
 LEFT JOIN public.races r ON r.id=e.race_id
 LEFT JOIN public.racecourses rc ON rc.id=r.racecourse_id
 LEFT JOIN public.carnival_participant_prices p ON p.carnival_id=cv.id AND p.horse_id=e.horse_id
 LEFT JOIN public.carnival_round_participant_price_snapshots s ON s.carnival_round_id=cr.id AND s.participant_price_id=p.id
 WHERE e.id IS NULL OR e.horse_id IS NULL OR r.carnival_round_id IS DISTINCT FROM cr.id
 OR r.status IS DISTINCT FROM 'scheduled' OR r.scheduled_start IS NULL OR r.scheduled_start<=clock_timestamp()
 OR coalesce(r.grade,'') NOT IN ('G1','G2','G3','L')
 OR rc.country IS DISTINCT FROM 'Australia' OR coalesce(rc.state,'') NOT IN ('VIC','NSW')
 OR coalesce(e.is_emergency,true)
 OR (e.entry_status IS DISTINCT FROM 'runner' AND NOT (
   e.entry_status IN ('scratched_before_lockout','scratched_after_lockout')
   AND EXISTS(SELECT 1 FROM public.teams t JOIN public.team_selections ts ON ts.team_id=t.id
    WHERE t.round_id=p_round_id AND t.user_id=p_user_id AND t.status IN ('draft','submitted') AND ts.race_entry_id=e.id)
 ))
 OR s.participant_price_id IS NULL OR s.underlying_price IS DISTINCT FROM p.current_price
 OR p.opening_inputs->>'rule_version_id' IS DISTINCT FROM cv.rule_version_id::text
 ) THEN RAISE EXCEPTION 'Ineligible entry, unavailable race, new scratching, emergency or missing/stale price'; END IF;
 IF (SELECT count(DISTINCT e.horse_id) FROM public.race_entries e WHERE e.id=ANY(p_entry_ids))<>v_n THEN
   RAISE EXCEPTION 'The same horse cannot be selected twice, including dual nominations';
 END IF;

 FOR v_row IN SELECT e.race_id,count(*)::integer selected_count,
   (SELECT count(*)::integer FROM public.race_entries f WHERE f.race_id=e.race_id AND NOT f.is_emergency) field_size
   FROM public.race_entries e WHERE e.id=ANY(p_entry_ids) GROUP BY e.race_id
 LOOP
   -- Field includes all scratched entries, but not unpromoted emergencies.
   SELECT (x->>'limit')::integer INTO v_limit FROM jsonb_array_elements(config->'race_limits') x
   WHERE x->>'max_field' IS NULL OR (x->>'max_field')::integer>=v_row.field_size
   ORDER BY (x->>'max_field')::integer NULLS LAST LIMIT 1;
   IF v_limit IS NULL OR v_limit<=0 THEN RAISE EXCEPTION 'Invalid configured race limit'; END IF;
   IF v_row.selected_count>v_limit THEN
     RAISE EXCEPTION 'Race % has % runners: maximum % horses may be selected',v_row.race_id,v_row.field_size,v_limit;
   END IF;
 END LOOP;

 SELECT coalesce(sum(s.underlying_price),0),coalesce(jsonb_agg(jsonb_build_object(
    'race_entry_id',e.id,'horse_id',e.horse_id,'race_id',e.race_id,
    'selected_price',s.underlying_price,'entry_status',e.entry_status,
    'is_captain',coalesce(e.id=p_captain_entry_id,false),
    'is_vice_captain',coalesce(e.id=p_vice_captain_entry_id,false)
 ) ORDER BY u.ord),'[]'::jsonb)
 INTO v_cost,v_players FROM unnest(p_entry_ids) WITH ORDINALITY u(id,ord)
 JOIN public.race_entries e ON e.id=u.id
 JOIN public.carnival_participant_prices p ON p.carnival_id=cv.id AND p.horse_id=e.horse_id
 JOIN public.carnival_round_participant_price_snapshots s ON s.carnival_round_id=cr.id AND s.participant_price_id=p.id;
 IF v_cost>v_cap THEN RAISE EXCEPTION 'Team costs %, exceeding salary cap %',v_cost,v_cap; END IF;
 IF clock_timestamp()>=cr.lockout_at THEN RAISE EXCEPTION 'Round lockout reached during validation'; END IF;
 RETURN jsonb_build_object('valid',true,'round_id',p_round_id,'carnival_round_id',cr.id,
 'rule_version_id',cv.rule_version_id,'user_id',p_user_id,'status',p_status,
 'team_size',v_team_size,'selected_count',v_n,'complete',v_n=v_team_size,
 'salary_cap',v_cap,'salary_used',v_cost,'salary_remaining',v_cap-v_cost,
 'captain_entry_id',p_captain_entry_id,'vice_captain_entry_id',p_vice_captain_entry_id,
 'captain_assignment_required',p_captain_entry_id IS NULL,
 'vice_captain_assignment_required',p_vice_captain_entry_id IS NULL,
 'price_snapshot_prepared_at',snap.prepared_at,'selections',v_players);
END $fn$;
REVOKE ALL ON FUNCTION public.validate_versioned_classic_team_selection(uuid,uuid,uuid[],uuid,uuid,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.validate_versioned_classic_team_selection(uuid,uuid,uuid[],uuid,uuid,text) TO service_role;
COMMIT;
