-- 026 | Stable full-ownership salary cap ledger and current squad balances.
-- Non-running owned participants have zero movement; bench members count.
BEGIN;
CREATE TABLE public.stable_salary_cap_history (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 ownership_snapshot_id uuid NOT NULL UNIQUE REFERENCES public.stable_round_ownership_snapshots(id) ON DELETE RESTRICT,
 squad_id uuid NOT NULL REFERENCES public.stable_squads(id) ON DELETE RESTRICT,
 season_id uuid NOT NULL REFERENCES public.seasons(id) ON DELETE RESTRICT,
 user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
 round_id uuid NOT NULL REFERENCES public.rounds(id) ON DELETE RESTRICT,
 carnival_round_id uuid NOT NULL,
 carnival_id uuid NOT NULL,
 rule_version_id uuid NOT NULL REFERENCES public.rule_versions(id) ON DELETE RESTRICT,
 salary_cap_before integer NOT NULL CHECK(salary_cap_before>0),
 owned_cost integer NOT NULL CHECK(owned_cost>0 AND owned_cost<=salary_cap_before),
 net_price_change integer NOT NULL,
 salary_cap_after integer NOT NULL CHECK(salary_cap_after>0),
 pricing_receipt_completed_at timestamptz NOT NULL,
 movements jsonb NOT NULL CHECK(jsonb_typeof(movements)='array'),
 recorded_at timestamptz NOT NULL DEFAULT now(),
 UNIQUE(squad_id,round_id),
 FOREIGN KEY(carnival_round_id,carnival_id) REFERENCES public.carnival_rounds(id,carnival_id) ON DELETE RESTRICT,
 CHECK(salary_cap_after::bigint=salary_cap_before::bigint+net_price_change)
);
ALTER TABLE public.stable_salary_cap_history ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.stable_salary_cap_history FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT ON TABLE public.stable_salary_cap_history TO service_role;

-- Private helper: membership comes exclusively from the frozen snapshot,
-- and absent participants get zero only if the coordinated receipt proves absence.
CREATE FUNCTION public.build_versioned_stable_cap_movements(p_snapshot_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=''
AS $fn$
DECLARE
 snap public.stable_round_ownership_snapshots%ROWTYPE;
 rec public.carnival_round_pricing_runs%ROWTYPE;
 item jsonb; pp public.carnival_participant_prices%ROWTYPE;
 ph public.participant_price_history%ROWTYPE;
 entered boolean; has_log boolean; output jsonb:='[]'::jsonb;
BEGIN
 SELECT * INTO STRICT snap FROM public.stable_round_ownership_snapshots s WHERE s.id=p_snapshot_id;
 SELECT * INTO STRICT rec FROM public.carnival_round_pricing_runs r WHERE r.carnival_round_id=snap.carnival_round_id;
 IF snap.frozen_at IS NULL OR rec.rule_version_id<>snap.rule_version_id
 OR jsonb_typeof(rec.pricing_inputs->'entries') IS DISTINCT FROM 'array' THEN
   RAISE EXCEPTION 'Frozen ownership and complete matching pricing receipt required';
 END IF;
 FOR item IN SELECT value FROM jsonb_array_elements(snap.members)
 LOOP
   SELECT * INTO STRICT pp FROM public.carnival_participant_prices p WHERE p.id=(item->>'participant_price_id')::uuid
   AND p.carnival_id=snap.carnival_id AND p.participant_type=item->>'participant_type';
   SELECT EXISTS(SELECT 1 FROM jsonb_array_elements(rec.pricing_inputs->'entries') e(v)
   WHERE e.v->>(pp.participant_type||'_id')=coalesce(pp.horse_id,pp.jockey_id,pp.trainer_id)::text) INTO entered;
   SELECT * INTO ph FROM public.participant_price_history h WHERE h.participant_price_id=pp.id AND h.carnival_round_id=snap.carnival_round_id;
   has_log:=FOUND;
   IF entered IS DISTINCT FROM has_log OR (has_log AND ph.rule_version_id<>snap.rule_version_id) THEN
     RAISE EXCEPTION 'Missing or unexpected participant round price ledger';
   END IF;
   output:=output||jsonb_build_array(item||jsonb_build_object('round_price_change',CASE WHEN has_log THEN ph.price_change ELSE 0 END,
      'price_history_id',CASE WHEN has_log THEN ph.id ELSE NULL END));
 END LOOP;
 RETURN output;
END $fn$;
REVOKE ALL ON FUNCTION public.build_versioned_stable_cap_movements(uuid) FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION public.get_versioned_stable_salary_cap_for_round(p_squad_id uuid,p_round_id uuid)
RETURNS integer LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE sq public.stable_squads%ROWTYPE; cv public.carnivals%ROWTYPE; cr public.carnival_rounds%ROWTYPE; cap integer;
BEGIN
 SELECT * INTO STRICT sq FROM public.stable_squads s WHERE s.id=p_squad_id;
 SELECT c.* INTO STRICT cv FROM public.seasons s JOIN public.carnivals c ON c.id=s.carnival_id WHERE s.id=sq.season_id AND s.game_mode='stable';
 SELECT q.* INTO STRICT cr FROM public.rounds r JOIN public.carnival_rounds q ON q.id=r.carnival_round_id
 WHERE r.id=p_round_id AND r.season_id=sq.season_id AND q.carnival_id=cv.id;
 IF cv.lifecycle_status<>'active' OR NOT EXISTS(SELECT 1 FROM public.rule_versions v WHERE v.id=cv.rule_version_id AND v.status='published') THEN RAISE EXCEPTION 'Active Stable carnival with published rules required'; END IF;
 IF EXISTS(SELECT 1 FROM public.rounds r JOIN public.carnival_rounds q ON q.id=r.carnival_round_id
   WHERE r.season_id=sq.season_id AND q.round_number<cr.round_number
   AND (q.status<>'completed' OR NOT EXISTS(SELECT 1 FROM public.carnival_round_pricing_runs x WHERE x.carnival_round_id=q.id))) THEN
   RAISE EXCEPTION 'Earlier competition rounds must be completed and priced';
 END IF;
 IF EXISTS(SELECT 1 FROM public.stable_round_ownership_snapshots s JOIN public.carnival_rounds q ON q.id=s.carnival_round_id
  WHERE s.squad_id=sq.id AND q.round_number<cr.round_number AND NOT EXISTS(SELECT 1 FROM public.stable_salary_cap_history h WHERE h.ownership_snapshot_id=s.id)) THEN
   RAISE EXCEPTION 'Earlier ownership cap has not been finalised';
 END IF;
 IF EXISTS(SELECT 1 FROM public.rounds r JOIN public.carnival_rounds q ON q.id=r.carnival_round_id
 WHERE r.season_id=sq.season_id AND q.round_number<cr.round_number
 AND EXISTS(SELECT 1 FROM public.stable_round_ownership_snapshots s JOIN public.carnival_rounds k ON k.id=s.carnival_round_id
   WHERE s.squad_id=sq.id AND s.frozen_at IS NOT NULL AND k.round_number<q.round_number)
 AND NOT EXISTS(SELECT 1 FROM public.stable_round_ownership_snapshots s WHERE s.squad_id=sq.id AND s.round_id=r.id AND s.frozen_at IS NOT NULL)) THEN
   RAISE EXCEPTION 'Missing ownership snapshot after Stable participation began';
 END IF;
 IF EXISTS(SELECT 1 FROM public.stable_salary_cap_history h JOIN public.carnival_rounds q ON q.id=h.carnival_round_id
 LEFT JOIN public.carnival_round_pricing_runs x ON x.carnival_round_id=h.carnival_round_id
 WHERE h.squad_id=sq.id AND q.round_number<cr.round_number AND
 (h.rule_version_id<>cv.rule_version_id OR x.completed_at IS DISTINCT FROM h.pricing_receipt_completed_at
 OR EXISTS(SELECT 1 FROM jsonb_array_elements(h.movements) m(v) WHERE m.v->>'price_history_id' IS NOT NULL
 AND NOT EXISTS(SELECT 1 FROM public.participant_price_history ph WHERE ph.id=(m.v->>'price_history_id')::uuid AND ph.carnival_round_id=h.carnival_round_id)))) THEN
   RAISE EXCEPTION 'Earlier Stable cap history is stale; correction replay required';
 END IF;
 SELECT h.salary_cap_after INTO cap FROM public.stable_salary_cap_history h JOIN public.carnival_rounds q ON q.id=h.carnival_round_id
 WHERE h.squad_id=sq.id AND q.round_number<cr.round_number ORDER BY q.round_number DESC,h.id LIMIT 1;
 RETURN coalesce(cap,public.get_versioned_starting_salary_cap(cv.rule_version_id,'stable'));
END $fn$;

CREATE FUNCTION public.finalise_versioned_stable_salary_cap(p_squad_id uuid,p_round_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE
 sq public.stable_squads%ROWTYPE; cv public.carnivals%ROWTYPE; cr public.carnival_rounds%ROWTYPE;
 snap public.stable_round_ownership_snapshots%ROWTYPE; rec public.carnival_round_pricing_runs%ROWTYPE;
 old public.stable_salary_cap_history%ROWTYPE; cap integer; movement jsonb; budget jsonb; current_cost bigint;
BEGIN
 SELECT * INTO STRICT sq FROM public.stable_squads s WHERE s.id=p_squad_id;
 SELECT c.* INTO STRICT cv FROM public.seasons s JOIN public.carnivals c ON c.id=s.carnival_id WHERE s.id=sq.season_id AND s.game_mode='stable' FOR SHARE OF c;
 SELECT q.* INTO STRICT cr FROM public.rounds r JOIN public.carnival_rounds q ON q.id=r.carnival_round_id WHERE r.id=p_round_id AND r.season_id=sq.season_id AND q.carnival_id=cv.id FOR SHARE OF q;
 SELECT * INTO STRICT sq FROM public.stable_squads s WHERE s.id=p_squad_id FOR UPDATE;
 SELECT * INTO STRICT snap FROM public.stable_round_ownership_snapshots s WHERE s.squad_id=sq.id AND s.round_id=p_round_id;
 SELECT * INTO STRICT rec FROM public.carnival_round_pricing_runs r WHERE r.carnival_round_id=cr.id;
 IF cv.lifecycle_status<>'active' OR cr.status<>'completed' OR snap.frozen_at IS NULL OR snap.season_id<>sq.season_id OR snap.user_id<>sq.user_id
 OR snap.carnival_round_id<>cr.id OR snap.rule_version_id<>cv.rule_version_id OR rec.rule_version_id<>cv.rule_version_id THEN RAISE EXCEPTION 'Matching completed round and frozen Stable ownership required'; END IF;
 cap:=public.get_versioned_stable_salary_cap_for_round(sq.id,p_round_id);
 movement:=public.build_versioned_stable_cap_movements(snap.id);
 budget:=public.calculate_versioned_stable_salary_cap(cv.rule_version_id,cap,movement);
 IF snap.salary_cap<>cap OR snap.owned_cost<>(budget->>'salary_used')::integer THEN RAISE EXCEPTION 'Frozen Stable cap differs from authoritative preceding cap or ownership cost'; END IF;
 SELECT * INTO old FROM public.stable_salary_cap_history h WHERE h.ownership_snapshot_id=snap.id;
 IF FOUND THEN
   IF old.movements IS DISTINCT FROM movement OR old.pricing_receipt_completed_at IS DISTINCT FROM rec.completed_at
   OR old.salary_cap_before<>cap OR old.salary_cap_after<>(budget->>'salary_cap_after')::integer THEN RAISE EXCEPTION 'Existing Stable cap history is stale; correction replay required'; END IF;
   RETURN to_jsonb(old)||jsonb_build_object('applied',false);
 END IF;
 IF EXISTS(SELECT 1 FROM public.carnival_round_pricing_runs x JOIN public.carnival_rounds q ON q.id=x.carnival_round_id WHERE x.carnival_id=cv.id AND q.round_number>cr.round_number)
 OR sq.salary_cap<>cap OR public.build_versioned_stable_ownership_inputs(sq.id,cr.id) IS DISTINCT FROM snap.members THEN
   RAISE EXCEPTION 'Finalise Stable cap before later pricing or trades; review current squad';
 END IF;
 SELECT sum(p.current_price::bigint) INTO current_cost FROM jsonb_array_elements(snap.members) m(v)
 JOIN public.carnival_participant_prices p ON p.id=(m.v->>'participant_price_id')::uuid;
 IF current_cost IS DISTINCT FROM (budget->>'salary_used')::bigint+(budget->>'net_price_change')::bigint
 OR current_cost>(budget->>'salary_cap_after')::bigint THEN RAISE EXCEPTION 'Current owned values do not reconcile with round movements'; END IF;
 INSERT INTO public.stable_salary_cap_history(ownership_snapshot_id,squad_id,season_id,user_id,round_id,carnival_round_id,carnival_id,rule_version_id,
 salary_cap_before,owned_cost,net_price_change,salary_cap_after,pricing_receipt_completed_at,movements)
 VALUES(snap.id,sq.id,sq.season_id,sq.user_id,p_round_id,cr.id,cv.id,cv.rule_version_id,cap,snap.owned_cost,
 (budget->>'net_price_change')::integer,(budget->>'salary_cap_after')::integer,rec.completed_at,movement) RETURNING * INTO old;
 UPDATE public.stable_squads SET salary_cap=old.salary_cap_after,salary_used=current_cost::integer,
 salary_bank=(old.salary_cap_after-current_cost)::integer,updated_at=now() WHERE id=sq.id;
 RETURN to_jsonb(old)||jsonb_build_object('applied',true,'salary_bank',old.salary_cap_after-current_cost);
END $fn$;
REVOKE ALL ON FUNCTION public.get_versioned_stable_salary_cap_for_round(uuid,uuid),public.finalise_versioned_stable_salary_cap(uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_versioned_stable_salary_cap_for_round(uuid,uuid),public.finalise_versioned_stable_salary_cap(uuid,uuid) TO service_role;
DO $tests$
DECLARE sig text;
BEGIN
 FOREACH sig IN ARRAY ARRAY['public.get_versioned_stable_salary_cap_for_round(uuid,uuid)','public.finalise_versioned_stable_salary_cap(uuid,uuid)']
 LOOP IF has_function_privilege('anon',sig,'EXECUTE') OR has_function_privilege('authenticated',sig,'EXECUTE') OR NOT has_function_privilege('service_role',sig,'EXECUTE') THEN RAISE EXCEPTION '026 incorrect grants'; END IF; END LOOP;
 IF NOT EXISTS(SELECT 1 FROM pg_catalog.pg_class WHERE oid='public.stable_salary_cap_history'::regclass AND relrowsecurity)
 OR has_table_privilege('anon','public.stable_salary_cap_history','SELECT') OR has_table_privilege('authenticated','public.stable_salary_cap_history','SELECT')
 OR has_table_privilege('service_role','public.stable_salary_cap_history','INSERT') OR has_table_privilege('service_role','public.stable_salary_cap_history','UPDATE')
 OR has_table_privilege('service_role','public.stable_salary_cap_history','DELETE') THEN RAISE EXCEPTION '026 cap history protection failed'; END IF;
END $tests$;
COMMIT;
