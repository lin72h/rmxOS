// SPDX-License-Identifier: BSD-2-Clause
// A process's credentials as kern.proc.pid gives them (struct kinfo_proc),
// and the check that mdnsd runs as "nobody" with no supplementary group.
// On FreeBSD 15 ki_groups[0] is the effective gid and ki_groups[1..] are
// the supplementary groups (sys/kern/kern_proc.c, fill_kinfo_proc_only).
const std = @import("std");

pub const max_groups = 16; // KI_NGROUPS

pub const Credentials = struct {
    uid: u32,
    ruid: u32,
    svuid: u32,
    rgid: u32,
    svgid: u32,
    ngroups: usize,
    groups: [max_groups]u32,
    overflow: bool, // KI_CRF_GRP_OVERFLOW: the kernel cut the group list
};

pub const Field = enum { uid, ruid, svuid, rgid, svgid, egid, ngroups, overflow };

pub const Check = struct { field: Field, expected: u64, observed: u64 };

// Every field the case reports, its expected and observed value.
pub fn checks(cr: Credentials, uid: u32, gid: u32) [8]Check {
    return .{
        .{ .field = .uid, .expected = uid, .observed = cr.uid },
        .{ .field = .ruid, .expected = uid, .observed = cr.ruid },
        .{ .field = .svuid, .expected = uid, .observed = cr.svuid },
        .{ .field = .rgid, .expected = gid, .observed = cr.rgid },
        .{ .field = .svgid, .expected = gid, .observed = cr.svgid },
        .{ .field = .egid, .expected = gid, .observed = if (cr.ngroups > 0) cr.groups[0] else std.math.maxInt(u64) },
        .{ .field = .ngroups, .expected = 1, .observed = cr.ngroups },
        .{ .field = .overflow, .expected = 0, .observed = @intFromBool(cr.overflow) },
    };
}

pub fn firstMismatch(cr: Credentials, uid: u32, gid: u32) ?Field {
    for (checks(cr, uid, gid)) |ch| {
        if (ch.expected != ch.observed) return ch.field;
    }
    return null;
}

const nobody = 65534;

fn dropped() Credentials {
    var g: [max_groups]u32 = @splat(0);
    g[0] = nobody;
    return .{ .uid = nobody, .ruid = nobody, .svuid = nobody, .rgid = nobody, .svgid = nobody, .ngroups = 1, .groups = g, .overflow = false };
}

test "nobody with only its own gid passes" {
    try std.testing.expectEqual(@as(?Field, null), firstMismatch(dropped(), nobody, nobody));
}

test "root's supplementary groups kept (setgid and setuid only) is red" {
    var cr = dropped();
    cr.ngroups = 3; // egid plus wheel and operator
    cr.groups[1] = 0;
    cr.groups[2] = 5;
    try std.testing.expectEqual(@as(?Field, .ngroups), firstMismatch(cr, nobody, nobody));
}

test "still root (setuid failed and the daemon went on) is red" {
    var cr = dropped();
    cr.uid = 0;
    cr.ruid = 0;
    cr.svuid = 0;
    try std.testing.expectEqual(@as(?Field, .uid), firstMismatch(cr, nobody, nobody));
}

test "only the saved uid left as root is red" {
    var cr = dropped();
    cr.svuid = 0;
    try std.testing.expectEqual(@as(?Field, .svuid), firstMismatch(cr, nobody, nobody));
}

test "group root (setgid failed) is red, each gid field alone" {
    inline for (.{ "rgid", "svgid" }) |name| {
        var cr = dropped();
        @field(cr, name) = 0;
        try std.testing.expectEqual(@field(Field, name), firstMismatch(cr, nobody, nobody).?);
    }
    var cr = dropped();
    cr.groups[0] = 0;
    try std.testing.expectEqual(@as(?Field, .egid), firstMismatch(cr, nobody, nobody));
}

test "no groups at all and a cut group list are red" {
    var cr = dropped();
    cr.ngroups = 0;
    try std.testing.expectEqual(@as(?Field, .egid), firstMismatch(cr, nobody, nobody));
    cr = dropped();
    cr.overflow = true;
    try std.testing.expectEqual(@as(?Field, .overflow), firstMismatch(cr, nobody, nobody));
}
