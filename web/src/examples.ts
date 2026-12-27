import type { DatabaseName } from './types';

export interface DatabaseInfo {
  name: DatabaseName;
  file: string;
  blurb: string;
}

export const DATABASES: DatabaseInfo[] = [
  { name: 'northwind', file: 'northwind.db', blurb: 'Customers, orders and items' },
  { name: 'hospital', file: 'hospital.db', blurb: 'Patients, admissions and doctors' },
];

export function dbFile(db: DatabaseName): string {
  return DATABASES.find((d) => d.name === db)!.file;
}

/** A slow query, the fix, and what happened in each. The numbers in the text come
 * from the engine itself: every run is deterministic on a freshly loaded database. */
export interface Guided {
  title: string;
  db: DatabaseName;
  slow: string;
  fixed: string;
  slowText: string;
  fixedText: string;
}

const JOIN_ORDER = `SELECT o.order_id, d.product_id,
       d.quantity
FROM order_details d
JOIN orders o USING (order_id)
JOIN customers c USING (customer_id)
WHERE c.country = 'Germany';`;

const HOSPITAL_SELECT = `SELECT p.last_name, d.specialty
FROM admissions a
JOIN patients p USING (patient_id)
JOIN doctors d
  ON d.doctor_id = a.attending_doctor_id`;

export const GUIDED: Guided[] = [
  {
    title: 'Bad join order',
    db: 'northwind',
    slow: JOIN_ORDER,
    fixed: `ANALYZE customers;\n\n${JOIN_ORDER}`,
    slowText:
      'The statistics on customers are from when the table held 400 rows, almost all in Germany. The planner expects 37,800 German customers; 1,312 match. Expecting so many, it reads all 30,000 orders and all 120,130 items instead of looking up the few it needs.',
    fixedText:
      'Fresh statistics put the estimate at exactly 1,312. The planner now starts from those customers, looks up their 926 orders by index, and fetches only the 3,697 items in them.',
  },
  {
    title: 'A hidden index',
    db: 'hospital',
    slow: `${HOSPITAL_SELECT}
WHERE strftime('%Y', a.admission_date)
      = '2018';`,
    fixed: `${HOSPITAL_SELECT}
WHERE a.admission_date >= '2018-01-01'
  AND a.admission_date <  '2019-01-01';`,
    slowText:
      'Extracting the year hides admission_date from its index, and the planner can only guess how many rows match. It expects 85 admissions, finds 1,327, and reads all 17,000 to get them.',
    fixedText:
      'A plain date range can use the admission_date index and its histogram. The planner expects 1,360 admissions, close to the real 1,327, and reads only those.',
  },
  {
    title: 'Duplicate rows',
    db: 'northwind',
    slow: `SELECT DISTINCT o.order_id
FROM orders o
JOIN order_details d USING (order_id)
WHERE d.quantity > 0;`,
    fixed: `SELECT o.order_id
FROM orders o
WHERE EXISTS (
  SELECT 1
  FROM order_details d
  WHERE d.order_id = o.order_id
    AND d.quantity > 0
);`,
    slowText:
      'The query needs one row per order, but the join makes one row per item: 120,130 of them. DISTINCT then throws away 90,130 duplicates to get back to 30,000 orders.',
    fixedText:
      'EXISTS stops at the first qualifying item for each order, so each order comes out once and there is nothing to remove. Every check is a single index lookup.',
  },
];

export interface Query {
  title: string;
  db: DatabaseName;
  sql: string;
}

export const MORE: Query[] = [
  {
    title: 'Revenue by product category',
    db: 'northwind',
    sql: `SELECT p.category, COUNT(*) AS items,
       ROUND(SUM(d.quantity * d.unit_price), 2) AS revenue
FROM order_details d
JOIN products p USING (product_id)
GROUP BY p.category
ORDER BY revenue DESC;`,
  },
  {
    title: 'Customer by email (index lookup)',
    db: 'northwind',
    sql: `SELECT * FROM customers
WHERE email = 'kofi.wekesa3@example.com';`,
  },
  {
    title: 'Same lookup through LOWER()',
    db: 'northwind',
    sql: `-- The index is on email, not LOWER(email),
-- so this reads the whole table.
SELECT * FROM customers
WHERE LOWER(email) = 'kofi.wekesa3@example.com';`,
  },
  {
    title: 'Orders with no large items (anti join)',
    db: 'northwind',
    sql: `SELECT COUNT(*)
FROM orders o
WHERE NOT EXISTS (
  SELECT 1 FROM order_details d
  WHERE d.order_id = o.order_id
    AND d.quantity > 3
);`,
  },
  {
    title: 'Hash joins switched off',
    db: 'northwind',
    sql: `-- Settings work like PostgreSQL's enable_* flags:
-- a switched-off method costs a fortune, so the
-- planner avoids it when it has another way.
SET enable_hashjoin = off;
SELECT COUNT(*)
FROM orders o
JOIN order_details d USING (order_id);`,
  },
  {
    title: 'Plan only (EXPLAIN)',
    db: 'northwind',
    sql: `EXPLAIN SELECT c.region, COUNT(*)
FROM customers c
JOIN orders o USING (customer_id)
GROUP BY c.region;`,
  },
  {
    title: 'Busiest specialties',
    db: 'hospital',
    sql: `SELECT d.specialty, COUNT(*) AS admissions,
       ROUND(AVG(a.days), 1) AS avg_days
FROM admissions a
JOIN doctors d ON d.doctor_id = a.attending_doctor_id
GROUP BY d.specialty
ORDER BY admissions DESC;`,
  },
  {
    title: 'Admissions per year',
    db: 'hospital',
    sql: `SELECT strftime('%Y', admission_date) AS year,
       COUNT(*) AS admissions
FROM admissions
GROUP BY 1
ORDER BY 1;`,
  },
  {
    title: 'One patient\u2019s stays (index lookup)',
    db: 'hospital',
    sql: `SELECT * FROM admissions
WHERE patient_id = 1200;`,
  },
];
