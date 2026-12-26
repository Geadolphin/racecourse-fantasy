-- 035 | Stable roster, reversible weekly trade/token plans and active/bench lineup.
-- Uses existing price and salary-cap engines. Retired membership rows stay
-- attached to historical lineups; no data changes on installation.
BEGIN;
ALTER TABLE public.stable_squad_members ADD COLUMN retired_at timestamptz,
 ADD CONSTRAINT stable_member_retirement_order CHECK(retired_at IS NULL OR retired_at>=joined_at);
DROP INDEX public.stable_squad_members_horse_unique;
DROP INDEX public.stable_squad_members_jockey_unique;
DROP INDEX public.stable_squad_members_trainer_unique;
CREATE UNIQUE INDEX stable_squad_members_horse_unique ON public.stable_squad_members(squad_id,horse_id) WHERE horse_id IS NOT NULL AND retired_at IS NULL;
CREATE UNIQUE INDEX stable_squad_members_jockey_unique ON public.stable_squad_members(squad_id,jockey_id) WHERE jockey_id IS NOT NULL AND retired_at IS NULL;
CREATE UNIQUE INDEX stable_squad_members_trainer_unique ON public.stable_squad_members(squad_id,trainer_id) WHERE trainer_id IS NOT NULL AND retired_at IS NULL;
ALTER TABLE public.stable_round_lineup_members DROP CONSTRAINT stable_round_lineup_role_valid;
ALTER TABLE public.stable_round_lineup_members ADD CONSTRAINT stable_round_lineup_role_valid
 CHECK(lineup_role IN ('horse_start','horse_bench','jockey','trainer','jockey_start','jockey_bench','trainer_start','trainer_bench'));
ALTER TABLE public.stable_round_lineup_members ADD COLUMN is_vice_captain boolean NOT NULL DEFAULT false,
 ADD CONSTRAINT stable_lineup_distinct_roles CHECK(NOT(is_captain AND is_vice_captain)),
 ADD CONSTRAINT stable_lineup_vice_horse CHECK(NOT is_vice_captain OR lineup_role='horse_start');
CREATE UNIQUE INDEX stable_round_lineup_one_vice_captain_idx ON public.stable_round_lineup_members(lineup_id) WHERE is_vice_captain;
ALTER TABLE public.stable_round_lineup_members DROP CONSTRAINT stable_round_lineup_members_squad_member_id_fkey;
ALTER TABLE public.stable_round_lineup_members ADD CONSTRAINT stable_round_lineup_members_squad_member_id_fkey
 FOREIGN KEY(squad_member_id) REFERENCES public.stable_squad_members(id) ON DELETE RESTRICT;

CREATE TABLE public.stable_round_plans (
 squad_id uuid NOT NULL REFERENCES public.stable_squads(id) ON DELETE RESTRICT,
 round_id uuid NOT NULL REFERENCES public.rounds(id) ON DELETE RESTRICT,
 rule_version_id uuid NOT NULL REFERENCES public.rule_versions(id) ON DELETE RESTRICT,
 lineup_id uuid NOT NULL UNIQUE REFERENCES public.stable_round_lineups(id) ON DELETE RESTRICT,
 initial_selection boolean NOT NULL,
 baseline_price_ids uuid[] NOT NULL,
 owned_price_ids uuid[] NOT NULL,
 active_price_ids uuid[] NOT NULL,
 captain_price_id uuid,
 vice_captain_price_id uuid,
 token text NOT NULL CHECK(token IN ('none','reload','surge')),
 free_allowance integer NOT NULL CHECK(free_allowance>=0),
 net_trades integer NOT NULL CHECK(net_trades>=0),
 trade_penalty integer NOT NULL CHECK(trade_penalty>=0),
 saved_at timestamptz NOT NULL,
 committed_at timestamptz,
 PRIMARY KEY(squad_id,round_id),
 CHECK((initial_selection AND cardinality(baseline_price_ids)=0 AND net_trades=0)
 OR (NOT initial_selection AND cardinality(baseline_price_ids)=cardinality(owned_price_ids))),
 CHECK(captain_price_id IS NULL OR captain_price_id=ANY(active_price_ids)),
 CHECK(vice_captain_price_id IS NULL OR vice_captain_price_id=ANY(active_price_ids)),
 CHECK(captain_price_id IS NULL OR vice_captain_price_id IS NULL OR captain_price_id<>vice_captain_price_id)
);
CREATE INDEX stable_round_plans_round_idx ON public.stable_round_plans(round_id,committed_at);
ALTER TABLE public.stable_round_plans ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.stable_round_plans FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT ON public.stable_round_plans TO service_role;

-- Updated active-roster filters in existing ownership and correction engines.
CREATE OR REPLACE FUNCTION public.build_versioned_stable_ownership_inputs(p_squad_id uuid,p_carnival_round_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path=''
AS $fn$
DECLARE members jsonb; expected integer;
BEGIN
 SELECT count(*) INTO expected FROM public.stable_squad_members m WHERE m.squad_id=p_squad_id AND m.retired_at IS NULL;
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
 WHERE m.squad_id=p_squad_id AND m.retired_at IS NULL AND num_nonnulls(m.horse_id,m.jockey_id,m.trainer_id)=1
   AND m.joined_at IS NOT NULL AND m.joined_at<q.lockout_at;
 IF expected<>jsonb_array_length(members) THEN
   RAISE EXCEPTION 'Owned member lacks a matching round price or joined before lockout cannot be verified';
 END IF;
 RETURN members;
END $fn$;

CREATE OR REPLACE FUNCTION public.replay_versioned_carnival_pricing_and_caps(p_from_round_id uuid,p_reason text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE
 cr public.carnival_rounds%ROWTYPE; cv public.carnivals%ROWTYPE;
 c public.classic_salary_cap_history%ROWTYPE; s public.stable_salary_cap_history%ROWTYPE;
 sq public.stable_squads%ROWTYPE; rec public.carnival_round_pricing_runs%ROWTYPE;
 suffix_ids uuid[]; stable_ids uuid[]; before_data jsonb; after_data jsonb; pricing_result jsonb;
 ph_ids uuid[]; net bigint; cap integer; movement jsonb; updated_cap bigint; live_cost bigint; live_count integer;
 audit_id uuid; classic_count integer:=0; stable_count integer:=0;
BEGIN
 SELECT * INTO STRICT cr FROM public.carnival_rounds r WHERE r.id=p_from_round_id;
 SELECT * INTO STRICT cv FROM public.carnivals ca WHERE ca.id=cr.carnival_id FOR UPDATE;
 IF cv.lifecycle_status<>'active' THEN RAISE EXCEPTION 'Only active carnival corrections are allowed'; END IF;
 SELECT array_agg(r.id ORDER BY r.round_number,r.id) INTO suffix_ids FROM public.carnival_rounds r
 JOIN public.carnival_round_pricing_runs x ON x.carnival_round_id=r.id
 WHERE r.carnival_id=cv.id AND r.round_number>=cr.round_number;
 IF suffix_ids IS NULL OR suffix_ids[1]<>cr.id THEN RAISE EXCEPTION 'No coordinated pricing suffix to correct'; END IF;
 SELECT coalesce(array_agg(DISTINCT h.squad_id),ARRAY[]::uuid[]) INTO stable_ids FROM public.stable_salary_cap_history h WHERE h.carnival_round_id=ANY(suffix_ids);
 PERFORM q.id FROM public.stable_squads q WHERE q.id=ANY(stable_ids) ORDER BY q.id FOR UPDATE OF q;
 before_data:=jsonb_build_object(
   'classic',coalesce((SELECT jsonb_agg(to_jsonb(h) ORDER BY h.id) FROM public.classic_salary_cap_history h WHERE h.carnival_round_id=ANY(suffix_ids)),'[]'::jsonb),
   'stable',coalesce((SELECT jsonb_agg(to_jsonb(h) ORDER BY h.id) FROM public.stable_salary_cap_history h WHERE h.carnival_round_id=ANY(suffix_ids)),'[]'::jsonb),
   'stable_balances',coalesce((SELECT jsonb_agg(jsonb_build_object('squad_id',q.id,'salary_cap',q.salary_cap,'salary_used',q.salary_used,'salary_bank',q.salary_bank) ORDER BY q.id) FROM public.stable_squads q WHERE q.id=ANY(stable_ids)),'[]'::jsonb));
 pricing_result:=public.replay_versioned_carnival_round_pricing(p_from_round_id,p_reason);
 -- Each prior cap getter now sees the already-corrected earlier rows, while
 -- original salary_cap_before remains the amount actually used at lockout.
 FOR c IN SELECT h.* FROM public.classic_salary_cap_history h JOIN public.carnival_rounds r ON r.id=h.carnival_round_id
   WHERE h.carnival_round_id=ANY(suffix_ids) ORDER BY r.round_number,h.id
 LOOP
   cap:=public.get_versioned_classic_salary_cap_for_round(c.round_id,c.user_id);
   SELECT * INTO STRICT rec FROM public.carnival_round_pricing_runs r WHERE r.carnival_round_id=c.carnival_round_id;
   SELECT array_agg(ph.id ORDER BY u.ord),sum(ph.price_change::bigint) INTO ph_ids,net
   FROM unnest(c.selected_horse_ids) WITH ORDINALITY u(id,ord)
   JOIN public.carnival_participant_prices p ON p.carnival_id=cv.id AND p.horse_id=u.id
   JOIN public.participant_price_history ph ON ph.participant_price_id=p.id AND ph.carnival_round_id=c.carnival_round_id AND ph.rule_version_id=cv.rule_version_id;
   IF cardinality(ph_ids) IS DISTINCT FROM cardinality(c.selected_horse_ids) THEN
     RAISE EXCEPTION 'Corrected round no longer contains a locked Classic horse ledger; manual review required';
   END IF;
   updated_cap:=cap::bigint+net;
   IF updated_cap<=0 OR updated_cap>2147483647 THEN RAISE EXCEPTION 'Corrected Classic cap out of range'; END IF;
   UPDATE public.classic_salary_cap_history SET prior_cap_adjustment=cap-c.salary_cap_before,
     net_price_change=net::integer,salary_cap_after=updated_cap::integer,pricing_history_ids=ph_ids,
     pricing_receipt_completed_at=rec.completed_at WHERE id=c.id;
   classic_count:=classic_count+1;
 END LOOP;
 FOR s IN SELECT h.* FROM public.stable_salary_cap_history h JOIN public.carnival_rounds r ON r.id=h.carnival_round_id
   WHERE h.carnival_round_id=ANY(suffix_ids) ORDER BY r.round_number,h.id
 LOOP
   cap:=public.get_versioned_stable_salary_cap_for_round(s.squad_id,s.round_id);
   SELECT * INTO STRICT rec FROM public.carnival_round_pricing_runs r WHERE r.carnival_round_id=s.carnival_round_id;
   movement:=public.build_versioned_stable_cap_movements(s.ownership_snapshot_id);
   SELECT coalesce(sum((m.v->>'round_price_change')::bigint),0) INTO net FROM jsonb_array_elements(movement) m(v);
   updated_cap:=cap::bigint+net;
   IF updated_cap<=0 OR updated_cap>2147483647 THEN RAISE EXCEPTION 'Corrected Stable cap out of range'; END IF;
   UPDATE public.stable_salary_cap_history SET prior_cap_adjustment=cap-s.salary_cap_before,
     net_price_change=net::integer,salary_cap_after=updated_cap::integer,movements=movement,
     pricing_receipt_completed_at=rec.completed_at WHERE id=s.id;
   stable_count:=stable_count+1;
 END LOOP;
 -- Revalue current ownership, not the old locked roster. Trades and their
 -- original purchase prices remain unchanged. Reject any unsupported deficit.
 FOR sq IN SELECT * FROM public.stable_squads q WHERE q.id=ANY(stable_ids) ORDER BY q.id
 LOOP
   SELECT h.salary_cap_after INTO STRICT cap FROM public.stable_salary_cap_history h JOIN public.carnival_rounds r ON r.id=h.carnival_round_id
   WHERE h.squad_id=sq.id ORDER BY r.round_number DESC,h.id LIMIT 1;
   SELECT count(*),coalesce(sum(p.current_price::bigint),0) INTO live_count,live_cost FROM public.stable_squad_members m
   JOIN public.carnival_participant_prices p ON p.carnival_id=cv.id AND p.participant_type=m.member_type
   AND ((m.member_type='horse' AND p.horse_id=m.horse_id) OR (m.member_type='jockey' AND p.jockey_id=m.jockey_id)
    OR (m.member_type='trainer' AND p.trainer_id=m.trainer_id))
   WHERE m.squad_id=sq.id AND m.retired_at IS NULL AND num_nonnulls(m.horse_id,m.jockey_id,m.trainer_id)=1;
   IF live_count<>(SELECT count(*) FROM public.stable_squad_members m WHERE m.squad_id=sq.id AND m.retired_at IS NULL) OR live_cost>cap THEN
     RAISE EXCEPTION 'Corrected live Stable squad has missing prices or exceeds its cap; manual review required';
   END IF;
   UPDATE public.stable_squads SET salary_cap=cap,salary_used=live_cost::integer,salary_bank=(cap-live_cost)::integer,updated_at=now() WHERE id=sq.id;
 END LOOP;
 after_data:=jsonb_build_object(
   'classic',coalesce((SELECT jsonb_agg(to_jsonb(h) ORDER BY h.id) FROM public.classic_salary_cap_history h WHERE h.carnival_round_id=ANY(suffix_ids)),'[]'::jsonb),
   'stable',coalesce((SELECT jsonb_agg(to_jsonb(h) ORDER BY h.id) FROM public.stable_salary_cap_history h WHERE h.carnival_round_id=ANY(suffix_ids)),'[]'::jsonb),
   'stable_balances',coalesce((SELECT jsonb_agg(jsonb_build_object('squad_id',q.id,'salary_cap',q.salary_cap,'salary_used',q.salary_used,'salary_bank',q.salary_bank) ORDER BY q.id) FROM public.stable_squads q WHERE q.id=ANY(stable_ids)),'[]'::jsonb));
 INSERT INTO public.carnival_salary_cap_replays(pricing_replay_id,carnival_id,from_round_id,before_state,after_state)
 VALUES((pricing_result->>'replay_id')::uuid,cv.id,cr.id,before_data,after_data) RETURNING id INTO audit_id;
 RETURN pricing_result||jsonb_build_object('cap_replay_id',audit_id,'classic_caps',classic_count,'stable_caps',stable_count);
END $fn$;

-- Full atomic roster save: client passes registered carnival participant-price
-- IDs, not prices, ownership flags or arbitrary participant identifiers.
CREATE FUNCTION public.save_versioned_stable_round_plan(
 p_round_id uuid,p_user_id uuid,p_owned_price_ids uuid[],p_active_price_ids uuid[],
 p_captain_price_id uuid,p_vice_captain_price_id uuid,p_token text,p_status text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE cv public.carnivals%ROWTYPE; cr public.carnival_rounds%ROWTYPE; rd public.rounds%ROWTYPE;
 sq public.stable_squads%ROWTYPE; ln public.stable_round_lineups%ROWTYPE;
 plan public.stable_round_plans%ROWTYPE; previous public.stable_round_plans%ROWTYPE;
 snap public.carnival_round_price_snapshots%ROWTYPE;
 v_carnival uuid; v_shared uuid; cfg jsonb; roster jsonb; budget jsonb;
 v_cap integer; v_n integer; v_active integer; k text; v_started integer; v_bench integer;
 v_initial boolean; v_baseline uuid[]; v_free integer; v_max integer; v_allowance integer;
 v_trade_count integer; v_penalty integer; v_now timestamptz; v_cost integer;
 v_owned uuid[]; v_act uuid[];
BEGIN
 IF p_round_id IS NULL OR p_user_id IS NULL OR p_status IS NULL OR p_status NOT IN ('draft','submitted')
 OR p_token IS NULL OR p_token NOT IN ('none','reload','surge')
 OR p_owned_price_ids IS NULL OR p_active_price_ids IS NULL
 OR coalesce(array_ndims(p_owned_price_ids),1)<>1 OR coalesce(array_ndims(p_active_price_ids),1)<>1 THEN
   RAISE EXCEPTION 'Round, player, full roster, active selections, valid token and status required';
 END IF;
 IF NOT EXISTS(SELECT 1 FROM public.profiles WHERE id=p_user_id) THEN RAISE EXCEPTION 'Unknown player'; END IF;
 SELECT s.carnival_id,r.carnival_round_id INTO STRICT v_carnival,v_shared
 FROM public.rounds r JOIN public.seasons s ON s.id=r.season_id WHERE r.id=p_round_id AND s.game_mode='stable';
 -- Lock per user/competition, not globally across all users.
 PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('stable-save|'||(SELECT season_id::text FROM public.rounds WHERE id=p_round_id)||'|'||p_user_id::text,0));
 SELECT * INTO STRICT cv FROM public.carnivals WHERE id=v_carnival FOR SHARE;
 SELECT * INTO STRICT cr FROM public.carnival_rounds WHERE id=v_shared AND carnival_id=cv.id FOR SHARE;
 SELECT * INTO STRICT rd FROM public.rounds WHERE id=p_round_id FOR SHARE;
 IF cv.lifecycle_status<>'active' OR cr.status<>'open' OR rd.status<>'open'
 OR rd.lockout_at IS DISTINCT FROM cr.lockout_at OR clock_timestamp()>=cr.lockout_at
 OR NOT EXISTS(SELECT 1 FROM public.rule_versions v WHERE id=cv.rule_version_id AND status='published' AND code<>'2026-legacy') THEN
   RAISE EXCEPTION 'Open active Stable competition before shared lockout required';
 END IF;
 SELECT settings INTO STRICT cfg FROM public.versioned_competition_settings WHERE rule_version_id=cv.rule_version_id AND game_mode='stable';
 SELECT * INTO STRICT snap FROM public.carnival_round_price_snapshots WHERE carnival_round_id=cr.id;
 IF snap.frozen_at IS NOT NULL OR snap.rule_version_id<>cv.rule_version_id OR snap.lockout_at IS DISTINCT FROM cr.lockout_at THEN
   RAISE EXCEPTION 'Current prepared shared prices required';
 END IF;
 v_n:=cardinality(p_owned_price_ids); v_active:=cardinality(p_active_price_ids);
 IF (SELECT count(DISTINCT x) FROM unnest(p_owned_price_ids) x)<>v_n
 OR (SELECT count(DISTINCT x) FROM unnest(p_active_price_ids) x)<>v_active
 OR NOT(p_active_price_ids<@p_owned_price_ids) THEN RAISE EXCEPTION 'Unique owned and active participant IDs required'; END IF;
 SELECT coalesce(array_agg(x ORDER BY x),ARRAY[]::uuid[]) INTO v_owned FROM unnest(p_owned_price_ids) x;
 SELECT coalesce(array_agg(x ORDER BY x),ARRAY[]::uuid[]) INTO v_act FROM unnest(p_active_price_ids) x;
 IF EXISTS(SELECT 1 FROM unnest(v_owned) x(id)
 LEFT JOIN public.carnival_participant_prices p ON p.id=x.id AND p.carnival_id=cv.id
 LEFT JOIN public.carnival_round_participant_price_snapshots ps ON ps.participant_price_id=p.id AND ps.carnival_round_id=cr.id
 WHERE p.id IS NULL OR ps.participant_price_id IS NULL OR ps.underlying_price IS DISTINCT FROM p.current_price
 OR p.opening_inputs->>'rule_version_id' IS DISTINCT FROM cv.rule_version_id::text) THEN
   RAISE EXCEPTION 'Roster has missing, stale or foreign participant prices';
 END IF;
 FOREACH k IN ARRAY ARRAY['horse','jockey','trainer'] LOOP
   v_started:=(cfg->>(k||'_starters'))::integer; v_bench:=(cfg->>(k||'_bench'))::integer;
   IF v_started IS NULL OR v_started<=0 OR v_bench IS NULL OR v_bench<0
   OR (SELECT count(*) FROM public.carnival_participant_prices WHERE id=ANY(v_owned) AND participant_type=k)<>v_started+v_bench
   OR (SELECT count(*) FROM public.carnival_participant_prices WHERE id=ANY(v_act) AND participant_type=k)<>v_started THEN
     RAISE EXCEPTION 'Incorrect Stable owned/active composition for %',k;
   END IF;
 END LOOP;
 IF (p_captain_price_id IS NOT NULL AND (NOT(p_captain_price_id=ANY(v_act)) OR NOT EXISTS(SELECT 1 FROM public.carnival_participant_prices WHERE id=p_captain_price_id AND participant_type='horse')))
 OR (p_vice_captain_price_id IS NOT NULL AND (NOT(p_vice_captain_price_id=ANY(v_act)) OR NOT EXISTS(SELECT 1 FROM public.carnival_participant_prices WHERE id=p_vice_captain_price_id AND participant_type='horse')))
 OR (p_captain_price_id IS NOT NULL AND p_captain_price_id=p_vice_captain_price_id) THEN
   RAISE EXCEPTION 'Captain and vice-captain must be distinct active horses';
 END IF;
 v_free:=(cfg->>'free_trades')::integer; v_max:=(cfg->>'max_available_free_trades')::integer;
 IF v_free IS NULL OR v_free<0 OR v_max IS NULL OR v_max<v_free OR coalesce((cfg->>'extra_trade_penalty')::integer,-1)<0 THEN
   RAISE EXCEPTION 'Invalid trade settings';
 END IF;
 SELECT * INTO sq FROM public.stable_squads WHERE season_id=rd.season_id AND user_id=p_user_id FOR UPDATE;
 IF NOT FOUND THEN
   INSERT INTO public.stable_squads(user_id,season_id,salary_cap,salary_used,salary_bank,trades_available,status)
   VALUES(p_user_id,rd.season_id,public.get_versioned_starting_salary_cap(cv.rule_version_id,'stable'),0,
   public.get_versioned_starting_salary_cap(cv.rule_version_id,'stable'),v_free,'draft') RETURNING * INTO sq;
 END IF;
 IF sq.status NOT IN ('draft','active') THEN RAISE EXCEPTION 'Squad is not editable'; END IF;
 v_cap:=public.get_versioned_stable_salary_cap_for_round(sq.id,rd.id);
 SELECT jsonb_agg(jsonb_build_object('participant_price_id',p.id,'participant_type',p.participant_type,'owned_price',x.underlying_price,'round_price_change',0) ORDER BY p.id)
 INTO roster FROM public.carnival_participant_prices p JOIN public.carnival_round_participant_price_snapshots x
 ON x.participant_price_id=p.id AND x.carnival_round_id=cr.id WHERE p.id=ANY(v_owned);
 budget:=public.calculate_versioned_stable_salary_cap(cv.rule_version_id,v_cap,roster);
 v_cost:=(budget->>'salary_used')::integer;
 SELECT * INTO plan FROM public.stable_round_plans WHERE squad_id=sq.id AND round_id=rd.id FOR UPDATE;
 IF FOUND THEN
   IF plan.committed_at IS NOT NULL OR plan.rule_version_id<>cv.rule_version_id THEN RAISE EXCEPTION 'Stable plan is already committed or mismatched'; END IF;
   v_initial:=plan.initial_selection;v_baseline:=plan.baseline_price_ids;v_allowance:=plan.free_allowance;
 ELSE
   SELECT p.* INTO previous FROM public.stable_round_plans p JOIN public.rounds r ON r.id=p.round_id
   JOIN public.carnival_rounds q ON q.id=r.carnival_round_id
   WHERE p.squad_id=sq.id AND p.committed_at IS NOT NULL AND q.round_number<cr.round_number
   ORDER BY q.round_number DESC LIMIT 1;
   IF FOUND THEN
     v_initial:=false;v_baseline:=previous.owned_price_ids;
     SELECT least(v_max,v_free+b.trades_carried_out) INTO STRICT v_allowance FROM public.stable_round_trade_banks b
     WHERE b.squad_id=sq.id AND b.round_id=previous.round_id;
     IF NOT EXISTS(SELECT 1 FROM public.stable_round_ownership_snapshots o WHERE o.squad_id=sq.id AND o.round_id=previous.round_id AND o.frozen_at IS NOT NULL) THEN
       RAISE EXCEPTION 'Previous roster was not frozen';
     END IF;
   ELSE
     IF EXISTS(SELECT 1 FROM public.stable_squad_members WHERE squad_id=sq.id AND retired_at IS NULL) THEN
       RAISE EXCEPTION 'Existing squad lacks a versioned baseline; review required';
     END IF;
     v_initial:=true;v_baseline:=ARRAY[]::uuid[];v_allowance:=v_free;
   END IF;
 END IF;
 IF p_token<>'none' AND (coalesce((cfg->>(p_token||'_tokens'))::integer,0)<>1
 OR EXISTS(SELECT 1 FROM public.stable_round_plans p WHERE p.squad_id=sq.id AND p.token=p_token AND p.committed_at IS NOT NULL)
 OR (p_token='reload' AND v_initial)) THEN
   RAISE EXCEPTION 'Token not available; Reload requires an existing locked squad';
 END IF;
 v_trade_count:=CASE WHEN v_initial THEN 0 ELSE (SELECT count(*) FROM unnest(v_owned) x WHERE NOT(x=ANY(v_baseline))) END;
 v_penalty:=CASE WHEN p_token='reload' THEN 0 ELSE greatest(v_trade_count-v_allowance,0)*(cfg->>'extra_trade_penalty')::integer END;
 v_now:=clock_timestamp();
 IF v_now>=cr.lockout_at THEN RAISE EXCEPTION 'Lockout reached before save'; END IF;
 SELECT * INTO ln FROM public.stable_round_lineups WHERE squad_id=sq.id AND round_id=rd.id FOR UPDATE;
 IF FOUND THEN
   IF ln.status NOT IN ('draft','submitted') OR ln.locked_at IS NOT NULL THEN RAISE EXCEPTION 'Lineup already locked'; END IF;
   DELETE FROM public.stable_round_lineup_members WHERE lineup_id=ln.id;
   UPDATE public.stable_round_lineups SET status=p_status,submitted_at=CASE WHEN p_status='submitted' THEN coalesce(ln.submitted_at,v_now) ELSE NULL END,updated_at=v_now WHERE id=ln.id RETURNING * INTO ln;
 ELSE
   INSERT INTO public.stable_round_lineups(squad_id,round_id,status,submitted_at)
   VALUES(sq.id,rd.id,p_status,CASE WHEN p_status='submitted' THEN v_now ELSE NULL END) RETURNING * INTO ln;
 END IF;
 -- Retire removed rows rather than deleting a historic selection.
 UPDATE public.stable_squad_members m SET retired_at=v_now WHERE m.squad_id=sq.id AND m.retired_at IS NULL
 AND NOT EXISTS(SELECT 1 FROM public.carnival_participant_prices p WHERE p.id=ANY(v_owned)
 AND p.participant_type=m.member_type AND coalesce(p.horse_id,p.jockey_id,p.trainer_id)=coalesce(m.horse_id,m.jockey_id,m.trainer_id));
 -- Restore original membership and acquisition price if a draft trade
 -- is reversed, rather than treating a baseline participant as newly bought.
 UPDATE public.stable_squad_members m SET retired_at=NULL
 FROM (
   SELECT (x->>'member_id')::uuid member_id,(x->>'participant_price_id')::uuid price_id
   FROM (
     SELECT o.members FROM public.stable_round_ownership_snapshots o JOIN public.carnival_rounds q ON q.id=o.carnival_round_id
     WHERE o.squad_id=sq.id AND o.frozen_at IS NOT NULL AND q.round_number<cr.round_number
     ORDER BY q.round_number DESC LIMIT 1
   ) old CROSS JOIN LATERAL jsonb_array_elements(old.members) x
 ) b
 WHERE m.id=b.member_id AND m.squad_id=sq.id AND m.retired_at IS NOT NULL AND b.price_id=ANY(v_owned)
 AND NOT EXISTS(SELECT 1 FROM public.stable_squad_members a WHERE a.squad_id=m.squad_id AND a.member_type=m.member_type
 AND coalesce(a.horse_id,a.jockey_id,a.trainer_id)=coalesce(m.horse_id,m.jockey_id,m.trainer_id) AND a.retired_at IS NULL);
 INSERT INTO public.stable_squad_members(squad_id,member_type,horse_id,jockey_id,trainer_id,purchase_price,joined_at)
 SELECT sq.id,p.participant_type,p.horse_id,p.jockey_id,p.trainer_id,x.underlying_price,v_now
 FROM public.carnival_participant_prices p JOIN public.carnival_round_participant_price_snapshots x
 ON x.participant_price_id=p.id AND x.carnival_round_id=cr.id WHERE p.id=ANY(v_owned)
 AND NOT EXISTS(SELECT 1 FROM public.stable_squad_members m WHERE m.squad_id=sq.id AND m.retired_at IS NULL AND m.member_type=p.participant_type
 AND coalesce(m.horse_id,m.jockey_id,m.trainer_id)=coalesce(p.horse_id,p.jockey_id,p.trainer_id));
 INSERT INTO public.stable_round_lineup_members(lineup_id,squad_member_id,lineup_role,is_captain,is_vice_captain)
 SELECT ln.id,m.id,m.member_type||CASE WHEN p.id=ANY(v_act) THEN '_start' ELSE '_bench' END,
 coalesce(p.id=p_captain_price_id,false),coalesce(p.id=p_vice_captain_price_id,false)
 FROM public.stable_squad_members m JOIN public.carnival_participant_prices p ON p.carnival_id=cv.id AND p.participant_type=m.member_type
 AND coalesce(p.horse_id,p.jockey_id,p.trainer_id)=coalesce(m.horse_id,m.jockey_id,m.trainer_id)
 WHERE m.squad_id=sq.id AND m.retired_at IS NULL AND p.id=ANY(v_owned);
 UPDATE public.stable_squads SET salary_cap=v_cap,salary_used=v_cost,salary_bank=v_cap-v_cost,
 trades_available=CASE WHEN p_token='reload' THEN v_allowance ELSE greatest(v_allowance-v_trade_count,0) END,updated_at=v_now WHERE id=sq.id;
 INSERT INTO public.stable_round_plans(squad_id,round_id,rule_version_id,lineup_id,initial_selection,baseline_price_ids,
 owned_price_ids,active_price_ids,captain_price_id,vice_captain_price_id,token,free_allowance,net_trades,trade_penalty,saved_at)
 VALUES(sq.id,rd.id,cv.rule_version_id,ln.id,v_initial,v_baseline,v_owned,v_act,p_captain_price_id,p_vice_captain_price_id,p_token,v_allowance,v_trade_count,v_penalty,v_now)
 ON CONFLICT(squad_id,round_id) DO UPDATE SET owned_price_ids=excluded.owned_price_ids,active_price_ids=excluded.active_price_ids,
 captain_price_id=excluded.captain_price_id,vice_captain_price_id=excluded.vice_captain_price_id,token=excluded.token,
 net_trades=excluded.net_trades,trade_penalty=excluded.trade_penalty,saved_at=excluded.saved_at RETURNING * INTO plan;
 PERFORM public.prepare_versioned_stable_ownership_snapshot(sq.id,rd.id);
 IF clock_timestamp()>=cr.lockout_at THEN RAISE EXCEPTION 'Save completed after lockout; all changes rolled back'; END IF;
 RETURN to_jsonb(plan)||jsonb_build_object('success',true,'status',p_status,'salary_cap',v_cap,'salary_used',v_cost,'salary_remaining',v_cap-v_cost,
 'free_trades_remaining',CASE WHEN p_token='reload' THEN v_allowance ELSE greatest(v_allowance-v_trade_count,0) END);
END $fn$;
REVOKE ALL ON FUNCTION public.save_versioned_stable_round_plan(uuid,uuid,uuid[],uuid[],uuid,uuid,text,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.save_versioned_stable_round_plan(uuid,uuid,uuid[],uuid[],uuid,uuid,text,text) TO service_role;

-- At round opening, carry the previously locked active/bench choices forward
-- for existing managers. No new participants are selected automatically.
CREATE FUNCTION public.prepare_versioned_stable_round_plans(p_round_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE r public.rounds%ROWTYPE; sq public.stable_squads%ROWTYPE; prev public.stable_round_plans%ROWTYPE; n integer:=0;
BEGIN
 SELECT * INTO STRICT r FROM public.rounds WHERE id=p_round_id;
 IF r.status<>'open' OR NOT EXISTS(SELECT 1 FROM public.seasons WHERE id=r.season_id AND game_mode='stable') THEN RAISE EXCEPTION 'Open Stable round required'; END IF;
 FOR sq IN SELECT * FROM public.stable_squads WHERE season_id=r.season_id AND status='active' ORDER BY id LOOP
   PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('stable-save|'||sq.season_id::text||'|'||sq.user_id::text,0));
   IF EXISTS(SELECT 1 FROM public.stable_round_plans WHERE squad_id=sq.id AND round_id=r.id) THEN CONTINUE; END IF;
   SELECT p.* INTO STRICT prev FROM public.stable_round_plans p JOIN public.rounds rr ON rr.id=p.round_id
   JOIN public.carnival_rounds q ON q.id=rr.carnival_round_id JOIN public.carnival_rounds cur ON cur.id=r.carnival_round_id
   WHERE p.squad_id=sq.id AND p.committed_at IS NOT NULL AND q.round_number<cur.round_number ORDER BY q.round_number DESC LIMIT 1;
   PERFORM public.save_versioned_stable_round_plan(r.id,sq.user_id,prev.owned_price_ids,prev.active_price_ids,
   prev.captain_price_id,prev.vice_captain_price_id,'none','draft');
   n:=n+1;
 END LOOP;
 RETURN jsonb_build_object('round_id',p_round_id,'carried_forward',n);
END $fn$;
REVOKE ALL ON FUNCTION public.prepare_versioned_stable_round_plans(uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.prepare_versioned_stable_round_plans(uuid) TO service_role;
-- Revert pending roster changes to the previous locked team. No committed
-- trade, token or bank can be modified; restore prior lineup and captain roles.
CREATE FUNCTION public.undo_versioned_stable_round_trades(p_round_id uuid,p_user_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE rd public.rounds%ROWTYPE; sq public.stable_squads%ROWTYPE;
 current_plan public.stable_round_plans%ROWTYPE; prev public.stable_round_plans%ROWTYPE;
BEGIN
 SELECT * INTO STRICT rd FROM public.rounds WHERE id=p_round_id;
 PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('stable-save|'||rd.season_id::text||'|'||p_user_id::text,0));
 SELECT * INTO STRICT sq FROM public.stable_squads WHERE season_id=rd.season_id AND user_id=p_user_id;
 SELECT * INTO STRICT current_plan FROM public.stable_round_plans WHERE squad_id=sq.id AND round_id=rd.id;
 IF current_plan.initial_selection OR current_plan.committed_at IS NOT NULL THEN
   RAISE EXCEPTION 'Undo requires an uncommitted plan and a previous locked squad';
 END IF;
 SELECT p.* INTO STRICT prev FROM public.stable_round_plans p JOIN public.rounds rr ON rr.id=p.round_id
 JOIN public.carnival_rounds q ON q.id=rr.carnival_round_id
 JOIN public.carnival_rounds cur ON cur.id=rd.carnival_round_id
 WHERE p.squad_id=sq.id AND p.committed_at IS NOT NULL AND q.round_number<cur.round_number
 ORDER BY q.round_number DESC LIMIT 1;
 IF prev.owned_price_ids IS DISTINCT FROM current_plan.baseline_price_ids THEN
   RAISE EXCEPTION 'Previous roster differs from the saved baseline';
 END IF;
 RETURN public.save_versioned_stable_round_plan(rd.id,p_user_id,prev.owned_price_ids,prev.active_price_ids,
 prev.captain_price_id,prev.vice_captain_price_id,
 CASE WHEN current_plan.token='reload' THEN 'none' ELSE current_plan.token END,'draft');
END $fn$;
REVOKE ALL ON FUNCTION public.undo_versioned_stable_round_trades(uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.undo_versioned_stable_round_trades(uuid,uuid) TO service_role;
COMMIT;
