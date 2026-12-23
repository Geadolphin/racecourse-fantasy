BEGIN;
CREATE TABLE public.rule_versions (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 code text NOT NULL UNIQUE,
 name text NOT NULL,
 status text NOT NULL DEFAULT 'draft' CHECK(status IN ('draft','published')),
 created_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE public.versioned_scoring_rules (
 rule_version_id uuid NOT NULL REFERENCES public.rule_versions(id) ON DELETE RESTRICT,
 participant_type text NOT NULL CHECK(participant_type IN ('horse','jockey','trainer')),
 grade text NOT NULL CHECK(grade IN ('G1','G2','G3','L','Other')),
 finishing_position integer NOT NULL CHECK(finishing_position>0),
 fantasy_points integer NOT NULL CHECK(fantasy_points>=0),
 applies_to_later_positions boolean NOT NULL DEFAULT false,
 PRIMARY KEY(rule_version_id,participant_type,grade,finishing_position)
);
CREATE UNIQUE INDEX versioned_scoring_tail_unique ON public.versioned_scoring_rules(rule_version_id,participant_type,grade) WHERE applies_to_later_positions;
CREATE TABLE public.versioned_price_change_rules (
 rule_version_id uuid NOT NULL REFERENCES public.rule_versions(id) ON DELETE RESTRICT,
 grade text NOT NULL, result_key text NOT NULL, price_change integer NOT NULL,
 PRIMARY KEY(rule_version_id,grade,result_key)
);
CREATE TABLE public.versioned_projection_form_rules (
 rule_version_id uuid NOT NULL REFERENCES public.rule_versions(id) ON DELETE RESTRICT,
 race_grade text NOT NULL, finish_position integer NOT NULL CHECK(finish_position>0), form_rating integer NOT NULL,
 PRIMARY KEY(rule_version_id,race_grade,finish_position)
);
CREATE TABLE public.versioned_competition_settings (
 rule_version_id uuid NOT NULL REFERENCES public.rule_versions(id) ON DELETE RESTRICT,
 game_mode text NOT NULL CHECK(game_mode IN ('classic','stable')),
 settings jsonb NOT NULL CHECK(jsonb_typeof(settings)='object'),
 PRIMARY KEY(rule_version_id,game_mode)
);
INSERT INTO public.rule_versions(code,name) VALUES ('2026-legacy','2026 Legacy'),('2027-v1','2027 Version 1');
INSERT INTO public.versioned_scoring_rules(rule_version_id,participant_type,grade,finishing_position,fantasy_points)
SELECT v.id,'horse',f.grade,f.finishing_position,f.fantasy_points FROM public.fantasy_points_rules f CROSS JOIN public.rule_versions v WHERE v.code='2026-legacy';
INSERT INTO public.versioned_scoring_rules
SELECT v.id,p.kind,g.grade,a.pos,a.points,false FROM public.rule_versions v CROSS JOIN (VALUES ('jockey'),('trainer')) p(kind) CROSS JOIN (VALUES ('G1',ARRAY[10,9,8,7,6,5]),('G2',ARRAY[8,7,6,5,4,3]),('G3',ARRAY[7,6,5,4,3,2]),('L',ARRAY[6,5,4,3,2,1])) g(grade,points) CROSS JOIN LATERAL unnest(g.points) WITH ORDINALITY a(points,pos) WHERE v.code='2026-legacy';
INSERT INTO public.versioned_scoring_rules
SELECT v.id,'horse',g.grade,a.pos,a.points,a.pos=16 FROM public.rule_versions v CROSS JOIN (VALUES ('G1',ARRAY[50,40,35,30,26,23,20,18,16,14,12,10,8,6,5,4]),('G2',ARRAY[40,35,30,26,23,20,18,16,14,12,10,8,6,5,4,3]),('G3',ARRAY[35,30,26,23,20,18,16,14,12,10,8,6,5,4,3,2]),('L',ARRAY[30,26,23,20,18,16,14,12,10,8,6,5,4,3,2,1]),('Other',ARRAY[20,18,16,14,12,10,8,6,5,4,3,2,1,1,1,1])) g(grade,points) CROSS JOIN LATERAL unnest(g.points) WITH ORDINALITY a(points,pos) WHERE v.code='2027-v1';
INSERT INTO public.versioned_scoring_rules
SELECT v.id,p.kind,g.grade,a.pos,a.points,a.pos=9 FROM public.rule_versions v CROSS JOIN (VALUES ('jockey'),('trainer')) p(kind) CROSS JOIN (VALUES ('G1',ARRAY[20,16,12,8,4,3,2,1,0]),('G2',ARRAY[15,12,9,6,3,2,1,1,0]),('G3',ARRAY[10,8,6,4,2,1,1,1,0]),('L',ARRAY[5,4,3,2,1,1,1,1,0])) g(grade,points) CROSS JOIN LATERAL unnest(g.points) WITH ORDINALITY a(points,pos) WHERE v.code='2027-v1';
INSERT INTO public.versioned_price_change_rules SELECT v.id,p.grade,p.result_key,p.price_change FROM public.price_change_rules p CROSS JOIN public.rule_versions v WHERE v.code='2026-legacy';
INSERT INTO public.versioned_projection_form_rules SELECT v.id,p.race_grade,p.finish_position,p.form_rating FROM public.projection_form_rules p CROSS JOIN public.rule_versions v;
INSERT INTO public.versioned_competition_settings SELECT id,'classic','{"starting_salary_cap":2000000,"team_size":10,"captain_multiplier":2,"race_limits":[{"max_field":12,"limit":2},{"max_field":18,"limit":3},{"max_field":null,"limit":4}]}'::jsonb FROM public.rule_versions WHERE code='2027-v1';
INSERT INTO public.versioned_competition_settings SELECT id,'stable','{"starting_salary_cap":3000000,"horse_starters":5,"horse_bench":3,"jockey_starters":3,"jockey_bench":1,"trainer_starters":2,"trainer_bench":1,"free_trades":4,"max_available_free_trades":6,"extra_trade_penalty":25,"reload_tokens":1,"surge_tokens":1,"captain_multiplier":2,"surge_multiplier":3}'::jsonb FROM public.rule_versions WHERE code='2027-v1';
ALTER TABLE public.carnivals ADD COLUMN rule_version_id uuid REFERENCES public.rule_versions(id) ON DELETE RESTRICT;
UPDATE public.carnivals SET rule_version_id=(SELECT id FROM public.rule_versions WHERE code='2026-legacy');
ALTER TABLE public.carnivals ALTER COLUMN rule_version_id SET NOT NULL;
UPDATE public.rule_versions SET status='published' WHERE code='2026-legacy';
DO $$ DECLARE t text; BEGIN FOREACH t IN ARRAY ARRAY['rule_versions','versioned_scoring_rules','versioned_price_change_rules','versioned_projection_form_rules','versioned_competition_settings'] LOOP EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY',t); EXECUTE format('REVOKE ALL ON TABLE public.%I FROM PUBLIC, anon, authenticated, service_role',t); EXECUTE format('GRANT SELECT ON TABLE public.%I TO service_role',t); END LOOP; END $$;
DO $$ BEGIN
 IF (SELECT count(*) FROM public.versioned_scoring_rules s JOIN public.rule_versions v ON v.id=s.rule_version_id WHERE v.code='2026-legacy') <> 88 OR (SELECT count(*) FROM public.versioned_scoring_rules s JOIN public.rule_versions v ON v.id=s.rule_version_id WHERE v.code='2027-v1') <> 152 OR (SELECT count(*) FROM public.versioned_price_change_rules) <> 24 OR (SELECT count(*) FROM public.versioned_projection_form_rules) <> 200 THEN RAISE EXCEPTION 'Unexpected rule counts'; END IF;
END $$;
COMMIT;
