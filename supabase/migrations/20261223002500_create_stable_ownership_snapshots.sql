-- 025 | Immutable Stable ownership/valuation snapshots for each round.
-- Includes all owned members, active and bench; no lineup or trade mutation.
-- Prepare before lockout; freeze against the common frozen round-price snapshot.
BEGIN;
CREATE TABLE public.stable_round_ownership_snapshots (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 squad_id uuid NOT NULL REFERENCES public.stable_squads(id) ON DELETE RESTRICT,
 season_id uuid NOT NULL REFERENCES public.seasons(id) ON DELETE RESTRICT,
 user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
 round_id uuid NOT NULL REFERENCES public.rounds(id) ON DELETE RESTRICT,
 carnival_round_id uuid NOT NULL,
 carnival_id uuid NOT NULL,
 rule_version_id uuid NOT NULL REFERENCES public.rule_versions(id) ON DELETE RESTRICT,
 lockout_at timestamptz NOT NULL,
 prepared_at timestamptz NOT NULL,
 frozen_at timestamptz,
 salary_cap integer NOT NULL CHECK(salary_cap>0),
 owned_cost integer NOT NULL CHECK(owned_cost>0 AND owned_cost<=salary_cap),
 members jsonb NOT NULL CHECK(jsonb_typeof(members)='array'),
 UNIQUE(squad_id,round_id),
 UNIQUE(season_id,user_id,round_id),
 FOREIGN KEY(carnival_round_id,carnival_id) REFERENCES public.carnival_round_price_snapshots(carnival_round_id,carnival_id) ON DELETE RESTRICT,
 CHECK(prepared_at<lockout_at),
 CHECK(frozen_at IS NULL OR frozen_at>=lockout_at)
);
CREATE INDEX stable_ownership_round_idx ON public.stable_round_ownership_snapshots(carnival_round_id);
ALTER TABLE public.stable_round_ownership_snapshots ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.stable_round_ownership_snapshots FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT ON TABLE public.stable_round_ownership_snapshots TO service_role;

-- Private helper: use the shared unscaled round price, not old purchase price.
CREATE FUNCTION public.build_versioned_stable_ownership_inputs(p_squad_id uuid,p_carnival_round_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=''
AS $fn$
DECLARE members jsonb; expected integer;
BEGIN
 SELECT count(*) INTO expected FROM public.stable_squad_members m WHERE m.squad_id=p_squad_id;
 SELECT coalesce(jsonb_agg(jsonb_build_object('member_id',m.id,'participant_price_id',p.id,
  'participant_type',p.participant_type,'owned_price',s.underlying_price,'round_price_change',0)
  ORDER BY m.id),'[]'::jsonb)
 INTO members FROM public.stable_squad_members m
 JOIN public.carnival_round_price_snapshots q ON q.carnival_round_id=p_carnival_round_id
 JOIN public.carnival_participant_prices p ON p.carnival_id=q.carnival_id AND p.participant_type=m.member_type
 AND ((m.member_type='horse' AND p.horse_id=m.horse_id)
   OR (m.member_type='jockey' AND p.jockey_id=m.jockey_id)
   OR (m.member_type='trainer' AND p.trainer_id=m.trainer_id))
 JOIN public.carnival_round_participant_price_snapshots s ON s.carnival_round_id=q.carnival_round_id AND s.participant_price_id=p.id
 WHERE m.squad_id=p_squad_id AND num_nonnulls(m.horse_id,m.jockey_id,m.trainer_id)=1
   AND m.joined_at IS NOT NULL AND m.joined_at<q.lockout_at;
 IF expected<>jsonb_array_length(members) THEN
   RAISE EXCEPTION 'Owned member lacks a matching round price or joined before lockout cannot be verified';
 END IF;
 RETURN members;
END $fn$;
REVOKE ALL ON FUNCTION public.build_versioned_stable_ownership_inputs(uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION public.prepare_versioned_stable_ownership_snapshot(p_squad_id uuid,p_round_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE
 sq public.stable_squads%ROWTYPE;
 cv public.carnivals%ROWTYPE;
 cr public.carnival_rounds%ROWTYPE;
 price_snap public.carnival_round_price_snapshots%ROWTYPE;
 snap public.stable_round_ownership_snapshots%ROWTYPE;
 members jsonb;
 budget jsonb;
 captured_at timestamptz;
BEGIN
 SELECT * INTO STRICT sq FROM public.stable_squads s WHERE s.id=p_squad_id;
 SELECT c.* INTO STRICT cv FROM public.seasons s JOIN public.carnivals c ON c.id=s.carnival_id
 WHERE s.id=sq.season_id AND s.game_mode='stable' FOR SHARE OF c;
 SELECT q.* INTO STRICT cr FROM public.rounds r JOIN public.carnival_rounds q ON q.id=r.carnival_round_id
 WHERE r.id=p_round_id AND r.season_id=sq.season_id AND q.carnival_id=cv.id FOR SHARE OF q;
 SELECT * INTO STRICT sq FROM public.stable_squads s WHERE s.id=p_squad_id FOR UPDATE;
 IF cv.lifecycle_status<>'active' OR cr.status NOT IN ('draft','open') OR cr.lockout_at IS NULL
 OR clock_timestamp()>=cr.lockout_at OR NOT EXISTS(SELECT 1 FROM public.rounds r WHERE r.id=p_round_id AND r.season_id=sq.season_id) THEN
   RAISE EXCEPTION 'Stable ownership requires an active carnival round before lockout';
 END IF;
 SELECT * INTO STRICT price_snap FROM public.carnival_round_price_snapshots p WHERE p.carnival_round_id=cr.id;
 IF price_snap.frozen_at IS NOT NULL OR price_snap.lockout_at IS DISTINCT FROM cr.lockout_at
 OR price_snap.rule_version_id<>cv.rule_version_id THEN RAISE EXCEPTION 'Matching prepared shared price snapshot required'; END IF;
 PERFORM m.id FROM public.stable_squad_members m WHERE m.squad_id=sq.id ORDER BY m.id FOR SHARE OF m;
 members:=public.build_versioned_stable_ownership_inputs(sq.id,cr.id);
 budget:=public.calculate_versioned_stable_salary_cap(cv.rule_version_id,sq.salary_cap,members);
 SELECT * INTO snap FROM public.stable_round_ownership_snapshots s WHERE s.squad_id=sq.id AND s.round_id=p_round_id FOR UPDATE;
 IF FOUND AND snap.frozen_at IS NOT NULL THEN RAISE EXCEPTION 'Frozen Stable ownership cannot be refreshed'; END IF;
 captured_at:=clock_timestamp();
 IF captured_at>=cr.lockout_at THEN RAISE EXCEPTION 'Lockout reached during ownership capture'; END IF;
 INSERT INTO public.stable_round_ownership_snapshots(squad_id,season_id,user_id,round_id,carnival_round_id,carnival_id,rule_version_id,
  lockout_at,prepared_at,salary_cap,owned_cost,members)
 VALUES(sq.id,sq.season_id,sq.user_id,p_round_id,cr.id,cv.id,cv.rule_version_id,cr.lockout_at,captured_at,
  sq.salary_cap,(budget->>'salary_used')::integer,members)
 ON CONFLICT(squad_id,round_id) DO UPDATE SET rule_version_id=excluded.rule_version_id,lockout_at=excluded.lockout_at,
  prepared_at=excluded.prepared_at,salary_cap=excluded.salary_cap,owned_cost=excluded.owned_cost,members=excluded.members
 RETURNING * INTO snap;
 IF clock_timestamp()>=cr.lockout_at THEN RAISE EXCEPTION 'Lockout reached during ownership capture'; END IF;
 RETURN jsonb_build_object('prepared',true,'snapshot_id',snap.id,'round_id',p_round_id,'owned_count',jsonb_array_length(members),
   'salary_cap',snap.salary_cap,'owned_cost',snap.owned_cost);
END $fn$;

CREATE FUNCTION public.freeze_versioned_stable_ownership_snapshot(p_squad_id uuid,p_round_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE
 sq public.stable_squads%ROWTYPE;
 cv public.carnivals%ROWTYPE;
 cr public.carnival_rounds%ROWTYPE;
 price_snap public.carnival_round_price_snapshots%ROWTYPE;
 snap public.stable_round_ownership_snapshots%ROWTYPE;
 members jsonb;
BEGIN
 SELECT * INTO STRICT sq FROM public.stable_squads s WHERE s.id=p_squad_id;
 SELECT c.* INTO STRICT cv FROM public.seasons s JOIN public.carnivals c ON c.id=s.carnival_id
 WHERE s.id=sq.season_id AND s.game_mode='stable' FOR SHARE OF c;
 SELECT q.* INTO STRICT cr FROM public.rounds r JOIN public.carnival_rounds q ON q.id=r.carnival_round_id
 WHERE r.id=p_round_id AND r.season_id=sq.season_id AND q.carnival_id=cv.id FOR SHARE OF q;
 SELECT * INTO STRICT sq FROM public.stable_squads s WHERE s.id=p_squad_id FOR UPDATE;
 IF cv.lifecycle_status<>'active' THEN RAISE EXCEPTION 'Active carnival required'; END IF;
 SELECT * INTO snap FROM public.stable_round_ownership_snapshots s WHERE s.squad_id=sq.id AND s.round_id=p_round_id FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'No pre-lockout ownership snapshot; late reconstruction not permitted'; END IF;
 IF snap.frozen_at IS NOT NULL THEN RETURN jsonb_build_object('frozen',true,'changed',false,'snapshot_id',snap.id,'frozen_at',snap.frozen_at); END IF;
 SELECT * INTO STRICT price_snap FROM public.carnival_round_price_snapshots p WHERE p.carnival_round_id=cr.id;
 IF cr.status NOT IN ('open','locked') OR cr.lockout_at IS NULL OR clock_timestamp()<cr.lockout_at
 OR snap.lockout_at IS DISTINCT FROM cr.lockout_at OR price_snap.lockout_at IS DISTINCT FROM cr.lockout_at
 OR price_snap.frozen_at IS NULL OR snap.rule_version_id<>cv.rule_version_id OR price_snap.rule_version_id<>cv.rule_version_id
 OR snap.season_id<>sq.season_id OR snap.user_id<>sq.user_id OR snap.carnival_round_id<>cr.id THEN
   RAISE EXCEPTION 'Ownership freeze requires reached lockout and a matching frozen shared price snapshot';
 END IF;
 PERFORM m.id FROM public.stable_squad_members m WHERE m.squad_id=sq.id ORDER BY m.id FOR SHARE OF m;
 members:=public.build_versioned_stable_ownership_inputs(sq.id,cr.id);
 IF members IS DISTINCT FROM snap.members OR sq.salary_cap IS DISTINCT FROM snap.salary_cap THEN
   RAISE EXCEPTION 'Prepared Stable ownership or cap is stale; manual review required';
 END IF;
 UPDATE public.stable_round_ownership_snapshots SET frozen_at=clock_timestamp() WHERE id=snap.id RETURNING * INTO snap;
 RETURN jsonb_build_object('frozen',true,'changed',true,'snapshot_id',snap.id,'frozen_at',snap.frozen_at,'owned_count',jsonb_array_length(snap.members));
END $fn$;

REVOKE ALL ON FUNCTION public.prepare_versioned_stable_ownership_snapshot(uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.freeze_versioned_stable_ownership_snapshot(uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.prepare_versioned_stable_ownership_snapshot(uuid,uuid),public.freeze_versioned_stable_ownership_snapshot(uuid,uuid) TO service_role;
DO $tests$
DECLARE sig text;
BEGIN
 FOREACH sig IN ARRAY ARRAY['public.prepare_versioned_stable_ownership_snapshot(uuid,uuid)','public.freeze_versioned_stable_ownership_snapshot(uuid,uuid)']
 LOOP IF has_function_privilege('anon',sig,'EXECUTE') OR has_function_privilege('authenticated',sig,'EXECUTE')
 OR NOT has_function_privilege('service_role',sig,'EXECUTE') THEN RAISE EXCEPTION '025 incorrect grants'; END IF; END LOOP;
 IF has_function_privilege('service_role','public.build_versioned_stable_ownership_inputs(uuid,uuid)','EXECUTE')
 OR NOT EXISTS(SELECT 1 FROM pg_catalog.pg_class WHERE oid='public.stable_round_ownership_snapshots'::regclass AND relrowsecurity)
 OR has_table_privilege('anon','public.stable_round_ownership_snapshots','SELECT')
 OR has_table_privilege('authenticated','public.stable_round_ownership_snapshots','SELECT')
 OR has_table_privilege('service_role','public.stable_round_ownership_snapshots','INSERT')
 OR has_table_privilege('service_role','public.stable_round_ownership_snapshots','UPDATE')
 OR has_table_privilege('service_role','public.stable_round_ownership_snapshots','DELETE') THEN
 RAISE EXCEPTION '025 snapshot protection failed'; END IF;
 RAISE NOTICE '025: Stable ownership snapshot capture and freeze installed';
END $tests$;
COMMIT;
