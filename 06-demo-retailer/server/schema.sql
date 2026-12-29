-- Copyright (C) 2026 Intel Corporation
-- SPDX-License-Identifier: MIT

-- EdgeMart demo schema (SQLite).
-- Ported from the original PostgreSQL grocery schema: UUIDs -> TEXT (hex),
-- TIMESTAMPTZ -> TEXT (ISO-8601), DECIMAL -> REAL, BOOLEAN -> INTEGER. No
-- extensions or triggers; ids are generated with lower(hex(randomblob(16))).

PRAGMA journal_mode = WAL;
PRAGMA foreign_keys = ON;

CREATE TABLE IF NOT EXISTS categories (
    id          TEXT PRIMARY KEY DEFAULT (lower(hex(randomblob(16)))),
    name        TEXT NOT NULL,
    description TEXT,
    created_at  TEXT NOT NULL DEFAULT (datetime('now'))
);

CREATE TABLE IF NOT EXISTS products (
    id             TEXT PRIMARY KEY DEFAULT (lower(hex(randomblob(16)))),
    name           TEXT NOT NULL,
    sku            TEXT UNIQUE NOT NULL,
    barcode        TEXT UNIQUE,
    category_id    TEXT REFERENCES categories(id) ON DELETE SET NULL,
    price          REAL NOT NULL CHECK (price >= 0),
    cost           REAL NOT NULL DEFAULT 0 CHECK (cost >= 0),
    stock_quantity INTEGER NOT NULL DEFAULT 0 CHECK (stock_quantity >= 0),
    unit           TEXT NOT NULL DEFAULT 'each',
    is_active      INTEGER NOT NULL DEFAULT 1,
    created_at     TEXT NOT NULL DEFAULT (datetime('now'))
);

CREATE TABLE IF NOT EXISTS customers (
    id             TEXT PRIMARY KEY DEFAULT (lower(hex(randomblob(16)))),
    name           TEXT,
    email          TEXT UNIQUE,
    phone          TEXT,
    loyalty_points INTEGER NOT NULL DEFAULT 0,
    created_at     TEXT NOT NULL DEFAULT (datetime('now'))
);

CREATE TABLE IF NOT EXISTS transactions (
    id                 TEXT PRIMARY KEY DEFAULT (lower(hex(randomblob(16)))),
    transaction_number TEXT UNIQUE NOT NULL,
    customer_id        TEXT REFERENCES customers(id),
    subtotal           REAL NOT NULL DEFAULT 0,
    tax_amount         REAL NOT NULL DEFAULT 0,
    discount_amount    REAL NOT NULL DEFAULT 0,
    total              REAL NOT NULL DEFAULT 0,
    payment_method     TEXT NOT NULL DEFAULT 'cash',
    status             TEXT NOT NULL DEFAULT 'completed',
    source             TEXT NOT NULL DEFAULT 'pos',   -- 'pos' or 'seed'
    created_at         TEXT NOT NULL DEFAULT (datetime('now'))
);

CREATE TABLE IF NOT EXISTS transaction_items (
    id             TEXT PRIMARY KEY DEFAULT (lower(hex(randomblob(16)))),
    transaction_id TEXT NOT NULL REFERENCES transactions(id) ON DELETE CASCADE,
    product_id     TEXT NOT NULL REFERENCES products(id),
    quantity       INTEGER NOT NULL CHECK (quantity > 0),
    unit_price     REAL NOT NULL,
    discount       REAL NOT NULL DEFAULT 0,
    total          REAL NOT NULL,
    created_at     TEXT NOT NULL DEFAULT (datetime('now'))
);

CREATE INDEX IF NOT EXISTS idx_products_category        ON products(category_id);
CREATE INDEX IF NOT EXISTS idx_products_sku             ON products(sku);
CREATE INDEX IF NOT EXISTS idx_transactions_customer    ON transactions(customer_id);
CREATE INDEX IF NOT EXISTS idx_transactions_created     ON transactions(created_at);
CREATE INDEX IF NOT EXISTS idx_txitems_transaction      ON transaction_items(transaction_id);
CREATE INDEX IF NOT EXISTS idx_txitems_product          ON transaction_items(product_id);
