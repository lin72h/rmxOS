const std = @import("std");

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub const DiskCheck = struct {
    refusal: ?[]const u8 = null,
    has_table: bool = false,
    tables: []const []const u8 = &.{},
};

// A failed command is null, distinct from a successful empty result.
pub const DiskLookups = struct {
    geom: ?[]const u8,
    tables: ?[]const u8,
    pools: ?[]const u8,
    mounts: ?[]const u8,
    swaps: ?[]const u8,
};

// conftxt is depth-first. A disk's subtree includes every layered provider,
// not just PART and LABEL; names outside that subtree must not match it.
const Provider = struct { name: []const u8, direct_label: bool };
pub fn diskProviders(a: std.mem.Allocator, disk: []const u8, text: []const u8) ![]const Provider {
    var providers: std.ArrayList(Provider) = .empty;
    var root: ?usize = null;
    var previous: usize = 0;
    var rows = std.mem.tokenizeScalar(u8, text, '\n');
    while (rows.next()) |row| {
        var words = std.mem.tokenizeAny(u8, row, " \t\r");
        const first = words.next() orelse continue;
        const level = try std.fmt.parseInt(usize, first, 10);
        const class = words.next() orelse return error.GeomOutput;
        const name = words.next() orelse return error.GeomOutput;
        if (level > previous + 1) return error.GeomOutput;
        previous = level;
        if (root) |r| {
            if (level <= r) root = null;
        }
        if (eq(name, disk)) root = level;
        if (root) |r| try providers.append(a, .{ .name = name, .direct_label = level == r + 1 and eq(class, "LABEL") });
    }
    if (providers.items.len == 0) return error.GeomOutput;
    return providers.items;
}

pub fn partitionTables(a: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var tables: std.ArrayList([]const u8) = .empty;
    var rows = std.mem.splitScalar(u8, text, '\n');
    while (rows.next()) |row| {
        var words = std.mem.tokenizeAny(u8, row, " \t\r");
        if (!eq(words.next() orelse continue, "=>")) continue;
        for (0..2) |_| _ = words.next() orelse return error.GpartOutput;
        const name = words.next() orelse return error.GpartOutput;
        _ = words.next() orelse return error.GpartOutput;
        try tables.append(a, name);
    }
    return tables.items;
}

pub fn hasProvider(names: []const []const u8, provider: []const u8) bool {
    for (names) |name| if (eq(name, provider)) return true;
    return false;
}

// Pure lookup check: unit tests supply successful text or failed lookups.
pub fn diskUse(a: std.mem.Allocator, disk: []const u8, lookups: DiskLookups) !DiskCheck {
    inline for (.{ .{ "geom", "GEOM tree" }, .{ "tables", "partition tables" }, .{ "pools", "imported pool status" }, .{ "mounts", "mounts" }, .{ "swaps", "swap" } }) |lookup| {
        if (@field(lookups, lookup[0]) == null) return .{ .refusal = "cannot read " ++ lookup[1] };
    }
    const providers = diskProviders(a, disk, lookups.geom.?) catch return .{ .refusal = "cannot read GEOM tree for disk" };
    var result = DiskCheck{};
    // Query all tables: successful absence is normal for a blank disk.
    // Querying a named blank disk instead returns a command failure.
    const all_tables = partitionTables(a, lookups.tables.?) catch return .{ .refusal = "cannot read partition tables" };
    var tables: std.ArrayList([]const u8) = .empty;
    // Destroy label tables first, since GEOM can withdraw a label when its
    // backing disk is opened for writing.
    for (providers) |p| {
        if (p.direct_label and hasProvider(all_tables, p.name) and !hasProvider(tables.items, p.name))
            try tables.append(a, p.name);
    }
    if (hasProvider(all_tables, disk)) try tables.append(a, disk);
    result.tables = tables.items;
    result.has_table = tables.items.len != 0;
    for (providers) |p| {
        const path = try std.fmt.allocPrint(a, "/dev/{s}", .{p.name});
        const reason = if (hasWord(lookups.pools.?, path)) "is in an imported pool" else if (hasWord(lookups.mounts.?, path)) "is mounted" else if (hasWord(lookups.swaps.?, path)) "is in use as swap" else continue;
        result.refusal = try std.fmt.allocPrint(a, "{s} {s}", .{ path, reason });
        return result;
    }
    return result;
}
fn hasWord(text: []const u8, word: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (words.next()) |w| if (eq(w, word)) return true;
    return false;
}
