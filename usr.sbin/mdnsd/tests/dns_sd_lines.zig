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

// The inet and inet6 addresses ifconfig(8) prints for one interface,
// without scope suffixes; at most out.len of them.
pub fn ifconfigAddresses(text: []const u8, out: [][]const u8) usize {
    var n: usize = 0;
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        var it = std.mem.tokenizeAny(u8, line, " \t");
        const kind = it.next() orelse continue;
        if (!std.mem.eql(u8, kind, "inet") and !std.mem.eql(u8, kind, "inet6")) continue;
        const addr = it.next() orelse continue;
        if (n == out.len) break;
        out[n] = unscoped(addr);
        n += 1;
    }
    return n;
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

test "ifconfig lo0 gives its addresses without scope" {
    const text = "lo0: flags=1008049<UP,LOOPBACK,RUNNING,MULTICAST,LOWER_UP> metric 0 mtu 16384\n" ++
        "\toptions=680003<RXCSUM,TXCSUM,LINKSTATE,RXCSUM_IPV6,TXCSUM_IPV6>\n" ++
        "\tinet 127.0.0.1 netmask 0xff000000\n" ++
        "\tinet6 ::1 prefixlen 128\n" ++
        "\tinet6 fe80::1%lo0 prefixlen 64 scopeid 0x2\n" ++
        "\tgroups: lo\n" ++
        "\tnd6 options=21<PERFORMNUD,AUTO_LINKLOCAL>\n";
    var out: [8][]const u8 = undefined;
    const n = ifconfigAddresses(text, &out);
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqualStrings("127.0.0.1", out[0]);
    try std.testing.expectEqualStrings("::1", out[1]);
    try std.testing.expectEqualStrings("fe80::1", out[2]);
    try std.testing.expectEqual(@as(usize, 0), ifconfigAddresses("lo0: flags=8008<LOOPBACK,MULTICAST>\n", &out));
}
