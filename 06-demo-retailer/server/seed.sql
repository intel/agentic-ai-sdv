-- Copyright (C) 2026 Intel Corporation
-- SPDX-License-Identifier: MIT

-- Reference data for the EdgeMart demo (categories, products, customers).
-- Transactions are synthesized at first boot by db.js so the agent has recent
-- sales to query. Safe to re-run: every INSERT is guarded by NOT EXISTS.

INSERT INTO categories (name, description)
SELECT v.name, v.description FROM (
    SELECT 'Produce'        AS name, 'Fresh fruits and vegetables'      AS description UNION ALL
    SELECT 'Dairy',               'Milk, cheese, yogurt, and eggs'       UNION ALL
    SELECT 'Bakery',              'Bread, pastries, and baked goods'     UNION ALL
    SELECT 'Meat & Seafood',      'Fresh and frozen meats'               UNION ALL
    SELECT 'Beverages',           'Drinks and juices'                    UNION ALL
    SELECT 'Snacks',              'Chips, cookies, and candy'            UNION ALL
    SELECT 'Frozen',              'Frozen meals and desserts'            UNION ALL
    SELECT 'Household',           'Cleaning and household items'
) v
WHERE NOT EXISTS (SELECT 1 FROM categories c WHERE c.name = v.name);

INSERT INTO products (name, sku, barcode, category_id, price, cost, stock_quantity, unit)
SELECT v.name, v.sku, v.barcode,
       (SELECT id FROM categories WHERE name = v.category),
       v.price, v.cost, v.stock_quantity, v.unit
FROM (
    SELECT 'Banana'              AS name, 'PRD-001' AS sku, '4011'          AS barcode, 'Produce'        AS category, 0.59 AS price, 0.25 AS cost, 200 AS stock_quantity, 'each' AS unit UNION ALL
    SELECT 'Apple - Gala',            'PRD-002', '4135',          'Produce',        1.29, 0.65, 150, 'lb'   UNION ALL
    SELECT 'Orange',                  'PRD-003', '4012',          'Produce',        0.89, 0.40, 180, 'each' UNION ALL
    SELECT 'Tomato',                  'PRD-004', '4664',          'Produce',        2.49, 1.20, 100, 'lb'   UNION ALL
    SELECT 'Whole Milk 1 Gal',        'PRD-005', '0011110000101', 'Dairy',          3.99, 2.50,  80, 'each' UNION ALL
    SELECT 'Cheddar Cheese',          'PRD-006', '0011110000201', 'Dairy',          4.49, 2.80,  60, 'each' UNION ALL
    SELECT 'Greek Yogurt',            'PRD-007', '0011110000301', 'Dairy',          1.29, 0.70, 120, 'each' UNION ALL
    SELECT 'Large Eggs (12ct)',       'PRD-008', '0011110000401', 'Dairy',          3.49, 2.00,  90, 'each' UNION ALL
    SELECT 'White Bread',             'PRD-009', '0011110000501', 'Bakery',         2.99, 1.50,  70, 'each' UNION ALL
    SELECT 'Croissant',               'PRD-010', '0011110000601', 'Bakery',         1.99, 0.90,  50, 'each' UNION ALL
    SELECT 'Chicken Breast',          'PRD-011', '0011110000701', 'Meat & Seafood', 8.99, 5.50,  40, 'lb'   UNION ALL
    SELECT 'Ground Beef',             'PRD-012', '0011110000801', 'Meat & Seafood', 6.99, 4.00,  45, 'lb'   UNION ALL
    SELECT 'Cola 2L',                 'PRD-013', '0011110000901', 'Beverages',      2.49, 1.20, 100, 'each' UNION ALL
    SELECT 'Orange Juice',            'PRD-014', '0011110001001', 'Beverages',      4.99, 3.00,  60, 'each' UNION ALL
    SELECT 'Bottled Water (24pk)',    'PRD-015', '0011110001101', 'Beverages',      5.99, 3.50,  75, 'each' UNION ALL
    SELECT 'Potato Chips',            'PRD-016', '0011110001201', 'Snacks',         3.99, 2.00,  90, 'each' UNION ALL
    SELECT 'Chocolate Bar',           'PRD-017', '0011110001301', 'Snacks',         1.49, 0.70, 200, 'each' UNION ALL
    SELECT 'Frozen Pizza',            'PRD-018', '0011110001401', 'Frozen',         6.99, 3.50,  50, 'each' UNION ALL
    SELECT 'Ice Cream',               'PRD-019', '0011110001501', 'Frozen',         5.49, 3.00,  40, 'each' UNION ALL
    SELECT 'Paper Towels',            'PRD-020', '0011110001601', 'Household',      7.99, 4.50,  60, 'each'
) v
WHERE NOT EXISTS (SELECT 1 FROM products p WHERE p.sku = v.sku);

INSERT INTO customers (name, email, phone, loyalty_points)
SELECT v.name, v.email, v.phone, v.loyalty_points FROM (
    SELECT 'Alice Johnson' AS name, 'alice@example.com'   AS email, '555-0101' AS phone, 120 AS loyalty_points UNION ALL
    SELECT 'Bob Martinez',       'bob@example.com',    '555-0102',  80  UNION ALL
    SELECT 'Carol Nguyen',       'carol@example.com',  '555-0103', 210  UNION ALL
    SELECT 'David Patel',        'david@example.com',  '555-0104',  45  UNION ALL
    SELECT 'Emma Wilson',        'emma@example.com',   '555-0105', 160
) v
WHERE NOT EXISTS (SELECT 1 FROM customers c WHERE c.email = v.email);
