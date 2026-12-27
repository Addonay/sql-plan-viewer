# Three classic slow queries

These are the guided examples in the app. Each has a slow version and a fixed
one, and each runs on a freshly generated demo database, so the numbers below
are the ones you will see. "Row touches" is the executor's count of work; the
planner's cost predicts the same unit (the README says exactly what counts).

## 1. Bad join order (northwind.db)

```sql
SELECT o.order_id, d.product_id, d.quantity
FROM order_details d
JOIN orders o USING (order_id)
JOIN customers c USING (customer_id)
WHERE c.country = 'Germany';
```

The statistics on `customers` were taken when the table held its first 400
rows, and those early customers were almost all German. The table has since
grown to 40,000 rows, so the planner expects 37,800 German customers. Only
1,312 match.

| | Plan | Germany estimate | Row touches |
|---|---|---|---|
| Slow | customers hash-joined with all 30,000 orders, then all 120,130 items | 37,800 (28.8× high) | 381,744 |
| `ANALYZE customers;` first | customers → index into orders → index into order_details | 1,312 (exact) | 71,141 |

Believing that most orders belong to German customers, the planner sees no point
in looking orders up one at a time: hashing everything looks cheaper. Fresh
statistics make the filter selective again, and the plan becomes two index
nested loops that touch 926 orders and 3,697 items. That is 81% fewer row
touches for the same 3,697 rows.

## 2. A hidden index (hospital.db)

```sql
SELECT p.last_name, d.specialty
FROM admissions a
JOIN patients p USING (patient_id)
JOIN doctors d ON d.doctor_id = a.attending_doctor_id
WHERE strftime('%Y', a.admission_date) = '2018';
```

`admission_date` has an index and a histogram, but the planner can't see
through `strftime`. It reads all 17,000 admissions and has to guess the
selectivity, so it expects 85 rows where 1,327 match (15.6× low).

Writing the same condition as a range on the column itself fixes both problems:

```sql
WHERE a.admission_date >= '2018-01-01'
  AND a.admission_date <  '2019-01-01'
```

The planner now scans just that range of the `admission_date` index, and the
histogram puts the estimate at 1,360. Row touches drop from 31,678 to 19,990
(37% fewer). Each fetch through an index costs 4 row touches, against 1 for a
row read in sequence, which is why the saving is smaller than the 17,000 to
1,327 drop in rows read.

## 3. Duplicate rows (northwind.db)

```sql
SELECT DISTINCT o.order_id
FROM orders o
JOIN order_details d USING (order_id)
WHERE d.quantity > 0;
```

The question is "which orders have an item?", one row per order. The join
answers a different question, one row per item, and produces 120,130 rows that
`DISTINCT` then has to cut back to 30,000.

```sql
SELECT o.order_id
FROM orders o
WHERE EXISTS (
  SELECT 1 FROM order_details d
  WHERE d.order_id = o.order_id AND d.quantity > 0
);
```

`EXISTS` is planned as a semi join: for each order, one probe of the
`order_details_order_id` index, stopping at the first qualifying item. Nothing
is duplicated, so nothing needs removing. Row touches fall from 690,650 to
300,000 (57% fewer). `NOT EXISTS` is planned the same way, as an anti join.
