BEGIN;
ALTER TABLE public.carnivals ADD COLUMN lifecycle_status text NOT NULL DEFAULT 'draft' CHECK (lifecycle_status IN ('draft','active','completed','archived'));
ALTER TABLE public.carnivals ADD COLUMN archived_at timestamptz;
ALTER TABLE public.carnivals ADD CONSTRAINT carnival_archive_timestamp CHECK ((lifecycle_status = 'archived') = (archived_at IS NOT NULL));
DO $$ BEGIN
 IF EXISTS (SELECT 1 FROM public.carnivals c WHERE c.year=2026 AND (NOT EXISTS (SELECT 1 FROM public.rounds r WHERE r.carnival_id=c.id) OR EXISTS (SELECT 1 FROM public.rounds r WHERE r.carnival_id=c.id AND r.status <> 'completed') OR EXISTS (SELECT 1 FROM public.races a JOIN public.rounds r ON r.id=a.round_id WHERE r.carnival_id=c.id AND a.status NOT IN ('official','abandoned','cancelled')))) THEN RAISE EXCEPTION 'Legacy carnival not ready for archive'; END IF;
END $$;
UPDATE public.carnivals SET lifecycle_status='archived', archived_at=now() WHERE year=2026;
CREATE FUNCTION public.guard_published_rule_version() RETURNS trigger LANGUAGE plpgsql SET search_path='' AS $$ BEGIN
 IF OLD.status='published' THEN RAISE EXCEPTION 'Published rule version is immutable'; END IF;
 IF TG_OP='DELETE' THEN RETURN OLD; END IF; RETURN NEW;
END $$;
CREATE TRIGGER protect_published_version BEFORE UPDATE OR DELETE ON public.rule_versions FOR EACH ROW EXECUTE FUNCTION public.guard_published_rule_version();
CREATE FUNCTION public.guard_published_rule_rows() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE v uuid; s text;
BEGIN
 FOR v IN SELECT DISTINCT x FROM unnest(ARRAY[CASE WHEN TG_OP <> 'INSERT' THEN OLD.rule_version_id END, CASE WHEN TG_OP <> 'DELETE' THEN NEW.rule_version_id END]) x WHERE x IS NOT NULL ORDER BY x LOOP
 SELECT status INTO s FROM public.rule_versions WHERE id=v FOR SHARE;
 IF s='published' THEN RAISE EXCEPTION 'Published rule rows are immutable'; END IF;
 END LOOP;
 IF TG_OP='DELETE' THEN RETURN OLD; END IF; RETURN NEW;
END $$;
DO $$ DECLARE t text; BEGIN FOREACH t IN ARRAY ARRAY['versioned_scoring_rules','versioned_price_change_rules','versioned_projection_form_rules','versioned_competition_settings','versioned_pricing_parameters','versioned_prize_money_tiers','versioned_finishing_bonuses','versioned_bonus_weights'] LOOP
 EXECUTE format('CREATE TRIGGER protect_published_rules BEFORE INSERT OR UPDATE OR DELETE ON public.%I FOR EACH ROW EXECUTE FUNCTION public.guard_published_rule_rows()',t);
END LOOP; END $$;
CREATE FUNCTION public.guard_archived_carnival() RETURNS trigger LANGUAGE plpgsql SET search_path='' AS $$ BEGIN
 IF OLD.lifecycle_status='archived' THEN RAISE EXCEPTION 'Archived carnival is immutable'; END IF;
 IF TG_OP='DELETE' THEN RETURN OLD; END IF; RETURN NEW;
END $$;
CREATE TRIGGER protect_archived_carnival BEFORE UPDATE OR DELETE ON public.carnivals FOR EACH ROW EXECUTE FUNCTION public.guard_archived_carnival();
-- Resolve both old and new parent paths; lock the carnival against concurrent archival.
CREATE FUNCTION public.guard_archived_competition_row() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE j jsonb; cid uuid; state text;
BEGIN
 FOR j IN SELECT x FROM jsonb_array_elements(jsonb_build_array(CASE WHEN TG_OP <> 'INSERT' THEN to_jsonb(OLD) END, CASE WHEN TG_OP <> 'DELETE' THEN to_jsonb(NEW) END)) x WHERE x <> 'null'::jsonb LOOP
 cid := NULL;
 EXECUTE TG_ARGV[0] INTO cid USING j;
 IF cid IS NOT NULL THEN
 SELECT lifecycle_status INTO state FROM public.carnivals WHERE id=cid FOR SHARE;
 IF state='archived' THEN RAISE EXCEPTION 'Archived competition record is immutable: %', TG_TABLE_NAME; END IF;
 END IF;
 END LOOP;
 IF TG_OP='DELETE' THEN RETURN OLD; END IF; RETURN NEW;
END $$;
DO $$ DECLARE r record; BEGIN FOR r IN SELECT * FROM (VALUES
 ('seasons','SELECT ($1->>''carnival_id'')::uuid'),
 ('rounds','SELECT ($1->>''carnival_id'')::uuid'),
 ('carnival_rounds','SELECT ($1->>''carnival_id'')::uuid'),
 ('races','SELECT carnival_id FROM public.carnival_rounds WHERE id=($1->>''carnival_round_id'')::uuid'),
 ('race_meetings','SELECT carnival_id FROM public.carnival_rounds WHERE id=($1->>''carnival_round_id'')::uuid'),
 ('race_entries','SELECT r.carnival_id FROM public.races a JOIN public.rounds r ON r.id=a.round_id WHERE a.id=($1->>''race_id'')::uuid'),
 ('race_results','SELECT r.carnival_id FROM public.race_entries e JOIN public.races a ON a.id=e.race_id JOIN public.rounds r ON r.id=a.round_id WHERE e.id=($1->>''race_entry_id'')::uuid'),
 ('teams','SELECT carnival_id FROM public.rounds WHERE id=($1->>''round_id'')::uuid'),
 ('team_selections','SELECT r.carnival_id FROM public.teams t JOIN public.rounds r ON r.id=t.round_id WHERE t.id=($1->>''team_id'')::uuid'),
 ('player_round_scores','SELECT carnival_id FROM public.rounds WHERE id=($1->>''round_id'')::uuid'),
 ('player_season_scores','SELECT carnival_id FROM public.seasons WHERE id=($1->>''season_id'')::uuid'),
 ('horse_price_history','SELECT r.carnival_id FROM public.races a JOIN public.rounds r ON r.id=a.round_id WHERE a.id=($1->>''race_id'')::uuid'),
 ('horse_form_runs','SELECT r.carnival_id FROM public.races a JOIN public.rounds r ON r.id=a.round_id WHERE a.id=($1->>''race_id'')::uuid'),
 ('carnival_participant_prices','SELECT ($1->>''carnival_id'')::uuid'),
 ('participant_performance_history','SELECT ($1->>''carnival_id'')::uuid'),
 ('participant_price_history','SELECT ($1->>''carnival_id'')::uuid')
 ) AS v(t,q) LOOP EXECUTE format('CREATE TRIGGER protect_archived_rows BEFORE INSERT OR UPDATE OR DELETE ON public.%I FOR EACH ROW EXECUTE FUNCTION public.guard_archived_competition_row(%L)',r.t,r.q); END LOOP; END $$;
-- Restrict identity deletion before cascading children can disappear.
ALTER TABLE public.teams DROP CONSTRAINT teams_user_id_fkey, ADD CONSTRAINT teams_user_id_fkey FOREIGN KEY(user_id) REFERENCES public.profiles(id) ON DELETE RESTRICT;
ALTER TABLE public.horse_price_history DROP CONSTRAINT horse_price_history_horse_id_fkey, ADD CONSTRAINT horse_price_history_horse_id_fkey FOREIGN KEY(horse_id) REFERENCES public.horses(id) ON DELETE RESTRICT;
ALTER TABLE public.stable_round_lineup_members DROP CONSTRAINT stable_round_lineup_members_squad_member_id_fkey, ADD CONSTRAINT stable_round_lineup_members_squad_member_id_fkey FOREIGN KEY(squad_member_id) REFERENCES public.stable_squad_members(id) ON DELETE RESTRICT;
REVOKE ALL ON FUNCTION public.guard_published_rule_version(), public.guard_published_rule_rows(), public.guard_archived_carnival(), public.guard_archived_competition_row() FROM PUBLIC, anon, authenticated, service_role;
COMMIT;
