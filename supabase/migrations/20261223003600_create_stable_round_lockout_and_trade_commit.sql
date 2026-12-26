-- 036 | Stable lockout: freeze full ownership, commit only net trades, banks,
-- and tokens, preserve historical lineup members, assign missing roles.
BEGIN;
CREATE TABLE public.stable_round_lockout_runs (
 round_id uuid PRIMARY KEY REFERENCES public.rounds(id) ON DELETE RESTRICT,
 carnival_round_id uuid NOT NULL REFERENCES public.carnival_rounds(id) ON DELETE RESTRICT,
 rule_version_id uuid NOT NULL REFERENCES public.rule_versions(id) ON DELETE RESTRICT,
 lockout_at timestamptz NOT NULL, completed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 squad_count integer NOT NULL CHECK(squad_count>=0),
 auto_submitted_count integer NOT NULL CHECK(auto_submitted_count BETWEEN 0 AND squad_count),
 committed_trades integer NOT NULL CHECK(committed_trades>=0),
 committed_penalties integer NOT NULL CHECK(committed_penalties>=0)
);
ALTER TABLE public.stable_round_lockout_runs ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.stable_round_lockout_runs FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT ON public.stable_round_lockout_runs TO service_role;

CREATE FUNCTION public.lock_versioned_stable_round(p_round_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE cv public.carnivals%ROWTYPE; cr public.carnival_rounds%ROWTYPE; rd public.rounds%ROWTYPE;
 receipt public.stable_round_lockout_runs%ROWTYPE; sq public.stable_squads%ROWTYPE;
 plan public.stable_round_plans%ROWTYPE; ln public.stable_round_lineups%ROWTYPE; own public.stable_round_ownership_snapshots%ROWTYPE;
 cfg jsonb; v_carnival uuid;v_shared uuid; v_cap integer; v_cost integer;
 v_free integer;v_max integer;v_carry integer;v_count integer;v_penalty integer;
 v_captain uuid;v_vice uuid; v_owned uuid[];v_active uuid[];v_cap_role uuid;v_vice_role uuid;
 v_n integer:=0;v_auto integer:=0;v_trades integer:=0;v_penalties integer:=0;v_inserted integer;
BEGIN
 SELECT s.carnival_id,r.carnival_round_id INTO STRICT v_carnival,v_shared
 FROM public.rounds r JOIN public.seasons s ON s.id=r.season_id WHERE r.id=p_round_id AND s.game_mode='stable';
 SELECT * INTO STRICT cv FROM public.carnivals WHERE id=v_carnival FOR UPDATE;
 SELECT * INTO STRICT cr FROM public.carnival_rounds WHERE id=v_shared AND carnival_id=cv.id FOR UPDATE;
 SELECT * INTO STRICT rd FROM public.rounds WHERE id=p_round_id FOR UPDATE;
 IF cv.lifecycle_status<>'active' OR NOT EXISTS(SELECT 1 FROM public.rule_versions WHERE id=cv.rule_version_id AND status='published' AND code<>'2026-legacy') THEN
   RAISE EXCEPTION 'Active new-version Stable carnival required';
 END IF;
 SELECT * INTO receipt FROM public.stable_round_lockout_runs WHERE round_id=rd.id;
 IF FOUND THEN
   IF receipt.rule_version_id<>cv.rule_version_id OR receipt.lockout_at IS DISTINCT FROM cr.lockout_at
   OR rd.status NOT IN ('locked','completed') THEN RAISE EXCEPTION 'Saved lockout conflicts with round state'; END IF;
   RETURN to_jsonb(receipt)||jsonb_build_object('changed',false);
 END IF;
 IF cr.status NOT IN ('open','locked') OR rd.status NOT IN ('open','locked')
 OR cr.lockout_at IS NULL OR rd.lockout_at IS DISTINCT FROM cr.lockout_at OR clock_timestamp()<cr.lockout_at
 OR EXISTS(SELECT 1 FROM public.races WHERE carnival_round_id=cr.id AND scheduled_start<cr.lockout_at) THEN
   RAISE EXCEPTION 'Stable round is not ready for shared lockout';
 END IF;
 -- Every previously active squad must have been carried forward before
 -- lockout. Never reconstruct ownership or a lineup using hindsight.
 IF EXISTS(SELECT 1 FROM public.stable_squads s WHERE s.season_id=rd.season_id AND s.status='active'
 AND NOT EXISTS(SELECT 1 FROM public.stable_round_plans p WHERE p.squad_id=s.id AND p.round_id=rd.id)) THEN
   RAISE EXCEPTION 'Missing pre-lockout plan for an active squad; review round-opening preparation';
 END IF;
 IF EXISTS(SELECT 1 FROM public.stable_round_lineups l WHERE l.round_id=rd.id AND NOT EXISTS(
 SELECT 1 FROM public.stable_round_plans p WHERE p.lineup_id=l.id AND p.round_id=rd.id)) THEN
   RAISE EXCEPTION 'Unexpected lineup outside versioned plan';
 END IF;
 PERFORM public.freeze_versioned_carnival_round_price_snapshot(cr.id);
 SELECT settings INTO STRICT cfg FROM public.versioned_competition_settings WHERE rule_version_id=cv.rule_version_id AND game_mode='stable';
 v_free:=(cfg->>'free_trades')::integer;v_max:=(cfg->>'max_available_free_trades')::integer;
 IF v_free IS NULL OR v_max IS NULL OR v_free<0 OR v_max<v_free THEN RAISE EXCEPTION 'Invalid trade settings'; END IF;
 FOR plan IN SELECT * FROM public.stable_round_plans p WHERE p.round_id=rd.id ORDER BY p.squad_id FOR UPDATE
 LOOP
   SELECT * INTO STRICT sq FROM public.stable_squads WHERE id=plan.squad_id AND season_id=rd.season_id FOR UPDATE;
   SELECT * INTO STRICT ln FROM public.stable_round_lineups WHERE id=plan.lineup_id AND squad_id=sq.id AND round_id=rd.id FOR UPDATE;
   IF plan.committed_at IS NOT NULL OR plan.rule_version_id<>cv.rule_version_id OR plan.saved_at>=cr.lockout_at
   OR ln.status NOT IN ('draft','submitted') OR ln.locked_at IS NOT NULL OR ln.updated_at>cr.lockout_at
   OR sq.status NOT IN ('draft','active') THEN RAISE EXCEPTION 'Late, already committed or inconsistent Stable plan'; END IF;
   PERFORM public.freeze_versioned_stable_ownership_snapshot(sq.id,rd.id);
   SELECT * INTO STRICT own FROM public.stable_round_ownership_snapshots WHERE squad_id=sq.id AND round_id=rd.id;
   v_cap:=public.get_versioned_stable_salary_cap_for_round(sq.id,rd.id);
   v_cost:=(public.calculate_versioned_stable_salary_cap(cv.rule_version_id,v_cap,own.members)->>'salary_used')::integer;
   IF own.rule_version_id<>cv.rule_version_id OR own.frozen_at IS NULL OR own.salary_cap<>v_cap OR sq.salary_cap<>v_cap OR sq.salary_used<>v_cost
   OR own.owned_cost<>v_cost OR sq.salary_bank<>v_cap-v_cost THEN RAISE EXCEPTION 'Stable cap or ownership mismatch'; END IF;
   SELECT array_agg((x->>'participant_price_id')::uuid ORDER BY (x->>'participant_price_id')::uuid)
   INTO v_owned FROM jsonb_array_elements(own.members) x;
   IF v_owned IS DISTINCT FROM plan.owned_price_ids THEN RAISE EXCEPTION 'Frozen ownership differs from the saved plan'; END IF;
   IF EXISTS(SELECT 1 FROM public.stable_round_lineup_members lm LEFT JOIN public.stable_squad_members m ON m.id=lm.squad_member_id
    WHERE lm.lineup_id=ln.id AND (m.squad_id IS DISTINCT FROM sq.id OR m.retired_at IS NOT NULL
     OR lm.lineup_role NOT IN (m.member_type||'_start',m.member_type||'_bench'))) THEN
     RAISE EXCEPTION 'Lineup contains an inactive or incorrectly categorised member';
   END IF;
   SELECT array_agg(p.id ORDER BY p.id) FILTER(WHERE lm.lineup_role IN ('horse_start','jockey_start','trainer_start')),
      (array_agg(p.id) FILTER(WHERE lm.is_captain))[1],(array_agg(p.id) FILTER(WHERE lm.is_vice_captain))[1], count(*)
   INTO v_active,v_cap_role,v_vice_role,v_inserted FROM public.stable_round_lineup_members lm
   JOIN public.stable_squad_members m ON m.id=lm.squad_member_id
   JOIN public.carnival_participant_prices p ON p.carnival_id=cv.id AND p.participant_type=m.member_type AND coalesce(p.horse_id,p.jockey_id,p.trainer_id)=coalesce(m.horse_id,m.jockey_id,m.trainer_id)
   WHERE lm.lineup_id=ln.id;
   IF v_inserted<>cardinality(v_owned) OR v_active IS DISTINCT FROM plan.active_price_ids
   OR v_cap_role IS DISTINCT FROM plan.captain_price_id OR v_vice_role IS DISTINCT FROM plan.vice_captain_price_id THEN
     RAISE EXCEPTION 'Lineup differs from saved active roster/roles';
   END IF;
   v_count:=CASE WHEN plan.initial_selection THEN 0 ELSE (SELECT count(*) FROM unnest(v_owned) x WHERE NOT(x=ANY(plan.baseline_price_ids))) END;
   v_penalty:=CASE WHEN plan.token='reload' THEN 0 ELSE greatest(v_count-plan.free_allowance,0)*(cfg->>'extra_trade_penalty')::integer END;
   IF plan.free_allowance NOT BETWEEN v_free AND v_max OR plan.net_trades<>v_count OR plan.trade_penalty<>v_penalty
   OR (plan.token='reload' AND plan.initial_selection)
   OR (plan.token<>'none' AND EXISTS(SELECT 1 FROM public.stable_round_plans a WHERE a.squad_id=sq.id AND a.committed_at IS NOT NULL AND a.token=plan.token)) THEN
     RAISE EXCEPTION 'Stable trade or token plan invalid';
   END IF;
   v_captain:=plan.captain_price_id;v_vice:=plan.vice_captain_price_id;
   -- Missing roles: only pre-lockout projections, then frozen price/UUID.
   IF v_captain IS NULL OR v_vice IS NULL THEN
     FOR v_cap_role IN
       SELECT p.id FROM public.carnival_participant_prices p
       JOIN public.carnival_round_participant_price_snapshots pr ON pr.participant_price_id=p.id AND pr.carnival_round_id=cr.id
       LEFT JOIN LATERAL (
         SELECT max((x->>'projected_points')::numeric) points FROM public.race_entries e JOIN public.races r ON r.id=e.race_id
         JOIN LATERAL (SELECT a.projection_result FROM public.race_projection_refreshes a WHERE a.race_id=r.id AND a.rule_version_id=cv.rule_version_id
           AND a.calculated_at<=cr.lockout_at ORDER BY a.calculated_at DESC,a.id DESC LIMIT 1) a ON true
         CROSS JOIN LATERAL jsonb_array_elements(a.projection_result->'runners') x
         WHERE r.carnival_round_id=cr.id AND e.horse_id=p.horse_id AND x->>'race_entry_id'=e.id::text
       ) proj ON true
       WHERE p.id=ANY(v_active) AND p.participant_type='horse'
       ORDER BY proj.points DESC NULLS LAST,pr.underlying_price DESC,p.id
     LOOP
       IF v_captain IS NULL AND v_cap_role IS DISTINCT FROM v_vice THEN v_captain:=v_cap_role;
       ELSIF v_vice IS NULL AND v_cap_role IS DISTINCT FROM v_captain THEN v_vice:=v_cap_role; END IF;
       EXIT WHEN v_captain IS NOT NULL AND v_vice IS NOT NULL;
     END LOOP;
   END IF;
   IF v_captain IS NULL OR v_vice IS NULL OR v_captain=v_vice THEN RAISE EXCEPTION 'Unable to assign distinct active horse roles'; END IF;
   UPDATE public.stable_round_lineup_members lm SET is_captain=(p.id=v_captain),is_vice_captain=(p.id=v_vice)
   FROM public.stable_squad_members m JOIN public.carnival_participant_prices p ON p.carnival_id=cv.id
   AND p.participant_type=m.member_type AND coalesce(p.horse_id,p.jockey_id,p.trainer_id)=coalesce(m.horse_id,m.jockey_id,m.trainer_id)
   WHERE lm.lineup_id=ln.id AND lm.squad_member_id=m.id;

   -- Trade rows are written once at lockout, paired deterministically within
   -- category. Draft swaps which were undone create no committed trade.
   IF v_count>0 THEN
     WITH outs AS (
       SELECT p.*,row_number() OVER(PARTITION BY participant_type ORDER BY id) ix
       FROM public.carnival_participant_prices p WHERE p.id=ANY(plan.baseline_price_ids) AND NOT(p.id=ANY(v_owned))
     ), ins AS (
       SELECT p.*,row_number() OVER(PARTITION BY participant_type ORDER BY id) ix
       FROM public.carnival_participant_prices p WHERE p.id=ANY(v_owned) AND NOT(p.id=ANY(plan.baseline_price_ids))
     )
     INSERT INTO public.stable_trades(squad_id,round_id,member_type,horse_out_id,horse_in_id,jockey_out_id,jockey_in_id,
       trainer_out_id,trainer_in_id,sell_price,buy_price,is_wildcard_trade)
     SELECT sq.id,rd.id,o.participant_type,o.horse_id,i.horse_id,o.jockey_id,i.jockey_id,o.trainer_id,i.trainer_id,
       a.underlying_price,b.underlying_price,plan.token='reload'
     FROM outs o JOIN ins i USING(participant_type,ix)
     JOIN public.carnival_round_participant_price_snapshots a ON a.participant_price_id=o.id AND a.carnival_round_id=cr.id
     JOIN public.carnival_round_participant_price_snapshots b ON b.participant_price_id=i.id AND b.carnival_round_id=cr.id;
     GET DIAGNOSTICS v_inserted=ROW_COUNT;
     IF v_inserted<>v_count THEN RAISE EXCEPTION 'Net trade pairing mismatch'; END IF;
   END IF;
   v_carry:=CASE WHEN plan.token='reload' THEN 0 ELSE least(v_max-v_free,greatest(plan.free_allowance-v_count,0)) END;
   INSERT INTO public.stable_round_trade_banks(squad_id,round_id,trades_brought_in,trades_added,trades_used,trades_carried_out,wildcard_active)
   VALUES(sq.id,rd.id,plan.free_allowance-v_free,v_free,v_count,v_carry,plan.token='reload');
   UPDATE public.stable_round_plans SET captain_price_id=v_captain,vice_captain_price_id=v_vice,committed_at=clock_timestamp()
   WHERE squad_id=sq.id AND round_id=rd.id;
   UPDATE public.stable_round_lineups SET status='locked',locked_at=cr.lockout_at,submitted_at=coalesce(ln.submitted_at,cr.lockout_at),updated_at=clock_timestamp()
   WHERE id=ln.id;
   UPDATE public.stable_squads SET status='active',trades_available=v_carry,
   wildcard_used=wildcard_used OR plan.token='reload',
   wildcard_used_round_id=CASE WHEN plan.token='reload' THEN rd.id ELSE wildcard_used_round_id END,updated_at=clock_timestamp() WHERE id=sq.id;
   v_n:=v_n+1;v_trades:=v_trades+v_count;v_penalties:=v_penalties+v_penalty;
   IF ln.status='draft' THEN v_auto:=v_auto+1; END IF;
 END LOOP;
 UPDATE public.rounds SET status='locked',status_updated_at=clock_timestamp(),updated_at=clock_timestamp() WHERE id=rd.id;
 INSERT INTO public.stable_round_lockout_runs(round_id,carnival_round_id,rule_version_id,lockout_at,squad_count,auto_submitted_count,committed_trades,committed_penalties)
 VALUES(rd.id,cr.id,cv.rule_version_id,cr.lockout_at,v_n,v_auto,v_trades,v_penalties) RETURNING * INTO receipt;
 RETURN to_jsonb(receipt)||jsonb_build_object('changed',true);
END $fn$;
REVOKE ALL ON FUNCTION public.lock_versioned_stable_round(uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.lock_versioned_stable_round(uuid) TO service_role;
COMMIT;
