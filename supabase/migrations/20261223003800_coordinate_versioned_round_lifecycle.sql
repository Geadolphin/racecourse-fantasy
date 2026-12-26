-- 038 | Atomic shared-round lifecycle; no cron jobs enabled.
-- Legacy automations and completion triggers remain available for legacy seasons.
BEGIN;
CREATE FUNCTION public.is_versioned_competition_season(p_season_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=''
AS $fn$
 SELECT EXISTS(SELECT 1 FROM public.seasons s JOIN public.carnivals c ON c.id=s.carnival_id
 JOIN public.rule_versions v ON v.id=c.rule_version_id WHERE s.id=p_season_id AND v.code<>'2026-legacy')
$fn$;
REVOKE ALL ON FUNCTION public.is_versioned_competition_season(uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.is_versioned_competition_season(uuid) TO authenticated,service_role;
-- Prevent the legacy scheduler from accidentally processing new-version rounds.
CREATE FUNCTION public.disable_legacy_round_automation()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
BEGIN
 IF public.is_versioned_competition_season(NEW.season_id) THEN NEW.automation_enabled:=false; END IF;
 RETURN NEW;
END $fn$;
REVOKE ALL ON FUNCTION public.disable_legacy_round_automation() FROM PUBLIC,anon,authenticated,service_role;
CREATE TRIGGER disable_legacy_round_automation_trigger BEFORE INSERT OR UPDATE ON public.rounds
 FOR EACH ROW EXECUTE FUNCTION public.disable_legacy_round_automation();
-- Legacy completion triggers invoke old scoring/cup routines. New cups will
-- have their own version-aware integration; keep legacy behavior unchanged.
DROP TRIGGER IF EXISTS refresh_season_after_round_status_change_trigger ON public.rounds;
CREATE TRIGGER refresh_season_after_round_status_change_trigger AFTER UPDATE OF status ON public.rounds
 FOR EACH ROW WHEN (NOT public.is_versioned_competition_season(NEW.season_id))
 EXECUTE FUNCTION public.refresh_season_after_round_status_change();
DROP TRIGGER IF EXISTS complete_cup_stages_after_round_trigger ON public.rounds;
CREATE TRIGGER complete_cup_stages_after_round_trigger AFTER UPDATE OF status ON public.rounds
 FOR EACH ROW WHEN (NOT public.is_versioned_competition_season(NEW.season_id))
 EXECUTE FUNCTION public.complete_cup_stages_after_round();
-- Only future-version rows, never 2026.
UPDATE public.rounds SET automation_enabled=false WHERE automation_enabled AND public.is_versioned_competition_season(season_id);

CREATE TABLE public.versioned_carnival_round_finalisations (
 carnival_round_id uuid PRIMARY KEY REFERENCES public.carnival_rounds(id) ON DELETE RESTRICT,
 carnival_id uuid NOT NULL REFERENCES public.carnivals(id) ON DELETE RESTRICT,
 rule_version_id uuid NOT NULL REFERENCES public.rule_versions(id) ON DELETE RESTRICT,
 competition_count integer NOT NULL CHECK(competition_count>0),
 classic_teams_scored integer NOT NULL CHECK(classic_teams_scored>=0),
 stable_squads_scored integer NOT NULL CHECK(stable_squads_scored>=0),
 pricing_receipt_completed_at timestamptz NOT NULL,
 completed_at timestamptz NOT NULL
);
ALTER TABLE public.versioned_carnival_round_finalisations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.versioned_carnival_round_finalisations FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT ON public.versioned_carnival_round_finalisations TO service_role;

CREATE FUNCTION public.advance_versioned_carnival_round(p_carnival_round_id uuid,p_action text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE cv public.carnivals%ROWTYPE; cr public.carnival_rounds%ROWTYPE;
 fin public.versioned_carnival_round_finalisations%ROWTYPE;
 rc record; item record; v_at timestamptz; v_count integer; v_classic integer:=0; v_stable integer:=0;
 v_competitions jsonb:='[]'::jsonb; result jsonb; pricing jsonb; v_complete boolean:=true;
BEGIN
 IF p_action IS NULL OR p_action NOT IN ('open','lock','refresh_scores','finalise') THEN RAISE EXCEPTION 'Invalid round lifecycle action'; END IF;
 SELECT * INTO STRICT cr FROM public.carnival_rounds WHERE id=p_carnival_round_id;
 SELECT * INTO STRICT cv FROM public.carnivals WHERE id=cr.carnival_id FOR UPDATE;
 SELECT * INTO STRICT cr FROM public.carnival_rounds WHERE id=p_carnival_round_id FOR UPDATE;
 IF cv.lifecycle_status<>'active' OR cr.carnival_id<>cv.id OR cr.lockout_at IS NULL OR NOT isfinite(cr.lockout_at)
 OR NOT EXISTS(SELECT 1 FROM public.rule_versions v WHERE v.id=cv.rule_version_id AND v.status='published' AND v.code<>'2026-legacy') THEN
   RAISE EXCEPTION 'Active carnival with newly published rules and valid lockout required';
 END IF;
 -- One competition round per associated competition; no orphan, mismatched
 -- round number or accidental foreign-carnival link.
 PERFORM 1 FROM public.rounds WHERE carnival_round_id=cr.id ORDER BY id FOR UPDATE;
 SELECT count(*) INTO v_count FROM public.rounds WHERE carnival_round_id=cr.id;
 IF v_count=0 OR EXISTS(SELECT 1 FROM public.rounds r JOIN public.seasons s ON s.id=r.season_id
 WHERE r.carnival_round_id=cr.id AND (s.carnival_id IS DISTINCT FROM cv.id OR s.game_mode NOT IN ('classic','stable')
 OR r.round_number IS DISTINCT FROM cr.round_number OR r.lockout_at IS DISTINCT FROM cr.lockout_at OR r.round_date IS DISTINCT FROM cr.round_date))
 OR EXISTS(SELECT 1 FROM public.seasons s LEFT JOIN public.rounds r ON r.season_id=s.id AND r.carnival_round_id=cr.id
 WHERE s.carnival_id=cv.id GROUP BY s.id HAVING count(r.id)<>1) THEN RAISE EXCEPTION 'Shared round needs exactly one matching round per competition'; END IF;
 IF EXISTS(SELECT 1 FROM public.carnival_rounds q WHERE q.carnival_id=cv.id AND q.round_number<cr.round_number
 AND NOT EXISTS(SELECT 1 FROM public.versioned_carnival_round_finalisations f WHERE f.carnival_round_id=q.id AND q.status='completed')) THEN
   RAISE EXCEPTION 'Previous shared rounds must be finalised first';
 END IF;
 SELECT * INTO fin FROM public.versioned_carnival_round_finalisations WHERE carnival_round_id=cr.id;
 IF FOUND THEN
   IF p_action<>'finalise' OR cr.status<>'completed' OR fin.rule_version_id<>cv.rule_version_id OR fin.competition_count<>v_count
   OR EXISTS(SELECT 1 FROM public.rounds WHERE carnival_round_id=cr.id AND (status<>'completed' OR NOT scoring_completed))
   OR NOT EXISTS(SELECT 1 FROM public.carnival_round_pricing_runs p WHERE p.carnival_round_id=cr.id AND p.completed_at=fin.pricing_receipt_completed_at) THEN
     RAISE EXCEPTION 'Finalised round or stale finalisation receipt; correction workflow required';
   END IF;
   -- Validate the pricing input fingerprint before idempotent success.
   PERFORM public.apply_versioned_carnival_round_pricing(cr.id);
   RETURN to_jsonb(fin)||jsonb_build_object('action',p_action,'changed',false);
 END IF;
 IF cr.status='completed' THEN RAISE EXCEPTION 'Completed shared round without a versioned receipt; review required'; END IF;

 IF p_action='open' THEN
   IF cr.status='open' AND NOT EXISTS(SELECT 1 FROM public.rounds WHERE carnival_round_id=cr.id AND status<>'open')
   AND EXISTS(SELECT 1 FROM public.carnival_round_price_snapshots WHERE carnival_round_id=cr.id AND frozen_at IS NULL AND rule_version_id=cv.rule_version_id AND lockout_at=cr.lockout_at) THEN
     RETURN jsonb_build_object('carnival_round_id',cr.id,'action','open','changed',false);
   END IF;
   IF cr.status<>'draft' OR clock_timestamp()>=cr.lockout_at OR EXISTS(SELECT 1 FROM public.rounds WHERE carnival_round_id=cr.id AND status<>'draft')
   OR NOT EXISTS(SELECT 1 FROM public.races WHERE carnival_round_id=cr.id)
   OR EXISTS(SELECT 1 FROM public.races WHERE carnival_round_id=cr.id AND (scheduled_start IS NULL OR scheduled_start<cr.lockout_at OR status NOT IN ('scheduled','cancelled','abandoned'))) THEN
     RAISE EXCEPTION 'Draft round with scheduled races, matching draft competitions and future lockout required';
   END IF;
   -- Saves acquire the user advisory lock before carnival row locks.
   -- Try the locks, rather than waiting while holding the carnival lock.
   FOR item IN SELECT sq.season_id,sq.user_id FROM public.stable_squads sq JOIN public.rounds r ON r.season_id=sq.season_id
     WHERE r.carnival_round_id=cr.id AND sq.status='active' ORDER BY sq.season_id,sq.user_id LOOP
     IF NOT pg_catalog.pg_try_advisory_xact_lock(pg_catalog.hashtextextended('stable-save|'||item.season_id::text||'|'||item.user_id::text,0)) THEN
       RAISE EXCEPTION 'Concurrent Stable edit; retry opening round';
     END IF;
   END LOOP;
   result:=public.prepare_versioned_carnival_round_price_snapshot(cr.id);
   v_at:=clock_timestamp();
   UPDATE public.carnival_rounds SET status='open',published_at=coalesce(published_at,v_at),status_updated_at=v_at,updated_at=v_at WHERE id=cr.id;
   UPDATE public.rounds SET status='open',published_at=coalesce(published_at,v_at),status_updated_at=v_at,updated_at=v_at,
    automation_enabled=false,scoring_completed=false WHERE carnival_round_id=cr.id;
   FOR rc IN SELECT r.id,s.game_mode FROM public.rounds r JOIN public.seasons s ON s.id=r.season_id WHERE r.carnival_round_id=cr.id AND s.game_mode='stable' ORDER BY r.id LOOP
     v_competitions:=v_competitions||jsonb_build_array(public.prepare_versioned_stable_round_plans(rc.id));
   END LOOP;
   IF clock_timestamp()>=cr.lockout_at THEN RAISE EXCEPTION 'Lockout reached during opening; all changes rolled back'; END IF;
   RETURN jsonb_build_object('carnival_round_id',cr.id,'action','open','changed',true,'prices',result,'competitions',v_competitions);
 END IF;
 IF p_action='lock' THEN
   IF cr.status NOT IN ('open','locked') OR clock_timestamp()<cr.lockout_at
   OR EXISTS(SELECT 1 FROM public.rounds WHERE carnival_round_id=cr.id AND status NOT IN ('open','locked')) THEN RAISE EXCEPTION 'Round not ready for shared lockout'; END IF;
   FOR rc IN SELECT r.id,s.game_mode FROM public.rounds r JOIN public.seasons s ON s.id=r.season_id WHERE r.carnival_round_id=cr.id ORDER BY r.id LOOP
     IF rc.game_mode='classic' THEN result:=public.lock_versioned_classic_round(rc.id); ELSE result:=public.lock_versioned_stable_round(rc.id); END IF;
     v_competitions:=v_competitions||jsonb_build_array(result);
   END LOOP;
   IF cr.status='open' THEN
     UPDATE public.carnival_rounds SET status='locked',status_updated_at=clock_timestamp(),updated_at=clock_timestamp() WHERE id=cr.id;
   END IF;
   RETURN jsonb_build_object('carnival_round_id',cr.id,'action','lock','changed',cr.status='open' OR EXISTS(SELECT 1 FROM jsonb_array_elements(v_competitions) x WHERE (x->>'changed')::boolean),'competitions',v_competitions);
 END IF;
 IF cr.status<>'locked' OR EXISTS(SELECT 1 FROM public.rounds WHERE carnival_round_id=cr.id AND status<>'locked') THEN
   RAISE EXCEPTION 'Shared and competition rounds must be locked before scoring';
 END IF;
 -- Always score both modes transactionally, not whichever job happens first.
 FOR rc IN SELECT r.id,s.game_mode FROM public.rounds r JOIN public.seasons s ON s.id=r.season_id WHERE r.carnival_round_id=cr.id ORDER BY r.id LOOP
   IF rc.game_mode='classic' THEN
     result:=public.refresh_versioned_classic_round_scores(rc.id);
     v_classic:=v_classic+(result->>'teams_scored')::integer;
   ELSE
     result:=public.refresh_versioned_stable_round_scores(rc.id);
     v_stable:=v_stable+(result->>'squads_scored')::integer;
   END IF;
   v_complete:=v_complete AND coalesce((result->>'all_races_resolved')::boolean,false);
   v_competitions:=v_competitions||jsonb_build_array(result);
 END LOOP;
 IF p_action='refresh_scores' THEN
   RETURN jsonb_build_object('carnival_round_id',cr.id,'action',p_action,'all_races_resolved',v_complete,'competitions',v_competitions);
 END IF;
 IF NOT v_complete THEN RAISE EXCEPTION 'Official results incomplete; round not finalised'; END IF;
 -- 019 requires completed shared status, so set it inside this SAME atomic
 -- transaction. Any pricing/cap/scoring failure rolls every change back.
 v_at:=clock_timestamp();
 UPDATE public.carnival_rounds SET status='completed',completed_at=v_at,status_updated_at=v_at,updated_at=v_at WHERE id=cr.id;
 pricing:=public.apply_versioned_carnival_round_pricing(cr.id);
 FOR item IN SELECT l.team_id FROM public.classic_round_lockout_teams l JOIN public.rounds r ON r.id=l.round_id
 WHERE r.carnival_round_id=cr.id AND l.outcome='locked' ORDER BY l.team_id LOOP
   PERFORM public.finalise_versioned_classic_team_salary_cap(item.team_id);
 END LOOP;
 FOR item IN SELECT p.squad_id,p.round_id FROM public.stable_round_plans p JOIN public.rounds r ON r.id=p.round_id
 WHERE r.carnival_round_id=cr.id AND p.committed_at IS NOT NULL ORDER BY p.squad_id,p.round_id LOOP
   PERFORM public.finalise_versioned_stable_salary_cap(item.squad_id,item.round_id);
 END LOOP;
 UPDATE public.teams t SET status='scored',updated_at=v_at FROM public.classic_round_lockout_teams l,public.rounds r
 WHERE t.id=l.team_id AND l.round_id=r.id AND r.carnival_round_id=cr.id AND l.outcome='locked';
 UPDATE public.stable_round_lineups l SET status='scored',updated_at=v_at FROM public.stable_round_plans p,public.rounds r
 WHERE l.id=p.lineup_id AND p.round_id=r.id AND r.carnival_round_id=cr.id AND p.committed_at IS NOT NULL;
 UPDATE public.rounds SET status='completed',completed_at=v_at,scoring_completed=true,status_updated_at=v_at,updated_at=v_at,
 automation_enabled=false WHERE carnival_round_id=cr.id;
 -- Recalculate completed-round leaderboard metrics now that statuses match.
 FOR rc IN SELECT r.id,s.game_mode FROM public.rounds r JOIN public.seasons s ON s.id=r.season_id WHERE r.carnival_round_id=cr.id ORDER BY r.id LOOP
   IF rc.game_mode='classic' THEN PERFORM public.refresh_versioned_classic_round_scores(rc.id);
   ELSE PERFORM public.refresh_versioned_stable_round_scores(rc.id); END IF;
 END LOOP;
 INSERT INTO public.versioned_carnival_round_finalisations(carnival_round_id,carnival_id,rule_version_id,competition_count,classic_teams_scored,stable_squads_scored,pricing_receipt_completed_at,completed_at)
 SELECT cr.id,cv.id,cv.rule_version_id,v_count,v_classic,v_stable,p.completed_at,v_at
 FROM public.carnival_round_pricing_runs p WHERE p.carnival_round_id=cr.id RETURNING * INTO STRICT fin;
 RETURN to_jsonb(fin)||jsonb_build_object('action',p_action,'changed',true,'pricing',pricing,'competitions',v_competitions);
END $fn$;
REVOKE ALL ON FUNCTION public.advance_versioned_carnival_round(uuid,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.advance_versioned_carnival_round(uuid,text) TO service_role;
COMMIT;
