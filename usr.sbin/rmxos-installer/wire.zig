const std = @import("std");
const Allocator = std.mem.Allocator;
pub const Value = std.json.Value;
pub const Object = std.json.ObjectMap;
pub fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub const schema = @embedFile("installer-schema-0.6.0.json");
pub const version = blk: {
    @setEvalBranchQuota(100_000);
    const field = "\"x-contract-version\"";
    const start = std.mem.indexOf(u8, schema, field) orelse @compileError("Schema lacks x-contract-version");
    const tail = schema[start + field.len ..];
    const open = std.mem.indexOfScalar(u8, tail, '"').?;
    const close = std.mem.indexOfScalarPos(u8, tail, open + 1, '"').?;
    break :blk tail[open + 1 .. close];
};

pub const Route = enum {
    session,
    pair,
    disks,
    draft,
    keyboards,
    timezones,
    disk,
    system,
    network,
    account,
    review,
    install,
    cancel,
    events,
    finish,
    reboot,

    pub fn post(route: Route) bool {
        return switch (route) {
            .pair, .disk, .system, .network, .account, .install, .cancel, .reboot => true,
            else => false,
        };
    }
};

pub const Identity = struct {
    device: []const u8,
    model: []const u8,
    serial: []const u8,
    sizeBytes: u64,

    pub fn matches(a: Identity, b: Identity) bool {
        return eq(a.device, b.device) and eq(a.model, b.model) and eq(a.serial, b.serial) and a.sizeBytes == b.sizeBytes;
    }
};

pub const Step = enum { session, disk, system, network, account, review, install, finish };

pub const Reply = union(enum) {
    json: struct { status: std.http.Status, body: []const u8 },
    events: usize,

    pub fn make(a: Allocator, status: std.http.Status, value: anytype) !Reply {
        return .{ .json = .{ .status = status, .body = try std.json.Stringify.valueAlloc(a, value, .{ .emit_null_optional_fields = false }) } };
    }

    pub fn ok(a: Allocator, value: anytype) !Reply {
        return make(a, .ok, value);
    }

    pub fn invalid(a: Allocator, message: []const u8) !Reply {
        return make(a, .bad_request, .{ ._tag = "InvalidRequest", .message = message });
    }
};

pub fn decode(a: Allocator, bytes: []const u8) !Object {
    if (bytes.len > 65536 or !std.unicode.utf8ValidateSlice(bytes)) return error.InvalidRequest;
    const value = try std.json.parseFromSliceLeaky(Value, a, bytes, .{ .allocate = .alloc_always });
    if (value != .object) return error.InvalidRequest;
    return value.object;
}

fn fields(obj: Object, required: []const []const u8, optional: []const []const u8) !void {
    for (required) |name| {
        if (!obj.contains(name)) return error.InvalidRequest;
    }
    for (obj.keys()) |name| {
        if (!contains(required, name) and !contains(optional, name)) return error.InvalidRequest;
    }
}

pub fn contains(list: []const []const u8, needle: []const u8) bool {
    for (list) |item| {
        if (eq(item, needle)) return true;
    }
    return false;
}

pub fn at(obj: Object, key: []const u8) Value {
    return obj.get(key) orelse .null;
}

pub fn string(obj: Object, key: []const u8, min: usize, max: usize) ![]const u8 {
    const value = at(obj, key);
    if (value != .string) return error.InvalidRequest;
    const length = std.unicode.utf8CountCodepoints(value.string) catch return error.InvalidRequest;
    if (length < min or length > max) return error.InvalidRequest;
    return value.string;
}

fn number(obj: Object, key: []const u8, max: u64) !u64 {
    const value = at(obj, key);
    switch (value) {
        .integer => {
            if (value.integer < 0 or value.integer > max) return error.InvalidRequest;
            return @intCast(value.integer);
        },
        .float => {
            if (value.float < 0 or value.float > @as(f64, @floatFromInt(max)) or @trunc(value.float) != value.float)
                return error.InvalidRequest;
            return @intFromFloat(value.float);
        },
        else => return error.InvalidRequest,
    }
}

fn nested(obj: Object, key: []const u8) !Object {
    const value = at(obj, key);
    if (value != .object) return error.InvalidRequest;
    return value.object;
}

pub fn identity(obj: Object) !Identity {
    const disk = try nested(obj, "disk");
    try fields(disk, &.{ "device", "model", "serial", "sizeBytes" }, &.{});
    return .{
        .device = try string(disk, "device", 1, 1024),
        .model = try string(disk, "model", 0, 1024),
        .serial = try string(disk, "serial", 0, 1024),
        .sizeBytes = try number(disk, "sizeBytes", 9007199254740991),
    };
}

fn all(bytes: []const u8, predicate: fn (u8) bool) bool {
    for (bytes) |byte| {
        if (!predicate(byte)) return false;
    }
    return true;
}

fn hostByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '-';
}

fn nameFirst(byte: u8) bool {
    return std.ascii.isLower(byte) or byte == '_';
}

fn nameByte(byte: u8) bool {
    return nameFirst(byte) or std.ascii.isDigit(byte) or byte == '-';
}

fn plain(byte: u8) bool {
    return byte > 31 and byte != 127;
}

fn fullNameByte(byte: u8) bool {
    return plain(byte) and byte != ',' and byte != ':';
}

fn keyByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '+' or byte == '/';
}

fn sshKey(text: []const u8) bool {
    const first = std.mem.indexOfScalar(u8, text, ' ') orelse return false;
    if (!contains(&.{ "ssh-ed25519", "ssh-rsa", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521" }, text[0..first])) return false;
    const tail = text[first + 1 ..];
    const end = std.mem.indexOfScalar(u8, tail, ' ') orelse tail.len;
    const blob = std.mem.trimEnd(u8, tail[0..end], "=");
    return blob.len != 0 and end - blob.len <= 2 and all(blob, keyByte) and std.mem.indexOfAny(u8, tail[end..], "\r\n") == null;
}

fn ip(text: []const u8, family: ?std.meta.Tag(std.Io.net.IpAddress)) bool {
    if (std.mem.indexOfScalar(u8, text, '%') != null) return false;
    const parsed = std.Io.net.IpAddress.parse(text, 0) catch return false;
    return family == null or family.? == std.meta.activeTag(parsed);
}

pub fn digits(text: []const u8) bool {
    return text.len != 0 and all(text, std.ascii.isDigit);
}

pub fn validate(route: Route, obj: Object) !void {
    switch (route) {
        .pair => {
            try fields(obj, &.{"code"}, &.{});
            if (!digits(try string(obj, "code", 6, 6))) return error.InvalidRequest;
        },
        .disk => {
            try fields(obj, &.{"disk"}, &.{});
            _ = try identity(obj);
        },
        .install => {
            try fields(obj, &.{ "disk", "confirmErase" }, &.{});
            const confirm = at(obj, "confirmErase");
            if (confirm != .bool or !confirm.bool) return error.InvalidRequest;
            _ = try identity(obj);
        },
        .system => {
            try fields(obj, &.{"system"}, &.{});
            const system = try nested(obj, "system");
            try fields(system, &.{ "hostName", "timeZone", "keyboardLayout" }, &.{});
            const host = try string(system, "hostName", 1, 63);
            if (!all(host, hostByte) or !std.ascii.isAlphanumeric(host[0]) or !std.ascii.isAlphanumeric(host[host.len - 1])) return error.InvalidRequest;
            _ = try string(system, "timeZone", 1, std.math.maxInt(usize));
            _ = try string(system, "keyboardLayout", 1, 1024);
        },
        .network => {
            try fields(obj, &.{"network"}, &.{});
            const net = try nested(obj, "network");
            const mode = try string(net, "mode", 1, 6);
            _ = try string(net, "interfaceId", 1, 1024);
            if (eq(mode, "dhcp")) return fields(net, &.{ "mode", "interfaceId" }, &.{});
            if (!eq(mode, "static")) return error.InvalidRequest;
            try fields(net, &.{ "mode", "interfaceId", "family", "address", "prefix", "gateway", "dnsServers" }, &.{});
            const name = try string(net, "family", 4, 4);
            const v4 = eq(name, "ipv4");
            if (!v4 and !eq(name, "ipv6")) return error.InvalidRequest;
            const family: std.meta.Tag(std.Io.net.IpAddress) = if (v4) .ip4 else .ip6;
            _ = try number(net, "prefix", if (v4) 32 else 128);
            if (!ip(try string(net, "address", 1, 45), family) or !ip(try string(net, "gateway", 1, 45), family)) return error.InvalidRequest;
            const dns = at(net, "dnsServers");
            if (dns != .array or dns.array.items.len < 1 or dns.array.items.len > 3) return error.InvalidRequest;
            for (dns.array.items) |item| {
                if (item != .string or !ip(item.string, null)) return error.InvalidRequest;
            }
        },
        .account => {
            try fields(obj, &.{ "fullName", "shortName" }, &.{ "password", "sshPublicKeys" });
            const name = try string(obj, "shortName", 1, 31);
            if (!nameFirst(name[0]) or !all(name, nameByte)) return error.InvalidRequest;
            if (!all(try string(obj, "fullName", 1, 256), fullNameByte)) return error.InvalidRequest;
            const password = at(obj, "password");
            if (obj.contains("password") and (password != .string or password.string.len == 0 or password.string.len > 128 or !all(password.string, plain))) return error.InvalidRequest;
            const keys = at(obj, "sshPublicKeys");
            if (obj.contains("sshPublicKeys") and keys != .array) return error.InvalidRequest;
            if (password == .null and (keys != .array or keys.array.items.len == 0)) return error.InvalidRequest;
            if (keys == .array) {
                for (keys.array.items) |item| {
                    if (item != .string or !sshKey(item.string)) return error.InvalidRequest;
                }
            }
        },
        else => try fields(obj, &.{}, &.{}),
    }
}

pub fn cursor(query: ?[]const u8, last_id: ?[]const u8, count: usize) !usize {
    const param = if (query) |q| blk: {
        if (last_id != null or !std.mem.startsWith(u8, q, "after=")) return error.InvalidRequest;
        break :blk q[6..];
    } else last_id orelse return 0;
    if (!digits(param)) return error.InvalidRequest;
    const id = std.fmt.parseInt(usize, param, 10) catch return error.InvalidRequest;
    if (id > count or id > 9007199254740991) return error.InvalidRequest;
    return id;
}

test "strict JSON requests" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try validate(.cancel, try decode(a, "{}"));
    try std.testing.expectError(error.InvalidRequest, validate(.cancel, try decode(a, "{\"extra\":0}")));
    try std.testing.expectError(error.DuplicateField, decode(a, "{\"code\":\"123456\",\"code\":\"123456\"}"));
    try std.testing.expectError(error.InvalidRequest, validate(.pair, try decode(a, "{\"code\":123456}")));
    try std.testing.expectError(error.InvalidRequest, decode(a, " " ** 65537));
    try std.testing.expectError(error.InvalidRequest, decode(a, "\"\xff\""));
}

test "account credentials and bounded names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try validate(.account, try decode(a,
        \\{"fullName":"Ānna","shortName":"_anna","sshPublicKeys":["ssh-ed25519 A+/= comment"]}
    ));
    try std.testing.expectError(error.InvalidRequest, validate(.account, try decode(a,
        \\{"fullName":"A,B","shortName":"anna","password":"abc"}
    )));
    try std.testing.expectError(error.InvalidRequest, validate(.account, try decode(a,
        \\{"fullName":"Anna","shortName":"anna","sshPublicKeys":[]}
    )));
}

test "cursor is strictly after its valid journal ID" {
    try std.testing.expectEqual(0, try cursor(null, null, 4));
    try std.testing.expectEqual(4, try cursor("after=04", null, 4));
    try std.testing.expectEqual(2, try cursor(null, "2", 4));
    try std.testing.expectError(error.InvalidRequest, cursor("after=1", "1", 4));
    try std.testing.expectError(error.InvalidRequest, cursor("after=1&after=2", null, 4));
    try std.testing.expectError(error.InvalidRequest, cursor(null, "5", 4));
    try std.testing.expectError(error.InvalidRequest, cursor("after=+1", null, 4));
}
