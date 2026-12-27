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
    try sample.load(&e, .{ .customers = 500, .products = 20, .orders = 50 });
    const r = try e.execute("SELECT * FROM customers WHERE id = 42;");
    try expectContains(r, "\"op\":\"Index Scan\"");
    try expectContains(r, "\"actualRows\":1");
    try expectContains(r, "\"totalWork\":5");
}

test "settings disable methods and change join order" {
    var e = Engine.init(std.testing.allocator);
    defer e.deinit();
    try sample.load(&e, .{ .customers = 300, .products = 50, .orders = 2000 });
    const q = "SELECT COUNT(*) FROM order_items oi JOIN orders o ON oi.order_id = o.id JOIN customers c ON c.id = o.customer_id WHERE c.city = 'Kisumu';";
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
    try sample.load(&e, .{ .customers = 2000, .products = 50, .orders = 100 });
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
    // Kisumu is ~4% of customers; independence multiplies in Kenya and KES again.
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
