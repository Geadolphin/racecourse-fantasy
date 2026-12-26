-- 042 | Authenticated website-facing team APIs.
-- The caller's UUID is derived exclusively from auth.uid(), not request input.
-- Existing privileged engines retain their validation and locking; opponents
-- cannot read draft selections, trades, tokens, salary banks or private plans.
BEGIN;

CREATE FUNCTION public.require_versioned_player()
RETURNS uuid LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE u uuid:=auth.uid();
BEGIN
 IF u IS NULL OR NOT EXISTS(SELECT 1 FROM public.profiles p WHERE p.id=u) THEN
   RAISE EXCEPTION 'Sign in required' USING ERRCODE='42501';
 END IF;
 RETURN u;
END $fn$;
REVOKE ALL ON FUNCTION public.require_versioned_player() FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION public.save_my_versioned_classic_team(p_round_id uuid,p_entry_ids uuid[],p_captain_entry_id uuid,p_vice_captain_entry_id uuid,p_status text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
BEGIN
 RETURN public.save_versioned_classic_round_team(p_round_id,public.require_versioned_player(),p_entry_ids,p_captain_entry_id,p_vice_captain_entry_id,p_status);
END $fn$;

CREATE FUNCTION public.save_my_versioned_stable_team(p_round_id uuid,p_owned_price_ids uuid[],p_active_price_ids uuid[],p_captain_price_id uuid,p_vice_captain_price_id uuid,p_token text,p_status text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
BEGIN
 RETURN public.save_versioned_stable_round_plan(p_round_id,public.require_versioned_player(),p_owned_price_ids,p_active_price_ids,p_captain_price_id,p_vice_captain_price_id,p_token,p_status);
END $fn$;

CREATE FUNCTION public.undo_my_versioned_stable_trades(p_round_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
BEGIN
 RETURN public.undo_versioned_stable_round_trades(p_round_id,public.require_versioned_player());
END $fn$;

-- Read a specific competition round, not a global "current" season.
-- Own teams: current draft or locked team. Opponents: only a confirmed
-- locked/scored team, or the preceding completed round before lockout.
CREATE FUNCTION public.get_versioned_player_team(p_round_id uuid,p_player_id uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE
 caller uuid:=public.require_versioned_player(); target uuid:=coalesce(p_player_id,caller);
 rd public.rounds%ROWTYPE; shared public.carnival_rounds%ROWTYPE; cv public.carnivals%ROWTYPE;
 comp public.seasons%ROWTYPE; t public.teams%ROWTYPE; sq public.stable_squads%ROWTYPE;
 plan public.stable_round_plans%ROWTYPE; own boolean:=caller=target;
 selections jsonb; summary jsonb; name text; requested uuid:=p_round_id;
BEGIN
 SELECT * INTO STRICT rd FROM public.rounds WHERE id=p_round_id;
 SELECT * INTO STRICT comp FROM public.seasons WHERE id=rd.season_id;
 SELECT * INTO STRICT cv FROM public.carnivals WHERE id=comp.carnival_id;
 SELECT * INTO STRICT shared FROM public.carnival_rounds WHERE id=rd.carnival_round_id AND carnival_id=cv.id;
 IF NOT EXISTS(SELECT 1 FROM public.rule_versions v WHERE v.id=cv.rule_version_id AND v.status='published' AND v.code<>'2026-legacy')
 OR comp.game_mode NOT IN ('classic','stable') OR cv.lifecycle_status NOT IN ('active','archived') THEN
 RAISE EXCEPTION 'Published versioned competition required'; END IF;
 SELECT p.display_name INTO name FROM public.profiles p WHERE p.id=target;
 IF name IS NULL THEN RETURN jsonb_build_object('team',NULL,'requested_round_id',requested); END IF;
 IF NOT own AND (rd.status NOT IN ('locked','completed') OR shared.status NOT IN ('locked','completed')
 OR shared.lockout_at IS NULL OR clock_timestamp()<shared.lockout_at) THEN
   SELECT rr.* INTO rd FROM public.rounds rr JOIN public.carnival_rounds q ON q.id=rr.carnival_round_id
   WHERE rr.season_id=comp.id AND q.carnival_id=cv.id AND q.round_number<shared.round_number
   AND rr.status='completed' AND q.status='completed' AND q.lockout_at<=clock_timestamp()
   ORDER BY q.round_number DESC,rr.id LIMIT 1;
   IF NOT FOUND THEN RETURN jsonb_build_object('team',NULL,'requested_round_id',requested,'reason','no_previous_completed_round'); END IF;
 END IF;
 IF comp.game_mode='classic' THEN
   SELECT * INTO t FROM public.teams x WHERE x.round_id=rd.id AND x.user_id=target
   AND (own OR (x.status IN ('locked','scored') AND EXISTS(
     SELECT 1 FROM public.classic_round_lockout_teams l WHERE l.team_id=x.id AND l.round_id=rd.id AND l.outcome='locked')));
   IF NOT FOUND THEN RETURN jsonb_build_object('team',NULL,'requested_round_id',requested,'visible_round_id',rd.id); END IF;
   SELECT coalesce(jsonb_agg(jsonb_build_object('race_entry_id',ts.race_entry_id,'horse_id',e.horse_id,
   'name',h.name,'silks_url',h.silks_url,'is_captain',ts.is_captain,'is_vice_captain',ts.is_vice_captain,
   'selected_price',CASE WHEN own THEN ts.selected_price ELSE NULL END,'fantasy_points',ts.fantasy_points)
   ORDER BY ts.is_captain DESC,ts.is_vice_captain DESC,h.name,ts.id),'[]'::jsonb) INTO selections
   FROM public.team_selections ts JOIN public.race_entries e ON e.id=ts.race_entry_id
   JOIN public.horses h ON h.id=e.horse_id WHERE ts.team_id=t.id;
   SELECT jsonb_build_object('round_points',prs.total_points,'round_rank',prs.round_rank) INTO summary
   FROM public.player_round_scores prs WHERE prs.round_id=rd.id AND prs.user_id=target;
   summary:=coalesce(summary,'{}'::jsonb)||coalesce((SELECT jsonb_build_object('overall_points',ps.total_points,'overall_rank',ps.overall_rank)
     FROM public.player_season_scores ps WHERE ps.season_id=comp.id AND ps.user_id=target),'{}'::jsonb);
   RETURN jsonb_build_object('requested_round_id',requested,'visible_round_id',rd.id,'mode','classic','is_own_team',own,
     'display_name',name,'team',jsonb_build_object('id',t.id,'name',t.team_name,'status',t.status,'selections',selections,
     'salary_cap',CASE WHEN own THEN t.salary_cap ELSE NULL END,'salary_used',CASE WHEN own THEN t.salary_used ELSE NULL END),'scores',summary);
 END IF;
 SELECT * INTO sq FROM public.stable_squads s WHERE s.season_id=comp.id AND s.user_id=target;
 IF NOT FOUND THEN RETURN jsonb_build_object('team',NULL,'requested_round_id',requested,'visible_round_id',rd.id); END IF;
 SELECT * INTO plan FROM public.stable_round_plans p WHERE p.squad_id=sq.id AND p.round_id=rd.id
 AND p.rule_version_id=cv.rule_version_id AND (own OR p.committed_at IS NOT NULL);
 IF NOT FOUND THEN RETURN jsonb_build_object('team',NULL,'requested_round_id',requested,'visible_round_id',rd.id); END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_object('participant_price_id',p.id,'participant_type',p.participant_type,
 'participant_id',coalesce(p.horse_id,p.jockey_id,p.trainer_id),'name',coalesce(h.name,j.name,tr.name),'silks_url',h.silks_url,
 'is_active',p.id=ANY(plan.active_price_ids),'is_captain',p.id=plan.captain_price_id,'is_vice_captain',p.id=plan.vice_captain_price_id)
 ORDER BY p.participant_type,(p.id=ANY(plan.active_price_ids)) DESC,coalesce(h.name,j.name,tr.name),p.id),'[]'::jsonb) INTO selections
 FROM public.carnival_participant_prices p LEFT JOIN public.horses h ON h.id=p.horse_id
 LEFT JOIN public.jockeys j ON j.id=p.jockey_id LEFT JOIN public.trainers tr ON tr.id=p.trainer_id
 WHERE p.carnival_id=cv.id AND p.id=ANY(plan.owned_price_ids);
 SELECT jsonb_build_object('round_points',rs.total_points,'round_rank',rs.round_rank) INTO summary
 FROM public.stable_round_scores rs WHERE rs.round_id=rd.id AND rs.squad_id=sq.id;
 summary:=coalesce(summary,'{}'::jsonb)||coalesce((SELECT jsonb_build_object('overall_points',ss.total_points,'overall_rank',ss.overall_rank)
 FROM public.stable_season_scores ss WHERE ss.season_id=comp.id AND ss.squad_id=sq.id),'{}'::jsonb);
 RETURN jsonb_build_object('requested_round_id',requested,'visible_round_id',rd.id,'mode','stable','is_own_team',own,
 'display_name',name,'team',jsonb_build_object('id',sq.id,'lineup_id',plan.lineup_id,'committed',plan.committed_at IS NOT NULL,
 'selections',selections,'private_plan',CASE WHEN own THEN to_jsonb(plan) ELSE NULL END),'scores',summary);
END $fn$;

REVOKE ALL ON FUNCTION public.save_my_versioned_classic_team(uuid,uuid[],uuid,uuid,text),
 public.save_my_versioned_stable_team(uuid,uuid[],uuid[],uuid,uuid,text,text),
 public.undo_my_versioned_stable_trades(uuid),
 public.get_versioned_player_team(uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.save_my_versioned_classic_team(uuid,uuid[],uuid,uuid,text),
 public.save_my_versioned_stable_team(uuid,uuid[],uuid[],uuid,uuid,text,text),
 public.undo_my_versioned_stable_trades(uuid),
 public.get_versioned_player_team(uuid,uuid) TO authenticated;
COMMIT;
