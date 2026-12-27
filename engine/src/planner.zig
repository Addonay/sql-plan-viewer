//! Turns a parsed SELECT into a physical plan.
//!
//! The planner resolves names, splits the WHERE and ON clauses into conjuncts,
//! picks an access path per table, then searches join orders with dynamic
//! programming over subsets of tables (Selinger-style, bushy plans allowed).
//! Costs are predictions of the same "row touches" the executor counts, so the
//! estimated cost and the measured work in the plan view use one unit.

const std = @import("std");
const ast = @import("ast.zig");
const val = @import("value.zig");
const catalog = @import("catalog.zig");
const Value = val.Value;
const Expr = ast.Expr;
const ColRef = ast.ColRef;
const Table = catalog.Table;

pub const Error = error{ PlanError, OutOfMemory };

/// Work charged for one index probe (hashing the key and finding the bucket).
pub const INDEX_PROBE_COST: f64 = 3;
/// Work charged for inserting one row into a hash join's table (hash, then store),
/// so the planner builds on the smaller input.
pub const HASH_BUILD_COST: f64 = 2;
/// Added to the cost of a method that a SET option turned off, as PostgreSQL does.
pub const DISABLE_COST: f64 = 1e9;
/// Default selectivities when statistics can't say (PostgreSQL uses similar numbers).
pub const DEFAULT_EQ_SEL: f64 = 0.005;
pub const DEFAULT_INEQ_SEL: f64 = 1.0 / 3.0;
pub const DEFAULT_LIKE_SEL: f64 = 0.1;
pub const DEFAULT_OTHER_SEL: f64 = 0.25;
pub const DEFAULT_NDV: f64 = 200;

pub const Settings = struct {
    join_reorder: bool = true,
    enable_hashjoin: bool = true,
    enable_nestloop: bool = true,
    enable_indexscan: bool = true,
    extended_stats: bool = true,
};

pub const Rel = struct { table: *Table, alias: []const u8 };

pub const OpKind = enum {
    seq_scan,
    index_scan,
    nested_loop,
    hash_join,
    index_nl_join,
    aggregate,
    filter,
    sort,
    project,
    distinct,
    limit,

    pub fn label(k: OpKind) []const u8 {
        return switch (k) {
            .seq_scan => "Seq Scan",
            .index_scan => "Index Scan",
            .nested_loop => "Nested Loop",
            .hash_join => "Hash Join",
            .index_nl_join => "Index Nested Loop",
            .aggregate => "Aggregate",
            .filter => "Filter",
            .sort => "Sort",
            .project => "Project",
            .distinct => "Distinct",
            .limit => "Limit",
        };
    }
};

pub const AggSpec = struct { kind: ast.AggKind, arg: ?*Expr };

pub const Node = struct {
    kind: OpKind,
    left: ?*Node = null,
    right: ?*Node = null,
    /// Columns of the output row, for scans and joins.
    schema: []ColRef = &.{},
    width: u32 = 0,
    mask: u16 = 0,

    est_rows: f64 = 0,
    est_self: f64 = 0,
    est_cost: f64 = 0,
    disabled: bool = false,

    rel: u16 = 0,
    index_col: u16 = 0,
    index_key: Value = .null,
    /// Scan: predicates on the table row. Joins: residual predicates on the joined row.
    filters: []*Expr = &.{},
    left_keys: []*Expr = &.{},
    right_keys: []*Expr = &.{},
    probe_key: ?*Expr = null,
    group_keys: []*Expr = &.{},
    aggs: []AggSpec = &.{},
    sort_keys: []*Expr = &.{},
    sort_desc: []bool = &.{},
    exprs: []*Expr = &.{},
    limit: ?u64 = null,
    offset: u64 = 0,

    detail: []const u8 = "",
    filter_text: []const u8 = "",

    actual_rows: u64 = 0,
    actual_work: u64 = 0,
    actual_total: u64 = 0,
    loops: u64 = 0,
    ran: bool = false,
};

pub const SearchEntry = struct { mask: u16, rows: f64, cost: f64, kind: OpKind };

pub const Plan = struct {
    root: *Node,
    rels: []Rel,
    column_names: [][]const u8,
    search: []SearchEntry,
    plans_considered: u64,
    strategy: []const u8,
};

const Pred = struct {
    e: *Expr,
    mask: u16,
    sel: f64,
    used: bool = false,
};

fn bitCount(m: u16) u32 {
    return @popCount(m);
}

pub const Planner = struct {
    arena: std.mem.Allocator,
    cat: *catalog.Catalog,
    settings: Settings,
    rels: std.ArrayList(Rel) = .empty,
    err: []const u8 = "",
    considered: u64 = 0,

    fn fail(p: *Planner, comptime fmt: []const u8, args: anytype) Error {
        p.err = try std.fmt.allocPrint(p.arena, fmt, args);
        return error.PlanError;
    }

    fn newExpr(p: *Planner, e: Expr) Error!*Expr {
        const ptr = try p.arena.create(Expr);
        ptr.* = e;
        return ptr;
    }

    fn newNode(p: *Planner, n: Node) Error!*Node {
        const ptr = try p.arena.create(Node);
        ptr.* = n;
        return ptr;
    }

    // ----------------------------------------------------------------- names

    fn resolveColumn(p: *Planner, table: ?[]const u8, name: []const u8) Error!ColRef {
        var found: ?ColRef = null;
        for (p.rels.items, 0..) |r, ri| {
            if (table) |t| if (!std.ascii.eqlIgnoreCase(t, r.alias)) continue;
            if (r.table.colIndex(name)) |ci| {
                if (found != null) return p.fail("column '{s}' is ambiguous; prefix it with a table name", .{name});
                found = .{ .rel = @intCast(ri), .col = ci };
            }
        }
        if (found) |f| return f;
        if (table) |t| {
            for (p.rels.items) |r| if (std.ascii.eqlIgnoreCase(t, r.alias))
                return p.fail("table '{s}' has no column '{s}'", .{ r.table.name, name });
            return p.fail("no table named '{s}' in FROM", .{t});
        }
        return p.fail("no column named '{s}'", .{name});
    }

    /// Copies an expression, replacing column names with resolved refs.
    fn resolve(p: *Planner, e: *const Expr) Error!*Expr {
        return switch (e.*) {
            .column => |c| p.newExpr(.{ .ref = try p.resolveColumn(c.table, c.name) }),
            .literal, .ref, .slot => p.newExpr(e.*),
            .unary => |u| p.newExpr(.{ .unary = .{ .op = u.op, .e = try p.resolve(u.e) } }),
            .binary => |b| p.newExpr(.{ .binary = .{ .op = b.op, .l = try p.resolve(b.l), .r = try p.resolve(b.r) } }),
            .is_null => |x| p.newExpr(.{ .is_null = .{ .e = try p.resolve(x.e), .negated = x.negated } }),
            .between => |x| p.newExpr(.{ .between = .{ .e = try p.resolve(x.e), .lo = try p.resolve(x.lo), .hi = try p.resolve(x.hi), .negated = x.negated } }),
            .in_list => |x| blk: {
                const items = try p.arena.alloc(*Expr, x.items.len);
                for (x.items, 0..) |it, i| items[i] = try p.resolve(it);
                break :blk p.newExpr(.{ .in_list = .{ .e = try p.resolve(x.e), .items = items, .negated = x.negated } });
            },
            .like => |x| p.newExpr(.{ .like = .{ .e = try p.resolve(x.e), .pattern = try p.resolve(x.pattern), .negated = x.negated } }),
            .func => |f| blk: {
                const args = try p.arena.alloc(*Expr, f.args.len);
                for (f.args, 0..) |a, i| args[i] = try p.resolve(a);
                break :blk p.newExpr(.{ .func = .{ .name = f.name, .args = args, .star = f.star } });
            },
        };
    }

    fn maskOf(e: *const Expr) u16 {
        return switch (e.*) {
            .ref => |r| @as(u16, 1) << @intCast(r.rel),
            .literal, .slot, .column => 0,
            .unary => |u| maskOf(u.e),
            .binary => |b| maskOf(b.l) | maskOf(b.r),
            .is_null => |x| maskOf(x.e),
            .between => |x| maskOf(x.e) | maskOf(x.lo) | maskOf(x.hi),
            .in_list => |x| blk: {
                var m = maskOf(x.e);
                for (x.items) |it| m |= maskOf(it);
                break :blk m;
            },
            .like => |x| maskOf(x.e) | maskOf(x.pattern),
            .func => |f| blk: {
                var m: u16 = 0;
                for (f.args) |a| m |= maskOf(a);
                break :blk m;
            },
        };
    }

    fn containsAgg(e: *const Expr) bool {
        if (e.aggKind() != null) return true;
        return switch (e.*) {
            .literal, .slot, .column, .ref => false,
            .unary => |u| containsAgg(u.e),
            .binary => |b| containsAgg(b.l) or containsAgg(b.r),
            .is_null => |x| containsAgg(x.e),
            .between => |x| containsAgg(x.e) or containsAgg(x.lo) or containsAgg(x.hi),
            .in_list => |x| blk: {
                if (containsAgg(x.e)) break :blk true;
                for (x.items) |it| if (containsAgg(it)) break :blk true;
                break :blk false;
            },
            .like => |x| containsAgg(x.e) or containsAgg(x.pattern),
            .func => |f| blk: {
                for (f.args) |a| if (containsAgg(a)) break :blk true;
                break :blk false;
            },
        };
    }

    /// Copies an expression, replacing refs with their position in `schema`.
    pub fn bind(p: *Planner, e: *const Expr, schema: []const ColRef) Error!*Expr {
        return switch (e.*) {
            .ref => |r| blk: {
                for (schema, 0..) |s, i| if (s.eql(r)) break :blk p.newExpr(.{ .slot = @intCast(i) });
                break :blk p.fail("internal: column not available to operator", .{});
            },
            .literal, .slot => p.newExpr(e.*),
            .column => p.fail("internal: unresolved column", .{}),
            .unary => |u| p.newExpr(.{ .unary = .{ .op = u.op, .e = try p.bind(u.e, schema) } }),
            .binary => |b| p.newExpr(.{ .binary = .{ .op = b.op, .l = try p.bind(b.l, schema), .r = try p.bind(b.r, schema) } }),
            .is_null => |x| p.newExpr(.{ .is_null = .{ .e = try p.bind(x.e, schema), .negated = x.negated } }),
            .between => |x| p.newExpr(.{ .between = .{ .e = try p.bind(x.e, schema), .lo = try p.bind(x.lo, schema), .hi = try p.bind(x.hi, schema), .negated = x.negated } }),
            .in_list => |x| blk: {
                const items = try p.arena.alloc(*Expr, x.items.len);
                for (x.items, 0..) |it, i| items[i] = try p.bind(it, schema);
                break :blk p.newExpr(.{ .in_list = .{ .e = try p.bind(x.e, schema), .items = items, .negated = x.negated } });
            },
            .like => |x| p.newExpr(.{ .like = .{ .e = try p.bind(x.e, schema), .pattern = try p.bind(x.pattern, schema), .negated = x.negated } }),
            .func => |f| blk: {
                if (e.aggKind() != null) break :blk p.fail("aggregate functions are not allowed here", .{});
                const args = try p.arena.alloc(*Expr, f.args.len);
                for (f.args, 0..) |a, i| args[i] = try p.bind(a, schema);
                break :blk p.newExpr(.{ .func = .{ .name = f.name, .args = args, .star = f.star } });
            },
        };
    }

    fn bindAll(p: *Planner, es: []const *Expr, schema: []const ColRef) Error![]*Expr {
        const out = try p.arena.alloc(*Expr, es.len);
        for (es, 0..) |e, i| out[i] = try p.bind(e, schema);
        return out;
    }

    // ------------------------------------------------------------- printing

    pub fn exprText(p: *Planner, e: *const Expr) Error![]const u8 {
        var buf: std.ArrayList(u8) = .empty;
        try p.writeExpr(&buf, e, false);
        return buf.items;
    }

    fn writeExpr(p: *Planner, buf: *std.ArrayList(u8), e: *const Expr, paren: bool) Error!void {
        const a = p.arena;
        switch (e.*) {
            .literal => |v| switch (v) {
                .null => try buf.appendSlice(a, "NULL"),
                .int => |i| try buf.print(a, "{d}", .{i}),
                .float => |f| try buf.print(a, "{d}", .{f}),
                .text => |t| {
                    try buf.append(a, '\'');
                    for (t) |c| {
                        if (c == '\'') try buf.append(a, '\'');
                        try buf.append(a, c);
                    }
                    try buf.append(a, '\'');
                },
            },
            .column => |c| {
                if (c.table) |t| try buf.print(a, "{s}.", .{t});
                try buf.appendSlice(a, c.name);
            },
            .ref => |r| {
                const rel = p.rels.items[r.rel];
                if (p.rels.items.len > 1) try buf.print(a, "{s}.", .{rel.alias});
                try buf.appendSlice(a, rel.table.columns[r.col].name);
            },
            .slot => |s| try buf.print(a, "${d}", .{s}),
            .unary => |u| {
                try buf.appendSlice(a, if (u.op == .neg) "-" else "NOT ");
                try p.writeExpr(buf, u.e, true);
            },
            .binary => |b| {
                if (paren) try buf.append(a, '(');
                try p.writeExpr(buf, b.l, true);
                try buf.print(a, " {s} ", .{b.op.symbol()});
                try p.writeExpr(buf, b.r, true);
                if (paren) try buf.append(a, ')');
            },
            .is_null => |x| {
                try p.writeExpr(buf, x.e, true);
                try buf.appendSlice(a, if (x.negated) " IS NOT NULL" else " IS NULL");
            },
            .between => |x| {
                if (paren) try buf.append(a, '(');
                try p.writeExpr(buf, x.e, true);
                try buf.appendSlice(a, if (x.negated) " NOT BETWEEN " else " BETWEEN ");
                try p.writeExpr(buf, x.lo, true);
                try buf.appendSlice(a, " AND ");
                try p.writeExpr(buf, x.hi, true);
                if (paren) try buf.append(a, ')');
            },
            .in_list => |x| {
                try p.writeExpr(buf, x.e, true);
                try buf.appendSlice(a, if (x.negated) " NOT IN (" else " IN (");
                for (x.items, 0..) |it, i| {
                    if (i > 0) try buf.appendSlice(a, ", ");
                    try p.writeExpr(buf, it, false);
                }
                try buf.append(a, ')');
            },
            .like => |x| {
                try p.writeExpr(buf, x.e, true);
                try buf.appendSlice(a, if (x.negated) " NOT LIKE " else " LIKE ");
                try p.writeExpr(buf, x.pattern, true);
            },
            .func => |f| {
                try buf.print(a, "{s}(", .{f.name});
                if (f.star) try buf.append(a, '*');
                for (f.args, 0..) |arg, i| {
                    if (i > 0) try buf.appendSlice(a, ", ");
                    try p.writeExpr(buf, arg, false);
                }
                try buf.append(a, ')');
            },
        }
    }

    fn joinTexts(p: *Planner, preds: []const *Expr) Error![]const u8 {
        var buf: std.ArrayList(u8) = .empty;
        for (preds, 0..) |e, i| {
            if (i > 0) try buf.appendSlice(p.arena, " AND ");
            try p.writeExpr(&buf, e, preds.len > 1);
        }
        return buf.items;
    }

    // ---------------------------------------------------------- estimation

    fn colStats(p: *Planner, r: ColRef) ?catalog.ColStats {
        const t = p.rels.items[r.rel].table;
        const s = t.stats orelse return null;
        return s[r.col];
    }

    fn ndvOf(p: *Planner, r: ColRef) f64 {
        const t = p.rels.items[r.rel].table;
        if (p.colStats(r)) |cs| {
            // Scale the analyzed distinct count if the table grew since ANALYZE.
            if (t.stats_rows > 0 and t.rowCount() > t.stats_rows) return @max(1, cs.ndv * t.rowCount() / t.stats_rows);
            return @max(1, cs.ndv);
        }
        return @max(1, @min(DEFAULT_NDV, t.rowCount()));
    }

    fn eqSel(p: *Planner, r: ColRef, v: Value) f64 {
        if (v == .null) return 0;
        const cs = p.colStats(r) orelse return 1.0 / p.ndvOf(r);
        var mcv_total: f64 = 0;
        for (cs.mcv, cs.mcv_freq) |m, f| {
            if (val.eql(m, v, false)) return f;
            mcv_total += f;
        }
        if (v.asFloat()) |x| {
            if (cs.min) |mn| if (x < mn or x > cs.max.?) return 0;
        }
        const rest = @max(1, cs.ndv - @as(f64, @floatFromInt(cs.mcv.len)));
        return @max(0, (1 - cs.null_frac - mcv_total) / rest);
    }

    /// Fraction of non-null rows with value below `x`, from the histogram.
    fn fractionBelow(cs: catalog.ColStats, x: f64) f64 {
        const h = cs.hist;
        if (h.len < 2) return DEFAULT_INEQ_SEL;
        if (x <= h[0]) return 0;
        if (x > h[h.len - 1]) return 1;
        const nb: f64 = @floatFromInt(h.len - 1);
        var b: usize = 0;
        while (b + 1 < h.len and h[b + 1] < x) b += 1;
        const lo = h[b];
        const hi = h[@min(b + 1, h.len - 1)];
        const within: f64 = if (hi > lo) (x - lo) / (hi - lo) else 0.5;
        return (@as(f64, @floatFromInt(b)) + within) / nb;
    }

    fn rangeSel(p: *Planner, r: ColRef, op: ast.BinOp, v: Value) f64 {
        const cs = p.colStats(r) orelse return DEFAULT_INEQ_SEL;
        const x = v.asFloat() orelse return DEFAULT_INEQ_SEL;
        if (cs.hist.len < 2) return DEFAULT_INEQ_SEL;
        const below = fractionBelow(cs, x);
        const eq = p.eqSel(r, v) / @max(1e-9, 1 - cs.null_frac);
        const nn = 1 - cs.null_frac;
        const frac = switch (op) {
            .lt => below,
            .le => below + eq,
            .gt => 1 - below - eq,
            .ge => 1 - below,
            else => DEFAULT_INEQ_SEL,
        };
        return std.math.clamp(frac, 0, 1) * nn;
    }

    const ColLit = struct { col: ColRef, lit: Value, op: ast.BinOp };

    fn asColLit(e: *const Expr) ?ColLit {
        if (e.* != .binary or !e.binary.op.isComparison()) return null;
        const b = e.binary;
        if (b.l.* == .ref and b.r.* == .literal) return .{ .col = b.l.ref, .lit = b.r.literal, .op = b.op };
        if (b.r.* == .ref and b.l.* == .literal) return .{ .col = b.r.ref, .lit = b.l.literal, .op = b.op.flip() };
        return null;
    }

    fn predSel(p: *Planner, e: *const Expr) f64 {
        switch (e.*) {
            .binary => |b| switch (b.op) {
                .@"and" => return p.predSel(b.l) * p.predSel(b.r),
                .@"or" => {
                    const x = p.predSel(b.l);
                    const y = p.predSel(b.r);
                    return x + y - x * y;
                },
                .eq, .ne, .lt, .le, .gt, .ge => {
                    if (asColLit(e)) |cl| {
                        return switch (cl.op) {
                            .eq => p.eqSel(cl.col, cl.lit),
                            .ne => @max(0, 1 - p.eqSel(cl.col, cl.lit) - p.nullFrac(cl.col)),
                            else => p.rangeSel(cl.col, cl.op, cl.lit),
                        };
                    }
                    if (b.l.* == .ref and b.r.* == .ref) {
                        if (b.op == .eq) return 1.0 / @max(p.ndvOf(b.l.ref), p.ndvOf(b.r.ref));
                        if (b.op == .ne) return 1 - 1.0 / @max(p.ndvOf(b.l.ref), p.ndvOf(b.r.ref));
                        return DEFAULT_INEQ_SEL;
                    }
                    return if (b.op == .eq) DEFAULT_EQ_SEL else if (b.op == .ne) 1 - DEFAULT_EQ_SEL else DEFAULT_INEQ_SEL;
                },
                else => return DEFAULT_OTHER_SEL,
            },
            .unary => |u| if (u.op == .not) return 1 - p.predSel(u.e) else return DEFAULT_OTHER_SEL,
            .is_null => |x| {
                if (x.e.* == .ref) {
                    const nf = p.nullFrac(x.e.ref);
                    return if (x.negated) 1 - nf else nf;
                }
                return if (x.negated) 0.995 else DEFAULT_EQ_SEL;
            },
            .between => |x| {
                var s: f64 = DEFAULT_INEQ_SEL * DEFAULT_INEQ_SEL * 2;
                if (x.e.* == .ref and x.lo.* == .literal and x.hi.* == .literal) {
                    const ge = p.rangeSel(x.e.ref, .ge, x.lo.literal);
                    const le = p.rangeSel(x.e.ref, .le, x.hi.literal);
                    s = std.math.clamp(ge + le - (1 - p.nullFrac(x.e.ref)), 0, 1);
                }
                return if (x.negated) 1 - s else s;
            },
            .in_list => |x| {
                var s: f64 = 0;
                for (x.items) |it| {
                    s += if (x.e.* == .ref and it.* == .literal) p.eqSel(x.e.ref, it.literal) else DEFAULT_EQ_SEL;
                }
                s = @min(1, s);
                return if (x.negated) 1 - s else s;
            },
            .like => |x| return if (x.negated) 1 - DEFAULT_LIKE_SEL else DEFAULT_LIKE_SEL,
            .literal => |v| return if (v.truthy()) 1 else 0,
            else => return DEFAULT_OTHER_SEL,
        }
    }

    fn nullFrac(p: *Planner, r: ColRef) f64 {
        return if (p.colStats(r)) |cs| cs.null_frac else 0;
    }

    /// Combined selectivity of conjuncts on one table. Assumes independence, except
    /// where CREATE STATISTICS found a functional dependency between two columns
    /// that both have an equality test (PostgreSQL's dependency formula).
    fn conjSel(p: *Planner, preds: []const Pred) f64 {
        var sel: f64 = 1;
        var eq_cols: [16]ColRef = undefined;
        var eq_sels: [16]f64 = undefined;
        var n_eq: usize = 0;
        for (preds) |pr| {
            if (asColLit(pr.e)) |cl| if (cl.op == .eq and n_eq < eq_cols.len) {
                eq_cols[n_eq] = cl.col;
                eq_sels[n_eq] = pr.sel;
                n_eq += 1;
                continue;
            };
            sel *= pr.sel;
        }
        var implied: [16]bool = @splat(false);
        var determinant: [16]bool = @splat(false);
        if (p.settings.extended_stats and n_eq >= 2) {
            const t = p.rels.items[eq_cols[0].rel].table;
            while (true) {
                var best_d: f64 = 0;
                var bi: usize = 0;
                var bj: usize = 0;
                for (0..n_eq) |i| for (0..n_eq) |j| {
                    if (i == j or implied[j] or implied[i] or determinant[j]) continue;
                    if (eq_cols[i].rel != eq_cols[j].rel) continue;
                    for (t.deps) |d| if (d.from == eq_cols[i].col and d.to == eq_cols[j].col and d.degree > best_d) {
                        best_d = d.degree;
                        bi = i;
                        bj = j;
                    };
                };
                if (best_d < 0.5) break;
                implied[bj] = true;
                determinant[bi] = true;
                eq_sels[bj] = best_d + (1 - best_d) * eq_sels[bj];
            }
        }
        for (0..n_eq) |i| sel *= eq_sels[i];
        return sel;
    }

    // ------------------------------------------------------- access paths

    fn baseRows(p: *Planner, rel: u16, local: []const Pred) f64 {
        const n = p.rels.items[rel].table.rowCount();
        return @max(1, n * p.conjSel(local));
    }

    fn accessPath(p: *Planner, rel: u16, local: []Pred) Error!*Node {
        const r = p.rels.items[rel];
        const t = r.table;
        const n = t.rowCount();
        var schema = try p.arena.alloc(ColRef, t.columns.len);
        for (0..t.columns.len) |i| schema[i] = .{ .rel = rel, .col = @intCast(i) };
        const est_rows = p.baseRows(rel, local);
        const mask: u16 = @as(u16, 1) << @intCast(rel);

        var exprs = try p.arena.alloc(*Expr, local.len);
        for (local, 0..) |pr, i| exprs[i] = pr.e;

        const seq_detail = if (std.mem.eql(u8, r.alias, t.name))
            try std.fmt.allocPrint(p.arena, "{s}", .{t.name})
        else
            try std.fmt.allocPrint(p.arena, "{s} AS {s}", .{ t.name, r.alias });

        var best = try p.newNode(.{
            .kind = .seq_scan,
            .schema = schema,
            .width = @intCast(t.columns.len),
            .mask = mask,
            .rel = rel,
            .est_rows = est_rows,
            .est_self = n,
            .est_cost = n,
            .filters = try p.bindAll(exprs, schema),
            .filter_text = try p.joinTexts(exprs),
            .detail = seq_detail,
        });
        p.considered += 1;

        // An equality test against a constant on an indexed column can use the index.
        for (local, 0..) |pr, pi| {
            const cl = asColLit(pr.e) orelse continue;
            if (cl.op != .eq or cl.lit == .null) continue;
            const ix = t.indexOn(cl.col.col) orelse continue;
            p.considered += 1;
            const matches = n * pr.sel;
            var cost = INDEX_PROBE_COST + matches;
            const disabled = !p.settings.enable_indexscan;
            if (disabled) cost += DISABLE_COST;
            if (cost >= best.est_cost) continue;
            var rest: std.ArrayList(*Expr) = .empty;
            for (local, 0..) |q, qi| if (qi != pi) try rest.append(p.arena, q.e);
            best = try p.newNode(.{
                .kind = .index_scan,
                .schema = schema,
                .width = @intCast(t.columns.len),
                .mask = mask,
                .rel = rel,
                .index_col = cl.col.col,
                .index_key = cl.lit,
                .est_rows = est_rows,
                .est_self = cost,
                .est_cost = cost,
                .disabled = disabled,
                .filters = try p.bindAll(rest.items, schema),
                .filter_text = try p.joinTexts(rest.items),
                .detail = try std.fmt.allocPrint(p.arena, "{s} using {s} ({s})", .{ seq_detail, ix.name, try p.exprText(pr.e) }),
            });
        }
        return best;
    }

    // ----------------------------------------------------------- join search

    const JoinCtx = struct {
        preds: []Pred,
        local: [][]Pred,
        card: []f64,
        singles: []*Node,
    };

    fn cardinality(p: *Planner, ctx: *JoinCtx, mask: u16) f64 {
        if (ctx.card[mask] >= 0) return ctx.card[mask];
        var c: f64 = 1;
        var m = mask;
        while (m != 0) {
            const r: u16 = @intCast(@ctz(m));
            c *= p.baseRows(r, ctx.local[r]);
            m &= m - 1;
        }
        for (ctx.preds) |pr| {
            if (bitCount(pr.mask) >= 2 and pr.mask & mask == pr.mask) c *= pr.sel;
        }
        c = @max(1, c);
        ctx.card[mask] = c;
        return c;
    }

    fn connected(ctx: *JoinCtx, a: u16, b: u16) bool {
        for (ctx.preds) |pr| {
            if (bitCount(pr.mask) >= 2 and pr.mask & (a | b) == pr.mask and pr.mask & a != 0 and pr.mask & b != 0) return true;
        }
        return false;
    }

    /// Best physical join of `l` (left/outer/probe side) and `r` (right/inner/build side).
    fn bestJoin(p: *Planner, ctx: *JoinCtx, l: *Node, r: *Node) Error!*Node {
        const mask = l.mask | r.mask;
        const out_rows = p.cardinality(ctx, mask);
        var schema = try p.arena.alloc(ColRef, l.schema.len + r.schema.len);
        @memcpy(schema[0..l.schema.len], l.schema);
        @memcpy(schema[l.schema.len..], r.schema);
        const width: u32 = @intCast(schema.len);

        // Predicates that become evaluable at this join.
        var join_preds: std.ArrayList(*Pred) = .empty;
        for (ctx.preds) |*pr| {
            if (bitCount(pr.mask) >= 2 and pr.mask & mask == pr.mask and pr.mask & l.mask != 0 and pr.mask & r.mask != 0)
                try join_preds.append(p.arena, pr);
        }
        // Equi-join keys: a column of one side equal to a column of the other.
        var lkeys: std.ArrayList(*Expr) = .empty;
        var rkeys: std.ArrayList(*Expr) = .empty;
        var key_sel: f64 = 1;
        var residual: std.ArrayList(*Expr) = .empty;
        var key_texts: std.ArrayList(*Expr) = .empty;
        for (join_preds.items) |pr| {
            const e = pr.e;
            if (e.* == .binary and e.binary.op == .eq) {
                const lm = maskOf(e.binary.l);
                const rm = maskOf(e.binary.r);
                if (lm != 0 and rm != 0 and lm & l.mask == lm and rm & r.mask == rm) {
                    try lkeys.append(p.arena, e.binary.l);
                    try rkeys.append(p.arena, e.binary.r);
                    try key_texts.append(p.arena, e);
                    key_sel *= pr.sel;
                    continue;
                }
                if (lm != 0 and rm != 0 and lm & r.mask == lm and rm & l.mask == rm) {
                    try lkeys.append(p.arena, e.binary.r);
                    try rkeys.append(p.arena, e.binary.l);
                    try key_texts.append(p.arena, e);
                    key_sel *= pr.sel;
                    continue;
                }
            }
            try residual.append(p.arena, e);
        }
        var all_join: std.ArrayList(*Expr) = .empty;
        for (join_preds.items) |pr| try all_join.append(p.arena, pr.e);

        const base_cost = l.est_cost + r.est_cost;
        var best: ?*Node = null;

        // Nested loop: compare every pair.
        {
            p.considered += 1;
            var self = l.est_rows * r.est_rows;
            const disabled = !p.settings.enable_nestloop;
            if (disabled) self += DISABLE_COST;
            best = try p.newNode(.{
                .kind = .nested_loop,
                .left = l,
                .right = r,
                .schema = schema,
                .width = width,
                .mask = mask,
                .est_rows = out_rows,
                .est_self = self,
                .est_cost = base_cost + self,
                .disabled = disabled,
                .filters = try p.bindAll(all_join.items, schema),
                .detail = if (all_join.items.len == 0) "cross product" else try p.joinTexts(all_join.items),
            });
        }

        // Hash join: build a hash table on the right input, probe with the left.
        if (lkeys.items.len > 0) {
            p.considered += 1;
            const candidates = @max(1, l.est_rows * r.est_rows * key_sel);
            var self = HASH_BUILD_COST * r.est_rows + l.est_rows + candidates;
            const disabled = !p.settings.enable_hashjoin;
            if (disabled) self += DISABLE_COST;
            if (base_cost + self < best.?.est_cost) {
                best = try p.newNode(.{
                    .kind = .hash_join,
                    .left = l,
                    .right = r,
                    .schema = schema,
                    .width = width,
                    .mask = mask,
                    .est_rows = out_rows,
                    .est_self = self,
                    .est_cost = base_cost + self,
                    .disabled = disabled,
                    .left_keys = try p.bindAll(lkeys.items, l.schema),
                    .right_keys = try p.bindAll(rkeys.items, r.schema),
                    .filters = try p.bindAll(residual.items, schema),
                    .filter_text = try p.joinTexts(residual.items),
                    .detail = try p.joinTexts(key_texts.items),
                });
            }
        }

        // Index nested loop: for each left row, probe an index on the right table.
        if (bitCount(r.mask) == 1 and (r.kind == .seq_scan or r.kind == .index_scan)) {
            const rel = r.rel;
            const t = p.rels.items[rel].table;
            for (key_texts.items, 0..) |kt, ki| {
                const rk = rkeys.items[ki];
                if (rk.* != .ref) continue;
                const ix = t.indexOn(rk.ref.col) orelse continue;
                p.considered += 1;
                const n = t.rowCount();
                const per_probe = n / p.ndvOf(rk.ref);
                var self = l.est_rows * (INDEX_PROBE_COST + per_probe);
                const disabled = !p.settings.enable_indexscan;
                if (disabled) self += DISABLE_COST;
                const cost = l.est_cost + self;
                if (cost >= best.?.est_cost) continue;
                // Right-side local filters run on each fetched row, plus other join predicates.
                var rest: std.ArrayList(*Expr) = .empty;
                for (all_join.items) |e| if (e != kt) try rest.append(p.arena, e);
                var local_exprs: std.ArrayList(*Expr) = .empty;
                for (ctx.local[rel]) |pr| try local_exprs.append(p.arena, pr.e);
                // The inner index scan runs once per outer row; its numbers are totals
                // over all of those loops, and the join itself only glues rows together.
                const rnode = try p.newNode(.{
                    .kind = .index_scan,
                    .schema = r.schema,
                    .width = r.width,
                    .mask = r.mask,
                    .rel = rel,
                    .index_col = rk.ref.col,
                    .est_rows = @max(1, l.est_rows * per_probe * (if (n > 0) p.baseRows(rel, ctx.local[rel]) / n else 1)),
                    .est_self = self,
                    .est_cost = self,
                    .disabled = disabled,
                    .filters = try p.bindAll(local_exprs.items, r.schema),
                    .filter_text = try p.joinTexts(local_exprs.items),
                    .detail = try std.fmt.allocPrint(p.arena, "{s} using {s} (per outer row)", .{
                        if (std.mem.eql(u8, p.rels.items[rel].alias, t.name)) t.name else try std.fmt.allocPrint(p.arena, "{s} AS {s}", .{ t.name, p.rels.items[rel].alias }),
                        ix.name,
                    }),
                });
                best = try p.newNode(.{
                    .kind = .index_nl_join,
                    .left = l,
                    .right = rnode,
                    .schema = schema,
                    .width = width,
                    .mask = mask,
                    .rel = rel,
                    .index_col = rk.ref.col,
                    .est_rows = out_rows,
                    .est_cost = cost,
                    .disabled = disabled,
                    .est_self = 0,
                    .probe_key = try p.bind(lkeys.items[ki], l.schema),
                    .filters = try p.bindAll(rest.items, schema),
                    .filter_text = try p.joinTexts(rest.items),
                    .detail = try p.exprText(kt),
                });
            }
        }
        return best.?;
    }

    fn joinSearch(p: *Planner, ctx: *JoinCtx, search: *std.ArrayList(SearchEntry), strategy: *[]const u8) Error!*Node {
        const n: u16 = @intCast(p.rels.items.len);
        if (n == 1) return ctx.singles[0];
        const full: u16 = (@as(u16, 1) << @intCast(n)) - 1;

        if (!p.settings.join_reorder) {
            strategy.* = "written order (join_reorder = off)";
            var cur = ctx.singles[0];
            for (1..n) |i| {
                cur = try p.bestJoin(ctx, cur, ctx.singles[i]);
                try search.append(p.arena, .{ .mask = cur.mask, .rows = cur.est_rows, .cost = cur.est_cost, .kind = cur.kind });
            }
            return cur;
        }

        if (n > 10) {
            // Greedy: start from the smallest input and keep adding the cheapest join.
            strategy.* = "greedy (more than 10 tables)";
            var used: u16 = 0;
            var cur = ctx.singles[0];
            for (ctx.singles) |s| if (s.est_rows < cur.est_rows) {
                cur = s;
            };
            used = cur.mask;
            while (used != full) {
                var best: ?*Node = null;
                for (ctx.singles) |s| {
                    if (s.mask & used != 0) continue;
                    if (!connected(ctx, used, s.mask) and best != null) continue;
                    const cand = try p.bestJoin(ctx, cur, s);
                    if (best == null or cand.est_cost < best.?.est_cost) best = cand;
                }
                cur = best.?;
                used = cur.mask;
                try search.append(p.arena, .{ .mask = cur.mask, .rows = cur.est_rows, .cost = cur.est_cost, .kind = cur.kind });
            }
            return cur;
        }

        strategy.* = "dynamic programming over table subsets";
        const best = try p.arena.alloc(?*Node, @as(usize, full) + 1);
        @memset(best, null);
        for (ctx.singles) |s| best[s.mask] = s;
        var size: u32 = 2;
        while (size <= n) : (size += 1) {
            var mask: u16 = 1;
            while (mask <= full) : (mask += 1) {
                if (bitCount(mask) != size) continue;
                // Two passes: connected splits first; cross products only if needed.
                var pass: u8 = 0;
                while (pass < 2 and best[mask] == null) : (pass += 1) {
                    var sub: u16 = (mask - 1) & mask;
                    while (sub != 0) : (sub = (sub - 1) & mask) {
                        const other = mask ^ sub;
                        const l = best[sub] orelse continue;
                        const r = best[other] orelse continue;
                        if (pass == 0 and !connected(ctx, sub, other)) continue;
                        const cand = try p.bestJoin(ctx, l, r);
                        if (best[mask] == null or cand.est_cost < best[mask].?.est_cost) best[mask] = cand;
                    }
                }
                if (best[mask]) |b| try search.append(p.arena, .{ .mask = mask, .rows = b.est_rows, .cost = b.est_cost, .kind = b.kind });
            }
        }
        return best[full].?;
    }

    // --------------------------------------------------------- aggregation

    const AggCtx = struct {
        keys: []*Expr,
        aggs: std.ArrayList(*Expr) = .empty,
    };

    /// Rewrites a post-aggregation expression to read the aggregate's output row:
    /// group keys first, then aggregate results.
    fn rewriteAgg(p: *Planner, ctx: *AggCtx, e: *const Expr) Error!*Expr {
        for (ctx.keys, 0..) |k, i| if (ast.exprEql(k, e)) return p.newExpr(.{ .slot = @intCast(i) });
        if (e.aggKind() != null) {
            for (e.func.args) |a| if (containsAgg(a)) return p.fail("aggregate functions cannot be nested", .{});
            for (ctx.aggs.items, 0..) |a, i| if (ast.exprEql(a, e)) return p.newExpr(.{ .slot = @intCast(ctx.keys.len + i) });
            try ctx.aggs.append(p.arena, @constCast(e));
            return p.newExpr(.{ .slot = @intCast(ctx.keys.len + ctx.aggs.items.len - 1) });
        }
        return switch (e.*) {
            .ref => |r| p.fail("column '{s}' must appear in GROUP BY or be used in an aggregate", .{p.rels.items[r.rel].table.columns[r.col].name}),
            .literal, .slot => p.newExpr(e.*),
            .column => p.fail("internal: unresolved column", .{}),
            .unary => |u| p.newExpr(.{ .unary = .{ .op = u.op, .e = try p.rewriteAgg(ctx, u.e) } }),
            .binary => |b| p.newExpr(.{ .binary = .{ .op = b.op, .l = try p.rewriteAgg(ctx, b.l), .r = try p.rewriteAgg(ctx, b.r) } }),
            .is_null => |x| p.newExpr(.{ .is_null = .{ .e = try p.rewriteAgg(ctx, x.e), .negated = x.negated } }),
            .between => |x| p.newExpr(.{ .between = .{ .e = try p.rewriteAgg(ctx, x.e), .lo = try p.rewriteAgg(ctx, x.lo), .hi = try p.rewriteAgg(ctx, x.hi), .negated = x.negated } }),
            .in_list => |x| blk: {
                const items = try p.arena.alloc(*Expr, x.items.len);
                for (x.items, 0..) |it, i| items[i] = try p.rewriteAgg(ctx, it);
                break :blk p.newExpr(.{ .in_list = .{ .e = try p.rewriteAgg(ctx, x.e), .items = items, .negated = x.negated } });
            },
            .like => |x| p.newExpr(.{ .like = .{ .e = try p.rewriteAgg(ctx, x.e), .pattern = try p.rewriteAgg(ctx, x.pattern), .negated = x.negated } }),
            .func => |f| blk: {
                const args = try p.arena.alloc(*Expr, f.args.len);
                for (f.args, 0..) |a, i| args[i] = try p.rewriteAgg(ctx, a);
                break :blk p.newExpr(.{ .func = .{ .name = f.name, .args = args, .star = f.star } });
            },
        };
    }

    // ---------------------------------------------------------------- main

    fn splitAnd(p: *Planner, e: *Expr, out: *std.ArrayList(*Expr)) Error!void {
        if (e.* == .binary and e.binary.op == .@"and") {
            try p.splitAnd(e.binary.l, out);
            try p.splitAnd(e.binary.r, out);
        } else try out.append(p.arena, e);
    }

    /// ORDER BY, GROUP BY and HAVING may name a select alias or a position.
    fn substituteAlias(p: *Planner, e: *Expr, items: []const ItemOut, allow_position: bool) Error!*Expr {
        if (allow_position and e.* == .literal and e.literal == .int) {
            const pos = e.literal.int;
            if (pos < 1 or pos > items.len) return p.fail("position {d} is not in the select list", .{pos});
            return items[@intCast(pos - 1)].raw;
        }
        if (e.* == .column and e.column.table == null) {
            for (items) |it| if (it.alias) |a| if (std.ascii.eqlIgnoreCase(a, e.column.name)) {
                // Prefer a real column of that name if one exists and differs.
                var is_col = false;
                for (p.rels.items) |r| if (r.table.colIndex(e.column.name) != null) {
                    is_col = true;
                };
                if (!is_col or it.raw.* == .column) return it.raw;
            };
        }
        return e;
    }

    const ItemOut = struct { raw: *Expr, alias: ?[]const u8, name: []const u8 };

    pub fn planSelect(p: *Planner, s: *const ast.Select) Error!Plan {
        // FROM
        for (s.from) |f| {
            const t = p.cat.get(f.table) orelse return p.fail("no table named '{s}'", .{f.table});
            for (p.rels.items) |r| if (std.ascii.eqlIgnoreCase(r.alias, f.alias))
                return p.fail("table name '{s}' is used twice in FROM; give one an alias", .{f.alias});
            try p.rels.append(p.arena, .{ .table = t, .alias = f.alias });
        }
        const nrels: u16 = @intCast(p.rels.items.len);

        // Select list, with * expanded.
        var items: std.ArrayList(ItemOut) = .empty;
        for (s.items) |it| switch (it) {
            .star => |tbl| {
                var any = false;
                for (p.rels.items) |r| {
                    if (tbl) |tn| if (!std.ascii.eqlIgnoreCase(tn, r.alias)) continue;
                    any = true;
                    for (r.table.columns) |c| {
                        const e = try p.newExpr(.{ .column = .{ .table = r.alias, .name = c.name } });
                        try items.append(p.arena, .{ .raw = e, .alias = null, .name = c.name });
                    }
                }
                if (!any) return p.fail("no table named '{s}' in FROM", .{tbl.?});
            },
            .expr => |x| {
                const name = x.alias orelse switch (x.e.*) {
                    .column => |c| c.name,
                    else => try p.astText(x.e),
                };
                try items.append(p.arena, .{ .raw = x.e, .alias = x.alias, .name = name });
            },
        };

        // Predicates from ON and WHERE.
        var conj: std.ArrayList(*Expr) = .empty;
        for (s.on_conds) |e| try p.splitAnd(try p.resolve(e), &conj);
        if (s.where) |w| {
            if (containsAgg(w)) return p.fail("aggregates are not allowed in WHERE; use HAVING", .{});
            try p.splitAnd(try p.resolve(w), &conj);
        }
        for (conj.items) |e| if (containsAgg(e)) return p.fail("aggregates are not allowed in ON", .{});
        var preds = try p.arena.alloc(Pred, conj.items.len);
        for (conj.items, 0..) |e, i| {
            var m = maskOf(e);
            if (m == 0) m = 1; // constant predicates run with the first table
            preds[i] = .{ .e = e, .mask = m, .sel = p.predSel(e) };
        }

        // Local predicates and access path per table.
        var ctx: JoinCtx = .{
            .preds = preds,
            .local = try p.arena.alloc([]Pred, nrels),
            .card = try p.arena.alloc(f64, @as(usize, 1) << @intCast(nrels)),
            .singles = try p.arena.alloc(*Node, nrels),
        };
        @memset(ctx.card, -1);
        for (0..nrels) |ri| {
            var local: std.ArrayList(Pred) = .empty;
            const bit = @as(u16, 1) << @intCast(ri);
            for (preds) |pr| if (pr.mask == bit) try local.append(p.arena, pr);
            ctx.local[ri] = local.items;
            ctx.singles[ri] = try p.accessPath(@intCast(ri), local.items);
        }

        var search: std.ArrayList(SearchEntry) = .empty;
        for (ctx.singles) |sn| try search.append(p.arena, .{ .mask = sn.mask, .rows = sn.est_rows, .cost = sn.est_cost, .kind = sn.kind });
        var strategy: []const u8 = "single table";
        var root = try p.joinSearch(&ctx, &search, &strategy);
        const rel_schema = root.schema;

        // Resolve select items, GROUP BY, HAVING and ORDER BY.
        const sel_exprs = try p.arena.alloc(*Expr, items.items.len);
        for (items.items, 0..) |it, i| sel_exprs[i] = try p.resolve(it.raw);
        var group = try p.arena.alloc(*Expr, s.group_by.len);
        for (s.group_by, 0..) |g, i| {
            const sub = try p.substituteAlias(g, items.items, true);
            if (containsAgg(sub)) return p.fail("aggregates are not allowed in GROUP BY", .{});
            group[i] = try p.resolve(sub);
        }
        const having: ?*Expr = if (s.having) |h| try p.resolve(try p.substituteAlias(h, items.items, false)) else null;
        var order = try p.arena.alloc(*Expr, s.order_by.len);
        for (s.order_by, 0..) |o, i| order[i] = try p.resolve(try p.substituteAlias(o.e, items.items, true));

        var has_agg = group.len > 0 or having != null;
        for (sel_exprs) |e| if (containsAgg(e)) {
            has_agg = true;
        };
        for (order) |e| if (containsAgg(e)) {
            has_agg = true;
        };

        var out_exprs = sel_exprs;
        var sort_keys = order;
        if (has_agg) {
            var actx: AggCtx = .{ .keys = group };
            for (sel_exprs, 0..) |e, i| out_exprs[i] = try p.rewriteAgg(&actx, e);
            const having_r: ?*Expr = if (having) |h| try p.rewriteAgg(&actx, h) else null;
            sort_keys = try p.arena.alloc(*Expr, order.len);
            for (order, 0..) |e, i| sort_keys[i] = try p.rewriteAgg(&actx, e);

            const aggs = try p.arena.alloc(AggSpec, actx.aggs.items.len);
            for (actx.aggs.items, 0..) |a, i| {
                const kind = a.aggKind().?;
                if (!a.func.star and a.func.args.len != 1) return p.fail("{s} takes one argument", .{a.func.name});
                aggs[i] = .{ .kind = kind, .arg = if (a.func.star) null else try p.bind(a.func.args[0], rel_schema) };
            }
            var groups: f64 = 1;
            for (group) |g| groups *= if (g.* == .ref) p.ndvOf(g.ref) else DEFAULT_NDV;
            groups = if (group.len == 0) 1 else @max(1, @min(groups, root.est_rows));
            var detail: std.ArrayList(u8) = .empty;
            if (group.len > 0) try detail.print(p.arena, "group by {s}", .{try p.joinList(group)});
            if (actx.aggs.items.len > 0) {
                if (detail.items.len > 0) try detail.appendSlice(p.arena, "; ");
                try detail.appendSlice(p.arena, try p.joinList(actx.aggs.items));
            }
            root = try p.newNode(.{
                .kind = .aggregate,
                .left = root,
                .width = @intCast(group.len + aggs.len),
                .est_rows = groups,
                .est_self = root.est_rows,
                .est_cost = root.est_cost + root.est_rows,
                .group_keys = try p.bindAll(group, rel_schema),
                .aggs = aggs,
                .detail = detail.items,
            });
            if (having_r) |h| {
                const hsel = DEFAULT_INEQ_SEL;
                root = try p.newNode(.{
                    .kind = .filter,
                    .left = root,
                    .width = root.width,
                    .est_rows = @max(1, root.est_rows * hsel),
                    .est_self = root.est_rows,
                    .est_cost = root.est_cost + root.est_rows,
                    .filters = try p.arena.dupe(*Expr, &.{h}),
                    .detail = try std.fmt.allocPrint(p.arena, "HAVING {s}", .{try p.astText(s.having.?)}),
                });
            }
        } else {
            out_exprs = try p.bindAll(sel_exprs, rel_schema);
            sort_keys = try p.bindAll(order, rel_schema);
        }

        if (sort_keys.len > 0) {
            const desc = try p.arena.alloc(bool, s.order_by.len);
            for (s.order_by, 0..) |o, i| desc[i] = o.desc;
            const nrows = root.est_rows;
            const self = nrows * @log2(@max(2, nrows));
            var detail: std.ArrayList(u8) = .empty;
            for (s.order_by, 0..) |o, i| {
                if (i > 0) try detail.appendSlice(p.arena, ", ");
                try detail.appendSlice(p.arena, try p.astText(o.e));
                if (o.desc) try detail.appendSlice(p.arena, " DESC");
            }
            root = try p.newNode(.{
                .kind = .sort,
                .left = root,
                .width = root.width,
                .est_rows = nrows,
                .est_self = self,
                .est_cost = root.est_cost + self,
                .sort_keys = sort_keys,
                .sort_desc = desc,
                .detail = detail.items,
            });
        }

        const names = try p.arena.alloc([]const u8, items.items.len);
        for (items.items, 0..) |it, i| names[i] = it.name;
        root = try p.newNode(.{
            .kind = .project,
            .left = root,
            .width = @intCast(out_exprs.len),
            .est_rows = root.est_rows,
            .est_self = root.est_rows,
            .est_cost = root.est_cost + root.est_rows,
            .exprs = out_exprs,
            .detail = try p.joinNames(names),
        });

        if (s.distinct) {
            root = try p.newNode(.{
                .kind = .distinct,
                .left = root,
                .width = root.width,
                .est_rows = @max(1, root.est_rows * 0.5),
                .est_self = root.est_rows,
                .est_cost = root.est_cost + root.est_rows,
            });
        }

        if (s.limit != null or s.offset != null) {
            const lim: ?u64 = if (s.limit) |l| @intCast(@max(0, l)) else null;
            const off: u64 = if (s.offset) |o| @intCast(@max(0, o)) else 0;
            const avail = @max(0, root.est_rows - @as(f64, @floatFromInt(off)));
            const rows = if (lim) |l| @min(avail, @as(f64, @floatFromInt(l))) else avail;
            root = try p.newNode(.{
                .kind = .limit,
                .left = root,
                .width = root.width,
                .est_rows = rows,
                .est_self = rows + @as(f64, @floatFromInt(off)),
                .est_cost = root.est_cost + rows,
                .limit = lim,
                .offset = off,
                .detail = if (lim) |l| try std.fmt.allocPrint(p.arena, "{d} rows{s}", .{ l, if (off > 0) try std.fmt.allocPrint(p.arena, " after {d}", .{off}) else "" }) else try std.fmt.allocPrint(p.arena, "skip {d}", .{off}),
            });
        }

        return .{
            .root = root,
            .rels = p.rels.items,
            .column_names = names,
            .search = search.items,
            .plans_considered = p.considered,
            .strategy = strategy,
        };
    }

    fn joinList(p: *Planner, es: []const *Expr) Error![]const u8 {
        var buf: std.ArrayList(u8) = .empty;
        for (es, 0..) |e, i| {
            if (i > 0) try buf.appendSlice(p.arena, ", ");
            try p.writeExpr(&buf, e, false);
        }
        return buf.items;
    }

    fn joinNames(p: *Planner, names: []const []const u8) Error![]const u8 {
        var buf: std.ArrayList(u8) = .empty;
        for (names, 0..) |n, i| {
            if (i > 0) try buf.appendSlice(p.arena, ", ");
            try buf.appendSlice(p.arena, n);
        }
        return buf.items;
    }

    /// Text of an unresolved expression (for column headers and details).
    fn astText(p: *Planner, e: *const Expr) Error![]const u8 {
        var buf: std.ArrayList(u8) = .empty;
        try p.writeExpr(&buf, e, false);
        return buf.items;
    }
};
