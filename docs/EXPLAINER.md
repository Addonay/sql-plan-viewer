# Three classic slow queries

Each of these runs on the sample shop database that the app loads: 3,000
customers, 400 products, 30,000 orders and 90,386 order items, generated with a
fixed seed so the numbers below are the ones you will see. "Work" is the
executor's count of row touches; "cost" is the planner's prediction of the same
thing (see the README for exactly what counts).

All three can be loaded from the "Three slow queries" section of the app.

## 1. The join order that touches 13 times more rows

```sql
SELECT COUNT(*)
FROM order_items oi
JOIN orders o    ON oi.order_id = o.id
JOIN customers c ON o.customer_id = c.id
JOIN products p  ON p.id = oi.product_id
WHERE c.country = 'Ghana' AND p.category = 'Phones';
```

| | Plan | Work |
|---|---|---|
| `SET join_reorder = off` | order_items ⋈ orders ⋈ customers ⋈ products, all hash joins | 443,001 |
| `SET join_reorder = on` | customers → index into orders → index into order_items, hash with products | 33,189 |

In written order, the first join pairs all 90,386 order items with all 30,000
orders before any filter applies, and the 90,386-row result is carried through
two more hash joins only to be thrown away.

With reordering on, the planner runs dynamic programming over every subset of
the four tables (110 candidate plans). Starting from the 290 Ghanaian customers,
each step probes an index with a few hundred keys. The Join search tab lists the
cheapest plan for each subset; the final plan is built from the best smaller
ones.

## 2. The function that hides an index

```sql
-- slow
SELECT o.id, o.order_date, o.total
FROM customers c JOIN orders o ON o.customer_id = c.id
WHERE LOWER(c.email) = 'pendo.hassan1203@example.com';

-- fast
... WHERE c.email = 'pendo.hassan1203@example.com';
```

| | Customers access | Work |
|---|---|---|
| `LOWER(c.email) = …` | Seq Scan, 3,000 rows lower-cased | 3,017 |
| `c.email = …` | Index Scan on `customers_email`, 1 row | 21 |

The index is on `email`, not on `LOWER(email)`, so it can't answer a test on the
expression. The estimate suffers as well: there are no statistics for an
expression, so the planner falls back to a fixed 0.5% guess (15 customers, then
150 orders) where the truth is 1 customer and 7 orders. Real databases fix both
with an index on the expression. Here the emails are already stored in lower
case, so the fix is to compare the column.

## 3. Correlated columns that fool the estimator

```sql
SELECT p.category, COUNT(*)
FROM customers c
JOIN orders o       ON o.customer_id = c.id
JOIN order_items oi ON oi.order_id = o.id
JOIN products p     ON p.id = oi.product_id
WHERE c.city = 'Nairobi' AND c.country = 'Kenya'
  AND c.currency = 'KES' AND c.region = 'East Africa'
GROUP BY p.category;
```

| | Customers estimate | Join into products | Work |
|---|---|---|---|
| Independence assumed | 16 (actual 393) | Index Nested Loop, 11,043 probes | 84,933 |
| `CREATE STATISTICS ON customers (city, country, currency, region)` | 393 (exact) | Hash Join | 64,047 |

Each predicate alone is estimated well: 13% of customers live in Nairobi and 27%
are in Kenya. Multiplying four such fractions assumes the columns are unrelated,
but the city decides the other three, so the estimate is 25 times too low.

That error flows up the tree. Every join above the scan inherits it: the planner
expects about 476 order items to reach `products`, so probing its primary key
per row looks cheap. 11,043 arrive, and the probes cost 44,172 touches.

`CREATE STATISTICS` measures functional dependencies between the listed columns
(here city → country has degree 1.0). The estimator then uses PostgreSQL's
dependency formula, `P(a, b) = P(a) · (d + (1 − d) · P(b))`, instead of plain
multiplication. The estimate becomes exact and the planner switches to a hash
join on the 400-row products table.
