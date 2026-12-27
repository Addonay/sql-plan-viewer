//! WebAssembly entry points. JavaScript writes SQL into memory from `rowtrace_alloc`,
//! calls `rowtrace_exec`, then reads `rowtrace_result_len` bytes at `rowtrace_result_ptr`.

const std = @import("std");
const Engine = @import("engine.zig").Engine;
const sample = @import("sample.zig");

const gpa = std.heap.wasm_allocator;
var engine: Engine = undefined;
var ready = false;
var result: []const u8 = "";

fn get() *Engine {
    if (!ready) {
        engine = Engine.init(gpa);
        ready = true;
    }
    return &engine;
}

fn setResult(r: anyerror![]const u8) void {
    result = r catch |err| switch (err) {
        error.OutOfMemory => "{\"results\":[{\"kind\":\"error\",\"errorKind\":\"memory\",\"message\":\"out of memory\"}]}",
        else => "{\"results\":[{\"kind\":\"error\",\"errorKind\":\"internal\",\"message\":\"internal error\"}]}",
    };
}

export fn rowtrace_alloc(len: usize) ?[*]u8 {
    const buf = gpa.alloc(u8, len) catch return null;
    return buf.ptr;
}

export fn rowtrace_free(ptr: [*]u8, len: usize) void {
    gpa.free(ptr[0..len]);
}

export fn rowtrace_exec(ptr: [*]const u8, len: usize) void {
    setResult(get().execute(ptr[0..len]));
}

export fn rowtrace_catalog() void {
    setResult(get().catalogJson());
}

/// Drops every table and resets settings, then loads a demo database:
/// 0 = northwind.db, 1 = hospital.db.
export fn rowtrace_load_sample(which: u32) void {
    const e = get();
    e.deinit();
    engine = Engine.init(gpa);
    sample.load(&engine, if (which == 1) .hospital else .northwind, .{}) catch |err| {
        setResult(err);
        return;
    };
    setResult(e.catalogJson());
}

export fn rowtrace_reset() void {
    if (ready) engine.deinit();
    engine = Engine.init(gpa);
    ready = true;
    result = "{}";
}

export fn rowtrace_result_ptr() [*]const u8 {
    return result.ptr;
}

export fn rowtrace_result_len() usize {
    return result.len;
}
