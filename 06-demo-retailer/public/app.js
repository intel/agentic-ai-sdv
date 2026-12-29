// Copyright (C) 2026 Intel Corporation
// SPDX-License-Identifier: MIT

// Minimal POS + agent chat. No framework, no build step.

const $ = (sel) => document.querySelector(sel);
const money = (n) => `$${Number(n || 0).toFixed(2)}`;

const cart = new Map(); // product_id -> { product, qty }

// ---- POS ------------------------------------------------------------------

async function loadProducts() {
  const grid = $('#products');
  try {
    const products = await (await fetch('/api/products')).json();
    grid.removeAttribute('aria-busy');
    grid.innerHTML = '';
    for (const p of products) {
      const el = document.createElement('button');
      el.className = 'product';
      el.innerHTML = `<div class="name">${escapeHtml(p.name)}</div>` +
        `<div class="meta">${escapeHtml(p.category_name || '')} · ${escapeHtml(p.sku)}</div>` +
        `<div class="price">${money(p.price)}</div>`;
      el.addEventListener('click', () => addToCart(p));
      grid.appendChild(el);
    }
  } catch (err) {
    grid.textContent = `Failed to load products: ${err.message}`;
  }
}

function addToCart(p) {
  const entry = cart.get(p.id) || { product: p, qty: 0 };
  entry.qty += 1;
  cart.set(p.id, entry);
  renderCart();
}

function removeFromCart(id) {
  cart.delete(id);
  renderCart();
}

function renderCart() {
  const list = $('#cart-items');
  list.innerHTML = '';
  let subtotal = 0;
  for (const [id, { product, qty }] of cart) {
    subtotal += product.price * qty;
    const li = document.createElement('li');
    li.innerHTML = `<span><span class="qty">${qty}×</span> ${escapeHtml(product.name)}</span>` +
      `<span>${money(product.price * qty)} <button title="remove">×</button></span>`;
    li.querySelector('button').addEventListener('click', () => removeFromCart(id));
    list.appendChild(li);
  }
  const total = subtotal * 1.08;
  $('#cart-total').textContent = money(total);
  $('#checkout').disabled = cart.size === 0;
}

async function checkout() {
  const items = [...cart.values()].map(({ product, qty }) => ({ product_id: product.id, quantity: qty }));
  const btn = $('#checkout');
  const msg = $('#checkout-msg');
  btn.disabled = true;
  msg.textContent = 'Recording sale…';
  try {
    const res = await fetch('/api/checkout', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ items }),
    });
    const data = await res.json();
    if (!res.ok) throw new Error(data.error || 'checkout failed');
    msg.textContent = `Sale ${data.transaction_number} recorded — ${money(data.total)}`;
    cart.clear();
    renderCart();
    loadTodaySales();
    loadProducts();
    if (!$('#panel-transactions').hidden) loadTransactions();
  } catch (err) {
    msg.textContent = `Error: ${err.message}`;
    btn.disabled = false;
  }
}

async function loadTodaySales() {
  try {
    const s = await (await fetch('/api/sales/summary?days=0')).json();
    $('#today-sales').textContent = `today: ${money(s.total_revenue)} · ${s.total_transactions} txns`;
  } catch { /* non-fatal */ }
}

// ---- Tabs -----------------------------------------------------------------

function selectTab(name) {
  for (const tab of document.querySelectorAll('.tab')) {
    const active = tab.dataset.tab === name;
    tab.classList.toggle('active', active);
    tab.setAttribute('aria-selected', String(active));
  }
  for (const panel of document.querySelectorAll('.tab-panel')) {
    panel.hidden = panel.id !== `panel-${name}`;
    panel.classList.toggle('active', panel.id === `panel-${name}`);
  }
  if (name === 'transactions') loadTransactions();
}

// ---- Transactions history -------------------------------------------------

function fmtTime(s) {
  // stored as "YYYY-MM-DD HH:MM:SS" (local); show a compact date + time
  if (!s) return '';
  const [d, t = ''] = String(s).split(' ');
  return `${d} ${t.slice(0, 5)}`;
}

async function loadTransactions() {
  const body = $('#history-body');
  body.innerHTML = '<tr><td colspan="7" class="muted">Loading…</td></tr>';
  try {
    const rows = await (await fetch('/api/transactions?limit=100')).json();
    if (!rows.length) {
      body.innerHTML = '<tr><td colspan="7" class="muted">No transactions yet.</td></tr>';
      return;
    }
    body.innerHTML = '';
    for (const r of rows) {
      const tr = document.createElement('tr');
      const src = r.source === 'pos' ? 'pos' : 'seed';
      tr.innerHTML =
        `<td>${escapeHtml(fmtTime(r.created_at))}</td>` +
        `<td>${escapeHtml(r.transaction_number)}</td>` +
        `<td>${escapeHtml(r.customer_name || '—')}</td>` +
        `<td><span class="badge ${src}">${src}</span></td>` +
        `<td>${escapeHtml(r.payment_method || '')}</td>` +
        `<td class="num">${r.unit_count}</td>` +
        `<td class="num total">${money(r.total)}</td>`;
      body.appendChild(tr);
    }
  } catch (err) {
    body.innerHTML = `<tr><td colspan="7" class="muted">Failed to load: ${escapeHtml(err.message)}</td></tr>`;
  }
}

// ---- Chat (SSE stream from /api/chat) -------------------------------------

const history = [];

function addMsg(role, text) {
  const el = document.createElement('div');
  el.className = `msg ${role}`;
  el.textContent = text;
  $('#chat-log').appendChild(el);
  $('#chat-log').scrollTop = $('#chat-log').scrollHeight;
  return el;
}

async function sendChat(message) {
  addMsg('user', message);
  history.push({ role: 'user', content: message });
  const input = $('#chat-input');
  const sendBtn = $('#chat-form button');
  input.value = '';
  input.disabled = sendBtn.disabled = true;

  const bubble = addMsg('assistant', '');
  let answer = '';
  let toolEl = null;

  try {
    const res = await fetch('/api/chat', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ message, history: history.slice(0, -1) }),
    });

    if (!res.ok || !res.body) {
      const data = await res.json().catch(() => ({}));
      bubble.className = 'msg error';
      bubble.textContent = data.error || `request failed (${res.status})`;
      return;
    }

    const reader = res.body.getReader();
    const decoder = new TextDecoder();
    let buffer = '';
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      buffer += decoder.decode(value, { stream: true });
      const parts = buffer.split('\n\n');
      buffer = parts.pop();
      for (const part of parts) {
        const dataLine = part.split('\n').find((l) => l.startsWith('data: '));
        if (!dataLine) continue;
        const payload = dataLine.slice(6);
        if (payload === '[DONE]') continue;
        let evt;
        try { evt = JSON.parse(payload); } catch { continue; }
        if (evt.type === 'content') {
          answer += evt.content;
          bubble.textContent = answer;
        } else if (evt.type === 'tool_call') {
          const names = (evt.content || []).map((t) => t.function?.name).filter(Boolean).join(', ');
          if (names) {
            if (!toolEl) toolEl = addMsg('tool', '');
            toolEl.textContent = `calling tool: ${names}`;
          }
        } else if (evt.type === 'error') {
          bubble.className = 'msg error';
          bubble.textContent = evt.content;
        }
        $('#chat-log').scrollTop = $('#chat-log').scrollHeight;
      }
    }
    if (answer) history.push({ role: 'assistant', content: answer });
    if (!answer && bubble.className === 'msg assistant') bubble.textContent = '(no response)';
  } catch (err) {
    bubble.className = 'msg error';
    bubble.textContent = `connection error: ${err.message}`;
  } finally {
    input.disabled = sendBtn.disabled = false;
    input.focus();
  }
}

function escapeHtml(s) {
  return String(s).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
}

// ---- wire up --------------------------------------------------------------

$('#checkout').addEventListener('click', checkout);
$('#chat-form').addEventListener('submit', (e) => {
  e.preventDefault();
  const msg = $('#chat-input').value.trim();
  if (msg) sendChat(msg);
});

for (const tab of document.querySelectorAll('.tab')) {
  tab.addEventListener('click', () => selectTab(tab.dataset.tab));
}
$('#history-refresh').addEventListener('click', loadTransactions);

loadProducts();
loadTodaySales();
