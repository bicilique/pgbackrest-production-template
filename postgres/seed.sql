-- =============================================================================
-- seed.sql  –  Test & Demo Data
-- Generates enough rows to produce meaningful WAL traffic.
-- =============================================================================

-- -------------------------------------------------------
-- 1. Tenants
-- -------------------------------------------------------
INSERT INTO tenants (id, name, slug, plan) VALUES
  ('00000000-0000-0000-0000-000000000001', 'Acme Corporation',      'acme',      'enterprise'),
  ('00000000-0000-0000-0000-000000000002', 'Globex Industries',     'globex',    'pro'),
  ('00000000-0000-0000-0000-000000000003', 'Initech Solutions',     'initech',   'starter'),
  ('00000000-0000-0000-0000-000000000004', 'Umbrella Ltd',          'umbrella',  'free'),
  ('00000000-0000-0000-0000-000000000005', 'Vandelay Enterprises',  'vandelay',  'pro')
ON CONFLICT DO NOTHING;

-- -------------------------------------------------------
-- 2. Admin user (seeded from environment)
-- -------------------------------------------------------
INSERT INTO users (id, tenant_id, username, email, password_hash, salt, role)
VALUES (
    '00000000-0000-0000-0001-000000000001',
    '00000000-0000-0000-0000-000000000001',
    current_setting('app.admin_username',  true),
    current_setting('app.admin_username',  true) || '@acme.example.com',
    current_setting('app.admin_secret',    true),
    current_setting('app.admin_salt',      true),
    'superadmin'
) ON CONFLICT DO NOTHING;

-- -------------------------------------------------------
-- 3. Bulk users  (generates significant WAL)
-- -------------------------------------------------------
DO $$
DECLARE
    t_ids UUID[] := ARRAY[
        '00000000-0000-0000-0000-000000000001',
        '00000000-0000-0000-0000-000000000002',
        '00000000-0000-0000-0000-000000000003',
        '00000000-0000-0000-0000-000000000004',
        '00000000-0000-0000-0000-000000000005'
    ];
    i     INT;
    t_id  UUID;
BEGIN
    FOR i IN 1..500 LOOP
        t_id := t_ids[1 + ((i - 1) % 5)];
        INSERT INTO users (tenant_id, username, email, password_hash, salt, role)
        VALUES (
            t_id,
            'user_' || i || '_t' || (1 + ((i - 1) % 5)),
            'user' || i || '@tenant' || (1 + ((i - 1) % 5)) || '.example.com',
            md5('password' || i),
            md5('salt' || i),
            CASE (i % 4)
                WHEN 0 THEN 'admin'
                WHEN 1 THEN 'member'
                WHEN 2 THEN 'member'
                ELSE        'viewer'
            END
        ) ON CONFLICT DO NOTHING;
    END LOOP;
END;
$$;

-- -------------------------------------------------------
-- 4. Products  (100 per tenant = 500 total)
-- -------------------------------------------------------
DO $$
DECLARE
    t_ids UUID[] := ARRAY[
        '00000000-0000-0000-0000-000000000001',
        '00000000-0000-0000-0000-000000000002',
        '00000000-0000-0000-0000-000000000003',
        '00000000-0000-0000-0000-000000000004',
        '00000000-0000-0000-0000-000000000005'
    ];
    categories TEXT[] := ARRAY['Electronics','Clothing','Food','Furniture','Software','Books','Tools'];
    i          INT;
    t          INT;
BEGIN
    FOR t IN 1..5 LOOP
        FOR i IN 1..100 LOOP
            INSERT INTO products (tenant_id, sku, name, price, stock_qty, category)
            VALUES (
                t_ids[t],
                'SKU-' || t || '-' || LPAD(i::TEXT, 5, '0'),
                'Product ' || i || ' (Tenant ' || t || ')',
                ROUND((RANDOM() * 999 + 1)::NUMERIC, 2),
                (RANDOM() * 1000)::INT,
                categories[1 + (i % array_length(categories, 1))]
            ) ON CONFLICT DO NOTHING;
        END LOOP;
    END LOOP;
END;
$$;

-- -------------------------------------------------------
-- 5. Orders  (200 per tenant = 1000 total)
-- -------------------------------------------------------
DO $$
DECLARE
    t_ids     UUID[] := ARRAY[
        '00000000-0000-0000-0000-000000000001',
        '00000000-0000-0000-0000-000000000002',
        '00000000-0000-0000-0000-000000000003',
        '00000000-0000-0000-0000-000000000004',
        '00000000-0000-0000-0000-000000000005'
    ];
    statuses  TEXT[] := ARRAY['pending','confirmed','shipped','delivered','cancelled'];
    i         INT;
    t         INT;
    v_user_id UUID;
BEGIN
    FOR t IN 1..5 LOOP
        FOR i IN 1..200 LOOP
            SELECT id INTO v_user_id
            FROM   users
            WHERE  tenant_id = t_ids[t]
            ORDER  BY RANDOM()
            LIMIT  1;

            IF v_user_id IS NULL THEN CONTINUE; END IF;

            INSERT INTO orders (tenant_id, user_id, status, currency)
            VALUES (
                t_ids[t],
                v_user_id,
                statuses[1 + (i % array_length(statuses, 1))],
                'USD'
            );
        END LOOP;
    END LOOP;
END;
$$;

-- -------------------------------------------------------
-- 6. Order items  (3-7 items per order)
-- -------------------------------------------------------
DO $$
DECLARE
    rec        RECORD;
    v_prod_id  UUID;
    v_price    NUMERIC(12,2);
    item_count INT;
    j          INT;
BEGIN
    FOR rec IN SELECT id, tenant_id FROM orders LOOP
        item_count := 3 + (RANDOM() * 4)::INT;
        FOR j IN 1..item_count LOOP
            SELECT id, price INTO v_prod_id, v_price
            FROM   products
            WHERE  tenant_id = rec.tenant_id AND is_active = TRUE
            ORDER  BY RANDOM()
            LIMIT  1;

            IF v_prod_id IS NULL THEN CONTINUE; END IF;

            INSERT INTO order_items (order_id, product_id, quantity, unit_price)
            VALUES (
                rec.id,
                v_prod_id,
                1 + (RANDOM() * 9)::INT,
                v_price
            ) ON CONFLICT DO NOTHING;
        END LOOP;
    END LOOP;
END;
$$;

-- -------------------------------------------------------
-- 7. Verify row counts (visible in docker logs)
-- -------------------------------------------------------
DO $$
DECLARE
    r RECORD;
BEGIN
    FOR r IN
        SELECT tablename, n_live_tup
        FROM   pg_stat_user_tables
        ORDER  BY tablename
    LOOP
        RAISE NOTICE 'Table %-30s : % rows', r.tablename, r.n_live_tup;
    END LOOP;
END;
$$;
