//! A deterministic sample shop database: customers, products, orders and items.
//! Distributions are skewed and some columns are correlated on purpose, so the
//! planner's assumptions (uniformity, independence) visibly break in places.

const std = @import("std");
const Value = @import("value.zig").Value;
const Engine = @import("engine.zig").Engine;
const catalog = @import("catalog.zig");

/// splitmix64: tiny, fast and identical on every platform.
const Rng = struct {
    s: u64,
    fn next(r: *Rng) u64 {
        r.s +%= 0x9e3779b97f4a7c15;
        var z = r.s;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        return z ^ (z >> 31);
    }
    fn float(r: *Rng) f64 {
        return @as(f64, @floatFromInt(r.next() >> 11)) / @as(f64, @floatFromInt(@as(u64, 1) << 53));
    }
    fn below(r: *Rng, n: usize) usize {
        return @intCast(r.next() % @as(u64, n));
    }
};

const City = struct { name: []const u8, country: u8, weight: u32 };
const Country = struct { name: []const u8, currency: []const u8, region: []const u8 };

const countries = [_]Country{
    .{ .name = "Kenya", .currency = "KES", .region = "East Africa" },
    .{ .name = "Uganda", .currency = "UGX", .region = "East Africa" },
    .{ .name = "Tanzania", .currency = "TZS", .region = "East Africa" },
    .{ .name = "Rwanda", .currency = "RWF", .region = "East Africa" },
    .{ .name = "Nigeria", .currency = "NGN", .region = "West Africa" },
    .{ .name = "Ghana", .currency = "GHS", .region = "West Africa" },
    .{ .name = "South Africa", .currency = "ZAR", .region = "Southern Africa" },
    .{ .name = "Egypt", .currency = "EGP", .region = "North Africa" },
};

const cities = [_]City{
    .{ .name = "Nairobi", .country = 0, .weight = 14 },
    .{ .name = "Mombasa", .country = 0, .weight = 6 },
    .{ .name = "Kisumu", .country = 0, .weight = 4 },
    .{ .name = "Nakuru", .country = 0, .weight = 3 },
    .{ .name = "Eldoret", .country = 0, .weight = 3 },
    .{ .name = "Kampala", .country = 1, .weight = 9 },
    .{ .name = "Entebbe", .country = 1, .weight = 2 },
    .{ .name = "Dar es Salaam", .country = 2, .weight = 8 },
    .{ .name = "Arusha", .country = 2, .weight = 3 },
    .{ .name = "Kigali", .country = 3, .weight = 7 },
    .{ .name = "Lagos", .country = 4, .weight = 12 },
    .{ .name = "Abuja", .country = 4, .weight = 5 },
    .{ .name = "Accra", .country = 5, .weight = 7 },
    .{ .name = "Kumasi", .country = 5, .weight = 3 },
    .{ .name = "Johannesburg", .country = 6, .weight = 6 },
    .{ .name = "Cape Town", .country = 6, .weight = 5 },
    .{ .name = "Cairo", .country = 7, .weight = 7 },
    .{ .name = "Alexandria", .country = 7, .weight = 3 },
};

const first_names = [_][]const u8{
    "Amina", "Brian", "Chloe", "David", "Esther", "Faith", "George", "Halima", "Ian",    "Joy",
    "Kevin", "Linet", "Moses", "Njeri", "Otieno", "Pendo", "Quinn",  "Rehema", "Samuel", "Tumaini",
    "Umar",  "Vera",  "Wanjiru", "Xavier", "Yusuf", "Zawadi", "Kofi", "Ngozi",  "Thabo",  "Nadia",
};
const last_names = [_][]const u8{
    "Otieno", "Kamau",  "Mwangi", "Achieng", "Okafor", "Mensah", "Nkosi", "Hassan", "Mugisha", "Uwase",
    "Njoroge", "Wekesa", "Adeyemi", "Boateng", "Dlamini", "Farouk", "Kiprop", "Akinyi", "Juma", "Said",
};
const categories = [_]struct { name: []const u8, weight: u32, base: f64 }{
    .{ .name = "Groceries", .weight = 20, .base = 4 },
    .{ .name = "Phones", .weight = 6, .base = 180 },
    .{ .name = "Laptops", .weight = 3, .base = 650 },
    .{ .name = "Books", .weight = 12, .base = 15 },
    .{ .name = "Clothing", .weight = 14, .base = 25 },
    .{ .name = "Shoes", .weight = 8, .base = 45 },
    .{ .name = "Home", .weight = 10, .base = 35 },
    .{ .name = "Beauty", .weight = 9, .base = 12 },
    .{ .name = "Toys", .weight = 6, .base = 20 },
    .{ .name = "Sports", .weight = 5, .base = 40 },
    .{ .name = "Garden", .weight = 4, .base = 30 },
    .{ .name = "Music", .weight = 3, .base = 60 },
};
const adjectives = [_][]const u8{ "Classic", "Smart", "Mini", "Pro", "Eco", "Deluxe", "Basic", "Ultra", "Travel", "Family" };

pub const Scale = struct {
    customers: u32 = 3000,
    products: u32 = 400,
    orders: u32 = 30000,
};

fn pickWeighted(rng: *Rng, weights: []const u32) usize {
    var total: u32 = 0;
    for (weights) |w| total += w;
    var x: u32 = @intCast(rng.below(total));
    for (weights, 0..) |w, i| {
        if (x < w) return i;
        x -= w;
    }
    return weights.len - 1;
}

pub const schema_sql =
    \\CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT, email TEXT, city TEXT, country TEXT, currency TEXT, region TEXT, signup_year INTEGER, tier TEXT);
    \\CREATE TABLE products (id INTEGER PRIMARY KEY, name TEXT, category TEXT, price REAL);
    \\CREATE TABLE orders (id INTEGER PRIMARY KEY, customer_id INTEGER, order_date INTEGER, status TEXT, total REAL);
    \\CREATE TABLE order_items (id INTEGER PRIMARY KEY, order_id INTEGER, product_id INTEGER, quantity INTEGER, unit_price REAL);
    \\CREATE INDEX customers_email ON customers (email);
    \\CREATE INDEX orders_customer_id ON orders (customer_id);
    \\CREATE INDEX order_items_order_id ON order_items (order_id);
;

/// Creates and fills the sample tables, then runs ANALYZE.
pub fn load(e: *Engine, scale: Scale) !void {
    const res = try e.execute(schema_sql);
    if (std.mem.indexOf(u8, res, "\"error\"") != null) return error.SampleSchemaFailed;
    const gpa = e.gpa;
    var rng: Rng = .{ .s = 20261227 };
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(gpa);

    const customers = e.cat.get("customers").?;
    var city_w: [cities.len]u32 = undefined;
    for (cities, 0..) |c, i| city_w[i] = c.weight;
    for (1..scale.customers + 1) |id| {
        const fname = first_names[rng.below(first_names.len)];
        const lname = last_names[rng.below(last_names.len)];
        const city = cities[pickWeighted(&rng, &city_w)];
        const country = countries[city.country];
        const tier_roll = rng.float();
        const tier: []const u8 = if (tier_roll < 0.70) "bronze" else if (tier_roll < 0.92) "silver" else "gold";
        const name = try std.fmt.allocPrint(gpa, "{s} {s}", .{ fname, lname });
        defer gpa.free(name);
        scratch.clearRetainingCapacity();
        try scratch.print(gpa, "{s}.{s}{d}@example.com", .{ fname, lname, id });
        for (scratch.items) |*c| c.* = std.ascii.toLower(c.*);
        try customers.insertRow(gpa, &.{
            .{ .int = @intCast(id) },
            .{ .text = name },
            .{ .text = scratch.items },
            .{ .text = city.name },
            .{ .text = country.name },
            .{ .text = country.currency },
            .{ .text = country.region },
            .{ .int = 2018 + @as(i64, @intCast(rng.below(9))) },
            .{ .text = tier },
        });
    }

    const products = e.cat.get("products").?;
    var cat_w: [categories.len]u32 = undefined;
    for (categories, 0..) |c, i| cat_w[i] = c.weight;
    var prices = try gpa.alloc(f64, scale.products + 1);
    defer gpa.free(prices);
    for (1..scale.products + 1) |id| {
        const c = categories[pickWeighted(&rng, &cat_w)];
        const price = @round(c.base * (0.5 + 1.5 * rng.float()) * 100) / 100;
        prices[id] = price;
        const name = try std.fmt.allocPrint(gpa, "{s} {s} {d}", .{ adjectives[rng.below(adjectives.len)], c.name, id });
        defer gpa.free(name);
        try products.insertRow(gpa, &.{ .{ .int = @intCast(id) }, .{ .text = name }, .{ .text = c.name }, .{ .float = price } });
    }

    const orders = e.cat.get("orders").?;
    const items = e.cat.get("order_items").?;
    var item_id: i64 = 1;
    for (1..scale.orders + 1) |id| {
        // Skewed: low customer ids order far more often.
        const u = rng.float();
        const cust: i64 = 1 + @as(i64, @intFromFloat(@floor(@as(f64, @floatFromInt(scale.customers)) * u * u)));
        const day: i64 = @intCast(rng.below(730));
        const s = rng.float();
        const status: []const u8 = if (s < 0.80) "delivered" else if (s < 0.90) "shipped" else if (s < 0.97) "pending" else "cancelled";
        const n_items = 1 + rng.below(5);
        var total: f64 = 0;
        for (0..n_items) |_| {
            // Popular products: a small set of ids gets most of the orders.
            const v = rng.float();
            const pid: i64 = 1 + @as(i64, @intFromFloat(@floor(@as(f64, @floatFromInt(scale.products)) * v * v * v)));
            const qty: i64 = 1 + @as(i64, @intCast(rng.below(4)));
            const price = prices[@intCast(pid)];
            total += price * @as(f64, @floatFromInt(qty));
            try items.insertRow(gpa, &.{ .{ .int = item_id }, .{ .int = @intCast(id) }, .{ .int = pid }, .{ .int = qty }, .{ .float = price } });
            item_id += 1;
        }
        try orders.insertRow(gpa, &.{ .{ .int = @intCast(id) }, .{ .int = cust }, .{ .int = day }, .{ .text = status }, .{ .float = @round(total * 100) / 100 } });
    }

    for (e.cat.tables.items) |t| try t.analyze(gpa);
}

/// Writes the whole database as SQL (used to load the same data into SQLite).
pub fn dumpSql(gpa: std.mem.Allocator, cat: *catalog.Catalog, out: *std.ArrayList(u8)) !void {
    for (cat.tables.items) |t| {
        try out.print(gpa, "CREATE TABLE {s} (", .{t.name});
        for (t.columns, 0..) |c, i| {
            if (i > 0) try out.appendSlice(gpa, ", ");
            try out.print(gpa, "{s} {s}", .{ c.name, c.ty.name() });
        }
        try out.appendSlice(gpa, ");\n");
        var i: usize = 0;
        while (i < t.rows.items.len) : (i += 500) {
            try out.print(gpa, "INSERT INTO {s} VALUES ", .{t.name});
            const end = @min(t.rows.items.len, i + 500);
            for (t.rows.items[i..end], 0..) |row, k| {
                if (k > 0) try out.append(gpa, ',');
                try out.append(gpa, '(');
                for (row, 0..) |v, j| {
                    if (j > 0) try out.append(gpa, ',');
                    switch (v) {
                        .null => try out.appendSlice(gpa, "NULL"),
                        .int => |x| try out.print(gpa, "{d}", .{x}),
                        .float => |x| try out.print(gpa, "{d}", .{x}),
                        .text => |s| {
                            try out.append(gpa, '\'');
                            for (s) |ch| {
                                if (ch == '\'') try out.append(gpa, '\'');
                                try out.append(gpa, ch);
                            }
                            try out.append(gpa, '\'');
                        },
                    }
                }
                try out.append(gpa, ')');
            }
            try out.appendSlice(gpa, ";\n");
        }
    }
}
