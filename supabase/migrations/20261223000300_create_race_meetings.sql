BEGIN;

CREATE TABLE public.race_meetings (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    carnival_round_id uuid NOT NULL REFERENCES public.carnival_rounds(id) ON DELETE RESTRICT,
    racecourse_id uuid NOT NULL REFERENCES public.racecourses(id) ON DELETE RESTRICT,
    meeting_date date NOT NULL,
    timezone text NOT NULL,
    form_url text,
    results_url text,
    automation_enabled boolean NOT NULL DEFAULT false,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (carnival_round_id, racecourse_id, meeting_date),
    UNIQUE (id, carnival_round_id, racecourse_id)
);

-- Stage local dates without changing historical race timestamps.
CREATE TEMP TABLE migration_race_mapping ON COMMIT DROP AS
SELECT q.*, (scheduled_start AT TIME ZONE timezone)::date AS meeting_date
FROM (
    SELECT ra.id AS race_id, ra.round_id, r.carnival_round_id,
           ra.racecourse_id, ra.race_number, ra.scheduled_start,
           CASE
               WHEN rc.country = 'France' THEN 'Europe/Paris'
               WHEN rc.country = 'United Kingdom' THEN 'Europe/London'
               WHEN rc.country = 'Australia' AND rc.state = 'WA' THEN 'Australia/Perth'
               WHEN rc.country = 'Australia' AND rc.state = 'QLD' THEN 'Australia/Brisbane'
               WHEN rc.country = 'Australia' AND rc.state = 'NSW' THEN 'Australia/Sydney'
               WHEN rc.country = 'Australia' AND rc.state = 'VIC' THEN 'Australia/Melbourne'
           END AS timezone
    FROM public.races ra
    JOIN public.rounds r ON r.id = ra.round_id
    JOIN public.racecourses rc ON rc.id = ra.racecourse_id
) q;

DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM migration_race_mapping WHERE timezone IS NULL)
       OR (SELECT count(*) FROM migration_race_mapping) <> (SELECT count(*) FROM public.races)
    THEN RAISE EXCEPTION 'Missing race mapping or timezone'; END IF;
    IF EXISTS (SELECT 1 FROM migration_race_mapping
        GROUP BY carnival_round_id, racecourse_id, meeting_date, race_number HAVING count(*) > 1)
    THEN RAISE EXCEPTION 'Duplicate race number within shared meeting'; END IF;
END $$;

INSERT INTO public.race_meetings (carnival_round_id, racecourse_id, meeting_date, timezone)
SELECT DISTINCT carnival_round_id, racecourse_id, meeting_date, timezone
FROM migration_race_mapping;

-- Require exactly one target for each existing source, and no competing sources.
CREATE TEMP TABLE migration_form_mapping ON COMMIT DROP AS
SELECT DISTINCT f.id AS source_id, m.id AS meeting_id, f.form_url
FROM public.round_form_urls f
JOIN migration_race_mapping x ON x.round_id = f.round_id
 AND x.racecourse_id = f.racecourse_id AND x.meeting_date = f.meeting_date
JOIN public.race_meetings m ON m.carnival_round_id = x.carnival_round_id
 AND m.racecourse_id = x.racecourse_id AND m.meeting_date = x.meeting_date;

CREATE TEMP TABLE migration_results_mapping ON COMMIT DROP AS
SELECT DISTINCT f.round_id, f.racecourse_id, m.id AS meeting_id, f.results_url
FROM public.round_results_sources f
JOIN migration_race_mapping x ON x.round_id = f.round_id AND x.racecourse_id = f.racecourse_id
JOIN public.race_meetings m ON m.carnival_round_id = x.carnival_round_id
 AND m.racecourse_id = x.racecourse_id AND m.meeting_date = x.meeting_date;

DO $$ BEGIN
    IF (SELECT count(*) FROM migration_form_mapping) <> (SELECT count(*) FROM public.round_form_urls)
       OR EXISTS (SELECT 1 FROM migration_form_mapping GROUP BY source_id HAVING count(*) <> 1)
       OR EXISTS (SELECT 1 FROM migration_form_mapping GROUP BY meeting_id HAVING count(*) > 1)
    THEN RAISE EXCEPTION 'Ambiguous or missing form source mapping'; END IF;
    IF (SELECT count(*) FROM migration_results_mapping) <> (SELECT count(*) FROM public.round_results_sources)
       OR EXISTS (SELECT 1 FROM migration_results_mapping GROUP BY round_id, racecourse_id HAVING count(*) <> 1)
       OR EXISTS (SELECT 1 FROM migration_results_mapping GROUP BY meeting_id HAVING count(*) > 1)
    THEN RAISE EXCEPTION 'Ambiguous or missing results source mapping'; END IF;
END $$;

UPDATE public.race_meetings m SET form_url = f.form_url
FROM migration_form_mapping f WHERE f.meeting_id = m.id;
UPDATE public.race_meetings m SET results_url = f.results_url
FROM migration_results_mapping f WHERE f.meeting_id = m.id;

ALTER TABLE public.races ADD COLUMN carnival_round_id uuid, ADD COLUMN meeting_id uuid;
UPDATE public.races ra SET carnival_round_id = x.carnival_round_id, meeting_id = m.id
FROM migration_race_mapping x JOIN public.race_meetings m
 ON m.carnival_round_id = x.carnival_round_id AND m.racecourse_id = x.racecourse_id
 AND m.meeting_date = x.meeting_date
WHERE ra.id = x.race_id;
ALTER TABLE public.rounds ADD CONSTRAINT rounds_id_shared_unique UNIQUE (id, carnival_round_id);
ALTER TABLE public.races
    ALTER COLUMN carnival_round_id SET NOT NULL,
    ALTER COLUMN meeting_id SET NOT NULL,
    ADD CONSTRAINT races_legacy_shared_round_fk FOREIGN KEY (round_id, carnival_round_id)
        REFERENCES public.rounds(id, carnival_round_id) ON DELETE CASCADE,
    ADD CONSTRAINT races_meeting_shared_fk FOREIGN KEY (meeting_id, carnival_round_id, racecourse_id)
        REFERENCES public.race_meetings(id, carnival_round_id, racecourse_id) ON DELETE RESTRICT,
    ADD CONSTRAINT races_meeting_number_unique UNIQUE (meeting_id, race_number);
CREATE INDEX races_carnival_round_idx ON public.races(carnival_round_id);

ALTER TABLE public.race_meetings ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.race_meetings FROM PUBLIC, anon, authenticated, service_role;
-- Keep source URLs private; public API can read schedule fields only.
GRANT SELECT (id, carnival_round_id, racecourse_id, meeting_date, timezone, created_at, updated_at)
    ON public.race_meetings TO anon, authenticated;
GRANT SELECT ON public.race_meetings TO service_role;
CREATE POLICY race_meetings_public_read ON public.race_meetings
    FOR SELECT TO anon, authenticated USING (true);
COMMIT;
