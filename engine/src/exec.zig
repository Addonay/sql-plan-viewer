//! Pull-based (Volcano) executor. Each operator counts the rows it emits and the
//! "row touches" it spends, in the same units the planner's cost model predicts.

const std = @import("std");
const ast = @import("ast.zig");
const val = @import("value.zig");
const planner = @import("planner.zig");
const catalog = @import("catalog.zig");
const Value = val.Value;
const Expr = ast.Expr;
const Node = planner.Node;

pub const Error = error{ OutOfMemory, WorkBudgetExceeded, EvalError };

/// Queries stop after this many row touches so a bad plan can't freeze the tab.
pub const DEFAULT_WORK_BUDGET: u64 = 10_000_000;
const PROBE: u64 = @intFromFloat(planner.INDEX_PROBE_COST);
const FETCH: u64 = @intFromFloat(planner.INDEX_FETCH_COST);
const HASH_BUILD: u64 = @intFromFloat(planner.HASH_BUILD_COST);

// ------------------------------------------------------------ expressions

pub fn eval(arena: std.mem.Allocator, e: *const Expr, row: []const Value) Error!Value {
    switch (e.*) {
        .literal => |v| return v,
        .slot => |s| return row[s],
        .ref, .column, .exists => return error.EvalError,
        .unary => |u| {
            const v = try eval(arena, u.e, row);
            return switch (u.op) {
                .neg => switch (v) {
                    .int => |i| if (i == std.math.minInt(i64)) .{ .float = -@as(f64, @floatFromInt(i)) } else .{ .int = -i },
                    .float => |f| .{ .float = -f },
                    else => .null,
                },
                .not => if (v == .null) .null else val.boolValue(!v.truthy()),
            };
        },
        .binary => |b| {
            if (b.op == .@"and") {
                const l = try eval(arena, b.l, row);
                if (l != .null and !l.truthy()) return val.boolValue(false);
                const r = try eval(arena, b.r, row);
                if (r != .null and !r.truthy()) return val.boolValue(false);
                if (l == .null or r == .null) return .null;
                return val.boolValue(true);
            }
            if (b.op == .@"or") {
                const l = try eval(arena, b.l, row);
                if (l != .null and l.truthy()) return val.boolValue(true);
                const r = try eval(arena, b.r, row);
                if (r != .null and r.truthy()) return val.boolValue(true);
                if (l == .null or r == .null) return .null;
                return val.boolValue(false);
            }
            const l = try eval(arena, b.l, row);
            const r = try eval(arena, b.r, row);
            return switch (b.op) {
                .add => val.arith(.add, l, r),
                .sub => val.arith(.sub, l, r),
                .mul => val.arith(.mul, l, r),
                .div => val.arith(.div, l, r),
                .mod => val.arith(.mod, l, r),
                .concat => blk: {
                    if (l == .null or r == .null) break :blk .null;
                    const ls = try toText(arena, l);
                    const rs = try toText(arena, r);
                    break :blk .{ .text = try std.mem.concat(arena, u8, &.{ ls, rs }) };
                },
                .eq, .ne, .lt, .le, .gt, .ge => blk: {
                    const ord = val.sqlCompare(l, r) orelse break :blk .null;
                    break :blk val.boolValue(switch (b.op) {
                        .eq => ord == .eq,
                        .ne => ord != .eq,
                        .lt => ord == .lt,
                        .le => ord != .gt,
                        .gt => ord == .gt,
                        .ge => ord != .lt,
                        else => unreachable,
                    });
                },
                .@"and", .@"or" => unreachable,
            };
        },
        .is_null => |x| {
            const v = try eval(arena, x.e, row);
            return val.boolValue((v == .null) != x.negated);
        },
        .between => |x| {
            const v = try eval(arena, x.e, row);
            const lo = try eval(arena, x.lo, row);
            const hi = try eval(arena, x.hi, row);
            const a = val.sqlCompare(v, lo) orelse return .null;
            const b = val.sqlCompare(v, hi) orelse return .null;
            return val.boolValue((a != .lt and b != .gt) != x.negated);
        },
        .in_list => |x| {
            const v = try eval(arena, x.e, row);
            if (v == .null) return .null;
            var saw_null = false;
            for (x.items) |it| {
                const w = try eval(arena, it, row);
                if (w == .null) {
                    saw_null = true;
                    continue;
                }
                if (val.eql(v, w, false)) return val.boolValue(!x.negated);
            }
            if (saw_null) return .null;
            return val.boolValue(x.negated);
        },
        .like => |x| {
            const v = try eval(arena, x.e, row);
            const pat = try eval(arena, x.pattern, row);
            if (v == .null or pat == .null) return .null;
            const s = try toText(arena, v);
            const ps = try toText(arena, pat);
            return val.boolValue(val.like(s, ps) != x.negated);
        },
        .func => |f| return evalFunc(arena, f.name, f.args, row),
    }
}

pub fn toText(arena: std.mem.Allocator, v: Value) Error![]const u8 {
    return switch (v) {
        .null => "",
        .text => |t| t,
        .int => |i| try std.fmt.allocPrint(arena, "{d}", .{i}),
        .float => |f| try std.fmt.allocPrint(arena, "{d}", .{f}),
    };
}

fn evalFunc(arena: std.mem.Allocator, name: []const u8, args: []const *Expr, row: []const Value) Error!Value {
    const eq = std.mem.eql;
    if (eq(u8, name, "COALESCE") or eq(u8, name, "IFNULL")) {
        for (args) |a| {
            const v = try eval(arena, a, row);
            if (v != .null) return v;
        }
        return .null;
    }
    if (args.len == 0) return error.EvalError;
    const a0 = try eval(arena, args[0], row);
    if (eq(u8, name, "LOWER") or eq(u8, name, "UPPER")) {
        if (a0 == .null) return .null;
        const s = try toText(arena, a0);
        const out = try arena.alloc(u8, s.len);
        for (s, 0..) |c, i| out[i] = if (eq(u8, name, "LOWER")) std.ascii.toLower(c) else std.ascii.toUpper(c);
        return .{ .text = out };
    }
    if (eq(u8, name, "LENGTH")) {
        if (a0 == .null) return .null;
        return .{ .int = @intCast((try toText(arena, a0)).len) };
    }
    if (eq(u8, name, "ABS")) {
        return switch (a0) {
            .int => |i| if (i == std.math.minInt(i64)) .{ .float = @abs(@as(f64, @floatFromInt(i))) } else .{ .int = @intCast(@abs(i)) },
            .float => |f| .{ .float = @abs(f) },
            else => .null,
        };
    }
    if (eq(u8, name, "ROUND")) {
        const x = a0.asFloat() orelse return .null;
        var digits: i64 = 0;
        if (args.len > 1) digits = switch (try eval(arena, args[1], row)) {
            .int => |i| i,
            else => 0,
        };
        const m = std.math.pow(f64, 10, @floatFromInt(std.math.clamp(digits, 0, 15)));
        const r = @round(x * m) / m;
        return .{ .float = r };
    }
    if (eq(u8, name, "STRFTIME")) {
        // strftime(format, 'YYYY-MM-DD...'): %Y, %m and %d of an ISO date.
        if (args.len < 2) return error.EvalError;
        const fmt_s = try toText(arena, a0);
        const d = try eval(arena, args[1], row);
        if (d != .text or d.text.len < 10) return .null;
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < fmt_s.len) : (i += 1) {
            if (fmt_s[i] == '%' and i + 1 < fmt_s.len) {
                i += 1;
                switch (fmt_s[i]) {
                    'Y' => try out.appendSlice(arena, d.text[0..4]),
                    'm' => try out.appendSlice(arena, d.text[5..7]),
                    'd' => try out.appendSlice(arena, d.text[8..10]),
                    '%' => try out.append(arena, '%'),
                    else => return .null,
                }
            } else try out.append(arena, fmt_s[i]);
        }
        return .{ .text = out.items };
    }
    if (eq(u8, name, "SUBSTR") or eq(u8, name, "SUBSTRING")) {
        if (a0 == .null or args.len < 2) return .null;
        const s = try toText(arena, a0);
        const start_v = try eval(arena, args[1], row);
        if (start_v != .int) return .null;
        var start: i64 = start_v.int - 1;
        if (start < 0) start = 0;
        if (start >= s.len) return .{ .text = "" };
        var len: i64 = @as(i64, @intCast(s.len)) - start;
        if (args.len > 2) {
            const lv = try eval(arena, args[2], row);
            if (lv != .int) return .null;
            len = @min(len, @max(0, lv.int));
        }
        const st: usize = @intCast(start);
        return .{ .text = s[st .. st + @as(usize, @intCast(len))] };
    }
    return error.EvalError;
}

fn passes(arena: std.mem.Allocator, preds: []const *Expr, row: []const Value) Error!bool {
    for (preds) |p| {
        const v = try eval(arena, p, row);
        if (!v.truthy()) return false;
    }
    return true;
}

// ------------------------------------------------------------- operators

const Group = struct {
    keys: []Value,
    count: []i64,
    sum_i: []i64,
    sum_f: []f64,
    all_int: []bool,
    ext: []Value,
    next: u32,
};

const Op = struct {
    node: *Node,
    left: ?*Op = null,
    right: ?*Op = null,
    opened: bool = false,
    done: bool = false,

    pos: usize = 0,
    cand: []const catalog.Entry = &.{},
    cur: ?[]Value = null,
    rows: std.ArrayList([]Value) = .empty,
    build_keys: std.ArrayList([]Value) = .empty,

    // hash join
    heads: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    chain: std.ArrayList(u32) = .empty,
    chain_pos: u32 = std.math.maxInt(u32),
    probe_keys: []Value = &.{},

    scratch: []Value = &.{},
    emitted: u64 = 0,
    skipped: u64 = 0,
    seen: std.AutoHashMapUnmanaged(u64, std.ArrayList(u32)) = .empty,
};

const NONE = std.math.maxInt(u32);

pub const Executor = struct {
    arena: std.mem.Allocator,
    rels: []planner.Rel,
    budget: u64 = DEFAULT_WORK_BUDGET,
    total_work: u64 = 0,

    fn charge(x: *Executor, node: *Node, units: u64) Error!void {
        node.actual_work += units;
        x.total_work += units;
        if (x.total_work > x.budget) return error.WorkBudgetExceeded;
    }

    fn emit(node: *Node, row: []Value) ?[]Value {
        node.actual_rows += 1;
        return row;
    }

    pub fn build(x: *Executor, node: *Node) Error!*Op {
        const op = try x.arena.create(Op);
        op.* = .{ .node = node };
        if (node.left) |l| op.left = try x.build(l);
        // The inner side of an index nested loop is driven by its parent, not pulled.
        if (node.right) |r| if (node.kind != .index_nl_join and !(node.kind == .semi_join and node.semi_mode == .index)) {
            op.right = try x.build(r);
        };
        return op;
    }

    /// Builds the joined row in a reusable buffer and only copies it out when it
    /// passes the join's predicates, so rejected pairs cost no memory.
    fn tryJoin(x: *Executor, op: *Op, a: []const Value, b: []const Value) Error!?[]Value {
        if (op.scratch.len != a.len + b.len) op.scratch = try x.arena.alloc(Value, a.len + b.len);
        @memcpy(op.scratch[0..a.len], a);
        @memcpy(op.scratch[a.len..], b);
        if (!try passes(x.arena, op.node.filters, op.scratch)) return null;
        return try x.arena.dupe(Value, op.scratch);
    }

    fn evalKeys(x: *Executor, keys: []const *Expr, row: []const Value) Error![]Value {
        const out = try x.arena.alloc(Value, keys.len);
        for (keys, 0..) |k, i| out[i] = try eval(x.arena, k, row);
        return out;
    }

    fn keysHaveNull(ks: []const Value) bool {
        for (ks) |k| if (k == .null) return true;
        return false;
    }

    fn keysEql(a: []const Value, b: []const Value) bool {
        for (a, b) |p, q| if (!val.eql(p, q, false)) return false;
        return true;
    }

    pub fn next(x: *Executor, op: *Op) Error!?[]Value {
        const n = op.node;
        n.ran = true;
        if (op.done) return null;
        switch (n.kind) {
            .seq_scan => {
                const t = x.rels[n.rel].table;
                if (!op.opened) {
                    op.opened = true;
                    n.loops += 1;
                }
                while (op.pos < t.rows.items.len) {
                    const row = t.rows.items[op.pos];
                    op.pos += 1;
                    try x.charge(n, 1);
                    if (try passes(x.arena, n.filters, row)) return emit(n, row);
                }
                op.done = true;
                return null;
            },
            .index_scan => {
                const t = x.rels[n.rel].table;
                if (!op.opened) {
                    op.opened = true;
                    n.loops += 1;
                    try x.charge(n, PROBE);
                    const ix = t.indexOn(n.index_col).?;
                    op.cand = if (n.is_range) ix.range(n.range_lo, n.range_hi) else ix.lookup(n.index_key);
                }
                while (op.pos < op.cand.len) {
                    const row = t.rows.items[op.cand[op.pos].row];
                    op.pos += 1;
                    try x.charge(n, FETCH);
                    if (!n.is_range and !val.eql(row[n.index_col], n.index_key, false)) continue;
                    if (try passes(x.arena, n.filters, row)) return emit(n, row);
                }
                op.done = true;
                return null;
            },
            .nested_loop => {
                if (!op.opened) {
                    op.opened = true;
                    n.loops += 1;
                    while (try x.next(op.right.?)) |r| try op.rows.append(x.arena, r);
                }
                while (true) {
                    if (op.cur == null or op.pos >= op.rows.items.len) {
                        op.cur = try x.next(op.left.?) orelse {
                            op.done = true;
                            return null;
                        };
                        op.pos = 0;
                    }
                    while (op.pos < op.rows.items.len) {
                        const r = op.rows.items[op.pos];
                        op.pos += 1;
                        try x.charge(n, 1);
                        if (try x.tryJoin(op, op.cur.?, r)) |joined| return emit(n, joined);
                    }
                }
            },
            .hash_join => {
                if (!op.opened) {
                    op.opened = true;
                    n.loops += 1;
                    while (try x.next(op.right.?)) |r| {
                        try x.charge(n, HASH_BUILD);
                        const ks = try x.evalKeys(n.right_keys, r);
                        if (keysHaveNull(ks)) continue;
                        const id: u32 = @intCast(op.rows.items.len);
                        try op.rows.append(x.arena, r);
                        try op.build_keys.append(x.arena, ks);
                        const h = val.hashRow(ks);
                        const gop = try op.heads.getOrPut(x.arena, h);
                        try op.chain.append(x.arena, if (gop.found_existing) gop.value_ptr.* else NONE);
                        gop.value_ptr.* = id;
                    }
                }
                while (true) {
                    while (op.chain_pos != NONE) {
                        const id = op.chain_pos;
                        op.chain_pos = op.chain.items[id];
                        try x.charge(n, 1);
                        const r = op.rows.items[id];
                        if (!keysEql(op.probe_keys, op.build_keys.items[id])) continue;
                        if (try x.tryJoin(op, op.cur.?, r)) |joined| return emit(n, joined);
                    }
                    const l = try x.next(op.left.?) orelse {
                        op.done = true;
                        return null;
                    };
                    try x.charge(n, 1);
                    op.cur = l;
                    op.probe_keys = try x.evalKeys(n.left_keys, l);
                    if (keysHaveNull(op.probe_keys)) continue;
                    op.chain_pos = op.heads.get(val.hashRow(op.probe_keys)) orelse NONE;
                }
            },
            .index_nl_join => {
                const inner = n.right.?;
                const t = x.rels[n.rel].table;
                const ix = t.indexOn(n.index_col).?;
                if (!op.opened) {
                    op.opened = true;
                    n.loops += 1;
                }
                while (true) {
                    while (op.pos < op.cand.len) {
                        const row = t.rows.items[op.cand[op.pos].row];
                        op.pos += 1;
                        try x.charge(inner, FETCH);
                        inner.ran = true;
                        if (!val.eql(row[n.index_col], op.probe_keys[0], false)) continue;
                        if (!try passes(x.arena, inner.filters, row)) continue;
                        inner.actual_rows += 1;
                        if (try x.tryJoin(op, op.cur.?, row)) |joined| return emit(n, joined);
                    }
                    const l = try x.next(op.left.?) orelse {
                        op.done = true;
                        return null;
                    };
                    op.cur = l;
                    const k = try eval(x.arena, n.probe_key.?, l);
                    op.probe_keys = try x.arena.dupe(Value, &.{k});
                    inner.loops += 1;
                    try x.charge(inner, PROBE);
                    op.cand = ix.lookup(k);
                    op.pos = 0;
                }
            },
            .semi_join => return x.nextSemi(op),
            .filter => {
                while (try x.next(op.left.?)) |r| {
                    try x.charge(n, 1);
                    if (try passes(x.arena, n.filters, r)) return emit(n, r);
                }
                op.done = true;
                return null;
            },
            .project => {
                const r = try x.next(op.left.?) orelse {
                    op.done = true;
                    return null;
                };
                try x.charge(n, 1);
                const out = try x.arena.alloc(Value, n.exprs.len);
                for (n.exprs, 0..) |e, i| out[i] = try eval(x.arena, e, r);
                return emit(n, out);
            },
            .limit => {
                while (op.skipped < n.offset) {
                    _ = try x.next(op.left.?) orelse {
                        op.done = true;
                        return null;
                    };
                    try x.charge(n, 1);
                    op.skipped += 1;
                }
                if (n.limit) |l| if (op.emitted >= l) {
                    op.done = true;
                    return null;
                };
                const r = try x.next(op.left.?) orelse {
                    op.done = true;
                    return null;
                };
                try x.charge(n, 1);
                op.emitted += 1;
                return emit(n, r);
            },
            .distinct => {
                while (try x.next(op.left.?)) |r| {
                    try x.charge(n, 1);
                    const h = val.hashRow(r);
                    const gop = try op.seen.getOrPut(x.arena, h);
                    if (!gop.found_existing) gop.value_ptr.* = .empty;
                    var dup = false;
                    for (gop.value_ptr.items) |id| {
                        if (rowsEqual(op.rows.items[id], r)) {
                            dup = true;
                            break;
                        }
                    }
                    if (dup) continue;
                    try gop.value_ptr.append(x.arena, @intCast(op.rows.items.len));
                    try op.rows.append(x.arena, r);
                    return emit(n, r);
                }
                op.done = true;
                return null;
            },
            .sort => {
                if (!op.opened) {
                    op.opened = true;
                    try x.runSort(op);
                }
                if (op.pos >= op.rows.items.len) {
                    op.done = true;
                    return null;
                }
                const r = op.rows.items[op.pos];
                op.pos += 1;
                return emit(n, r);
            },
            .aggregate => {
                if (!op.opened) {
                    op.opened = true;
                    try x.runAggregate(op);
                }
                if (op.pos >= op.rows.items.len) {
                    op.done = true;
                    return null;
                }
                const r = op.rows.items[op.pos];
                op.pos += 1;
                return emit(n, r);
            },
        }
    }

    /// EXISTS / NOT EXISTS: emit each left row once if it has (or lacks) a match.
    fn nextSemi(x: *Executor, op: *Op) Error!?[]Value {
        const n = op.node;
        if (!op.opened) {
            op.opened = true;
            n.loops += 1;
            switch (n.semi_mode) {
                .nested => while (try x.next(op.right.?)) |r| try op.rows.append(x.arena, r),
                .hash => while (try x.next(op.right.?)) |r| {
                    try x.charge(n, HASH_BUILD);
                    const ks = try x.evalKeys(n.right_keys, r);
                    if (keysHaveNull(ks)) continue;
                    const id: u32 = @intCast(op.rows.items.len);
                    try op.rows.append(x.arena, r);
                    try op.build_keys.append(x.arena, ks);
                    const gop = try op.heads.getOrPut(x.arena, val.hashRow(ks));
                    try op.chain.append(x.arena, if (gop.found_existing) gop.value_ptr.* else NONE);
                    gop.value_ptr.* = id;
                },
                .index => {},
            }
        }
        while (true) {
            const l = try x.next(op.left.?) orelse {
                op.done = true;
                return null;
            };
            var found = false;
            switch (n.semi_mode) {
                .nested => {
                    for (op.rows.items) |r| {
                        try x.charge(n, 1);
                        if (try x.tryJoin(op, l, r) != null) {
                            found = true;
                            break;
                        }
                    }
                },
                .hash => {
                    try x.charge(n, 1);
                    const ks = try x.evalKeys(n.left_keys, l);
                    if (!keysHaveNull(ks)) {
                        var c = op.heads.get(val.hashRow(ks)) orelse NONE;
                        while (c != NONE) : (c = op.chain.items[c]) {
                            try x.charge(n, 1);
                            if (!keysEql(ks, op.build_keys.items[c])) continue;
                            if (try x.tryJoin(op, l, op.rows.items[c]) != null) {
                                found = true;
                                break;
                            }
                        }
                    }
                },
                .index => {
                    const inner = n.right.?;
                    inner.ran = true;
                    const t = x.rels[n.rel].table;
                    const k = try eval(x.arena, n.probe_key.?, l);
                    inner.loops += 1;
                    try x.charge(inner, PROBE);
                    for (t.indexOn(n.index_col).?.lookup(k)) |entry| {
                        const row = t.rows.items[entry.row];
                        try x.charge(inner, FETCH);
                        if (!try passes(x.arena, inner.filters, row)) continue;
                        if (try x.tryJoin(op, l, row) != null) {
                            inner.actual_rows += 1;
                            found = true;
                            break;
                        }
                    }
                },
            }
            if (found != n.anti) return emit(n, l);
        }
    }

    fn rowsEqual(a: []const Value, b: []const Value) bool {
        if (a.len != b.len) return false;
        for (a, b) |p, q| {
            if (!val.eql(p, q, true)) return false;
            if (std.meta.activeTag(p) == .text and std.meta.activeTag(q) != .text) return false;
        }
        return true;
    }

    const SortCtx = struct {
        keys: [][]Value,
        desc: []bool,
        comparisons: u64 = 0,

        fn lessThan(ctx: *SortCtx, a: u32, b: u32) bool {
            ctx.comparisons += 1;
            for (ctx.keys[a], ctx.keys[b], ctx.desc) |p, q, d| {
                const o = val.orderCompare(p, q);
                if (o == .eq) continue;
                return if (d) o == .gt else o == .lt;
            }
            return false;
        }
    };

    fn runSort(x: *Executor, op: *Op) Error!void {
        const n = op.node;
        var rows: std.ArrayList([]Value) = .empty;
        var keys: std.ArrayList([]Value) = .empty;
        while (try x.next(op.left.?)) |r| {
            try rows.append(x.arena, r);
            try keys.append(x.arena, try x.evalKeys(n.sort_keys, r));
        }
        const idx = try x.arena.alloc(u32, rows.items.len);
        for (idx, 0..) |*v, i| v.* = @intCast(i);
        var ctx: SortCtx = .{ .keys = keys.items, .desc = n.sort_desc };
        std.mem.sort(u32, idx, &ctx, SortCtx.lessThan);
        try x.charge(n, ctx.comparisons);
        for (idx) |i| try op.rows.append(x.arena, rows.items[i]);
    }

    fn runAggregate(x: *Executor, op: *Op) Error!void {
        const n = op.node;
        const na = n.aggs.len;
        var groups: std.ArrayList(Group) = .empty;
        var heads: std.AutoHashMapUnmanaged(u64, u32) = .empty;

        while (try x.next(op.left.?)) |r| {
            try x.charge(n, 1);
            const ks = try x.evalKeys(n.group_keys, r);
            const h = val.hashRow(ks);
            const gop = try heads.getOrPut(x.arena, h);
            var gi: u32 = NONE;
            if (gop.found_existing) {
                var c = gop.value_ptr.*;
                while (c != NONE) : (c = groups.items[c].next) {
                    if (rowsEqual(groups.items[c].keys, ks)) {
                        gi = c;
                        break;
                    }
                }
            }
            if (gi == NONE) {
                gi = @intCast(groups.items.len);
                const g: Group = .{
                    .keys = ks,
                    .count = try x.arena.alloc(i64, na),
                    .sum_i = try x.arena.alloc(i64, na),
                    .sum_f = try x.arena.alloc(f64, na),
                    .all_int = try x.arena.alloc(bool, na),
                    .ext = try x.arena.alloc(Value, na),
                    .next = if (gop.found_existing) gop.value_ptr.* else NONE,
                };
                @memset(g.count, 0);
                @memset(g.sum_i, 0);
                @memset(g.sum_f, 0);
                @memset(g.all_int, true);
                @memset(g.ext, .null);
                try groups.append(x.arena, g);
                gop.value_ptr.* = gi;
            }
            const g = &groups.items[gi];
            for (n.aggs, 0..) |a, i| {
                if (a.arg == null) {
                    g.count[i] += 1;
                    continue;
                }
                const v = try eval(x.arena, a.arg.?, r);
                if (v == .null) continue;
                g.count[i] += 1;
                switch (a.kind) {
                    .count => {},
                    .sum, .avg => switch (v) {
                        .int => |iv| {
                            if (g.all_int[i]) {
                                if (std.math.add(i64, g.sum_i[i], iv)) |s| {
                                    g.sum_i[i] = s;
                                } else |_| {
                                    g.all_int[i] = false;
                                    g.sum_f[i] = @as(f64, @floatFromInt(g.sum_i[i])) + @as(f64, @floatFromInt(iv));
                                }
                            } else g.sum_f[i] += @floatFromInt(iv);
                        },
                        .float => |f| {
                            if (g.all_int[i]) {
                                g.all_int[i] = false;
                                g.sum_f[i] = @floatFromInt(g.sum_i[i]);
                            }
                            g.sum_f[i] += f;
                        },
                        else => {},
                    },
                    .min => if (g.ext[i] == .null or val.orderCompare(v, g.ext[i]) == .lt) {
                        g.ext[i] = v;
                    },
                    .max => if (g.ext[i] == .null or val.orderCompare(v, g.ext[i]) == .gt) {
                        g.ext[i] = v;
                    },
                }
            }
        }
        // A query with aggregates but no GROUP BY returns one row even for no input.
        if (groups.items.len == 0 and n.group_keys.len == 0) {
            const g: Group = .{
                .keys = &.{},
                .count = try x.arena.alloc(i64, na),
                .sum_i = try x.arena.alloc(i64, na),
                .sum_f = try x.arena.alloc(f64, na),
                .all_int = try x.arena.alloc(bool, na),
                .ext = try x.arena.alloc(Value, na),
                .next = NONE,
            };
            @memset(g.count, 0);
            @memset(g.ext, .null);
            try groups.append(x.arena, g);
        }
        for (groups.items) |g| {
            const out = try x.arena.alloc(Value, n.group_keys.len + na);
            @memcpy(out[0..g.keys.len], g.keys);
            for (n.aggs, 0..) |a, i| {
                out[g.keys.len + i] = switch (a.kind) {
                    .count => .{ .int = g.count[i] },
                    .sum => if (g.count[i] == 0) .null else if (g.all_int[i]) .{ .int = g.sum_i[i] } else .{ .float = g.sum_f[i] },
                    .avg => if (g.count[i] == 0) .null else .{ .float = (if (g.all_int[i]) @as(f64, @floatFromInt(g.sum_i[i])) else g.sum_f[i]) / @as(f64, @floatFromInt(g.count[i])) },
                    .min, .max => g.ext[i],
                };
            }
            try op.rows.append(x.arena, out);
        }
    }
};

/// Fills `actual_total` (own work plus children) for every node that ran.
pub fn finishTotals(n: *Node) u64 {
    var t = n.actual_work;
    if (n.left) |l| t += finishTotals(l);
    if (n.right) |r| t += finishTotals(r);
    n.actual_total = t;
    return t;
}
