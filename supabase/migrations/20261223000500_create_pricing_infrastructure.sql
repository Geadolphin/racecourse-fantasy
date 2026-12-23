BEGIN;
CREATE TABLE public.versioned_pricing_parameters (
 rule_version_id uuid REFERENCES public.rule_versions(id) ON DELETE RESTRICT,
 participant_type text CHECK(participant_type IN ('horse','jockey','trainer')),
 value_per_point integer NOT NULL CHECK(value_per_point>0),
 minimum_price integer NOT NULL CHECK(minimum_price>0),
 movement_limit integer NOT NULL CHECK(movement_limit>0),
 rounding_increment integer NOT NULL CHECK(rounding_increment>0),
 rolling_window integer NOT NULL CHECK(rolling_window>0),
 adjustment_rate numeric CHECK(adjustment_rate BETWEEN 0 AND 1),
 movement_per_point integer CHECK(movement_per_point>0),
 price_be_weight numeric CHECK(price_be_weight BETWEEN 0 AND 1),
 opening_parameters jsonb NOT NULL CHECK(jsonb_typeof(opening_parameters)='object'),
 PRIMARY KEY(rule_version_id,participant_type)
);
INSERT INTO public.versioned_pricing_parameters SELECT id,'horse',10000,30000,50000,1000,3,0.10,NULL,NULL,'{"prize_money_weight":3,"historical_value_per_point":15000,"debut_premium":150000,"second_start_premium":75000}' FROM public.rule_versions WHERE code='2027-v1';
INSERT INTO public.versioned_pricing_parameters SELECT id,p.kind,15000,50000,p.cap,1000,3,NULL,2000,0.75,'{"active_round_weight":0.8,"all_round_weight":0.2}' FROM public.rule_versions CROSS JOIN (VALUES ('jockey',30000),('trainer',50000)) p(kind,cap) WHERE code='2027-v1';
CREATE TABLE public.versioned_prize_money_tiers (
 rule_version_id uuid REFERENCES public.rule_versions(id) ON DELETE RESTRICT,
 minimum_prize_money numeric CHECK(minimum_prize_money>=0),
 base_price integer NOT NULL CHECK(base_price>0),
 PRIMARY KEY(rule_version_id,minimum_prize_money)
);
INSERT INTO public.versioned_prize_money_tiers SELECT id,t.threshold,public.calculate_horse_price(t.threshold) FROM public.rule_versions CROSS JOIN unnest(ARRAY[0,25000,50000,75000,100000,125000,150000,175000,200000,225000,250000,275000,300000,325000,350000,375000,400000,450000,500000,550000,600000,650000,700000,750000,800000,850000,900000,950000,1000000,1500000,2000000,2500000,3000000,3500000,4000000,4500000,5000000,6000000,7000000,8000000,9000000,10000000,12000000,14000000,16000000,18000000,20000000,25000000,30000000]) t(threshold) WHERE code IN ('2026-legacy','2027-v1');
CREATE TABLE public.versioned_finishing_bonuses (
 rule_version_id uuid REFERENCES public.rule_versions(id) ON DELETE RESTRICT,
 grade text CHECK(grade IN ('G1','G2','G3','L')),
 finishing_position integer CHECK(finishing_position BETWEEN 1 AND 3),
 bonus integer NOT NULL CHECK(bonus>=0),
 PRIMARY KEY(rule_version_id,grade,finishing_position)
);
INSERT INTO public.versioned_finishing_bonuses SELECT id,g.grade,b.pos,b.amount FROM public.rule_versions CROSS JOIN (VALUES ('G1',ARRAY[15000,8000,4000]),('G2',ARRAY[12000,6000,3000]),('G3',ARRAY[8000,4000,2000]),('L',ARRAY[4000,2000,1000])) g(grade,amounts) CROSS JOIN LATERAL unnest(g.amounts) WITH ORDINALITY b(amount,pos) WHERE code='2027-v1';
CREATE TABLE public.versioned_bonus_weights (
 rule_version_id uuid REFERENCES public.rule_versions(id) ON DELETE RESTRICT,
 price_threshold integer CHECK(price_threshold>=0),
 weight numeric NOT NULL CHECK(weight BETWEEN 0 AND 1),
 PRIMARY KEY(rule_version_id,price_threshold)
);
INSERT INTO public.versioned_bonus_weights SELECT id,w.price,w.weight FROM public.rule_versions CROSS JOIN (VALUES (50000,0.25),(100000,0.40),(200000,0.60),(300000,0.80),(400000,0.90),(500000,1.00)) w(price,weight) WHERE code='2027-v1';
CREATE TABLE public.carnival_participant_prices (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 carnival_id uuid NOT NULL REFERENCES public.carnivals(id) ON DELETE RESTRICT,
 horse_id uuid REFERENCES public.horses(id) ON DELETE RESTRICT,
 jockey_id uuid REFERENCES public.jockeys(id) ON DELETE RESTRICT,
 trainer_id uuid REFERENCES public.trainers(id) ON DELETE RESTRICT,
 CHECK(num_nonnulls(horse_id,jockey_id,trainer_id)=1),
 participant_type text GENERATED ALWAYS AS (CASE WHEN horse_id IS NOT NULL THEN 'horse' WHEN jockey_id IS NOT NULL THEN 'jockey' ELSE 'trainer' END) STORED,
 opening_price integer NOT NULL CHECK(opening_price>0),
 current_price integer NOT NULL CHECK(current_price>0),
 break_even numeric,
 projected_price_change integer,
 opening_inputs jsonb NOT NULL DEFAULT '{}' CHECK(jsonb_typeof(opening_inputs)='object'),
 updated_at timestamptz NOT NULL DEFAULT now(),
 UNIQUE(id,carnival_id)
);
CREATE UNIQUE INDEX carnival_price_horse_unique ON public.carnival_participant_prices(carnival_id,horse_id) WHERE horse_id IS NOT NULL;
CREATE UNIQUE INDEX carnival_price_jockey_unique ON public.carnival_participant_prices(carnival_id,jockey_id) WHERE jockey_id IS NOT NULL;
CREATE UNIQUE INDEX carnival_price_trainer_unique ON public.carnival_participant_prices(carnival_id,trainer_id) WHERE trainer_id IS NOT NULL;
CREATE TABLE public.participant_performance_history (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 participant_price_id uuid NOT NULL,
 carnival_id uuid NOT NULL,
 carnival_round_id uuid,
 race_result_id uuid REFERENCES public.race_results(id) ON DELETE RESTRICT,
 source_key text NOT NULL CHECK(length(trim(source_key))>0),
 source_type text NOT NULL CHECK(source_type IN ('historical_seed','race','round')),
 performance_at timestamptz NOT NULL,
 fantasy_points integer NOT NULL CHECK(fantasy_points>=0),
 inputs jsonb NOT NULL DEFAULT '{}' CHECK(jsonb_typeof(inputs)='object'),
 FOREIGN KEY(participant_price_id,carnival_id) REFERENCES public.carnival_participant_prices(id,carnival_id) ON DELETE RESTRICT,
 FOREIGN KEY(carnival_round_id,carnival_id) REFERENCES public.carnival_rounds(id,carnival_id) ON DELETE RESTRICT,
 CHECK((source_type='historical_seed' AND carnival_round_id IS NULL) OR (source_type IN ('race','round') AND carnival_round_id IS NOT NULL)),
 CHECK((source_type='race' AND race_result_id IS NOT NULL) OR (source_type<>'race' AND race_result_id IS NULL)),
 UNIQUE(participant_price_id,source_key)
);
CREATE UNIQUE INDEX performance_race_unique ON public.participant_performance_history(participant_price_id,race_result_id) WHERE source_type='race';
CREATE UNIQUE INDEX performance_round_unique ON public.participant_performance_history(participant_price_id,carnival_round_id) WHERE source_type='round';
CREATE INDEX performance_recent_idx ON public.participant_performance_history(participant_price_id,performance_at DESC);
CREATE TABLE public.participant_price_history (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 participant_price_id uuid NOT NULL,
 carnival_id uuid NOT NULL,
 carnival_round_id uuid NOT NULL,
 rule_version_id uuid NOT NULL REFERENCES public.rule_versions(id) ON DELETE RESTRICT,
 price_before integer NOT NULL CHECK(price_before>0),
 price_after integer NOT NULL CHECK(price_after>0),
 price_change integer GENERATED ALWAYS AS (price_after-price_before) STORED,
 break_even numeric,
 calculation_inputs jsonb NOT NULL DEFAULT '{}' CHECK(jsonb_typeof(calculation_inputs)='object'),
 recorded_at timestamptz NOT NULL DEFAULT now(),
 FOREIGN KEY(participant_price_id,carnival_id) REFERENCES public.carnival_participant_prices(id,carnival_id) ON DELETE RESTRICT,
 FOREIGN KEY(carnival_round_id,carnival_id) REFERENCES public.carnival_rounds(id,carnival_id) ON DELETE RESTRICT,
 UNIQUE(participant_price_id,carnival_round_id)
);
DO $$ DECLARE t text; BEGIN
 FOREACH t IN ARRAY ARRAY['versioned_pricing_parameters','versioned_prize_money_tiers','versioned_finishing_bonuses','versioned_bonus_weights','carnival_participant_prices','participant_performance_history','participant_price_history'] LOOP
 EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY',t);
 EXECUTE format('REVOKE ALL ON TABLE public.%I FROM PUBLIC, anon, authenticated, service_role',t);
 EXECUTE format('GRANT SELECT ON TABLE public.%I TO service_role',t);
 END LOOP;
 IF (SELECT count(*) FROM public.versioned_pricing_parameters)<>3 OR (SELECT count(*) FROM public.versioned_prize_money_tiers)<>98 OR (SELECT count(*) FROM public.versioned_finishing_bonuses)<>12 OR (SELECT count(*) FROM public.versioned_bonus_weights)<>6 THEN RAISE EXCEPTION 'Unexpected pricing seed counts'; END IF;
END $$;
COMMIT;
