// Copyright (C) 2026 Intel Corporation
// SPDX-License-Identifier: MIT

// Shared SQLite layer for the EdgeMart demo. Opened by BOTH the web server
// (server.js) and the MCP server (mcp-server.js) against the same file, so the
// agent queries exactly what the POS writes. WAL mode keeps the two processes
// from blocking each other.

const Database = require('better-sqlite3');
const fs = require('fs');
const path = require('path');

const DB_PATH =
  process.env.SQLITE_DB || path.join(__dirname, 'data', 'edgemart.db');

let db;

function open() {
  if (db) return db;
  fs.mkdirSync(path.dirname(DB_PATH), { recursive: true });
  db = new Database(DB_PATH);
  db.pragma('journal_mode = WAL');
  db.pragma('foreign_keys = ON');
  init();
  return db;
}

function init() {
  db.exec(fs.readFileSync(path.join(__dirname, 'schema.sql'), 'utf8'));
  db.exec(fs.readFileSync(path.join(__dirname, 'seed.sql'), 'utf8'));
  const { n } = db.prepare('SELECT COUNT(*) AS n FROM transactions').get();
  if (n === 0) synthesizeTransactions();
}

// Generate ~30 days of plausible sales so the agent has data to pull on first
// boot. Deterministic enough for a demo; POS checkouts append more on top.
function synthesizeTransactions() {
  const products = db.prepare('SELECT id, price FROM products').all();
  const customers = db.prepare('SELECT id FROM customers').all();
  const payments = ['cash', 'card', 'card', 'card', 'mobile'];
  const TAX_RATE = 0.08;

  const insertTx = db.prepare(`
    INSERT INTO transactions
      (transaction_number, customer_id, subtotal, tax_amount, total, payment_method, source, created_at)
    VALUES (@number, @customer_id, @subtotal, @tax, @total, @payment, 'seed', @created_at)`);
  const insertItem = db.prepare(`
    INSERT INTO transaction_items
      (transaction_id, product_id, quantity, unit_price, total, created_at)
    VALUES (@tx, @product, @qty, @price, @total, @created_at)`);

  const rand = (min, max) => min + Math.floor(Math.random() * (max - min + 1));
  const pick = (arr) => arr[Math.floor(Math.random() * arr.length)];

  let seq = 1;
  const run = db.transaction(() => {
    for (let dayOffset = 29; dayOffset >= 0; dayOffset--) {
      const day = new Date();
      day.setDate(day.getDate() - dayOffset);
      const dateStr = day.toISOString().slice(0, 10);
      const txCount = rand(3, 12);

      for (let t = 0; t < txCount; t++) {
        const hh = String(rand(8, 20)).padStart(2, '0');
        const mm = String(rand(0, 59)).padStart(2, '0');
        const createdAt = `${dateStr} ${hh}:${mm}:00`;
        const lineCount = rand(1, 5);
        const lines = [];
        let subtotal = 0;
        for (let l = 0; l < lineCount; l++) {
          const p = pick(products);
          const qty = rand(1, 3);
          const lineTotal = +(p.price * qty).toFixed(2);
          subtotal += lineTotal;
          lines.push({ product: p.id, qty, price: p.price, total: lineTotal });
        }
        subtotal = +subtotal.toFixed(2);
        const tax = +(subtotal * TAX_RATE).toFixed(2);
        const total = +(subtotal + tax).toFixed(2);
        const info = insertTx.run({
          number: `T-${dateStr.replace(/-/g, '')}-${String(seq++).padStart(4, '0')}`,
          customer_id: Math.random() < 0.5 ? pick(customers).id : null,
          subtotal, tax, total,
          payment: pick(payments),
          created_at: createdAt,
        });
        const txId = db.prepare('SELECT id FROM transactions WHERE rowid = ?').get(info.lastInsertRowid).id;
        for (const line of lines) {
          insertItem.run({ tx: txId, product: line.product, qty: line.qty, price: line.price, total: line.total, created_at: createdAt });
        }
      }
    }
  });
  run();
}

// ---------------------------------------------------------------------------
// Query helpers shared by the POS REST API and the MCP tools.
// ---------------------------------------------------------------------------

function listCategories() {
  return open().prepare('SELECT * FROM categories ORDER BY name').all();
}

function listProducts() {
  return open().prepare(`
    SELECT p.*, c.name AS category_name
    FROM products p LEFT JOIN categories c ON p.category_id = c.id
    WHERE p.is_active = 1
    ORDER BY c.name, p.name`).all();
}

function searchProducts({ query, category } = {}) {
  const clauses = ['p.is_active = 1'];
  const params = {};
  if (query) { clauses.push('(p.name LIKE @q OR p.sku LIKE @q OR p.barcode LIKE @q)'); params.q = `%${query}%`; }
  if (category) { clauses.push('c.name LIKE @cat'); params.cat = `%${category}%`; }
  return open().prepare(`
    SELECT p.*, c.name AS category_name
    FROM products p LEFT JOIN categories c ON p.category_id = c.id
    WHERE ${clauses.join(' AND ')}
    ORDER BY p.name LIMIT 50`).all(params);
}

function getProductDetails({ id, sku } = {}) {
  const sql = `SELECT p.*, c.name AS category_name
    FROM products p LEFT JOIN categories c ON p.category_id = c.id WHERE `;
  if (id) return open().prepare(sql + 'p.id = ?').get(id) || null;
  if (sku) return open().prepare(sql + 'p.sku = ?').get(sku) || null;
  return null;
}

// days=0 -> today only; N -> last N days (inclusive of today).
function salesDateClause(days) {
  return days === 0
    ? `date(created_at) = date('now','localtime')`
    : `date(created_at) >= date('now','localtime','-${days} days')`;
}

function getSalesSummary(days = 30) {
  const d = Math.max(0, Math.floor(Number(days)));
  const where = salesDateClause(d);
  const summary = open().prepare(`
    SELECT COUNT(*) AS total_transactions,
           COALESCE(SUM(total), 0)      AS total_revenue,
           COALESCE(SUM(tax_amount), 0) AS total_tax,
           COALESCE(AVG(total), 0)      AS avg_transaction
    FROM transactions WHERE ${where}`).get();
  const topProducts = open().prepare(`
    SELECT p.name, p.sku, SUM(ti.quantity) AS units_sold, ROUND(SUM(ti.total), 2) AS revenue
    FROM transaction_items ti
    JOIN products p ON ti.product_id = p.id
    JOIN transactions t ON ti.transaction_id = t.id
    WHERE ${where.replace(/created_at/g, 't.created_at')}
    GROUP BY p.id ORDER BY revenue DESC LIMIT 5`).all();
  const byCategory = open().prepare(`
    SELECT c.name AS category, ROUND(SUM(ti.total), 2) AS revenue, SUM(ti.quantity) AS units_sold
    FROM transaction_items ti
    JOIN products p ON ti.product_id = p.id
    JOIN categories c ON p.category_id = c.id
    JOIN transactions t ON ti.transaction_id = t.id
    WHERE ${where.replace(/created_at/g, 't.created_at')}
    GROUP BY c.name ORDER BY revenue DESC`).all();
  return { period_days: d, ...summary, top_products: topProducts, by_category: byCategory };
}

function getSalesByDate(days = 30) {
  const d = Math.max(0, Math.floor(Number(days)));
  return open().prepare(`
    SELECT date(created_at) AS date, COUNT(*) AS transactions, ROUND(SUM(total), 2) AS revenue
    FROM transactions
    WHERE date(created_at) >= date('now','localtime','-${d} days')
    GROUP BY date(created_at) ORDER BY date DESC`).all();
}

function getTopCustomers({ limit = 10, days = 30 } = {}) {
  const d = Math.max(0, Math.floor(Number(days)));
  const l = Math.max(1, Math.floor(Number(limit)));
  return open().prepare(`
    SELECT c.id, c.name, c.email, c.loyalty_points,
           COUNT(t.id) AS transaction_count,
           ROUND(COALESCE(SUM(t.total), 0), 2) AS total_spent
    FROM customers c
    JOIN transactions t ON t.customer_id = c.id
    WHERE date(t.created_at) >= date('now','localtime','-${d} days')
    GROUP BY c.id ORDER BY total_spent DESC LIMIT ?`).all(l);
}

// Recent transactions (newest first) with a rolled-up item/unit count, for the
// POS "Transactions" tab.
function listTransactions({ limit = 50 } = {}) {
  const l = Math.max(1, Math.min(500, Math.floor(Number(limit) || 50)));
  return open().prepare(`
    SELECT t.id, t.transaction_number, t.subtotal, t.tax_amount, t.total,
           t.payment_method, t.source, t.created_at,
           COUNT(ti.id)                   AS line_count,
           COALESCE(SUM(ti.quantity), 0)  AS unit_count,
           cu.name                        AS customer_name
    FROM transactions t
    LEFT JOIN transaction_items ti ON ti.transaction_id = t.id
    LEFT JOIN customers cu ON cu.id = t.customer_id
    GROUP BY t.id
    ORDER BY t.rowid DESC
    LIMIT ?`).all(l);
}

function getSchema() {
  return open().prepare(`
    SELECT name, sql FROM sqlite_master
    WHERE type = 'table' AND name NOT LIKE 'sqlite_%'
    ORDER BY name`).all();
}

// SELECT-only guard, mirrors the original run_query tool.
function runSelect(sql) {
  const s = String(sql || '').trim();
  if (!/^SELECT\s/i.test(s)) return { error: 'Only SELECT queries are allowed' };
  if (/;\s*\S/.test(s.replace(/;\s*$/, ''))) return { error: 'Only a single SELECT statement is allowed' };
  if (/\b(DROP|DELETE|INSERT|UPDATE|ALTER|CREATE|TRUNCATE|ATTACH|PRAGMA)\b/i.test(s)) {
    return { error: 'Only read-only SELECT queries are allowed' };
  }
  const rows = open().prepare(s).all();
  return { rows: rows.slice(0, 100), row_count: rows.length };
}

// POS checkout: record a sale. items = [{ product_id, quantity }].
function createTransaction(items) {
  if (!Array.isArray(items) || items.length === 0) {
    throw new Error('items array is required');
  }
  const database = open();
  const getProduct = database.prepare('SELECT id, price, stock_quantity FROM products WHERE id = ?');
  const TAX_RATE = 0.08;
  const now = new Date();
  const createdAt = now.toISOString().slice(0, 19).replace('T', ' ');
  const number = `T-${createdAt.slice(0, 10).replace(/-/g, '')}-${now.getTime().toString().slice(-5)}`;

  const insertTx = database.prepare(`
    INSERT INTO transactions (transaction_number, subtotal, tax_amount, total, payment_method, source, created_at)
    VALUES (@number, @subtotal, @tax, @total, 'cash', 'pos', @created_at)`);
  const insertItem = database.prepare(`
    INSERT INTO transaction_items (transaction_id, product_id, quantity, unit_price, total, created_at)
    VALUES (@tx, @product, @qty, @price, @total, @created_at)`);
  const decStock = database.prepare(
    'UPDATE products SET stock_quantity = MAX(0, stock_quantity - @qty) WHERE id = @product');

  const run = database.transaction(() => {
    let subtotal = 0;
    const lines = [];
    for (const item of items) {
      const p = getProduct.get(item.product_id);
      if (!p) throw new Error(`Unknown product_id: ${item.product_id}`);
      const qty = Math.max(1, Math.floor(Number(item.quantity) || 1));
      const lineTotal = +(p.price * qty).toFixed(2);
      subtotal += lineTotal;
      lines.push({ product: p.id, qty, price: p.price, total: lineTotal });
    }
    subtotal = +subtotal.toFixed(2);
    const tax = +(subtotal * TAX_RATE).toFixed(2);
    const total = +(subtotal + tax).toFixed(2);
    const info = insertTx.run({ number, subtotal, tax, total, created_at: createdAt });
    const txId = database.prepare('SELECT id FROM transactions WHERE rowid = ?').get(info.lastInsertRowid).id;
    for (const line of lines) {
      insertItem.run({ tx: txId, product: line.product, qty: line.qty, price: line.price, total: line.total, created_at: createdAt });
      decStock.run({ qty: line.qty, product: line.product });
    }
    return { id: txId, transaction_number: number, subtotal, tax_amount: tax, total, item_count: lines.length };
  });
  return run();
}

module.exports = {
  DB_PATH,
  open,
  listCategories,
  listProducts,
  searchProducts,
  getProductDetails,
  getSalesSummary,
  getSalesByDate,
  getTopCustomers,
  listTransactions,
  getSchema,
  runSelect,
  createTransaction,
};
