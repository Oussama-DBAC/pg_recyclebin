CREATE SCHEMA IF NOT EXISTS recyclebin;

CREATE TABLE recyclebin.objects (
    id          bigserial PRIMARY KEY,
    bin_name    text NOT NULL UNIQUE,
    orig_schema text NOT NULL,
    orig_name   text NOT NULL,
    obj_type    text NOT NULL DEFAULT 'TABLE',
    owner       name NOT NULL,
    dropped_at  timestamptz NOT NULL DEFAULT now()
);

CREATE OR REPLACE VIEW recyclebin.list AS
SELECT
    o.id,
    o.bin_name,
    o.orig_schema,
    o.orig_name,
    o.obj_type,
    o.owner,
    o.dropped_at,
    pg_total_relation_size(format('%I.%I', 'recyclebin', o.bin_name)::regclass) AS size_bytes,
    pg_size_pretty(pg_total_relation_size(format('%I.%I', 'recyclebin', o.bin_name)::regclass)) AS total_size
FROM recyclebin.objects o
ORDER BY o.dropped_at DESC;

CREATE OR REPLACE FUNCTION recyclebin.total_size()
RETURNS TABLE (
    object_count      bigint,
    total_bytes       bigint,
    total_size_pretty text
)
LANGUAGE sql
STABLE
AS $$
    SELECT
        count(*)::bigint AS object_count,
        COALESCE(sum(pg_total_relation_size(format('%I.%I', 'recyclebin', o.bin_name)::regclass)), 0)::bigint AS total_bytes,
        pg_size_pretty(COALESCE(sum(pg_total_relation_size(format('%I.%I', 'recyclebin', o.bin_name)::regclass)), 0)::bigint) AS total_size_pretty
    FROM recyclebin.objects o;
$$;

CREATE OR REPLACE FUNCTION recyclebin.restore(
    p_bin_name text,
    p_new_name text DEFAULT NULL
)
RETURNS text
LANGUAGE plpgsql
AS $$
DECLARE
    v_obj         recyclebin.objects%ROWTYPE;
    v_target_name text;
BEGIN
    SELECT * INTO v_obj
    FROM recyclebin.objects
    WHERE bin_name = p_bin_name;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Object "%" not found in recyclebin', p_bin_name;
    END IF;

    v_target_name := COALESCE(p_new_name, v_obj.orig_name);

    IF to_regclass(format('%I.%I', v_obj.orig_schema, v_target_name)) IS NOT NULL THEN
        RAISE EXCEPTION 'Cannot restore "%": relation "%.%" already exists. Pass a new name as second argument: recyclebin.restore(%, ''new_name'')',
            p_bin_name, v_obj.orig_schema, v_target_name, quote_literal(p_bin_name);
    END IF;

    EXECUTE format('ALTER TABLE recyclebin.%I SET SCHEMA %I', v_obj.bin_name, v_obj.orig_schema);
    EXECUTE format('ALTER TABLE %I.%I RENAME TO %I', v_obj.orig_schema, v_obj.bin_name, v_target_name);

    DELETE FROM recyclebin.objects WHERE id = v_obj.id;

    RETURN format('Restored "%s" to "%s.%s"', p_bin_name, v_obj.orig_schema, v_target_name);
END;
$$;

CREATE OR REPLACE FUNCTION recyclebin.purge(p_bin_name text)
RETURNS text
LANGUAGE plpgsql
AS $$
DECLARE
    v_obj recyclebin.objects%ROWTYPE;
BEGIN
    SELECT * INTO v_obj
    FROM recyclebin.objects
    WHERE bin_name = p_bin_name;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Object "%" not found in recyclebin', p_bin_name;
    END IF;

    PERFORM set_config('pg_recyclebin.enabled', 'off', true);
    EXECUTE format('DROP TABLE IF EXISTS recyclebin.%I CASCADE', v_obj.bin_name);
    DELETE FROM recyclebin.objects WHERE id = v_obj.id;

    RETURN format('Purged "%s" (was "%s.%s")', p_bin_name, v_obj.orig_schema, v_obj.orig_name);
END;
$$;

CREATE OR REPLACE FUNCTION recyclebin.purge_all()
RETURNS bigint
LANGUAGE plpgsql
AS $$
DECLARE
    v_rec   record;
    v_count bigint := 0;
BEGIN
    PERFORM set_config('pg_recyclebin.enabled', 'off', true);

    FOR v_rec IN SELECT id, bin_name FROM recyclebin.objects ORDER BY id LOOP
        EXECUTE format('DROP TABLE IF EXISTS recyclebin.%I CASCADE', v_rec.bin_name);
        DELETE FROM recyclebin.objects WHERE id = v_rec.id;
        v_count := v_count + 1;
    END LOOP;

    RETURN v_count;
END;
$$;

CREATE OR REPLACE FUNCTION recyclebin.purge_older_than(p_age interval)
RETURNS bigint
LANGUAGE plpgsql
AS $$
DECLARE
    v_rec   record;
    v_count bigint := 0;
BEGIN
    PERFORM set_config('pg_recyclebin.enabled', 'off', true);

    FOR v_rec IN
        SELECT id, bin_name
        FROM recyclebin.objects
        WHERE dropped_at < now() - p_age
        ORDER BY id
    LOOP
        EXECUTE format('DROP TABLE IF EXISTS recyclebin.%I CASCADE', v_rec.bin_name);
        DELETE FROM recyclebin.objects WHERE id = v_rec.id;
        v_count := v_count + 1;
    END LOOP;

    RETURN v_count;
END;
$$;
