//! Syntax tree for the supported SQL subset. The planner rewrites expressions in
//! place of copies: column names become `ref`s, then `slot`s bound to an operator's
//! input row.

const std = @import("std");
const Value = @import("value.zig").Value;

pub const BinOp = enum {
    add,
    sub,
    mul,
    div,
    mod,
    eq,
    ne,
    lt,
    le,
    gt,
    ge,
    @"and",
    @"or",
    concat,

    pub fn symbol(op: BinOp) []const u8 {
        return switch (op) {
            .add => "+",
            .sub => "-",
            .mul => "*",
            .div => "/",
            .mod => "%",
            .eq => "=",
            .ne => "<>",
            .lt => "<",
            .le => "<=",
            .gt => ">",
            .ge => ">=",
            .@"and" => "AND",
            .@"or" => "OR",
            .concat => "||",
        };
    }

    pub fn isComparison(op: BinOp) bool {
        return switch (op) {
            .eq, .ne, .lt, .le, .gt, .ge => true,
            else => false,
        };
    }

    /// The comparison with its operands swapped: `a < b` is `b > a`.
    pub fn flip(op: BinOp) BinOp {
        return switch (op) {
            .lt => .gt,
            .le => .ge,
            .gt => .lt,
            .ge => .le,
            else => op,
        };
    }
};

pub const UnOp = enum { neg, not };

pub const AggKind = enum { count, sum, avg, min, max };

/// A column resolved to a relation in FROM and a column of its table.
pub const ColRef = struct {
    rel: u16,
    col: u16,

    pub fn eql(a: ColRef, b: ColRef) bool {
        return a.rel == b.rel and a.col == b.col;
    }
};

pub const Expr = union(enum) {
    literal: Value,
    column: struct { table: ?[]const u8, name: []const u8 },
    ref: ColRef,
    /// Position in the input row of the operator that evaluates the expression.
    slot: u32,
    unary: struct { op: UnOp, e: *Expr },
    binary: struct { op: BinOp, l: *Expr, r: *Expr },
    is_null: struct { e: *Expr, negated: bool },
    between: struct { e: *Expr, lo: *Expr, hi: *Expr, negated: bool },
    in_list: struct { e: *Expr, items: []*Expr, negated: bool },
    like: struct { e: *Expr, pattern: *Expr, negated: bool },
    func: struct { name: []const u8, args: []*Expr, star: bool },
    /// EXISTS (SELECT ...) in WHERE; NOT EXISTS is a `not` around it.
    exists: *Select,

    pub fn aggKind(e: *const Expr) ?AggKind {
        if (e.* != .func) return null;
        const n = e.func.name;
        if (std.mem.eql(u8, n, "COUNT")) return .count;
        if (std.mem.eql(u8, n, "SUM")) return .sum;
        if (std.mem.eql(u8, n, "AVG")) return .avg;
        if (std.mem.eql(u8, n, "MIN")) return .min;
        if (std.mem.eql(u8, n, "MAX")) return .max;
        return null;
    }
};

/// Structural equality, used to match GROUP BY keys and repeated aggregates.
pub fn exprEql(a: *const Expr, b: *const Expr) bool {
    if (std.meta.activeTag(a.*) != std.meta.activeTag(b.*)) return false;
    return switch (a.*) {
        .literal => |v| @import("value.zig").eql(v, b.literal, true) and std.meta.activeTag(v) == std.meta.activeTag(b.literal),
        .column => |c| std.ascii.eqlIgnoreCase(c.name, b.column.name) and
            ((c.table == null and b.column.table == null) or
                (c.table != null and b.column.table != null and std.ascii.eqlIgnoreCase(c.table.?, b.column.table.?))),
        .ref => |r| r.eql(b.ref),
        .slot => |s| s == b.slot,
        .unary => |u| u.op == b.unary.op and exprEql(u.e, b.unary.e),
        .binary => |x| x.op == b.binary.op and exprEql(x.l, b.binary.l) and exprEql(x.r, b.binary.r),
        .is_null => |x| x.negated == b.is_null.negated and exprEql(x.e, b.is_null.e),
        .between => |x| x.negated == b.between.negated and exprEql(x.e, b.between.e) and
            exprEql(x.lo, b.between.lo) and exprEql(x.hi, b.between.hi),
        .in_list => |x| blk: {
            if (x.negated != b.in_list.negated or x.items.len != b.in_list.items.len) break :blk false;
            if (!exprEql(x.e, b.in_list.e)) break :blk false;
            for (x.items, b.in_list.items) |p, q| if (!exprEql(p, q)) break :blk false;
            break :blk true;
        },
        .like => |x| x.negated == b.like.negated and exprEql(x.e, b.like.e) and exprEql(x.pattern, b.like.pattern),
        .func => |f| blk: {
            if (!std.mem.eql(u8, f.name, b.func.name) or f.star != b.func.star or f.args.len != b.func.args.len) break :blk false;
            for (f.args, b.func.args) |p, q| if (!exprEql(p, q)) break :blk false;
            break :blk true;
        },
        .exists => |x| x == b.exists,
    };
}

pub const ColType = enum {
    int,
    real,
    text,

    pub fn name(t: ColType) []const u8 {
        return switch (t) {
            .int => "INTEGER",
            .real => "REAL",
            .text => "TEXT",
        };
    }
};

pub const ColumnDef = struct { name: []const u8, ty: ColType, primary_key: bool };

pub const SelectItem = union(enum) {
    expr: struct { e: *Expr, alias: ?[]const u8 },
    star: ?[]const u8,
};

pub const FromItem = struct {
    table: []const u8,
    alias: []const u8,
    /// JOIN ... USING (columns): equal to the same column of an earlier table.
    using: [][]const u8 = &.{},
};

pub const OrderItem = struct { e: *Expr, desc: bool };

pub const Select = struct {
    distinct: bool = false,
    items: []SelectItem,
    from: []FromItem,
    /// ON conditions and WHERE, kept apart so the planner can treat them alike.
    on_conds: []*Expr,
    where: ?*Expr,
    group_by: []*Expr,
    having: ?*Expr,
    order_by: []OrderItem,
    limit: ?i64,
    offset: ?i64,
};

pub const Stmt = union(enum) {
    create_table: struct { name: []const u8, columns: []ColumnDef },
    create_index: struct { name: []const u8, table: []const u8, column: []const u8 },
    create_statistics: struct { table: []const u8, columns: [][]const u8 },
    drop_statistics: struct { table: []const u8 },
    drop_table: struct { name: []const u8 },
    insert: struct { table: []const u8, columns: ?[][]const u8, rows: [][]*Expr },
    select: *Select,
    explain: struct { analyze: bool, select: *Select },
    analyze: struct { table: ?[]const u8 },
    set: struct { name: []const u8, value: []const u8 },
};
