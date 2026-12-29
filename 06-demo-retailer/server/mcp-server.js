// Copyright (C) 2026 Intel Corporation
// SPDX-License-Identifier: MIT

// EdgeMart sales MCP server (stdio). Hermes spawns this as a child process and
// exposes these tools to the agent. It reads the SAME SQLite file the POS web
// server writes (set via SQLITE_DB), so the agent sees live sales.

const { Server } = require('@modelcontextprotocol/sdk/server/index.js');
const { StdioServerTransport } = require('@modelcontextprotocol/sdk/server/stdio.js');
const { CallToolRequestSchema, ListToolsRequestSchema } = require('@modelcontextprotocol/sdk/types.js');

const db = require('./db');

const TOOLS = [
  {
    name: 'list_categories',
    description: 'List all product categories',
    inputSchema: { type: 'object', properties: {}, required: [] },
  },
  {
    name: 'search_products',
    description: 'Search products by name, SKU, or barcode, optionally filtered by category',
    inputSchema: {
      type: 'object',
      properties: {
        query: { type: 'string', description: 'Search term for product name, SKU, or barcode' },
        category: { type: 'string', description: 'Category name to filter by' },
      },
    },
  },
  {
    name: 'get_product_details',
    description: 'Get details for a specific product by id or SKU',
    inputSchema: {
      type: 'object',
      properties: {
        id: { type: 'string', description: 'Product id' },
        sku: { type: 'string', description: 'Product SKU' },
      },
    },
  },
  {
    name: 'get_sales_summary',
    description: 'Revenue summary with top products and category breakdown. For anything about today, use days=0 — today\'s date is known server-side, so never ask the user for a date.',
    inputSchema: {
      type: 'object',
      properties: {
        days: { type: 'number', description: 'Days to look back from today (0 = today only). Default 30.' },
      },
    },
  },
  {
    name: 'get_sales_by_date',
    description: 'Daily sales totals (transactions and revenue per day) for trend analysis',
    inputSchema: {
      type: 'object',
      properties: {
        days: { type: 'number', description: 'Days to look back (default 30)' },
      },
    },
  },
  {
    name: 'get_top_customers',
    description: 'Top customers by total spend',
    inputSchema: {
      type: 'object',
      properties: {
        limit: { type: 'number', description: 'Number of customers to return (default 10)' },
        days: { type: 'number', description: 'Days to look back (default 30)' },
      },
    },
  },
  {
    name: 'run_query',
    description: 'Run an ad-hoc read-only SQL query (single SELECT only)',
    inputSchema: {
      type: 'object',
      properties: {
        sql: { type: 'string', description: 'A single SELECT statement' },
      },
      required: ['sql'],
    },
  },
  {
    name: 'get_schema',
    description: 'View the database schema (table definitions)',
    inputSchema: { type: 'object', properties: {}, required: [] },
  },
];

function handleTool(name, args) {
  switch (name) {
    case 'list_categories':    return db.listCategories();
    case 'search_products':    return db.searchProducts(args);
    case 'get_product_details':return db.getProductDetails(args) || { error: 'Product not found' };
    case 'get_sales_summary':  return db.getSalesSummary(args.days != null ? args.days : 30);
    case 'get_sales_by_date':  return db.getSalesByDate(args.days != null ? args.days : 30);
    case 'get_top_customers':  return db.getTopCustomers(args);
    case 'run_query':          return db.runSelect(args.sql);
    case 'get_schema':         return db.getSchema();
    default:                   return { error: `Unknown tool: ${name}` };
  }
}

async function main() {
  db.open();
  const server = new Server(
    { name: 'edgemart-sales-mcp', version: '2.0.0' },
    { capabilities: { tools: {} } }
  );

  server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

  server.setRequestHandler(CallToolRequestSchema, async (request) => {
    const { name, arguments: args } = request.params;
    try {
      const result = handleTool(name, args || {});
      return { content: [{ type: 'text', text: JSON.stringify(result, null, 2) }] };
    } catch (err) {
      return { content: [{ type: 'text', text: `Error: ${err.message}` }], isError: true };
    }
  });

  const transport = new StdioServerTransport();
  await server.connect(transport);
  console.error('[edgemart-sales-mcp] ready');
}

if (require.main === module) {
  main().catch((err) => {
    console.error('[edgemart-sales-mcp] fatal:', err);
    process.exit(1);
  });
}

module.exports = { TOOLS, handleTool };
