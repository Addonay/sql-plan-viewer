//! SQL values and the operations the executor needs on them:
//! comparison, equality, hashing and arithmetic.

const std = @import("std");

pub const Value = union(enum) {
    null,
    int: i64,
    float: f64,
    text: []const u8,

    pub fn isNull(v: Value) bool {
        return v == .null;
    }

    /// Numeric view of a value, if it has one.
    pub fn asFloat(v: Value) ?f64 {
        return switch (v) {
            .int => |i| @floatFromInt(i),
            .float => |f| f,
            else => null,
        };
    }

    /// SQL truthiness: NULL and 0 are false.
    pub fn truthy(v: Value) bool {
        return switch (v) {
            .null => false,
            .int => |i| i != 0,
            .float => |f| f != 0,
            .text => |t| t.len > 0,
        };
    }
};

pub fn boolValue(b: bool) Value {
    return .{ .int = if (b) 1 else 0 };
}

fn rank(v: Value) u8 {
    return switch (v) {
        .null => 0,
        .int, .float => 1,
        .text => 2,
    };
}

/// Total order used by ORDER BY: NULL < numbers < text.
pub fn orderCompare(a: Value, b: Value) std.math.Order {
    const ra = rank(a);
    const rb = rank(b);
    if (ra != rb) return std.math.order(ra, rb);
    return switch (a) {
        .null => .eq,
        .int => |x| switch (b) {
            .int => |y| std.math.order(x, y),
            else => compareFloat(@floatFromInt(x), b.asFloat().?),
        },
        .float => |x| compareFloat(x, b.asFloat().?),
        .text => |x| std.mem.order(u8, x, b.text),
    };
}

fn compareFloat(x: f64, y: f64) std.math.Order {
    if (x < y) return .lt;
    if (x > y) return .gt;
    return .eq;
}

/// SQL comparison: null when either side is NULL.
pub fn sqlCompare(a: Value, b: Value) ?std.math.Order {
    if (a == .null or b == .null) return null;
    return orderCompare(a, b);
}

/// Equality used for joins, grouping and index lookups. NULL never equals anything
/// when `null_eq` is false (joins); grouping passes true.
pub fn eql(a: Value, b: Value, null_eq: bool) bool {
    if (a == .null or b == .null) return null_eq and a == .null and b == .null;
    return orderCompare(a, b) == .eq;
}

/// Hash consistent with `eql`: an integral float hashes like the int it equals.
pub fn hash(v: Value) u64 {
    var h = std.hash.Wyhash.init(0x5eed);
    switch (v) {
        .null => h.update(&[_]u8{0}),
        .int => |i| {
            h.update(&[_]u8{1});
            h.update(std.mem.asBytes(&i));
        },
        .float => |f| {
            if (@floor(f) == f and f >= -9.0e18 and f <= 9.0e18) {
                const i: i64 = @intFromFloat(f);
                h.update(&[_]u8{1});
                h.update(std.mem.asBytes(&i));
            } else {
                h.update(&[_]u8{3});
                h.update(std.mem.asBytes(&f));
            }
        },
        .text => |t| {
            h.update(&[_]u8{2});
            h.update(t);
        },
    }
    return h.final();
}

pub fn hashRow(vals: []const Value) u64 {
    var acc: u64 = 0x9e3779b97f4a7c15;
    for (vals) |v| {
        acc = (acc ^ hash(v)) *% 0x100000001b3;
        acc ^= acc >> 29;
    }
    return acc;
}

pub const ArithOp = enum { add, sub, mul, div, mod };

/// Arithmetic with SQLite-like rules: int op int stays int (overflow falls back to
/// float), division by zero gives NULL, text is not coerced.
pub fn arith(op: ArithOp, a: Value, b: Value) Value {
    if (a == .null or b == .null) return .null;
    if (a == .int and b == .int) {
        const x = a.int;
        const y = b.int;
        switch (op) {
            .add => if (std.math.add(i64, x, y)) |r| return .{ .int = r } else |_| {},
            .sub => if (std.math.sub(i64, x, y)) |r| return .{ .int = r } else |_| {},
            .mul => if (std.math.mul(i64, x, y)) |r| return .{ .int = r } else |_| {},
            .div => {
                if (y == 0) return .null;
                if (x == std.math.minInt(i64) and y == -1) return .{ .float = -@as(f64, @floatFromInt(x)) };
                return .{ .int = @divTrunc(x, y) };
            },
            .mod => {
                if (y == 0) return .null;
                if (y == -1) return .{ .int = 0 };
                return .{ .int = @rem(x, y) };
            },
        }
    }
    const x = a.asFloat() orelse return .null;
    const y = b.asFloat() orelse return .null;
    return switch (op) {
        .add => .{ .float = x + y },
        .sub => .{ .float = x - y },
        .mul => .{ .float = x * y },
        .div => if (y == 0) .null else .{ .float = x / y },
        .mod => if (y == 0) .null else .{ .float = @rem(x, y) },
    };
}

/// SQL LIKE with % and _ wildcards, ASCII case-insensitive like SQLite.
pub fn like(text: []const u8, pattern: []const u8) bool {
    var ti: usize = 0;
    var pi: usize = 0;
    var star_p: ?usize = null;
    var star_t: usize = 0;
    while (ti < text.len) {
        if (pi < pattern.len and (pattern[pi] == '_' or std.ascii.toLower(pattern[pi]) == std.ascii.toLower(text[ti]))) {
            ti += 1;
            pi += 1;
        } else if (pi < pattern.len and pattern[pi] == '%') {
            star_p = pi;
            star_t = ti;
            pi += 1;
        } else if (star_p) |sp| {
            pi = sp + 1;
            star_t += 1;
            ti = star_t;
        } else return false;
    }
    while (pi < pattern.len and pattern[pi] == '%') pi += 1;
    return pi == pattern.len;
}

test "order and equality" {
    try std.testing.expect(orderCompare(.null, .{ .int = 1 }) == .lt);
    try std.testing.expect(orderCompare(.{ .int = 2 }, .{ .float = 2.0 }) == .eq);
    try std.testing.expect(eql(.{ .int = 2 }, .{ .float = 2.0 }, false));
    try std.testing.expect(hash(.{ .int = 2 }) == hash(.{ .float = 2.0 }));
    try std.testing.expect(!eql(.null, .null, false));
    try std.testing.expect(eql(.null, .null, true));
    try std.testing.expect(orderCompare(.{ .int = 5 }, .{ .text = "a" }) == .lt);
}

test "arithmetic" {
    try std.testing.expectEqual(@as(i64, 3), arith(.div, .{ .int = 7 }, .{ .int = 2 }).int);
    try std.testing.expect(arith(.div, .{ .int = 7 }, .{ .int = 0 }) == .null);
    try std.testing.expectEqual(@as(f64, 3.5), arith(.div, .{ .float = 7 }, .{ .int = 2 }).float);
}

test "like" {
    try std.testing.expect(like("Nairobi", "nai%"));
    try std.testing.expect(like("Nairobi", "%rob%"));
    try std.testing.expect(like("abc", "a_c"));
    try std.testing.expect(!like("abc", "a_d"));
    try std.testing.expect(like("", "%"));
}
