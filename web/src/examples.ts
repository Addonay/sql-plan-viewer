import type { Settings } from './types';

export interface Example {
  title: string;
  sql: string;
  settings?: Partial<Settings>;
}

export const DEFAULT_SETTINGS: Settings = {
  join_reorder: true,
  enable_hashjoin: true,
  enable_nestloop: true,
  enable_indexscan: true,
  extended_stats: true,
};

export const EXAMPLES: Example[] = [
  {
    title: 'Revenue by category in Ghana',
    sql: `SELECT p.category, COUNT(*) AS items,
       ROUND(SUM(oi.quantity * oi.unit_price), 2) AS revenue
FROM customers c
JOIN orders o       ON o.customer_id = c.id
JOIN order_items oi ON oi.order_id = o.id
JOIN products p     ON p.id = oi.product_id
WHERE c.country = 'Ghana'
GROUP BY p.category
ORDER BY revenue DESC;`,
  },
  {
    title: 'Top customers by spend',
    sql: `SELECT c.name, c.city, COUNT(*) AS orders, ROUND(SUM(o.total), 2) AS spend
FROM orders o JOIN customers c ON c.id = o.customer_id
WHERE o.status = 'delivered'
GROUP BY c.name, c.city
ORDER BY spend DESC
LIMIT 10;`,
  },
  {
    title: 'One customer by id (index scan)',
    sql: `SELECT * FROM customers WHERE id = 1203;`,
  },
  {
    title: 'Skew: popular vs rare products',
    sql: `-- Product ids are skewed: low ids sell far more.
-- The most-common-value list catches product 1; the histogram handles ranges.
SELECT p.name, COUNT(*) AS sold
FROM order_items oi JOIN products p ON p.id = oi.product_id
WHERE oi.product_id < 5
GROUP BY p.name
ORDER BY sold DESC;`,
  },
  {
    title: 'Five-way join with a self join',
    sql: `SELECT COUNT(*)
FROM orders o1
JOIN orders o2       ON o2.customer_id = o1.customer_id AND o2.id > o1.id
JOIN customers c     ON c.id = o1.customer_id
JOIN order_items oi  ON oi.order_id = o2.id
JOIN products p      ON p.id = oi.product_id
WHERE c.tier = 'gold' AND c.signup_year = 2025 AND p.category = 'Laptops';`,
  },
  {
    title: 'Plan only (EXPLAIN)',
    sql: `EXPLAIN SELECT c.region, COUNT(*)
FROM customers c JOIN orders o ON o.customer_id = c.id
GROUP BY c.region;`,
  },
];

export interface Chapter {
  id: string;
  title: string;
  lede: string;
  slow: Example;
  fast: Example;
  body: string[];
}

export const CHAPTERS: Chapter[] = [
  {
    id: 'join-order',
    title: '1. The join order that touches 13 times more rows',
    lede: 'Same query, same answer. Written order joins the two biggest tables first; the planner starts from the 290 Ghanaian customers instead.',
    slow: {
      title: 'Written order',
      settings: { join_reorder: false },
      sql: `-- join_reorder = off: tables are joined in the order they are written.
SELECT COUNT(*)
FROM order_items oi
JOIN orders o    ON oi.order_id = o.id
JOIN customers c ON o.customer_id = c.id
JOIN products p  ON p.id = oi.product_id
WHERE c.country = 'Ghana' AND p.category = 'Phones';`,
    },
    fast: {
      title: 'Planner picks the order',
      settings: { join_reorder: true },
      sql: `-- join_reorder = on: dynamic programming over every subset of tables.
SELECT COUNT(*)
FROM order_items oi
JOIN orders o    ON oi.order_id = o.id
JOIN customers c ON o.customer_id = c.id
JOIN products p  ON p.id = oi.product_id
WHERE c.country = 'Ghana' AND p.category = 'Phones';`,
    },
    body: [
      'In written order, the first join pairs all 90,000 order items with all 30,000 orders before a single filter applies. Every row after that is carried through two more hash joins, only to be thrown away at the end.',
      'With reordering on, the planner considers every subset of the four tables. Starting from the filtered customers, each step probes an index with a few hundred keys, and the work drops from about 440,000 row touches to about 33,000.',
      'Look at the Join search tab: each line is the cheapest plan the planner found for that subset of tables. Its final pick is just the cheapest plan for the full set.',
    ],
  },
  {
    id: 'non-sargable',
    title: '2. The function that hides an index',
    lede: 'Wrapping an indexed column in a function forces a full scan of customers (3,017 row touches instead of 21), and leaves the estimator guessing.',
    slow: {
      title: 'LOWER(email) = ...',
      sql: `-- The index is on email, not on LOWER(email), so it can't be used.
SELECT o.id, o.order_date, o.total
FROM customers c JOIN orders o ON o.customer_id = c.id
WHERE LOWER(c.email) = 'pendo.hassan1203@example.com';`,
    },
    fast: {
      title: 'email = ...',
      sql: `-- Emails are stored lower-case already: compare the column itself.
SELECT o.id, o.order_date, o.total
FROM customers c JOIN orders o ON o.customer_id = c.id
WHERE c.email = 'pendo.hassan1203@example.com';`,
    },
    body: [
      'customers has an index on email. A test of the column against a constant can probe that index: 3 touches for the probe and one per match.',
      'LOWER(email) is a different expression. The index knows nothing about it, so every one of the 3,000 customers is read and lower-cased.',
      'The estimate suffers too. There are no statistics for an expression, so the planner falls back to a fixed guess of 0.5% of rows (15 customers) for the equality. Real databases fix both problems with an index on the expression; here the fix is to compare the column directly.',
    ],
  },
  {
    id: 'correlation',
    title: '3. Correlated columns that fool the estimator',
    lede: 'Nairobi is in Kenya, Kenya uses KES, and all of it is East Africa. The planner multiplies the four selectivities as if they were independent, and guesses 16 customers instead of 393.',
    slow: {
      title: 'Independence assumed',
      sql: `DROP STATISTICS ON customers;
SELECT p.category, COUNT(*)
FROM customers c
JOIN orders o       ON o.customer_id = c.id
JOIN order_items oi ON oi.order_id = o.id
JOIN products p     ON p.id = oi.product_id
WHERE c.city = 'Nairobi' AND c.country = 'Kenya'
  AND c.currency = 'KES' AND c.region = 'East Africa'
GROUP BY p.category;`,
    },
    fast: {
      title: 'With dependency statistics',
      sql: `CREATE STATISTICS ON customers (city, country, currency, region);
SELECT p.category, COUNT(*)
FROM customers c
JOIN orders o       ON o.customer_id = c.id
JOIN order_items oi ON oi.order_id = o.id
JOIN products p     ON p.id = oi.product_id
WHERE c.city = 'Nairobi' AND c.country = 'Kenya'
  AND c.currency = 'KES' AND c.region = 'East Africa'
GROUP BY p.category;`,
    },
    body: [
      'Each predicate alone is estimated well: about 13% of customers live in Nairobi and about a quarter are in Kenya. Multiplying four such fractions assumes the columns are unrelated, which here they are not: the city decides the other three.',
      'The 25x underestimate flows up the tree. Every join above the scan inherits it, so the planner believes about 500 order items will reach the products table and probes its primary key for each one. In fact 11,000 arrive, and the index nested loop does 44,000 touches.',
      'CREATE STATISTICS measures functional dependencies between the columns (city determines country with degree 1.0). The estimator then uses PostgreSQL\u2019s dependency formula instead of plain multiplication, the estimate becomes exact, and the plan switches to a hash join on products.',
    ],
  },
];
