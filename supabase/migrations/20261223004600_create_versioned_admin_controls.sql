-- 046 | Authenticated administrator commands and audit trail.
-- No data backfill, rule publication, activation or scheduler installation at migration time.
BEGIN;
CREATE TABLE public.versioned_admin_actions (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 actor_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
 action text NOT NULL, target_id uuid,
 occurred_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX versioned_admin_actions_recent_idx ON public.versioned_admin_actions(occurred_at DESC);
ALTER TABLE public.versioned_admin_actions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.versioned_admin_actions FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT ON public.versioned_admin_actions TO service_role;

CREATE FUNCTION public.require_versioned_administrator()
RETURNS uuid LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE u uuid:=auth.uid();
BEGIN
 IF u IS NULL OR NOT EXISTS(SELECT 1 FROM public.profiles WHERE id=u AND is_admin IS TRUE) THEN
  RAISE EXCEPTION 'Administrator access required' USING ERRCODE='42501';
 END IF;
 RETURN u;
END $fn$;
REVOKE ALL ON FUNCTION public.require_versioned_administrator() FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION public.versioned_admin_command(p_action text,p_payload jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE u uuid:=public.require_versioned_administrator();
 v public.rule_versions%ROWTYPE; c public.carnivals%ROWTYPE; q public.carnival_rounds%ROWTYPE;
 m public.race_meetings%ROWTYPE; rc public.racecourses%ROWTYPE;
 a uuid; b uuid; n text; y integer; d date; e date; dt timestamptz; tz text;
 cfg record; j jsonb; result jsonb; ln integer; src text; res text;
BEGIN
 IF jsonb_typeof(p_payload) IS DISTINCT FROM 'object' THEN RAISE EXCEPTION 'Command payload must be an object'; END IF;
 CASE p_action
 WHEN 'publish_rules' THEN
  a:=(p_payload->>'rule_version_id')::uuid;
  SELECT * INTO STRICT v FROM public.rule_versions WHERE id=a FOR UPDATE;
  IF v.status<>'draft' OR v.code='2026-legacy' OR p_payload->>'confirm_code' IS DISTINCT FROM v.code
    OR p_payload->'confirmed' IS DISTINCT FROM 'true'::jsonb THEN
    RAISE EXCEPTION 'Explicit confirmation of a draft new rule version required';
  END IF;
  IF (SELECT count(*) FROM public.versioned_competition_settings WHERE rule_version_id=a)<>2
   OR (SELECT count(*) FROM public.versioned_pricing_parameters WHERE rule_version_id=a)<>3
   OR EXISTS(SELECT 1 FROM (VALUES('horse','G1'),('horse','G2'),('horse','G3'),('horse','L'),('horse','Other'),
     ('jockey','G1'),('jockey','G2'),('jockey','G3'),('jockey','L'),('trainer','G1'),('trainer','G2'),('trainer','G3'),('trainer','L')) x(kind,grade)
     WHERE NOT EXISTS(SELECT 1 FROM public.versioned_scoring_rules s WHERE s.rule_version_id=a AND s.participant_type=x.kind AND s.grade=x.grade AND s.finishing_position=1))
   OR NOT EXISTS(SELECT 1 FROM public.versioned_prize_money_tiers WHERE rule_version_id=a AND minimum_prize_money=0)
   OR (SELECT count(*) FROM public.versioned_finishing_bonuses WHERE rule_version_id=a)<>12
   OR NOT EXISTS(SELECT 1 FROM public.versioned_bonus_weights WHERE rule_version_id=a)
   OR NOT EXISTS(SELECT 1 FROM public.versioned_projection_form_rules WHERE rule_version_id=a) THEN
   RAISE EXCEPTION 'Rule version is incomplete';
  END IF;
  UPDATE public.rule_versions SET status='published' WHERE id=a;
  result:=jsonb_build_object('rule_version_id',a,'status','published');
 WHEN 'create_carnival' THEN
  SELECT * INTO STRICT v FROM public.rule_versions WHERE id=(p_payload->>'rule_version_id')::uuid FOR SHARE;
  n:=trim(p_payload->>'name'); y:=(p_payload->>'year')::integer; d:=(p_payload->>'starts_on')::date; e:=(p_payload->>'ends_on')::date;
  IF v.code='2026-legacy' OR n IS NULL OR length(n) NOT BETWEEN 1 AND 100 OR y IS NULL OR y<2027
   OR d IS NULL OR e IS NULL OR NOT isfinite(d) OR NOT isfinite(e) OR e<d OR extract(year FROM d)<>y
   OR (SELECT count(*) FROM public.versioned_competition_settings WHERE rule_version_id=v.id)<>2 THEN
   RAISE EXCEPTION 'Valid new carnival and both competition settings required';
  END IF;
  INSERT INTO public.carnivals(name,year,starts_on,ends_on,rule_version_id)
   VALUES(n,y,d,e,v.id) RETURNING id INTO a;
  FOR cfg IN SELECT game_mode,settings FROM public.versioned_competition_settings WHERE rule_version_id=v.id ORDER BY game_mode LOOP
   j:=cfg.settings;
   IF cfg.game_mode='classic' THEN
    INSERT INTO public.seasons(carnival_id,name,year,starts_on,ends_on,salary_cap,team_size,is_active,salary_cap_mode,game_mode)
    VALUES(a,n||' Classic',y,d,e,(j->>'starting_salary_cap')::int,(j->>'team_size')::int,false,'rolling','classic');
   ELSE
    INSERT INTO public.seasons(carnival_id,name,year,starts_on,ends_on,salary_cap,team_size,is_active,salary_cap_mode,game_mode,
      stable_horse_squad_size,stable_horse_starters,stable_jockey_count,stable_trainer_count,stable_trades_per_round,stable_max_banked_trades,stable_wildcards)
    VALUES(a,n||' Stable',y,d,e,(j->>'starting_salary_cap')::int,
      (j->>'horse_starters')::int+(j->>'horse_bench')::int+(j->>'jockey_starters')::int+(j->>'jockey_bench')::int+(j->>'trainer_starters')::int+(j->>'trainer_bench')::int,
      false,'rolling','stable',(j->>'horse_starters')::int+(j->>'horse_bench')::int,(j->>'horse_starters')::int,
      (j->>'jockey_starters')::int+(j->>'jockey_bench')::int,(j->>'trainer_starters')::int+(j->>'trainer_bench')::int,
      (j->>'free_trades')::int,(j->>'max_available_free_trades')::int,(j->>'reload_tokens')::int);
   END IF;
  END LOOP;
  result:=jsonb_build_object('carnival_id',a,'status','draft');
 WHEN 'create_round' THEN
  SELECT * INTO STRICT c FROM public.carnivals WHERE id=(p_payload->>'carnival_id')::uuid FOR UPDATE;
  SELECT * INTO STRICT v FROM public.rule_versions WHERE id=c.rule_version_id;
  ln:=(p_payload->>'round_number')::int; n:=nullif(trim(p_payload->>'name'),''); d:=(p_payload->>'round_date')::date; dt:=(p_payload->>'lockout_at')::timestamptz;
  IF c.lifecycle_status NOT IN ('draft','active') OR v.code='2026-legacy' OR ln IS NULL OR ln<1 OR d IS NULL OR d NOT BETWEEN c.starts_on AND c.ends_on
   OR dt IS NULL OR NOT isfinite(dt) OR dt<=clock_timestamp() OR (SELECT count(*) FROM public.seasons WHERE carnival_id=c.id)<>2
   OR EXISTS(SELECT 1 FROM public.carnival_rounds WHERE carnival_id=c.id AND (round_number>=ln OR round_date>=d OR lockout_at>=dt))
   THEN RAISE EXCEPTION 'New round must follow all existing rounds and have a future lockout within a valid carnival'; END IF;
  INSERT INTO public.carnival_rounds(carnival_id,round_number,name,round_date,lockout_at)
  VALUES(c.id,ln,n,d,dt) RETURNING id INTO a;
  INSERT INTO public.rounds(season_id,carnival_id,carnival_round_id,round_number,name,round_date,lockout_at,automation_enabled)
  SELECT id,c.id,a,ln,n,d,dt,false FROM public.seasons WHERE carnival_id=c.id;
  result:=jsonb_build_object('carnival_round_id',a,'status','draft');
 WHEN 'create_meeting' THEN
  SELECT * INTO STRICT q FROM public.carnival_rounds WHERE id=(p_payload->>'carnival_round_id')::uuid;
  SELECT * INTO STRICT c FROM public.carnivals WHERE id=q.carnival_id FOR UPDATE;
  SELECT * INTO STRICT q FROM public.carnival_rounds WHERE id=q.id FOR UPDATE;
  SELECT * INTO STRICT rc FROM public.racecourses WHERE id=(p_payload->>'racecourse_id')::uuid;
  d:=(p_payload->>'meeting_date')::date;
  tz:=CASE WHEN rc.country='Australia' THEN CASE rc.state WHEN 'VIC' THEN 'Australia/Melbourne' WHEN 'NSW' THEN 'Australia/Sydney'
   WHEN 'WA' THEN 'Australia/Perth' WHEN 'QLD' THEN 'Australia/Brisbane' WHEN 'SA' THEN 'Australia/Adelaide'
   WHEN 'TAS' THEN 'Australia/Hobart' WHEN 'ACT' THEN 'Australia/Canberra' WHEN 'NT' THEN 'Australia/Darwin' END
   WHEN rc.country='France' THEN 'Europe/Paris' WHEN rc.country='United Kingdom' THEN 'Europe/London' END;
  IF c.lifecycle_status NOT IN ('draft','active') OR q.status<>'draft' OR q.lockout_at<=clock_timestamp()
   OR tz IS NULL OR d IS NULL OR d NOT BETWEEN c.starts_on AND c.ends_on OR NOT rc.is_active
   OR NOT EXISTS(SELECT 1 FROM public.rule_versions WHERE id=c.rule_version_id AND code<>'2026-legacy') THEN RAISE EXCEPTION 'Valid upcoming draft round, racecourse and meeting date required'; END IF;
  src:=nullif(trim(p_payload->>'form_url'),''); res:=nullif(trim(p_payload->>'results_url'),'');
  IF (src IS NOT NULL AND src !~ '^https://www[.]racingaustralia[.]horse/FreeFields/Form[.]aspx[?]Key=[^[:space:]#]+$')
   OR (res IS NOT NULL AND res !~ '^https://www[.]racingaustralia[.]horse/FreeFields/Results[.]aspx[?]Key=[^[:space:]#]+$')
   THEN RAISE EXCEPTION 'Only approved HTTPS Racing Australia source paths accepted'; END IF;
  INSERT INTO public.race_meetings(carnival_round_id,racecourse_id,meeting_date,timezone,form_url,results_url)
   VALUES(q.id,rc.id,d,tz,src,res) RETURNING id INTO a;
  result:=jsonb_build_object('meeting_id',a,'timezone',tz);
 WHEN 'create_race' THEN
  SELECT * INTO STRICT m FROM public.race_meetings WHERE id=(p_payload->>'meeting_id')::uuid;
  SELECT * INTO STRICT q FROM public.carnival_rounds WHERE id=m.carnival_round_id;
  SELECT * INTO STRICT c FROM public.carnivals WHERE id=q.carnival_id FOR UPDATE;
  SELECT * INTO STRICT q FROM public.carnival_rounds WHERE id=q.id FOR UPDATE;
  SELECT * INTO STRICT m FROM public.race_meetings WHERE id=m.id FOR SHARE;
  SELECT r.id INTO STRICT b FROM public.rounds r JOIN public.seasons s ON s.id=r.season_id
   WHERE r.carnival_round_id=q.id AND s.game_mode='classic';
  dt:=(p_payload->>'scheduled_start')::timestamptz; ln:=(p_payload->>'race_number')::int; n:=trim(p_payload->>'race_name');
  IF c.lifecycle_status NOT IN ('draft','active') OR q.status<>'draft' OR q.lockout_at<=clock_timestamp()
   OR dt IS NULL OR NOT isfinite(dt) OR dt<q.lockout_at OR (dt AT TIME ZONE m.timezone)::date<>m.meeting_date
   OR n IS NULL OR length(n) NOT BETWEEN 1 AND 200 OR ln IS NULL OR ln<1 OR coalesce(p_payload->>'grade','') NOT IN ('L','G3','G2','G1')
   OR NOT EXISTS(SELECT 1 FROM public.rule_versions WHERE id=c.rule_version_id AND code<>'2026-legacy') THEN RAISE EXCEPTION 'Valid upcoming race in draft meeting required'; END IF;
  INSERT INTO public.races(round_id,carnival_round_id,meeting_id,racecourse_id,race_number,race_name,grade,distance_metres,scheduled_start)
   VALUES(b,q.id,m.id,m.racecourse_id,ln,n,p_payload->>'grade',(p_payload->>'distance_metres')::int,dt) RETURNING id INTO a;
  result:=jsonb_build_object('race_id',a,'status','scheduled');
 WHEN 'activate_carnival' THEN
  a:=(p_payload->>'carnival_id')::uuid;
  SELECT * INTO STRICT c FROM public.carnivals WHERE id=a FOR UPDATE;
  IF c.lifecycle_status<>'draft' OR NOT EXISTS(SELECT 1 FROM public.rule_versions WHERE id=c.rule_version_id AND status='published' AND code<>'2026-legacy')
   OR (SELECT count(*) FROM public.seasons WHERE carnival_id=a)<>2
   OR NOT EXISTS(SELECT 1 FROM public.carnival_rounds WHERE carnival_id=a AND status='draft' AND lockout_at>clock_timestamp())
   OR p_payload->'confirmed' IS DISTINCT FROM 'true'::jsonb THEN RAISE EXCEPTION 'Explicit confirmation, published rules and an upcoming round required'; END IF;
  UPDATE public.carnivals SET lifecycle_status='active',updated_at=clock_timestamp() WHERE id=a;
  result:=jsonb_build_object('carnival_id',a,'status','active');
 WHEN 'advance_round' THEN
  a:=(p_payload->>'carnival_round_id')::uuid; result:=public.advance_versioned_carnival_round(a,p_payload->>'action');
 WHEN 'set_round_automation' THEN
  a:=(p_payload->>'carnival_round_id')::uuid; result:=public.set_versioned_round_automation(a,(p_payload->>'enabled')::boolean);
 WHEN 'refresh_projections' THEN
  a:=(p_payload->>'race_id')::uuid; result:=public.refresh_versioned_race_projections(a,p_payload->>'reason');
 WHEN 'manual_race_feed' THEN
  a:=(p_payload->>'race_id')::uuid; result:=public.apply_versioned_race_feed(a,p_payload->>'feed_kind',p_payload->'feed','admin_manual');
 WHEN 'correct_placings' THEN
  a:=(p_payload->>'race_id')::uuid; result:=public.correct_versioned_race_placings(a,p_payload->'entries',p_payload->>'reason');
 WHEN 'create_cup' THEN
  a:=(p_payload->>'season_id')::uuid; result:=public.create_versioned_knockout_cup(a,(p_payload->>'qualifying_round_id')::uuid,p_payload->>'name');
 WHEN 'retry_job' THEN
  a:=(p_payload->>'job_id')::uuid; result:=public.retry_versioned_automation_job(a);
 WHEN 'register_horse' THEN
  a:=(p_payload->>'carnival_id')::uuid; result:=public.register_versioned_carnival_horse_price(a,(p_payload->>'horse_id')::uuid,
    (p_payload->>'history_cutoff')::timestamptz,(p_payload->>'verified_career_starts')::int,(p_payload->>'career_prize_money')::numeric,
    p_payload->>'prize_money_source',(p_payload->>'prize_money_as_of')::timestamptz,(p_payload->>'prior_carnival_id')::uuid,
    (p_payload->>'verified_no_prior_carnival')::boolean,p_payload->'verified_recent_runs');
 WHEN 'register_jockey_trainer' THEN
  a:=(p_payload->>'carnival_id')::uuid; result:=public.register_versioned_carnival_jockey_trainer_price(a,p_payload->>'participant_type',(p_payload->>'participant_id')::uuid,
    (p_payload->>'history_cutoff')::timestamptz,(p_payload->>'prior_carnival_id')::uuid,(p_payload->>'verified_no_prior_carnival')::boolean,
    p_payload->'verified_round_scores',p_payload->>'history_source',(p_payload->>'history_verified_at')::timestamptz);
 WHEN 'record_projection_inputs' THEN
  a:=(p_payload->>'race_entry_id')::uuid; result:=public.record_versioned_projection_inputs(a,(p_payload->>'observed_at')::timestamptz,
    p_payload->>'source',(p_payload->>'handicap_rating')::numeric,(p_payload->>'verified_career_starts')::int,p_payload->'runs');
 ELSE RAISE EXCEPTION 'Unknown administrator command';
 END CASE;
 INSERT INTO public.versioned_admin_actions(actor_id,action,target_id) VALUES(u,p_action,a);
 RETURN result;
END $fn$;
REVOKE ALL ON FUNCTION public.versioned_admin_command(text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.versioned_admin_command(text,jsonb) TO authenticated;

CREATE FUNCTION public.get_versioned_admin_monitor(p_carnival_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $fn$
BEGIN
 PERFORM public.require_versioned_administrator();
 RETURN jsonb_build_object(
 'carnival', (SELECT to_jsonb(c) FROM public.carnivals c WHERE id=p_carnival_id),
 'rounds', (SELECT coalesce(jsonb_agg(to_jsonb(q) ORDER BY q.round_number),'[]') FROM public.carnival_rounds q WHERE carnival_id=p_carnival_id),
 'jobs', (SELECT coalesce(jsonb_agg(to_jsonb(j) ORDER BY j.due_at DESC),'[]') FROM
   (SELECT j.id,j.carnival_round_id,j.race_id,j.job_kind,j.status,j.attempts,j.max_attempts,j.due_at,j.available_at,j.updated_at
    FROM public.versioned_automation_jobs j JOIN public.carnival_rounds q ON q.id=j.carnival_round_id
    WHERE q.carnival_id=p_carnival_id ORDER BY j.due_at DESC LIMIT 200) j));
END $fn$;
REVOKE ALL ON FUNCTION public.get_versioned_admin_monitor(uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.get_versioned_admin_monitor(uuid) TO authenticated;
COMMIT;
