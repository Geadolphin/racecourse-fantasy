-- 037 | Stable scoring, emergency substitutions, captain/VC, Surge and rankings.
-- No mutations of historical scores on installation; no automatic execution.
BEGIN;
CREATE TABLE public.versioned_stable_participant_scores (
 carnival_round_id uuid NOT NULL REFERENCES public.carnival_rounds(id) ON DELETE RESTRICT,
 participant_price_id uuid NOT NULL REFERENCES public.carnival_participant_prices(id) ON DELETE RESTRICT,
 rule_version_id uuid NOT NULL REFERENCES public.rule_versions(id) ON DELETE RESTRICT,
 participant_type text NOT NULL CHECK(participant_type IN ('horse','jockey','trainer')),
 availability text NOT NULL CHECK(availability IN ('started','pending','unavailable')),
 fantasy_points integer NOT NULL CHECK(fantasy_points>=0),
 result_ids uuid[] NOT NULL, calculated_at timestamptz NOT NULL,
 PRIMARY KEY(carnival_round_id,participant_price_id),
 CHECK(availability='started' OR fantasy_points=0)
);
CREATE TABLE public.stable_round_score_details (
 squad_id uuid NOT NULL REFERENCES public.stable_squads(id) ON DELETE RESTRICT,
 round_id uuid NOT NULL REFERENCES public.rounds(id) ON DELETE RESTRICT,
 lineup_id uuid NOT NULL UNIQUE REFERENCES public.stable_round_lineups(id) ON DELETE RESTRICT,
 rule_version_id uuid NOT NULL REFERENCES public.rule_versions(id) ON DELETE RESTRICT,
 horse_points integer NOT NULL CHECK(horse_points>=0),
 jockey_points integer NOT NULL CHECK(jockey_points>=0),
 trainer_points integer NOT NULL CHECK(trainer_points>=0),
 captain_bonus integer NOT NULL CHECK(captain_bonus>=0),
 effective_captain_price_id uuid REFERENCES public.carnival_participant_prices(id) ON DELETE RESTRICT,
 captain_multiplier integer NOT NULL CHECK(captain_multiplier>=1),
 trade_penalty integer NOT NULL CHECK(trade_penalty>=0),
 total_points integer NOT NULL,
 token text NOT NULL CHECK(token IN ('none','reload','surge')),
 all_races_resolved boolean NOT NULL,
 scoring_inputs jsonb NOT NULL,
 substitutions jsonb NOT NULL,
 calculated_at timestamptz NOT NULL,
 PRIMARY KEY(squad_id,round_id),
 CHECK(total_points=horse_points+jockey_points+trainer_points+captain_bonus-trade_penalty)
);
CREATE INDEX stable_round_score_details_round_idx ON public.stable_round_score_details(round_id);
ALTER TABLE public.versioned_stable_participant_scores ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.stable_round_score_details ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.versioned_stable_participant_scores,public.stable_round_score_details FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT ON public.versioned_stable_participant_scores,public.stable_round_score_details TO service_role;

-- Excess-trade deductions may make a NEW round/season score negative.
-- Preserve the non-negative constraint for legacy score records.
ALTER TABLE public.stable_round_scores ADD COLUMN score_rule_version_id uuid REFERENCES public.rule_versions(id) ON DELETE RESTRICT;
ALTER TABLE public.stable_round_scores DROP CONSTRAINT stable_round_scores_points_valid;
ALTER TABLE public.stable_round_scores ADD CONSTRAINT stable_round_scores_points_valid
 CHECK(horse_points>=0 AND captain_bonus>=0 AND jockey_points>=0 AND trainer_points>=0
 AND (score_rule_version_id IS NOT NULL OR total_points>=0));
ALTER TABLE public.stable_season_scores ADD COLUMN score_rule_version_id uuid REFERENCES public.rule_versions(id) ON DELETE RESTRICT;
ALTER TABLE public.stable_season_scores DROP CONSTRAINT stable_season_scores_points_valid;
ALTER TABLE public.stable_season_scores ADD CONSTRAINT stable_season_scores_points_valid
 CHECK(score_rule_version_id IS NOT NULL OR total_points>=0);

-- A deterministic, pure scoring helper; inputs must come from frozen ownership
-- and validated official results in the server-side refresh function.
CREATE FUNCTION public.calculate_versioned_stable_lineup_points(
 p_members jsonb,p_complete boolean,p_multiplier integer,p_trade_penalty integer
) RETURNS jsonb LANGUAGE plpgsql IMMUTABLE SECURITY INVOKER SET search_path=''
AS $fn$
DECLARE v_result jsonb;
BEGIN
 IF p_complete IS NULL OR p_multiplier IS NULL OR p_multiplier<1 OR p_trade_penalty IS NULL OR p_trade_penalty<0
 OR jsonb_typeof(p_members) IS DISTINCT FROM 'array' OR jsonb_array_length(p_members)=0 THEN
   RAISE EXCEPTION 'Invalid Stable scoring inputs';
 END IF;
 IF EXISTS(SELECT 1 FROM jsonb_to_recordset(p_members) m(price_id uuid,kind text,role text,availability text,points integer,captain boolean,vice boolean)
 WHERE price_id IS NULL OR kind IS NULL OR kind NOT IN ('horse','jockey','trainer') OR role IS NULL OR role NOT IN (kind||'_start',kind||'_bench')
 OR availability IS NULL OR availability NOT IN ('pending','started','unavailable') OR points IS NULL OR points<0
 OR (availability<>'started' AND points<>0) OR (p_complete AND availability='pending') OR captain IS NULL OR vice IS NULL
 OR (captain AND vice) OR ((captain OR vice) AND role<>'horse_start')) THEN RAISE EXCEPTION 'Invalid Stable scoring member'; END IF;
 IF (SELECT count(DISTINCT price_id) FROM jsonb_to_recordset(p_members) m(price_id uuid))<>jsonb_array_length(p_members)
 OR (SELECT count(*) FROM jsonb_to_recordset(p_members) m(captain boolean) WHERE captain)<>1
 OR (SELECT count(*) FROM jsonb_to_recordset(p_members) m(vice boolean) WHERE vice)<>1 THEN RAISE EXCEPTION 'Duplicate member or invalid captain/vice'; END IF;
 WITH members AS (
 SELECT * FROM jsonb_to_recordset(p_members) m(price_id uuid,kind text,role text,availability text,points integer,captain boolean,vice boolean)
 ), missing AS (
 SELECT *,row_number() OVER(PARTITION BY kind ORDER BY price_id) ix FROM members WHERE role=kind||'_start' AND availability='unavailable' AND p_complete
 ), bench AS (
 SELECT *,row_number() OVER(PARTITION BY kind ORDER BY points,price_id) ix FROM members WHERE role=kind||'_bench' AND availability='started' AND p_complete
 ), subs AS (
 SELECT a.kind,a.price_id replaced_price_id,b.price_id emergency_price_id,b.points
 FROM missing a JOIN bench b USING(kind,ix)
 ), counted AS (
 SELECT kind,points FROM members WHERE role=kind||'_start' UNION ALL SELECT kind,points FROM subs
 ), bases AS (
 SELECT coalesce(sum(points) FILTER(WHERE kind='horse'),0)::integer hp,
 coalesce(sum(points) FILTER(WHERE kind='jockey'),0)::integer jp,
 coalesce(sum(points) FILTER(WHERE kind='trainer'),0)::integer tp FROM counted
 ), cap AS (
 SELECT price_id,points FROM members WHERE captain AND availability='started'
 UNION ALL SELECT price_id,points FROM members WHERE vice AND availability='started'
 AND EXISTS(SELECT 1 FROM members WHERE captain AND availability='unavailable')
 ), combined AS (
 SELECT b.*,c.price_id AS actual_captain,coalesce(c.points,0)*(p_multiplier-1) AS bonus FROM bases b LEFT JOIN cap c ON true
 )
 SELECT jsonb_build_object('horse_points',hp,'jockey_points',jp,'trainer_points',tp,'captain_bonus',bonus,
 'effective_captain_price_id',actual_captain,'captain_multiplier',p_multiplier,'trade_penalty',p_trade_penalty,
 'total_points',hp+jp+tp+bonus-p_trade_penalty,'all_races_resolved',p_complete,
 'substitutions',coalesce((SELECT jsonb_agg(to_jsonb(s) ORDER BY kind,replaced_price_id) FROM subs s),'[]'::jsonb))
 INTO v_result FROM combined;
 RETURN v_result;
END $fn$;
REVOKE ALL ON FUNCTION public.calculate_versioned_stable_lineup_points(jsonb,boolean,integer,integer) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.calculate_versioned_stable_lineup_points(jsonb,boolean,integer,integer) TO service_role;

CREATE FUNCTION public.refresh_versioned_stable_round_scores(p_round_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE cv public.carnivals%ROWTYPE; cr public.carnival_rounds%ROWTYPE; rd public.rounds%ROWTYPE;
 receipt public.stable_round_lockout_runs%ROWTYPE; plan public.stable_round_plans%ROWTYPE;
 own public.stable_round_ownership_snapshots%ROWTYPE; ln public.stable_round_lineups%ROWTYPE;
 shared jsonb; cfg jsonb; inputs jsonb; score jsonb; complete boolean; at_time timestamptz;
 v_carnival uuid;v_shared uuid;v_n integer:=0;v_count integer;v_season_count integer; k text; v_multiplier integer;
BEGIN
 SELECT s.carnival_id,r.carnival_round_id INTO STRICT v_carnival,v_shared FROM public.rounds r
 JOIN public.seasons s ON s.id=r.season_id WHERE r.id=p_round_id AND s.game_mode='stable';
 SELECT * INTO STRICT cv FROM public.carnivals WHERE id=v_carnival FOR UPDATE;
 SELECT * INTO STRICT cr FROM public.carnival_rounds WHERE id=v_shared AND carnival_id=cv.id FOR UPDATE;
 SELECT * INTO STRICT rd FROM public.rounds WHERE id=p_round_id FOR UPDATE;
 SELECT * INTO STRICT receipt FROM public.stable_round_lockout_runs WHERE round_id=rd.id;
 IF rd.status NOT IN ('locked','completed') OR receipt.rule_version_id<>cv.rule_version_id OR receipt.carnival_round_id<>cr.id
 OR receipt.lockout_at IS DISTINCT FROM cr.lockout_at THEN RAISE EXCEPTION 'Valid Stable lockout required'; END IF;
 shared:=public.refresh_versioned_round_horse_scores(cr.id);
 complete:=(shared->>'all_races_resolved')::boolean; at_time:=(shared->>'calculated_at')::timestamptz;
 IF rd.status='completed' AND NOT complete THEN RAISE EXCEPTION 'Completed round has unresolved races'; END IF;
 SELECT settings INTO STRICT cfg FROM public.versioned_competition_settings WHERE rule_version_id=cv.rule_version_id AND game_mode='stable';
 IF (cfg->>'captain_multiplier')::integer IS NULL OR (cfg->>'captain_multiplier')::integer<1 OR
 (cfg->>'surge_multiplier')::integer IS NULL OR (cfg->>'surge_multiplier')::integer<(cfg->>'captain_multiplier')::integer THEN RAISE EXCEPTION 'Invalid Stable multiplier rules'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.carnival_round_price_snapshots WHERE carnival_round_id=cr.id AND rule_version_id=cv.rule_version_id AND frozen_at IS NOT NULL) THEN
   RAISE EXCEPTION 'Frozen round prices required';
 END IF;
 -- Do not silently lose a jockey/trainer's points due to incomplete identity mappings.
 IF EXISTS(SELECT 1 FROM public.races r JOIN public.race_entries e ON e.race_id=r.id JOIN public.race_results rr ON rr.race_entry_id=e.id AND rr.is_official
 WHERE r.carnival_round_id=cr.id AND r.status='official' AND rr.result_status IN ('finished','non_finisher')
 AND EXISTS(SELECT 1 FROM (VALUES('horse',e.horse_id),('jockey',e.jockey_id),('trainer',e.trainer_id)) x(kind,pid)
 WHERE x.pid IS NULL OR NOT EXISTS(SELECT 1 FROM public.carnival_participant_prices p JOIN public.carnival_round_participant_price_snapshots ps ON ps.participant_price_id=p.id AND ps.carnival_round_id=cr.id
 WHERE p.carnival_id=cv.id AND p.participant_type=x.kind AND coalesce(p.horse_id,p.jockey_id,p.trainer_id)=x.pid))) THEN RAISE EXCEPTION 'Actual runner lacks registered and frozen horse, jockey or trainer'; END IF;
 -- Aggregate each ride/runner (including multiple rides/runners), with
 -- non-finishers counting as starts, scratches earning no points.
 WITH field AS (
 SELECT x.kind,x.pid,r.status,r.grade,rr.id result_id,rr.result_status,rr.finishing_position
 FROM public.races r JOIN public.race_entries e ON e.race_id=r.id
 CROSS JOIN LATERAL (VALUES('jockey',e.jockey_id),('trainer',e.trainer_id)) x(kind,pid)
 LEFT JOIN public.race_results rr ON rr.race_entry_id=e.id AND rr.is_official AND r.status='official'
 WHERE r.carnival_round_id=cr.id AND x.pid IS NOT NULL
 ), agg AS (
 SELECT kind,pid,
 CASE WHEN bool_or(coalesce(result_status IN ('finished','non_finisher'),false)) THEN 'started'
 WHEN bool_or(status NOT IN ('official','cancelled','abandoned')) THEN 'pending' ELSE 'unavailable' END availability,
 coalesce(sum(CASE WHEN result_id IS NOT NULL THEN public.calculate_versioned_participant_points(cv.rule_version_id,kind,grade,finishing_position,result_status) ELSE 0 END),0)::integer points,
 coalesce(array_agg(result_id ORDER BY result_id) FILTER(WHERE result_id IS NOT NULL),ARRAY[]::uuid[]) ids
 FROM field GROUP BY kind,pid
 )
 INSERT INTO public.versioned_stable_participant_scores(carnival_round_id,participant_price_id,rule_version_id,participant_type,availability,fantasy_points,result_ids,calculated_at)
 SELECT cr.id,p.id,cv.rule_version_id,p.participant_type,coalesce(h.availability,a.availability,CASE WHEN complete THEN 'unavailable' ELSE 'pending' END),
 coalesce(h.fantasy_points,a.points,0),coalesce(h.result_ids,a.ids,ARRAY[]::uuid[]),at_time
 FROM public.carnival_round_participant_price_snapshots ps JOIN public.carnival_participant_prices p ON p.id=ps.participant_price_id
 LEFT JOIN public.versioned_round_horse_scores h ON p.participant_type='horse' AND h.carnival_round_id=cr.id AND h.horse_id=p.horse_id
 LEFT JOIN agg a ON a.kind=p.participant_type AND a.pid=coalesce(p.jockey_id,p.trainer_id)
 WHERE ps.carnival_round_id=cr.id
 ON CONFLICT(carnival_round_id,participant_price_id) DO UPDATE SET availability=excluded.availability,fantasy_points=excluded.fantasy_points,
 result_ids=excluded.result_ids,calculated_at=excluded.calculated_at,rule_version_id=excluded.rule_version_id,participant_type=excluded.participant_type;
 IF EXISTS(SELECT 1 FROM public.versioned_stable_participant_scores WHERE carnival_round_id=cr.id AND calculated_at<>at_time) THEN RAISE EXCEPTION 'Stale participant snapshot'; END IF;
 IF receipt.squad_count<>(SELECT count(*) FROM public.stable_round_plans WHERE round_id=rd.id AND committed_at IS NOT NULL)
 OR EXISTS(SELECT 1 FROM public.stable_round_scores a LEFT JOIN public.stable_round_plans p ON p.squad_id=a.squad_id AND p.round_id=a.round_id
 WHERE a.round_id=rd.id AND (p.committed_at IS NULL OR a.score_rule_version_id IS DISTINCT FROM cv.rule_version_id)) THEN RAISE EXCEPTION 'Score records do not match committed plans'; END IF;
 FOR plan IN SELECT * FROM public.stable_round_plans WHERE round_id=rd.id ORDER BY squad_id FOR UPDATE LOOP
   SELECT * INTO STRICT own FROM public.stable_round_ownership_snapshots WHERE squad_id=plan.squad_id AND round_id=rd.id;
   SELECT * INTO STRICT ln FROM public.stable_round_lineups WHERE id=plan.lineup_id AND squad_id=plan.squad_id AND round_id=rd.id;
   IF plan.committed_at IS NULL OR plan.rule_version_id<>cv.rule_version_id OR own.frozen_at IS NULL OR own.rule_version_id<>cv.rule_version_id
   OR ln.status NOT IN ('locked','scored') OR ln.locked_at IS DISTINCT FROM cr.lockout_at
   OR plan.trade_penalty IS DISTINCT FROM (CASE WHEN plan.token='reload' THEN 0 ELSE greatest(plan.net_trades-plan.free_allowance,0)*(cfg->>'extra_trade_penalty')::integer END)
   THEN RAISE EXCEPTION 'Invalid committed Stable lineup'; END IF;
   SELECT jsonb_agg(jsonb_build_object('member_id',m.squad_member_id,'lineup_member_id',m.id,'price_id',p.id,'kind',p.participant_type,
     'role',m.lineup_role,'availability',ps.availability,'points',ps.fantasy_points,'captain',m.is_captain,'vice',m.is_vice_captain,'result_ids',ps.result_ids) ORDER BY p.id)
   INTO inputs
   FROM public.stable_round_lineup_members m JOIN public.stable_squad_members sm ON sm.id=m.squad_member_id AND sm.squad_id=plan.squad_id
   JOIN LATERAL (SELECT x FROM jsonb_array_elements(own.members) x WHERE (x->>'member_id')::uuid=sm.id) frozen ON true
   JOIN public.carnival_participant_prices p ON p.id=(frozen.x->>'participant_price_id')::uuid AND p.carnival_id=cv.id
   AND p.participant_type=sm.member_type AND coalesce(p.horse_id,p.jockey_id,p.trainer_id)=coalesce(sm.horse_id,sm.jockey_id,sm.trainer_id)
   JOIN public.versioned_stable_participant_scores ps ON ps.carnival_round_id=cr.id AND ps.participant_price_id=p.id AND ps.calculated_at=at_time
   WHERE m.lineup_id=ln.id;
   IF inputs IS NULL OR jsonb_array_length(inputs)<>cardinality(plan.owned_price_ids) OR
   (SELECT array_agg((x->>'price_id')::uuid ORDER BY (x->>'price_id')::uuid) FROM jsonb_array_elements(inputs) x) IS DISTINCT FROM plan.owned_price_ids OR
   (SELECT array_agg((x->>'price_id')::uuid ORDER BY (x->>'price_id')::uuid) FROM jsonb_array_elements(inputs) x WHERE x->>'role' IN ('horse_start','jockey_start','trainer_start')) IS DISTINCT FROM plan.active_price_ids OR
   (SELECT (x->>'price_id')::uuid FROM jsonb_array_elements(inputs) x WHERE (x->>'captain')::boolean) IS DISTINCT FROM plan.captain_price_id OR
   (SELECT (x->>'price_id')::uuid FROM jsonb_array_elements(inputs) x WHERE (x->>'vice')::boolean) IS DISTINCT FROM plan.vice_captain_price_id
   THEN RAISE EXCEPTION 'Lineup does not match frozen roster and captaincy'; END IF;
   FOREACH k IN ARRAY ARRAY['horse','jockey','trainer'] LOOP
     IF (SELECT count(*) FROM jsonb_array_elements(inputs) x WHERE x->>'role'=k||'_start') IS DISTINCT FROM (cfg->>(k||'_starters'))::integer::bigint
     OR (SELECT count(*) FROM jsonb_array_elements(inputs) x WHERE x->>'role'=k||'_bench') IS DISTINCT FROM (cfg->>(k||'_bench'))::integer::bigint THEN RAISE EXCEPTION 'Invalid frozen roster composition'; END IF;
   END LOOP;
   v_multiplier:=(cfg->>CASE WHEN plan.token='surge' THEN 'surge_multiplier' ELSE 'captain_multiplier' END)::integer;
   score:=public.calculate_versioned_stable_lineup_points(inputs,complete,v_multiplier,plan.trade_penalty);
   UPDATE public.stable_round_lineup_members m SET fantasy_points=(x->>'points')::integer,updated_at=at_time
   FROM jsonb_array_elements(inputs) x WHERE m.id=(x->>'lineup_member_id')::uuid;
   INSERT INTO public.stable_round_score_details(squad_id,round_id,lineup_id,rule_version_id,horse_points,jockey_points,trainer_points,
     captain_bonus,effective_captain_price_id,captain_multiplier,trade_penalty,total_points,token,all_races_resolved,scoring_inputs,substitutions,calculated_at)
   VALUES(plan.squad_id,rd.id,ln.id,cv.rule_version_id,(score->>'horse_points')::integer,(score->>'jockey_points')::integer,(score->>'trainer_points')::integer,
     (score->>'captain_bonus')::integer,(score->>'effective_captain_price_id')::uuid,v_multiplier,plan.trade_penalty,(score->>'total_points')::integer,plan.token,complete,inputs,score->'substitutions',at_time)
   ON CONFLICT(squad_id,round_id) DO UPDATE SET horse_points=excluded.horse_points,jockey_points=excluded.jockey_points,trainer_points=excluded.trainer_points,
     captain_bonus=excluded.captain_bonus,effective_captain_price_id=excluded.effective_captain_price_id,captain_multiplier=excluded.captain_multiplier,
     trade_penalty=excluded.trade_penalty,total_points=excluded.total_points,token=excluded.token,all_races_resolved=excluded.all_races_resolved,
     scoring_inputs=excluded.scoring_inputs,substitutions=excluded.substitutions,calculated_at=excluded.calculated_at;
   v_n:=v_n+1;
 END LOOP;
 IF v_n<>receipt.squad_count THEN RAISE EXCEPTION 'Incorrect committed lineup count'; END IF;
 INSERT INTO public.stable_round_scores(squad_id,round_id,horse_points,captain_bonus,jockey_points,trainer_points,total_points,round_rank,calculated_at,score_rule_version_id)
 SELECT squad_id,rd.id,horse_points,captain_bonus,jockey_points,trainer_points,total_points,rank() OVER(ORDER BY total_points DESC)::integer,at_time,cv.rule_version_id
 FROM public.stable_round_score_details WHERE round_id=rd.id AND calculated_at=at_time
 ON CONFLICT(squad_id,round_id) DO UPDATE SET horse_points=excluded.horse_points,captain_bonus=excluded.captain_bonus,
 jockey_points=excluded.jockey_points,trainer_points=excluded.trainer_points,total_points=excluded.total_points,round_rank=excluded.round_rank,calculated_at=excluded.calculated_at;
 GET DIAGNOSTICS v_count=ROW_COUNT;
 IF v_count<>v_n THEN RAISE EXCEPTION 'Unexpected Stable scores count'; END IF;
 IF EXISTS(SELECT 1 FROM public.stable_season_scores WHERE season_id=rd.season_id AND score_rule_version_id IS DISTINCT FROM cv.rule_version_id) THEN RAISE EXCEPTION 'Existing season scores use different rules'; END IF;
 WITH totals AS (
 SELECT a.squad_id,sum(a.total_points) pts,count(*) FILTER(WHERE q.status='completed')::integer completed
 FROM public.stable_round_scores a JOIN public.rounds q ON q.id=a.round_id
 WHERE q.season_id=rd.season_id AND q.status IN ('locked','completed') AND a.score_rule_version_id=cv.rule_version_id GROUP BY a.squad_id
 )
 INSERT INTO public.stable_season_scores(squad_id,season_id,total_points,overall_rank,rounds_scored,calculated_at,score_rule_version_id)
 SELECT squad_id,rd.season_id,pts,rank() OVER(ORDER BY pts DESC)::integer,completed,at_time,cv.rule_version_id FROM totals
 ON CONFLICT(squad_id,season_id) DO UPDATE SET total_points=excluded.total_points,overall_rank=excluded.overall_rank,rounds_scored=excluded.rounds_scored,calculated_at=excluded.calculated_at;
 GET DIAGNOSTICS v_season_count=ROW_COUNT;
 RETURN jsonb_build_object('round_id',rd.id,'squads_scored',v_count,'season_squads_ranked',v_season_count,'all_races_resolved',complete,'calculated_at',at_time);
END $fn$;
REVOKE ALL ON FUNCTION public.refresh_versioned_stable_round_scores(uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.refresh_versioned_stable_round_scores(uuid) TO service_role;
COMMIT;
