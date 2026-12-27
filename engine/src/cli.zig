//! Native command line: reads SQL from stdin and prints the JSON result.
//!   rowtrace [--sample[=northwind|hospital]] [--dump] [--catalog]
//! --sample loads a demo database first (northwind by default); --dump prints the
//! database as SQL instead of running anything; --catalog prints tables and statistics.

const std = @import("std");
const Engine = @import("engine.zig").Engine;
const sample = @import("sample.zig");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    var use_sample: ?sample.Database = null;
    var dump = false;
    var show_catalog = false;
    for (args[1..]) |a| {
        if (std.mem.eql(u8, a, "--sample")) use_sample = .northwind else if (std.mem.startsWith(u8, a, "--sample=")) {
            use_sample = sample.Database.fromName(a[9..]) orelse {
                std.debug.print("unknown database: {s}\n", .{a[9..]});
                return error.BadArgs;
            };
        } else if (std.mem.eql(u8, a, "--dump")) dump = true else if (std.mem.eql(u8, a, "--catalog")) show_catalog = true else {
            std.debug.print("unknown argument: {s}\n", .{a});
            return error.BadArgs;
        }
    }

    var e = Engine.init(gpa);
    defer e.deinit();
    if (use_sample) |db| try sample.load(&e, db, .{});

    var out_buf: [64 * 1024]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), io, &out_buf);
    const w = &stdout.interface;

    if (dump) {
        var sql: std.ArrayList(u8) = .empty;
        defer sql.deinit(gpa);
        try sample.dumpSql(gpa, &e.cat, &sql);
        try w.writeAll(sql.items);
        try w.flush();
        return;
    }
    if (show_catalog) {
        try w.writeAll(try e.catalogJson());
        try w.writeAll("\n");
        try w.flush();
        return;
    }

    var in_buf: [64 * 1024]u8 = undefined;
    var stdin: std.Io.File.Reader = .init(.stdin(), io, &in_buf);
    const input = try stdin.interface.allocRemaining(arena, .unlimited);
    try w.writeAll(try e.execute(input));
    try w.writeAll("\n");
    try w.flush();
}
