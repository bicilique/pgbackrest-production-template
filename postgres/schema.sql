-- =============================================================================
-- schema.sql  –  Application Schema
-- 5 tables: tenants, users, products, orders, order_items
-- Demonstrates: FKs, indexes, constraints, triggers, audit columns
-- =============================================================================

-- Enable uuid extension
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";
CREATE EXTENSION IF NOT EXISTS "pg_trgm";   -- trigram full-text search

-- =============================================================================
-- 1. TENANTS  (multi-tenant root)
-- =============================================================================
CREATE TABLE IF NOT EXISTS tenants (
    id            UUID        PRIMARY KEY DEFAULT uuid_generate_v4(),
    name          VARCHAR(120) NOT NULL,
    slug          VARCHAR(60)  NOT NULL,
    plan          VARCHAR(30)  NOT NULL DEFAULT 'free'
                              CHECK (plan IN ('free','starter','pro','enterprise')),
    is_active     BOOLEAN      NOT NULL DEFAULT TRUE,
    created_at    TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
    updated_at    TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
    CONSTRAINT uq_tenants_slug UNIQUE (slug)
);

CREATE INDEX idx_tenants_slug      ON tenants (slug);
CREATE INDEX idx_tenants_is_active ON tenants (is_active);

COMMENT ON TABLE  tenants              IS 'Root multi-tenant entity.';
COMMENT ON COLUMN tenants.slug         IS 'URL-safe unique identifier.';
COMMENT ON COLUMN tenants.plan         IS 'Subscription tier.';

-- =============================================================================
-- 2. USERS
-- =============================================================================
CREATE TABLE IF NOT EXISTS users (
    id              UUID         PRIMARY KEY DEFAULT uuid_generate_v4(),
    tenant_id       UUID         NOT NULL REFERENCES tenants (id) ON DELETE CASCADE,
    username        VARCHAR(60)  NOT NULL,
    email           VARCHAR(254) NOT NULL,
    password_hash   TEXT         NOT NULL,
    salt            TEXT         NOT NULL,
    role            VARCHAR(30)  NOT NULL DEFAULT 'member'
                                 CHECK (role IN ('superadmin','admin','member','viewer')),
    is_active       BOOLEAN      NOT NULL DEFAULT TRUE,
    last_login_at   TIMESTAMPTZ,
    created_at      TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
    updated_at      TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
    CONSTRAINT uq_users_tenant_email    UNIQUE (tenant_id, email),
    CONSTRAINT uq_users_tenant_username UNIQUE (tenant_id, username)
);

CREATE INDEX idx_users_tenant_id  ON users (tenant_id);
CREATE INDEX idx_users_email      ON users (email);
CREATE INDEX idx_users_role       ON users (role);
CREATE INDEX idx_users_is_active  ON users (is_active);
-- Trigram index for username search
CREATE INDEX idx_users_username_trgm ON users USING GIN (username gin_trgm_ops);

COMMENT ON TABLE users IS 'Application users, scoped to a tenant.';

-- =============================================================================
-- 3. PRODUCTS
-- =============================================================================
CREATE TABLE IF NOT EXISTS products (
    id            UUID           PRIMARY KEY DEFAULT uuid_generate_v4(),
    tenant_id     UUID           NOT NULL REFERENCES tenants (id) ON DELETE CASCADE,
    sku           VARCHAR(60)    NOT NULL,
    name          VARCHAR(200)   NOT NULL,
    description   TEXT,
    price         NUMERIC(12,2)  NOT NULL CHECK (price >= 0),
    stock_qty     INTEGER        NOT NULL DEFAULT 0 CHECK (stock_qty >= 0),
    category      VARCHAR(60),
    is_active     BOOLEAN        NOT NULL DEFAULT TRUE,
    created_at    TIMESTAMPTZ    NOT NULL DEFAULT NOW(),
    updated_at    TIMESTAMPTZ    NOT NULL DEFAULT NOW(),
    CONSTRAINT uq_products_tenant_sku UNIQUE (tenant_id, sku)
);

CREATE INDEX idx_products_tenant_id ON products (tenant_id);
CREATE INDEX idx_products_category  ON products (category);
CREATE INDEX idx_products_is_active ON products (is_active);
CREATE INDEX idx_products_name_trgm ON products USING GIN (name gin_trgm_ops);

COMMENT ON TABLE products IS 'Product catalogue, scoped to a tenant.';

-- =============================================================================
-- 4. ORDERS
-- =============================================================================
CREATE TABLE IF NOT EXISTS orders (
    id            UUID          PRIMARY KEY DEFAULT uuid_generate_v4(),
    tenant_id     UUID          NOT NULL REFERENCES tenants (id) ON DELETE CASCADE,
    user_id       UUID          NOT NULL REFERENCES users    (id) ON DELETE RESTRICT,
    status        VARCHAR(30)   NOT NULL DEFAULT 'pending'
                                CHECK (status IN
                                    ('pending','confirmed','shipped','delivered','cancelled','refunded')),
    total_amount  NUMERIC(14,2) NOT NULL DEFAULT 0 CHECK (total_amount >= 0),
    currency      CHAR(3)       NOT NULL DEFAULT 'USD',
    notes         TEXT,
    placed_at     TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
    updated_at    TIMESTAMPTZ   NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_orders_tenant_id ON orders (tenant_id);
CREATE INDEX idx_orders_user_id   ON orders (user_id);
CREATE INDEX idx_orders_status    ON orders (status);
CREATE INDEX idx_orders_placed_at ON orders (placed_at DESC);

COMMENT ON TABLE orders IS 'Customer orders.';

-- =============================================================================
-- 5. ORDER ITEMS
-- =============================================================================
CREATE TABLE IF NOT EXISTS order_items (
    id            UUID           PRIMARY KEY DEFAULT uuid_generate_v4(),
    order_id      UUID           NOT NULL REFERENCES orders   (id) ON DELETE CASCADE,
    product_id    UUID           NOT NULL REFERENCES products (id) ON DELETE RESTRICT,
    quantity      INTEGER        NOT NULL CHECK (quantity > 0),
    unit_price    NUMERIC(12,2)  NOT NULL CHECK (unit_price >= 0),
    line_total    NUMERIC(14,2)  GENERATED ALWAYS AS (quantity * unit_price) STORED,
    created_at    TIMESTAMPTZ    NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_order_items_order_id   ON order_items (order_id);
CREATE INDEX idx_order_items_product_id ON order_items (product_id);

COMMENT ON TABLE order_items IS 'Individual line items within an order.';

-- =============================================================================
-- Trigger: auto-update updated_at
-- =============================================================================
CREATE OR REPLACE FUNCTION set_updated_at()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
    NEW.updated_at = NOW();
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_tenants_updated_at
    BEFORE UPDATE ON tenants
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

CREATE TRIGGER trg_users_updated_at
    BEFORE UPDATE ON users
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

CREATE TRIGGER trg_products_updated_at
    BEFORE UPDATE ON products
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

CREATE TRIGGER trg_orders_updated_at
    BEFORE UPDATE ON orders
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- =============================================================================
-- Trigger: recalculate order total on item changes
-- =============================================================================
CREATE OR REPLACE FUNCTION recalc_order_total()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
    UPDATE orders
    SET    total_amount = (
               SELECT COALESCE(SUM(line_total), 0)
               FROM   order_items
               WHERE  order_id = COALESCE(NEW.order_id, OLD.order_id)
           )
    WHERE  id = COALESCE(NEW.order_id, OLD.order_id);
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_order_items_total
    AFTER INSERT OR UPDATE OR DELETE ON order_items
    FOR EACH ROW EXECUTE FUNCTION recalc_order_total();
