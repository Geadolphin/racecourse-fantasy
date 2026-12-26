-- 041 | Explicit result corrections, with score and price replay in one transaction.
-- Limited to placing/finish-status corrections for the same actual starters.
-- Changes to starter identities, archived results, and corrections after a later
-- round opens or cup results settle require a separate administrative review.
BEGIN;
CREATE TABLE public.versioned_race_result_corrections (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 race_id uuid NOT NULL REFERENCES public.races(id) ON DELETE RESTRICT,
 carnival_round_id uuid NOT NULL REFERENCES public.carnival_rounds(id) ON DELETE RESTRICT,
 rule_version_id uuid NOT NULL REFERENCES public.rule_versions(id) ON DELETE RESTRICT,
 previous_receipt_id uuid NOT NULL REFERENCES public.versioned_race_feed_receipts(id) ON DELETE RESTRICT,
 corrected_receipt_id uuid NOT NULL UNIQUE REFERENCES public.versioned_race_feed_receipts(id) ON DELETE RESTRICT,
 reason text NOT NULL CHECK(length(btrim(reason)) BETWEEN 1 AND 1000),
 before_results jsonb NOT NULL CHECK(jsonb_typeof(before_results)='array'),
 after_results jsonb NOT NULL CHECK(jsonb_typeof(after_results)='array'),
 scoring_result jsonb NOT NULL,
 pricing_replay jsonb,
 corrected_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
ALTER TABLE public.versioned_race_result_corrections ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.versioned_race_result_corrections FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT ON public.versioned_race_result_corrections TO service_role;
CREATE INDEX versioned_race_result_corrections_race_idx ON public.versioned_race_result_corrections(race_id,corrected_at DESC);

CREATE FUNCTION public.correct_versioned_race_placings(p_race_id uuid,p_entries jsonb,p_reason text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE
 r public.races%ROWTYPE; q public.carnival_rounds%ROWTYPE; c public.carnivals%ROWTYPE;
 prior public.versioned_race_feed_receipts%ROWTYPE; fin public.versioned_carnival_round_finalisations%ROWTYPE;
 n integer; after_rows jsonb; before_rows jsonb; normalized_entries jsonb;
 new_receipt uuid; correction_id uuid; out_scores jsonb:='[]'::jsonb; out_replay jsonb;
 x record; score jsonb; replay_time timestamptz;
BEGIN
 IF p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 1 AND 1000
 OR jsonb_typeof(p_entries) IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'Correction requires complete result entries and a reason'; END IF;
 n:=jsonb_array_length(p_entries);
 IF n<1 OR n>100 THEN RAISE EXCEPTION 'Invalid correction field size'; END IF;
 SELECT * INTO STRICT r FROM public.races WHERE id=p_race_id;
 SELECT * INTO STRICT q FROM public.carnival_rounds WHERE id=r.carnival_round_id;
 SELECT * INTO STRICT c FROM public.carnivals WHERE id=q.carnival_id FOR UPDATE;
 SELECT * INTO STRICT q FROM public.carnival_rounds WHERE id=q.id FOR UPDATE;
 SELECT * INTO STRICT r FROM public.races WHERE id=p_race_id FOR UPDATE;
 IF c.lifecycle_status<>'active' OR q.carnival_id<>c.id OR r.carnival_round_id<>q.id
 OR q.status NOT IN ('locked','completed') OR r.status<>'official'
 OR NOT EXISTS(SELECT 1 FROM public.rule_versions v WHERE v.id=c.rule_version_id AND v.status='published' AND v.code<>'2026-legacy') THEN
   RAISE EXCEPTION 'Only official results in active new-version locked or completed rounds may be corrected';
 END IF;
 -- The published later team and price snapshots are immutable. Do not silently
 -- change the basis on which subsequent teams were selected.
 IF EXISTS(SELECT 1 FROM public.carnival_rounds later
 WHERE later.carnival_id=c.id AND later.round_number>q.round_number AND
 (later.status<>'draft' OR EXISTS(SELECT 1 FROM public.carnival_round_price_snapshots s WHERE s.carnival_round_id=later.id))) THEN
   RAISE EXCEPTION 'Later round already opened or prepared; administrative review required';
 END IF;
 IF EXISTS(SELECT 1 FROM public.cup_stages cs JOIN public.rounds rd ON rd.id=cs.round_id
 WHERE rd.carnival_round_id=q.id AND cs.is_complete) THEN RAISE EXCEPTION 'Settled cup stage requires administrative review'; END IF;
 PERFORM 1 FROM public.race_entries WHERE race_id=r.id ORDER BY id FOR UPDATE;
 PERFORM 1 FROM public.race_results rr JOIN public.race_entries e ON e.id=rr.race_entry_id
 WHERE e.race_id=r.id ORDER BY rr.id FOR UPDATE OF rr;
 SELECT * INTO STRICT prior FROM public.versioned_race_feed_receipts a
 WHERE a.race_id=r.id AND a.feed_kind='results_import' AND a.race_outcome='official'
 ORDER BY a.imported_at DESC,a.id DESC LIMIT 1;
 IF prior.rule_version_id<>c.rule_version_id THEN RAISE EXCEPTION 'Original result rule version does not match'; END IF;
 IF n<>(SELECT count(*) FROM public.race_entries WHERE race_id=r.id)
 OR n<>(SELECT count(DISTINCT a.race_entry_id) FROM jsonb_to_recordset(p_entries) a(race_entry_id uuid))
 OR EXISTS(SELECT 1 FROM jsonb_to_recordset(p_entries) a(race_entry_id uuid,status text,finishing_position integer,is_dead_heat boolean)
 LEFT JOIN public.race_entries e ON e.id=a.race_entry_id AND e.race_id=r.id
 LEFT JOIN public.race_results rr ON rr.race_entry_id=e.id
 WHERE e.id IS NULL OR rr.id IS NULL OR rr.is_official IS DISTINCT FROM true OR rr.result_rule_version_id IS DISTINCT FROM c.rule_version_id
 OR a.status IS NULL OR a.status NOT IN ('finished','non_finisher','scratched')
 OR (a.status='scratched') IS DISTINCT FROM (rr.result_status='scratched')
 OR (a.status='finished' AND (a.finishing_position IS NULL OR a.finishing_position<=0))
 OR (a.status<>'finished' AND (a.finishing_position IS NOT NULL OR coalesce(a.is_dead_heat,false)))) THEN
 RAISE EXCEPTION 'Complete official field required; changes to actual starters require administrative review';
 END IF;
 IF EXISTS(SELECT 1 FROM (
 SELECT a.finishing_position,coalesce(a.is_dead_heat,false) tied_flag,
 rank() OVER(ORDER BY a.finishing_position) expected,count(*) OVER(PARTITION BY a.finishing_position) tied
 FROM jsonb_to_recordset(p_entries) a(status text,finishing_position integer,is_dead_heat boolean) WHERE a.status='finished'
 ) z WHERE z.finishing_position<>z.expected OR z.tied_flag<>(z.tied>1)) THEN
 RAISE EXCEPTION 'Invalid corrected placing sequence/dead heat flags'; END IF;
 SELECT jsonb_agg(to_jsonb(rr) ORDER BY rr.race_entry_id) INTO before_rows
 FROM public.race_results rr JOIN public.race_entries e ON e.id=rr.race_entry_id WHERE e.race_id=r.id;
 SELECT jsonb_agg(jsonb_build_object('race_entry_id',a.race_entry_id,'status',a.status,'jockey_id',e.jockey_id,
 'trainer_id',e.trainer_id,'finishing_position',a.finishing_position,'is_dead_heat',coalesce(a.is_dead_heat,false)) ORDER BY a.race_entry_id)
 INTO normalized_entries
 FROM jsonb_to_recordset(p_entries) a(race_entry_id uuid,status text,finishing_position integer,is_dead_heat boolean)
 JOIN public.race_entries e ON e.id=a.race_entry_id;
 IF NOT EXISTS(SELECT 1 FROM jsonb_to_recordset(normalized_entries) a(race_entry_id uuid,status text,finishing_position integer,is_dead_heat boolean)
 JOIN public.race_results rr ON rr.race_entry_id=a.race_entry_id
 WHERE rr.result_status IS DISTINCT FROM a.status OR rr.finishing_position IS DISTINCT FROM a.finishing_position
 OR rr.is_dead_heat IS DISTINCT FROM a.is_dead_heat) THEN
 RETURN jsonb_build_object('changed',false,'race_id',r.id,'receipt_id',prior.id); END IF;
 IF q.status='completed' THEN
   SELECT * INTO STRICT fin FROM public.versioned_carnival_round_finalisations WHERE carnival_round_id=q.id FOR UPDATE;
   IF fin.rule_version_id<>c.rule_version_id OR NOT EXISTS(SELECT 1 FROM public.carnival_round_pricing_runs p
   WHERE p.carnival_round_id=q.id AND p.completed_at=fin.pricing_receipt_completed_at) THEN
     RAISE EXCEPTION 'Stale finalisation receipt; review before correction'; END IF;
 END IF;
 UPDATE public.race_results rr SET result_status=a.status,finishing_position=a.finishing_position,
 is_dead_heat=a.is_dead_heat,fantasy_points=public.calculate_versioned_participant_points(c.rule_version_id,'horse',r.grade,a.finishing_position,a.status),
 updated_at=clock_timestamp()
 FROM jsonb_to_recordset(normalized_entries) a(race_entry_id uuid,status text,finishing_position integer,is_dead_heat boolean)
 WHERE rr.race_entry_id=a.race_entry_id;
 SELECT jsonb_agg(to_jsonb(rr) ORDER BY rr.race_entry_id) INTO after_rows
 FROM public.race_results rr JOIN public.race_entries e ON e.id=rr.race_entry_id WHERE e.race_id=r.id;
 IF q.status='locked' THEN
   out_scores:=public.advance_versioned_carnival_round(q.id,'refresh_scores');
 ELSE
   -- Replay the latest completed round and update its finalisation receipt.
   -- Recalculate both modes using their original locked selection snapshots.
   FOR x IN SELECT rd.id,s.game_mode FROM public.rounds rd JOIN public.seasons s ON s.id=rd.season_id
   WHERE rd.carnival_round_id=q.id ORDER BY rd.id LOOP
     IF x.game_mode='classic' THEN score:=public.refresh_versioned_classic_round_scores(x.id);
     ELSIF x.game_mode='stable' THEN score:=public.refresh_versioned_stable_round_scores(x.id);
     ELSE RAISE EXCEPTION 'Unexpected competition mode'; END IF;
     out_scores:=out_scores||jsonb_build_array(score);
   END LOOP;
   IF jsonb_array_length(out_scores)<>fin.competition_count THEN RAISE EXCEPTION 'Finalisation competition count changed'; END IF;
   out_replay:=public.replay_versioned_carnival_pricing_and_caps(q.id,btrim(p_reason));
   SELECT completed_at INTO STRICT replay_time FROM public.carnival_round_pricing_runs WHERE carnival_round_id=q.id;
   UPDATE public.versioned_carnival_round_finalisations SET pricing_receipt_completed_at=replay_time WHERE carnival_round_id=q.id;
 END IF;
 INSERT INTO public.versioned_race_feed_receipts(race_id,carnival_round_id,rule_version_id,feed_kind,source_type,race_outcome,normalized_payload,entry_count)
 VALUES(r.id,q.id,c.rule_version_id,'results_import','admin_manual','official',jsonb_build_object('status','official','entries',normalized_entries),n)
 RETURNING id INTO new_receipt;
 INSERT INTO public.versioned_race_result_corrections(race_id,carnival_round_id,rule_version_id,previous_receipt_id,corrected_receipt_id,reason,before_results,after_results,scoring_result,pricing_replay)
 VALUES(r.id,q.id,c.rule_version_id,prior.id,new_receipt,btrim(p_reason),before_rows,after_rows,out_scores,out_replay)
 RETURNING id INTO correction_id;
 RETURN jsonb_build_object('changed',true,'race_id',r.id,'correction_id',correction_id,'receipt_id',new_receipt,'scores',out_scores,'pricing_replay',out_replay);
END $fn$;
REVOKE ALL ON FUNCTION public.correct_versioned_race_placings(uuid,jsonb,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.correct_versioned_race_placings(uuid,jsonb,text) TO service_role;
COMMIT;
