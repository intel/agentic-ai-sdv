// Copyright (C) 2026 Intel Corporation
// SPDX-License-Identifier: MIT

// EdgeMart demo web server: serves the POS UI, a small POS REST API over
// SQLite, and a streaming chat proxy to the Hermes agent gateway. One process,
// loopback-only, no build step.

const path = require('path');
// Load the demo .env (repo-root) then a server-local .env, without clobbering
// anything the launcher already exported.
require('dotenv').config({ path: path.join(__dirname, '..', '.env') });
require('dotenv').config({ path: path.join(__dirname, '.env') });

const express = require('express');
const db = require('./db');

const PORT = Number(process.env.PORT || 3000);
const HOST = process.env.HOST || '127.0.0.1';
const HERMES_GATEWAY_URL = (process.env.HERMES_GATEWAY_URL || 'http://127.0.0.1:3001').replace(/\/$/, '');
const HERMES_API_KEY = process.env.HERMES_API_KEY || '';

db.open(); // initialize + seed on boot

const app = express();
app.use(express.json({ limit: '1mb' }));
app.use(express.static(path.join(__dirname, '..', 'public')));

// ---- POS REST -------------------------------------------------------------

app.get('/api/health', (req, res) => {
  res.json({ status: 'ok', db: path.basename(db.DB_PATH), timestamp: new Date().toISOString() });
});

app.get('/api/categories', (req, res) => res.json(db.listCategories()));
app.get('/api/products', (req, res) => res.json(db.listProducts()));

app.get('/api/sales/summary', (req, res) => {
  const days = req.query.days != null ? Number(req.query.days) : 0;
  res.json(db.getSalesSummary(days));
});

app.get('/api/transactions', (req, res) => {
  const limit = req.query.limit != null ? Number(req.query.limit) : 50;
  res.json(db.listTransactions({ limit }));
});

app.post('/api/checkout', (req, res) => {
  try {
    res.json(db.createTransaction(req.body?.items));
  } catch (err) {
    res.status(400).json({ error: err.message });
  }
});

// ---- Chat proxy to the Hermes gateway (SSE) -------------------------------

function systemPrompt() {
  const today = new Date().toISOString().slice(0, 10);
  return (
    'You are the operations assistant for EdgeMart Grocery. You have tools to ' +
    'query sales, products, categories, and customers. Be concise and helpful. ' +
    `Today's date is ${today}. For anything about "today" or "the day", call ` +
    'get_sales_summary with days=0 — never ask the user to supply a date for today.'
  );
}

app.post('/api/chat', async (req, res) => {
  const { message, history } = req.body || {};
  if (!message || typeof message !== 'string' || !message.trim()) {
    return res.status(400).json({ error: 'message is required' });
  }
  if (message.length > 10000) {
    return res.status(400).json({ error: 'message too long (max 10000 chars)' });
  }
  if (!HERMES_API_KEY) {
    return res.status(503).json({ error: 'HERMES_API_KEY is not configured on the server' });
  }

  res.setHeader('Content-Type', 'text/event-stream');
  res.setHeader('Cache-Control', 'no-cache');
  res.setHeader('Connection', 'keep-alive');
  res.setHeader('X-Accel-Buffering', 'no');

  const keepAlive = setInterval(() => {
    if (!res.writableEnded) res.write(': keepalive\n\n');
  }, 5000);

  const controller = new AbortController();
  res.on('close', () => {
    if (!res.writableEnded) controller.abort();
    clearInterval(keepAlive);
  });

  const timeout = setTimeout(() => controller.abort(), 300000); // 5 min cap

  const messages = [{ role: 'system', content: systemPrompt() }];
  if (Array.isArray(history)) {
    for (const m of history) {
      if (m && typeof m.content === 'string' && (m.role === 'user' || m.role === 'assistant')) {
        messages.push({ role: m.role, content: m.content });
      }
    }
  }
  messages.push({ role: 'user', content: message.trim() });

  try {
    const upstream = await fetch(`${HERMES_GATEWAY_URL}/v1/chat/completions`, {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        Authorization: `Bearer ${HERMES_API_KEY}`,
      },
      signal: controller.signal,
      body: JSON.stringify({ messages, stream: true }),
    });

    if (!upstream.ok) {
      const errText = await upstream.text();
      res.write(`data: ${JSON.stringify({ type: 'error', content: `Hermes gateway ${upstream.status}: ${errText}` })}\n\n`);
      res.write('data: [DONE]\n\n');
      return res.end();
    }

    const reader = upstream.body.getReader();
    const decoder = new TextDecoder();
    while (true) {
      let chunk;
      try {
        chunk = await reader.read();
      } catch (readErr) {
        res.write(`data: ${JSON.stringify({ type: 'error', content: `stream interrupted: ${readErr.message}` })}\n\n`);
        break;
      }
      if (chunk.done) break;
      for (const line of decoder.decode(chunk.value, { stream: true }).split('\n')) {
        if (!line.startsWith('data: ')) continue;
        const data = line.slice(6);
        if (data === '[DONE]') { res.write('data: [DONE]\n\n'); continue; }
        try {
          const parsed = JSON.parse(data);
          const delta = parsed.choices?.[0]?.delta;
          if (delta?.content) {
            res.write(`data: ${JSON.stringify({ type: 'content', content: delta.content })}\n\n`);
          }
          if (delta?.tool_calls) {
            res.write(`data: ${JSON.stringify({ type: 'tool_call', content: delta.tool_calls })}\n\n`);
          }
          if (parsed.error || parsed.choices?.[0]?.finish_reason === 'error') {
            const msg = parsed.error?.message || parsed.choices?.[0]?.message?.content || 'Hermes agent error';
            res.write(`data: ${JSON.stringify({ type: 'error', content: msg })}\n\n`);
          }
        } catch {
          res.write(`data: ${JSON.stringify({ type: 'content', content: data })}\n\n`);
        }
      }
    }
    if (!res.writableEnded) { res.write('data: [DONE]\n\n'); res.end(); }
  } catch (err) {
    if (!res.writableEnded) {
      res.write(`data: ${JSON.stringify({ type: 'error', content: `connection failed: ${err.message}. Is the Hermes gateway running at ${HERMES_GATEWAY_URL}?` })}\n\n`);
      res.write('data: [DONE]\n\n');
      res.end();
    }
  } finally {
    clearInterval(keepAlive);
    clearTimeout(timeout);
  }
});

app.use((err, req, res, next) => {
  console.error(err.stack || err);
  res.status(500).json({ error: 'internal server error' });
});

if (require.main === module) {
  app.listen(PORT, HOST, () => {
    console.log(`EdgeMart demo server at http://${HOST}:${PORT}  (gateway: ${HERMES_GATEWAY_URL})`);
  });
}

module.exports = app;
