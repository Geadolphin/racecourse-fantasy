-- 034 | Shared official horse scores, Classic captaincy, live and season ranks.
-- 2026 results and legacy scoring remain untouched. No scheduled execution.
BEGIN;
CREATE TABLE public.versioned_round_horse_scores (
 carnival_round_id uuid NOT NULL REFERENCES public.carnival_rounds(id) ON DELETE RESTRICT,
 horse_id uuid NOT NULL REFERENCES public.horses(id) ON DELETE RESTRICT,
 rule_version_id uuid NOT NULL REFERENCES public.rule_versions(id) ON DELETE RESTRICT,
 availability text NOT NULL CHECK(availability IN ('pending','started','unavailable')),
 fantasy_points integer NOT NULL CHECK(fantasy_points>=0),
 actual_result_id uuid REFERENCES public.race_results(id) ON DELETE RESTRICT,
 result_ids uuid[] NOT NULL,
 calculated_at timestamptz NOT NULL,
 PRIMARY KEY(carnival_round_id,horse_id),
 CHECK((availability='started')=(actual_result_id IS NOT NULL)),
 CHECK(availability='started' OR fantasy_points=0)
);
CREATE TABLE public.classic_team_score_details (
 team_id uuid PRIMARY KEY REFERENCES public.teams(id) ON DELETE RESTRICT,
 round_id uuid NOT NULL REFERENCES public.rounds(id) ON DELETE RESTRICT,
 rule_version_id uuid NOT NULL REFERENCES public.rule_versions(id) ON DELETE RESTRICT,
 base_points integer NOT NULL CHECK(base_points>=0),
 captain_bonus integer NOT NULL CHECK(captain_bonus>=0),
 effective_captain_entry_id uuid REFERENCES public.race_entries(id) ON DELETE RESTRICT,
 captain_availability text NOT NULL CHECK(captain_availability IN ('pending','started','unavailable')),
 vice_captain_availability text NOT NULL CHECK(vice_captain_availability IN ('pending','started','unavailable')),
 all_races_resolved boolean NOT NULL,
 scoring_inputs jsonb NOT NULL,
 calculated_at timestamptz NOT NULL
);
CREATE INDEX classic_team_score_details_round_idx ON public.classic_team_score_details(round_id);
ALTER TABLE public.versioned_round_horse_scores ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.classic_team_score_details ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.versioned_round_horse_scores,public.classic_team_score_details FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT ON public.versioned_round_horse_scores,public.classic_team_score_details TO service_role;

-- Preserve the legacy point resolver for legacy rows only. It would
-- otherwise overwrite versioned points using the old competition round.
DROP TRIGGER trg_apply_resolved_team_selection_points ON public.team_selections;
CREATE TRIGGER trg_apply_resolved_team_selection_points BEFORE INSERT OR UPDATE OF fantasy_points,race_entry_id,team_id
 ON public.team_selections FOR EACH ROW WHEN (NEW.selection_rule_version_id IS NULL)
 EXECUTE FUNCTION public.apply_resolved_team_selection_points();

CREATE FUNCTION public.refresh_versioned_round_horse_scores(p_carnival_round_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE cv public.carnivals%ROWTYPE; cr public.carnival_rounds%ROWTYPE;
 v_now timestamptz; v_count integer; v_complete boolean;
BEGIN
 SELECT * INTO STRICT cr FROM public.carnival_rounds WHERE id=p_carnival_round_id;
 SELECT * INTO STRICT cv FROM public.carnivals WHERE id=cr.carnival_id FOR UPDATE;
 SELECT * INTO STRICT cr FROM public.carnival_rounds WHERE id=p_carnival_round_id FOR UPDATE;
 IF cr.carnival_id<>cv.id OR cv.lifecycle_status<>'active' OR cr.status NOT IN ('locked','completed')
 OR cr.lockout_at IS NULL OR clock_timestamp()<cr.lockout_at
 OR NOT EXISTS(SELECT 1 FROM public.rule_versions v WHERE v.id=cv.rule_version_id AND v.status='published' AND v.code<>'2026-legacy') THEN
   RAISE EXCEPTION 'Active, locked new-version shared round required';
 END IF;
 PERFORM 1 FROM public.races WHERE carnival_round_id=cr.id ORDER BY id FOR SHARE;
 PERFORM 1 FROM public.race_entries e JOIN public.races r ON r.id=e.race_id
 WHERE r.carnival_round_id=cr.id ORDER BY e.id FOR SHARE OF e;
 PERFORM 1 FROM public.race_results rr JOIN public.race_entries e ON e.id=rr.race_entry_id
 JOIN public.races r ON r.id=e.race_id WHERE r.carnival_round_id=cr.id ORDER BY rr.id FOR SHARE OF rr;
 IF NOT EXISTS(SELECT 1 FROM public.races WHERE carnival_round_id=cr.id) THEN RAISE EXCEPTION 'No races in shared round'; END IF;
 IF EXISTS(SELECT 1 FROM public.races r WHERE r.carnival_round_id=cr.id AND r.status='official' AND
 (r.scheduled_start>clock_timestamp() OR NOT EXISTS(SELECT 1 FROM public.race_entries e WHERE e.race_id=r.id))) THEN
   RAISE EXCEPTION 'Official race is future-dated or has no field';
 END IF;
 IF EXISTS(SELECT 1 FROM public.races r JOIN public.race_entries e ON e.race_id=r.id
 LEFT JOIN public.race_results rr ON rr.race_entry_id=e.id AND rr.is_official
 WHERE r.carnival_round_id=cr.id AND r.status='official'
 GROUP BY e.id HAVING count(rr.id)<>1) THEN
   RAISE EXCEPTION 'Incomplete or duplicate official results; previous scores preserved';
 END IF;
 IF EXISTS(SELECT 1 FROM public.races r JOIN public.race_entries e ON e.race_id=r.id
 JOIN public.race_results rr ON rr.race_entry_id=e.id AND rr.is_official WHERE r.carnival_round_id=cr.id
 AND (r.status<>'official' OR rr.result_status NOT IN ('finished','non_finisher','scratched')
 OR (rr.result_status='finished' AND (rr.finishing_position IS NULL OR rr.finishing_position<=0))
 OR (rr.result_status<>'finished' AND rr.finishing_position IS NOT NULL))) THEN
   RAISE EXCEPTION 'Inconsistent official result status or placing';
 END IF;
 IF EXISTS(SELECT 1 FROM public.races r JOIN public.race_entries e ON e.race_id=r.id
 JOIN public.race_results rr ON rr.race_entry_id=e.id AND rr.is_official
 WHERE r.carnival_round_id=cr.id AND r.status='official' AND rr.result_status IN ('finished','non_finisher')
 GROUP BY e.horse_id HAVING count(*)>1) THEN
   RAISE EXCEPTION 'Multiple actual starts for the same horse in a fantasy round; review required';
 END IF;
 v_now:=clock_timestamp();
 v_complete:=NOT EXISTS(SELECT 1 FROM public.races WHERE carnival_round_id=cr.id AND status NOT IN ('official','cancelled','abandoned'));
 WITH field AS (
 SELECT e.horse_id,r.status,rr.id result_id,rr.result_status,rr.finishing_position,r.grade
 FROM public.races r JOIN public.race_entries e ON e.race_id=r.id
 LEFT JOIN public.race_results rr ON rr.race_entry_id=e.id AND rr.is_official AND r.status='official'
 WHERE r.carnival_round_id=cr.id
 ), agg AS (
 SELECT horse_id,
 CASE WHEN bool_or(coalesce(result_status IN ('finished','non_finisher'),false)) THEN 'started'
      WHEN bool_or(status NOT IN ('official','cancelled','abandoned')) THEN 'pending' ELSE 'unavailable' END availability,
 coalesce(sum(CASE WHEN result_id IS NOT NULL THEN public.calculate_versioned_participant_points(cv.rule_version_id,'horse',grade,finishing_position,result_status) ELSE 0 END),0)::integer points,
 (array_agg(result_id ORDER BY result_id) FILTER(WHERE result_status IN ('finished','non_finisher')))[1] actual_id,
 coalesce(array_agg(result_id ORDER BY result_id) FILTER(WHERE result_id IS NOT NULL),ARRAY[]::uuid[]) ids
 FROM field GROUP BY horse_id
 )
 INSERT INTO public.versioned_round_horse_scores(carnival_round_id,horse_id,rule_version_id,availability,fantasy_points,actual_result_id,result_ids,calculated_at)
 SELECT cr.id,horse_id,cv.rule_version_id,availability,points,actual_id,ids,v_now FROM agg
 ON CONFLICT(carnival_round_id,horse_id) DO UPDATE SET rule_version_id=excluded.rule_version_id,availability=excluded.availability,
 fantasy_points=excluded.fantasy_points,actual_result_id=excluded.actual_result_id,result_ids=excluded.result_ids,calculated_at=excluded.calculated_at;
 GET DIAGNOSTICS v_count=ROW_COUNT;
 IF EXISTS(SELECT 1 FROM public.versioned_round_horse_scores x WHERE x.carnival_round_id=cr.id AND x.calculated_at<>v_now) THEN
   RAISE EXCEPTION 'Existing score has no current race entry; review fixture correction';
 END IF;
 RETURN jsonb_build_object('carnival_round_id',cr.id,'horse_count',v_count,'all_races_resolved',v_complete,'calculated_at',v_now);
END $fn$;

CREATE FUNCTION public.refresh_versioned_classic_round_scores(p_round_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE cv public.carnivals%ROWTYPE; cr public.carnival_rounds%ROWTYPE; rd public.rounds%ROWTYPE;
 v_carnival uuid; v_shared uuid; v_receipt public.classic_round_lockout_runs%ROWTYPE;
 v_shared_result jsonb; v_at timestamptz; v_complete boolean; v_size integer; v_multiplier integer;
 v_count integer; v_season_count integer;
BEGIN
 SELECT s.carnival_id,r.carnival_round_id INTO STRICT v_carnival,v_shared
 FROM public.rounds r JOIN public.seasons s ON s.id=r.season_id WHERE r.id=p_round_id AND s.game_mode='classic';
 SELECT * INTO STRICT cv FROM public.carnivals WHERE id=v_carnival FOR UPDATE;
 SELECT * INTO STRICT cr FROM public.carnival_rounds WHERE id=v_shared AND carnival_id=cv.id FOR UPDATE;
 SELECT * INTO STRICT rd FROM public.rounds WHERE id=p_round_id FOR UPDATE;
 SELECT * INTO STRICT v_receipt FROM public.classic_round_lockout_runs WHERE round_id=rd.id;
 IF v_receipt.rule_version_id<>cv.rule_version_id OR v_receipt.carnival_round_id<>cr.id
 OR rd.status NOT IN ('locked','completed') THEN RAISE EXCEPTION 'Valid Classic lockout receipt required'; END IF;
 SELECT (settings->>'team_size')::integer,(settings->>'captain_multiplier')::integer INTO STRICT v_size,v_multiplier
 FROM public.versioned_competition_settings WHERE rule_version_id=cv.rule_version_id AND game_mode='classic';
 IF v_size IS NULL OR v_size<=0 OR v_multiplier IS NULL OR v_multiplier<1 THEN RAISE EXCEPTION 'Invalid Classic scoring settings'; END IF;
 v_shared_result:=public.refresh_versioned_round_horse_scores(cr.id);
 v_at:=(v_shared_result->>'calculated_at')::timestamptz;
 v_complete:=(v_shared_result->>'all_races_resolved')::boolean;
 IF rd.status='completed' AND NOT v_complete THEN RAISE EXCEPTION 'Completed competition has unresolved races'; END IF;
 PERFORM 1 FROM public.teams WHERE round_id=rd.id ORDER BY id FOR UPDATE;
 IF v_receipt.locked_count<>(SELECT count(*) FROM public.classic_round_lockout_teams WHERE round_id=rd.id AND outcome='locked')
 OR EXISTS(SELECT 1 FROM public.teams t LEFT JOIN public.classic_round_lockout_teams l ON l.team_id=t.id
 WHERE t.round_id=rd.id AND (l.team_id IS NULL OR (l.outcome='locked' AND (t.status NOT IN ('locked','scored') OR t.locked_at IS DISTINCT FROM cr.lockout_at)) OR (l.outcome='excluded' AND t.status<>'draft'))) THEN
   RAISE EXCEPTION 'Team state does not match recorded lockout';
 END IF;
 IF EXISTS(
 SELECT 1 FROM public.classic_round_lockout_teams l JOIN public.teams t ON t.id=l.team_id
 LEFT JOIN public.team_selections ts ON ts.team_id=t.id
 LEFT JOIN public.race_entries e ON e.id=ts.race_entry_id
 LEFT JOIN public.versioned_round_horse_scores h ON h.carnival_round_id=cr.id AND h.horse_id=e.horse_id
 WHERE l.round_id=rd.id AND l.outcome='locked'
 GROUP BY t.id,l.captain_entry_id,l.vice_captain_entry_id
 HAVING count(ts.id)<>v_size OR count(DISTINCT e.horse_id)<>v_size
 OR count(h.horse_id)<>v_size OR count(*) FILTER(WHERE ts.selection_rule_version_id IS DISTINCT FROM cv.rule_version_id)>0
 OR count(*) FILTER(WHERE ts.is_captain AND ts.race_entry_id=l.captain_entry_id)<>1
 OR count(*) FILTER(WHERE ts.is_vice_captain AND ts.race_entry_id=l.vice_captain_entry_id)<>1
 OR sum(ts.selected_price) IS DISTINCT FROM t.salary_used::bigint
 ) THEN RAISE EXCEPTION 'Locked selections do not match scoring prerequisites'; END IF;
 IF EXISTS(SELECT 1 FROM public.player_round_scores prs LEFT JOIN public.classic_round_lockout_teams l ON l.team_id=prs.team_id AND l.round_id=rd.id
 WHERE prs.round_id=rd.id AND (l.outcome IS DISTINCT FROM 'locked' OR l.user_id IS DISTINCT FROM prs.user_id)) THEN
   RAISE EXCEPTION 'Unexpected existing score outside locked roster; review required';
 END IF;

 UPDATE public.team_selections ts SET fantasy_points=h.fantasy_points,updated_at=v_at
 FROM public.classic_round_lockout_teams l,public.race_entries e,public.versioned_round_horse_scores h
 WHERE l.round_id=rd.id AND l.outcome='locked' AND l.team_id=ts.team_id AND e.id=ts.race_entry_id
 AND h.carnival_round_id=cr.id AND h.horse_id=e.horse_id;
 -- Captain bonus only. A DNF has started and earns zero; no backup for
 -- a low score or DNF. Only a confirmed no-start activates the vice.
 WITH team_base AS (
  SELECT l.team_id,l.captain_entry_id,l.vice_captain_entry_id,
   sum(h.fantasy_points)::integer base,
   max(h.fantasy_points) FILTER(WHERE ts.is_captain) captain_pts,
   max(h.fantasy_points) FILTER(WHERE ts.is_vice_captain) vice_pts,
   max(h.availability) FILTER(WHERE ts.is_captain) captain_state,
   max(h.availability) FILTER(WHERE ts.is_vice_captain) vice_state,
   jsonb_agg(jsonb_build_object('race_entry_id',ts.race_entry_id,'horse_id',e.horse_id,
    'points',h.fantasy_points,'availability',h.availability,'result_ids',h.result_ids) ORDER BY ts.race_entry_id) inputs
  FROM public.classic_round_lockout_teams l JOIN public.team_selections ts ON ts.team_id=l.team_id
  JOIN public.race_entries e ON e.id=ts.race_entry_id
  JOIN public.versioned_round_horse_scores h ON h.carnival_round_id=cr.id AND h.horse_id=e.horse_id
  WHERE l.round_id=rd.id AND l.outcome='locked' GROUP BY l.team_id,l.captain_entry_id,l.vice_captain_entry_id
 )
 INSERT INTO public.classic_team_score_details(team_id,round_id,rule_version_id,base_points,captain_bonus,effective_captain_entry_id,
 captain_availability,vice_captain_availability,all_races_resolved,scoring_inputs,calculated_at)
 SELECT team_id,rd.id,cv.rule_version_id,base,
 (v_multiplier-1)*CASE WHEN captain_state='started' THEN captain_pts WHEN captain_state='unavailable' AND vice_state='started' THEN vice_pts ELSE 0 END,
 CASE WHEN captain_state='started' THEN captain_entry_id WHEN captain_state='unavailable' AND vice_state='started' THEN vice_captain_entry_id ELSE NULL END,
 captain_state,vice_state,v_complete,inputs,v_at FROM team_base
 ON CONFLICT(team_id) DO UPDATE SET base_points=excluded.base_points,captain_bonus=excluded.captain_bonus,
 effective_captain_entry_id=excluded.effective_captain_entry_id,captain_availability=excluded.captain_availability,
 vice_captain_availability=excluded.vice_captain_availability,all_races_resolved=excluded.all_races_resolved,scoring_inputs=excluded.scoring_inputs,calculated_at=excluded.calculated_at;

 INSERT INTO public.player_round_scores(user_id,round_id,team_id,total_points,captain_points,round_rank,salary_used,calculated_at,updated_at)
 SELECT t.user_id,rd.id,t.id,d.base_points+d.captain_bonus,d.captain_bonus,
 rank() OVER(ORDER BY d.base_points+d.captain_bonus DESC)::integer,t.salary_used,v_at,v_at
 FROM public.classic_team_score_details d JOIN public.teams t ON t.id=d.team_id
 WHERE d.round_id=rd.id AND d.calculated_at=v_at
 ON CONFLICT(user_id,round_id) DO UPDATE SET team_id=excluded.team_id,total_points=excluded.total_points,captain_points=excluded.captain_points,
 round_rank=excluded.round_rank,salary_used=excluded.salary_used,calculated_at=excluded.calculated_at,updated_at=excluded.updated_at;
 GET DIAGNOSTICS v_count=ROW_COUNT;
 IF v_count<>v_receipt.locked_count THEN RAISE EXCEPTION 'Scoring row count differs from lockout receipt'; END IF;

 -- Live overall points include locked rounds. Historical round metrics count
 -- only completed competition rounds; rank ties use standard competition rank.
 WITH totals AS (
 SELECT prs.user_id,sum(prs.total_points)::integer pts,
 count(*) FILTER(WHERE r.status='completed')::integer played,
 count(*) FILTER(WHERE r.status='completed' AND prs.round_rank=1)::integer wins,
 coalesce(max(prs.total_points) FILTER(WHERE r.status='completed'),0)::integer high,
 count(*) FILTER(WHERE r.status='completed' AND prs.round_rank<=10)::integer top10
 FROM public.player_round_scores prs JOIN public.rounds r ON r.id=prs.round_id
 WHERE r.season_id=rd.season_id AND r.status IN ('locked','completed')
 GROUP BY prs.user_id
 )
 INSERT INTO public.player_season_scores(user_id,season_id,total_points,rounds_played,round_wins,highest_round_score,top_ten_finishes,overall_rank,calculated_at,updated_at)
 SELECT user_id,rd.season_id,pts,played,wins,high,top10,rank() OVER(ORDER BY pts DESC)::integer,v_at,v_at FROM totals
 ON CONFLICT(user_id,season_id) DO UPDATE SET total_points=excluded.total_points,rounds_played=excluded.rounds_played,
 round_wins=excluded.round_wins,highest_round_score=excluded.highest_round_score,top_ten_finishes=excluded.top_ten_finishes,
 overall_rank=excluded.overall_rank,calculated_at=excluded.calculated_at,updated_at=excluded.updated_at;
 GET DIAGNOSTICS v_season_count=ROW_COUNT;
 RETURN jsonb_build_object('round_id',rd.id,'carnival_round_id',cr.id,'teams_scored',v_count,
 'season_players_ranked',v_season_count,'all_races_resolved',v_complete,'calculated_at',v_at);
END $fn$;
REVOKE ALL ON FUNCTION public.refresh_versioned_round_horse_scores(uuid),public.refresh_versioned_classic_round_scores(uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.refresh_versioned_round_horse_scores(uuid),public.refresh_versioned_classic_round_scores(uuid) TO service_role;
COMMIT;
