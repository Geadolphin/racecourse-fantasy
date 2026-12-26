-- 021 | Unscaled shared round salary snapshots (2027 master plan).
-- Prepare/refresh before lockout, then freeze the prepared snapshot at lockout.
-- Both modes use these same underlying values; no minimum-average scaling.
-- Existing legacy race_entries.price_at_entry and team selections are not changed.
BEGIN;
CREATE TABLE public.carnival_round_price_snapshots (
 carnival_round_id uuid PRIMARY KEY,
 carnival_id uuid NOT NULL,
 rule_version_id uuid NOT NULL REFERENCES public.rule_versions(id) ON DELETE RESTRICT,
 lockout_at timestamptz NOT NULL,
 prepared_at timestamptz NOT NULL,
 frozen_at timestamptz,
 participant_count integer NOT NULL CHECK(participant_count>0),
 UNIQUE(carnival_round_id,carnival_id),
 FOREIGN KEY(carnival_round_id,carnival_id) REFERENCES public.carnival_rounds(id,carnival_id) ON DELETE RESTRICT,
 CHECK(prepared_at<lockout_at),
 CHECK(frozen_at IS NULL OR frozen_at>=lockout_at)
);
CREATE TABLE public.carnival_round_participant_price_snapshots (
 carnival_round_id uuid NOT NULL,
 carnival_id uuid NOT NULL,
 participant_price_id uuid NOT NULL,
 underlying_price integer NOT NULL CHECK(underlying_price>0),
 break_even numeric NOT NULL,
 PRIMARY KEY(carnival_round_id,participant_price_id),
 FOREIGN KEY(carnival_round_id,carnival_id) REFERENCES public.carnival_round_price_snapshots(carnival_round_id,carnival_id) ON DELETE RESTRICT,
 FOREIGN KEY(participant_price_id,carnival_id) REFERENCES public.carnival_participant_prices(id,carnival_id) ON DELETE RESTRICT
);
ALTER TABLE public.carnival_round_price_snapshots ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.carnival_round_participant_price_snapshots ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.carnival_round_price_snapshots,public.carnival_round_participant_price_snapshots FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT ON TABLE public.carnival_round_price_snapshots,public.carnival_round_participant_price_snapshots TO service_role;

CREATE FUNCTION public.prepare_versioned_carnival_round_price_snapshot(p_carnival_round_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $fn$
DECLARE
 cr public.carnival_rounds%ROWTYPE;
 cv public.carnivals%ROWTYPE;
 snap public.carnival_round_price_snapshots%ROWTYPE;
 n integer;
 captured_at timestamptz;
BEGIN
 SELECT * INTO STRICT cr FROM public.carnival_rounds r WHERE r.id=p_carnival_round_id;
 -- Exclusive carnival lock serializes registration, pricing, and replay
 -- while the full roster of underlying prices is captured.
 SELECT * INTO STRICT cv FROM public.carnivals c WHERE c.id=cr.carnival_id FOR UPDATE;
 SELECT * INTO STRICT cr FROM public.carnival_rounds r WHERE r.id=p_carnival_round_id FOR UPDATE;
 IF cr.carnival_id<>cv.id OR cv.lifecycle_status<>'active' OR cr.status NOT IN ('draft','open')
 OR cr.lockout_at IS NULL OR NOT isfinite(cr.lockout_at) OR clock_timestamp()>=cr.lockout_at THEN
   RAISE EXCEPTION 'Only an active carnival draft/open round before lockout may prepare prices';
 END IF;
 IF NOT EXISTS(SELECT 1 FROM public.rule_versions v WHERE v.id=cv.rule_version_id AND v.status='published') THEN
   RAISE EXCEPTION 'Published rule version required';
 END IF;
 IF EXISTS(SELECT 1 FROM public.carnival_rounds r WHERE r.carnival_id=cv.id AND r.round_number<cr.round_number
   AND (r.status<>'completed' OR NOT EXISTS(SELECT 1 FROM public.carnival_round_pricing_runs x WHERE x.carnival_round_id=r.id)))
 OR EXISTS(SELECT 1 FROM public.carnival_round_pricing_runs x JOIN public.carnival_rounds r ON r.id=x.carnival_round_id
   WHERE x.carnival_id=cv.id AND r.round_number>=cr.round_number) THEN
   RAISE EXCEPTION 'Prior rounds must be priced and this or later rounds must not yet be priced';
 END IF;
 SELECT * INTO snap FROM public.carnival_round_price_snapshots s WHERE s.carnival_round_id=cr.id;
 IF FOUND AND snap.frozen_at IS NOT NULL THEN RAISE EXCEPTION 'Frozen round price snapshot cannot be changed'; END IF;
 -- Assigned entrants must all have registered prices (including known bench
 -- options), and all registered participants are included for stable ownership.
 IF EXISTS(SELECT 1 FROM public.races r JOIN public.race_entries e ON e.race_id=r.id
   CROSS JOIN LATERAL (VALUES ('horse',e.horse_id),('jockey',e.jockey_id),('trainer',e.trainer_id)) x(kind,id)
   WHERE r.carnival_round_id=cr.id AND x.id IS NOT NULL
   AND NOT EXISTS(SELECT 1 FROM public.carnival_participant_prices p WHERE p.carnival_id=cv.id
       AND p.participant_type=x.kind AND coalesce(p.horse_id,p.jockey_id,p.trainer_id)=x.id)) THEN
   RAISE EXCEPTION 'Unregistered round entrant';
 END IF;
 IF EXISTS(SELECT 1 FROM public.carnival_participant_prices p WHERE p.carnival_id=cv.id AND
  (p.break_even IS NULL OR p.opening_inputs->>'rule_version_id' IS DISTINCT FROM cv.rule_version_id::text)) THEN
   RAISE EXCEPTION 'Registered prices are incomplete or use mismatched rules';
 END IF;
 SELECT count(*) INTO n FROM public.carnival_participant_prices p WHERE p.carnival_id=cv.id;
 IF n=0 THEN RAISE EXCEPTION 'No registered participant prices'; END IF;
 captured_at:=clock_timestamp();
 IF captured_at>=cr.lockout_at THEN RAISE EXCEPTION 'Lockout reached before price capture'; END IF;
 INSERT INTO public.carnival_round_price_snapshots(carnival_round_id,carnival_id,rule_version_id,lockout_at,prepared_at,participant_count)
 VALUES(cr.id,cv.id,cv.rule_version_id,cr.lockout_at,captured_at,n)
 ON CONFLICT(carnival_round_id) DO UPDATE SET rule_version_id=excluded.rule_version_id,
   lockout_at=excluded.lockout_at,prepared_at=excluded.prepared_at,participant_count=excluded.participant_count;
 DELETE FROM public.carnival_round_participant_price_snapshots s WHERE s.carnival_round_id=cr.id;
 INSERT INTO public.carnival_round_participant_price_snapshots(carnival_round_id,carnival_id,participant_price_id,underlying_price,break_even)
 SELECT cr.id,cv.id,p.id,p.current_price,p.break_even FROM public.carnival_participant_prices p WHERE p.carnival_id=cv.id;
 IF clock_timestamp()>=cr.lockout_at THEN RAISE EXCEPTION 'Lockout reached during price capture'; END IF;
 RETURN jsonb_build_object('prepared',true,'round_id',cr.id,'participant_count',n,'prepared_at',captured_at,'lockout_at',cr.lockout_at);
END $fn$;

CREATE FUNCTION public.freeze_versioned_carnival_round_price_snapshot(p_carnival_round_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $fn$
DECLARE
 cr public.carnival_rounds%ROWTYPE;
 cv public.carnivals%ROWTYPE;
 snap public.carnival_round_price_snapshots%ROWTYPE;
BEGIN
 SELECT * INTO STRICT cr FROM public.carnival_rounds r WHERE r.id=p_carnival_round_id;
 SELECT * INTO STRICT cv FROM public.carnivals c WHERE c.id=cr.carnival_id FOR UPDATE;
 SELECT * INTO STRICT cr FROM public.carnival_rounds r WHERE r.id=p_carnival_round_id FOR UPDATE;
 IF cr.carnival_id<>cv.id OR cv.lifecycle_status<>'active' THEN RAISE EXCEPTION 'Active carnival required'; END IF;
 SELECT * INTO snap FROM public.carnival_round_price_snapshots s WHERE s.carnival_round_id=cr.id FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'No prepared price snapshot; late capture is not permitted'; END IF;
 IF snap.frozen_at IS NOT NULL THEN
   RETURN jsonb_build_object('frozen',true,'changed',false,'round_id',cr.id,'participant_count',snap.participant_count,'frozen_at',snap.frozen_at);
 END IF;
 IF cr.status NOT IN ('open','locked') OR cr.lockout_at IS NULL OR snap.lockout_at IS DISTINCT FROM cr.lockout_at
 OR clock_timestamp()<cr.lockout_at OR snap.rule_version_id<>cv.rule_version_id THEN
   RAISE EXCEPTION 'Freeze requires a matching prepared snapshot and reached round lockout';
 END IF;
 IF EXISTS(SELECT 1 FROM public.carnival_round_pricing_runs x JOIN public.carnival_rounds r ON r.id=x.carnival_round_id
   WHERE x.carnival_id=cv.id AND r.round_number>=cr.round_number) THEN
   RAISE EXCEPTION 'Cannot freeze a snapshot after round pricing';
 END IF;
 -- Refuse stale snapshots; do not retrospectively infer lockout values from
 -- prices that may have changed after the scheduled lockout.
 IF snap.participant_count<>(SELECT count(*) FROM public.carnival_participant_prices p WHERE p.carnival_id=cv.id)
 OR snap.participant_count<>(SELECT count(*) FROM public.carnival_round_participant_price_snapshots s WHERE s.carnival_round_id=cr.id)
 OR EXISTS(SELECT 1 FROM public.carnival_participant_prices p LEFT JOIN public.carnival_round_participant_price_snapshots s
   ON s.participant_price_id=p.id AND s.carnival_round_id=cr.id WHERE p.carnival_id=cv.id
   AND (s.participant_price_id IS NULL OR s.underlying_price IS DISTINCT FROM p.current_price
      OR s.break_even IS DISTINCT FROM p.break_even OR p.opening_inputs->>'rule_version_id' IS DISTINCT FROM cv.rule_version_id::text))
 OR EXISTS(SELECT 1 FROM public.races r JOIN public.race_entries e ON e.race_id=r.id
   CROSS JOIN LATERAL (VALUES ('horse',e.horse_id),('jockey',e.jockey_id),('trainer',e.trainer_id)) x(kind,id)
   WHERE r.carnival_round_id=cr.id AND x.id IS NOT NULL
   AND NOT EXISTS(SELECT 1 FROM public.carnival_participant_prices p WHERE p.carnival_id=cv.id
       AND p.participant_type=x.kind AND coalesce(p.horse_id,p.jockey_id,p.trainer_id)=x.id)) THEN
   RAISE EXCEPTION 'Prepared prices are stale or incomplete; manual review required';
 END IF;
 UPDATE public.carnival_round_price_snapshots SET frozen_at=clock_timestamp() WHERE carnival_round_id=cr.id RETURNING * INTO snap;
 RETURN jsonb_build_object('frozen',true,'changed',true,'round_id',cr.id,'participant_count',snap.participant_count,'frozen_at',snap.frozen_at);
END $fn$;

REVOKE ALL ON FUNCTION public.prepare_versioned_carnival_round_price_snapshot(uuid) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.freeze_versioned_carnival_round_price_snapshot(uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.prepare_versioned_carnival_round_price_snapshot(uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.freeze_versioned_carnival_round_price_snapshot(uuid) TO service_role;
DO $tests$
DECLARE sig text; tbl text;
BEGIN
 FOREACH sig IN ARRAY ARRAY['public.prepare_versioned_carnival_round_price_snapshot(uuid)','public.freeze_versioned_carnival_round_price_snapshot(uuid)']
 LOOP
   IF has_function_privilege('anon',sig,'EXECUTE') OR has_function_privilege('authenticated',sig,'EXECUTE')
   OR NOT has_function_privilege('service_role',sig,'EXECUTE') THEN RAISE EXCEPTION '021 incorrect function grants'; END IF;
 END LOOP;
 FOREACH tbl IN ARRAY ARRAY['public.carnival_round_price_snapshots','public.carnival_round_participant_price_snapshots']
 LOOP
   IF NOT EXISTS(SELECT 1 FROM pg_catalog.pg_class WHERE oid=tbl::regclass AND relrowsecurity)
   OR has_table_privilege('anon',tbl,'SELECT') OR has_table_privilege('authenticated',tbl,'SELECT')
   OR has_table_privilege('service_role',tbl,'INSERT') OR has_table_privilege('service_role',tbl,'UPDATE')
   OR has_table_privilege('service_role',tbl,'DELETE') THEN RAISE EXCEPTION '021 snapshot permissions failed'; END IF;
 END LOOP;
 RAISE NOTICE '021: shared unscaled price snapshot functions and permissions installed';
END $tests$;
COMMIT;
