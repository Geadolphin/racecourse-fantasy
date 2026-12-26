-- 033 | Freeze prices and lock a Classic competition round atomically.
-- Complete valid drafts are automatically submitted; no roster autofill.
-- Incomplete/invalid teams remain non-scoring drafts with an explicit receipt.
-- Shared carnival status is deliberately left to the cross-mode coordinator.
BEGIN;
CREATE TABLE public.classic_round_lockout_runs (
 round_id uuid PRIMARY KEY REFERENCES public.rounds(id) ON DELETE RESTRICT,
 carnival_round_id uuid NOT NULL REFERENCES public.carnival_rounds(id) ON DELETE RESTRICT,
 rule_version_id uuid NOT NULL REFERENCES public.rule_versions(id) ON DELETE RESTRICT,
 lockout_at timestamptz NOT NULL,
 completed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 locked_count integer NOT NULL CHECK(locked_count>=0),
 auto_submitted_count integer NOT NULL CHECK(auto_submitted_count BETWEEN 0 AND locked_count),
 excluded_count integer NOT NULL CHECK(excluded_count>=0)
);
CREATE TABLE public.classic_round_lockout_teams (
 team_id uuid PRIMARY KEY REFERENCES public.teams(id) ON DELETE RESTRICT,
 round_id uuid NOT NULL REFERENCES public.classic_round_lockout_runs(round_id) ON DELETE RESTRICT,
 user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
 outcome text NOT NULL CHECK(outcome IN ('locked','excluded')),
 reason text,
 auto_submitted boolean NOT NULL DEFAULT false,
 captain_entry_id uuid REFERENCES public.race_entries(id) ON DELETE RESTRICT,
 vice_captain_entry_id uuid REFERENCES public.race_entries(id) ON DELETE RESTRICT,
 auto_captain boolean NOT NULL DEFAULT false,
 auto_vice_captain boolean NOT NULL DEFAULT false,
 CHECK((outcome='locked' AND reason IS NULL AND captain_entry_id IS NOT NULL AND vice_captain_entry_id IS NOT NULL
    AND captain_entry_id<>vice_captain_entry_id)
 OR (outcome='excluded' AND reason IS NOT NULL AND NOT auto_submitted AND NOT auto_captain AND NOT auto_vice_captain))
);
CREATE INDEX classic_round_lockout_teams_round_idx ON public.classic_round_lockout_teams(round_id,outcome);
ALTER TABLE public.classic_round_lockout_runs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.classic_round_lockout_teams ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.classic_round_lockout_runs,public.classic_round_lockout_teams FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT ON public.classic_round_lockout_runs,public.classic_round_lockout_teams TO service_role;

CREATE FUNCTION public.lock_versioned_classic_round(p_round_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $fn$
DECLARE
 cv public.carnivals%ROWTYPE; cr public.carnival_rounds%ROWTYPE; rd public.rounds%ROWTYPE;
 snap public.carnival_round_price_snapshots%ROWTYPE; receipt public.classic_round_lockout_runs%ROWTYPE;
 t public.teams%ROWTYPE; v_carnival uuid; v_shared uuid; v_config jsonb;
 v_size integer; v_count integer; v_unique integer; v_cost bigint; v_cap integer;
 v_reason text; v_captain uuid; v_vice uuid; v_auto_c boolean; v_auto_v boolean;
 v_auto_submit boolean; v_locked integer:=0; v_submitted integer:=0; v_excluded integer:=0;
BEGIN
 SELECT s.carnival_id,r.carnival_round_id INTO STRICT v_carnival,v_shared
 FROM public.rounds r JOIN public.seasons s ON s.id=r.season_id WHERE r.id=p_round_id AND s.game_mode='classic';
 SELECT * INTO STRICT cv FROM public.carnivals WHERE id=v_carnival FOR UPDATE;
 SELECT * INTO STRICT cr FROM public.carnival_rounds WHERE id=v_shared AND carnival_id=v_carnival FOR UPDATE;
 SELECT * INTO STRICT rd FROM public.rounds WHERE id=p_round_id FOR UPDATE;
 IF cv.lifecycle_status<>'active' OR NOT EXISTS(SELECT 1 FROM public.rule_versions v
 WHERE v.id=cv.rule_version_id AND v.status='published' AND v.code<>'2026-legacy') THEN
   RAISE EXCEPTION 'Only active new-version Classic rounds may be locked';
 END IF;
 SELECT * INTO receipt FROM public.classic_round_lockout_runs WHERE round_id=p_round_id;
 IF FOUND THEN
   IF receipt.rule_version_id<>cv.rule_version_id OR receipt.lockout_at IS DISTINCT FROM cr.lockout_at
   OR rd.status NOT IN ('locked','completed') THEN RAISE EXCEPTION 'Recorded lockout differs from current round; review required'; END IF;
   RETURN to_jsonb(receipt)||jsonb_build_object('changed',false);
 END IF;
 IF cr.status NOT IN ('open','locked') OR rd.status NOT IN ('open','locked')
 OR cr.lockout_at IS NULL OR NOT isfinite(cr.lockout_at) OR clock_timestamp()<cr.lockout_at THEN
   RAISE EXCEPTION 'Round is not ready for shared lockout';
 END IF;
 IF rd.lockout_at IS DISTINCT FROM cr.lockout_at OR EXISTS(SELECT 1 FROM public.races r
 WHERE r.carnival_round_id=cr.id AND r.scheduled_start<cr.lockout_at) THEN
   RAISE EXCEPTION 'Competition and shared lockout must match and precede all race starts';
 END IF;
 -- If another path has locked/scored teams without a receipt, do not invent
 -- a retrospective lockout or overwrite historic captain choices.
 IF EXISTS(SELECT 1 FROM public.teams q WHERE q.round_id=rd.id
 AND (q.status NOT IN ('draft','submitted') OR q.locked_at IS NOT NULL)) THEN
   RAISE EXCEPTION 'Teams were already locked by another path; manual review required';
 END IF;
 PERFORM public.freeze_versioned_carnival_round_price_snapshot(cr.id);
 SELECT * INTO STRICT snap FROM public.carnival_round_price_snapshots WHERE carnival_round_id=cr.id;
 IF snap.frozen_at IS NULL OR snap.rule_version_id<>cv.rule_version_id OR snap.lockout_at IS DISTINCT FROM cr.lockout_at THEN
   RAISE EXCEPTION 'Matching frozen round prices required';
 END IF;
 SELECT settings INTO STRICT v_config FROM public.versioned_competition_settings WHERE rule_version_id=cv.rule_version_id AND game_mode='classic';
 v_size:=(v_config->>'team_size')::integer;
 IF v_size IS NULL OR v_size<=0 OR jsonb_typeof(v_config->'race_limits') IS DISTINCT FROM 'array' THEN
   RAISE EXCEPTION 'Missing Classic roster settings';
 END IF;
 -- Holds the fixture steady during validation. The exclusive carnival lock
 -- also waits for all transactional saves which began before lockout.
 PERFORM 1 FROM public.races WHERE carnival_round_id=cr.id ORDER BY id FOR SHARE;
 PERFORM 1 FROM public.race_entries e JOIN public.races r ON r.id=e.race_id
 WHERE r.carnival_round_id=cr.id ORDER BY e.id FOR SHARE OF e;
 PERFORM 1 FROM public.racecourses rc WHERE EXISTS(SELECT 1 FROM public.races r
 WHERE r.carnival_round_id=cr.id AND r.racecourse_id=rc.id) ORDER BY id FOR SHARE;
 INSERT INTO public.classic_round_lockout_runs(round_id,carnival_round_id,rule_version_id,lockout_at,locked_count,auto_submitted_count,excluded_count)
 VALUES(rd.id,cr.id,cv.rule_version_id,cr.lockout_at,0,0,0);
 FOR t IN SELECT * FROM public.teams q WHERE q.round_id=rd.id ORDER BY q.id FOR UPDATE
 LOOP
   v_reason:=NULL; v_auto_c:=false; v_auto_v:=false; v_auto_submit:=false;
   v_captain:=NULL;v_vice:=NULL;
   SELECT count(*),count(DISTINCT e.horse_id),coalesce(sum(ts.selected_price),0)
   INTO v_count,v_unique,v_cost
   FROM public.team_selections ts LEFT JOIN public.race_entries e ON e.id=ts.race_entry_id WHERE ts.team_id=t.id;
   IF v_count<>v_size OR v_unique<>v_size THEN v_reason:='Incomplete roster or duplicate horse';
   ELSIF coalesce(t.auto_filled,false) OR coalesce(t.autofilled_horse_count,0)<>0 THEN v_reason:='Autofilled teams are not eligible';
   ELSIF t.updated_at>cr.lockout_at OR (t.submitted_at IS NOT NULL AND t.submitted_at>cr.lockout_at) THEN v_reason:='Team changed after scheduled lockout';
   ELSIF EXISTS(
      SELECT 1 FROM public.team_selections ts
      LEFT JOIN public.race_entries e ON e.id=ts.race_entry_id
      LEFT JOIN public.races r ON r.id=e.race_id
      LEFT JOIN public.racecourses rc ON rc.id=r.racecourse_id
      LEFT JOIN public.carnival_participant_prices p ON p.horse_id=e.horse_id AND p.carnival_id=cv.id
      LEFT JOIN public.carnival_round_participant_price_snapshots x ON x.participant_price_id=p.id AND x.carnival_round_id=cr.id
      WHERE ts.team_id=t.id AND (ts.selection_rule_version_id IS DISTINCT FROM cv.rule_version_id
        OR r.carnival_round_id IS DISTINCT FROM cr.id OR e.horse_id IS NULL
        OR coalesce(e.is_emergency,true) OR coalesce(r.grade,'') NOT IN ('G1','G2','G3','L')
        OR rc.country IS DISTINCT FROM 'Australia' OR coalesce(rc.state,'') NOT IN ('VIC','NSW')
        OR x.participant_price_id IS NULL OR ts.selected_price IS DISTINCT FROM x.underlying_price
        OR ts.updated_at>cr.lockout_at)
   ) THEN v_reason:='Ineligible, stale-price or late selection';
   ELSIF EXISTS(
      SELECT 1 FROM (
       SELECT e.race_id,count(*) n,(SELECT count(*) FROM public.race_entries f WHERE f.race_id=e.race_id AND NOT f.is_emergency) field_size
       FROM public.team_selections ts JOIN public.race_entries e ON e.id=ts.race_entry_id
       WHERE ts.team_id=t.id GROUP BY e.race_id
      ) q LEFT JOIN LATERAL (
        SELECT (x->>'limit')::integer lim FROM jsonb_array_elements(v_config->'race_limits') x
        WHERE x->>'max_field' IS NULL OR (x->>'max_field')::integer>=q.field_size
        ORDER BY (x->>'max_field')::integer NULLS LAST LIMIT 1
      ) l ON true WHERE l.lim IS NULL OR l.lim<=0 OR q.n>l.lim
   ) THEN v_reason:='Race selection limit exceeded';
   ELSE
      -- Errors from the authoritative carry-forward engine abort the whole
      -- transaction rather than excluding otherwise valid players.
      v_cap:=public.get_versioned_classic_salary_cap_for_round(rd.id,t.user_id);
      IF t.salary_cap IS DISTINCT FROM v_cap OR t.salary_used IS DISTINCT FROM v_cost OR v_cost>v_cap THEN
        v_reason:='Invalid salary cap or total cost';
      END IF;
   END IF;
   IF v_reason IS NOT NULL THEN
     UPDATE public.teams SET status='draft',submitted_at=NULL,locked_at=cr.lockout_at,updated_at=clock_timestamp() WHERE id=t.id;
     INSERT INTO public.classic_round_lockout_teams(team_id,round_id,user_id,outcome,reason)
     VALUES(t.id,rd.id,t.user_id,'excluded',v_reason);
     v_excluded:=v_excluded+1;
     CONTINUE;
   END IF;
   SELECT race_entry_id INTO v_captain FROM public.team_selections WHERE team_id=t.id AND is_captain;
   SELECT race_entry_id INTO v_vice FROM public.team_selections WHERE team_id=t.id AND is_vice_captain;
   -- Automatic roles use only pre-lockout projection receipts, never post-
   -- lockout odds/results. No projection: highest frozen salary then UUID.
   IF v_captain IS NULL THEN
     SELECT ts.race_entry_id INTO STRICT v_captain
     FROM public.team_selections ts JOIN public.race_entries e ON e.id=ts.race_entry_id
     LEFT JOIN LATERAL (
       SELECT (p->>'projected_points')::numeric pts FROM (
         SELECT a.projection_result FROM public.race_projection_refreshes a
         WHERE a.race_id=e.race_id AND a.rule_version_id=cv.rule_version_id AND a.calculated_at<=cr.lockout_at
         ORDER BY a.calculated_at DESC,a.id DESC LIMIT 1
       ) q CROSS JOIN LATERAL jsonb_array_elements(q.projection_result->'runners') p
       WHERE p->>'race_entry_id'=e.id::text
     ) proj ON true WHERE ts.team_id=t.id AND ts.race_entry_id IS DISTINCT FROM v_vice
     ORDER BY proj.pts DESC NULLS LAST,ts.selected_price DESC,ts.race_entry_id LIMIT 1;
     v_auto_c:=true;
   END IF;
   IF v_vice IS NULL THEN
     SELECT ts.race_entry_id INTO STRICT v_vice
     FROM public.team_selections ts JOIN public.race_entries e ON e.id=ts.race_entry_id
     LEFT JOIN LATERAL (
       SELECT (p->>'projected_points')::numeric pts FROM (
         SELECT a.projection_result FROM public.race_projection_refreshes a
         WHERE a.race_id=e.race_id AND a.rule_version_id=cv.rule_version_id AND a.calculated_at<=cr.lockout_at
         ORDER BY a.calculated_at DESC,a.id DESC LIMIT 1
       ) q CROSS JOIN LATERAL jsonb_array_elements(q.projection_result->'runners') p
       WHERE p->>'race_entry_id'=e.id::text
     ) proj ON true WHERE ts.team_id=t.id AND ts.race_entry_id<>v_captain
     ORDER BY proj.pts DESC NULLS LAST,ts.selected_price DESC,ts.race_entry_id LIMIT 1;
     v_auto_v:=true;
   END IF;
   IF v_auto_c THEN UPDATE public.team_selections SET is_captain=true WHERE team_id=t.id AND race_entry_id=v_captain; END IF;
   IF v_auto_v THEN UPDATE public.team_selections SET is_vice_captain=true WHERE team_id=t.id AND race_entry_id=v_vice; END IF;
   v_auto_submit:=t.status='draft';
   UPDATE public.teams SET status='locked',locked_at=cr.lockout_at,
     submitted_at=coalesce(t.submitted_at,cr.lockout_at),updated_at=clock_timestamp() WHERE id=t.id;
   INSERT INTO public.classic_round_lockout_teams(team_id,round_id,user_id,outcome,auto_submitted,captain_entry_id,vice_captain_entry_id,auto_captain,auto_vice_captain)
   VALUES(t.id,rd.id,t.user_id,'locked',v_auto_submit,v_captain,v_vice,v_auto_c,v_auto_v);
   v_locked:=v_locked+1;
   IF v_auto_submit THEN v_submitted:=v_submitted+1; END IF;
 END LOOP;
 UPDATE public.rounds SET status='locked',status_updated_at=clock_timestamp(),updated_at=clock_timestamp() WHERE id=rd.id;
 UPDATE public.classic_round_lockout_runs SET locked_count=v_locked,auto_submitted_count=v_submitted,excluded_count=v_excluded,
 completed_at=clock_timestamp() WHERE round_id=rd.id RETURNING * INTO receipt;
 RETURN to_jsonb(receipt)||jsonb_build_object('changed',true);
END $fn$;
REVOKE ALL ON FUNCTION public.lock_versioned_classic_round(uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.lock_versioned_classic_round(uuid) TO service_role;
COMMIT;
