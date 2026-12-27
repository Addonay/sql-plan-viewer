# sql-plan-viewer

**A small SQL database, written in Zig and compiled to WebAssembly, whose query
planner you can watch.** Every query draws its plan tree with the planner's
estimated rows and cost next to the rows each operator actually produced and
the work it actually did, so a bad estimate shows up as a red badge exactly
where it went wrong.

**Try it live: [sql-plan-viewer.vercel.app](https://sql-plan-viewer.vercel.app)**

![Demo: loading the three slow queries and comparing plans](docs/demo.gif)

- **Parser** for a useful SQL subset: `CREATE TABLE/INDEX`, `INSERT`, `SELECT`
  with inner joins, `WHERE`, `GROUP BY`, aggregates, `HAVING`, `ORDER BY`,
  `LIMIT/OFFSET`, `DISTINCT`, `EXPLAIN`, `ANALYZE`, `CREATE STATISTICS` and `SET`.
- **Statistics** from `ANALYZE`: distinct counts, null fractions, most common
  values, and 20-bucket equi-depth histograms per column, plus optional
  functional-dependency statistics across columns.
- **Cost-based planner**: selectivity estimation, per-table access path choice
  (sequential or index scan), and join ordering by dynamic programming over
  every subset of tables (bushy plans allowed) choosing between hash join,
  nested loop and index nested loop.
- **Volcano executor** that counts, per operator, the rows it emits and the
  "row touches" it spends, in the same unit as the cost model.
- **Plan view** in TypeScript and D3: one card per operator, edges as thick as
  the rows that flowed through them, q-error badges where estimates were off,
  and a join-search table showing the best plan found for every table subset.
- **Correct enough that the pictures don't lie**: 28 queries are run under five
  planner settings (140 runs, so every plan shape gets exercised) and compared
  against SQLite on every push.

The engine is about 4,000 lines of Zig with no dependencies, and the WebAssembly
module is under 400 KB.

## The three slow queries

The app ships with an explainer of three classic ways queries go slow. Each has
a slow and a fixed version you can load and compare. Details and numbers are in
[docs/EXPLAINER.md](docs/EXPLAINER.md).

| | What goes wrong | Work, slow → fixed |
|---|---|---|
| Bad join order | Joining the two biggest tables first | 443,001 → 33,189 |
| A function on an indexed column | `LOWER(email) = …` can't use the index on `email` | 3,017 → 21 |
| Correlated predicates | City, country, currency and region multiplied as if independent: 25× underestimate, wrong join method | 84,933 → 64,047 |

## How the numbers work

**Rows**: estimated rows come from the statistics; actual rows are counted as
each operator emits them. The badge on a card is the *q-error*,
`max(est/actual, actual/est)`: green within 2×, amber up to 10×, red beyond.

**Cost and work share one unit, the row touch.** The planner's cost formulas
predict exactly what the executor counts:

| Operator | One row touch is… |
|---|---|
| Seq Scan | each row read from the table |
| Index Scan | each index match fetched, plus 3 per probe |
| Hash Join | each probe row, each candidate match, and 2 per build row (hash then store) |
| Nested Loop | each pair of rows compared |
| Index Nested Loop | each probe (3) and match on the inner table, per outer row |
| Aggregate, Filter, Project, Distinct, Limit | each input row |
| Sort | each comparison |

So when the root card says "est 6.5k · work 85k", the planner thought the query
would touch 6,500 rows and it touched 85,000. Costs and work on each card are
totals for that operator and everything beneath it.

**Estimation** follows the textbook (and roughly PostgreSQL): equality uses the
most-common-value list when the constant is in it and `(1 − Σ mcv − nulls) /
(ndv − |mcv|)` otherwise; ranges interpolate the histogram; `AND` multiplies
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

# Query the sample database from the command line
echo "SELECT country, COUNT(*) FROM customers GROUP BY country;" | ./zig-out/bin/sqlpv --sample

# Web app (uses the committed web/public/sqlpv.wasm)
cd ../web && npm install && npm run dev

# After changing the engine, rebuild the WebAssembly module
npm run wasm
```

The build is reproducible: CI rebuilds `sqlpv.wasm` and fails if it differs
from the committed file.

## Layout

```
engine/src/
  parser.zig    tokenizer and recursive-descent parser
  catalog.zig   tables, hash indexes, ANALYZE and dependency statistics
  planner.zig   name resolution, selectivity, cost model, join search
  exec.zig      Volcano executor with per-operator counters
  engine.zig    statements, settings, JSON output
  sample.zig    the generated shop database
  wasm.zig      WebAssembly exports;  cli.zig  native command line
web/src/
  planView.ts   D3 plan tree;  catalogView.ts  statistics panel
  main.ts       editor, settings, results, join search;  examples.ts  explainer
scripts/compare_sqlite.py   result checks against SQLite
```

## Limitations

This is a teaching engine, not a database. Data lives in memory and resets on
reload. Only inner joins are supported (no outer joins, subqueries, `UNION` or
`CASE`). Indexes are single-column hash indexes, so ranges always scan. `LIMIT`
stops pulling rows early, so operators under a `LIMIT` can show fewer actual
rows than estimated without any misestimate.

## License

MIT
