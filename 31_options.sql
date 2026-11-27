-- 31_options.sql
-- Option types (Size, Colour ...), their values, and which options each product uses. Additive. Safe to re-run.
BEGIN;

CREATE TABLE IF NOT EXISTS option_type (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  shop_id    uuid NOT NULL REFERENCES shop(id),
  name       text NOT NULL CHECK (name = btrim(name) AND length(name) > 0),
  kind       text NOT NULL DEFAULT 'other' CHECK (kind IN ('size', 'colour', 'other')),
  position   integer NOT NULL DEFAULT 0,
  active     boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (shop_id, id),
  UNIQUE (shop_id, id, kind)                      -- lets product_option copy the kind and keep it in step
);
CREATE UNIQUE INDEX IF NOT EXISTS option_type_name_uniq ON option_type (shop_id, lower(name));

CREATE TABLE IF NOT EXISTS option_value (
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  shop_id        uuid NOT NULL REFERENCES shop(id),
  option_type_id uuid NOT NULL,
  label          text NOT NULL CHECK (label = btrim(label) AND length(label) > 0),
  swatch         text CHECK (swatch IS NULL OR swatch ~ '^#[0-9A-Fa-f]{6}$'),   -- optional colour chip
  position       integer NOT NULL DEFAULT 0,
  active         boolean NOT NULL DEFAULT true,
  created_at     timestamptz NOT NULL DEFAULT now(),
  UNIQUE (shop_id, id),
  UNIQUE (id, option_type_id),                    -- lets a variant prove "this value belongs to this option"
  CONSTRAINT option_value_type_fk FOREIGN KEY (shop_id, option_type_id) REFERENCES option_type (shop_id, id)
);
CREATE UNIQUE INDEX IF NOT EXISTS option_value_label_uniq ON option_value (option_type_id, lower(label));

-- Which option types a product uses. At most one size type and one colour type per product.
CREATE TABLE IF NOT EXISTS product_option (
  shop_id        uuid NOT NULL REFERENCES shop(id),
  product_id     uuid NOT NULL,
  option_type_id uuid NOT NULL,
  kind           text NOT NULL,
  position       integer NOT NULL DEFAULT 0,
  PRIMARY KEY (product_id, option_type_id),
  CONSTRAINT product_option_product_fk FOREIGN KEY (shop_id, product_id)      REFERENCES product (shop_id, id),
  CONSTRAINT product_option_type_fk    FOREIGN KEY (shop_id, option_type_id, kind) REFERENCES option_type (shop_id, id, kind)
);
CREATE UNIQUE INDEX IF NOT EXISTS product_option_one_size   ON product_option (product_id) WHERE kind = 'size';
CREATE UNIQUE INDEX IF NOT EXISTS product_option_one_colour ON product_option (product_id) WHERE kind = 'colour';
CREATE INDEX IF NOT EXISTS product_option_type_idx ON product_option (shop_id, option_type_id);

SELECT fn_apply_shop_rls('option_type');
SELECT fn_apply_shop_rls('option_value');
SELECT fn_apply_shop_rls('product_option');

-- Starter size systems and colours for a shop. Run by an administrator when onboarding a boutique.
-- Idempotent: running it twice adds nothing new.
CREATE OR REPLACE FUNCTION fn_seed_standard_options(p_shop uuid) RETURNS integer
LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
DECLARE v_n integer := 0; v_type uuid; r record; v_rows integer;
BEGIN
  FOR r IN
    SELECT * FROM (VALUES
      ('Size (letters)',      'size',   1, ARRAY['XS','S','M','L','XL','XXL','XXXL']),
      ('Size (UK numeric)',   'size',   2, ARRAY['6','8','10','12','14','16','18','20']),
      ('Waist (inches)',      'size',   3, ARRAY['28','30','32','34','36','38','40','42']),
      ('Shoe size (EU)',      'size',   4, ARRAY['36','37','38','39','40','41','42','43','44','45','46','47']),
      ('Colour',              'colour', 5, ARRAY['Black','White','Grey','Navy','Blue','Red','Green','Brown','Beige','Pink','Yellow','Purple'])
    ) AS x(name, kind, pos, labels)
  LOOP
    INSERT INTO option_type (shop_id, name, kind, position) VALUES (p_shop, r.name, r.kind, r.pos)
      ON CONFLICT (shop_id, lower(name)) DO NOTHING;
    SELECT id INTO v_type FROM option_type WHERE shop_id = p_shop AND lower(name) = lower(r.name);
    INSERT INTO option_value (shop_id, option_type_id, label, position)
      SELECT p_shop, v_type, lbl, ord FROM unnest(r.labels) WITH ORDINALITY AS u(lbl, ord)
      ON CONFLICT (option_type_id, lower(label)) DO NOTHING;
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    v_n := v_n + v_rows;
  END LOOP;
  RETURN v_n;
END $$;
REVOKE ALL ON FUNCTION fn_seed_standard_options(uuid) FROM PUBLIC, gt_owner, gt_attendant, gt_app;

COMMIT;
