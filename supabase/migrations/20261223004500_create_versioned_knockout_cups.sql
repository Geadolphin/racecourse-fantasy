-- 045 | Mode-specific fixed-seed elimination cups and round settlement.
-- 2026 cup tables and group/finals mechanics are not changed.
-- Admin starts the cup after the qualifying round, once its bracket will fit
-- exactly into the remaining rounds. Byes go to the highest seeds.
BEGIN;
CREATE TABLE public.versioned_knockout_cups (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 season_id uuid NOT NULL UNIQUE REFERENCES public.seasons(id) ON DELETE RESTRICT,
 qualifying_round_id uuid NOT NULL REFERENCES public.rounds(id) ON DELETE RESTRICT,
 rule_version_id uuid NOT NULL REFERENCES public.rule_versions(id) ON DELETE RESTRICT,
 name text NOT NULL CHECK(length(btrim(name)) BETWEEN 1 AND 60),
 entrant_count integer NOT NULL CHECK(entrant_count>=2),
 bracket_size integer NOT NULL CHECK(bracket_size>=entrant_count),
 stage_count integer NOT NULL CHECK(stage_count>0),
 status text NOT NULL DEFAULT 'active' CHECK(status IN ('active','completed')),
 champion_user_id uuid REFERENCES public.profiles(id) ON DELETE RESTRICT,
 created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 completed_at timestamptz,
 CHECK((status='completed')=(champion_user_id IS NOT NULL AND completed_at IS NOT NULL))
);
CREATE TABLE public.versioned_knockout_cup_entrants (
 cup_id uuid NOT NULL REFERENCES public.versioned_knockout_cups(id) ON DELETE RESTRICT,
 user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
 seed integer NOT NULL CHECK(seed>0),
 qualifying_points numeric NOT NULL,
 qualifying_rank integer NOT NULL CHECK(qualifying_rank>0),
 PRIMARY KEY(cup_id,user_id),UNIQUE(cup_id,seed)
);
CREATE TABLE public.versioned_knockout_cup_stages (
 cup_id uuid NOT NULL REFERENCES public.versioned_knockout_cups(id) ON DELETE RESTRICT,
 stage_number integer NOT NULL CHECK(stage_number>0),
 round_id uuid NOT NULL REFERENCES public.rounds(id) ON DELETE RESTRICT,
 match_count integer NOT NULL CHECK(match_count>0),
 settled_at timestamptz,
 PRIMARY KEY(cup_id,stage_number),UNIQUE(cup_id,round_id)
);
CREATE TABLE public.versioned_knockout_cup_matches (
 cup_id uuid NOT NULL, stage_number integer NOT NULL,match_number integer NOT NULL CHECK(match_number>0),
 player_one uuid,player_two uuid,winner_user_id uuid,
 score_one numeric,score_two numeric,entering_rank_one integer,entering_rank_two integer,
 outcome text NOT NULL DEFAULT 'pending' CHECK(outcome IN ('pending','bye','points','forfeit','rank_tiebreak','seed_tiebreak')),
 settled_at timestamptz,
 PRIMARY KEY(cup_id,stage_number,match_number),
 FOREIGN KEY(cup_id,stage_number) REFERENCES public.versioned_knockout_cup_stages(cup_id,stage_number) ON DELETE RESTRICT,
 FOREIGN KEY(cup_id,player_one) REFERENCES public.versioned_knockout_cup_entrants(cup_id,user_id) ON DELETE RESTRICT,
 FOREIGN KEY(cup_id,player_two) REFERENCES public.versioned_knockout_cup_entrants(cup_id,user_id) ON DELETE RESTRICT,
 FOREIGN KEY(cup_id,winner_user_id) REFERENCES public.versioned_knockout_cup_entrants(cup_id,user_id) ON DELETE RESTRICT,
 CHECK(player_one IS NULL OR player_two IS NULL OR player_one<>player_two),
 CHECK((outcome='pending')=(winner_user_id IS NULL AND settled_at IS NULL)),
 CHECK(winner_user_id IS NULL OR winner_user_id IS NOT DISTINCT FROM player_one OR winner_user_id IS NOT DISTINCT FROM player_two)
);
ALTER TABLE public.versioned_knockout_cups ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.versioned_knockout_cup_entrants ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.versioned_knockout_cup_stages ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.versioned_knockout_cup_matches ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.versioned_knockout_cups,public.versioned_knockout_cup_entrants,public.versioned_knockout_cup_stages,public.versioned_knockout_cup_matches FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT ON public.versioned_knockout_cups,public.versioned_knockout_cup_entrants,public.versioned_knockout_cup_stages,public.versioned_knockout_cup_matches TO service_role;

CREATE FUNCTION public.create_versioned_knockout_cup(p_season_id uuid,p_qualifying_round_id uuid,p_name text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE s public.seasons%ROWTYPE; c public.carnivals%ROWTYPE; q public.carnival_rounds%ROWTYPE;
 n integer; size integer:=2; stages integer:=1; remaining uuid[]; ids uuid[]; seed_order integer[]:=ARRAY[1,2]; expanded integer[];
 cup uuid; st integer; m integer; a uuid; b uuid; seed integer; seed_ceiling integer:=2; at_time timestamptz:=clock_timestamp();
BEGIN
 IF p_name IS NULL OR length(btrim(p_name)) NOT BETWEEN 1 AND 60 THEN RAISE EXCEPTION 'Cup name must be 1–60 characters'; END IF;
 SELECT * INTO STRICT s FROM public.seasons WHERE id=p_season_id AND game_mode IN ('classic','stable');
 SELECT * INTO STRICT c FROM public.carnivals WHERE id=s.carnival_id FOR UPDATE;
 IF c.lifecycle_status<>'active' OR NOT EXISTS(SELECT 1 FROM public.rule_versions WHERE id=c.rule_version_id AND status='published' AND code<>'2026-legacy') THEN RAISE EXCEPTION 'Active published new-version competition required'; END IF;
 IF EXISTS(SELECT 1 FROM public.versioned_knockout_cups WHERE season_id=s.id) THEN RAISE EXCEPTION 'Cup already exists for this competition'; END IF;
 SELECT cr.* INTO STRICT q FROM public.rounds rd JOIN public.carnival_rounds cr ON cr.id=rd.carnival_round_id AND cr.carnival_id=c.id
 WHERE rd.id=p_qualifying_round_id AND rd.season_id=s.id AND rd.status='completed' AND cr.status='completed';
 IF NOT EXISTS(SELECT 1 FROM public.versioned_carnival_round_finalisations WHERE carnival_round_id=q.id AND rule_version_id=c.rule_version_id) THEN RAISE EXCEPTION 'Qualification round must be finalised'; END IF;
 PERFORM 1 FROM public.rounds WHERE season_id=s.id ORDER BY id FOR UPDATE;
 SELECT array_agg(rd.id ORDER BY cr.round_number) INTO remaining FROM public.rounds rd
 JOIN public.carnival_rounds cr ON cr.id=rd.carnival_round_id AND cr.carnival_id=c.id
 WHERE rd.season_id=s.id AND cr.round_number>q.round_number;
 IF remaining IS NULL OR EXISTS(SELECT 1 FROM public.rounds rd JOIN public.carnival_rounds cr ON cr.id=rd.carnival_round_id
 WHERE rd.id=ANY(remaining) AND (rd.status NOT IN ('draft','open') OR cr.status NOT IN ('draft','open') OR cr.lockout_at<=clock_timestamp())) THEN
 RAISE EXCEPTION 'Cup must be seeded before any later round locks'; END IF;
 -- Exact eligibility: scored, valid locked submission in the immediately
 -- preceding completed round. Auto-submitted valid drafts count as submitted.
 SELECT count(*) INTO n FROM public.versioned_competition_score_rows(s.id) a WHERE a.round_id=p_qualifying_round_id;
 IF n<2 OR n>4096 THEN RAISE EXCEPTION 'Cup requires 2–4096 eligible entrants'; END IF;
 WHILE size<n LOOP size:=size*2; stages:=stages+1; END LOOP;
 IF cardinality(remaining)<>stages THEN RAISE EXCEPTION 'Cup with % entrants needs % remaining rounds (currently %)',n,stages,cardinality(remaining); END IF;
 INSERT INTO public.versioned_knockout_cups(season_id,qualifying_round_id,rule_version_id,name,entrant_count,bracket_size,stage_count)
 VALUES(s.id,p_qualifying_round_id,c.rule_version_id,btrim(p_name),n,size,stages) RETURNING id INTO cup;
 WITH scores AS MATERIALIZED (SELECT * FROM public.versioned_competition_score_rows(s.id) WHERE round_number<=q.round_number),
 totals AS (SELECT user_id,sum(points) total FROM scores GROUP BY user_id),
 ranked AS (SELECT *,rank() OVER(ORDER BY total DESC)::integer season_rank FROM totals),
 eligible AS (SELECT r.* FROM ranked r WHERE EXISTS(SELECT 1 FROM scores x WHERE x.user_id=r.user_id AND x.round_id=p_qualifying_round_id))
 INSERT INTO public.versioned_knockout_cup_entrants(cup_id,user_id,seed,qualifying_points,qualifying_rank)
 SELECT cup,user_id,row_number() OVER(ORDER BY total DESC,user_id)::integer,total,season_rank FROM eligible;
 SELECT array_agg(user_id ORDER BY e.seed) INTO ids FROM public.versioned_knockout_cup_entrants e WHERE e.cup_id=cup;
 IF cardinality(ids)<>n THEN RAISE EXCEPTION 'Duplicate or incomplete qualification scores'; END IF;
 -- Standard fixed bracket: 1v8, 4v5, 2v7, 3v6 for eight slots.
 WHILE seed_ceiling<size LOOP
   expanded:=ARRAY[]::integer[];
   FOREACH seed IN ARRAY seed_order LOOP expanded:=expanded||ARRAY[seed,seed_ceiling*2+1-seed]; END LOOP;
   seed_order:=expanded; seed_ceiling:=seed_ceiling*2;
 END LOOP;
 FOR st IN 1..stages LOOP
   INSERT INTO public.versioned_knockout_cup_stages(cup_id,stage_number,round_id,match_count)
   VALUES(cup,st,remaining[st],size/(2^st)::integer);
   FOR m IN 1..(size/(2^st)::integer) LOOP
     a:=NULL;b:=NULL;
     IF st=1 THEN a:=ids[seed_order[2*m-1]]; b:=ids[seed_order[2*m]]; END IF;
     INSERT INTO public.versioned_knockout_cup_matches(cup_id,stage_number,match_number,player_one,player_two,winner_user_id,outcome,settled_at)
     VALUES(cup,st,m,a,b,CASE WHEN st=1 AND (a IS NULL OR b IS NULL) THEN coalesce(a,b) END,
     CASE WHEN st=1 AND (a IS NULL OR b IS NULL) THEN 'bye' ELSE 'pending' END,
     CASE WHEN st=1 AND (a IS NULL OR b IS NULL) THEN at_time END);
   END LOOP;
 END LOOP;
 RETURN jsonb_build_object('cup_id',cup,'entrants',n,'bracket_size',size,'opening_byes',size-n,'stage_count',stages,'first_round_id',remaining[1],'final_round_id',remaining[stages]);
END $fn$;
REVOKE ALL ON FUNCTION public.create_versioned_knockout_cup(uuid,uuid,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.create_versioned_knockout_cup(uuid,uuid,text) TO service_role;

CREATE FUNCTION public.settle_versioned_knockout_cup_round(p_round_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE cu public.versioned_knockout_cups%ROWTYPE; st public.versioned_knockout_cup_stages%ROWTYPE;
 rd public.rounds%ROWTYPE; q public.carnival_rounds%ROWTYPE; c public.carnivals%ROWTYPE;
 m public.versioned_knockout_cup_matches%ROWTYPE; a numeric;b numeric; ar integer;br integer; aseed integer;bseed integer;
 win uuid; result text; at_time timestamptz:=clock_timestamp(); winners uuid[]; k integer;
BEGIN
 SELECT * INTO STRICT rd FROM public.rounds WHERE id=p_round_id;
 SELECT * INTO STRICT q FROM public.carnival_rounds WHERE id=rd.carnival_round_id;
 SELECT * INTO STRICT c FROM public.carnivals WHERE id=q.carnival_id FOR UPDATE;
 SELECT x.* INTO cu FROM public.versioned_knockout_cups x JOIN public.versioned_knockout_cup_stages y ON y.cup_id=x.id WHERE y.round_id=rd.id FOR UPDATE OF x;
 IF NOT FOUND THEN RETURN jsonb_build_object('changed',false,'reason','no_cup_stage'); END IF;
 SELECT * INTO STRICT st FROM public.versioned_knockout_cup_stages WHERE cup_id=cu.id AND round_id=rd.id FOR UPDATE;
 IF st.settled_at IS NOT NULL THEN RETURN jsonb_build_object('changed',false,'reason','already_settled'); END IF;
 IF c.lifecycle_status<>'active' OR cu.status<>'active' OR cu.rule_version_id<>c.rule_version_id OR rd.status<>'completed'
 OR q.status<>'completed' OR NOT EXISTS(SELECT 1 FROM public.versioned_carnival_round_finalisations WHERE carnival_round_id=q.id AND rule_version_id=c.rule_version_id)
 OR EXISTS(SELECT 1 FROM public.versioned_knockout_cup_stages x WHERE x.cup_id=cu.id AND x.stage_number<st.stage_number AND x.settled_at IS NULL) THEN
 RAISE EXCEPTION 'Cup stage requires finalised round and all preceding stages settled'; END IF;
 FOR m IN SELECT * FROM public.versioned_knockout_cup_matches WHERE cup_id=cu.id AND stage_number=st.stage_number ORDER BY match_number FOR UPDATE LOOP
   IF m.outcome='bye' THEN CONTINUE; END IF;
   IF m.outcome<>'pending' OR m.player_one IS NULL OR m.player_two IS NULL THEN RAISE EXCEPTION 'Incomplete or inconsistent cup bracket'; END IF;
   SELECT points INTO a FROM public.versioned_competition_score_rows(cu.season_id) WHERE round_id=rd.id AND user_id=m.player_one;
   SELECT points INTO b FROM public.versioned_competition_score_rows(cu.season_id) WHERE round_id=rd.id AND user_id=m.player_two;
   -- Entering rank is calculated only from preceding rounds. Ties in overall
   -- rank fall back to fixed original seed; one absent team forfeits.
   WITH ranks AS (SELECT user_id,rank() OVER(ORDER BY sum(points) DESC)::integer pos
   FROM public.versioned_competition_score_rows(cu.season_id) WHERE round_number<q.round_number GROUP BY user_id)
   SELECT max(pos) FILTER(WHERE user_id=m.player_one),max(pos) FILTER(WHERE user_id=m.player_two) INTO ar,br FROM ranks;
   IF a IS NULL AND b IS NOT NULL THEN win:=m.player_two;result:='forfeit';
   ELSIF b IS NULL AND a IS NOT NULL THEN win:=m.player_one;result:='forfeit';
   ELSIF a>b THEN win:=m.player_one;result:='points';
   ELSIF b>a THEN win:=m.player_two;result:='points';
   ELSIF coalesce(ar,2147483647)<coalesce(br,2147483647) THEN win:=m.player_one;result:='rank_tiebreak';
   ELSIF coalesce(br,2147483647)<coalesce(ar,2147483647) THEN win:=m.player_two;result:='rank_tiebreak';
   ELSE
     SELECT seed INTO STRICT aseed FROM public.versioned_knockout_cup_entrants WHERE cup_id=cu.id AND user_id=m.player_one;
     SELECT seed INTO STRICT bseed FROM public.versioned_knockout_cup_entrants WHERE cup_id=cu.id AND user_id=m.player_two;
     win:=CASE WHEN aseed<bseed THEN m.player_one ELSE m.player_two END;result:='seed_tiebreak';
   END IF;
   UPDATE public.versioned_knockout_cup_matches SET winner_user_id=win,outcome=result,score_one=a,score_two=b,
   entering_rank_one=ar,entering_rank_two=br,settled_at=at_time WHERE cup_id=cu.id AND stage_number=st.stage_number AND match_number=m.match_number;
 END LOOP;
 SELECT array_agg(winner_user_id ORDER BY match_number) INTO winners FROM public.versioned_knockout_cup_matches WHERE cup_id=cu.id AND stage_number=st.stage_number;
 IF cardinality(winners) IS DISTINCT FROM st.match_count OR array_position(winners,NULL) IS NOT NULL THEN RAISE EXCEPTION 'Cup stage lacks winners'; END IF;
 UPDATE public.versioned_knockout_cup_stages SET settled_at=at_time WHERE cup_id=cu.id AND stage_number=st.stage_number;
 IF st.stage_number=cu.stage_count THEN
   IF cardinality(winners)<>1 THEN RAISE EXCEPTION 'Final must have one champion'; END IF;
   UPDATE public.versioned_knockout_cups SET status='completed',champion_user_id=winners[1],completed_at=at_time WHERE id=cu.id;
 ELSE
   FOR k IN 1..(cardinality(winners)/2) LOOP
     UPDATE public.versioned_knockout_cup_matches SET player_one=winners[2*k-1],player_two=winners[2*k]
     WHERE cup_id=cu.id AND stage_number=st.stage_number+1 AND match_number=k AND outcome='pending' AND player_one IS NULL AND player_two IS NULL;
     IF NOT FOUND THEN RAISE EXCEPTION 'Next bracket slot already occupied'; END IF;
   END LOOP;
 END IF;
 RETURN jsonb_build_object('changed',true,'cup_id',cu.id,'stage_number',st.stage_number,'completed',st.stage_number=cu.stage_count);
END $fn$;
REVOKE ALL ON FUNCTION public.settle_versioned_knockout_cup_round(uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.settle_versioned_knockout_cup_round(uuid) TO service_role;

-- Integration point: only after both game modes, scoring, prices and caps
-- have been settled. A failed cup settlement rolls back the finalisation.
CREATE FUNCTION public.settle_versioned_cups_after_finalisation()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE rd record;
BEGIN
 FOR rd IN SELECT id FROM public.rounds WHERE carnival_round_id=NEW.carnival_round_id ORDER BY id LOOP
   PERFORM public.settle_versioned_knockout_cup_round(rd.id);
 END LOOP;
 RETURN NEW;
END $fn$;
REVOKE ALL ON FUNCTION public.settle_versioned_cups_after_finalisation() FROM PUBLIC,anon,authenticated,service_role;
CREATE TRIGGER versioned_cup_finalisation_trigger AFTER INSERT ON public.versioned_carnival_round_finalisations
 FOR EACH ROW EXECUTE FUNCTION public.settle_versioned_cups_after_finalisation();

-- A correction might change qualification, seed or the winner of a settled
-- match. Refuse silent changes; use a separately reviewed cup replay.
CREATE FUNCTION public.guard_versioned_cup_result_correction()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE shared uuid;
BEGIN
 SELECT r.carnival_round_id INTO shared FROM public.race_entries e JOIN public.races r ON r.id=e.race_id WHERE e.id=OLD.race_entry_id;
 IF EXISTS(SELECT 1 FROM public.versioned_knockout_cups cu JOIN public.rounds rd ON rd.id=cu.qualifying_round_id WHERE rd.carnival_round_id=shared)
 OR EXISTS(SELECT 1 FROM public.versioned_knockout_cup_stages st JOIN public.rounds rd ON rd.id=st.round_id WHERE rd.carnival_round_id=shared AND st.settled_at IS NOT NULL)
 THEN RAISE EXCEPTION 'Cup qualification or settled bracket requires reviewed correction'; END IF;
 RETURN NEW;
END $fn$;
REVOKE ALL ON FUNCTION public.guard_versioned_cup_result_correction() FROM PUBLIC,anon,authenticated,service_role;
CREATE TRIGGER versioned_cup_result_correction_guard BEFORE UPDATE OF finishing_position,result_status,is_dead_heat,fantasy_points ON public.race_results
 FOR EACH ROW WHEN(OLD.is_official AND (OLD.finishing_position IS DISTINCT FROM NEW.finishing_position OR OLD.result_status IS DISTINCT FROM NEW.result_status
 OR OLD.is_dead_heat IS DISTINCT FROM NEW.is_dead_heat OR OLD.fantasy_points IS DISTINCT FROM NEW.fantasy_points))
 EXECUTE FUNCTION public.guard_versioned_cup_result_correction();

CREATE FUNCTION public.get_versioned_knockout_cup(p_season_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE s public.seasons%ROWTYPE:=public.require_versioned_competition(p_season_id); cu public.versioned_knockout_cups%ROWTYPE;
BEGIN
 SELECT * INTO cu FROM public.versioned_knockout_cups WHERE season_id=s.id;
 IF NOT FOUND THEN RETURN jsonb_build_object('cup',NULL,'season_id',s.id); END IF;
 RETURN jsonb_build_object('cup',to_jsonb(cu),'entrants',(SELECT jsonb_agg(to_jsonb(e)||jsonb_build_object('display_name',p.display_name) ORDER BY e.seed)
 FROM public.versioned_knockout_cup_entrants e JOIN public.profiles p ON p.id=e.user_id WHERE e.cup_id=cu.id),
 'stages',(SELECT jsonb_agg(to_jsonb(st)||jsonb_build_object('matches',(SELECT jsonb_agg(to_jsonb(m) ORDER BY m.match_number)
 FROM public.versioned_knockout_cup_matches m WHERE m.cup_id=cu.id AND m.stage_number=st.stage_number)) ORDER BY st.stage_number)
 FROM public.versioned_knockout_cup_stages st WHERE st.cup_id=cu.id));
END $fn$;
REVOKE ALL ON FUNCTION public.get_versioned_knockout_cup(uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_versioned_knockout_cup(uuid) TO authenticated;
COMMIT;
