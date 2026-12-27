//! Minimal JSON writer over an ArrayList(u8).

const std = @import("std");
const Value = @import("value.zig").Value;

pub const Writer = struct {
    buf: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
    need_comma: bool = false,

    pub fn raw(w: *Writer, s: []const u8) !void {
        try w.buf.appendSlice(w.gpa, s);
    }

    fn sep(w: *Writer) !void {
        if (w.need_comma) try w.buf.append(w.gpa, ',');
        w.need_comma = true;
    }

    pub fn beginObject(w: *Writer) !void {
        try w.sep();
        try w.buf.append(w.gpa, '{');
        w.need_comma = false;
    }

    pub fn endObject(w: *Writer) !void {
        try w.buf.append(w.gpa, '}');
        w.need_comma = true;
    }

    pub fn beginArray(w: *Writer) !void {
        try w.sep();
        try w.buf.append(w.gpa, '[');
        w.need_comma = false;
    }

    pub fn endArray(w: *Writer) !void {
        try w.buf.append(w.gpa, ']');
        w.need_comma = true;
    }

    /// Writes `"key":` and leaves the writer ready for the value.
    pub fn key(w: *Writer, k: []const u8) !void {
        try w.sep();
        try w.writeString(k);
        try w.buf.append(w.gpa, ':');
        w.need_comma = false;
    }

    fn writeString(w: *Writer, s: []const u8) !void {
        try w.buf.append(w.gpa, '"');
        for (s) |c| switch (c) {
            '"' => try w.raw("\\\""),
            '\\' => try w.raw("\\\\"),
            '\n' => try w.raw("\\n"),
            '\r' => try w.raw("\\r"),
            '\t' => try w.raw("\\t"),
            0...8, 11, 12, 14...0x1f => try w.buf.print(w.gpa, "\\u{x:0>4}", .{c}),
            else => try w.buf.append(w.gpa, c),
        };
        try w.buf.append(w.gpa, '"');
    }

    pub fn string(w: *Writer, s: []const u8) !void {
        try w.sep();
        try w.writeString(s);
    }

    pub fn int(w: *Writer, i: anytype) !void {
        try w.sep();
        try w.buf.print(w.gpa, "{d}", .{i});
    }

    pub fn float(w: *Writer, f: f64) !void {
        try w.sep();
        if (std.math.isNan(f) or std.math.isInf(f)) return w.raw("null");
        if (@floor(f) == f and @abs(f) < 1e15) {
            const i: i64 = @intFromFloat(f);
            return w.buf.print(w.gpa, "{d}", .{i});
        }
        try w.buf.print(w.gpa, "{d}", .{f});
    }

    pub fn boolean(w: *Writer, b: bool) !void {
        try w.sep();
        try w.raw(if (b) "true" else "false");
    }

    pub fn nul(w: *Writer) !void {
        try w.sep();
        try w.raw("null");
    }

    pub fn value(w: *Writer, v: Value) !void {
        switch (v) {
            .null => try w.nul(),
            .int => |i| try w.int(i),
            .float => |f| {
                try w.sep();
                if (std.math.isNan(f) or std.math.isInf(f)) return w.raw("null");
                try w.buf.print(w.gpa, "{d}", .{f});
                // Keep floats recognisable as floats: 2.0 prints as 2.0, not 2.
                if (@floor(f) == f and @abs(f) < 1e15) try w.raw(".0");
            },
            .text => |t| try w.string(t),
        }
    }

    pub fn field(w: *Writer, k: []const u8, v: anytype) !void {
        try w.key(k);
        const T = @TypeOf(v);
        switch (@typeInfo(T)) {
            .bool => try w.boolean(v),
            .int, .comptime_int => try w.int(v),
            .float, .comptime_float => try w.float(v),
            .pointer => try w.string(v),
            .optional => if (v) |x| try w.field2(x) else try w.nul(),
            else => @compileError("unsupported field type " ++ @typeName(T)),
        }
    }

    fn field2(w: *Writer, v: anytype) !void {
        const T = @TypeOf(v);
        switch (@typeInfo(T)) {
            .bool => try w.boolean(v),
            .int, .comptime_int => try w.int(v),
            .float, .comptime_float => try w.float(v),
            .pointer => try w.string(v),
            else => @compileError("unsupported field type " ++ @typeName(T)),
        }
    }
};

test "writer escapes and nests" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    var w: Writer = .{ .buf = &buf, .gpa = gpa };
    try w.beginObject();
    try w.field("a", @as(i64, 1));
    try w.field("b", "x\"y");
    try w.key("c");
    try w.beginArray();
    try w.value(.{ .float = 2 });
    try w.value(.null);
    try w.value(.{ .text = "t" });
    try w.endArray();
    try w.endObject();
    try std.testing.expectEqualStrings("{\"a\":1,\"b\":\"x\\\"y\",\"c\":[2.0,null,\"t\"]}", buf.items);
}
