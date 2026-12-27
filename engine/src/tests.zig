//! End-to-end tests: SQL in, JSON out.

const std = @import("std");
const Engine = @import("engine.zig").Engine;
const sample = @import("sample.zig");

fn expectContains(hay: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, hay, needle) == null) {
        std.debug.print("\nexpected to find:\n  {s}\nin:\n  {s}\n", .{ needle, hay[0..@min(hay.len, 2000)] });
        return error.TestExpectedSubstring;
    }
}

fn setup(e: *Engine) !void {
    _ = try e.execute(
        \\CREATE TABLE a (id INTEGER PRIMARY KEY, grp TEXT, v REAL);
        \\CREATE TABLE b (id INTEGER PRIMARY KEY, a_id INTEGER, w INTEGER);
        \\INSERT INTO a VALUES (1, 'x', 1.5), (2, 'x', 2.5), (3, 'y', NULL), (4, 'z', 4);
        \\INSERT INTO b VALUES (10, 1, 5), (11, 1, 6), (12, 2, 7), (13, 9, 8);
        \\CREATE INDEX b_a ON b (a_id);
        \\ANALYZE;
    );
}

test "select, filter and project" {
    var e = Engine.init(std.testing.allocator);
    defer e.deinit();
    try setup(&e);
    const r = try e.execute("SELECT id, v * 2 AS dbl FROM a WHERE grp = 'x' ORDER BY id;");
    try expectContains(r, "\"columns\":[\"id\",\"dbl\"]");
    try expectContains(r, "\"rows\":[[1,3.0],[2,5.0]]");
}

test "inner join, aggregate and having" {
    var e = Engine.init(std.testing.allocator);
    defer e.deinit();
    try setup(&e);
    const r = try e.execute("SELECT a.grp, COUNT(*) AS n, SUM(b.w) FROM a JOIN b ON b.a_id = a.id GROUP BY a.grp HAVING COUNT(*) >= 1 ORDER BY a.grp;");
    try expectContains(r, "\"rows\":[[\"x\",3,18]]");
}

test "aggregates over empty input" {
    var e = Engine.init(std.testing.allocator);
    defer e.deinit();
    try setup(&e);
    const r = try e.execute("SELECT COUNT(*), SUM(v), MAX(v) FROM a WHERE id > 100;");
    try expectContains(r, "\"rows\":[[0,null,null]]");
    const g = try e.execute("SELECT grp, COUNT(*) FROM a WHERE id > 100 GROUP BY grp;");
    try expectContains(g, "\"rows\":[]");
}

test "null semantics" {
    var e = Engine.init(std.testing.allocator);
    defer e.deinit();
    try setup(&e);
    const r = try e.execute("SELECT COUNT(*), COUNT(v), AVG(v) FROM a;");
    try expectContains(r, "\"rows\":[[4,3,2.6666666666666665]]");
    const n = try e.execute("SELECT id FROM a WHERE v IS NULL OR v > 3 ORDER BY id;");
    try expectContains(n, "\"rows\":[[3],[4]]");
}

test "index scan is chosen for a selective equality and counted" {
    var e = Engine.init(std.testing.allocator);
    defer e.deinit();
    try sample.load(&e, .northwind, .{ .customers = 500, .products = 20, .orders = 50 });
    const r = try e.execute("SELECT * FROM customers WHERE customer_id = 42;");
    try expectContains(r, "\"op\":\"Index Scan\"");
    try expectContains(r, "\"actualRows\":1");
    // One probe (4) and one row fetched through the index (4), then the projection.
    try expectContains(r, "\"totalWork\":9");
}

test "settings disable methods and change join order" {
    var e = Engine.init(std.testing.allocator);
    defer e.deinit();
    try sample.load(&e, .northwind, .{ .customers = 300, .analyzed_customers = 1, .products = 50, .orders = 2000 });
    _ = try e.execute("ANALYZE customers;");
    const q = "SELECT COUNT(*) FROM order_details d JOIN orders o ON d.order_id = o.order_id JOIN customers c ON c.customer_id = o.customer_id WHERE c.city = 'Kisumu';";
    const on = try e.execute(q);
    try expectContains(on, "dynamic programming");
    try expectContains(on, "Index Nested Loop");
    const off = try e.execute("SET join_reorder = off; SET enable_indexscan = off;" ++ q);
    try expectContains(off, "written order");
    try std.testing.expect(std.mem.indexOf(u8, off, "Index Nested Loop") == null);
}

test "estimates follow statistics" {
    var e = Engine.init(std.testing.allocator);
    defer e.deinit();
    _ = try e.execute("CREATE TABLE t (k INTEGER, c TEXT);");
    var sql: std.ArrayList(u8) = .empty;
    defer sql.deinit(std.testing.allocator);
    try sql.appendSlice(std.testing.allocator, "INSERT INTO t VALUES ");
    for (0..1000) |i| {
        if (i > 0) try sql.append(std.testing.allocator, ',');
        const c: []const u8 = if (i < 900) "common" else "rare";
        try sql.print(std.testing.allocator, "({d}, '{s}')", .{ i, c });
    }
    try sql.appendSlice(std.testing.allocator, "; ANALYZE t;");
    _ = try e.execute(sql.items);
    // The most-common-value list makes the skewed equality exact.
    const r = try e.execute("EXPLAIN SELECT * FROM t WHERE c = 'common';");
    try expectContains(r, "\"estRows\":900");
    try expectContains(r, "\"executed\":false");
    // The histogram makes a range estimate close: k < 250 is a quarter of the table.
    const h = try e.execute("EXPLAIN SELECT * FROM t WHERE k < 250;");
    try expectContains(h, "\"estRows\":25");
}

test "dependency statistics fix correlated estimates" {
    var e = Engine.init(std.testing.allocator);
    defer e.deinit();
    try sample.load(&e, .northwind, .{ .customers = 2000, .analyzed_customers = 1, .products = 50, .orders = 100 });
    _ = try e.execute("ANALYZE customers;");
    const q = "EXPLAIN SELECT * FROM customers WHERE city = 'Kisumu' AND country = 'Kenya' AND currency = 'KES';";
    // execute() reuses its output buffer, so keep a copy of the first result.
    const before = try std.testing.allocator.dupe(u8, try e.execute(q));
    defer std.testing.allocator.free(before);
    const after = try e.execute("CREATE STATISTICS ON customers (city, country, currency);" ++ q);
    const est = struct {
        fn first(s: []const u8) !f64 {
            const at = std.mem.indexOf(u8, s, "\"op\":\"Seq Scan\"") orelse return error.NoScan;
            const k = std.mem.indexOfPos(u8, s, at, "\"estRows\":").? + 10;
            var end = k;
            while (end < s.len and (std.ascii.isDigit(s[end]) or s[end] == '.')) end += 1;
            return std.fmt.parseFloat(f64, s[k..end]);
        }
    };
    const b = try est.first(before);
    const a = try est.first(after);
    // Kisumu is a small share of customers; independence multiplies in Kenya and KES again.
    try std.testing.expect(a > b * 5);
}

test "errors are reported, not crashed on" {
    var e = Engine.init(std.testing.allocator);
    defer e.deinit();
    try setup(&e);
    try expectContains(try e.execute("SELECT nope FROM a;"), "no column named 'nope'");
    try expectContains(try e.execute("SELECT id FROM a JOIN b ON b.a_id = a.id;"), "ambiguous");
    try expectContains(try e.execute("SELECT grp, v FROM a GROUP BY grp;"), "must appear in GROUP BY");
    try expectContains(try e.execute("SELECT * FROM missing;"), "no table named 'missing'");
    try expectContains(try e.execute("SELECT * FROM a WHERE;"), "\"errorKind\":\"syntax\"");
    try expectContains(try e.execute("INSERT INTO a VALUES (1);"), "has 1 values");
}

test "work budget stops runaway plans" {
    var e = Engine.init(std.testing.allocator);
    defer e.deinit();
    try setup(&e);
    const r = try e.execute("SET work_budget = 5; SELECT * FROM a, b;");
    try expectContains(r, "\"stopped\":true");
}

test "USING joins, EXISTS and NOT EXISTS" {
    var e = Engine.init(std.testing.allocator);
    defer e.deinit();
    try setup(&e);
    _ = try e.execute("CREATE TABLE c (a_id INTEGER, note TEXT); INSERT INTO c VALUES (1, 'x'), (1, 'y'), (2, NULL);");
    try expectContains(try e.execute("SELECT a.id, c.note FROM a JOIN c ON c.a_id = a.id WHERE c.note IS NOT NULL ORDER BY c.note;"), "\"rows\":[[1,\"x\"],[1,\"y\"]]");
    _ = try e.execute("CREATE TABLE d (id INTEGER, extra INTEGER); INSERT INTO d VALUES (1, 100), (4, 400);");
    try expectContains(try e.execute("SELECT a.id, d.extra FROM a JOIN d USING (id) ORDER BY a.id;"), "\"rows\":[[1,100],[4,400]]");
    // Each a row appears once, however many b rows match.
    const ex = try e.execute("SELECT id FROM a WHERE EXISTS (SELECT 1 FROM b WHERE b.a_id = a.id) ORDER BY id;");
    try expectContains(ex, "\"rows\":[[1],[2]]");
    try expectContains(ex, "\"op\":\"Semi Join\"");
    const nx = try e.execute("SELECT id FROM a WHERE NOT EXISTS (SELECT 1 FROM b WHERE b.a_id = a.id AND b.w > 5) ORDER BY id;");
    try expectContains(nx, "\"rows\":[[3],[4]]");
    try expectContains(nx, "\"op\":\"Anti Join\"");
    try expectContains(try e.execute("SELECT id FROM a WHERE EXISTS (SELECT 1 FROM b, c WHERE b.a_id = a.id);"), "only one table");
}

test "range index scans and dates" {
    var e = Engine.init(std.testing.allocator);
    defer e.deinit();
    try sample.load(&e, .hospital, .{ .patients = 500, .doctors = 10, .admissions = 5000 });
    const q = try e.execute("SELECT COUNT(*) FROM admissions WHERE admission_date >= '2018-01-01' AND admission_date < '2019-01-01';");
    try expectContains(q, "\"method\":\"range\"");
    const f = try std.testing.allocator.dupe(u8, try e.execute("SELECT COUNT(*) FROM admissions WHERE strftime('%Y', admission_date) = '2018';"));
    defer std.testing.allocator.free(f);
    // Both forms count the same admissions.
    const at = std.mem.indexOf(u8, q, "\"rows\":[[").? + 9;
    const end = std.mem.indexOfPos(u8, q, at, "]").?;
    try expectContains(f, q[at - 9 .. end]);
    try expectContains(f, "\"op\":\"Seq Scan\"");
}

test "stale statistics overestimate until ANALYZE" {
    var e = Engine.init(std.testing.allocator);
    defer e.deinit();
    try sample.load(&e, .northwind, .{ .customers = 4000, .analyzed_customers = 100, .products = 20, .orders = 200 });
    const stale = try std.testing.allocator.dupe(u8, try e.execute("EXPLAIN SELECT * FROM customers WHERE country = 'Germany';"));
    defer std.testing.allocator.free(stale);
    const fresh = try e.execute("ANALYZE customers; EXPLAIN SELECT * FROM customers WHERE country = 'Germany';");
    const est = struct {
        fn of(s: []const u8) !f64 {
            const k = std.mem.indexOf(u8, s, "\"estRows\":").? + 10;
            var end = k;
            while (end < s.len and (std.ascii.isDigit(s[end]) or s[end] == '.')) end += 1;
            return std.fmt.parseFloat(f64, s[k..end]);
        }
    };
    try std.testing.expect(try est.of(stale) > (try est.of(fresh)) * 5);
}
