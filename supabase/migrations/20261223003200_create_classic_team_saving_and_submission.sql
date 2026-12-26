-- 032 | Atomic draft saving and submission with vice-captain support.
-- Legacy selections remain unmarked and use the existing race-limit trigger.
-- The new version-aware path requires a validated, server-priced roster.
BEGIN;
ALTER TABLE public.team_selections
 ADD COLUMN is_vice_captain boolean NOT NULL DEFAULT false,
 ADD COLUMN selection_rule_version_id uuid REFERENCES public.rule_versions(id) ON DELETE RESTRICT,
 ADD CONSTRAINT team_selections_distinct_captain_roles CHECK(NOT(is_captain AND is_vice_captain));
CREATE UNIQUE INDEX team_selections_one_vice_captain_per_team
 ON public.team_selections(team_id) WHERE is_vice_captain;

CREATE FUNCTION public.check_versioned_classic_selection()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE v_rule uuid; v_code text; v_mode text; v_round uuid; v_race uuid;
 v_field integer; v_count integer; v_limit integer; v_settings jsonb;
BEGIN
 SELECT c.rule_version_id,rv.code,s.game_mode,r.carnival_round_id
 INTO STRICT v_rule,v_code,v_mode,v_round FROM public.teams t
 JOIN public.rounds r ON r.id=t.round_id JOIN public.seasons s ON s.id=r.season_id
 JOIN public.carnivals c ON c.id=s.carnival_id JOIN public.rule_versions rv ON rv.id=c.rule_version_id
 WHERE t.id=NEW.team_id;
 IF v_code='2026-legacy' THEN
   IF NEW.selection_rule_version_id IS NOT NULL OR NEW.is_vice_captain THEN
     RAISE EXCEPTION 'Legacy team cannot use versioned selection metadata';
   END IF;
   RETURN NEW;
 END IF;
 IF v_mode<>'classic' OR NEW.selection_rule_version_id IS DISTINCT FROM v_rule THEN
   RAISE EXCEPTION 'New Classic selections require their matching rule version';
 END IF;
 SELECT r.id INTO STRICT v_race FROM public.race_entries e JOIN public.races r ON r.id=e.race_id
 WHERE e.id=NEW.race_entry_id AND r.carnival_round_id=v_round AND NOT e.is_emergency;
 SELECT settings INTO STRICT v_settings FROM public.versioned_competition_settings
 WHERE rule_version_id=v_rule AND game_mode='classic';
 SELECT count(*) INTO v_field FROM public.race_entries WHERE race_id=v_race AND NOT is_emergency;
 SELECT (x->>'limit')::integer INTO v_limit FROM jsonb_array_elements(v_settings->'race_limits') x
 WHERE x->>'max_field' IS NULL OR (x->>'max_field')::integer>=v_field
 ORDER BY (x->>'max_field')::integer NULLS LAST LIMIT 1;
 SELECT count(*) INTO v_count FROM public.team_selections ts JOIN public.race_entries e ON e.id=ts.race_entry_id
 WHERE ts.team_id=NEW.team_id AND e.race_id=v_race AND ts.id IS DISTINCT FROM NEW.id;
 IF v_limit IS NULL OR v_limit<=0 OR v_count>=v_limit THEN RAISE EXCEPTION 'Versioned race selection limit exceeded'; END IF;
 RETURN NEW;
END $fn$;
REVOKE ALL ON FUNCTION public.check_versioned_classic_selection() FROM PUBLIC,anon,authenticated,service_role;
-- The inspected legacy trigger fires for these exact events. Preserve its
-- function and event list; only unmarked legacy rows use it.
DROP TRIGGER trg_enforce_team_race_limit ON public.team_selections;
CREATE TRIGGER trg_enforce_team_race_limit BEFORE INSERT OR UPDATE OF race_entry_id,team_id
 ON public.team_selections FOR EACH ROW
 WHEN (NEW.selection_rule_version_id IS NULL)
 EXECUTE FUNCTION public.enforce_team_race_limit();
CREATE TRIGGER trg_check_versioned_classic_selection BEFORE INSERT OR UPDATE OF race_entry_id,team_id,selection_rule_version_id
 ON public.team_selections FOR EACH ROW EXECUTE FUNCTION public.check_versioned_classic_selection();

CREATE FUNCTION public.save_versioned_classic_round_team(
 p_round_id uuid,p_user_id uuid,p_entry_ids uuid[],
 p_captain_entry_id uuid,p_vice_captain_entry_id uuid,p_status text
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE v_carnival uuid; v_shared_round uuid; v_rule uuid; v_lockout timestamptz;
 v_team public.teams%ROWTYPE; v_valid jsonb; v_now timestamptz; v_count integer;
BEGIN
 IF p_user_id IS NULL OR p_round_id IS NULL THEN RAISE EXCEPTION 'Player and round required'; END IF;
 -- Server must pass the authenticated user's ID, never a client-supplied ID.
 -- Serialize autosaves for this user/round; different players can save concurrently.
 PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('classic-save|'||p_round_id::text||'|'||p_user_id::text,0));
 SELECT s.carnival_id,r.carnival_round_id INTO STRICT v_carnival,v_shared_round
 FROM public.rounds r JOIN public.seasons s ON s.id=r.season_id WHERE r.id=p_round_id AND s.game_mode='classic';
 -- Match the pricing/lockout lock order: carnival first, then shared round.
 PERFORM 1 FROM public.carnivals WHERE id=v_carnival FOR SHARE;
 SELECT lockout_at INTO STRICT v_lockout FROM public.carnival_rounds WHERE id=v_shared_round AND carnival_id=v_carnival FOR SHARE;
 PERFORM 1 FROM public.rounds WHERE id=p_round_id FOR SHARE;
 -- Prevent changes to race eligibility, field size or scratches during validation
 -- and writing. All player saves acquire compatible share locks.
 PERFORM 1 FROM public.races WHERE carnival_round_id=v_shared_round ORDER BY id FOR SHARE;
 PERFORM 1 FROM public.race_entries e JOIN public.races r ON r.id=e.race_id
 WHERE r.carnival_round_id=v_shared_round ORDER BY e.id FOR SHARE OF e;
 PERFORM 1 FROM public.racecourses rc WHERE EXISTS(SELECT 1 FROM public.races r WHERE r.carnival_round_id=v_shared_round AND r.racecourse_id=rc.id)
 ORDER BY rc.id FOR SHARE;
 SELECT * INTO v_team FROM public.teams t WHERE t.round_id=p_round_id AND t.user_id=p_user_id FOR UPDATE;
 IF FOUND AND (v_team.status NOT IN ('draft','submitted') OR v_team.locked_at IS NOT NULL
 OR coalesce(v_team.auto_filled,false) OR coalesce(v_team.autofilled_horse_count,0)<>0) THEN
   RAISE EXCEPTION 'Only manually created, unlocked draft/submitted teams can be edited';
 END IF;
 v_valid:=public.validate_versioned_classic_team_selection(p_round_id,p_user_id,p_entry_ids,
    p_captain_entry_id,p_vice_captain_entry_id,p_status);
 v_rule:=(v_valid->>'rule_version_id')::uuid;
 v_now:=clock_timestamp();
 IF v_now>=v_lockout THEN RAISE EXCEPTION 'Lockout reached before save'; END IF;
 IF v_team.id IS NULL THEN
   INSERT INTO public.teams(user_id,round_id,status,salary_cap,salary_used,submitted_at,auto_filled,autofilled_horse_count)
   VALUES(p_user_id,p_round_id,p_status,(v_valid->>'salary_cap')::integer,(v_valid->>'salary_used')::integer,
    CASE WHEN p_status='submitted' THEN v_now ELSE NULL END,false,0)
   RETURNING * INTO v_team;
 ELSE
   UPDATE public.teams SET status=p_status,salary_cap=(v_valid->>'salary_cap')::integer,
    salary_used=(v_valid->>'salary_used')::integer,
    submitted_at=CASE WHEN p_status='submitted' THEN coalesce(v_team.submitted_at,v_now) ELSE NULL END,
    updated_at=v_now WHERE id=v_team.id RETURNING * INTO v_team;
 END IF;
 -- Retain row identity for selections that remain. Clear previous role flags
 -- first so changes do not conflict with the unique captain/VC indexes.
 DELETE FROM public.team_selections WHERE team_id=v_team.id AND NOT(race_entry_id=ANY(p_entry_ids));
 UPDATE public.team_selections SET is_captain=false,is_vice_captain=false
 WHERE team_id=v_team.id AND (is_captain OR is_vice_captain);
 UPDATE public.team_selections ts
 SET selected_price=(x.sel->>'selected_price')::integer,
    is_captain=(x.sel->>'is_captain')::boolean,is_vice_captain=(x.sel->>'is_vice_captain')::boolean,
    selection_rule_version_id=v_rule,updated_at=v_now
 FROM jsonb_array_elements(v_valid->'selections') x(sel)
 WHERE ts.team_id=v_team.id AND ts.race_entry_id=(x.sel->>'race_entry_id')::uuid;
 INSERT INTO public.team_selections(team_id,race_entry_id,selected_price,is_captain,is_vice_captain,selection_rule_version_id)
 SELECT v_team.id,(x.sel->>'race_entry_id')::uuid,(x.sel->>'selected_price')::integer,
   (x.sel->>'is_captain')::boolean,(x.sel->>'is_vice_captain')::boolean,v_rule
 FROM jsonb_array_elements(v_valid->'selections') x(sel)
 WHERE NOT EXISTS(SELECT 1 FROM public.team_selections ts WHERE ts.team_id=v_team.id AND ts.race_entry_id=(x.sel->>'race_entry_id')::uuid);
 SELECT count(*) INTO v_count FROM public.team_selections WHERE team_id=v_team.id;
 IF v_count<>(v_valid->>'selected_count')::integer OR clock_timestamp()>=v_lockout THEN
   RAISE EXCEPTION 'Save did not complete before lockout or roster count changed; transaction rolled back';
 END IF;
 RETURN v_valid||jsonb_build_object('success',true,'team_id',v_team.id,'saved_at',v_now,
   'submitted_at',v_team.submitted_at);
END $fn$;
REVOKE ALL ON FUNCTION public.save_versioned_classic_round_team(uuid,uuid,uuid[],uuid,uuid,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.save_versioned_classic_round_team(uuid,uuid,uuid[],uuid,uuid,text) TO service_role;
COMMIT;
