//! The database: catalog, planner settings, and statement execution that returns
//! results and plans as JSON for the browser (or the CLI).

const std = @import("std");
const ast = @import("ast.zig");
const val = @import("value.zig");
const parser = @import("parser.zig");
const catalog = @import("catalog.zig");
const planner = @import("planner.zig");
const exec = @import("exec.zig");
const json = @import("json.zig");
const Value = val.Value;

pub const MAX_RESULT_ROWS = 1000;

pub const Engine = struct {
    gpa: std.mem.Allocator,
    cat: catalog.Catalog,
    settings: planner.Settings = .{},
    work_budget: u64 = exec.DEFAULT_WORK_BUDGET,
    result_rows: usize = MAX_RESULT_ROWS,
    out: std.ArrayList(u8) = .empty,

    pub fn init(gpa: std.mem.Allocator) Engine {
        return .{ .gpa = gpa, .cat = catalog.Catalog.init(gpa) };
    }

    pub fn deinit(e: *Engine) void {
        e.cat.deinit();
        e.out.deinit(e.gpa);
    }

    /// Runs a script and returns `{"results":[...]}`. The returned slice stays
    /// valid until the next call. Execution stops at the first failing statement.
    pub fn execute(e: *Engine, sql: []const u8) ![]const u8 {
        e.out.clearRetainingCapacity();
        var arena_state = std.heap.ArenaAllocator.init(e.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var w: json.Writer = .{ .buf = &e.out, .gpa = e.gpa };
        try w.beginObject();
        try w.key("results");
        try w.beginArray();

        var perr: []const u8 = "";
        const stmts = parser.parseScript(arena, sql, &perr) catch |err| switch (err) {
            error.ParseError => {
                try writeError(&w, "syntax", perr);
                try w.endArray();
                try w.endObject();
                return e.out.items;
            },
            else => return err,
        };
        for (stmts) |s| {
            const ok = try e.runStatement(arena, &w, s);
            if (!ok) break;
        }
        try w.endArray();
        try w.endObject();
        return e.out.items;
    }

    fn writeError(w: *json.Writer, kind: []const u8, msg: []const u8) !void {
        try w.beginObject();
        try w.field("kind", "error");
        try w.field("errorKind", kind);
        try w.field("message", msg);
        try w.endObject();
    }

    fn writeOk(w: *json.Writer, msg: []const u8) !void {
        try w.beginObject();
        try w.field("kind", "ok");
        try w.field("message", msg);
        try w.endObject();
    }

    fn constValue(arena: std.mem.Allocator, ex: *const ast.Expr) !Value {
        return exec.eval(arena, ex, &.{}) catch |err| switch (err) {
            error.EvalError => error.NotConstant,
            else => err,
        };
    }

    fn coerce(v: Value, ty: ast.ColType) Value {
        return switch (ty) {
            .int => switch (v) {
                .float => |f| if (@floor(f) == f and @abs(f) < 9e18) .{ .int = @intFromFloat(f) } else v,
                .text => |t| if (std.fmt.parseInt(i64, t, 10)) |i| .{ .int = i } else |_| v,
                else => v,
            },
            .real => switch (v) {
                .int => |i| .{ .float = @floatFromInt(i) },
                .text => |t| if (std.fmt.parseFloat(f64, t)) |f| .{ .float = f } else |_| v,
                else => v,
            },
            .text => v,
        };
    }

    fn parseBool(s: []const u8) ?bool {
        const on = [_][]const u8{ "on", "true", "1", "yes" };
        const off = [_][]const u8{ "off", "false", "0", "no" };
        for (on) |o| if (std.ascii.eqlIgnoreCase(s, o)) return true;
        for (off) |o| if (std.ascii.eqlIgnoreCase(s, o)) return false;
        return null;
    }

    /// Returns false when the statement failed (an error object was written).
    fn runStatement(e: *Engine, arena: std.mem.Allocator, w: *json.Writer, s: ast.Stmt) !bool {
        switch (s) {
            .create_table => |c| {
                if (e.cat.get(c.name) != null) {
                    try writeError(w, "catalog", try std.fmt.allocPrint(arena, "table '{s}' already exists", .{c.name}));
                    return false;
                }
                for (c.columns, 0..) |a, i| for (c.columns[0..i]) |b| if (std.ascii.eqlIgnoreCase(a.name, b.name)) {
                    try writeError(w, "catalog", try std.fmt.allocPrint(arena, "column '{s}' appears twice", .{a.name}));
                    return false;
                };
                _ = try e.cat.create(c.name, c.columns);
                try writeOk(w, try std.fmt.allocPrint(arena, "Created table {s}", .{c.name}));
            },
            .drop_table => |d| {
                if (!e.cat.drop(d.name)) {
                    try writeError(w, "catalog", try std.fmt.allocPrint(arena, "no table named '{s}'", .{d.name}));
                    return false;
                }
                try writeOk(w, try std.fmt.allocPrint(arena, "Dropped table {s}", .{d.name}));
            },
            .create_index => |c| {
                const t = e.cat.get(c.table) orelse {
                    try writeError(w, "catalog", try std.fmt.allocPrint(arena, "no table named '{s}'", .{c.table}));
                    return false;
                };
                const col = t.colIndex(c.column) orelse {
                    try writeError(w, "catalog", try std.fmt.allocPrint(arena, "table '{s}' has no column '{s}'", .{ c.table, c.column }));
                    return false;
                };
                if (t.indexOn(col) != null) {
                    try writeOk(w, try std.fmt.allocPrint(arena, "{s}.{s} is already indexed", .{ t.name, c.column }));
                    return true;
                }
                try t.addIndex(e.gpa, c.name, col);
                try writeOk(w, try std.fmt.allocPrint(arena, "Created index {s} on {s}({s})", .{ c.name, t.name, c.column }));
            },
            .create_statistics => |c| {
                const t = e.cat.get(c.table) orelse {
                    try writeError(w, "catalog", try std.fmt.allocPrint(arena, "no table named '{s}'", .{c.table}));
                    return false;
                };
                var cols: std.ArrayList(u16) = .empty;
                for (c.columns) |cn| {
                    const ci = t.colIndex(cn) orelse {
                        try writeError(w, "catalog", try std.fmt.allocPrint(arena, "table '{s}' has no column '{s}'", .{ c.table, cn }));
                        return false;
                    };
                    try cols.append(arena, ci);
                }
                try t.setExtended(e.gpa, cols.items);
                try writeOk(w, try std.fmt.allocPrint(arena, "Created dependency statistics on {s} ({d} columns)", .{ t.name, cols.items.len }));
            },
            .drop_statistics => |d| {
                const t = e.cat.get(d.table) orelse {
                    try writeError(w, "catalog", try std.fmt.allocPrint(arena, "no table named '{s}'", .{d.table}));
                    return false;
                };
                t.dropExtended(e.gpa);
                try writeOk(w, try std.fmt.allocPrint(arena, "Dropped dependency statistics on {s}", .{t.name}));
            },
            .insert => |ins| {
                const t = e.cat.get(ins.table) orelse {
                    try writeError(w, "catalog", try std.fmt.allocPrint(arena, "no table named '{s}'", .{ins.table}));
                    return false;
                };
                var map = try arena.alloc(u16, t.columns.len);
                const ncols = if (ins.columns) |cs| cs.len else t.columns.len;
                if (ins.columns) |cs| {
                    for (cs, 0..) |cn, i| {
                        map[i] = t.colIndex(cn) orelse {
                            try writeError(w, "catalog", try std.fmt.allocPrint(arena, "table '{s}' has no column '{s}'", .{ t.name, cn }));
                            return false;
                        };
                    }
                } else {
                    for (0..t.columns.len) |i| map[i] = @intCast(i);
                }
                const row = try arena.alloc(Value, t.columns.len);
                for (ins.rows, 0..) |vals, ri| {
                    if (vals.len != ncols) {
                        try writeError(w, "insert", try std.fmt.allocPrint(arena, "row {d} has {d} values but {d} columns were expected", .{ ri + 1, vals.len, ncols }));
                        return false;
                    }
                    @memset(row, .null);
                    for (vals, 0..) |ve, i| {
                        const v = constValue(arena, ve) catch |err| switch (err) {
                            error.NotConstant => {
                                try writeError(w, "insert", "INSERT values must be constants");
                                return false;
                            },
                            else => return err,
                        };
                        row[map[i]] = coerce(v, t.columns[map[i]].ty);
                    }
                    try t.insertRow(e.gpa, row);
                }
                try writeOk(w, try std.fmt.allocPrint(arena, "Inserted {d} row{s} into {s}", .{ ins.rows.len, if (ins.rows.len == 1) "" else "s", t.name }));
            },
            .analyze => |a| {
                if (a.table) |tn| {
                    const t = e.cat.get(tn) orelse {
                        try writeError(w, "catalog", try std.fmt.allocPrint(arena, "no table named '{s}'", .{tn}));
                        return false;
                    };
                    try t.analyze(e.gpa);
                    try writeOk(w, try std.fmt.allocPrint(arena, "Analyzed {s}", .{t.name}));
                } else {
                    for (e.cat.tables.items) |t| try t.analyze(e.gpa);
                    try writeOk(w, try std.fmt.allocPrint(arena, "Analyzed {d} tables", .{e.cat.tables.items.len}));
                }
            },
            .set => |st| {
                const b = parseBool(st.value);
                const name = st.name;
                const fields = .{ "join_reorder", "enable_hashjoin", "enable_nestloop", "enable_indexscan", "extended_stats" };
                var matched = false;
                inline for (fields) |f| {
                    if (std.ascii.eqlIgnoreCase(name, f)) {
                        matched = true;
                        if (b == null) {
                            try writeError(w, "set", try std.fmt.allocPrint(arena, "{s} must be on or off", .{f}));
                            return false;
                        }
                        @field(e.settings, f) = b.?;
                    }
                }
                if (std.ascii.eqlIgnoreCase(name, "work_budget")) {
                    matched = true;
                    e.work_budget = std.fmt.parseInt(u64, st.value, 10) catch {
                        try writeError(w, "set", "work_budget must be a whole number");
                        return false;
                    };
                }
                if (std.ascii.eqlIgnoreCase(name, "result_rows")) {
                    matched = true;
                    e.result_rows = std.fmt.parseInt(usize, st.value, 10) catch {
                        try writeError(w, "set", "result_rows must be a whole number");
                        return false;
                    };
                }
                if (!matched) {
                    try writeError(w, "set", try std.fmt.allocPrint(arena, "unknown setting '{s}' (try join_reorder, enable_hashjoin, enable_nestloop, enable_indexscan, extended_stats)", .{name}));
                    return false;
                }
                try writeOk(w, try std.fmt.allocPrint(arena, "Set {s} = {s}", .{ name, st.value }));
            },
            .select => |sel| return e.runSelect(arena, w, sel, true),
            .explain => |ex| return e.runSelect(arena, w, ex.select, ex.analyze),
        }
        return true;
    }

    fn runSelect(e: *Engine, arena: std.mem.Allocator, w: *json.Writer, sel: *ast.Select, run: bool) !bool {
        var p: planner.Planner = .{ .arena = arena, .cat = &e.cat, .settings = e.settings };
        const plan = p.planSelect(sel) catch |err| switch (err) {
            error.PlanError => {
                try writeError(w, "plan", p.err);
                return false;
            },
            else => return err,
        };

        var rows: std.ArrayList([]Value) = .empty;
        var row_count: u64 = 0;
        var stopped = false;
        var eval_failed = false;
        var x: exec.Executor = .{ .arena = arena, .rels = plan.rels, .budget = e.work_budget };
        if (run) {
            const op = try x.build(plan.root);
            while (true) {
                const r = x.next(op) catch |err| switch (err) {
                    error.WorkBudgetExceeded => {
                        stopped = true;
                        break;
                    },
                    error.EvalError => {
                        eval_failed = true;
                        break;
                    },
                    else => return err,
                };
                const row = r orelse break;
                row_count += 1;
                if (rows.items.len < e.result_rows) try rows.append(arena, row);
            }
            _ = exec.finishTotals(plan.root);
        }
        if (eval_failed) {
            try writeError(w, "eval", "unknown function or invalid expression");
            return false;
        }

        try w.beginObject();
        try w.field("kind", "select");
        try w.field("executed", run);
        try w.key("columns");
        try w.beginArray();
        for (plan.column_names) |c| try w.string(c);
        try w.endArray();
        try w.key("rows");
        try w.beginArray();
        for (rows.items) |r| {
            try w.beginArray();
            for (r) |v| try w.value(v);
            try w.endArray();
        }
        try w.endArray();
        try w.field("rowCount", row_count);
        try w.field("truncated", row_count > rows.items.len);
        try w.field("stopped", stopped);
        try w.field("workBudget", e.work_budget);
        try w.field("totalWork", x.total_work);
        try w.field("estCost", plan.root.est_cost);
        try w.field("strategy", plan.strategy);
        try w.field("plansConsidered", plan.plans_considered);
        try w.key("settings");
        try e.writeSettings(w);
        try w.key("tables");
        try w.beginArray();
        for (plan.rels) |r| {
            try w.beginObject();
            try w.field("alias", r.alias);
            try w.field("table", r.table.name);
            try w.field("rows", r.table.rows.items.len);
            try w.field("analyzed", r.table.stats != null);
            try w.endObject();
        }
        try w.endArray();
        try w.key("search");
        try w.beginArray();
        for (plan.search) |s| {
            try w.beginObject();
            try w.key("tables");
            try w.beginArray();
            var m = s.mask;
            while (m != 0) {
                const ri: usize = @ctz(m);
                try w.string(plan.rels[ri].alias);
                m &= m - 1;
            }
            try w.endArray();
            try w.field("estRows", s.rows);
            try w.field("estCost", s.cost);
            try w.field("op", s.kind.label());
            try w.endObject();
        }
        try w.endArray();
        try w.key("plan");
        try writeNode(w, plan.root);
        try w.endObject();
        return true;
    }

    pub fn writeSettings(e: *Engine, w: *json.Writer) !void {
        try w.beginObject();
        try w.field("join_reorder", e.settings.join_reorder);
        try w.field("enable_hashjoin", e.settings.enable_hashjoin);
        try w.field("enable_nestloop", e.settings.enable_nestloop);
        try w.field("enable_indexscan", e.settings.enable_indexscan);
        try w.field("extended_stats", e.settings.extended_stats);
        try w.endObject();
    }

    fn writeNode(w: *json.Writer, n: *planner.Node) !void {
        try w.beginObject();
        try w.field("op", if (n.label.len > 0) n.label else n.kind.label());
        try w.field("method", switch (n.kind) {
            .hash_join => "hash",
            .nested_loop => "nested loop",
            .index_nl_join => "index",
            .semi_join => switch (n.semi_mode) {
                .hash => "hash",
                .index => "index",
                .nested => "nested loop",
            },
            .index_scan => if (n.is_range) "range" else "equality",
            else => "",
        });
        try w.field("table", switch (n.kind) {
            .seq_scan, .index_scan => n.table_name,
            else => "",
        });
        try w.field("detail", n.detail);
        try w.field("filter", n.filter_text);
        try w.field("estRows", n.est_rows);
        try w.field("estSelf", n.est_self);
        try w.field("estCost", n.est_cost);
        try w.field("disabled", n.disabled);
        try w.field("ran", n.ran);
        try w.field("actualRows", n.actual_rows);
        try w.field("actualWork", n.actual_work);
        try w.field("actualTotal", n.actual_total);
        try w.field("loops", n.loops);
        try w.key("children");
        try w.beginArray();
        if (n.left) |l| try writeNode(w, l);
        if (n.right) |r| try writeNode(w, r);
        try w.endArray();
        try w.endObject();
    }

    /// Tables, indexes and statistics, for the browser's statistics panel.
    pub fn catalogJson(e: *Engine) ![]const u8 {
        e.out.clearRetainingCapacity();
        var w: json.Writer = .{ .buf = &e.out, .gpa = e.gpa };
        try w.beginObject();
        try w.key("settings");
        try e.writeSettings(&w);
        try w.key("tables");
        try w.beginArray();
        for (e.cat.tables.items) |t| {
            try w.beginObject();
            try w.field("name", t.name);
            try w.field("rows", t.rows.items.len);
            try w.field("analyzed", t.stats != null);
            try w.field("statsRows", t.stats_rows);
            try w.key("indexes");
            try w.beginArray();
            for (t.indexes.items) |ix| {
                try w.beginObject();
                try w.field("name", ix.name);
                try w.field("column", t.columns[ix.col].name);
                try w.endObject();
            }
            try w.endArray();
            try w.key("columns");
            try w.beginArray();
            for (t.columns, 0..) |c, ci| {
                try w.beginObject();
                try w.field("name", c.name);
                try w.field("type", c.ty.name());
                if (t.stats) |st| {
                    const cs = st[ci];
                    try w.field("ndv", cs.ndv);
                    try w.field("nullFrac", cs.null_frac);
                    try w.key("min");
                    if (cs.min) |m| try w.float(m) else try w.nul();
                    try w.key("max");
                    if (cs.max) |m| try w.float(m) else try w.nul();
                    try w.key("histogram");
                    try w.beginArray();
                    for (cs.hist) |h| try w.float(h);
                    try w.endArray();
                    try w.key("mcv");
                    try w.beginArray();
                    for (cs.mcv, cs.mcv_freq) |v, f| {
                        try w.beginObject();
                        try w.key("value");
                        try w.value(v);
                        try w.field("freq", f);
                        try w.endObject();
                    }
                    try w.endArray();
                }
                try w.endObject();
            }
            try w.endArray();
            try w.key("dependencies");
            try w.beginArray();
            for (t.deps) |d| {
                try w.beginObject();
                try w.field("from", t.columns[d.from].name);
                try w.field("to", t.columns[d.to].name);
                try w.field("degree", d.degree);
                try w.endObject();
            }
            try w.endArray();
            try w.endObject();
        }
        try w.endArray();
        try w.endObject();
        return e.out.items;
    }
};
