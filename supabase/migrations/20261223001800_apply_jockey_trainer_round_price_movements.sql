-- 018 | Persist one jockey/trainer's underlying salary change per completed round.
-- Official raw points summed across eligible runners. Zero-point actual
-- participation is active; all scratches/abandonments are inactive.
-- Uses the registered history and 014 movement calculation. No scheduling.
BEGIN;
CREATE FUNCTION public.apply_versioned_jockey_trainer_round_price_movement(
 p_carnival_round_id uuid,p_participant_type text,p_participant_id uuid
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $fn$
DECLARE
 cr public.carnival_rounds%ROWTYPE;
 cv public.carnivals%ROWTYPE;
 pp public.carnival_participant_prices%ROWTYPE;
 old_log public.participant_price_history%ROWTYPE;
 race_row record;
 move jsonb;
 results jsonb:='[]'::jsonb;
 scores integer[];
 points integer:=0;
 entry_points integer;
 starts integer:=0;
 cutoff timestamptz;
 prev_time timestamptz;
 last_start timestamptz;
 history_id uuid;
BEGIN
 IF p_participant_type IS NULL OR p_participant_type NOT IN ('jockey','trainer') OR p_participant_id IS NULL THEN
   RAISE EXCEPTION 'Valid jockey or trainer identity required';
 END IF;
 SELECT * INTO STRICT cr FROM public.carnival_rounds r WHERE r.id=p_carnival_round_id;
 SELECT * INTO STRICT cv FROM public.carnivals c WHERE c.id=cr.carnival_id FOR SHARE;
 SELECT * INTO STRICT cr FROM public.carnival_rounds r WHERE r.id=p_carnival_round_id FOR SHARE;
 IF cr.carnival_id<>cv.id OR cv.lifecycle_status<>'active' OR cr.status<>'completed' THEN
   RAISE EXCEPTION 'Participant pricing requires an active carnival and completed round';
 END IF;
 IF NOT EXISTS(SELECT 1 FROM public.rule_versions v WHERE v.id=cv.rule_version_id AND v.status='published') THEN
   RAISE EXCEPTION 'Published carnival pricing rules required';
 END IF;
 SELECT * INTO STRICT pp FROM public.carnival_participant_prices p
 WHERE p.carnival_id=cv.id AND
 ((p_participant_type='jockey' AND p.jockey_id=p_participant_id) OR
  (p_participant_type='trainer' AND p.trainer_id=p_participant_id)) FOR UPDATE;
 IF pp.opening_inputs->>'rule_version_id' IS DISTINCT FROM cv.rule_version_id::text THEN
   RAISE EXCEPTION 'Price registration rule version does not match carnival';
 END IF;
 SELECT * INTO old_log FROM public.participant_price_history h
 WHERE h.participant_price_id=pp.id AND h.carnival_round_id=cr.id;
 IF FOUND THEN
   IF old_log.rule_version_id<>cv.rule_version_id THEN RAISE EXCEPTION 'Existing ledger rule version mismatch'; END IF;
   RETURN jsonb_build_object('applied',false,'history_id',old_log.id,'price_before',old_log.price_before,
     'price_after',old_log.price_after,'current_price',pp.current_price,'price_change',old_log.price_change);
 END IF;

 IF NOT EXISTS(SELECT 1 FROM public.races r JOIN public.race_entries e ON e.race_id=r.id
   WHERE r.carnival_round_id=cr.id AND
   CASE p_participant_type WHEN 'jockey' THEN e.jockey_id ELSE e.trainer_id END=p_participant_id) THEN
   RAISE EXCEPTION 'Participant has no entries in this round';
 END IF;
 IF EXISTS(SELECT 1 FROM public.races r WHERE r.carnival_round_id=cr.id AND r.status NOT IN ('official','cancelled','abandoned')) THEN
   RAISE EXCEPTION 'Round contains unresolved races';
 END IF;
 -- Complete official fields and actual participant identities are required:
 -- missing assignments might otherwise silently omit a ride or runner.
 IF EXISTS(SELECT 1 FROM public.races r JOIN public.race_entries e ON e.race_id=r.id
   LEFT JOIN public.race_results rr ON rr.race_entry_id=e.id AND rr.is_official
   WHERE r.carnival_round_id=cr.id AND r.status='official'
   GROUP BY e.id HAVING count(rr.id)<>1) THEN
   RAISE EXCEPTION 'Round has missing or duplicate official results';
 END IF;
 IF EXISTS(SELECT 1 FROM public.races r JOIN public.race_entries e ON e.race_id=r.id
   JOIN public.race_results rr ON rr.race_entry_id=e.id AND rr.is_official
   WHERE r.carnival_round_id=cr.id AND r.status='official'
   AND (rr.result_status IS NULL OR rr.result_status NOT IN ('finished','non_finisher','scratched')
   OR (rr.result_status<>'scratched' AND
   CASE p_participant_type WHEN 'jockey' THEN e.jockey_id ELSE e.trainer_id END IS NULL))) THEN
   RAISE EXCEPTION 'Round has unresolved participant identities or official result statuses';
 END IF;
 IF p_participant_type='jockey' AND EXISTS(
   SELECT 1 FROM public.races r JOIN public.race_entries e ON e.race_id=r.id
   JOIN public.race_results rr ON rr.race_entry_id=e.id AND rr.is_official
   WHERE r.carnival_round_id=cr.id AND r.status='official' AND e.jockey_id=p_participant_id
   AND rr.result_status IN ('finished','non_finisher')
   GROUP BY r.id HAVING count(*)>1) THEN
   RAISE EXCEPTION 'Jockey assigned to multiple actual runners in one race';
 END IF;

 IF EXISTS(SELECT 1 FROM public.carnival_rounds r JOIN public.races ra ON ra.carnival_round_id=r.id
   JOIN public.race_entries e ON e.race_id=ra.id
   WHERE r.carnival_id=cv.id AND r.round_number<cr.round_number AND
   CASE p_participant_type WHEN 'jockey' THEN e.jockey_id ELSE e.trainer_id END=p_participant_id
   AND NOT EXISTS(SELECT 1 FROM public.participant_price_history h WHERE h.participant_price_id=pp.id AND h.carnival_round_id=r.id))
 OR EXISTS(SELECT 1 FROM public.participant_price_history h JOIN public.carnival_rounds r ON r.id=h.carnival_round_id
   WHERE h.participant_price_id=pp.id AND r.round_number>=cr.round_number) THEN
   RAISE EXCEPTION 'Participant rounds must be priced in chronological round order';
 END IF;
 IF EXISTS(SELECT 1 FROM public.participant_performance_history h WHERE h.participant_price_id=pp.id
   AND (h.source_type='race' OR h.carnival_round_id=cr.id)) THEN
   RAISE EXCEPTION 'Unexpected existing participant performance history';
 END IF;
 cutoff:=(pp.opening_inputs->>'history_cutoff')::timestamptz;
 IF cutoff IS NULL OR NOT isfinite(cutoff) THEN RAISE EXCEPTION 'Missing verified opening history'; END IF;
 SELECT max(h.performance_at) INTO prev_time FROM public.participant_performance_history h WHERE h.participant_price_id=pp.id;
 SELECT coalesce(array_agg(s.fantasy_points ORDER BY s.performance_at DESC,s.id),ARRAY[]::integer[])
 INTO scores FROM (SELECT h.id,h.fantasy_points,h.performance_at FROM public.participant_performance_history h
   WHERE h.participant_price_id=pp.id ORDER BY h.performance_at DESC,h.id LIMIT 2) s;

 FOR race_row IN
   SELECT r.id AS race_id,r.grade,r.scheduled_start,rr.id AS result_id,rr.result_status,rr.finishing_position
   FROM public.races r JOIN public.race_entries e ON e.race_id=r.id
   JOIN public.race_results rr ON rr.race_entry_id=e.id AND rr.is_official
   WHERE r.carnival_round_id=cr.id AND r.status='official' AND
     CASE p_participant_type WHEN 'jockey' THEN e.jockey_id ELSE e.trainer_id END=p_participant_id
   ORDER BY r.scheduled_start,r.id,rr.id FOR SHARE OF r,e,rr
 LOOP
   IF race_row.scheduled_start IS NULL OR NOT isfinite(race_row.scheduled_start)
   OR race_row.scheduled_start<cutoff OR race_row.scheduled_start>now()
   OR (prev_time IS NOT NULL AND race_row.scheduled_start<=prev_time) THEN
     RAISE EXCEPTION 'Race precedes opening cutoff or previous priced round, or is in future';
   END IF;
   IF race_row.grade IS NULL OR race_row.grade NOT IN ('G1','G2','G3','L','Listed')
   OR race_row.result_status IS NULL OR race_row.result_status NOT IN ('finished','non_finisher','scratched')
   OR (race_row.result_status<>'finished' AND race_row.finishing_position IS NOT NULL) THEN
     RAISE EXCEPTION 'Unsupported race grade or official result';
   END IF;
   entry_points:=public.calculate_versioned_participant_points(cv.rule_version_id,p_participant_type,
     race_row.grade,race_row.finishing_position,race_row.result_status);
   results:=results||jsonb_build_array(jsonb_build_object('race_id',race_row.race_id,'race_result_id',race_row.result_id,
     'grade',race_row.grade,'result_status',race_row.result_status,'finishing_position',race_row.finishing_position,
     'fantasy_points',entry_points));
   IF race_row.result_status<>'scratched' THEN
     points:=points+entry_points;
     starts:=starts+1;
     last_start:=race_row.scheduled_start;
   END IF;
 END LOOP;
 move:=public.calculate_versioned_jockey_trainer_price_movement(cv.rule_version_id,p_participant_type,
   pp.current_price,scores,starts>0,CASE WHEN starts>0 THEN points ELSE NULL END);
 IF starts>0 THEN
   INSERT INTO public.participant_performance_history(participant_price_id,carnival_id,carnival_round_id,
     source_key,source_type,performance_at,fantasy_points,inputs)
   VALUES(pp.id,cv.id,cr.id,'round:'||cr.id::text,'round',last_start,points,
     jsonb_build_object('rule_version_id',cv.rule_version_id,'official_results',results,'starts',starts));
 END IF;
 INSERT INTO public.participant_price_history(participant_price_id,carnival_id,carnival_round_id,rule_version_id,
   price_before,price_after,break_even,calculation_inputs)
 VALUES(pp.id,cv.id,cr.id,cv.rule_version_id,pp.current_price,(move->>'price_after')::integer,
   (move->>'break_even')::numeric,move||jsonb_build_object('official_results',results,'starts',starts,'prior_recent_scores',scores))
 RETURNING id INTO history_id;
 UPDATE public.carnival_participant_prices
 SET current_price=(move->>'price_after')::integer,break_even=(move->>'next_break_even')::numeric,
   projected_price_change=NULL,updated_at=now() WHERE id=pp.id;
 RETURN jsonb_build_object('applied',true,'history_id',history_id,'starts',starts)||move;
END $fn$;

REVOKE ALL ON FUNCTION public.apply_versioned_jockey_trainer_round_price_movement(uuid,text,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.apply_versioned_jockey_trainer_round_price_movement(uuid,text,uuid) TO service_role;
DO $tests$
DECLARE sig text:='public.apply_versioned_jockey_trainer_round_price_movement(uuid,text,uuid)';
BEGIN
 IF has_function_privilege('anon',sig,'EXECUTE') OR has_function_privilege('authenticated',sig,'EXECUTE')
 OR NOT has_function_privilege('service_role',sig,'EXECUTE') THEN RAISE EXCEPTION '018 incorrect grants'; END IF;
 IF has_table_privilege('service_role','public.carnival_participant_prices','UPDATE')
 OR has_table_privilege('service_role','public.participant_price_history','INSERT')
 OR has_table_privilege('service_role','public.participant_performance_history','INSERT') THEN
   RAISE EXCEPTION '018 direct ledger writes must remain blocked';
 END IF;
 RAISE NOTICE '018: jockey/trainer round pricing and permissions installed';
END $tests$;
COMMIT;
