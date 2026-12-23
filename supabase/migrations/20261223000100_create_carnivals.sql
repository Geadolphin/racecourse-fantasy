-- Migration 001: Carnival parent structure
-- Apply to development first. Existing seasons are preserved.
BEGIN;

CREATE TABLE public.carnivals (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    name text NOT NULL CHECK (length(btrim(name)) > 0),
    year integer NOT NULL CHECK (year BETWEEN 2000 AND 2200),
    starts_on date NOT NULL,
    ends_on date NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT carnivals_date_order CHECK (ends_on >= starts_on),
    CONSTRAINT carnivals_name_year_unique UNIQUE (name, year)
);

ALTER TABLE public.carnivals ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.carnivals FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.carnivals TO anon, authenticated, service_role;
CREATE POLICY carnivals_public_read ON public.carnivals
    FOR SELECT TO anon, authenticated USING (true);

ALTER TABLE public.seasons ADD COLUMN carnival_id uuid;

-- Backfill one parent per existing season. Preserve declared season dates,
-- even where historical round dates differ.
INSERT INTO public.carnivals (name, year, starts_on, ends_on)
SELECT name, year, starts_on, ends_on FROM public.seasons;

UPDATE public.seasons s
SET carnival_id = c.id
FROM public.carnivals c
WHERE c.name = s.name AND c.year = s.year;

ALTER TABLE public.seasons
    ALTER COLUMN carnival_id SET NOT NULL,
    ADD CONSTRAINT seasons_carnival_id_fkey
        FOREIGN KEY (carnival_id) REFERENCES public.carnivals(id) ON DELETE RESTRICT,
    ADD CONSTRAINT seasons_carnival_game_mode_unique UNIQUE (carnival_id, game_mode),
    ADD CONSTRAINT seasons_name_year_game_mode_unique UNIQUE (name, year, game_mode),
    DROP CONSTRAINT seasons_name_year_unique;

-- Fail atomically if any existing season was not linked correctly.
DO $$
BEGIN
    IF EXISTS (
        SELECT 1 FROM public.seasons s
        LEFT JOIN public.carnivals c ON c.id = s.carnival_id
        WHERE c.id IS NULL OR c.name IS DISTINCT FROM s.name
           OR c.year IS DISTINCT FROM s.year
           OR c.starts_on IS DISTINCT FROM s.starts_on
           OR c.ends_on IS DISTINCT FROM s.ends_on
    ) THEN
        RAISE EXCEPTION 'Carnival backfill validation failed';
    END IF;
END $$;

COMMIT;
