-- 019 | Atomic round pricing coordinator. Calls 017 and 018 for every
-- registered entrant in the shared round, then writes one completion receipt.
-- No cron job or automatic trigger is enabled by this migration.
BEGIN;
CREATE TABLE public.carnival_round_pricing_runs (
 carnival_round_id uuid PRIMARY KEY,
 carnival_id uuid NOT NULL,
 rule_version_id uuid NOT NULL REFERENCES public.rule_versions(id) ON DELETE RESTRICT,
 horse_count integer NOT NULL CHECK(horse_count>=0),
 jockey_count integer NOT NULL CHECK(jockey_count>=0),
 trainer_count integer NOT NULL CHECK(trainer_count>=0),
 pricing_inputs jsonb NOT NULL CHECK(jsonb_typeof(pricing_inputs)='object'),
 completed_at timestamptz NOT NULL DEFAULT now(),
 FOREIGN KEY(carnival_round_id,carnival_id) REFERENCES public.carnival_rounds(id,carnival_id) ON DELETE RESTRICT
);
ALTER TABLE public.carnival_round_pricing_runs ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.carnival_round_pricing_runs FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT ON TABLE public.carnival_round_pricing_runs TO service_role;

CREATE FUNCTION public.apply_versioned_carnival_round_pricing(p_carnival_round_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $fn$
DECLARE
 cr public.carnival_rounds%ROWTYPE;
 cv public.carnivals%ROWTYPE;
 receipt public.carnival_round_pricing_runs%ROWTYPE;
 entrant record;
 move jsonb;
 input_snapshot jsonb;
 horses integer:=0;
 jockeys integer:=0;
 trainers integer:=0;
BEGIN
 SELECT * INTO STRICT cr FROM public.carnival_rounds r WHERE r.id=p_carnival_round_id;
 SELECT * INTO STRICT cv FROM public.carnivals c WHERE c.id=cr.carnival_id FOR SHARE;
 -- Serialize coordination and block concurrent changes to the round itself.
 SELECT * INTO STRICT cr FROM public.carnival_rounds r WHERE r.id=p_carnival_round_id FOR UPDATE;
 IF cr.carnival_id<>cv.id OR cv.lifecycle_status<>'active' OR cr.status<>'completed' THEN
   RAISE EXCEPTION 'Round pricing requires an active carnival and completed shared round';
 END IF;
 IF NOT EXISTS(SELECT 1 FROM public.rule_versions v WHERE v.id=cv.rule_version_id AND v.status='published')
 OR (SELECT count(*) FROM public.versioned_pricing_parameters p WHERE p.rule_version_id=cv.rule_version_id
   AND p.participant_type IN ('horse','jockey','trainer'))<>3 THEN
   RAISE EXCEPTION 'Published and fully configured pricing rule version required';
 END IF;
 -- Lock parent rows before descendants. All official fields used for pricing
 -- must stay settled during this standalone transaction.
 PERFORM r.id FROM public.races r WHERE r.carnival_round_id=cr.id ORDER BY r.id FOR UPDATE OF r;
 PERFORM e.id FROM public.race_entries e JOIN public.races r ON r.id=e.race_id
   WHERE r.carnival_round_id=cr.id ORDER BY e.id FOR UPDATE OF e;
 PERFORM rr.id FROM public.race_results rr JOIN public.race_entries e ON e.id=rr.race_entry_id
   JOIN public.races r ON r.id=e.race_id WHERE r.carnival_round_id=cr.id ORDER BY rr.id FOR UPDATE OF rr;
 IF NOT EXISTS(SELECT 1 FROM public.races r WHERE r.carnival_round_id=cr.id) THEN
   RAISE EXCEPTION 'Empty round cannot be priced';
 END IF;
 IF EXISTS(SELECT 1 FROM public.races r WHERE r.carnival_round_id=cr.id
   AND (r.status NOT IN ('official','cancelled','abandoned') OR r.status IS NULL)) THEN
   RAISE EXCEPTION 'Round contains unresolved races';
 END IF;
 IF EXISTS(SELECT 1 FROM public.races r WHERE r.carnival_round_id=cr.id AND r.status='official'
   AND (r.grade NOT IN ('G1','G2','G3','L','Listed') OR r.grade IS NULL
        OR r.scheduled_start IS NULL OR NOT isfinite(r.scheduled_start) OR r.scheduled_start>now()
        OR NOT EXISTS(SELECT 1 FROM public.race_entries e WHERE e.race_id=r.id))) THEN
   RAISE EXCEPTION 'Official race lacks valid schedule, grade or field';
 END IF;
 IF EXISTS(SELECT 1 FROM public.races r JOIN public.race_entries e ON e.race_id=r.id
   LEFT JOIN public.race_results rr ON rr.race_entry_id=e.id AND rr.is_official
   WHERE r.carnival_round_id=cr.id AND r.status='official' GROUP BY e.id HAVING count(rr.id)<>1) THEN
   RAISE EXCEPTION 'Round has missing or duplicate official results';
 END IF;
 IF EXISTS(SELECT 1 FROM public.races r JOIN public.race_entries e ON e.race_id=r.id
   JOIN public.race_results rr ON rr.race_entry_id=e.id AND rr.is_official
   WHERE r.carnival_round_id=cr.id AND r.status='official' AND
    (rr.result_status IS NULL OR rr.result_status NOT IN ('finished','non_finisher','scratched')
    OR (rr.result_status='finished' AND (rr.finishing_position IS NULL OR rr.finishing_position<1))
    OR (rr.result_status<>'finished' AND rr.finishing_position IS NOT NULL)
    OR (rr.result_status<>'scratched' AND (e.horse_id IS NULL OR e.jockey_id IS NULL OR e.trainer_id IS NULL)))) THEN
   RAISE EXCEPTION 'Official results have invalid placings, statuses or missing participant identities';
 END IF;
 IF EXISTS(SELECT 1 FROM public.races r JOIN public.race_entries e ON e.race_id=r.id
   JOIN public.race_results rr ON rr.race_entry_id=e.id AND rr.is_official
   WHERE r.carnival_round_id=cr.id AND r.status='official' AND rr.result_status IN ('finished','non_finisher')
   GROUP BY r.id,e.jockey_id HAVING count(*)>1) THEN
   RAISE EXCEPTION 'Jockey assigned to multiple actual runners in one race';
 END IF;

 -- Store exact pricing-relevant inputs; a later retry after a correction must
 -- not silently return a stale successful receipt. No legacy points or scaled prices.
 SELECT jsonb_build_object('rule_version_id',cv.rule_version_id,'round_number',cr.round_number,
 'races',coalesce((SELECT jsonb_agg(jsonb_build_object('id',r.id,'grade',r.grade,
 'scheduled_start_utc',r.scheduled_start AT TIME ZONE 'UTC','status',r.status) ORDER BY r.id)
 FROM public.races r WHERE r.carnival_round_id=cr.id),'[]'::jsonb),
 'entries',coalesce((SELECT jsonb_agg(jsonb_build_object('id',e.id,'race_id',e.race_id,'horse_id',e.horse_id,
  'jockey_id',e.jockey_id,'trainer_id',e.trainer_id) ORDER BY e.id)
 FROM public.race_entries e JOIN public.races r ON r.id=e.race_id WHERE r.carnival_round_id=cr.id),'[]'::jsonb),
 'official_results',coalesce((SELECT jsonb_agg(jsonb_build_object('id',rr.id,'race_entry_id',rr.race_entry_id,
 'status',rr.result_status,'position',rr.finishing_position) ORDER BY rr.id)
 FROM public.race_results rr JOIN public.race_entries e ON e.id=rr.race_entry_id JOIN public.races r ON r.id=e.race_id
 WHERE r.carnival_round_id=cr.id AND r.status='official' AND rr.is_official),'[]'::jsonb))
 INTO input_snapshot;
 SELECT * INTO receipt FROM public.carnival_round_pricing_runs pr WHERE pr.carnival_round_id=cr.id;
 IF FOUND THEN
   IF receipt.pricing_inputs IS DISTINCT FROM input_snapshot THEN
     RAISE EXCEPTION 'Priced round inputs have changed; correction and replay required';
   END IF;
   RETURN jsonb_build_object('applied',false,'round_id',cr.id,'horses',receipt.horse_count,
     'jockeys',receipt.jockey_count,'trainers',receipt.trainer_count,'completed_at',receipt.completed_at);
 END IF;
 IF EXISTS(SELECT 1 FROM public.carnival_rounds r WHERE r.carnival_id=cv.id AND r.round_number<cr.round_number
   AND (r.status<>'completed' OR NOT EXISTS(SELECT 1 FROM public.carnival_round_pricing_runs pr WHERE pr.carnival_round_id=r.id))) THEN
   RAISE EXCEPTION 'Earlier carnival rounds must be completed and priced first';
 END IF;
 IF EXISTS(SELECT 1 FROM public.participant_price_history h WHERE h.carnival_round_id=cr.id)
 OR EXISTS(SELECT 1 FROM public.participant_performance_history h WHERE h.carnival_round_id=cr.id) THEN
   RAISE EXCEPTION 'Round contains pre-existing participant pricing without a coordination receipt; review before pricing';
 END IF;

 -- Preflight all required registrations before applying any movements.
 FOR entrant IN
   SELECT DISTINCT x.kind,x.id FROM public.races r JOIN public.race_entries e ON e.race_id=r.id
   CROSS JOIN LATERAL (VALUES ('horse',e.horse_id),('jockey',e.jockey_id),('trainer',e.trainer_id)) x(kind,id)
   WHERE r.carnival_round_id=cr.id AND x.id IS NOT NULL ORDER BY x.kind,x.id
 LOOP
   IF NOT EXISTS(SELECT 1 FROM public.carnival_participant_prices p
       WHERE p.carnival_id=cv.id AND p.participant_type=entrant.kind
       AND coalesce(p.horse_id,p.jockey_id,p.trainer_id)=entrant.id
       AND p.opening_inputs->>'rule_version_id'=cv.rule_version_id::text) THEN
     RAISE EXCEPTION 'Missing matching registered % price for %',entrant.kind,entrant.id;
   END IF;
 END LOOP;
 FOR entrant IN
   SELECT DISTINCT x.kind,x.id FROM public.races r JOIN public.race_entries e ON e.race_id=r.id
   CROSS JOIN LATERAL (VALUES ('horse',e.horse_id),('jockey',e.jockey_id),('trainer',e.trainer_id)) x(kind,id)
   WHERE r.carnival_round_id=cr.id AND x.id IS NOT NULL ORDER BY x.kind,x.id
 LOOP
   IF entrant.kind='horse' THEN
     move:=public.apply_versioned_horse_round_price_movement(cr.id,entrant.id);
     horses:=horses+1;
   ELSE
     move:=public.apply_versioned_jockey_trainer_round_price_movement(cr.id,entrant.kind,entrant.id);
     IF entrant.kind='jockey' THEN jockeys:=jockeys+1; ELSE trainers:=trainers+1; END IF;
   END IF;
   IF move->>'applied' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'Unexpected pre-existing participant movement'; END IF;
 END LOOP;
 INSERT INTO public.carnival_round_pricing_runs(carnival_round_id,carnival_id,rule_version_id,horse_count,jockey_count,trainer_count,pricing_inputs)
 VALUES(cr.id,cv.id,cv.rule_version_id,horses,jockeys,trainers,input_snapshot)
 RETURNING * INTO receipt;
 RETURN jsonb_build_object('applied',true,'round_id',cr.id,'horses',horses,'jockeys',jockeys,
   'trainers',trainers,'completed_at',receipt.completed_at);
END $fn$;

REVOKE ALL ON FUNCTION public.apply_versioned_carnival_round_pricing(uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.apply_versioned_carnival_round_pricing(uuid) TO service_role;
-- The coordinator is now the only service-role entry point for price writes.
-- Its definer owner still has access to the underlying functions.
REVOKE EXECUTE ON FUNCTION public.apply_versioned_horse_round_price_movement(uuid,uuid) FROM service_role;
REVOKE EXECUTE ON FUNCTION public.apply_versioned_jockey_trainer_round_price_movement(uuid,text,uuid) FROM service_role;
DO $tests$
DECLARE sig text:='public.apply_versioned_carnival_round_pricing(uuid)';
BEGIN
 IF has_function_privilege('anon',sig,'EXECUTE') OR has_function_privilege('authenticated',sig,'EXECUTE')
 OR NOT has_function_privilege('service_role',sig,'EXECUTE') THEN RAISE EXCEPTION '019 incorrect coordinator grants'; END IF;
 IF has_function_privilege('service_role','public.apply_versioned_horse_round_price_movement(uuid,uuid)','EXECUTE')
 OR has_function_privilege('service_role','public.apply_versioned_jockey_trainer_round_price_movement(uuid,text,uuid)','EXECUTE') THEN
   RAISE EXCEPTION '019 direct per-participant service execution still enabled';
 END IF;
 IF NOT EXISTS(SELECT 1 FROM pg_catalog.pg_class WHERE oid='public.carnival_round_pricing_runs'::regclass AND relrowsecurity)
 OR has_table_privilege('anon','public.carnival_round_pricing_runs','SELECT')
 OR has_table_privilege('authenticated','public.carnival_round_pricing_runs','SELECT')
 OR has_table_privilege('service_role','public.carnival_round_pricing_runs','INSERT')
 OR has_table_privilege('service_role','public.carnival_round_pricing_runs','UPDATE')
 OR has_table_privilege('service_role','public.carnival_round_pricing_runs','DELETE') THEN
   RAISE EXCEPTION '019 receipt protection failed';
 END IF;
 RAISE NOTICE '019: atomic round coordinator and completion receipt installed';
END $tests$;
COMMIT;
