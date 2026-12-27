//! Tables, hash indexes and the statistics ANALYZE collects.

const std = @import("std");
const val = @import("value.zig");
const Value = val.Value;
const ast = @import("ast.zig");

pub const HISTOGRAM_BUCKETS = 100;
/// Columns with at most this many distinct values keep all of them as common values.
pub const MAX_MCV = 25;
/// Otherwise, up to this many clearly-more-common-than-average values are kept.
pub const MAX_COMMON = 10;

pub const Column = struct {
    name: []const u8,
    ty: ast.ColType,
};

pub const Entry = struct { v: Value, row: u32 };
pub const Bound = struct { v: Value, inclusive: bool };

/// Ordered index: (value, row) pairs kept sorted, so it answers both equality and
/// range lookups with a binary search. Inserts append and mark it unsorted; it is
/// re-sorted on the next lookup, which keeps bulk loads fast.
pub const Index = struct {
    name: []const u8,
    col: u16,
    entries: std.ArrayList(Entry) = .empty,
    sorted: bool = true,

    fn entryLess(_: void, a: Entry, b: Entry) bool {
        const o = val.orderCompare(a.v, b.v);
        if (o != .eq) return o == .lt;
        return a.row < b.row;
    }

    pub fn insert(ix: *Index, gpa: std.mem.Allocator, v: Value, row: u32) !void {
        if (v == .null) return;
        if (ix.sorted and ix.entries.items.len > 0) {
            const last = ix.entries.items[ix.entries.items.len - 1];
            if (entryLess({}, .{ .v = v, .row = row }, last)) ix.sorted = false;
        }
        try ix.entries.append(gpa, .{ .v = v, .row = row });
    }

    fn ensureSorted(ix: *Index) void {
        if (ix.sorted) return;
        std.mem.sort(Entry, ix.entries.items, {}, entryLess);
        ix.sorted = true;
    }

    /// First position whose value is >= v (or > v when `strict`).
    fn lowerBound(ix: *Index, v: Value, strict: bool) usize {
        var lo: usize = 0;
        var hi: usize = ix.entries.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const o = val.orderCompare(ix.entries.items[mid].v, v);
            const go_right = if (strict) o != .gt else o == .lt;
            if (go_right) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    /// Rows whose value equals `v`.
    pub fn lookup(ix: *Index, v: Value) []const Entry {
        if (v == .null) return &.{};
        ix.ensureSorted();
        const a = ix.lowerBound(v, false);
        const b = ix.lowerBound(v, true);
        return ix.entries.items[a..b];
    }

    /// Rows with a value between the bounds (either may be open).
    pub fn range(ix: *Index, lo: ?Bound, hi: ?Bound) []const Entry {
        ix.ensureSorted();
        const a = if (lo) |l| ix.lowerBound(l.v, !l.inclusive) else 0;
        const b = if (hi) |h| ix.lowerBound(h.v, h.inclusive) else ix.entries.items.len;
        if (b <= a) return &.{};
        return ix.entries.items[a..b];
    }

    pub fn deinit(ix: *Index, gpa: std.mem.Allocator) void {
        ix.entries.deinit(gpa);
        gpa.free(ix.name);
    }
};

pub const ColStats = struct {
    ndv: f64 = 0,
    null_frac: f64 = 0,
    /// Numeric range and equi-depth histogram bounds (HISTOGRAM_BUCKETS + 1 values),
    /// present when the column has numeric values.
    min: ?f64 = null,
    max: ?f64 = null,
    hist: []f64 = &.{},
    /// Equi-depth bounds for text columns, compared as text.
    text_hist: []Value = &.{},
    /// Most common values and the fraction of rows holding each.
    mcv: []Value = &.{},
    mcv_freq: []f64 = &.{},
};

/// Functional dependency a -> b: the fraction of rows whose b is the most common b
/// among rows sharing their a (1.0 means a fully determines b).
pub const Dependency = struct { from: u16, to: u16, degree: f64 };

pub const Table = struct {
    name: []const u8,
    columns: []Column,
    rows: std.ArrayList([]Value) = .empty,
    indexes: std.ArrayList(Index) = .empty,
    stats: ?[]ColStats = null,
    stats_rows: f64 = 0,
    /// Columns covered by CREATE STATISTICS and the dependencies found among them.
    ext_cols: []u16 = &.{},
    deps: []Dependency = &.{},

    pub fn colIndex(t: *const Table, name: []const u8) ?u16 {
        for (t.columns, 0..) |c, i| if (std.ascii.eqlIgnoreCase(c.name, name)) return @intCast(i);
        return null;
    }

    pub fn indexOn(t: *Table, col: u16) ?*Index {
        for (t.indexes.items) |*ix| if (ix.col == col) return ix;
        return null;
    }

    pub fn rowCount(t: *const Table) f64 {
        return @floatFromInt(t.rows.items.len);
    }

    pub fn insertRow(t: *Table, gpa: std.mem.Allocator, vals: []const Value) !void {
        const row = try gpa.alloc(Value, vals.len);
        for (vals, 0..) |v, i| {
            row[i] = switch (v) {
                .text => |s| .{ .text = try gpa.dupe(u8, s) },
                else => v,
            };
        }
        const id: u32 = @intCast(t.rows.items.len);
        try t.rows.append(gpa, row);
        for (t.indexes.items) |*ix| try ix.insert(gpa, row[ix.col], id);
    }

    pub fn addIndex(t: *Table, gpa: std.mem.Allocator, name: []const u8, col: u16) !void {
        var ix: Index = .{ .name = try gpa.dupe(u8, name), .col = col };
        for (t.rows.items, 0..) |row, i| try ix.insert(gpa, row[col], @intCast(i));
        try t.indexes.append(gpa, ix);
    }

    fn freeStats(t: *Table, gpa: std.mem.Allocator) void {
        if (t.stats) |cols| {
            for (cols) |cs| {
                gpa.free(cs.hist);
                for (cs.text_hist) |v| if (v == .text) gpa.free(v.text);
                gpa.free(cs.text_hist);
                for (cs.mcv) |v| if (v == .text) gpa.free(v.text);
                gpa.free(cs.mcv);
                gpa.free(cs.mcv_freq);
            }
            gpa.free(cols);
        }
        t.stats = null;
    }

    pub fn dropExtended(t: *Table, gpa: std.mem.Allocator) void {
        gpa.free(t.ext_cols);
        gpa.free(t.deps);
        t.ext_cols = &.{};
        t.deps = &.{};
    }

    pub fn deinit(t: *Table, gpa: std.mem.Allocator) void {
        t.freeStats(gpa);
        t.dropExtended(gpa);
        for (t.rows.items) |row| {
            for (row) |v| if (v == .text) gpa.free(v.text);
            gpa.free(row);
        }
        t.rows.deinit(gpa);
        for (t.indexes.items) |*ix| ix.deinit(gpa);
        t.indexes.deinit(gpa);
        for (t.columns) |c| gpa.free(c.name);
        gpa.free(t.columns);
        gpa.free(t.name);
    }

    /// Computes per-column statistics from every row (the tables are small enough
    /// that sampling would only add noise), then refreshes dependency statistics.
    pub fn analyze(t: *Table, gpa: std.mem.Allocator) !void {
        t.freeStats(gpa);
        const n = t.rows.items.len;
        const cols = try gpa.alloc(ColStats, t.columns.len);
        for (cols) |*c| c.* = .{};
        t.stats = cols;
        t.stats_rows = @floatFromInt(n);
        if (n == 0) return;
        const nf: f64 = @floatFromInt(n);

        var nums: std.ArrayList(f64) = .empty;
        defer nums.deinit(gpa);
        var counts: std.AutoHashMapUnmanaged(u64, struct { count: u32, row: u32 }) = .empty;
        defer counts.deinit(gpa);

        for (t.columns, 0..) |_, ci| {
            nums.clearRetainingCapacity();
            counts.clearRetainingCapacity();
            var nulls: usize = 0;
            for (t.rows.items, 0..) |row, ri| {
                const v = row[ci];
                if (v == .null) {
                    nulls += 1;
                    continue;
                }
                if (v.asFloat()) |f| try nums.append(gpa, f);
                const gop = try counts.getOrPut(gpa, val.hash(v));
                if (gop.found_existing) gop.value_ptr.count += 1 else gop.value_ptr.* = .{ .count = 1, .row = @intCast(ri) };
            }
            const cs = &cols[ci];
            cs.null_frac = @as(f64, @floatFromInt(nulls)) / nf;
            cs.ndv = @floatFromInt(counts.count());

            // Most common values: those clearly more frequent than average.
            const non_null: f64 = nf - @as(f64, @floatFromInt(nulls));
            if (cs.ndv > 0 and cs.ndv < non_null) {
                const CountEntry = struct { count: u32, row: u32 };
                var entries: std.ArrayList(CountEntry) = .empty;
                defer entries.deinit(gpa);
                var it = counts.valueIterator();
                while (it.next()) |e| try entries.append(gpa, .{ .count = e.count, .row = e.row });
                std.mem.sort(CountEntry, entries.items, {}, struct {
                    fn lt(_: void, a: CountEntry, b: CountEntry) bool {
                        if (a.count != b.count) return a.count > b.count;
                        return a.row < b.row;
                    }
                }.lt);
                const avg = non_null / cs.ndv;
                var k: usize = 0;
                if (entries.items.len <= MAX_MCV) {
                    // Few distinct values: keep them all, so every equality is exact.
                    k = entries.items.len;
                } else {
                    while (k < entries.items.len and k < MAX_COMMON) : (k += 1) {
                        const c: f64 = @floatFromInt(entries.items[k].count);
                        if (c < avg * 1.25 or c < 2) break;
                    }
                }
                cs.mcv = try gpa.alloc(Value, k);
                cs.mcv_freq = try gpa.alloc(f64, k);
                for (0..k) |i| {
                    const v = t.rows.items[entries.items[i].row][ci];
                    cs.mcv[i] = if (v == .text) .{ .text = try gpa.dupe(u8, v.text) } else v;
                    cs.mcv_freq[i] = @as(f64, @floatFromInt(entries.items[i].count)) / nf;
                }
            }

            if (nums.items.len == 0 and non_null > 0) {
                var texts: std.ArrayList([]const u8) = .empty;
                defer texts.deinit(gpa);
                for (t.rows.items) |row| if (row[ci] == .text) try texts.append(gpa, row[ci].text);
                if (texts.items.len > 0) {
                    std.mem.sort([]const u8, texts.items, {}, struct {
                        fn lt(_: void, a: []const u8, b: []const u8) bool {
                            return std.mem.order(u8, a, b) == .lt;
                        }
                    }.lt);
                    cs.text_hist = try gpa.alloc(Value, HISTOGRAM_BUCKETS + 1);
                    const m = texts.items.len;
                    for (0..HISTOGRAM_BUCKETS + 1) |b| {
                        const idx = @min(m - 1, (b * (m - 1)) / HISTOGRAM_BUCKETS);
                        cs.text_hist[b] = .{ .text = try gpa.dupe(u8, texts.items[idx]) };
                    }
                }
            }
            if (nums.items.len > 0) {
                std.mem.sort(f64, nums.items, {}, std.sort.asc(f64));
                cs.min = nums.items[0];
                cs.max = nums.items[nums.items.len - 1];
                cs.hist = try gpa.alloc(f64, HISTOGRAM_BUCKETS + 1);
                const m = nums.items.len;
                for (0..HISTOGRAM_BUCKETS + 1) |b| {
                    const idx = @min(m - 1, (b * (m - 1)) / HISTOGRAM_BUCKETS);
                    cs.hist[b] = nums.items[idx];
                }
            }
        }
        try t.computeDependencies(gpa);
    }

    pub fn setExtended(t: *Table, gpa: std.mem.Allocator, cols: []const u16) !void {
        t.dropExtended(gpa);
        t.ext_cols = try gpa.dupe(u16, cols);
        try t.computeDependencies(gpa);
    }

    fn computeDependencies(t: *Table, gpa: std.mem.Allocator) !void {
        gpa.free(t.deps);
        t.deps = &.{};
        if (t.ext_cols.len < 2 or t.rows.items.len == 0) return;
        var deps: std.ArrayList(Dependency) = .empty;
        errdefer deps.deinit(gpa);
        const Key = struct { a: u64, b: u64 };
        var pair_counts: std.AutoHashMapUnmanaged(Key, u32) = .empty;
        defer pair_counts.deinit(gpa);
        var best: std.AutoHashMapUnmanaged(u64, u32) = .empty;
        defer best.deinit(gpa);
        for (t.ext_cols) |a| for (t.ext_cols) |b| {
            if (a == b) continue;
            pair_counts.clearRetainingCapacity();
            best.clearRetainingCapacity();
            for (t.rows.items) |row| {
                const k: Key = .{ .a = val.hash(row[a]), .b = val.hash(row[b]) };
                const gop = try pair_counts.getOrPut(gpa, k);
                if (gop.found_existing) gop.value_ptr.* += 1 else gop.value_ptr.* = 1;
            }
            var it = pair_counts.iterator();
            while (it.next()) |e| {
                const g = try best.getOrPut(gpa, e.key_ptr.a);
                if (!g.found_existing or g.value_ptr.* < e.value_ptr.*) g.value_ptr.* = e.value_ptr.*;
            }
            var total: u64 = 0;
            var bit = best.valueIterator();
            while (bit.next()) |c| total += c.*;
            const degree = @as(f64, @floatFromInt(total)) / t.rowCount();
            try deps.append(gpa, .{ .from = a, .to = b, .degree = degree });
        };
        t.deps = try deps.toOwnedSlice(gpa);
    }
};

pub const Catalog = struct {
    gpa: std.mem.Allocator,
    tables: std.ArrayList(*Table) = .empty,

    pub fn init(gpa: std.mem.Allocator) Catalog {
        return .{ .gpa = gpa };
    }

    pub fn deinit(c: *Catalog) void {
        for (c.tables.items) |t| {
            t.deinit(c.gpa);
            c.gpa.destroy(t);
        }
        c.tables.deinit(c.gpa);
    }

    pub fn get(c: *Catalog, name: []const u8) ?*Table {
        for (c.tables.items) |t| if (std.ascii.eqlIgnoreCase(t.name, name)) return t;
        return null;
    }

    pub fn create(c: *Catalog, name: []const u8, defs: []const ast.ColumnDef) !*Table {
        const cols = try c.gpa.alloc(Column, defs.len);
        for (defs, 0..) |d, i| cols[i] = .{ .name = try c.gpa.dupe(u8, d.name), .ty = d.ty };
        const t = try c.gpa.create(Table);
        t.* = .{ .name = try c.gpa.dupe(u8, name), .columns = cols };
        try c.tables.append(c.gpa, t);
        for (defs, 0..) |d, i| {
            if (d.primary_key) {
                const ixname = try std.fmt.allocPrint(c.gpa, "{s}_pkey", .{name});
                defer c.gpa.free(ixname);
                try t.addIndex(c.gpa, ixname, @intCast(i));
            }
        }
        return t;
    }

    pub fn drop(c: *Catalog, name: []const u8) bool {
        for (c.tables.items, 0..) |t, i| {
            if (std.ascii.eqlIgnoreCase(t.name, name)) {
                t.deinit(c.gpa);
                c.gpa.destroy(t);
                _ = c.tables.orderedRemove(i);
                return true;
            }
        }
        return false;
    }
};

test "analyze collects ndv, mcv and histogram" {
    const gpa = std.testing.allocator;
    var cat = Catalog.init(gpa);
    defer cat.deinit();
    const t = try cat.create("t", &.{
        .{ .name = "id", .ty = .int, .primary_key = true },
        .{ .name = "city", .ty = .text, .primary_key = false },
    });
    for (0..100) |i| {
        const city: []const u8 = if (i < 60) "Nairobi" else if (i < 80) "Mombasa" else if (i % 2 == 0) "Kisumu" else "Nakuru";
        try t.insertRow(gpa, &.{ .{ .int = @intCast(i) }, .{ .text = city } });
    }
    try t.analyze(gpa);
    const s = t.stats.?;
    try std.testing.expectEqual(@as(f64, 100), s[0].ndv);
    try std.testing.expectEqual(@as(f64, 4), s[1].ndv);
    try std.testing.expectEqualStrings("Nairobi", s[1].mcv[0].text);
    try std.testing.expectApproxEqAbs(@as(f64, 0.6), s[1].mcv_freq[0], 1e-9);
    try std.testing.expectEqual(@as(f64, 0), s[0].min.?);
    try std.testing.expectEqual(@as(f64, 99), s[0].max.?);
    try std.testing.expectEqual(@as(usize, 1), t.indexOn(0).?.lookup(.{ .int = 42 }).len);
    try std.testing.expectEqual(@as(usize, 10), t.indexOn(0).?.range(.{ .v = .{ .int = 10 }, .inclusive = true }, .{ .v = .{ .int = 20 }, .inclusive = false }).len);
    try std.testing.expectEqual(@as(usize, HISTOGRAM_BUCKETS + 1), s[1].text_hist.len);
}
