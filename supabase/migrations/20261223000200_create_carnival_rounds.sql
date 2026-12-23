BEGIN;

CREATE TABLE public.carnival_rounds (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    carnival_id uuid NOT NULL REFERENCES public.carnivals(id) ON DELETE RESTRICT,
    round_number integer NOT NULL CHECK (round_number > 0),
    name text,
    round_date date NOT NULL,
    lockout_at timestamptz NOT NULL,
    status text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft','open','locked','completed')),
    published_at timestamptz,
    automation_enabled boolean NOT NULL DEFAULT false,
    manual_status_override boolean NOT NULL DEFAULT false,
    completed_at timestamptz,
    status_updated_at timestamptz NOT NULL DEFAULT now(),
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (carnival_id, round_number),
    UNIQUE (carnival_id, round_date),
    UNIQUE (id, carnival_id)
);

-- Preserve historical schedule and lifecycle values; shared automation stays off.
INSERT INTO public.carnival_rounds (
    id, carnival_id, round_number, name, round_date, lockout_at,
    status, published_at, manual_status_override, completed_at,
    status_updated_at, created_at, updated_at
)
SELECT r.id, s.carnival_id, r.round_number, r.name, r.round_date, r.lockout_at,
       r.status, r.published_at, r.manual_status_override, r.completed_at,
       r.status_updated_at, r.created_at, r.updated_at
FROM public.rounds r JOIN public.seasons s ON s.id = r.season_id;

ALTER TABLE public.rounds ADD COLUMN carnival_round_id uuid;
ALTER TABLE public.rounds ADD COLUMN carnival_id uuid;
UPDATE public.rounds r SET carnival_round_id = r.id, carnival_id = s.carnival_id
FROM public.seasons s WHERE s.id = r.season_id;
ALTER TABLE public.rounds ALTER COLUMN carnival_round_id SET NOT NULL,
    ALTER COLUMN carnival_id SET NOT NULL;
ALTER TABLE public.seasons ADD CONSTRAINT seasons_id_carnival_unique UNIQUE (id, carnival_id);
ALTER TABLE public.rounds
    ADD CONSTRAINT rounds_season_carnival_fk FOREIGN KEY (season_id, carnival_id)
        REFERENCES public.seasons(id, carnival_id) ON DELETE CASCADE,
    ADD CONSTRAINT rounds_shared_carnival_fk FOREIGN KEY (carnival_round_id, carnival_id)
        REFERENCES public.carnival_rounds(id, carnival_id) ON DELETE RESTRICT,
    ADD CONSTRAINT rounds_season_shared_unique UNIQUE (season_id, carnival_round_id);
CREATE INDEX rounds_carnival_round_idx ON public.rounds(carnival_round_id, carnival_id);

ALTER TABLE public.carnival_rounds ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.carnival_rounds FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.carnival_rounds TO anon, authenticated, service_role;
CREATE POLICY carnival_rounds_public_read ON public.carnival_rounds
    FOR SELECT TO anon, authenticated USING (true);

COMMIT;
