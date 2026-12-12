// SPDX-License-Identifier: BSD-2-Clause
// The dns-sd(1) output lines mdnsd_test waits for, in the forms
// contrib/mDNSResponder/Clients/dns-sd.c prints. Each line starts with a
// printtimestamp() "%2d:%02d:%02d.%03d  " stamp.
const std = @import("std");

pub const Want = union(enum) {
    // -G v4v6, addrinfo_reply: "%-3s  %-9X %c  %3d  %-38s %-44s %d"
    // (op, flags, dnssec, if, hostname, address, ttl); the address is a
    // dotted quad or eight 4-digit hex groups and "%<ifname>".
    address: []const u8,
    // -R, reg_reply: "Got a reply for service <name>.<type><domain>: Name now registered and active".
    registered: []const u8,
    // -B, browse_reply: "%s %8X %3d %-20s %-20s %s" (op, flags, if, domain, type, name).
    browsed: struct { service_type: []const u8, name: []const u8 },
    // -L, resolve_reply: "<fullname> can be reached at <host>:<port> (interface %d)".
    resolved: struct { full: []const u8, target: []const u8 },

    pub fn accepts(want: *const Want, line: []const u8) bool {
        switch (want.*) {
            .address => |host| {
                if (std.mem.indexOf(u8, line, "No Such Record") != null) return false;
                return addressIn(line, host) != null;
            },
            .registered => |full| {
                return std.mem.indexOf(u8, line, "Got a reply for service ") != null and
                    std.mem.indexOf(u8, line, full) != null and
                    std.mem.indexOf(u8, line, ": Name now registered and active") != null;
            },
            .browsed => |b| {
                var it = std.mem.tokenizeAny(u8, line, " \t\r");
                _ = it.next() orelse return false; // timestamp
                const op = it.next() orelse return false;
                _ = it.next() orelse return false; // flags
                _ = it.next() orelse return false; // interface
                _ = it.next() orelse return false; // domain
                const kind = it.next() orelse return false;
                const name = it.rest();
                return std.mem.eql(u8, op, "Add") and
                    std.mem.eql(u8, std.mem.trimEnd(u8, kind, "."), b.service_type) and
                    std.mem.eql(u8, std.mem.trimEnd(u8, name, " \r"), b.name);
            },
            .resolved => |r| {
                var it = std.mem.tokenizeAny(u8, line, " \t\r");
                _ = it.next() orelse return false; // timestamp
                const full = it.next() orelse return false;
                return std.mem.eql(u8, full, r.full) and
                    std.mem.startsWith(u8, it.rest(), r.target) and
                    (it.rest().len == r.target.len or it.rest()[r.target.len] == ' ');
            },
        }
    }
};

// The IPv4 or IPv6 address on an "Add" line for `host`.
pub fn addressIn(line: []const u8, host: []const u8) ?[]const u8 {
    var it = std.mem.tokenizeAny(u8, line, " \t\r");
    _ = it.next() orelse return null; // timestamp
    const op = it.next() orelse return null;
    if (!std.mem.eql(u8, op, "Add")) return null;
    while (it.next()) |tok| {
        if (std.mem.eql(u8, tok, host)) {
            const addr = it.next() orelse return null;
            return if (ipv4(addr) != null or ipv6Token(addr)) addr else null;
        }
    }
    return null;
}

// A dotted quad as in_addr.s_addr holds it (network order in memory).
pub fn ipv4(text: []const u8) ?u32 {
    var bytes: [4]u8 = undefined;
    var parts = std.mem.splitScalar(u8, text, '.');
    for (&bytes) |*b| {
        const part = parts.next() orelse return null;
        if (part.len == 0 or part.len > 3) return null;
        b.* = std.fmt.parseInt(u8, part, 10) catch return null;
    }
    if (parts.next() != null) return null;
    return @bitCast(bytes);
}

// dns-sd's IPv6 form: eight groups of four hex digits, then "%<ifname>".
pub fn ipv6Token(text: []const u8) bool {
    const bare = text[0 .. std.mem.indexOfScalar(u8, text, '%') orelse text.len];
    var groups = std.mem.splitScalar(u8, bare, ':');
    var n: usize = 0;
    while (groups.next()) |g| : (n += 1) {
        if (g.len != 4) return false;
        for (g) |ch| if (!std.ascii.isHex(ch)) return false;
    }
    return n == 8;
}

// An address without its "%<scope>" suffix.
pub fn unscoped(text: []const u8) []const u8 {
    return text[0 .. std.mem.indexOfScalar(u8, text, '%') orelse text.len];
}

// An interface address as getifaddrs(3) gives it, or an answer's address:
// the family (AF_INET 2 or AF_INET6 28 on FreeBSD) and its bytes.
pub const Address = struct {
    family: c_int,
    len: usize,
    b: [16]u8,

    pub fn v4(b: [4]u8) Address {
        var a = Address{ .family = af_inet, .len = 4, .b = @splat(0) };
        @memcpy(a.b[0..4], &b);
        return a;
    }
    pub fn v6(b: [16]u8) Address {
        return .{ .family = af_inet6, .len = 16, .b = b };
    }
};
pub const af_inet: c_int = 2;
pub const af_inet6: c_int = 28;

// fe80::/10.
pub fn linkLocal(a: Address) bool {
    return a.family == af_inet6 and a.b[0] == 0xfe and (a.b[1] & 0xc0) == 0x80;
}

// Two addresses are the same when family and bytes agree. A link-local
// IPv6 address is compared without its scope: FreeBSD's kernel may carry
// the interface index in bytes 2-3 (the KAME embedded scope), and dns-sd
// prints the scope after '%' instead.
pub fn sameAddress(x: Address, y: Address) bool {
    if (x.family != y.family or x.len != y.len) return false;
    var a = x;
    var b = y;
    if (linkLocal(a)) {
        a.b[2] = 0;
        a.b[3] = 0;
    }
    if (linkLocal(b)) {
        b.b[2] = 0;
        b.b[3] = 0;
    }
    return std.mem.eql(u8, a.b[0..a.len], b.b[0..b.len]);
}

// dns-sd's address text as bytes: a dotted quad, or eight 4-digit hex
// groups with an optional "%<ifname>".
pub fn answerAddress(text: []const u8) ?Address {
    if (ipv4(text)) |v| return Address.v4(@bitCast(v));
    if (!ipv6Token(text)) return null;
    var out: [16]u8 = undefined;
    var groups = std.mem.splitScalar(u8, unscoped(text), ':');
    var i: usize = 0;
    while (groups.next()) |g| : (i += 1) {
        const v = std.fmt.parseInt(u16, g, 16) catch return null;
        out[2 * i] = @intCast(v >> 8);
        out[2 * i + 1] = @intCast(v & 0xff);
    }
    return Address.v6(out);
}

// The interface name after '%' in an answer's address, or "".
pub fn scopeName(text: []const u8) []const u8 {
    const at = std.mem.indexOfScalar(u8, text, '%') orelse return "";
    return text[at + 1 ..];
}

// The index in `have` of the address that equals `got`; among several,
// the first whose interface name is `prefer`.
pub fn matchIndex(got: Address, have: []const Address, names: []const []const u8, prefer: []const u8) ?usize {
    var first: ?usize = null;
    for (have, 0..) |a, i| {
        if (!sameAddress(a, got)) continue;
        if (std.mem.eql(u8, names[i], prefer)) return i;
        if (first == null) first = i;
    }
    return first;
}

const sample_host = "rmxos-op351.local.";

test "an -G v4 answer gives its address" {
    // printf("%-3s  %-9X %c  %3d  %-38s %-44s %d", "Add", 2, ' ', 1, ...)
    const line = " 9:05:07.123  Add  2           1  rmxos-op351.local.                     127.0.0.1                                    120";
    try std.testing.expectEqualStrings("127.0.0.1", addressIn(line, sample_host).?);
    try std.testing.expect((Want{ .address = sample_host }).accepts(line));
}

test "an -G v4 line without an address is not an answer" {
    const no_record = " 9:05:07.123  Add  40000002    1  rmxos-op351.local.                     0.0.0.0                                      0   No Such Record";
    const removed = " 9:05:07.123  Rmv  0           1  rmxos-op351.local.                     127.0.0.1                                    120";
    const other = " 9:05:07.123  Add  2           1  other.local.                           127.0.0.1                                    120";
    const header = "Timestamp     A/R  Flags        IF  Hostname                               Address                                      TTL";
    const want = Want{ .address = sample_host };
    for ([_][]const u8{ no_record, removed, other, header, "DATE: ---Fri 11 Dec 2026---" }) |line|
        try std.testing.expect(!want.accepts(line));
}

test "ipv4 reads dotted quads only" {
    try std.testing.expectEqual(@as(u32, @bitCast([4]u8{ 127, 0, 0, 1 })), ipv4("127.0.0.1").?);
    for ([_][]const u8{ "127.0.0", "127.0.0.1.2", "256.0.0.1", "a.b.c.d", "", "1..2.3" }) |text|
        try std.testing.expect(ipv4(text) == null);
}

test "an -R registration is recognised by its full name" {
    const full = "rmxtest-42._rmxtest._tcp.local.";
    const line = " 9:05:07.123  Got a reply for service rmxtest-42._rmxtest._tcp.local.: Name now registered and active";
    try std.testing.expect((Want{ .registered = full }).accepts(line));
    try std.testing.expect(!(Want{ .registered = "rmxtest-43._rmxtest._tcp.local." }).accepts(line));
    const removed = " 9:05:07.123  Got a reply for service rmxtest-42._rmxtest._tcp.local.: Name registration removed";
    try std.testing.expect(!(Want{ .registered = full }).accepts(removed));
}

test "an -B Add line names the instance" {
    // printf("%s %8X %3d %-20s %-20s %s", "Add", 2, 1, "local.", "_rmxtest._tcp.", name)
    const line = " 9:05:07.123  Add        2   1 local.               _rmxtest._tcp.       rmxtest-42";
    const want = Want{ .browsed = .{ .service_type = "_rmxtest._tcp", .name = "rmxtest-42" } };
    try std.testing.expect(want.accepts(line));
    const other = Want{ .browsed = .{ .service_type = "_rmxtest._tcp", .name = "rmxtest-4" } };
    try std.testing.expect(!other.accepts(line));
    try std.testing.expect(!want.accepts(" 9:05:07.123  Rmv        0   1 local.               _rmxtest._tcp.       rmxtest-42"));
    try std.testing.expect(!want.accepts("Timestamp     A/R    Flags  if Domain               Service Type         Instance Name"));
}

test "an -L line reaches the host on the port" {
    const r = Want{ .resolved = .{ .full = "rmxtest-42._rmxtest._tcp.local.", .target = "can be reached at rmxos-op351.local.:8080" } };
    try std.testing.expect(r.accepts(" 9:05:07.123  rmxtest-42._rmxtest._tcp.local. can be reached at rmxos-op351.local.:8080 (interface 1)"));
    try std.testing.expect(r.accepts(" 9:05:07.123  rmxtest-42._rmxtest._tcp.local. can be reached at rmxos-op351.local.:8080 (interface 1) Flags: 1"));
    try std.testing.expect(!r.accepts(" 9:05:07.123  rmxtest-42._rmxtest._tcp.local. can be reached at rmxos-op351.local.:80800 (interface 1)"));
    try std.testing.expect(!r.accepts(" 9:05:07.123  rmxtest-42._rmxtest._tcp.local. can be reached at other.local.:8080 (interface 1)"));
    try std.testing.expect(!r.accepts(" 9:05:07.123  rmxtest-42._rmxtest._tcp.local. No Such Record"));
}

test "an -G v4v6 IPv6 answer gives its address" {
    const line = " 9:05:07.123  Add  2           1  rmxos-op351.local.                     0000:0000:0000:0000:0000:0000:0000:0001%lo0      120";
    try std.testing.expectEqualStrings("0000:0000:0000:0000:0000:0000:0000:0001%lo0", addressIn(line, sample_host).?);
    try std.testing.expect((Want{ .address = sample_host }).accepts(line));
    try std.testing.expectEqualStrings("0000:0000:0000:0000:0000:0000:0000:0001", unscoped("0000:0000:0000:0000:0000:0000:0000:0001%lo0"));
    for ([_][]const u8{ "::1", "0000:0000:0000:0000:0000:0000:0001%lo0", "000g:0000:0000:0000:0000:0000:0000:0001", "fe80::1%lo0" }) |text|
        try std.testing.expect(!ipv6Token(text));
}

test "a link-local address matches with or without its embedded index" {
    // fe80:2::1 as the kernel may hold lo0's fe80::1 (index 2 in bytes 2-3).
    const embedded = answerAddress("FE80:0002:0000:0000:0000:0000:0000:0001%lo0").?;
    const plain = answerAddress("FE80:0000:0000:0000:0000:0000:0000:0001%lo0").?;
    try std.testing.expect(linkLocal(embedded) and linkLocal(plain));
    try std.testing.expect(sameAddress(embedded, plain));
    try std.testing.expect(sameAddress(plain, embedded));
    // fe80::/10 reaches febf::.
    const top = answerAddress("FEBF:0007:0000:0000:0000:0000:0000:0001").?;
    try std.testing.expect(sameAddress(top, answerAddress("FEBF:0000:0000:0000:0000:0000:0000:0001").?));
    // Another interface id is another address.
    try std.testing.expect(!sameAddress(embedded, answerAddress("FE80:0002:0000:0000:0000:0000:0000:0002").?));
}

test "outside fe80::/10 bytes 2-3 count" {
    const a = answerAddress("2001:0DB8:0000:0000:0000:0000:0000:0001").?;
    const b = answerAddress("2001:0000:0000:0000:0000:0000:0000:0001").?;
    try std.testing.expect(!linkLocal(a));
    try std.testing.expect(!sameAddress(a, b));
    const fec0 = answerAddress("FEC0:0002:0000:0000:0000:0000:0000:0001").?;
    try std.testing.expect(!linkLocal(fec0));
    try std.testing.expect(!sameAddress(fec0, answerAddress("FEC0:0000:0000:0000:0000:0000:0000:0001").?));
}

test "families must agree" {
    const v4 = answerAddress("127.0.0.1").?;
    try std.testing.expectEqual(af_inet, v4.family);
    try std.testing.expect(sameAddress(v4, Address.v4(.{ 127, 0, 0, 1 })));
    try std.testing.expect(!sameAddress(v4, Address.v4(.{ 127, 0, 0, 2 })));
    // ::ffff:127.0.0.1 is not 127.0.0.1 here.
    const mapped = answerAddress("0000:0000:0000:0000:0000:FFFF:7F00:0001").?;
    try std.testing.expect(!sameAddress(v4, mapped));
}

test "dns-sd's ::1 answer matches lo0's ::1 and names lo0" {
    const text = "0000:0000:0000:0000:0000:0000:0000:0001%lo0";
    const got = answerAddress(text).?;
    try std.testing.expectEqual(af_inet6, got.family);
    try std.testing.expectEqualStrings("lo0", scopeName(text));
    try std.testing.expectEqualStrings("", scopeName("127.0.0.1"));
    var loop6: [16]u8 = @splat(0);
    loop6[15] = 1;
    var ll: [16]u8 = @splat(0);
    ll[0] = 0xfe;
    ll[1] = 0x80;
    ll[3] = 2;
    ll[15] = 1;
    const have = [_]Address{ Address.v4(.{ 10, 0, 0, 5 }), Address.v4(.{ 127, 0, 0, 1 }), Address.v6(loop6), Address.v6(ll) };
    const names = [_][]const u8{ "vtnet0", "lo0", "lo0", "lo0" };
    try std.testing.expectEqual(@as(?usize, 2), matchIndex(got, &have, &names, "lo0"));
    try std.testing.expectEqual(@as(?usize, 3), matchIndex(answerAddress("FE80:0000:0000:0000:0000:0000:0000:0001%lo0").?, &have, &names, "lo0"));
    try std.testing.expectEqual(@as(?usize, 0), matchIndex(answerAddress("10.0.0.5").?, &have, &names, ""));
    try std.testing.expectEqual(@as(?usize, null), matchIndex(answerAddress("10.0.0.6").?, &have, &names, ""));
}

test "among equal addresses the answer's interface is preferred" {
    const have = [_]Address{ Address.v4(.{ 192, 0, 2, 1 }), Address.v4(.{ 192, 0, 2, 1 }) };
    const names = [_][]const u8{ "vtnet0", "bridge0" };
    try std.testing.expectEqual(@as(?usize, 1), matchIndex(answerAddress("192.0.2.1").?, &have, &names, "bridge0"));
    try std.testing.expectEqual(@as(?usize, 0), matchIndex(answerAddress("192.0.2.1").?, &have, &names, ""));
}
