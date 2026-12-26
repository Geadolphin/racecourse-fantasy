-- 024 | Authoritative, append-only Classic salary cap history per competition.
-- Cap carries across skipped rounds; locked historical team amounts are never
-- overwritten. Stale pricing receipts block future cap reads/finalisation.
BEGIN;
CREATE TABLE public.classic_salary_cap_history (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 team_id uuid NOT NULL UNIQUE REFERENCES public.teams(id) ON DELETE RESTRICT,
 season_id uuid NOT NULL REFERENCES public.seasons(id) ON DELETE RESTRICT,
 user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
 round_id uuid NOT NULL REFERENCES public.rounds(id) ON DELETE RESTRICT,
 carnival_round_id uuid NOT NULL,
 carnival_id uuid NOT NULL,
 rule_version_id uuid NOT NULL REFERENCES public.rule_versions(id) ON DELETE RESTRICT,
 salary_cap_before integer NOT NULL CHECK(salary_cap_before>0),
 salary_used integer NOT NULL CHECK(salary_used>=0 AND salary_used<=salary_cap_before),
 net_price_change integer NOT NULL,
 salary_cap_after integer NOT NULL CHECK(salary_cap_after>0),
 pricing_receipt_completed_at timestamptz NOT NULL,
 pricing_history_ids uuid[] NOT NULL CHECK(cardinality(pricing_history_ids)>0),
 selected_horse_ids uuid[] NOT NULL CHECK(cardinality(selected_horse_ids)=cardinality(pricing_history_ids)),
 recorded_at timestamptz NOT NULL DEFAULT now(),
 UNIQUE(season_id,user_id,round_id),
 FOREIGN KEY(carnival_round_id,carnival_id) REFERENCES public.carnival_rounds(id,carnival_id) ON DELETE RESTRICT,
 CHECK(salary_cap_after::bigint=salary_cap_before::bigint+net_price_change)
);
CREATE INDEX classic_cap_history_player_idx ON public.classic_salary_cap_history(season_id,user_id,carnival_round_id);
ALTER TABLE public.classic_salary_cap_history ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.classic_salary_cap_history FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT ON TABLE public.classic_salary_cap_history TO service_role;

CREATE FUNCTION public.get_versioned_classic_salary_cap_for_round(p_round_id uuid,p_user_id uuid)
RETURNS integer LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE
 cr public.carnival_rounds%ROWTYPE;
 cv public.carnivals%ROWTYPE;
 competition_id uuid;
 cap integer;
BEGIN
 IF p_user_id IS NULL OR NOT EXISTS(SELECT 1 FROM public.profiles p WHERE p.id=p_user_id) THEN
   RAISE EXCEPTION 'Known player required';
 END IF;
 SELECT s.id INTO STRICT competition_id FROM public.rounds r JOIN public.seasons s ON s.id=r.season_id
 WHERE r.id=p_round_id AND s.game_mode='classic';
 SELECT c.* INTO STRICT cv FROM public.seasons s JOIN public.carnivals c ON c.id=s.carnival_id WHERE s.id=competition_id;
 SELECT q.* INTO STRICT cr FROM public.rounds r JOIN public.carnival_rounds q ON q.id=r.carnival_round_id
 WHERE r.id=p_round_id AND q.carnival_id=cv.id;
 IF cv.lifecycle_status<>'active' OR NOT EXISTS(SELECT 1 FROM public.rule_versions v WHERE v.id=cv.rule_version_id AND v.status='published') THEN
   RAISE EXCEPTION 'Active Classic carnival with published rules required';
 END IF;
 -- A skipped round with no locked team leaves the cap unchanged. A played
 -- earlier round with missing cap history must be finalised before continuing.
 IF EXISTS(SELECT 1 FROM public.rounds r JOIN public.carnival_rounds q ON q.id=r.carnival_round_id
   WHERE r.season_id=competition_id AND q.round_number<cr.round_number AND
   (q.status<>'completed' OR NOT EXISTS(SELECT 1 FROM public.carnival_round_pricing_runs x WHERE x.carnival_round_id=q.id))) THEN
   RAISE EXCEPTION 'Earlier competition rounds must be completed and priced';
 END IF;
 IF EXISTS(SELECT 1 FROM public.teams t JOIN public.rounds r ON r.id=t.round_id
   JOIN public.carnival_rounds q ON q.id=r.carnival_round_id
   WHERE r.season_id=competition_id AND t.user_id=p_user_id AND q.round_number<cr.round_number
   AND t.status IN ('locked','scored') AND NOT EXISTS(SELECT 1 FROM public.classic_salary_cap_history h WHERE h.team_id=t.id)) THEN
   RAISE EXCEPTION 'Earlier locked team salary cap has not been finalised';
 END IF;
 -- A result replay replaces pricing history IDs. Fail closed rather than
 -- carrying a stale cap into a new round; cap replay will be integrated later.
 IF EXISTS(SELECT 1 FROM public.classic_salary_cap_history h JOIN public.carnival_rounds q ON q.id=h.carnival_round_id
   LEFT JOIN public.carnival_round_pricing_runs x ON x.carnival_round_id=h.carnival_round_id
   WHERE h.season_id=competition_id AND h.user_id=p_user_id AND q.round_number<cr.round_number
   AND (h.rule_version_id<>cv.rule_version_id OR x.completed_at IS DISTINCT FROM h.pricing_receipt_completed_at
     OR (SELECT count(*) FROM public.participant_price_history ph WHERE ph.id=ANY(h.pricing_history_ids)
      AND ph.carnival_round_id=h.carnival_round_id)<>cardinality(h.pricing_history_ids))) THEN
   RAISE EXCEPTION 'Earlier salary cap history is stale after result corrections; cap replay required';
 END IF;
 SELECT h.salary_cap_after INTO cap FROM public.classic_salary_cap_history h
 JOIN public.carnival_rounds q ON q.id=h.carnival_round_id
 WHERE h.season_id=competition_id AND h.user_id=p_user_id AND q.round_number<cr.round_number
 ORDER BY q.round_number DESC,h.id LIMIT 1;
 RETURN coalesce(cap,public.get_versioned_starting_salary_cap(cv.rule_version_id,'classic'));
END $fn$;

CREATE FUNCTION public.finalise_versioned_classic_team_salary_cap(p_team_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE
 t public.teams%ROWTYPE;
 cv public.carnivals%ROWTYPE;
 cr public.carnival_rounds%ROWTYPE;
 competition_id uuid;
 previous_cap integer;
 existing public.classic_salary_cap_history%ROWTYPE;
 preview jsonb;
 ph_ids uuid[];
 horse_ids uuid[];
BEGIN
 SELECT * INTO STRICT t FROM public.teams q WHERE q.id=p_team_id;
 SELECT s.id INTO STRICT competition_id FROM public.rounds r JOIN public.seasons s ON s.id=r.season_id
 WHERE r.id=t.round_id AND s.game_mode='classic';
 SELECT c.* INTO STRICT cv FROM public.seasons s JOIN public.carnivals c ON c.id=s.carnival_id
 WHERE s.id=competition_id FOR SHARE OF c;
 SELECT q.* INTO STRICT cr FROM public.rounds r JOIN public.carnival_rounds q ON q.id=r.carnival_round_id
 WHERE r.id=t.round_id AND q.carnival_id=cv.id FOR SHARE OF q;
 SELECT * INTO STRICT t FROM public.teams q WHERE q.id=p_team_id FOR UPDATE;
 IF cv.lifecycle_status<>'active' OR cr.status<>'completed' OR t.round_id IS DISTINCT FROM
  (SELECT r.id FROM public.rounds r WHERE r.id=t.round_id AND r.season_id=competition_id AND r.carnival_round_id=cr.id) THEN
   RAISE EXCEPTION 'Classic team must belong to a completed active carnival round';
 END IF;
 previous_cap:=public.get_versioned_classic_salary_cap_for_round(t.round_id,t.user_id);
 preview:=public.preview_versioned_classic_team_salary_cap(t.id);
 IF t.salary_cap IS DISTINCT FROM previous_cap THEN RAISE EXCEPTION 'Locked team cap differs from authoritative preceding cap'; END IF;
 SELECT array_agg(h.id ORDER BY ts.id),array_agg(e.horse_id ORDER BY ts.id)
 INTO ph_ids,horse_ids FROM public.team_selections ts JOIN public.race_entries e ON e.id=ts.race_entry_id
 JOIN public.carnival_participant_prices p ON p.carnival_id=cv.id AND p.horse_id=e.horse_id
 JOIN public.participant_price_history h ON h.carnival_round_id=cr.id AND h.participant_price_id=p.id WHERE ts.team_id=t.id;
 SELECT * INTO existing FROM public.classic_salary_cap_history h WHERE h.team_id=t.id;
 IF FOUND THEN
   IF existing.pricing_history_ids IS DISTINCT FROM ph_ids OR existing.selected_horse_ids IS DISTINCT FROM horse_ids
   OR existing.pricing_receipt_completed_at IS DISTINCT FROM (preview->>'pricing_receipt_completed_at')::timestamptz
   OR existing.salary_cap_before<>previous_cap OR existing.salary_cap_after<>(preview->>'salary_cap_after')::integer
   OR existing.salary_used<>(preview->>'salary_used')::integer THEN
     RAISE EXCEPTION 'Existing team salary cap history is stale; correction replay required';
   END IF;
   RETURN to_jsonb(existing)||jsonb_build_object('applied',false);
 END IF;
 IF EXISTS(SELECT 1 FROM public.classic_salary_cap_history h JOIN public.carnival_rounds q ON q.id=h.carnival_round_id
   WHERE h.season_id=competition_id AND h.user_id=t.user_id AND q.round_number>=cr.round_number) THEN
   RAISE EXCEPTION 'Classic cap history must be finalised in round order';
 END IF;
 INSERT INTO public.classic_salary_cap_history(team_id,season_id,user_id,round_id,carnival_round_id,carnival_id,rule_version_id,
   salary_cap_before,salary_used,net_price_change,salary_cap_after,pricing_receipt_completed_at,pricing_history_ids,selected_horse_ids)
 VALUES(t.id,competition_id,t.user_id,t.round_id,cr.id,cv.id,cv.rule_version_id,previous_cap,(preview->>'salary_used')::integer,
  (preview->>'net_price_change')::integer,(preview->>'salary_cap_after')::integer,
  (preview->>'pricing_receipt_completed_at')::timestamptz,ph_ids,horse_ids)
 RETURNING * INTO existing;
 RETURN to_jsonb(existing)||jsonb_build_object('applied',true);
END $fn$;

REVOKE ALL ON FUNCTION public.get_versioned_classic_salary_cap_for_round(uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.finalise_versioned_classic_team_salary_cap(uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_versioned_classic_salary_cap_for_round(uuid,uuid),public.finalise_versioned_classic_team_salary_cap(uuid) TO service_role;
DO $tests$
DECLARE sig text;
BEGIN
 FOREACH sig IN ARRAY ARRAY['public.get_versioned_classic_salary_cap_for_round(uuid,uuid)','public.finalise_versioned_classic_team_salary_cap(uuid)']
 LOOP IF has_function_privilege('anon',sig,'EXECUTE') OR has_function_privilege('authenticated',sig,'EXECUTE')
 OR NOT has_function_privilege('service_role',sig,'EXECUTE') THEN RAISE EXCEPTION '024 incorrect grants'; END IF; END LOOP;
 IF NOT EXISTS(SELECT 1 FROM pg_catalog.pg_class WHERE oid='public.classic_salary_cap_history'::regclass AND relrowsecurity)
 OR has_table_privilege('anon','public.classic_salary_cap_history','SELECT')
 OR has_table_privilege('authenticated','public.classic_salary_cap_history','SELECT')
 OR has_table_privilege('service_role','public.classic_salary_cap_history','INSERT')
 OR has_table_privilege('service_role','public.classic_salary_cap_history','UPDATE')
 OR has_table_privilege('service_role','public.classic_salary_cap_history','DELETE') THEN
 RAISE EXCEPTION '024 history protection failed'; END IF;
 RAISE NOTICE '024: Classic cap ledger and carry-forward functions installed';
END $tests$;
COMMIT;
