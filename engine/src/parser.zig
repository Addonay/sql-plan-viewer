//! Tokenizer and recursive-descent parser for the supported SQL subset.
//! Everything is allocated in the caller's arena.

const std = @import("std");
const ast = @import("ast.zig");
const Value = @import("value.zig").Value;
const Expr = ast.Expr;

pub const Error = error{ ParseError, OutOfMemory };

const TokKind = enum { ident, quoted_ident, int, float, string, symbol, eof };

const Token = struct {
    kind: TokKind,
    text: []const u8,
    pos: usize,
};

fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

pub fn tokenize(arena: std.mem.Allocator, src: []const u8, err: *[]const u8) Error![]Token {
    var toks: std.ArrayList(Token) = .empty;
    var i: usize = 0;
    while (i < src.len) {
        const c = src[i];
        if (std.ascii.isWhitespace(c)) {
            i += 1;
            continue;
        }
        if (c == '-' and i + 1 < src.len and src[i + 1] == '-') {
            while (i < src.len and src[i] != '\n') i += 1;
            continue;
        }
        const start = i;
        if (isIdentStart(c)) {
            while (i < src.len and isIdentChar(src[i])) i += 1;
            try toks.append(arena, .{ .kind = .ident, .text = src[start..i], .pos = start });
        } else if (std.ascii.isDigit(c) or (c == '.' and i + 1 < src.len and std.ascii.isDigit(src[i + 1]))) {
            var is_float = false;
            while (i < src.len and std.ascii.isDigit(src[i])) i += 1;
            if (i < src.len and src[i] == '.') {
                is_float = true;
                i += 1;
                while (i < src.len and std.ascii.isDigit(src[i])) i += 1;
            }
            if (i < src.len and (src[i] == 'e' or src[i] == 'E')) {
                is_float = true;
                i += 1;
                if (i < src.len and (src[i] == '+' or src[i] == '-')) i += 1;
                while (i < src.len and std.ascii.isDigit(src[i])) i += 1;
            }
            try toks.append(arena, .{ .kind = if (is_float) .float else .int, .text = src[start..i], .pos = start });
        } else if (c == '\'') {
            var buf: std.ArrayList(u8) = .empty;
            i += 1;
            while (true) {
                if (i >= src.len) {
                    err.* = try std.fmt.allocPrint(arena, "unterminated string starting at position {d}", .{start});
                    return error.ParseError;
                }
                if (src[i] == '\'') {
                    if (i + 1 < src.len and src[i + 1] == '\'') {
                        try buf.append(arena, '\'');
                        i += 2;
                        continue;
                    }
                    i += 1;
                    break;
                }
                try buf.append(arena, src[i]);
                i += 1;
            }
            try toks.append(arena, .{ .kind = .string, .text = buf.items, .pos = start });
        } else if (c == '"') {
            i += 1;
            const s = i;
            while (i < src.len and src[i] != '"') i += 1;
            if (i >= src.len) {
                err.* = try std.fmt.allocPrint(arena, "unterminated quoted identifier at position {d}", .{start});
                return error.ParseError;
            }
            try toks.append(arena, .{ .kind = .quoted_ident, .text = src[s..i], .pos = start });
            i += 1;
        } else {
            const two = if (i + 1 < src.len) src[i .. i + 2] else "";
            const twos = [_][]const u8{ "<=", ">=", "<>", "!=", "||", "==" };
            var matched = false;
            for (twos) |t| {
                if (std.mem.eql(u8, two, t)) {
                    try toks.append(arena, .{ .kind = .symbol, .text = two, .pos = start });
                    i += 2;
                    matched = true;
                    break;
                }
            }
            if (matched) continue;
            if (std.mem.indexOfScalar(u8, "(),.;*+-/%=<>", c) != null) {
                try toks.append(arena, .{ .kind = .symbol, .text = src[i .. i + 1], .pos = start });
                i += 1;
            } else {
                err.* = try std.fmt.allocPrint(arena, "unexpected character '{c}' at position {d}", .{ c, start });
                return error.ParseError;
            }
        }
    }
    try toks.append(arena, .{ .kind = .eof, .text = "", .pos = src.len });
    return toks.items;
}

const reserved = [_][]const u8{
    "SELECT",  "FROM",  "WHERE", "GROUP",   "BY",     "HAVING", "ORDER", "LIMIT",  "OFFSET",
    "JOIN",    "INNER", "LEFT",  "RIGHT",   "FULL",   "OUTER",  "CROSS", "ON",     "AND",
    "OR",      "NOT",   "AS",    "ASC",     "DESC",   "IS",     "NULL",  "IN",     "BETWEEN",
    "LIKE",    "UNION", "VALUES", "INSERT", "INTO",   "CREATE", "TABLE", "INDEX",  "DISTINCT",
    "EXPLAIN", "SET",     "USING", "EXISTS",
};

fn isReserved(word: []const u8) bool {
    for (reserved) |r| if (std.ascii.eqlIgnoreCase(r, word)) return true;
    return false;
}

pub const Parser = struct {
    arena: std.mem.Allocator,
    src: []const u8,
    toks: []Token,
    pos: usize = 0,
    err: []const u8 = "",

    pub fn init(arena: std.mem.Allocator, src: []const u8) Error!Parser {
        var p: Parser = .{ .arena = arena, .src = src, .toks = &.{} };
        p.toks = try tokenize(arena, src, &p.err);
        return p;
    }

    fn peek(p: *Parser) Token {
        return p.toks[p.pos];
    }

    fn peekAt(p: *Parser, n: usize) Token {
        return p.toks[@min(p.pos + n, p.toks.len - 1)];
    }

    fn advance(p: *Parser) Token {
        const t = p.toks[p.pos];
        if (p.pos < p.toks.len - 1) p.pos += 1;
        return t;
    }

    fn fail(p: *Parser, comptime fmt: []const u8, args: anytype) Error {
        const t = p.peek();
        const near = if (t.kind == .eof) "end of input" else t.text;
        const msg = try std.fmt.allocPrint(p.arena, fmt, args);
        p.err = try std.fmt.allocPrint(p.arena, "{s} (near '{s}', position {d})", .{ msg, near, t.pos });
        return error.ParseError;
    }

    fn isKw(p: *Parser, kw: []const u8) bool {
        const t = p.peek();
        return t.kind == .ident and std.ascii.eqlIgnoreCase(t.text, kw);
    }

    fn isKwAt(p: *Parser, n: usize, kw: []const u8) bool {
        const t = p.peekAt(n);
        return t.kind == .ident and std.ascii.eqlIgnoreCase(t.text, kw);
    }

    fn acceptKw(p: *Parser, kw: []const u8) bool {
        if (p.isKw(kw)) {
            _ = p.advance();
            return true;
        }
        return false;
    }

    fn expectKw(p: *Parser, kw: []const u8) Error!void {
        if (!p.acceptKw(kw)) return p.fail("expected {s}", .{kw});
    }

    fn isSym(p: *Parser, s: []const u8) bool {
        const t = p.peek();
        return t.kind == .symbol and std.mem.eql(u8, t.text, s);
    }

    fn acceptSym(p: *Parser, s: []const u8) bool {
        if (p.isSym(s)) {
            _ = p.advance();
            return true;
        }
        return false;
    }

    fn expectSym(p: *Parser, s: []const u8) Error!void {
        if (!p.acceptSym(s)) return p.fail("expected '{s}'", .{s});
    }

    fn identifier(p: *Parser) Error![]const u8 {
        const t = p.peek();
        if (t.kind == .quoted_ident or (t.kind == .ident and !isReserved(t.text))) {
            _ = p.advance();
            return t.text;
        }
        return p.fail("expected a name", .{});
    }

    pub fn atEnd(p: *Parser) bool {
        while (p.acceptSym(";")) {}
        return p.peek().kind == .eof;
    }

    /// Parses one statement and the `;` after it, if any.
    pub fn statement(p: *Parser) Error!ast.Stmt {
        const s = try p.statementInner();
        if (!p.acceptSym(";") and p.peek().kind != .eof) return p.fail("expected end of statement", .{});
        return s;
    }

    fn statementInner(p: *Parser) Error!ast.Stmt {
        if (p.acceptKw("SELECT")) return .{ .select = try p.select() };
        if (p.acceptKw("EXPLAIN")) {
            const analyze = p.acceptKw("ANALYZE");
            try p.expectKw("SELECT");
            return .{ .explain = .{ .analyze = analyze, .select = try p.select() } };
        }
        if (p.acceptKw("CREATE")) {
            if (p.acceptKw("TABLE")) return p.createTable();
            if (p.acceptKw("INDEX")) {
                const name = try p.identifier();
                try p.expectKw("ON");
                const table = try p.identifier();
                try p.expectSym("(");
                const col = try p.identifier();
                if (p.isSym(",")) return p.fail("only single-column indexes are supported", .{});
                try p.expectSym(")");
                return .{ .create_index = .{ .name = name, .table = table, .column = col } };
            }
            if (p.acceptKw("STATISTICS")) {
                _ = p.acceptKw("ON");
                const table = try p.identifier();
                try p.expectSym("(");
                var cols: std.ArrayList([]const u8) = .empty;
                while (true) {
                    try cols.append(p.arena, try p.identifier());
                    if (!p.acceptSym(",")) break;
                }
                try p.expectSym(")");
                if (cols.items.len < 2) return p.fail("extended statistics need at least two columns", .{});
                return .{ .create_statistics = .{ .table = table, .columns = cols.items } };
            }
            return p.fail("expected TABLE, INDEX or STATISTICS after CREATE", .{});
        }
        if (p.acceptKw("DROP")) {
            if (p.acceptKw("TABLE")) return .{ .drop_table = .{ .name = try p.identifier() } };
            if (p.acceptKw("STATISTICS")) {
                _ = p.acceptKw("ON");
                return .{ .drop_statistics = .{ .table = try p.identifier() } };
            }
            return p.fail("expected TABLE or STATISTICS after DROP", .{});
        }
        if (p.acceptKw("INSERT")) return p.insert();
        if (p.acceptKw("ANALYZE")) {
            if (p.peek().kind == .ident or p.peek().kind == .quoted_ident) return .{ .analyze = .{ .table = try p.identifier() } };
            return .{ .analyze = .{ .table = null } };
        }
        if (p.acceptKw("SET")) {
            const name = try p.identifier();
            if (!p.acceptSym("=")) _ = p.acceptKw("TO");
            const t = p.advance();
            if (t.kind == .eof) return p.fail("expected a value", .{});
            return .{ .set = .{ .name = name, .value = t.text } };
        }
        return p.fail("expected SELECT, EXPLAIN, CREATE, INSERT, ANALYZE, SET or DROP", .{});
    }

    fn createTable(p: *Parser) Error!ast.Stmt {
        const name = try p.identifier();
        try p.expectSym("(");
        var cols: std.ArrayList(ast.ColumnDef) = .empty;
        while (true) {
            const cname = try p.identifier();
            const tname = try p.identifier();
            var ty: ast.ColType = undefined;
            if (std.ascii.eqlIgnoreCase(tname, "INT") or std.ascii.eqlIgnoreCase(tname, "INTEGER") or std.ascii.eqlIgnoreCase(tname, "BIGINT")) {
                ty = .int;
            } else if (std.ascii.eqlIgnoreCase(tname, "REAL") or std.ascii.eqlIgnoreCase(tname, "FLOAT") or std.ascii.eqlIgnoreCase(tname, "DOUBLE") or std.ascii.eqlIgnoreCase(tname, "NUMERIC")) {
                ty = .real;
            } else if (std.ascii.eqlIgnoreCase(tname, "TEXT") or std.ascii.eqlIgnoreCase(tname, "VARCHAR")) {
                ty = .text;
                if (p.acceptSym("(")) {
                    _ = p.advance();
                    try p.expectSym(")");
                }
            } else return p.fail("unknown column type '{s}'", .{tname});
            var pk = false;
            if (p.acceptKw("PRIMARY")) {
                try p.expectKw("KEY");
                pk = true;
            }
            if (p.acceptKw("NOT")) try p.expectKw("NULL");
            try cols.append(p.arena, .{ .name = cname, .ty = ty, .primary_key = pk });
            if (!p.acceptSym(",")) break;
        }
        try p.expectSym(")");
        return .{ .create_table = .{ .name = name, .columns = cols.items } };
    }

    fn insert(p: *Parser) Error!ast.Stmt {
        try p.expectKw("INTO");
        const table = try p.identifier();
        var columns: ?[][]const u8 = null;
        if (p.acceptSym("(")) {
            var cols: std.ArrayList([]const u8) = .empty;
            while (true) {
                try cols.append(p.arena, try p.identifier());
                if (!p.acceptSym(",")) break;
            }
            try p.expectSym(")");
            columns = cols.items;
        }
        try p.expectKw("VALUES");
        var rows: std.ArrayList([]*Expr) = .empty;
        while (true) {
            try p.expectSym("(");
            var vals: std.ArrayList(*Expr) = .empty;
            while (true) {
                try vals.append(p.arena, try p.expr());
                if (!p.acceptSym(",")) break;
            }
            try p.expectSym(")");
            try rows.append(p.arena, vals.items);
            if (!p.acceptSym(",")) break;
        }
        return .{ .insert = .{ .table = table, .columns = columns, .rows = rows.items } };
    }

    fn select(p: *Parser) Error!*ast.Select {
        const s = try p.arena.create(ast.Select);
        s.* = .{ .items = &.{}, .from = &.{}, .on_conds = &.{}, .where = null, .group_by = &.{}, .having = null, .order_by = &.{}, .limit = null, .offset = null };
        s.distinct = p.acceptKw("DISTINCT");
        _ = p.acceptKw("ALL");

        var items: std.ArrayList(ast.SelectItem) = .empty;
        while (true) {
            if (p.acceptSym("*")) {
                try items.append(p.arena, .{ .star = null });
            } else if ((p.peek().kind == .ident or p.peek().kind == .quoted_ident) and p.peekAt(1).kind == .symbol and
                std.mem.eql(u8, p.peekAt(1).text, ".") and p.peekAt(2).kind == .symbol and std.mem.eql(u8, p.peekAt(2).text, "*"))
            {
                const t = p.advance().text;
                _ = p.advance();
                _ = p.advance();
                try items.append(p.arena, .{ .star = t });
            } else {
                const e = try p.expr();
                var alias: ?[]const u8 = null;
                if (p.acceptKw("AS")) {
                    alias = try p.identifier();
                } else if (p.peek().kind == .quoted_ident or (p.peek().kind == .ident and !isReserved(p.peek().text))) {
                    alias = try p.identifier();
                }
                try items.append(p.arena, .{ .expr = .{ .e = e, .alias = alias } });
            }
            if (!p.acceptSym(",")) break;
        }
        s.items = items.items;

        if (!p.acceptKw("FROM")) return p.fail("expected FROM (queries without a table are not supported)", .{});
        var from: std.ArrayList(ast.FromItem) = .empty;
        var ons: std.ArrayList(*Expr) = .empty;
        try from.append(p.arena, try p.fromItem());
        while (true) {
            if (p.acceptSym(",")) {
                try from.append(p.arena, try p.fromItem());
                continue;
            }
            if (p.isKw("LEFT") or p.isKw("RIGHT") or p.isKw("FULL") or p.isKw("OUTER"))
                return p.fail("only inner joins are supported", .{});
            const cross = p.acceptKw("CROSS");
            const inner = p.acceptKw("INNER");
            if (p.acceptKw("JOIN")) {
                var item = try p.fromItem();
                if (!cross and p.acceptKw("ON")) {
                    try ons.append(p.arena, try p.expr());
                } else if (!cross and p.acceptKw("USING")) {
                    try p.expectSym("(");
                    var cols: std.ArrayList([]const u8) = .empty;
                    while (true) {
                        try cols.append(p.arena, try p.identifier());
                        if (!p.acceptSym(",")) break;
                    }
                    try p.expectSym(")");
                    item.using = cols.items;
                } else if (!cross) {
                    return p.fail("expected ON or USING after JOIN", .{});
                }
                try from.append(p.arena, item);
                continue;
            }
            if (cross or inner) return p.fail("expected JOIN", .{});
            break;
        }
        if (from.items.len > 12) return p.fail("at most 12 tables per query are supported", .{});
        s.from = from.items;
        s.on_conds = ons.items;

        if (p.acceptKw("WHERE")) s.where = try p.expr();
        if (p.acceptKw("GROUP")) {
            try p.expectKw("BY");
            var g: std.ArrayList(*Expr) = .empty;
            while (true) {
                try g.append(p.arena, try p.expr());
                if (!p.acceptSym(",")) break;
            }
            s.group_by = g.items;
        }
        if (p.acceptKw("HAVING")) s.having = try p.expr();
        if (p.acceptKw("ORDER")) {
            try p.expectKw("BY");
            var o: std.ArrayList(ast.OrderItem) = .empty;
            while (true) {
                const e = try p.expr();
                var desc = false;
                if (p.acceptKw("DESC")) desc = true else _ = p.acceptKw("ASC");
                try o.append(p.arena, .{ .e = e, .desc = desc });
                if (!p.acceptSym(",")) break;
            }
            s.order_by = o.items;
        }
        if (p.acceptKw("LIMIT")) {
            s.limit = try p.intLiteral();
            if (p.acceptKw("OFFSET")) s.offset = try p.intLiteral();
        }
        if (p.isKw("UNION")) return p.fail("UNION is not supported", .{});
        return s;
    }

    fn intLiteral(p: *Parser) Error!i64 {
        const t = p.peek();
        if (t.kind != .int) return p.fail("expected a whole number", .{});
        _ = p.advance();
        return std.fmt.parseInt(i64, t.text, 10) catch p.fail("number out of range", .{});
    }

    fn fromItem(p: *Parser) Error!ast.FromItem {
        if (p.isSym("(")) return p.fail("subqueries are not supported", .{});
        const table = try p.identifier();
        var alias = table;
        if (p.acceptKw("AS")) {
            alias = try p.identifier();
        } else if (p.peek().kind == .quoted_ident or (p.peek().kind == .ident and !isReserved(p.peek().text))) {
            alias = try p.identifier();
        }
        return .{ .table = table, .alias = alias };
    }

    fn newExpr(p: *Parser, e: Expr) Error!*Expr {
        const ptr = try p.arena.create(Expr);
        ptr.* = e;
        return ptr;
    }

    pub fn expr(p: *Parser) Error!*Expr {
        return p.orExpr();
    }

    fn orExpr(p: *Parser) Error!*Expr {
        var l = try p.andExpr();
        while (p.acceptKw("OR")) {
            const r = try p.andExpr();
            l = try p.newExpr(.{ .binary = .{ .op = .@"or", .l = l, .r = r } });
        }
        return l;
    }

    fn andExpr(p: *Parser) Error!*Expr {
        var l = try p.notExpr();
        while (p.acceptKw("AND")) {
            const r = try p.notExpr();
            l = try p.newExpr(.{ .binary = .{ .op = .@"and", .l = l, .r = r } });
        }
        return l;
    }

    fn notExpr(p: *Parser) Error!*Expr {
        if (p.acceptKw("NOT")) {
            const e = try p.notExpr();
            return p.newExpr(.{ .unary = .{ .op = .not, .e = e } });
        }
        return p.comparison();
    }

    fn comparison(p: *Parser) Error!*Expr {
        const l = try p.additive();
        const t = p.peek();
        if (t.kind == .symbol) {
            const op: ?ast.BinOp = if (std.mem.eql(u8, t.text, "=") or std.mem.eql(u8, t.text, "=="))
                .eq
            else if (std.mem.eql(u8, t.text, "<>") or std.mem.eql(u8, t.text, "!="))
                .ne
            else if (std.mem.eql(u8, t.text, "<"))
                .lt
            else if (std.mem.eql(u8, t.text, "<="))
                .le
            else if (std.mem.eql(u8, t.text, ">"))
                .gt
            else if (std.mem.eql(u8, t.text, ">="))
                .ge
            else
                null;
            if (op) |o| {
                _ = p.advance();
                const r = try p.additive();
                return p.newExpr(.{ .binary = .{ .op = o, .l = l, .r = r } });
            }
        }
        if (p.acceptKw("IS")) {
            const neg = p.acceptKw("NOT");
            try p.expectKw("NULL");
            return p.newExpr(.{ .is_null = .{ .e = l, .negated = neg } });
        }
        var negated = false;
        if (p.isKw("NOT") and (p.isKwAt(1, "BETWEEN") or p.isKwAt(1, "IN") or p.isKwAt(1, "LIKE"))) {
            _ = p.advance();
            negated = true;
        }
        if (p.acceptKw("BETWEEN")) {
            const lo = try p.additive();
            try p.expectKw("AND");
            const hi = try p.additive();
            return p.newExpr(.{ .between = .{ .e = l, .lo = lo, .hi = hi, .negated = negated } });
        }
        if (p.acceptKw("IN")) {
            try p.expectSym("(");
            if (p.isKw("SELECT")) return p.fail("subqueries are not supported", .{});
            var items: std.ArrayList(*Expr) = .empty;
            while (true) {
                try items.append(p.arena, try p.additive());
                if (!p.acceptSym(",")) break;
            }
            try p.expectSym(")");
            return p.newExpr(.{ .in_list = .{ .e = l, .items = items.items, .negated = negated } });
        }
        if (p.acceptKw("LIKE")) {
            const pat = try p.additive();
            return p.newExpr(.{ .like = .{ .e = l, .pattern = pat, .negated = negated } });
        }
        if (negated) return p.fail("expected BETWEEN, IN or LIKE after NOT", .{});
        return l;
    }

    fn additive(p: *Parser) Error!*Expr {
        var l = try p.multiplicative();
        while (true) {
            const op: ast.BinOp = if (p.isSym("+")) .add else if (p.isSym("-")) .sub else if (p.isSym("||")) .concat else break;
            _ = p.advance();
            const r = try p.multiplicative();
            l = try p.newExpr(.{ .binary = .{ .op = op, .l = l, .r = r } });
        }
        return l;
    }

    fn multiplicative(p: *Parser) Error!*Expr {
        var l = try p.unaryExpr();
        while (true) {
            const op: ast.BinOp = if (p.isSym("*")) .mul else if (p.isSym("/")) .div else if (p.isSym("%")) .mod else break;
            _ = p.advance();
            const r = try p.unaryExpr();
            l = try p.newExpr(.{ .binary = .{ .op = op, .l = l, .r = r } });
        }
        return l;
    }

    fn unaryExpr(p: *Parser) Error!*Expr {
        if (p.acceptSym("-")) {
            const e = try p.unaryExpr();
            switch (e.*) {
                .literal => |v| switch (v) {
                    .int => |i| return p.newExpr(.{ .literal = .{ .int = -%i } }),
                    .float => |f| return p.newExpr(.{ .literal = .{ .float = -f } }),
                    else => {},
                },
                else => {},
            }
            return p.newExpr(.{ .unary = .{ .op = .neg, .e = e } });
        }
        if (p.acceptSym("+")) return p.unaryExpr();
        return p.primary();
    }

    fn primary(p: *Parser) Error!*Expr {
        const t = p.peek();
        switch (t.kind) {
            .int => {
                _ = p.advance();
                const v = std.fmt.parseInt(i64, t.text, 10) catch {
                    const f = std.fmt.parseFloat(f64, t.text) catch return p.fail("bad number", .{});
                    return p.newExpr(.{ .literal = .{ .float = f } });
                };
                return p.newExpr(.{ .literal = .{ .int = v } });
            },
            .float => {
                _ = p.advance();
                const f = std.fmt.parseFloat(f64, t.text) catch return p.fail("bad number", .{});
                return p.newExpr(.{ .literal = .{ .float = f } });
            },
            .string => {
                _ = p.advance();
                return p.newExpr(.{ .literal = .{ .text = t.text } });
            },
            .symbol => {
                if (p.acceptSym("(")) {
                    if (p.isKw("SELECT")) return p.fail("only EXISTS (SELECT ...) subqueries are supported", .{});
                    const e = try p.expr();
                    try p.expectSym(")");
                    return e;
                }
                return p.fail("expected an expression", .{});
            },
            .ident, .quoted_ident => {
                if (t.kind == .ident and std.ascii.eqlIgnoreCase(t.text, "NULL")) {
                    _ = p.advance();
                    return p.newExpr(.{ .literal = .null });
                }
                if (t.kind == .ident and (std.ascii.eqlIgnoreCase(t.text, "TRUE") or std.ascii.eqlIgnoreCase(t.text, "FALSE"))) {
                    _ = p.advance();
                    return p.newExpr(.{ .literal = .{ .int = if (std.ascii.eqlIgnoreCase(t.text, "TRUE")) 1 else 0 } });
                }
                if (t.kind == .ident and std.ascii.eqlIgnoreCase(t.text, "CASE")) return p.fail("CASE is not supported", .{});
                if (t.kind == .ident and std.ascii.eqlIgnoreCase(t.text, "EXISTS")) {
                    _ = p.advance();
                    try p.expectSym("(");
                    try p.expectKw("SELECT");
                    const sub = try p.select();
                    try p.expectSym(")");
                    return p.newExpr(.{ .exists = sub });
                }
                // Function call.
                if (t.kind == .ident and p.peekAt(1).kind == .symbol and std.mem.eql(u8, p.peekAt(1).text, "(")) {
                    _ = p.advance();
                    _ = p.advance();
                    const name = try std.ascii.allocUpperString(p.arena, t.text);
                    if (p.acceptKw("DISTINCT")) return p.fail("DISTINCT inside aggregates is not supported", .{});
                    if (p.acceptSym("*")) {
                        try p.expectSym(")");
                        if (!std.mem.eql(u8, name, "COUNT")) return p.fail("only COUNT accepts *", .{});
                        return p.newExpr(.{ .func = .{ .name = name, .args = &.{}, .star = true } });
                    }
                    var args: std.ArrayList(*Expr) = .empty;
                    if (!p.isSym(")")) {
                        while (true) {
                            try args.append(p.arena, try p.expr());
                            if (!p.acceptSym(",")) break;
                        }
                    }
                    try p.expectSym(")");
                    return p.newExpr(.{ .func = .{ .name = name, .args = args.items, .star = false } });
                }
                const first = try p.identifier();
                if (p.acceptSym(".")) {
                    const col = try p.identifier();
                    return p.newExpr(.{ .column = .{ .table = first, .name = col } });
                }
                return p.newExpr(.{ .column = .{ .table = null, .name = first } });
            },
            .eof => return p.fail("unexpected end of query", .{}),
        }
    }
};

/// Parses a whole script into statements.
pub fn parseScript(arena: std.mem.Allocator, src: []const u8, err: *[]const u8) Error![]ast.Stmt {
    var p = Parser.init(arena, src) catch |e| {
        if (e == error.ParseError) {
            var tmp: []const u8 = "";
            _ = tokenize(arena, src, &tmp) catch {};
            err.* = tmp;
        }
        return e;
    };
    var out: std.ArrayList(ast.Stmt) = .empty;
    while (!p.atEnd()) {
        const s = p.statement() catch |e| {
            err.* = p.err;
            return e;
        };
        try out.append(arena, s);
    }
    return out.items;
}

test "parse select with joins" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var err: []const u8 = "";
    const stmts = try parseScript(arena.allocator(),
        \\SELECT c.name, COUNT(*) AS n FROM customers c JOIN orders o ON o.customer_id = c.id
        \\WHERE c.city = 'Nairobi' AND o.total BETWEEN 10 AND 20.5
        \\GROUP BY c.name HAVING COUNT(*) > 2 ORDER BY n DESC LIMIT 10;
    , &err);
    try std.testing.expectEqual(@as(usize, 1), stmts.len);
    const s = stmts[0].select;
    try std.testing.expectEqual(@as(usize, 2), s.from.len);
    try std.testing.expectEqualStrings("o", s.from[1].alias);
    try std.testing.expectEqual(@as(usize, 1), s.on_conds.len);
    try std.testing.expect(s.where != null);
    try std.testing.expectEqual(@as(usize, 1), s.group_by.len);
    try std.testing.expect(s.order_by[0].desc);
    try std.testing.expectEqual(@as(i64, 10), s.limit.?);
}

test "parse ddl and dml" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var err: []const u8 = "";
    const stmts = try parseScript(arena.allocator(),
        \\CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT, score REAL);
        \\INSERT INTO t VALUES (1, 'it''s', 2.5), (2, NULL, -3);
        \\CREATE INDEX t_name ON t (name);
        \\ANALYZE t; SET join_reorder = off; EXPLAIN SELECT * FROM t;
    , &err);
    try std.testing.expectEqual(@as(usize, 6), stmts.len);
    try std.testing.expectEqualStrings("it's", stmts[1].insert.rows[0][1].literal.text);
    try std.testing.expectEqual(@as(i64, -3), stmts[1].insert.rows[1][2].literal.int);
    try std.testing.expectEqualStrings("off", stmts[4].set.value);
}

test "parse errors carry position" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var err: []const u8 = "";
    try std.testing.expectError(error.ParseError, parseScript(arena.allocator(), "SELECT FROM t", &err));
    try std.testing.expect(std.mem.indexOf(u8, err, "position") != null);
    const u = try parseScript(arena.allocator(), "SELECT * FROM a JOIN b USING (x, y) WHERE EXISTS (SELECT 1 FROM c WHERE c.x = a.x)", &err);
    try std.testing.expectEqual(@as(usize, 2), u[0].select.from[1].using.len);
    try std.testing.expect(u[0].select.where.?.* == .exists);
    try std.testing.expectError(error.ParseError, parseScript(arena.allocator(), "SELECT * FROM a LEFT JOIN b ON a.x = b.x", &err));
    try std.testing.expect(std.mem.indexOf(u8, err, "inner joins") != null);
}
