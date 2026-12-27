//! Two deterministic demo databases.
//!
//! northwind.db: customers, products, orders and order details. Distributions are
//! skewed and some columns correlated on purpose, and the customers table's
//! statistics are stale: ANALYZE last ran when the shop had a few hundred
//! customers, almost all in Germany.
//!
//! hospital.db: patients, doctors and admissions with ISO dates.

const std = @import("std");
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

pub const Database = enum {
    northwind,
    hospital,

    pub fn fromName(name: []const u8) ?Database {
        if (std.mem.eql(u8, name, "northwind") or std.mem.eql(u8, name, "northwind.db")) return .northwind;
        if (std.mem.eql(u8, name, "hospital") or std.mem.eql(u8, name, "hospital.db")) return .hospital;
        return null;
    }
};

const City = struct { name: []const u8, country: u8, weight: u32 };
const Country = struct { name: []const u8, currency: []const u8, region: []const u8 };

const countries = [_]Country{
    .{ .name = "Germany", .currency = "EUR", .region = "Europe" },
    .{ .name = "France", .currency = "EUR", .region = "Europe" },
    .{ .name = "United Kingdom", .currency = "GBP", .region = "Europe" },
    .{ .name = "USA", .currency = "USD", .region = "North America" },
    .{ .name = "Brazil", .currency = "BRL", .region = "South America" },
    .{ .name = "Kenya", .currency = "KES", .region = "Africa" },
    .{ .name = "Nigeria", .currency = "NGN", .region = "Africa" },
    .{ .name = "India", .currency = "INR", .region = "Asia" },
    .{ .name = "Japan", .currency = "JPY", .region = "Asia" },
};

const cities = [_]City{
    .{ .name = "Berlin", .country = 0, .weight = 8 },
    .{ .name = "Munich", .country = 0, .weight = 5 },
    .{ .name = "Hamburg", .country = 0, .weight = 3 },
    .{ .name = "Paris", .country = 1, .weight = 40 },
    .{ .name = "Lyon", .country = 1, .weight = 12 },
    .{ .name = "London", .country = 2, .weight = 55 },
    .{ .name = "Manchester", .country = 2, .weight = 15 },
    .{ .name = "New York", .country = 3, .weight = 60 },
    .{ .name = "Chicago", .country = 3, .weight = 25 },
    .{ .name = "Austin", .country = 3, .weight = 15 },
    .{ .name = "Sao Paulo", .country = 4, .weight = 45 },
    .{ .name = "Rio de Janeiro", .country = 4, .weight = 20 },
    .{ .name = "Nairobi", .country = 5, .weight = 85 },
    .{ .name = "Mombasa", .country = 5, .weight = 25 },
    .{ .name = "Kisumu", .country = 5, .weight = 12 },
    .{ .name = "Lagos", .country = 6, .weight = 60 },
    .{ .name = "Abuja", .country = 6, .weight = 20 },
    .{ .name = "Mumbai", .country = 7, .weight = 70 },
    .{ .name = "Bengaluru", .country = 7, .weight = 50 },
    .{ .name = "Tokyo", .country = 8, .weight = 45 },
    .{ .name = "Osaka", .country = 8, .weight = 20 },
};

const first_names = [_][]const u8{
    "Amina", "Brian", "Chloe",  "David", "Esther", "Faith",  "George", "Halima", "Ian",    "Joy",
    "Kevin", "Lena",  "Moses",  "Njeri", "Otto",   "Pendo",  "Quinn",  "Rehema", "Samuel", "Tumaini",
    "Umar",  "Vera",  "Wanjiru", "Xavier", "Yusuf", "Zawadi", "Kofi",  "Ngozi",  "Hiro",   "Nadia",
};
const last_names = [_][]const u8{
    "Otieno",  "Kamau",  "Mwangi",  "Schmidt", "Okafor", "Mensah", "Martin", "Hassan", "Silva",  "Tanaka",
    "Njoroge", "Wekesa", "Adeyemi", "Patel",   "Weber",  "Farouk", "Kiprop", "Smith",  "Juma",   "Rao",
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
const specialties = [_][]const u8{
    "Cardiology", "Neurology", "Oncology", "Pediatrics", "Orthopedics", "Dermatology", "Psychiatry",
    "Radiology",  "Surgery",   "Internal medicine", "Emergency medicine", "Obstetrics", "Urology",
};

pub const Scale = struct {
    customers: u32 = 40000,
    /// Customers that existed when customers was last analyzed.
    analyzed_customers: u32 = 400,
    products: u32 = 400,
    orders: u32 = 30000,
    patients: u32 = 4530,
    doctors: u32 = 27,
    admissions: u32 = 17000,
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

pub const northwind_schema =
    \\CREATE TABLE customers (customer_id INTEGER PRIMARY KEY, name TEXT, email TEXT, city TEXT, country TEXT, currency TEXT, region TEXT, signup_year INTEGER, tier TEXT);
    \\CREATE TABLE products (product_id INTEGER PRIMARY KEY, name TEXT, category TEXT, price REAL);
    \\CREATE TABLE orders (order_id INTEGER PRIMARY KEY, customer_id INTEGER, order_date TEXT, status TEXT, total REAL);
    \\CREATE TABLE order_details (order_id INTEGER, product_id INTEGER, quantity INTEGER, unit_price REAL);
    \\CREATE INDEX customers_email ON customers (email);
    \\CREATE INDEX orders_customer_id ON orders (customer_id);
    \\CREATE INDEX order_details_order_id ON order_details (order_id);
;

pub const hospital_schema =
    \\CREATE TABLE patients (patient_id INTEGER PRIMARY KEY, first_name TEXT, last_name TEXT, birth_year INTEGER);
    \\CREATE TABLE doctors (doctor_id INTEGER PRIMARY KEY, name TEXT, specialty TEXT);
    \\CREATE TABLE admissions (admission_id INTEGER PRIMARY KEY, patient_id INTEGER, admission_date TEXT, attending_doctor_id INTEGER, days INTEGER);
    \\CREATE INDEX admissions_admission_date ON admissions (admission_date);
    \\CREATE INDEX admissions_patient_id ON admissions (patient_id);
;

pub fn load(e: *Engine, db: Database, scale: Scale) !void {
    switch (db) {
        .northwind => try loadNorthwind(e, scale),
        .hospital => try loadHospital(e, scale),
    }
}

fn runSchema(e: *Engine, sql: []const u8) !void {
    const res = try e.execute(sql);
    if (std.mem.indexOf(u8, res, "\"error\"") != null) return error.SampleSchemaFailed;
}

const days_in_month = [_]u32{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };

fn isLeap(y: u32) bool {
    return (y % 4 == 0 and y % 100 != 0) or y % 400 == 0;
}

/// ISO date for `day` days after January 1 of `year0`.
fn isoDate(buf: []u8, year0: u32, day: u32) []const u8 {
    var y = year0;
    var d = day;
    while (true) {
        const len: u32 = if (isLeap(y)) 366 else 365;
        if (d < len) break;
        d -= len;
        y += 1;
    }
    var m: usize = 0;
    while (true) : (m += 1) {
        var ml = days_in_month[m];
        if (m == 1 and isLeap(y)) ml += 1;
        if (d < ml) break;
        d -= ml;
    }
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{ y, m + 1, d + 1 }) catch unreachable;
}

fn loadNorthwind(e: *Engine, scale: Scale) !void {
    try runSchema(e, northwind_schema);
    const gpa = e.gpa;
    var rng: Rng = .{ .s = 20261227 };
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(gpa);

    const customers = e.cat.get("customers").?;
    var city_w: [cities.len]u32 = undefined;
    for (cities, 0..) |c, i| city_w[i] = c.weight;
    for (1..scale.customers + 1) |id| {
        // The shop started in Germany: its first customers are nearly all German.
        const early = id <= scale.analyzed_customers;
        const city = if (early and rng.float() < 0.95) cities[rng.below(3)] else cities[pickWeighted(&rng, &city_w)];
        const country = countries[city.country];
        const fname = first_names[rng.below(first_names.len)];
        const lname = last_names[rng.below(last_names.len)];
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
        // ANALYZE last ran here, and nobody ran it again as the shop grew.
        if (id == scale.analyzed_customers) try customers.analyze(gpa);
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
    const details = e.cat.get("order_details").?;
    var date_buf: [16]u8 = undefined;
    for (1..scale.orders + 1) |id| {
        const cust: i64 = 1 + @as(i64, @intCast(rng.below(scale.customers)));
        const date = isoDate(&date_buf, 2024, @intCast(rng.below(731)));
        const s = rng.float();
        const status: []const u8 = if (s < 0.80) "delivered" else if (s < 0.90) "shipped" else if (s < 0.97) "pending" else "cancelled";
        const n_items = 1 + rng.below(7);
        var total: f64 = 0;
        for (0..n_items) |_| {
            // Popular products: a small set of ids gets most of the orders.
            const v = rng.float();
            const pid: i64 = 1 + @as(i64, @intFromFloat(@floor(@as(f64, @floatFromInt(scale.products)) * v * v * v)));
            const qty: i64 = 1 + @as(i64, @intCast(rng.below(4)));
            const price = prices[@intCast(pid)];
            total += price * @as(f64, @floatFromInt(qty));
            try details.insertRow(gpa, &.{ .{ .int = @intCast(id) }, .{ .int = pid }, .{ .int = qty }, .{ .float = price } });
        }
        try orders.insertRow(gpa, &.{ .{ .int = @intCast(id) }, .{ .int = cust }, .{ .text = date }, .{ .text = status }, .{ .float = @round(total * 100) / 100 } });
    }

    try products.analyze(gpa);
    try orders.analyze(gpa);
    try details.analyze(gpa);
}

fn loadHospital(e: *Engine, scale: Scale) !void {
    try runSchema(e, hospital_schema);
    const gpa = e.gpa;
    var rng: Rng = .{ .s = 19880712 };

    const patients = e.cat.get("patients").?;
    for (1..scale.patients + 1) |id| {
        try patients.insertRow(gpa, &.{
            .{ .int = @intCast(id) },
            .{ .text = first_names[rng.below(first_names.len)] },
            .{ .text = last_names[rng.below(last_names.len)] },
            .{ .int = 1930 + @as(i64, @intCast(rng.below(90))) },
        });
    }
    const doctors = e.cat.get("doctors").?;
    for (1..scale.doctors + 1) |id| {
        const name = try std.fmt.allocPrint(gpa, "Dr. {s} {s}", .{ first_names[rng.below(first_names.len)], last_names[rng.below(last_names.len)] });
        defer gpa.free(name);
        try doctors.insertRow(gpa, &.{ .{ .int = @intCast(id) }, .{ .text = name }, .{ .text = specialties[(id - 1) % specialties.len] } });
    }
    const admissions = e.cat.get("admissions").?;
    var date_buf: [16]u8 = undefined;
    // 2010-01-01 to 2022-12-31: 13 years, 4,748 days.
    for (1..scale.admissions + 1) |id| {
        const date = isoDate(&date_buf, 2010, @intCast(rng.below(4748)));
        const u = rng.float();
        // Some patients are admitted far more often than others.
        const pid: i64 = 1 + @as(i64, @intFromFloat(@floor(@as(f64, @floatFromInt(scale.patients)) * u * u)));
        try admissions.insertRow(gpa, &.{
            .{ .int = @intCast(id) },
            .{ .int = pid },
            .{ .text = date },
            .{ .int = 1 + @as(i64, @intCast(rng.below(scale.doctors))) },
            .{ .int = 1 + @as(i64, @intCast(rng.below(14))) },
        });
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
        for (t.indexes.items) |ix| try out.print(gpa, "CREATE INDEX {s} ON {s} ({s});\n", .{ ix.name, t.name, t.columns[ix.col].name });
    }
}

test "iso dates" {
    var b: [16]u8 = undefined;
    try std.testing.expectEqualStrings("2024-01-01", isoDate(&b, 2024, 0));
    try std.testing.expectEqualStrings("2024-02-29", isoDate(&b, 2024, 59));
    try std.testing.expectEqualStrings("2025-01-01", isoDate(&b, 2024, 366));
    try std.testing.expectEqualStrings("2022-12-31", isoDate(&b, 2010, 4747));
}
