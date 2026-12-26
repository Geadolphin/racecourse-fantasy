-- 044 | Separate 2027 Classic/Stable private leagues, invitations and standings.
-- Legacy league and cup tables remain unchanged. 24 members per league and 10
-- memberships per competition retain the existing limits.
BEGIN;
CREATE TABLE public.versioned_private_leagues (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 season_id uuid NOT NULL REFERENCES public.seasons(id) ON DELETE RESTRICT,
 owner_user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
 name text NOT NULL CHECK(char_length(btrim(name)) BETWEEN 1 AND 60),
 join_code text NOT NULL UNIQUE DEFAULT replace(gen_random_uuid()::text,'-',''),
 created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 closed_at timestamptz
);
CREATE INDEX versioned_private_leagues_season_idx ON public.versioned_private_leagues(season_id) WHERE closed_at IS NULL;
CREATE TABLE public.versioned_private_league_members (
 league_id uuid NOT NULL REFERENCES public.versioned_private_leagues(id) ON DELETE RESTRICT,
 user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
 joined_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(league_id,user_id)
);
CREATE INDEX versioned_private_league_members_user_idx ON public.versioned_private_league_members(user_id,league_id);
ALTER TABLE public.versioned_private_leagues ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.versioned_private_league_members ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.versioned_private_leagues,public.versioned_private_league_members FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT ON public.versioned_private_leagues,public.versioned_private_league_members TO service_role;

-- Serialize membership/ownership mutations within each competition; no
-- concurrent joins can exceed either cap. Archive transitions take the
-- carnival lock first, matching the shared round engines.
CREATE FUNCTION public.lock_versioned_league_competition(p_season_id uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE s public.seasons%ROWTYPE:=public.require_versioned_competition(p_season_id);
BEGIN
 PERFORM 1 FROM public.carnivals WHERE id=s.carnival_id AND lifecycle_status='active' FOR SHARE;
 IF NOT FOUND THEN RAISE EXCEPTION 'League changes require an active carnival'; END IF;
 PERFORM 1 FROM public.seasons WHERE id=s.id AND carnival_id=s.carnival_id FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Competition changed'; END IF;
END $fn$;
REVOKE ALL ON FUNCTION public.lock_versioned_league_competition(uuid) FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION public.check_versioned_league_membership_limit(p_season_id uuid,p_user_id uuid)
RETURNS void LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $fn$
BEGIN
 IF (SELECT count(*) FROM public.versioned_private_league_members m JOIN public.versioned_private_leagues l ON l.id=m.league_id
 WHERE l.season_id=p_season_id AND l.closed_at IS NULL AND m.user_id=p_user_id)>=10 THEN RAISE EXCEPTION 'Maximum 10 leagues per competition'; END IF;
END $fn$;
REVOKE ALL ON FUNCTION public.check_versioned_league_membership_limit(uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION public.create_my_versioned_league(p_season_id uuid,p_name text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE u uuid:=public.require_versioned_player(); l public.versioned_private_leagues%ROWTYPE;
BEGIN
 IF p_name IS NULL OR length(btrim(p_name)) NOT BETWEEN 1 AND 60 THEN RAISE EXCEPTION 'League name must be 1–60 characters'; END IF;
 PERFORM public.lock_versioned_league_competition(p_season_id);
 PERFORM public.check_versioned_league_membership_limit(p_season_id,u);
 INSERT INTO public.versioned_private_leagues(season_id,owner_user_id,name) VALUES(p_season_id,u,btrim(p_name)) RETURNING * INTO l;
 INSERT INTO public.versioned_private_league_members(league_id,user_id) VALUES(l.id,u);
 RETURN jsonb_build_object('league_id',l.id,'name',l.name,'join_code',l.join_code);
END $fn$;

CREATE FUNCTION public.join_my_versioned_league(p_join_code text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE u uuid:=public.require_versioned_player(); l public.versioned_private_leagues%ROWTYPE; code text:=lower(btrim(p_join_code));
BEGIN
 IF code IS NULL OR code!~'^[0-9a-f]{32}$' THEN RAISE EXCEPTION 'Invalid league invitation'; END IF;
 SELECT * INTO l FROM public.versioned_private_leagues WHERE join_code=code AND closed_at IS NULL;
 IF NOT FOUND THEN RAISE EXCEPTION 'Invalid league invitation'; END IF;
 PERFORM public.lock_versioned_league_competition(l.season_id);
 SELECT * INTO l FROM public.versioned_private_leagues WHERE id=l.id AND join_code=code AND closed_at IS NULL FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Invalid league invitation'; END IF;
 IF EXISTS(SELECT 1 FROM public.versioned_private_league_members WHERE league_id=l.id AND user_id=u) THEN
 RETURN jsonb_build_object('league_id',l.id,'joined',false,'reason','already_member'); END IF;
 PERFORM public.check_versioned_league_membership_limit(l.season_id,u);
 IF (SELECT count(*) FROM public.versioned_private_league_members WHERE league_id=l.id)>=24 THEN RAISE EXCEPTION 'League is full'; END IF;
 INSERT INTO public.versioned_private_league_members(league_id,user_id) VALUES(l.id,u);
 RETURN jsonb_build_object('league_id',l.id,'season_id',l.season_id,'joined',true);
END $fn$;

-- Owners can rename, rotate invitations, remove members, transfer ownership or
-- close a league. A normal member may leave. Closed leagues are retained.
CREATE FUNCTION public.manage_my_versioned_league(p_league_id uuid,p_action text,p_name text DEFAULT NULL,p_member_id uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE u uuid:=public.require_versioned_player(); l public.versioned_private_leagues%ROWTYPE; n integer;
BEGIN
 SELECT * INTO l FROM public.versioned_private_leagues WHERE id=p_league_id AND closed_at IS NULL;
 IF NOT FOUND OR NOT EXISTS(SELECT 1 FROM public.versioned_private_league_members WHERE league_id=p_league_id AND user_id=u) THEN
 RAISE EXCEPTION 'League membership required' USING ERRCODE='42501'; END IF;
 PERFORM public.lock_versioned_league_competition(l.season_id);
 SELECT * INTO STRICT l FROM public.versioned_private_leagues WHERE id=p_league_id AND closed_at IS NULL FOR UPDATE;
 IF NOT EXISTS(SELECT 1 FROM public.versioned_private_league_members WHERE league_id=l.id AND user_id=u) THEN
 RAISE EXCEPTION 'League membership required' USING ERRCODE='42501'; END IF;
 IF p_action='leave' THEN
   IF l.owner_user_id=u THEN RAISE EXCEPTION 'Transfer ownership or close the league before leaving'; END IF;
   DELETE FROM public.versioned_private_league_members WHERE league_id=l.id AND user_id=u;
   RETURN jsonb_build_object('league_id',l.id,'action','leave','changed',true);
 END IF;
 IF l.owner_user_id<>u THEN RAISE EXCEPTION 'League owner required' USING ERRCODE='42501'; END IF;
 CASE p_action
 WHEN 'rename' THEN
   IF p_name IS NULL OR length(btrim(p_name)) NOT BETWEEN 1 AND 60 THEN RAISE EXCEPTION 'League name must be 1–60 characters'; END IF;
   UPDATE public.versioned_private_leagues SET name=btrim(p_name),updated_at=clock_timestamp() WHERE id=l.id;
 WHEN 'rotate_code' THEN
   UPDATE public.versioned_private_leagues SET join_code=replace(gen_random_uuid()::text,'-',''),updated_at=clock_timestamp()
   WHERE id=l.id RETURNING * INTO l;
 WHEN 'remove_member' THEN
   IF p_member_id IS NULL OR p_member_id=u THEN RAISE EXCEPTION 'Select another league member'; END IF;
   DELETE FROM public.versioned_private_league_members WHERE league_id=l.id AND user_id=p_member_id;
   GET DIAGNOSTICS n=ROW_COUNT;
   IF n<>1 THEN RAISE EXCEPTION 'Member not found'; END IF;
 WHEN 'transfer_owner' THEN
   IF p_member_id IS NULL OR p_member_id=u OR NOT EXISTS(SELECT 1 FROM public.versioned_private_league_members
   WHERE league_id=l.id AND user_id=p_member_id) THEN RAISE EXCEPTION 'Select another league member'; END IF;
   UPDATE public.versioned_private_leagues SET owner_user_id=p_member_id,updated_at=clock_timestamp() WHERE id=l.id;
 WHEN 'close' THEN
   UPDATE public.versioned_private_leagues SET closed_at=clock_timestamp(),updated_at=clock_timestamp() WHERE id=l.id;
 ELSE RAISE EXCEPTION 'Invalid league action';
 END CASE;
 RETURN jsonb_build_object('league_id',l.id,'action',p_action,'changed',true,'join_code',CASE WHEN p_action='rotate_code' THEN l.join_code END);
END $fn$;

CREATE FUNCTION public.get_my_versioned_leagues(p_season_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE u uuid:=public.require_versioned_player(); s public.seasons%ROWTYPE:=public.require_versioned_competition(p_season_id); data jsonb;
BEGIN
 SELECT coalesce(jsonb_agg(jsonb_build_object('league_id',l.id,'name',l.name,'owner_user_id',l.owner_user_id,
 'is_owner',l.owner_user_id=u,'join_code',CASE WHEN l.owner_user_id=u AND l.closed_at IS NULL THEN l.join_code END,
 'member_count',(SELECT count(*) FROM public.versioned_private_league_members WHERE league_id=l.id),
 'closed_at',l.closed_at) ORDER BY l.name,l.id),'[]'::jsonb) INTO data
 FROM public.versioned_private_leagues l JOIN public.versioned_private_league_members m ON m.league_id=l.id AND m.user_id=u
 WHERE l.season_id=s.id AND l.closed_at IS NULL;
 RETURN jsonb_build_object('season_id',s.id,'mode',s.game_mode,'leagues',data);
END $fn$;

CREATE FUNCTION public.get_versioned_league_standings(p_league_id uuid,p_round_id uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE u uuid:=public.require_versioned_player(); l public.versioned_private_leagues%ROWTYPE;
 s public.seasons%ROWTYPE; latest uuid; n integer; data jsonb;
BEGIN
 SELECT * INTO l FROM public.versioned_private_leagues WHERE id=p_league_id AND closed_at IS NULL;
 IF NOT FOUND OR NOT EXISTS(SELECT 1 FROM public.versioned_private_league_members WHERE league_id=p_league_id AND user_id=u) THEN
 RAISE EXCEPTION 'League membership required' USING ERRCODE='42501'; END IF;
 s:=public.require_versioned_competition(l.season_id);
 SELECT v.round_id,v.round_number INTO latest,n FROM public.versioned_visible_competition_rounds(s.id) v
 WHERE p_round_id IS NULL OR v.round_id=p_round_id ORDER BY v.round_number DESC LIMIT 1;
 IF p_round_id IS NOT NULL AND latest IS NULL THEN RAISE EXCEPTION 'Round is not visible in this league'; END IF;
 -- Late joiners retain every previously earned point in this competition.
 WITH members AS MATERIALIZED (
 SELECT m.user_id,p.display_name FROM public.versioned_private_league_members m JOIN public.profiles p ON p.id=m.user_id WHERE m.league_id=l.id
 ), scores AS MATERIALIZED (
 SELECT a.* FROM public.versioned_competition_score_rows(s.id) a JOIN members m USING(user_id) WHERE a.round_number<=n
 ), totals AS (
 SELECT m.user_id,m.display_name,coalesce(sum(a.points),0) total_points,count(a.round_id) scored_rounds,
 (array_agg(a.team_name ORDER BY a.round_number DESC) FILTER(WHERE a.round_id IS NOT NULL))[1] team_name
 FROM members m LEFT JOIN scores a USING(user_id) GROUP BY m.user_id,m.display_name
 ), ranked AS (SELECT *,CASE WHEN scored_rounds>0 THEN rank() OVER(ORDER BY (scored_rounds>0) DESC,total_points DESC) END overall_rank FROM totals),
 previous AS (SELECT user_id,rank() OVER(ORDER BY sum(points) DESC) previous_rank FROM scores WHERE round_number<n GROUP BY user_id),
 current_round AS (SELECT user_id,points,rank() OVER(ORDER BY points DESC) round_rank FROM scores WHERE round_number=n)
 SELECT coalesce(jsonb_agg(jsonb_build_object('user_id',a.user_id,'display_name',a.display_name,'team_name',a.team_name,'total_points',a.total_points,
 'overall_rank',CASE WHEN n IS NOT NULL THEN a.overall_rank END,'round_points',r.points,'round_rank',r.round_rank,
 'rank_change',p.previous_rank-a.overall_rank,'scored_rounds',a.scored_rounds,'is_owner',a.user_id=l.owner_user_id)
 ORDER BY a.overall_rank NULLS LAST,a.display_name,a.user_id),'[]'::jsonb) INTO data
 FROM ranked a LEFT JOIN previous p USING(user_id) LEFT JOIN current_round r USING(user_id);
 RETURN jsonb_build_object('league_id',l.id,'season_id',s.id,'name',l.name,'mode',s.game_mode,'round_id',latest,
 'is_owner',l.owner_user_id=u,'join_code',CASE WHEN l.owner_user_id=u THEN l.join_code END,'standings',data);
END $fn$;

REVOKE ALL ON FUNCTION public.create_my_versioned_league(uuid,text),public.join_my_versioned_league(text),
 public.manage_my_versioned_league(uuid,text,text,uuid),public.get_my_versioned_leagues(uuid),
 public.get_versioned_league_standings(uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.create_my_versioned_league(uuid,text),public.join_my_versioned_league(text),
 public.manage_my_versioned_league(uuid,text,text,uuid),public.get_my_versioned_leagues(uuid),
 public.get_versioned_league_standings(uuid,uuid) TO authenticated;
COMMIT;
