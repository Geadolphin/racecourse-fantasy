-- 027 | Atomically replay participant prices AND previously finalised player caps.
-- Preserve the original locked cap/cost. Record prior-round corrections as a
-- separate adjustment instead of retroactively invalidating a locked roster.
-- A live Stable squad that would become over-budget requires manual review:
-- fail the entire correction rather than invent a debt or forced-trade rule.
BEGIN;
ALTER TABLE public.classic_salary_cap_history ADD COLUMN prior_cap_adjustment integer NOT NULL DEFAULT 0;
ALTER TABLE public.stable_salary_cap_history ADD COLUMN prior_cap_adjustment integer NOT NULL DEFAULT 0;
DO $ddl$
DECLARE tbl text; con text;
BEGIN
 FOREACH tbl IN ARRAY ARRAY['classic_salary_cap_history','stable_salary_cap_history'] LOOP
   SELECT c.conname INTO STRICT con FROM pg_catalog.pg_constraint c
   WHERE c.conrelid=('public.'||tbl)::regclass AND c.contype='c'
   AND pg_get_constraintdef(c.oid) LIKE '%salary_cap_after%' AND pg_get_constraintdef(c.oid) LIKE '%net_price_change%';
   EXECUTE format('ALTER TABLE public.%I DROP CONSTRAINT %I',tbl,con);
   EXECUTE format('ALTER TABLE public.%I ADD CONSTRAINT %I CHECK(salary_cap_after::bigint=salary_cap_before::bigint+prior_cap_adjustment::bigint+net_price_change::bigint)',tbl,tbl||'_reconciled_cap');
 END LOOP;
END $ddl$;
CREATE TABLE public.carnival_salary_cap_replays (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 pricing_replay_id uuid NOT NULL UNIQUE REFERENCES public.carnival_pricing_replays(id) ON DELETE RESTRICT,
 carnival_id uuid NOT NULL REFERENCES public.carnivals(id) ON DELETE RESTRICT,
 from_round_id uuid NOT NULL,
 before_state jsonb NOT NULL CHECK(jsonb_typeof(before_state)='object'),
 after_state jsonb NOT NULL CHECK(jsonb_typeof(after_state)='object'),
 replayed_at timestamptz NOT NULL DEFAULT now(),
 FOREIGN KEY(from_round_id,carnival_id) REFERENCES public.carnival_rounds(id,carnival_id) ON DELETE RESTRICT
);
ALTER TABLE public.carnival_salary_cap_replays ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.carnival_salary_cap_replays FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT ON TABLE public.carnival_salary_cap_replays TO service_role;

CREATE FUNCTION public.replay_versioned_carnival_pricing_and_caps(p_from_round_id uuid,p_reason text)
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
   WHERE m.squad_id=sq.id AND num_nonnulls(m.horse_id,m.jockey_id,m.trainer_id)=1;
   IF live_count<>(SELECT count(*) FROM public.stable_squad_members m WHERE m.squad_id=sq.id) OR live_cost>cap THEN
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

REVOKE ALL ON FUNCTION public.replay_versioned_carnival_pricing_and_caps(uuid,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.replay_versioned_carnival_pricing_and_caps(uuid,text) TO service_role;
-- Prevent bypassing salary reconciliation through the old price-only endpoint.
REVOKE EXECUTE ON FUNCTION public.replay_versioned_carnival_round_pricing(uuid,text) FROM service_role;
DO $tests$
DECLARE sig text:='public.replay_versioned_carnival_pricing_and_caps(uuid,text)';
BEGIN
 IF has_function_privilege('anon',sig,'EXECUTE') OR has_function_privilege('authenticated',sig,'EXECUTE') OR NOT has_function_privilege('service_role',sig,'EXECUTE')
 OR has_function_privilege('service_role','public.replay_versioned_carnival_round_pricing(uuid,text)','EXECUTE') THEN RAISE EXCEPTION '027 replay grants incorrect'; END IF;
 IF NOT EXISTS(SELECT 1 FROM pg_catalog.pg_class WHERE oid='public.carnival_salary_cap_replays'::regclass AND relrowsecurity)
 OR has_table_privilege('anon','public.carnival_salary_cap_replays','SELECT') OR has_table_privilege('authenticated','public.carnival_salary_cap_replays','SELECT')
 OR has_table_privilege('service_role','public.carnival_salary_cap_replays','INSERT') OR has_table_privilege('service_role','public.carnival_salary_cap_replays','UPDATE')
 OR has_table_privilege('service_role','public.carnival_salary_cap_replays','DELETE') THEN RAISE EXCEPTION '027 audit permissions failed'; END IF;
END $tests$;
COMMIT;
