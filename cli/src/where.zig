//! `--where` conditions: typed assertions on fields of a record's JSON payload.
//!
//! See docs/proposals/payload-where.md for the full language. In short:
//!
//!   condition := [ "!" ] path op value
//!   path      := "." | [ "." ] step { step }
//!   step      := key | "." key | "[" index "]" | "[" json-string "]"
//!              | "[*]" | "[all]" | ".#"
//!   op        := = == != > >= < <= ~ !~ is has nothas
//!
//! Paths are resolved against `payload_json`, falling back to parsing the
//! `payload` text as JSON (JSON scalars). A missing field makes a condition
//! false; a leading `!` negates the whole condition (so it is true when the
//! field is missing). The same path syntax is used by `--fields`/`--format`
//! through `project`.

const std = @import("std");
const regex = @import("regex.zig");

pub const Value = std.json.Value;
pub const Object = std.json.ObjectMap;

pub const Step = union(enum) {
    /// `.key` or `["key"]`
    key: []const u8,
    /// `[n]`, negative counts from the end
    index: i64,
    /// `[*]`: any element
    any,
    /// `[all]`: every element (true on an empty array)
    all,
    /// `.#`: number of array elements or object keys (last step only)
    count,
};

pub const Path = struct {
    steps: []const Step,
};

pub const Op = enum { eq, ne, gt, ge, lt, le, match, not_match, is, has, nothas };

pub const JsonType = enum {
    string,
    number,
    bool,
    null,
    array,
    object,

    fn of(v: Value) JsonType {
        return switch (v) {
            .string => .string,
            .integer, .float, .number_string => .number,
            .bool => .bool,
            .null => .null,
            .array => .array,
            .object => .object,
        };
    }
};

/// Right-hand side of a `has`/`nothas`: an object key, which may also be read
/// as an array index when it is an integer.
pub const HasKey = struct {
    key: []const u8,
    index: ?i64,
};

pub const Condition = struct {
    /// The expression as typed, for messages.
    raw: []const u8,
    negate: bool = false,
    path: Path,
    op: Op,
    /// Comparison operand for `= != > >= < <=`.
    value: Value = .null,
    /// Compiled pattern for `~ !~`.
    re: ?regex.Regex = null,
    /// Type for `is`.
    json_type: JsonType = .null,
    /// Key/index for `has`/`nothas`.
    has_key: HasKey = .{ .key = "", .index = null },
};

pub const ParseResult = union(enum) {
    ok: Condition,
    err: []const u8,
};

const Error = error{ Invalid, OutOfMemory };

const Parser = struct {
    arena: std.mem.Allocator,
    s: []const u8,
    pos: usize = 0,
    msg: []const u8 = "",

    fn fail(p: *Parser, comptime fmt: []const u8, args: anytype) Error {
        p.msg = try std.fmt.allocPrint(p.arena, fmt, args);
        return error.Invalid;
    }

    fn peek(p: *Parser) ?u8 {
        return if (p.pos < p.s.len) p.s[p.pos] else null;
    }

    fn skipSpace(p: *Parser) usize {
        const start = p.pos;
        while (p.pos < p.s.len and std.ascii.isWhitespace(p.s[p.pos])) p.pos += 1;
        return p.pos - start;
    }

    fn parseKey(p: *Parser) []const u8 {
        const start = p.pos;
        while (p.pos < p.s.len and isKeyChar(p.s[p.pos])) p.pos += 1;
        return p.s[start..p.pos];
    }

    /// Scan a JSON string literal starting at `pos` (which must be `"`) and
    /// return its decoded value.
    fn parseJsonString(p: *Parser) Error![]const u8 {
        const start = p.pos;
        var i = p.pos + 1;
        while (i < p.s.len) : (i += 1) {
            switch (p.s[i]) {
                '\\' => i += 1,
                '"' => break,
                else => {},
            }
        } else return p.fail("unterminated quoted key", .{});
        const lit = p.s[start .. i + 1];
        p.pos = i + 1;
        return std.json.parseFromSliceLeaky([]const u8, p.arena, lit, .{}) catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => p.fail("invalid quoted key {s}", .{lit}),
        };
    }

    fn parseBracket(p: *Parser) Error!Step {
        p.pos += 1; // '['
        _ = p.skipSpace();
        const c = p.peek() orelse return p.fail("unterminated '['", .{});
        var step: Step = undefined;
        if (c == '*') {
            p.pos += 1;
            step = .any;
        } else if (c == '"') {
            step = .{ .key = try p.parseJsonString() };
        } else if (std.mem.startsWith(u8, p.s[p.pos..], "all")) {
            p.pos += 3;
            step = .all;
        } else {
            const start = p.pos;
            if (c == '-' or c == '+') p.pos += 1;
            while (p.pos < p.s.len and std.ascii.isDigit(p.s[p.pos])) p.pos += 1;
            const num = p.s[start..p.pos];
            const n = std.fmt.parseInt(i64, num, 10) catch {
                const end = std.mem.indexOfScalarPos(u8, p.s, start, ']') orelse p.s.len;
                return p.fail("invalid index '[{s}]' (expected an integer, *, all, or a quoted key)", .{p.s[start..end]});
            };
            step = .{ .index = n };
        }
        _ = p.skipSpace();
        if (p.peek() != ']') return p.fail("expected ']' at position {d}", .{p.pos + 1});
        p.pos += 1;
        return step;
    }

    /// Parse a path starting at `pos`. Stops at whitespace, an operator
    /// character, or the end of input.
    fn parsePath(p: *Parser) Error!Path {
        var steps: std.ArrayList(Step) = .empty;
        const c0 = p.peek() orelse return p.fail("missing path", .{});
        if (c0 == '.') {
            p.pos += 1; // leading dot (optional), or the root on its own
            if (p.peek()) |c| {
                if (c == '#') {
                    p.pos += 1;
                    try steps.append(p.arena, .count);
                } else if (isKeyChar(c)) {
                    try steps.append(p.arena, .{ .key = p.parseKey() });
                }
            }
        } else if (isKeyChar(c0)) {
            try steps.append(p.arena, .{ .key = p.parseKey() });
        } else if (c0 != '[') {
            return p.fail("expected a path at position {d}, found '{c}'", .{ p.pos + 1, c0 });
        }

        while (p.peek()) |c| {
            if (steps.items.len > 0 and steps.items[steps.items.len - 1] == .count) {
                if (c == '.' or c == '[') return p.fail("'.#' must be the last step of a path", .{});
                break;
            }
            if (c == '.') {
                p.pos += 1;
                const n = p.peek() orelse return p.fail("missing key after '.'", .{});
                if (n == '#') {
                    p.pos += 1;
                    try steps.append(p.arena, .count);
                } else if (isKeyChar(n)) {
                    try steps.append(p.arena, .{ .key = p.parseKey() });
                } else {
                    return p.fail("missing key after '.' at position {d}", .{p.pos});
                }
            } else if (c == '[') {
                try steps.append(p.arena, try p.parseBracket());
            } else break;
        }
        return .{ .steps = try steps.toOwnedSlice(p.arena) };
    }

    fn parseOp(p: *Parser, had_space: bool) ?Op {
        const rest = p.s[p.pos..];
        const sym = [_]struct { []const u8, Op }{
            .{ "==", .eq }, .{ "!=", .ne }, .{ ">=", .ge }, .{ "<=", .le },   .{ "!~", .not_match },
            .{ "=", .eq },  .{ ">", .gt },  .{ "<", .lt },  .{ "~", .match },
        };
        for (sym) |e| {
            if (std.mem.startsWith(u8, rest, e[0])) {
                p.pos += e[0].len;
                return e[1];
            }
        }
        if (!had_space) return null;
        const words = [_]struct { []const u8, Op }{
            .{ "is", .is }, .{ "has", .has }, .{ "nothas", .nothas },
        };
        for (words) |e| {
            if (std.mem.startsWith(u8, rest, e[0]) and
                (rest.len == e[0].len or std.ascii.isWhitespace(rest[e[0].len])))
            {
                p.pos += e[0].len;
                return e[1];
            }
        }
        return null;
    }
};

fn isKeyChar(c: u8) bool {
    return switch (c) {
        '.', '[', ']', '=', '!', '<', '>', '~', '"' => false,
        else => !std.ascii.isWhitespace(c),
    };
}

fn opName(op: Op) []const u8 {
    return switch (op) {
        .eq => "=",
        .ne => "!=",
        .gt => ">",
        .ge => ">=",
        .lt => "<",
        .le => "<=",
        .match => "~",
        .not_match => "!~",
        .is => "is",
        .has => "has",
        .nothas => "nothas",
    };
}

/// Parse a `--where` expression. All storage comes from `arena`.
pub fn parse(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!ParseResult {
    var p: Parser = .{ .arena = arena, .s = text };
    const cond = parseInner(&p, text) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return .{ .err = p.msg },
    };
    return .{ .ok = cond };
}

fn parseInner(p: *Parser, text: []const u8) Error!Condition {
    var cond: Condition = .{ .raw = try p.arena.dupe(u8, text), .path = undefined, .op = .eq };
    _ = p.skipSpace();
    if (p.peek() == '!') {
        cond.negate = true;
        p.pos += 1;
        _ = p.skipSpace();
    }
    cond.path = try p.parsePath();
    const had_space = p.skipSpace() > 0;
    if (p.pos >= p.s.len) {
        return p.fail("missing operator (use '. has KEY' to test that a key exists)", .{});
    }
    cond.op = p.parseOp(had_space) orelse {
        const steps = cond.path.steps;
        if (steps.len == 1 and steps[0] == .key) {
            const k = steps[0].key;
            if (std.mem.eql(u8, k, "has") or std.mem.eql(u8, k, "nothas") or std.mem.eql(u8, k, "is")) {
                return p.fail("missing path before '{s}' (use '. {s} ...' for the payload root)", .{ k, k });
            }
        }
        return p.fail("expected an operator at position {d} (= != > >= < <= ~ !~ is has nothas)", .{p.pos + 1});
    };
    const rhs = std.mem.trim(u8, p.s[p.pos..], " \t\r\n");
    if (rhs.len == 0) return p.fail("missing value after '{s}'", .{opName(cond.op)});

    switch (cond.op) {
        .match, .not_match => {
            cond.re = regex.compile(p.arena, rhs) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidRegex => return p.fail("invalid regex '{s}'", .{rhs}),
            };
        },
        .is => {
            cond.json_type = std.meta.stringToEnum(JsonType, rhs) orelse
                return p.fail("unknown type '{s}' (expected string, number, bool, null, array or object)", .{rhs});
        },
        .has, .nothas => {
            var key: []const u8 = rhs;
            if (rhs[0] == '"') {
                var kp: Parser = .{ .arena = p.arena, .s = rhs };
                key = kp.parseJsonString() catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Invalid => return p.fail("{s}", .{kp.msg}),
                };
                if (kp.pos != rhs.len) return p.fail("unexpected text after quoted key: '{s}'", .{rhs[kp.pos..]});
            } else {
                for (rhs) |c| {
                    if (!isKeyChar(c) and c != '-') return p.fail("invalid key '{s}' (quote it as a JSON string)", .{rhs});
                }
            }
            cond.has_key = .{
                .key = try p.arena.dupe(u8, key),
                .index = if (rhs[0] == '"') null else std.fmt.parseInt(i64, rhs, 10) catch null,
            };
        },
        .eq, .ne, .gt, .ge, .lt, .le => {
            const v: Value = std.json.parseFromSliceLeaky(Value, p.arena, rhs, .{}) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => .{ .string = try p.arena.dupe(u8, rhs) },
            };
            if (cond.op != .eq and cond.op != .ne) {
                switch (JsonType.of(v)) {
                    .number, .string => {},
                    else => return p.fail("'{s}' needs a number or string, not '{s}'", .{ opName(cond.op), rhs }),
                }
            }
            cond.value = v;
        },
    }
    return cond;
}

/// Parse a path on its own (for `--fields`/`--format`). Returns null when
/// `text` is not a complete, valid path.
pub fn parsePath(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?Path {
    var p: Parser = .{ .arena = arena, .s = text };
    const path = p.parsePath() catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return null,
    };
    if (p.pos != text.len) return null;
    return path;
}

// --- Evaluation --------------------------------------------------------------

/// The JSON root `--where` paths are resolved against: `payload_json`, else
/// the `payload` text parsed as JSON (JSON scalars). Null when the record has
/// no JSON payload (text, binary, or no payload at all).
pub fn payloadRoot(arena: std.mem.Allocator, record: Object) ?Value {
    if (record.get("payload_json")) |v| return v;
    const p = record.get("payload") orelse return null;
    if (p != .string) return null;
    return std.json.parseFromSliceLeaky(Value, arena, p.string, .{}) catch null;
}

/// True if every condition holds for the record (resolving its root once).
pub fn matchAll(arena: std.mem.Allocator, conds: []const Condition, record: Object) !bool {
    if (conds.len == 0) return true;
    const root = payloadRoot(arena, record);
    for (conds) |c| {
        if (!try eval(arena, c, root)) return false;
    }
    return true;
}

/// Evaluate one condition against a JSON root (null = no JSON payload).
pub fn eval(arena: std.mem.Allocator, c: Condition, root: ?Value) !bool {
    const r = if (root) |v| try evalAt(arena, c, v, 0) else false;
    return r != c.negate;
}

fn arrayIndex(len: usize, n: i64) ?usize {
    const l: i64 = @intCast(len);
    const i = if (n < 0) l + n else n;
    if (i < 0 or i >= l) return null;
    return @intCast(i);
}

fn evalAt(arena: std.mem.Allocator, c: Condition, v: Value, i: usize) error{OutOfMemory}!bool {
    if (i == c.path.steps.len) return leaf(arena, c, v);
    switch (c.path.steps[i]) {
        .key => |k| {
            if (v != .object) return false;
            const child = v.object.get(k) orelse return false;
            return evalAt(arena, c, child, i + 1);
        },
        .index => |n| {
            if (v != .array) return false;
            const idx = arrayIndex(v.array.items.len, n) orelse return false;
            return evalAt(arena, c, v.array.items[idx], i + 1);
        },
        .any => {
            if (v != .array) return false;
            for (v.array.items) |item| {
                if (try evalAt(arena, c, item, i + 1)) return true;
            }
            return false;
        },
        .all => {
            if (v != .array) return false;
            for (v.array.items) |item| {
                if (!try evalAt(arena, c, item, i + 1)) return false;
            }
            return true;
        },
        .count => {
            const n: usize = switch (v) {
                .array => |a| a.items.len,
                .object => |o| o.count(),
                else => return false,
            };
            return leaf(arena, c, .{ .integer = @intCast(n) });
        },
    }
}

fn leaf(arena: std.mem.Allocator, c: Condition, v: Value) error{OutOfMemory}!bool {
    return switch (c.op) {
        .eq => equal(v, c.value),
        .ne => !equal(v, c.value),
        .gt, .ge, .lt, .le => {
            const ord = compare(v, c.value) orelse return false;
            return switch (c.op) {
                .gt => ord == .gt,
                .ge => ord != .lt,
                .lt => ord == .lt,
                .le => ord != .gt,
                else => unreachable,
            };
        },
        .match, .not_match => {
            if (v != .string) return false;
            const hit = c.re.?.search(arena, v.string) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidRegex => return false,
            };
            return hit == (c.op == .match);
        },
        .is => JsonType.of(v) == c.json_type,
        .has, .nothas => {
            const present = switch (v) {
                .object => |o| o.contains(c.has_key.key),
                .array => |a| if (c.has_key.index) |n| arrayIndex(a.items.len, n) != null else false,
                else => return false,
            };
            return present == (c.op == .has);
        },
    };
}

fn isNumber(v: Value) bool {
    return JsonType.of(v) == .number;
}

fn toF64(v: Value) f64 {
    return switch (v) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch std.math.nan(f64),
        else => std.math.nan(f64),
    };
}

/// Order of two values of the same kind (numbers or strings); null otherwise.
fn compare(a: Value, b: Value) ?std.math.Order {
    if (a == .integer and b == .integer) return std.math.order(a.integer, b.integer);
    if (isNumber(a) and isNumber(b)) {
        const x = toF64(a);
        const y = toF64(b);
        if (std.math.isNan(x) or std.math.isNan(y)) return null;
        return std.math.order(x, y);
    }
    if (a == .string and b == .string) return std.mem.order(u8, a.string, b.string);
    return null;
}

/// Typed deep equality: numbers compare numerically, objects ignore key order,
/// values of different JSON types are never equal.
pub fn equal(a: Value, b: Value) bool {
    if (isNumber(a) and isNumber(b)) return compare(a, b) == .eq;
    if (JsonType.of(a) != JsonType.of(b)) return false;
    return switch (a) {
        .string => |s| std.mem.eql(u8, s, b.string),
        .bool => |x| x == b.bool,
        .null => true,
        .array => |x| {
            if (x.items.len != b.array.items.len) return false;
            for (x.items, b.array.items) |p, q| {
                if (!equal(p, q)) return false;
            }
            return true;
        },
        .object => |x| {
            if (x.count() != b.object.count()) return false;
            var it = x.iterator();
            while (it.next()) |e| {
                const other = b.object.get(e.key_ptr.*) orelse return false;
                if (!equal(e.value_ptr.*, other)) return false;
            }
            return true;
        },
        .integer, .float, .number_string => unreachable,
    };
}

// --- Projection (--fields / --format) ----------------------------------------

/// Resolve `path` inside `v` for output. `[*]`/`[all]` collect the values found
/// into an array; `.#` yields the count. Null when the path is missing.
pub fn project(arena: std.mem.Allocator, steps: []const Step, v: Value) error{OutOfMemory}!?Value {
    if (steps.len == 0) return v;
    switch (steps[0]) {
        .key => |k| {
            if (v != .object) return null;
            const child = v.object.get(k) orelse return null;
            return project(arena, steps[1..], child);
        },
        .index => |n| {
            if (v != .array) return null;
            const idx = arrayIndex(v.array.items.len, n) orelse return null;
            return project(arena, steps[1..], v.array.items[idx]);
        },
        .any, .all => {
            if (v != .array) return null;
            var out = std.json.Array.init(arena);
            for (v.array.items) |item| {
                if (try project(arena, steps[1..], item)) |x| try out.append(x);
            }
            return .{ .array = out };
        },
        .count => return switch (v) {
            .array => |a| .{ .integer = @intCast(a.items.len) },
            .object => |o| .{ .integer = @intCast(o.count()) },
            else => null,
        },
    }
}

/// Resolve an output field name. A name containing `.` or `[` is a path: the
/// leading key is the record field (`payload_json` uses `payloadRoot`), the
/// rest is resolved inside it. Plain names are looked up directly.
pub fn lookupField(arena: std.mem.Allocator, record: Object, name: []const u8) error{OutOfMemory}!?Value {
    const split = std.mem.indexOfAny(u8, name, ".[") orelse return record.get(name);
    const field = name[0..split];
    const path = (try parsePath(arena, name[split..])) orelse return record.get(name);
    const base = if (std.mem.eql(u8, field, "payload_json"))
        payloadRoot(arena, record)
    else
        record.get(field);
    const root = base orelse return null;
    return project(arena, path.steps, root);
}

// --- Tests -------------------------------------------------------------------

const testing = std.testing;

const Case = struct {
    expr: []const u8,
    /// The raw MQTT payload as text; `null` = no payload (e.g. a connect
    /// event), `binary` = a payload carried only as `payload_base64`.
    payload: ?[]const u8,
    want: bool,
};

const binary = "\x00\x01\x02\xff";

/// Build a record the way the logger writes it: JSON objects/arrays get
/// `payload_json`, valid UTF-8 gets `payload`, everything else only
/// `payload_base64`.
fn makeRecord(arena: std.mem.Allocator, payload: ?[]const u8) !Object {
    // Built as JSON text and parsed, like a real log line (and portable across
    // Zig versions whose ObjectMap APIs differ).
    var line: std.ArrayList(u8) = .empty;
    if (payload) |p| {
        if (std.unicode.utf8ValidateSlice(p) and std.mem.indexOfScalar(u8, p, 0) == null) {
            try line.appendSlice(arena, "{\"payload\":");
            try line.appendSlice(arena, try std.json.Stringify.valueAlloc(arena, p, .{}));
            if (std.json.parseFromSliceLeaky(Value, arena, p, .{})) |v| {
                switch (v) {
                    .object, .array => {
                        try line.appendSlice(arena, ",\"payload_json\":");
                        try line.appendSlice(arena, p);
                    },
                    else => {},
                }
            } else |_| {}
            try line.append(arena, '}');
        } else {
            const enc = std.base64.standard.Encoder;
            const buf = try arena.alloc(u8, enc.calcSize(p.len));
            try line.appendSlice(arena, "{\"payload_base64\":\"");
            try line.appendSlice(arena, enc.encode(buf, p));
            try line.appendSlice(arena, "\"}");
        }
    } else try line.appendSlice(arena, "{}");
    const v = try std.json.parseFromSliceLeaky(Value, arena, line.items, .{});
    return v.object;
}

fn runCases(cases: []const Case) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var failed: usize = 0;
    for (cases) |c| {
        const cond = switch (try parse(arena, c.expr)) {
            .ok => |x| x,
            .err => |msg| {
                std.debug.print("parse failed: {s}: {s}\n", .{ c.expr, msg });
                failed += 1;
                continue;
            },
        };
        const rec = try makeRecord(arena, c.payload);
        const got = try matchAll(arena, &.{cond}, rec);
        if (got != c.want) {
            std.debug.print("FAIL: --where '{s}' on {?s}: got {}, want {}\n", .{ c.expr, c.payload, got, c.want });
            failed += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), failed);
}

fn expectParseError(expr: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    switch (try parse(arena_state.allocator(), expr)) {
        .ok => {
            std.debug.print("expected a parse error for '{s}'\n", .{expr});
            return error.TestExpectedError;
        },
        .err => {},
    }
}

test "5.1 object access" {
    try runCases(&.{
        .{ .expr = "device.status.code = 200", .payload = "{\"device\":{\"status\":{\"code\":200}}}", .want = true },
        .{ .expr = "device.status.code = 200", .payload = "{\"device\":{\"status\":{\"code\":500}}}", .want = false },
        .{ .expr = "device.status.code = 200", .payload = "{\"device\":{}}", .want = false },
        .{ .expr = "device.status.code = 200", .payload = "{\"device\":\"offline\"}", .want = false },
        .{ .expr = ".temp > 20", .payload = "{\"temp\":22.5}", .want = true },
    });
}

test "5.2 array index" {
    try runCases(&.{
        .{ .expr = "values[0] > 10", .payload = "{\"values\":[12,3,0]}", .want = true },
        .{ .expr = "values[0] > 10", .payload = "{\"values\":[5,30]}", .want = false },
        .{ .expr = "values[-1] = 0", .payload = "{\"values\":[12,3,0]}", .want = true },
        .{ .expr = "values[-2] = 3", .payload = "{\"values\":[12,3,0]}", .want = true },
        .{ .expr = "values[5] = 0", .payload = "{\"values\":[12,3,0]}", .want = false },
        .{ .expr = "values has 0", .payload = "{\"values\":[]}", .want = false },
        .{ .expr = "values has -1", .payload = "{\"values\":[7]}", .want = true },
        .{ .expr = "[0].id = \"a\"", .payload = "[{\"id\":\"a\"},{\"id\":\"b\"}]", .want = true },
        .{ .expr = "values.0 = 12", .payload = "{\"values\":[12]}", .want = false },
    });
}

test "5.3 quoted keys" {
    try runCases(&.{
        .{ .expr = "[\"key.with.dots\"] = 1", .payload = "{\"key.with.dots\":1}", .want = true },
        .{ .expr = "key.with.dots = 1", .payload = "{\"key.with.dots\":1}", .want = false },
        .{ .expr = "meta[\"a b\"] = true", .payload = "{\"meta\":{\"a b\":true}}", .want = true },
        .{ .expr = "[\"x=y\"] = 1", .payload = "{\"x=y\":1}", .want = true },
        .{ .expr = "c8y_Temperature.T.value > 30", .payload = "{\"c8y_Temperature\":{\"T\":{\"value\":31}}}", .want = true },
    });
}

test "5.4 has / does not have" {
    const sensors = "{\"sensors\":[{\"id\":1},{\"temp\":3}]}";
    try runCases(&.{
        .{ .expr = ". has error", .payload = "{\"error\":\"timeout\"}", .want = true },
        .{ .expr = ". has error", .payload = "{\"error\":null}", .want = true },
        .{ .expr = ". has error", .payload = "{\"status\":\"ok\"}", .want = false },
        .{ .expr = ". nothas error", .payload = "{\"status\":\"ok\"}", .want = true },
        .{ .expr = ". nothas error", .payload = "{\"error\":\"timeout\"}", .want = false },
        .{ .expr = ". nothas error", .payload = "ON", .want = false },
        .{ .expr = "!. has error", .payload = "{\"status\":\"ok\"}", .want = true },
        .{ .expr = "!. has error", .payload = "ON", .want = true },
        .{ .expr = "device has id", .payload = "{\"device\":{\"id\":\"d1\"}}", .want = true },
        .{ .expr = "device nothas id", .payload = "{}", .want = false },
        .{ .expr = "device nothas id", .payload = "{\"device\":\"offline\"}", .want = false },
        .{ .expr = "meta has \"a.b\"", .payload = "{\"meta\":{\"a.b\":1}}", .want = true },
        .{ .expr = "sensors[*] has temp", .payload = sensors, .want = true },
        .{ .expr = "sensors[all] has temp", .payload = sensors, .want = false },
        .{ .expr = "sensors[*] nothas temp", .payload = sensors, .want = true },
    });
    try expectParseError("has error");
    try expectParseError("error");
    try expectParseError("!error");
}

test "5.5 equality and inequality" {
    try runCases(&.{
        .{ .expr = "state = \"ON\"", .payload = "{\"state\":\"ON\"}", .want = true },
        .{ .expr = "state = ON", .payload = "{\"state\":\"ON\"}", .want = true },
        .{ .expr = "state = on", .payload = "{\"state\":\"ON\"}", .want = false },
        .{ .expr = "count = 20", .payload = "{\"count\":20}", .want = true },
        .{ .expr = "count = 20", .payload = "{\"count\":20.0}", .want = true },
        .{ .expr = "count = 20", .payload = "{\"count\":\"20\"}", .want = false },
        .{ .expr = "count = \"20\"", .payload = "{\"count\":\"20\"}", .want = true },
        .{ .expr = "count = \"20\"", .payload = "{\"count\":20}", .want = false },
        .{ .expr = "id = 007", .payload = "{\"id\":\"007\"}", .want = true },
        .{ .expr = "enabled = true", .payload = "{\"enabled\":true}", .want = true },
        .{ .expr = "enabled = true", .payload = "{\"enabled\":\"true\"}", .want = false },
        .{ .expr = "enabled = \"true\"", .payload = "{\"enabled\":\"true\"}", .want = true },
        .{ .expr = "reading = null", .payload = "{\"reading\":null}", .want = true },
        .{ .expr = "reading = null", .payload = "{}", .want = false },
        .{ .expr = "state != \"ON\"", .payload = "{\"state\":\"OFF\"}", .want = true },
        .{ .expr = "state != \"ON\"", .payload = "{\"state\":\"ON\"}", .want = false },
        .{ .expr = "state != \"ON\"", .payload = "{}", .want = false },
        .{ .expr = "count != 20", .payload = "{\"count\":\"20\"}", .want = true },
        .{ .expr = "count == 20", .payload = "{\"count\":20}", .want = true },
        .{ .expr = "tags = []", .payload = "{\"tags\":[]}", .want = true },
        .{ .expr = "pos = [1,2]", .payload = "{\"pos\":[1,2]}", .want = true },
        .{ .expr = "pos = {\"y\":2,\"x\":1}", .payload = "{\"pos\":{\"x\":1,\"y\":2}}", .want = true },
        .{ .expr = "name = \" ON \"", .payload = "{\"name\":\" ON \"}", .want = true },
        // Not in the proposal tables: operator spacing is optional, `!` vs `!=`.
        .{ .expr = "count=20", .payload = "{\"count\":20}", .want = true },
        .{ .expr = "!state = \"ON\"", .payload = "{}", .want = true },
    });
}

test "5.6 ordering" {
    try runCases(&.{
        .{ .expr = "temp > 30", .payload = "{\"temp\":30.5}", .want = true },
        .{ .expr = "temp > 30", .payload = "{\"temp\":30}", .want = false },
        .{ .expr = "temp >= 30", .payload = "{\"temp\":30}", .want = true },
        .{ .expr = "temp < 0", .payload = "{\"temp\":-4}", .want = true },
        .{ .expr = "temp <= -4", .payload = "{\"temp\":-4}", .want = true },
        .{ .expr = "temp > 30", .payload = "{\"temp\":\"35\"}", .want = false },
        .{ .expr = "time >= \"2026-12-01T00:00:00Z\"", .payload = "{\"time\":\"2026-12-01T08:00:00Z\"}", .want = true },
        .{ .expr = "time < \"2026-12-01T00:00:00Z\"", .payload = "{\"time\":\"2026-11-30T23:59:59Z\"}", .want = true },
        .{ .expr = "version >= \"2.0\"", .payload = "{\"version\":\"10.0\"}", .want = false },
    });
    try expectParseError("enabled > true");
    try expectParseError("x < null");
    try expectParseError("x >= [1]");
}

test "5.7 regex" {
    try runCases(&.{
        .{ .expr = "name ~ ^tmp", .payload = "{\"name\":\"tmp-sensor\"}", .want = true },
        .{ .expr = "name ~ ^tmp", .payload = "{\"name\":\"sensor-tmp\"}", .want = false },
        // The proposal's `\bON\b`; written without `\b` until the
        // word-boundary regex change lands.
        .{ .expr = "name ~ (^|\\W)ON(\\W|$)", .payload = "{\"name\":\"LIGHT ON\"}", .want = true },
        .{ .expr = "name ~ (^|\\W)ON(\\W|$)", .payload = "{\"name\":\"ONLINE\"}", .want = false },
        .{ .expr = "name !~ ^tmp", .payload = "{\"name\":\"sensor\"}", .want = true },
        .{ .expr = "name ~ ^tmp", .payload = "{}", .want = false },
        .{ .expr = "code ~ ^2", .payload = "{\"code\":200}", .want = false },
    });
    try expectParseError("name ~ ([");
}

test "5.8 array contains / does not contain" {
    try runCases(&.{
        .{ .expr = "tags[*] = \"alarm\"", .payload = "{\"tags\":[\"info\",\"alarm\"]}", .want = true },
        .{ .expr = "tags[*] = \"alarm\"", .payload = "{\"tags\":[\"info\"]}", .want = false },
        .{ .expr = "tags[*] = \"alarm\"", .payload = "{\"tags\":[]}", .want = false },
        .{ .expr = "values[*] = 0", .payload = "{\"values\":[3,0,1]}", .want = true },
        .{ .expr = "!tags[*] = \"alarm\"", .payload = "{\"tags\":[\"info\"]}", .want = true },
        .{ .expr = "!tags[*] = \"alarm\"", .payload = "{\"tags\":[\"info\",\"alarm\"]}", .want = false },
        .{ .expr = "!tags[*] = \"alarm\"", .payload = "{\"tags\":[]}", .want = true },
        .{ .expr = "!tags[*] = \"alarm\"", .payload = "{}", .want = true },
    });
}

test "5.9 any / none / all on a nested field" {
    const A = "{\"sensors\":[{\"id\":\"s1\",\"temp\":31},{\"id\":\"s2\",\"temp\":25}]}";
    const B = "{\"sensors\":[{\"id\":\"s1\",\"temp\":20},{\"id\":\"s2\",\"temp\":25}]}";
    const C = "{\"sensors\":[{\"id\":\"s1\",\"temp\":35},{\"id\":\"s2\"}]}";
    const D = "{\"sensors\":[]}";
    const rows = [_]struct { []const u8, [4]bool }{
        .{ "sensors[*].temp > 30", .{ true, false, true, false } },
        .{ "!sensors[*].temp > 30", .{ false, true, false, true } },
        .{ "sensors[all].temp > 20", .{ true, false, false, true } },
        .{ "sensors[all].temp >= 20", .{ true, true, false, true } },
        .{ "sensors[all] has temp", .{ true, true, false, true } },
        .{ "sensors[*].id = \"s2\"", .{ true, true, true, false } },
        .{ "!sensors[all].temp >= 20", .{ false, false, true, false } },
    };
    const payloads = [_][]const u8{ A, B, C, D };
    for (rows) |row| {
        for (payloads, row[1]) |p, want| try runCases(&.{.{ .expr = row[0], .payload = p, .want = want }});
    }
    try runCases(&.{
        .{ .expr = "zones[*].sensors[all].ok = true", .payload = "{\"zones\":[{\"sensors\":[{\"ok\":false}]},{\"sensors\":[{\"ok\":true},{\"ok\":true}]}]}", .want = true },
        .{ .expr = "zones[*].sensors[all].ok = true", .payload = "{\"zones\":[{\"sensors\":[{\"ok\":true},{\"ok\":false}]}]}", .want = false },
    });
}

test "5.10 length and empty / non-empty" {
    try runCases(&.{
        .{ .expr = "values.# = 3", .payload = "{\"values\":[1,2,3]}", .want = true },
        .{ .expr = "values.# > 3", .payload = "{\"values\":[1,2,3]}", .want = false },
        .{ .expr = "values.# = 0", .payload = "{\"values\":[]}", .want = true },
        .{ .expr = "values.# > 0", .payload = "{\"values\":[]}", .want = false },
        .{ .expr = "values = []", .payload = "{\"values\":[]}", .want = true },
        .{ .expr = "values has 0", .payload = "{\"values\":[1]}", .want = true },
        .{ .expr = "meta.# = 2", .payload = "{\"meta\":{\"a\":1,\"b\":2}}", .want = true },
        .{ .expr = "name.# > 0", .payload = "{\"name\":\"abc\"}", .want = false },
        .{ .expr = "values.# = 0", .payload = "{}", .want = false },
        .{ .expr = "sensors[*].values.# = 0", .payload = "{\"sensors\":[{\"values\":[1]},{\"values\":[]}]}", .want = true },
        .{ .expr = ".# = 2", .payload = "[1,2]", .want = true },
    });
    try expectParseError("values.#.x = 1");
}

test "5.11 type checks" {
    try runCases(&.{
        .{ .expr = "temp is number", .payload = "{\"temp\":22.5}", .want = true },
        .{ .expr = "temp is number", .payload = "{\"temp\":\"22.5\"}", .want = false },
        .{ .expr = "temp is string", .payload = "{\"temp\":\"22.5\"}", .want = true },
        .{ .expr = "error is null", .payload = "{\"error\":null}", .want = true },
        .{ .expr = "tags is array", .payload = "{\"tags\":[]}", .want = true },
        .{ .expr = "meta is object", .payload = "{\"meta\":{}}", .want = true },
        .{ .expr = "ok is bool", .payload = "{\"ok\":false}", .want = true },
        .{ .expr = "!temp is number", .payload = "{\"temp\":\"hot\"}", .want = true },
        .{ .expr = "!temp is number", .payload = "{}", .want = true },
        .{ .expr = ". is number", .payload = "22.5", .want = true },
    });
    try expectParseError("temp is integer");
}

test "5.12 JSON scalar and non-JSON payloads" {
    try runCases(&.{
        .{ .expr = ". > 20", .payload = "22.5", .want = true },
        .{ .expr = ". = \"ON\"", .payload = "\"ON\"", .want = true },
        .{ .expr = ". = ON", .payload = "ON", .want = false },
        .{ .expr = ". = true", .payload = "true", .want = true },
        .{ .expr = ". is object", .payload = "{\"a\":1}", .want = true },
        .{ .expr = ". nothas a", .payload = "ON", .want = false },
        .{ .expr = "!. has a", .payload = binary, .want = true },
        .{ .expr = "temp > 0", .payload = binary, .want = false },
        .{ .expr = "temp > 0", .payload = null, .want = false },
    });
}

test "5.13 several conditions are ANDed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const lo = (try parse(arena, "temp > 20")).ok;
    const hi = (try parse(arena, "temp < 30")).ok;
    try testing.expect(try matchAll(arena, &.{ lo, hi }, try makeRecord(arena, "{\"temp\":25}")));
    try testing.expect(!try matchAll(arena, &.{ lo, hi }, try makeRecord(arena, "{\"temp\":35}")));

    const has = (try parse(arena, ". has tags")).ok;
    const none = (try parse(arena, "!tags[*] = \"alarm\"")).ok;
    try testing.expect(try matchAll(arena, &.{ has, none }, try makeRecord(arena, "{\"tags\":[\"info\"]}")));
    try testing.expect(!try matchAll(arena, &.{ has, none }, try makeRecord(arena, "{}")));
}

test "parse errors" {
    try expectParseError("");
    try expectParseError("temp");
    try expectParseError("temp >");
    try expectParseError("temp ? 3");
    try expectParseError("a[x] = 1");
    try expectParseError("a[\"unterminated] = 1");
    try expectParseError("a. = 1");
    try expectParseError("tempis number");
}

test "5.14 projection paths" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const rec = try makeRecord(arena, "{\"temp\":22.5,\"device\":{\"status\":{\"code\":200}},\"sensors\":[{\"temp\":31},{\"temp\":25}]}");

    const temp = (try lookupField(arena, rec, "payload_json.temp")).?;
    try testing.expectEqual(@as(f64, 22.5), temp.float);
    const code = (try lookupField(arena, rec, "payload_json.device.status.code")).?;
    try testing.expectEqual(@as(i64, 200), code.integer);
    const temps = (try lookupField(arena, rec, "payload_json.sensors[*].temp")).?;
    try testing.expectEqualStrings("[31,25]", try std.json.Stringify.valueAlloc(arena, temps, .{}));
    const n = (try lookupField(arena, rec, "payload_json.sensors.#")).?;
    try testing.expectEqual(@as(i64, 2), n.integer);
    const last = (try lookupField(arena, rec, "payload_json.sensors[-1].temp")).?;
    try testing.expectEqual(@as(i64, 25), last.integer);
    try testing.expect((try lookupField(arena, rec, "payload_json.missing")) == null);

    const arr = try makeRecord(arena, "[7,8]");
    try testing.expectEqual(@as(i64, 7), (try lookupField(arena, arr, "payload_json[0]")).?.integer);

    // Scalar payload: paths under payload_json use the parsed `payload`, but
    // a bare `payload_json` is the record field as written (absent).
    const scalar = try makeRecord(arena, "22.5");
    try testing.expect((try lookupField(arena, scalar, "payload_json")) == null);
}

test "numbers: float operands, big numbers, integer/float mixes" {
    try runCases(&.{
        .{ .expr = "temp > 30.5", .payload = "{\"temp\":30.75}", .want = true },
        .{ .expr = "temp > 30.5", .payload = "{\"temp\":30.5}", .want = false },
        .{ .expr = "temp <= -4.25", .payload = "{\"temp\":-4.25}", .want = true },
        .{ .expr = "temp > 30", .payload = "{\"temp\":30.0}", .want = false },
        .{ .expr = "temp = 30.0", .payload = "{\"temp\":30}", .want = true },
        .{ .expr = "temp > 1e1", .payload = "{\"temp\":11}", .want = true },
        // Integers beyond i64 are kept as number strings by std.json.
        .{ .expr = "big > 1", .payload = "{\"big\":100000000000000000000}", .want = true },
        .{ .expr = "big = 100000000000000000000", .payload = "{\"big\":100000000000000000000}", .want = true },
        .{ .expr = "big is number", .payload = "{\"big\":100000000000000000000}", .want = true },
        .{ .expr = "big = \"100000000000000000000\"", .payload = "{\"big\":100000000000000000000}", .want = false },
    });
}

test "regex combined with quantifiers" {
    const p = "{\"names\":[\"tmp-a\",\"b\"],\"all\":[\"tmp-a\",\"tmp-b\"]}";
    try runCases(&.{
        .{ .expr = "names[*] ~ ^tmp", .payload = p, .want = true },
        .{ .expr = "names[all] ~ ^tmp", .payload = p, .want = false },
        .{ .expr = "all[all] ~ ^tmp", .payload = p, .want = true },
        .{ .expr = "names[*] !~ ^tmp", .payload = p, .want = true },
        .{ .expr = "all[*] !~ ^tmp", .payload = p, .want = false },
        .{ .expr = "!names[*] ~ ^x", .payload = p, .want = true },
    });
}

test "projection of nested wildcards and quoted keys" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const rec = try makeRecord(arena,
        \\{"zones":[{"s":[{"t":1},{"t":2}]},{"s":[]},{"s":[{"x":0},{"t":3}]}],"a.b":{"c":5}}
    );
    const nested = (try lookupField(arena, rec, "payload_json.zones[*].s[*].t")).?;
    try testing.expectEqualStrings("[[1,2],[],[3]]", try std.json.Stringify.valueAlloc(arena, nested, .{}));
    const all = (try lookupField(arena, rec, "payload_json.zones[all].s.#")).?;
    try testing.expectEqualStrings("[2,0,2]", try std.json.Stringify.valueAlloc(arena, all, .{}));
    const quoted = (try lookupField(arena, rec, "payload_json[\"a.b\"].c")).?;
    try testing.expectEqual(@as(i64, 5), quoted.integer);
    // `[*]` on a non-array is missing; an invalid path falls back to a plain field.
    try testing.expect((try lookupField(arena, rec, "payload_json.zones[0][*]")) == null);
    try testing.expect((try lookupField(arena, rec, "payload_json.[x")) == null);
    // Non-payload record fields resolve paths too.
    try testing.expect((try lookupField(arena, rec, "topic.x")) == null);
}
