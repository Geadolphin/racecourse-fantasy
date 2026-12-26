-- 043 | Website read APIs: participant statistics, historic ownership,
-- standings and private manager history. No writes to 2026 data.
BEGIN;

CREATE FUNCTION public.require_versioned_competition(p_season_id uuid)
RETURNS public.seasons LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE s public.seasons%ROWTYPE;
BEGIN
 PERFORM public.require_versioned_player();
 SELECT x.* INTO STRICT s FROM public.seasons x JOIN public.carnivals c ON c.id=x.carnival_id
 JOIN public.rule_versions v ON v.id=c.rule_version_id
 WHERE x.id=p_season_id AND x.game_mode IN ('classic','stable')
 AND c.lifecycle_status IN ('active','archived') AND v.status='published' AND v.code<>'2026-legacy';
 RETURN s;
END $fn$;
REVOKE ALL ON FUNCTION public.require_versioned_competition(uuid) FROM PUBLIC,anon,authenticated,service_role;

-- Shared private relations: only actually locked, matching competition rounds.
CREATE FUNCTION public.versioned_visible_competition_rounds(p_season_id uuid)
RETURNS TABLE(round_id uuid,carnival_round_id uuid,round_number integer,round_status text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=''
AS $fn$
 SELECT r.id,q.id,q.round_number,r.status FROM public.rounds r
 JOIN public.seasons s ON s.id=r.season_id
 JOIN public.carnival_rounds q ON q.id=r.carnival_round_id AND q.carnival_id=s.carnival_id
 JOIN public.carnivals c ON c.id=q.carnival_id
 WHERE r.season_id=p_season_id AND r.status IN ('locked','completed')
 AND q.status IN ('locked','completed') AND q.lockout_at<=now()
 AND ((s.game_mode='classic' AND EXISTS(SELECT 1 FROM public.classic_round_lockout_runs l
  WHERE l.round_id=r.id AND l.carnival_round_id=q.id AND l.rule_version_id=c.rule_version_id))
 OR (s.game_mode='stable' AND EXISTS(SELECT 1 FROM public.stable_round_lockout_runs l
  WHERE l.round_id=r.id AND l.carnival_round_id=q.id AND l.rule_version_id=c.rule_version_id)))
$fn$;
REVOKE ALL ON FUNCTION public.versioned_visible_competition_rounds(uuid) FROM PUBLIC,anon,authenticated,service_role;

-- The frozen ownership/lockout records are the source of historical counts.
-- Classic counts one owner per horse, Stable includes active and bench.
CREATE FUNCTION public.versioned_round_ownership(p_season_id uuid,p_round_id uuid)
RETURNS TABLE(participant_price_id uuid,owners bigint,submitted_teams bigint)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=''
AS $fn$
 WITH eligible AS (
 SELECT s.game_mode,s.carnival_id,v.round_id,c.rule_version_id
 FROM public.seasons s JOIN public.versioned_visible_competition_rounds(p_season_id) v ON v.round_id=p_round_id
 JOIN public.carnivals c ON c.id=s.carnival_id WHERE s.id=p_season_id
 ), classic AS (
 SELECT l.team_id,ts.race_entry_id FROM eligible e JOIN public.classic_round_lockout_teams l ON l.round_id=e.round_id AND l.outcome='locked'
 LEFT JOIN public.team_selections ts ON ts.team_id=l.team_id AND ts.selection_rule_version_id=e.rule_version_id
 WHERE e.game_mode='classic'
 ), stable AS (
 SELECT o.squad_id,o.members FROM eligible e JOIN public.stable_round_ownership_snapshots o ON o.round_id=e.round_id
 AND o.season_id=p_season_id AND o.rule_version_id=e.rule_version_id AND o.frozen_at IS NOT NULL
 WHERE e.game_mode='stable'
 ), counted AS (
 SELECT p.id,count(DISTINCT a.team_id) n FROM classic a JOIN public.race_entries re ON re.id=a.race_entry_id
 JOIN eligible e ON true JOIN public.carnival_participant_prices p ON p.carnival_id=e.carnival_id AND p.horse_id=re.horse_id GROUP BY p.id
 UNION ALL
 SELECT p.id,count(DISTINCT st.squad_id) FROM stable st CROSS JOIN LATERAL jsonb_array_elements(st.members) m
 JOIN eligible e ON true JOIN public.carnival_participant_prices p ON p.id=(m->>'participant_price_id')::uuid AND p.carnival_id=e.carnival_id GROUP BY p.id
 ), denominator AS (
 SELECT CASE WHEN e.game_mode='classic' THEN (SELECT count(DISTINCT team_id) FROM classic)
 ELSE (SELECT count(DISTINCT squad_id) FROM stable) END n FROM eligible e
 )
 SELECT p.id,coalesce(z.n,0),d.n FROM eligible e JOIN public.carnival_participant_prices p ON p.carnival_id=e.carnival_id
 CROSS JOIN denominator d LEFT JOIN counted z ON z.id=p.id WHERE e.game_mode='stable' OR p.participant_type='horse'
$fn$;
REVOKE ALL ON FUNCTION public.versioned_round_ownership(uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION public.get_versioned_participant_stats(p_season_id uuid,p_kind text DEFAULT NULL,p_show_projections boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE s public.seasons%ROWTYPE:=public.require_versioned_competition(p_season_id);
 c public.carnivals%ROWTYPE; latest uuid; latest_shared uuid; latest_priced uuid; allow_projection boolean; output jsonb;
BEGIN
 IF p_kind IS NOT NULL AND p_kind NOT IN ('horse','jockey','trainer') THEN RAISE EXCEPTION 'Unknown participant type'; END IF;
 SELECT * INTO STRICT c FROM public.carnivals WHERE id=s.carnival_id;
 SELECT round_id,carnival_round_id INTO latest,latest_shared FROM public.versioned_visible_competition_rounds(s.id)
 ORDER BY round_number DESC LIMIT 1;
 SELECT v.carnival_round_id INTO latest_priced FROM public.versioned_visible_competition_rounds(s.id) v
 JOIN public.carnival_round_pricing_runs pr ON pr.carnival_round_id=v.carnival_round_id AND pr.rule_version_id=c.rule_version_id
 WHERE v.round_status='completed' ORDER BY v.round_number DESC LIMIT 1;
 allow_projection:=coalesce(p_show_projections,false) AND c.lifecycle_status='active' AND (
 coalesce((SELECT bool_or(show_projected_scores) FROM public.site_settings),false)
 OR EXISTS(SELECT 1 FROM public.profiles p WHERE p.id=auth.uid() AND (p.projection_access_early OR p.is_admin)));
 WITH visible AS MATERIALIZED (SELECT * FROM public.versioned_visible_competition_rounds(s.id)),
 people AS MATERIALIZED (
 SELECT p.*,coalesce(h.name,j.name,t.name) label,h.silks_url
 FROM public.carnival_participant_prices p LEFT JOIN public.horses h ON h.id=p.horse_id
 LEFT JOIN public.jockeys j ON j.id=p.jockey_id LEFT JOIN public.trainers t ON t.id=p.trainer_id
 WHERE p.carnival_id=c.id AND (s.game_mode='stable' OR p.participant_type='horse')
 AND (p_kind IS NULL OR p.participant_type=p_kind)
 ), scores AS (
 SELECT p.id,v.carnival_round_id,v.round_number,h.fantasy_points,h.availability
 FROM people p JOIN public.versioned_round_horse_scores h ON h.horse_id=p.horse_id AND h.rule_version_id=c.rule_version_id
 JOIN visible v ON v.carnival_round_id=h.carnival_round_id WHERE s.game_mode='classic'
 UNION ALL
 SELECT p.id,v.carnival_round_id,v.round_number,h.fantasy_points,h.availability
 FROM people p JOIN public.versioned_stable_participant_scores h ON h.participant_price_id=p.id AND h.rule_version_id=c.rule_version_id
 JOIN visible v ON v.carnival_round_id=h.carnival_round_id WHERE s.game_mode='stable'
 ), active_scores AS (
 SELECT *,row_number() OVER(PARTITION BY id ORDER BY round_number DESC) rn FROM scores WHERE availability='started'
 ), agg AS (
 SELECT id,count(*) n,sum(fantasy_points) pts,avg(fantasy_points) av,
 avg(fantasy_points) FILTER(WHERE rn<=3) av3,avg(fantasy_points) FILTER(WHERE rn<=5) av5 FROM active_scores GROUP BY id
 ), projected AS (
 SELECT e.horse_id,max(e.projected_points) points
 FROM public.race_entries e JOIN public.races r ON r.id=e.race_id
 JOIN public.carnival_rounds q ON q.id=r.carnival_round_id
 WHERE allow_projection AND q.carnival_id=c.id AND q.status IN ('open','locked')
 AND r.status='scheduled' AND r.scheduled_start>now() AND e.entry_status='runner' AND NOT e.is_emergency
 AND EXISTS(SELECT 1 FROM public.race_projection_refreshes pr WHERE pr.race_id=r.id
 AND pr.rule_version_id=c.rule_version_id AND pr.calculated_at=e.projection_calculated_at)
 GROUP BY e.horse_id
 )
 SELECT coalesce(jsonb_agg(jsonb_build_object('participant_price_id',p.id,'participant_id',coalesce(p.horse_id,p.jockey_id,p.trainer_id),
 'participant_type',p.participant_type,'name',p.label,'silks_url',p.silks_url,'current_price',p.current_price,
 'opening_price',p.opening_price,'total_price_change',p.current_price-p.opening_price,
 'last_round_points',last_score.fantasy_points,'last_round_price_change',CASE WHEN latest_priced IS NULL THEN NULL ELSE coalesce(ph.price_change,0) END,
 'active_rounds',coalesce(a.n,0),'total_points',coalesce(a.pts,0),'average',round(a.av,2),'average_3',round(a.av3,2),'average_5',round(a.av5,2),
 'points_per_100k',round(a.av*100000/p.current_price,2),
 'ownership_percent',round(100.0*o.owners/nullif(o.submitted_teams,0),2),'ownership_teams',o.submitted_teams,
 'break_even',CASE WHEN allow_projection THEN p.break_even END,
 'projected_points',CASE WHEN allow_projection THEN proj.points END,
 'projected_price_change',CASE WHEN allow_projection AND proj.points IS NOT NULL THEN p.projected_price_change END)
 ORDER BY p.participant_type,p.label,p.id),'[]'::jsonb) INTO output
 FROM people p LEFT JOIN agg a ON a.id=p.id
 LEFT JOIN scores last_score ON last_score.id=p.id AND last_score.carnival_round_id=latest_shared
 LEFT JOIN public.participant_price_history ph ON ph.participant_price_id=p.id AND ph.carnival_round_id=latest_priced AND ph.rule_version_id=c.rule_version_id
 LEFT JOIN public.versioned_round_ownership(s.id,latest) o ON o.participant_price_id=p.id
 LEFT JOIN projected proj ON proj.horse_id=p.horse_id;
 RETURN jsonb_build_object('season_id',s.id,'mode',s.game_mode,'ownership_round_id',latest,'last_priced_round_id',latest_priced,
 'projections_visible',allow_projection,'participants',output);
END $fn$;

CREATE FUNCTION public.get_versioned_participant_history(p_season_id uuid,p_participant_price_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE s public.seasons%ROWTYPE:=public.require_versioned_competition(p_season_id);
 p public.carnival_participant_prices%ROWTYPE; v_rule uuid; output jsonb;
BEGIN
 SELECT * INTO STRICT p FROM public.carnival_participant_prices x WHERE x.id=p_participant_price_id AND x.carnival_id=s.carnival_id
 AND (s.game_mode='stable' OR x.participant_type='horse');
 SELECT rule_version_id INTO STRICT v_rule FROM public.carnivals WHERE id=s.carnival_id;
 WITH visible AS MATERIALIZED (SELECT * FROM public.versioned_visible_competition_rounds(s.id))
 SELECT coalesce(jsonb_agg(jsonb_build_object('round_id',v.round_id,'round_number',v.round_number,
 'points',CASE WHEN s.game_mode='classic' THEN hs.fantasy_points ELSE st.fantasy_points END,
 'availability',CASE WHEN s.game_mode='classic' THEN hs.availability ELSE st.availability END,
 'price_before',ph.price_before,'price_after',ph.price_after,'price_change',ph.price_change,
 'ownership_percent',round(100.0*o.owners/nullif(o.submitted_teams,0),2)) ORDER BY v.round_number),'[]'::jsonb) INTO output
 FROM visible v LEFT JOIN public.versioned_round_horse_scores hs ON s.game_mode='classic' AND hs.carnival_round_id=v.carnival_round_id
 AND hs.horse_id=p.horse_id AND hs.rule_version_id=v_rule
 LEFT JOIN public.versioned_stable_participant_scores st ON s.game_mode='stable' AND st.carnival_round_id=v.carnival_round_id AND st.participant_price_id=p.id AND st.rule_version_id=v_rule
 LEFT JOIN public.participant_price_history ph ON ph.carnival_round_id=v.carnival_round_id AND ph.participant_price_id=p.id AND ph.rule_version_id=v_rule
 LEFT JOIN LATERAL public.versioned_round_ownership(s.id,v.round_id) o ON o.participant_price_id=p.id;
 RETURN jsonb_build_object('participant_price_id',p.id,'rounds',output);
END $fn$;

-- Common score source for public and future private league standings.
CREATE FUNCTION public.versioned_competition_score_rows(p_season_id uuid)
RETURNS TABLE(user_id uuid,round_id uuid,round_number integer,round_status text,points numeric,team_name text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=''
AS $fn$
 SELECT p.user_id,v.round_id,v.round_number,v.round_status,p.total_points::numeric,t.team_name
 FROM public.versioned_visible_competition_rounds(p_season_id) v JOIN public.player_round_scores p ON p.round_id=v.round_id
 JOIN public.teams t ON t.id=p.team_id AND t.round_id=v.round_id AND t.user_id=p.user_id
 JOIN public.classic_round_lockout_teams l ON l.team_id=t.id AND l.round_id=v.round_id AND l.outcome='locked'
 WHERE EXISTS(SELECT 1 FROM public.seasons s WHERE s.id=p_season_id AND s.game_mode='classic')
 UNION ALL
 SELECT sq.user_id,v.round_id,v.round_number,v.round_status,p.total_points::numeric,pr.display_name
 FROM public.versioned_visible_competition_rounds(p_season_id) v JOIN public.stable_round_scores p ON p.round_id=v.round_id
 JOIN public.stable_squads sq ON sq.id=p.squad_id AND sq.season_id=p_season_id
 JOIN public.profiles pr ON pr.id=sq.user_id
 JOIN public.stable_round_plans pl ON pl.squad_id=sq.id AND pl.round_id=v.round_id AND pl.committed_at IS NOT NULL
 WHERE EXISTS(SELECT 1 FROM public.seasons s WHERE s.id=p_season_id AND s.game_mode='stable')
$fn$;
REVOKE ALL ON FUNCTION public.versioned_competition_score_rows(uuid) FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION public.get_versioned_competition_leaderboard(p_season_id uuid,p_round_id uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE s public.seasons%ROWTYPE:=public.require_versioned_competition(p_season_id); n integer; latest uuid; data jsonb;
BEGIN
 SELECT v.round_id,v.round_number INTO latest,n FROM public.versioned_visible_competition_rounds(s.id) v
 WHERE p_round_id IS NULL OR v.round_id=p_round_id ORDER BY v.round_number DESC LIMIT 1;
 IF p_round_id IS NOT NULL AND latest IS NULL THEN RAISE EXCEPTION 'Round is not visible in this competition'; END IF;
 WITH scores AS MATERIALIZED (SELECT * FROM public.versioned_competition_score_rows(s.id) WHERE round_number<=n),
 totals AS (SELECT user_id,sum(points) total_points,count(*) FILTER(WHERE round_status='completed') played,
 (array_agg(team_name ORDER BY round_number DESC))[1] team_name FROM scores GROUP BY user_id),
 ranked AS (SELECT *,rank() OVER(ORDER BY total_points DESC) overall_rank FROM totals),
 previous AS (SELECT user_id,rank() OVER(ORDER BY sum(points) DESC) previous_rank FROM scores WHERE round_number<n GROUP BY user_id),
 current_round AS (SELECT user_id,points,rank() OVER(ORDER BY points DESC) round_rank FROM scores WHERE round_number=n)
 SELECT coalesce(jsonb_agg(jsonb_build_object('user_id',a.user_id,'display_name',p.display_name,'team_name',a.team_name,
 'total_points',a.total_points,'overall_rank',a.overall_rank,'rounds_played',a.played,
 'rank_change',b.previous_rank-a.overall_rank,'round_points',r.points,'round_rank',r.round_rank)
 ORDER BY a.overall_rank,p.display_name,a.user_id),'[]'::jsonb) INTO data
 FROM ranked a JOIN public.profiles p ON p.id=a.user_id LEFT JOIN previous b ON b.user_id=a.user_id LEFT JOIN current_round r ON r.user_id=a.user_id;
 RETURN jsonb_build_object('season_id',s.id,'mode',s.game_mode,'round_id',latest,'standings',data);
END $fn$;

CREATE FUNCTION public.get_my_versioned_manager_statistics(p_season_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE s public.seasons%ROWTYPE:=public.require_versioned_competition(p_season_id);
 u uuid:=auth.uid(); output jsonb; caps jsonb; trades jsonb;
BEGIN
 WITH all_scores AS MATERIALIZED (SELECT * FROM public.versioned_competition_score_rows(s.id)),
 ranked AS (SELECT *,rank() OVER(PARTITION BY round_id ORDER BY points DESC) round_rank FROM all_scores),
 own_scores AS (SELECT * FROM ranked WHERE user_id=u),
 cumulative AS (
 SELECT v.round_id,v.round_number,a.user_id,sum(a.points) cumulative_points FROM public.versioned_visible_competition_rounds(s.id) v
 JOIN all_scores a ON a.round_number<=v.round_number GROUP BY v.round_id,v.round_number,a.user_id
 ), overall AS (SELECT *,rank() OVER(PARTITION BY round_id ORDER BY cumulative_points DESC) overall_rank FROM cumulative)
 SELECT jsonb_build_object('total_points',coalesce(sum(m.points),0),'average_round_points',round(avg(m.points) FILTER(WHERE m.round_status='completed'),2),
 'highest_round_points',max(m.points) FILTER(WHERE m.round_status='completed'),'lowest_round_points',min(m.points) FILTER(WHERE m.round_status='completed'),
 'best_round_rank',min(m.round_rank) FILTER(WHERE m.round_status='completed'),'round_wins',count(*) FILTER(WHERE m.round_rank=1 AND m.round_status='completed'),
 'rounds_played',count(*) FILTER(WHERE m.round_status='completed'),'rounds',coalesce(jsonb_agg(jsonb_build_object(
 'round_id',m.round_id,'round_number',m.round_number,'points',m.points,'round_rank',m.round_rank,'overall_rank',o.overall_rank,
 'overall_points',o.cumulative_points) ORDER BY m.round_number),'[]'::jsonb))
 INTO output FROM own_scores m JOIN overall o ON o.round_id=m.round_id AND o.user_id=u;
 SELECT coalesce(jsonb_agg(jsonb_build_object('round_id',h.round_id,'round_number',v.round_number,'salary_cap_before',h.salary_cap_before,
 'salary_cap_after',h.salary_cap_after,'net_price_change',h.net_price_change) ORDER BY v.round_number),'[]'::jsonb)
 INTO caps FROM (
 SELECT round_id,salary_cap_before,salary_cap_after,net_price_change FROM public.classic_salary_cap_history WHERE season_id=s.id AND user_id=u AND s.game_mode='classic'
 UNION ALL SELECT round_id,salary_cap_before,salary_cap_after,net_price_change FROM public.stable_salary_cap_history WHERE season_id=s.id AND user_id=u AND s.game_mode='stable'
 ) h JOIN public.versioned_visible_competition_rounds(s.id) v ON v.round_id=h.round_id;
 IF s.game_mode='stable' THEN
 SELECT coalesce(jsonb_agg(jsonb_build_object('round_id',p.round_id,'round_number',v.round_number,'net_trades',p.net_trades,
 'trade_penalty',p.trade_penalty,'token',p.token) ORDER BY v.round_number),'[]'::jsonb) INTO trades
 FROM public.stable_round_plans p JOIN public.stable_squads sq ON sq.id=p.squad_id AND sq.season_id=s.id AND sq.user_id=u
 JOIN public.versioned_visible_competition_rounds(s.id) v ON v.round_id=p.round_id WHERE p.committed_at IS NOT NULL;
 END IF;
 RETURN output||jsonb_build_object('season_id',s.id,'mode',s.game_mode,'salary_cap_history',caps,'trade_history',trades);
END $fn$;

REVOKE ALL ON FUNCTION public.get_versioned_participant_stats(uuid,text,boolean),
 public.get_versioned_participant_history(uuid,uuid),public.get_versioned_competition_leaderboard(uuid,uuid),
 public.get_my_versioned_manager_statistics(uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_versioned_participant_stats(uuid,text,boolean),
 public.get_versioned_participant_history(uuid,uuid),public.get_versioned_competition_leaderboard(uuid,uuid),
 public.get_my_versioned_manager_statistics(uuid) TO authenticated;
COMMIT;
