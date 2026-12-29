// Copyright (C) 2026 Intel Corporation
// SPDX-License-Identifier: MIT

// Minimal smoke test: DB seeds, checkout works, MCP exposes the expected
// tools, and the HTTP health endpoint answers. Run with: npm test

const { test, after } = require('node:test');
const assert = require('node:assert');
const os = require('os');
const path = require('path');
const fs = require('fs');

// Point the shared DB layer at a throwaway file before anything opens it.
const TMP_DB = path.join(os.tmpdir(), `edgemart-test-${process.pid}-${Date.now()}.db`);
process.env.SQLITE_DB = TMP_DB;

const db = require('../db');
const { TOOLS } = require('../mcp-server');

after(() => {
  for (const suffix of ['', '-wal', '-shm']) {
    try { fs.unlinkSync(TMP_DB + suffix); } catch { /* ignore */ }
  }
});

test('db seeds reference data and synthesized sales', () => {
  db.open();
  assert.equal(db.listProducts().length, 20, 'expected 20 seeded products');
  assert.ok(db.listCategories().length >= 8, 'expected >= 8 categories');
  const summary = db.getSalesSummary(30);
  assert.ok(summary.total_transactions > 0, 'expected synthesized transactions');
  assert.ok(summary.top_products.length > 0, 'expected top products');
});

test('checkout records a sale', () => {
  const p = db.listProducts()[0];
  const r = db.createTransaction([{ product_id: p.id, quantity: 2 }]);
  assert.ok(r.transaction_number, 'expected a transaction number');
  assert.ok(r.total > 0, 'expected a positive total');
});

test('run_query rejects non-SELECT statements', () => {
  assert.ok(db.runSelect('DELETE FROM products').error, 'DELETE should be rejected');
  assert.ok(Array.isArray(db.runSelect('SELECT COUNT(*) AS n FROM products').rows));
});

test('mcp exposes the expected sales tools', () => {
  const names = TOOLS.map((t) => t.name).sort();
  assert.deepEqual(names, [
    'get_product_details',
    'get_sales_by_date',
    'get_sales_summary',
    'get_schema',
    'get_top_customers',
    'list_categories',
    'run_query',
    'search_products',
  ]);
});

test('GET /api/health returns 200', async () => {
  const app = require('../server');
  const server = app.listen(0, '127.0.0.1');
  await new Promise((resolve) => server.once('listening', resolve));
  try {
    const { port } = server.address();
    const res = await fetch(`http://127.0.0.1:${port}/api/health`);
    assert.equal(res.status, 200);
    const body = await res.json();
    assert.equal(body.status, 'ok');
  } finally {
    server.close();
  }
});
