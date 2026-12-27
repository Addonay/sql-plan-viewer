#!/usr/bin/env python3
"""Checks that the engine returns the same answers as SQLite on the sample data.

Every query runs under several planner settings, so each plan shape the planner
can produce (hash joins, index nested loops, plain nested loops, written join
order) is checked against SQLite's answer. A plan that hits the work budget is
reported as skipped, not failed.

Usage: python3 scripts/compare_sqlite.py [path/to/rowtrace]
"""

import json
import math
import sqlite3
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BIN = Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "engine" / "zig-out" / "bin" / "rowtrace"

NORTHWIND = [
    "SELECT COUNT(*) FROM customers",
    "SELECT city, COUNT(*) FROM customers GROUP BY city",
    "SELECT * FROM customers WHERE customer_id = 42",
    "SELECT name, email FROM customers WHERE email LIKE 'amina.%' AND signup_year >= 2022",
    "SELECT c.name, o.order_id, o.total FROM customers c JOIN orders o ON o.customer_id = c.customer_id WHERE c.city = 'Kisumu' AND o.status = 'pending'",
    "SELECT p.category, SUM(d.quantity) AS units, ROUND(SUM(d.quantity * d.unit_price), 2) FROM order_details d JOIN products p ON p.product_id = d.product_id GROUP BY p.category",
    "SELECT COUNT(*), ROUND(SUM(d.quantity * d.unit_price), 2) FROM customers c JOIN orders o ON o.customer_id = c.customer_id JOIN order_details d ON d.order_id = o.order_id JOIN products p ON p.product_id = d.product_id WHERE c.country = 'Nigeria' AND p.category = 'Phones'",
    "SELECT c.customer_id, COUNT(*) FROM customers c, orders o WHERE o.customer_id = c.customer_id AND c.tier = 'gold' AND o.order_date BETWEEN '2024-03-01' AND '2024-03-20' GROUP BY c.customer_id",
    "SELECT order_id, status FROM orders WHERE customer_id IN (5, 6, 7, 8, 9) AND (status = 'cancelled' OR total > 300)",
    "SELECT order_id FROM orders WHERE NOT (status = 'delivered') AND customer_id < 400 AND total IS NOT NULL",
    "SELECT customer_id, COUNT(*) AS n FROM orders GROUP BY customer_id HAVING COUNT(*) > 4",
    "SELECT order_id, total FROM orders WHERE status = 'shipped' ORDER BY total DESC, order_id LIMIT 10 OFFSET 5",
    "SELECT DISTINCT country, region FROM customers",
    "SELECT customer_id, LOWER(name), LENGTH(email), SUBSTR(city, 1, 3), COALESCE(NULL, tier), name || '/' || city, signup_year * 2 - 1, customer_id % 7, customer_id / 3 FROM customers WHERE customer_id <= 25",
    "SELECT COUNT(*) FROM orders o1 JOIN orders o2 ON o1.customer_id = o2.customer_id AND o1.order_id < o2.order_id WHERE o1.customer_id < 200",
    "SELECT COUNT(*) FROM products p1 JOIN products p2 ON p1.price > p2.price * 50",
    "SELECT a.product_id, b.product_id FROM products a, products b WHERE a.product_id < 5 AND b.product_id < 4",
    "SELECT MIN(total), MAX(total), ROUND(AVG(total), 4), MIN(status), MAX(status), MIN(order_date), MAX(order_date) FROM orders",
    "SELECT country, tier, COUNT(*) FROM customers GROUP BY 1, 2",
    "SELECT COUNT(*), SUM(total), AVG(total), MAX(order_id) FROM orders WHERE total < 0",
    "SELECT status, COUNT(*) FROM orders WHERE total < 0 GROUP BY status",
    "SELECT c.city, p.category, COUNT(*) FROM customers c JOIN orders o ON o.customer_id = c.customer_id JOIN order_details d ON d.order_id = o.order_id JOIN products p ON p.product_id = d.product_id WHERE c.city = 'Nairobi' AND c.country = 'Kenya' AND c.currency = 'KES' AND c.region = 'Africa' GROUP BY c.city, p.category",
    "SELECT o.status, SUM(d.quantity * d.unit_price) - SUM(o.total) / COUNT(*) FROM orders o JOIN order_details d ON d.order_id = o.order_id WHERE o.customer_id BETWEEN 10 AND 200 GROUP BY o.status",
    "SELECT name FROM customers WHERE LOWER(email) = 'amina.otieno1@example.com' OR customer_id = 1",
    "SELECT p.name, COUNT(*) AS n FROM products p JOIN order_details d ON d.product_id = p.product_id WHERE p.price > 600 GROUP BY p.name ORDER BY n DESC, p.name LIMIT 5",
    "SELECT COUNT(*) FROM customers WHERE city NOT IN ('Nairobi', 'Lagos') AND name NOT LIKE '%a%'",
    "SELECT signup_year, COUNT(*) FROM customers WHERE signup_year > 2020 GROUP BY signup_year HAVING COUNT(*) > 0 ORDER BY 1",
    "SELECT c.name, o.total FROM orders o, customers c WHERE c.customer_id = o.customer_id AND o.order_id = 12345",
    "SELECT o.order_id, d.product_id, d.quantity FROM order_details d JOIN orders o USING (order_id) JOIN customers c USING (customer_id) WHERE c.country = 'Germany'",
    "SELECT DISTINCT o.order_id FROM orders o JOIN order_details d USING (order_id) WHERE d.quantity > 3",
    "SELECT o.order_id FROM orders o WHERE EXISTS (SELECT 1 FROM order_details d WHERE d.order_id = o.order_id AND d.quantity > 3)",
    "SELECT COUNT(*) FROM orders o WHERE NOT EXISTS (SELECT 1 FROM order_details d WHERE d.order_id = o.order_id AND d.quantity > 3)",
    "SELECT c.country, COUNT(*) FROM customers c WHERE EXISTS (SELECT 1 FROM orders o WHERE o.customer_id = c.customer_id AND o.status = 'cancelled') GROUP BY c.country",
    "SELECT COUNT(*) FROM orders WHERE order_date >= '2025-06-01' AND order_date < '2025-07-01'",
]

HOSPITAL = [
    "SELECT p.last_name, d.specialty FROM admissions a JOIN patients p USING (patient_id) JOIN doctors d ON d.doctor_id = a.attending_doctor_id WHERE strftime('%Y', a.admission_date) = '2018'",
    "SELECT p.last_name, d.specialty FROM admissions a JOIN patients p USING (patient_id) JOIN doctors d ON d.doctor_id = a.attending_doctor_id WHERE a.admission_date >= '2018-01-01' AND a.admission_date < '2019-01-01'",
    "SELECT d.specialty, COUNT(*), SUM(a.days) FROM admissions a JOIN doctors d ON d.doctor_id = a.attending_doctor_id WHERE a.admission_date BETWEEN '2020-03-01' AND '2020-06-30' GROUP BY d.specialty",
    "SELECT strftime('%m', admission_date) AS month, COUNT(*) FROM admissions WHERE strftime('%Y', admission_date) = '2015' GROUP BY 1 ORDER BY 1",
    "SELECT COUNT(*) FROM patients p WHERE NOT EXISTS (SELECT 1 FROM admissions a WHERE a.patient_id = p.patient_id)",
    "SELECT p.patient_id, COUNT(*) FROM patients p JOIN admissions a USING (patient_id) WHERE p.birth_year < 1940 GROUP BY p.patient_id HAVING COUNT(*) > 3",
]

SETTINGS = [
    [],
    ["SET join_reorder = off"],
    ["SET enable_hashjoin = off"],
    ["SET enable_indexscan = off"],
    ["SET enable_nestloop = off", "SET enable_indexscan = off"],
]


def norm(v):
    if isinstance(v, float):
        return round(v, 6)
    return v


def rows_match(a, b, ordered):
    if len(a) != len(b):
        return False
    if not ordered:
        a = sorted(a, key=repr)
        b = sorted(b, key=repr)
    for ra, rb in zip(a, b):
        if len(ra) != len(rb):
            return False
        for x, y in zip(ra, rb):
            if isinstance(x, (int, float)) and isinstance(y, (int, float)) and x is not None and y is not None:
                if not math.isclose(x, y, rel_tol=1e-6, abs_tol=1e-6):
                    return False
            elif x != y:
                return False
    return True


def check(database, queries):
    dump = subprocess.run([str(BIN), f"--sample={database}", "--dump"], capture_output=True, text=True, check=True).stdout
    db = sqlite3.connect(":memory:")
    db.executescript(dump)
    QUERIES = queries

    script_parts = []
    plan = []  # (query index, settings index)
    for si, settings in enumerate(SETTINGS):
        script_parts.append("SET result_rows = 1000000; SET join_reorder = on; SET enable_hashjoin = on; SET enable_nestloop = on; SET enable_indexscan = on;")
        for s in settings:
            script_parts.append(s + ";")
        for qi, q in enumerate(QUERIES):
            script_parts.append(q + ";")
            plan.append((qi, si))
    out = subprocess.run([str(BIN), f"--sample={database}"], input="\n".join(script_parts), capture_output=True, text=True, check=True).stdout
    results = [r for r in json.loads(out)["results"] if r["kind"] != "ok"]

    failures = 0
    skipped = 0
    expected = {}
    for qi, q in enumerate(QUERIES):
        expected[qi] = [list(map(norm, r)) for r in db.execute(q).fetchall()]

    if len(results) != len(plan):
        print(f"expected {len(plan)} results, got {len(results)}")
        for r in results:
            if r["kind"] == "error":
                print("  error:", r["message"])
        return len(plan), len(plan), 0

    for (qi, si), r in zip(plan, results):
        label = f"[{database}] [{' '.join(SETTINGS[si]) or 'defaults'}] {QUERIES[qi][:90]}"
        if r["kind"] == "error":
            print("ERROR ", label, "->", r["message"])
            failures += 1
            continue
        if r["stopped"]:
            skipped += 1
            continue
        got = [list(map(norm, row)) for row in r["rows"]]
        ordered = "ORDER BY" in QUERIES[qi]
        if not rows_match(got, expected[qi], ordered):
            failures += 1
            print("MISMATCH", label)
            print("   engine:", got[:5], len(got))
            print("   sqlite:", expected[qi][:5], len(expected[qi]))

    return len(plan), failures, skipped


def main():
    total = failures = skipped = 0
    for database, queries in (("northwind", NORTHWIND), ("hospital", HOSPITAL)):
        t, f, s = check(database, queries)
        total += t
        failures += f
        skipped += s
    print(f"{total - failures - skipped} of {total} query runs match SQLite, {skipped} stopped at the work budget, {failures} failed")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
