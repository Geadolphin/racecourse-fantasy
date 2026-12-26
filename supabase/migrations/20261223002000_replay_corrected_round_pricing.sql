-- 020 | Controlled correction replay for already-priced ACTIVE carnival rounds.
-- Preserve original receipts, prices and affected ledger rows in an audit table.
-- Replay the corrected round and all subsequently priced rounds atomically.
-- Does not edit official results, race-entry salaries, teams or player scores.
BEGIN;
CREATE TABLE public.carnival_pricing_replays (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 carnival_id uuid NOT NULL REFERENCES public.carnivals(id) ON DELETE RESTRICT,
 from_round_id uuid NOT NULL,
 rule_version_id uuid NOT NULL REFERENCES public.rule_versions(id) ON DELETE RESTRICT,
 reason text NOT NULL CHECK(length(btrim(reason)) BETWEEN 1 AND 1000),
 before_state jsonb NOT NULL CHECK(jsonb_typeof(before_state)='object'),
 after_state jsonb NOT NULL CHECK(jsonb_typeof(after_state)='object'),
 replayed_round_count integer NOT NULL CHECK(replayed_round_count>0),
 replayed_at timestamptz NOT NULL DEFAULT now(),
 FOREIGN KEY(from_round_id,carnival_id) REFERENCES public.carnival_rounds(id,carnival_id) ON DELETE RESTRICT
);
ALTER TABLE public.carnival_pricing_replays ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.carnival_pricing_replays FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT ON TABLE public.carnival_pricing_replays TO service_role;

CREATE FUNCTION public.replay_versioned_carnival_round_pricing(
 p_from_round_id uuid,p_reason text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $fn$
DECLARE
 cr public.carnival_rounds%ROWTYPE;
 cv public.carnivals%ROWTYPE;
 rr record;
 pp public.carnival_participant_prices%ROWTYPE;
 suffix_ids uuid[];
 affected_ids uuid[];
 before_snapshot jsonb;
 after_snapshot jsonb;
 recent_scores integer[];
 career_starts integer;
 rewind_price integer;
 rewind_be numeric;
 replay_id uuid;
 result jsonb;
BEGIN
 IF p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 1 AND 1000 THEN
   RAISE EXCEPTION 'An explicit correction reason of 1 to 1000 characters is required';
 END IF;
 SELECT * INTO STRICT cr FROM public.carnival_rounds r WHERE r.id=p_from_round_id;
 -- Exclusive carnival row lock prevents a second coordinator or registrations
 -- from advancing its pricing ledger while it is being rewound.
 SELECT * INTO STRICT cv FROM public.carnivals c WHERE c.id=cr.carnival_id FOR UPDATE;
 SELECT * INTO STRICT cr FROM public.carnival_rounds r WHERE r.id=p_from_round_id FOR UPDATE;
 IF cr.carnival_id<>cv.id OR cv.lifecycle_status<>'active' OR cr.status<>'completed' THEN
   RAISE EXCEPTION 'Only a completed round in an active carnival can be replayed';
 END IF;
 IF NOT EXISTS(SELECT 1 FROM public.rule_versions v WHERE v.id=cv.rule_version_id AND v.status='published') THEN
   RAISE EXCEPTION 'Published pricing rules required';
 END IF;
 IF NOT EXISTS(SELECT 1 FROM public.carnival_round_pricing_runs x WHERE x.carnival_round_id=cr.id) THEN
   RAISE EXCEPTION 'Round has no coordinated pricing receipt to replay';
 END IF;
 PERFORM r.id FROM public.carnival_rounds r WHERE r.carnival_id=cv.id ORDER BY r.round_number,r.id FOR UPDATE OF r;
 SELECT array_agg(r.id ORDER BY r.round_number,r.id) INTO suffix_ids
 FROM public.carnival_rounds r JOIN public.carnival_round_pricing_runs x ON x.carnival_round_id=r.id
 WHERE r.carnival_id=cv.id AND r.round_number>=cr.round_number;
 IF suffix_ids IS NULL OR cardinality(suffix_ids)=0 OR suffix_ids[1]<>cr.id THEN
   RAISE EXCEPTION 'No valid replay suffix';
 END IF;
 IF EXISTS(SELECT 1 FROM public.carnival_round_pricing_runs x
   JOIN public.carnival_rounds r ON r.id=x.carnival_round_id
   WHERE x.carnival_id=cv.id AND (r.status<>'completed' OR x.rule_version_id<>cv.rule_version_id))
 OR EXISTS(SELECT 1 FROM public.participant_price_history h WHERE h.carnival_id=cv.id AND
   (h.rule_version_id<>cv.rule_version_id OR NOT EXISTS(SELECT 1 FROM public.carnival_round_pricing_runs x WHERE x.carnival_round_id=h.carnival_round_id)))
 OR EXISTS(SELECT 1 FROM public.participant_performance_history h WHERE h.carnival_id=cv.id
   AND h.source_type<>'historical_seed' AND NOT EXISTS(SELECT 1 FROM public.carnival_round_pricing_runs x WHERE x.carnival_round_id=h.carnival_round_id)) THEN
   RAISE EXCEPTION 'Inconsistent pricing ledger; manual review required before replay';
 END IF;
 -- Earlier round receipts must still match their official inputs. If another
 -- correction changed an earlier round, replay must begin from that round.
 FOR rr IN SELECT r.id FROM public.carnival_rounds r
   JOIN public.carnival_round_pricing_runs x ON x.carnival_round_id=r.id
   WHERE r.carnival_id=cv.id AND r.round_number<cr.round_number ORDER BY r.round_number,r.id
 LOOP
   result:=public.apply_versioned_carnival_round_pricing(rr.id);
   IF result->>'applied' IS DISTINCT FROM 'false' THEN RAISE EXCEPTION 'Unexpected earlier round pricing state'; END IF;
 END LOOP;
 -- Lock all replay source rows in the same parent-first order as 019.
 PERFORM r.id FROM public.races r WHERE r.carnival_round_id=ANY(suffix_ids) ORDER BY r.id FOR UPDATE OF r;
 PERFORM e.id FROM public.race_entries e JOIN public.races r ON r.id=e.race_id
   WHERE r.carnival_round_id=ANY(suffix_ids) ORDER BY e.id FOR UPDATE OF e;
 PERFORM z.id FROM public.race_results z JOIN public.race_entries e ON e.id=z.race_entry_id JOIN public.races r ON r.id=e.race_id
   WHERE r.carnival_round_id=ANY(suffix_ids) ORDER BY z.id FOR UPDATE OF z;
 PERFORM p.id FROM public.carnival_participant_prices p WHERE p.carnival_id=cv.id ORDER BY p.id FOR UPDATE OF p;
 IF EXISTS(SELECT 1 FROM public.carnival_participant_prices p WHERE p.carnival_id=cv.id
   AND p.opening_inputs->>'rule_version_id' IS DISTINCT FROM cv.rule_version_id::text) THEN
   RAISE EXCEPTION 'Participant registered with mismatched rules';
 END IF;
 -- Validate receipt counts before removing any rows. This also rejects partial
 -- manual edits to the pricing ledger.
 IF EXISTS(SELECT 1 FROM public.carnival_round_pricing_runs x WHERE x.carnival_id=cv.id AND
   (SELECT count(*) FROM public.participant_price_history h WHERE h.carnival_round_id=x.carnival_round_id)
   <>x.horse_count+x.jockey_count+x.trainer_count) THEN
   RAISE EXCEPTION 'Pricing receipt and ledger counts disagree';
 END IF;
 SELECT coalesce(array_agg(DISTINCT h.participant_price_id),ARRAY[]::uuid[]) INTO affected_ids
 FROM public.participant_price_history h WHERE h.carnival_round_id=ANY(suffix_ids);
 SELECT jsonb_build_object('round_ids',suffix_ids,
  'receipts',coalesce((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.carnival_round_id) FROM public.carnival_round_pricing_runs x WHERE x.carnival_round_id=ANY(suffix_ids)),'[]'::jsonb),
  'price_history',coalesce((SELECT jsonb_agg(to_jsonb(h) ORDER BY h.id) FROM public.participant_price_history h WHERE h.carnival_round_id=ANY(suffix_ids)),'[]'::jsonb),
  'performance_history',coalesce((SELECT jsonb_agg(to_jsonb(h) ORDER BY h.id) FROM public.participant_performance_history h WHERE h.carnival_round_id=ANY(suffix_ids)),'[]'::jsonb),
  'participant_prices',coalesce((SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM public.carnival_participant_prices p WHERE p.carnival_id=cv.id),'[]'::jsonb))
 INTO before_snapshot;

 DELETE FROM public.participant_performance_history h WHERE h.carnival_round_id=ANY(suffix_ids);
 DELETE FROM public.participant_price_history h WHERE h.carnival_round_id=ANY(suffix_ids);
 DELETE FROM public.carnival_round_pricing_runs x WHERE x.carnival_round_id=ANY(suffix_ids);

 -- Restore the underlying salary and BE from the ledger before the replay.
 -- Opening inputs and historical seed rows remain untouched.
 FOR pp IN SELECT * FROM public.carnival_participant_prices p WHERE p.id=ANY(affected_ids) ORDER BY p.id
 LOOP
   SELECT h.price_after INTO rewind_price FROM public.participant_price_history h
   JOIN public.carnival_rounds r ON r.id=h.carnival_round_id
   WHERE h.participant_price_id=pp.id ORDER BY r.round_number DESC,h.id LIMIT 1;
   rewind_price:=coalesce(rewind_price,pp.opening_price);
   SELECT coalesce(array_agg(s.fantasy_points ORDER BY s.performance_at DESC,s.id),ARRAY[]::integer[])
   INTO recent_scores FROM (SELECT h.id,h.performance_at,h.fantasy_points FROM public.participant_performance_history h
     WHERE h.participant_price_id=pp.id ORDER BY h.performance_at DESC,h.id LIMIT 2) s;
   IF pp.participant_type='horse' THEN
     SELECT (pp.opening_inputs->>'verified_career_starts')::integer+
       count(*) FILTER(WHERE h.source_type='race')::integer INTO career_starts
     FROM public.participant_performance_history h WHERE h.participant_price_id=pp.id;
     rewind_be:=public.calculate_versioned_horse_break_even(cv.rule_version_id,rewind_price,career_starts,recent_scores);
   ELSE
     rewind_be:=public.calculate_versioned_jockey_trainer_break_even(cv.rule_version_id,pp.participant_type,rewind_price,recent_scores);
   END IF;
   UPDATE public.carnival_participant_prices SET current_price=rewind_price,break_even=rewind_be,
     projected_price_change=NULL,updated_at=now() WHERE id=pp.id;
 END LOOP;
 FOR rr IN SELECT r.id FROM public.carnival_rounds r WHERE r.id=ANY(suffix_ids) ORDER BY r.round_number,r.id
 LOOP
   result:=public.apply_versioned_carnival_round_pricing(rr.id);
   IF result->>'applied' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'Replay did not apply expected round'; END IF;
 END LOOP;
 SELECT jsonb_build_object('round_ids',suffix_ids,
  'receipts',coalesce((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.carnival_round_id) FROM public.carnival_round_pricing_runs x WHERE x.carnival_round_id=ANY(suffix_ids)),'[]'::jsonb),
  'price_history',coalesce((SELECT jsonb_agg(to_jsonb(h) ORDER BY h.id) FROM public.participant_price_history h WHERE h.carnival_round_id=ANY(suffix_ids)),'[]'::jsonb),
  'performance_history',coalesce((SELECT jsonb_agg(to_jsonb(h) ORDER BY h.id) FROM public.participant_performance_history h WHERE h.carnival_round_id=ANY(suffix_ids)),'[]'::jsonb),
  'participant_prices',coalesce((SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM public.carnival_participant_prices p WHERE p.carnival_id=cv.id),'[]'::jsonb))
 INTO after_snapshot;
 INSERT INTO public.carnival_pricing_replays(carnival_id,from_round_id,rule_version_id,reason,before_state,after_state,replayed_round_count)
 VALUES(cv.id,cr.id,cv.rule_version_id,btrim(p_reason),before_snapshot,after_snapshot,cardinality(suffix_ids))
 RETURNING id INTO replay_id;
 RETURN jsonb_build_object('replayed',true,'replay_id',replay_id,'carnival_id',cv.id,'from_round_id',cr.id,'round_count',cardinality(suffix_ids));
END $fn$;

REVOKE ALL ON FUNCTION public.replay_versioned_carnival_round_pricing(uuid,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.replay_versioned_carnival_round_pricing(uuid,text) TO service_role;
DO $tests$
DECLARE sig text:='public.replay_versioned_carnival_round_pricing(uuid,text)';
BEGIN
 IF has_function_privilege('anon',sig,'EXECUTE') OR has_function_privilege('authenticated',sig,'EXECUTE')
 OR NOT has_function_privilege('service_role',sig,'EXECUTE') THEN RAISE EXCEPTION '020 incorrect replay grants'; END IF;
 IF NOT EXISTS(SELECT 1 FROM pg_catalog.pg_class WHERE oid='public.carnival_pricing_replays'::regclass AND relrowsecurity)
 OR has_table_privilege('anon','public.carnival_pricing_replays','SELECT')
 OR has_table_privilege('authenticated','public.carnival_pricing_replays','SELECT')
 OR has_table_privilege('service_role','public.carnival_pricing_replays','INSERT')
 OR has_table_privilege('service_role','public.carnival_pricing_replays','UPDATE')
 OR has_table_privilege('service_role','public.carnival_pricing_replays','DELETE')
 OR has_table_privilege('service_role','public.participant_price_history','DELETE')
 OR has_table_privilege('service_role','public.participant_performance_history','DELETE') THEN
   RAISE EXCEPTION '020 audit or ledger protection failed';
 END IF;
 RAISE NOTICE '020: controlled replay and audit installed';
END $tests$;
COMMIT;
