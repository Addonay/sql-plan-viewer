# Rowtrace

**A small SQL database, written in Zig and compiled to WebAssembly, whose query
planner you can watch.** Every query draws its plan with the planner's estimated
rows next to the rows each step actually produced, so a bad estimate shows up as
a red badge exactly where it went wrong.

**Try it live: [rowtrace.vercel.app](https://rowtrace.vercel.app)**

![Rowtrace showing the slow version of the bad join order example](docs/screenshot.png)

![Demo: stepping through the three guided examples](docs/demo.gif)

- **Two demo databases**, generated in the browser with a fixed seed:
  `northwind.db` (40,000 customers, 400 products, 30,000 orders, 120,130 order
  items) and `hospital.db` (4,530 patients, 27 doctors, 17,000 admissions).
- **Parser** for a useful SQL subset: `CREATE TABLE/INDEX`, `INSERT`, `SELECT`
  with inner joins (`ON` or `USING`), `WHERE`, `EXISTS` and `NOT EXISTS`
  subqueries, `GROUP BY`, aggregates, `HAVING`, `ORDER BY`, `LIMIT/OFFSET`,
  `DISTINCT`, `EXPLAIN`, `ANALYZE`, `CREATE STATISTICS` and `SET`.
- **Statistics** from `ANALYZE`: distinct counts, null fractions, most common
  values, and 100-bucket equi-depth histograms for numbers and text, plus
  optional functional-dependency statistics across columns. Statistics go stale
  as tables grow, just as they do in a real database.
- **Cost-based planner**: selectivity estimation, access paths (sequential scan,
  index lookup, index range scan), join ordering by dynamic programming over
  every subset of tables choosing between hash join, nested loop and index
  nested loop, and `EXISTS` planned as semi and anti joins.
- **Volcano executor** that counts, per step, the rows it emits and the "row
  touches" it spends, in the same unit as the cost model.
- **Plan view** in TypeScript and D3: one card per step with estimated and
  actual rows, a badge wherever an estimate was 10× or more off, and three
  guided examples that compare a slow query with its fix.
- **Correct enough that the pictures don't lie**: 40 queries across both
  databases run under five planner settings (200 runs, so every plan shape gets
  exercised) and are compared against SQLite on every push.

The engine is about 5,300 lines of Zig with no dependencies, and the
WebAssembly module is under 500 KB.

## The guided examples

Each has a slow and a fixed version; the Slow and Fixed switch above the plan
flips between them. Details and plans are in [docs/EXPLAINER.md](docs/EXPLAINER.md).

| | What goes wrong | Row touches, slow → fixed |
|---|---|---|
| Bad join order | Stale statistics: 37,800 German customers expected, 1,312 found, so the planner hashes everything | 381,744 → 71,141 |
| A hidden index | `strftime('%Y', admission_date) = '2018'` can't use the date index; a date range can | 31,678 → 19,990 |
| Duplicate rows | `DISTINCT` over a join that makes one row per item; `EXISTS` makes one per order | 690,650 → 300,000 |

## How the numbers work

**Rows**: estimated rows come from the statistics; actual rows are counted as
each step emits them. The badge on a card is the *q-error*,
`max(est/actual, actual/est)`, shown when it reaches 10×, as "13× high" when
the planner guessed too many rows and "13× low" when it guessed too few.

**Cost and work share one unit, the row touch.** The planner's cost formulas
predict exactly what the executor counts:

| Operator | One row touch is… |
|---|---|
| Seq Scan | each row read from the table |
| Index lookup or range scan | 4 per probe, plus 4 per row fetched through the index (like a random page read) |
| Hash join, semi join, anti join | each probe row, each candidate match, and 2 per build row (hash then store) |
| Nested loop | each pair of rows compared |
| Index nested loop | the index lookups on the inner table, once per outer row |
| Aggregate, Filter, Project, Distinct, Limit | each input row |
| Sort | each comparison |

Click a card to see its estimated cost next to the row touches it really
spent. Both are totals for that step and everything beneath it.

**Estimation** follows the textbook (and roughly PostgreSQL): equality uses the
most-common-value list when the constant is in it and `(1 − Σ mcv − nulls) /
(ndv − |mcv|)` otherwise; ranges interpolate the histogram (text values too, by comparing characters after
the common prefix, as PostgreSQL does); `AND` multiplies
(unless dependency statistics apply), `OR` uses inclusion–exclusion; joins use
`1 / max(ndv_left, ndv_right)`; expressions with no statistics fall back to
fixed defaults (0.5% for equality, a third for ranges).

**Settings** mirror PostgreSQL's `enable_*` switches: turning a method off adds
a cost of 10⁹ rather than forbidding it. `SET join_reorder = off` joins tables in
the order they are written. Queries stop after 10 million row touches
(`SET work_budget = n` changes that) so a terrible plan can't freeze the tab.

## Running it

You need [Zig 0.17](https://ziglang.org/download/) and Node 22 or newer.

```sh
# Engine tests (unit and end-to-end)
cd engine && zig build test --summary all

# Compare every plan shape against SQLite
zig build -Doptimize=fast && python3 ../scripts/compare_sqlite.py

# Query a demo database from the command line
echo "SELECT country, COUNT(*) FROM customers GROUP BY country;" | ./zig-out/bin/rowtrace --sample=northwind
echo "SELECT specialty, COUNT(*) FROM doctors GROUP BY specialty;" | ./zig-out/bin/rowtrace --sample=hospital

# Web app (uses the committed web/public/rowtrace.wasm)
cd ../web && npm install && npm run dev

# After changing the engine, rebuild the WebAssembly module
npm run wasm
```

The build is reproducible: CI rebuilds `rowtrace.wasm` and fails if it differs
from the committed file.

## Layout

```
engine/src/
  parser.zig    tokenizer and recursive-descent parser
  catalog.zig   tables, sorted indexes, ANALYZE and dependency statistics
  planner.zig   name resolution, selectivity, cost model, join search
  exec.zig      Volcano executor with per-operator counters
  engine.zig    statements, settings, JSON output
  sample.zig    the two generated demo databases
  wasm.zig      WebAssembly exports;  cli.zig  native command line
web/src/
  planView.ts   D3 plan cards and connectors;  editor.ts  highlighted SQL editor
  main.ts       menus, guided examples, results;  examples.ts  example queries
scripts/compare_sqlite.py   result checks against SQLite
```

## Limitations

This is a teaching engine, not a database. Data lives in memory and resets on
reload. Only inner joins are supported (no outer joins, `UNION` or `CASE`), and the
only subqueries are `EXISTS` and `NOT EXISTS` over a single table. Indexes cover
one column each. `LIMIT`
stops pulling rows early, so operators under a `LIMIT` can show fewer actual
rows than estimated without any misestimate.

## License

MIT
