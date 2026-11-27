-- 30_catalogue_reference.sql
-- Brands, nested categories, collections (seasons), and the helper that secures new shop tables.
-- Additive. Safe to re-run.
BEGIN;

-- One call gives a new shop table: row-level security by shop, owner/attendant grants, and the shop_id auto-fill trigger.
CREATE OR REPLACE FUNCTION fn_apply_shop_rls(
  p_table text, p_owner_writes boolean DEFAULT true,
  p_attendant_reads boolean DEFAULT true, p_attendant_writes boolean DEFAULT false)
RETURNS void LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
BEGIN
  EXECUTE format('ALTER TABLE %I ENABLE ROW LEVEL SECURITY', p_table);
  EXECUTE format('REVOKE ALL ON %I FROM PUBLIC, gt_owner, gt_attendant, gt_app', p_table);
  EXECUTE format('DROP POLICY IF EXISTS owner_all_%1$s ON %1$I', p_table);
  EXECUTE format('DROP POLICY IF EXISTS attendant_read_%1$s ON %1$I', p_table);
  EXECUTE format('DROP POLICY IF EXISTS attendant_write_%1$s ON %1$I', p_table);
  IF p_owner_writes THEN
    EXECUTE format('GRANT SELECT, INSERT, UPDATE ON %I TO gt_owner', p_table);
    EXECUTE format('CREATE POLICY owner_all_%1$s ON %1$I FOR ALL TO gt_owner USING (shop_id = current_shop()) WITH CHECK (shop_id = current_shop())', p_table);
  ELSE
    EXECUTE format('GRANT SELECT ON %I TO gt_owner', p_table);
    EXECUTE format('CREATE POLICY owner_all_%1$s ON %1$I FOR SELECT TO gt_owner USING (shop_id = current_shop())', p_table);
  END IF;
  IF p_attendant_reads THEN
    EXECUTE format('GRANT SELECT ON %I TO gt_attendant', p_table);
    EXECUTE format('CREATE POLICY attendant_read_%1$s ON %1$I FOR SELECT TO gt_attendant USING (shop_id = current_shop())', p_table);
  END IF;
  IF p_attendant_writes THEN
    EXECUTE format('GRANT INSERT, UPDATE ON %I TO gt_attendant', p_table);
    EXECUTE format('CREATE POLICY attendant_write_%1$s ON %1$I FOR ALL TO gt_attendant USING (shop_id = current_shop()) WITH CHECK (shop_id = current_shop())', p_table);
  END IF;
  EXECUTE format('DROP TRIGGER IF EXISTS set_shop_id ON %I', p_table);
  EXECUTE format('CREATE TRIGGER set_shop_id BEFORE INSERT ON %I FOR EACH ROW EXECUTE FUNCTION trg_set_shop_id()', p_table);
END $$;
REVOKE ALL ON FUNCTION fn_apply_shop_rls(text, boolean, boolean, boolean) FROM PUBLIC;

-- product gets a (shop_id, id) key so child tables can point at it with the shop included.
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'product_shop_id_id_key') THEN
    ALTER TABLE product ADD CONSTRAINT product_shop_id_id_key UNIQUE (shop_id, id);
  END IF;
END $$;

-- ------------------------------------------------------------ brand
CREATE TABLE IF NOT EXISTS brand (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  shop_id    uuid NOT NULL REFERENCES shop(id),
  name       text NOT NULL CHECK (name = btrim(name) AND length(name) > 0),
  active     boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (shop_id, id)
);
CREATE UNIQUE INDEX IF NOT EXISTS brand_name_uniq ON brand (shop_id, lower(name));

-- ------------------------------------------------------------ category (a tree: each row may have a parent)
CREATE TABLE IF NOT EXISTS category (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  shop_id    uuid NOT NULL REFERENCES shop(id),
  parent_id  uuid,
  name       text NOT NULL CHECK (name = btrim(name) AND length(name) > 0),
  position   integer NOT NULL DEFAULT 0,
  active     boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (shop_id, id),
  CONSTRAINT category_parent_fk FOREIGN KEY (shop_id, parent_id) REFERENCES category (shop_id, id),
  CONSTRAINT category_not_own_parent CHECK (parent_id IS NULL OR parent_id <> id)
);
-- Two siblings cannot share a name (the nil uuid stands in for "no parent" so top-level names are unique too).
CREATE UNIQUE INDEX IF NOT EXISTS category_sibling_name_uniq
  ON category (shop_id, COALESCE(parent_id, '00000000-0000-0000-0000-000000000000'::uuid), lower(name));
CREATE INDEX IF NOT EXISTS category_parent_idx ON category (shop_id, parent_id);

CREATE OR REPLACE FUNCTION trg_category_no_cycle() RETURNS trigger
LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
BEGIN
  IF NEW.parent_id IS NOT NULL AND EXISTS (
       WITH RECURSIVE up AS (
         SELECT id, parent_id FROM category WHERE id = NEW.parent_id
         UNION
         SELECT c.id, c.parent_id FROM category c JOIN up ON c.id = up.parent_id)
       SELECT 1 FROM up WHERE id = NEW.id) THEN
    RAISE EXCEPTION 'A category cannot sit under itself' USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS category_no_cycle ON category;
CREATE TRIGGER category_no_cycle BEFORE INSERT OR UPDATE OF parent_id ON category
  FOR EACH ROW EXECUTE FUNCTION trg_category_no_cycle();

-- ------------------------------------------------------------ collection (a season or drop)
CREATE TABLE IF NOT EXISTS collection (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  shop_id    uuid NOT NULL REFERENCES shop(id),
  name       text NOT NULL CHECK (name = btrim(name) AND length(name) > 0),
  starts_on  date,
  ends_on    date,
  active     boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (shop_id, id),
  CONSTRAINT collection_dates_ok CHECK (starts_on IS NULL OR ends_on IS NULL OR ends_on >= starts_on)
);
CREATE UNIQUE INDEX IF NOT EXISTS collection_name_uniq ON collection (shop_id, lower(name));

SELECT fn_apply_shop_rls('brand');
SELECT fn_apply_shop_rls('category');
SELECT fn_apply_shop_rls('collection');

-- ------------------------------------------------------------ link product to them (all nullable for now)
ALTER TABLE product
  ADD COLUMN IF NOT EXISTS brand_id      uuid,
  ADD COLUMN IF NOT EXISTS category_id   uuid,
  ADD COLUMN IF NOT EXISTS collection_id uuid;

DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'product_brand_fk') THEN
    ALTER TABLE product ADD CONSTRAINT product_brand_fk
      FOREIGN KEY (shop_id, brand_id) REFERENCES brand (shop_id, id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'product_category_fk') THEN
    ALTER TABLE product ADD CONSTRAINT product_category_fk
      FOREIGN KEY (shop_id, category_id) REFERENCES category (shop_id, id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'product_collection_fk') THEN
    ALTER TABLE product ADD CONSTRAINT product_collection_fk
      FOREIGN KEY (shop_id, collection_id) REFERENCES collection (shop_id, id);
  END IF;
END $$;
CREATE INDEX IF NOT EXISTS product_brand_idx      ON product (shop_id, brand_id)      WHERE brand_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS product_category_idx   ON product (shop_id, category_id)   WHERE category_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS product_collection_idx ON product (shop_id, collection_id) WHERE collection_id IS NOT NULL;

COMMIT;
