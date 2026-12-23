// The open connections: how many there are, whose they are, and by when each
// must have sent its request. The caller holds a lock around every call.
const std = @import("std");
const Io = std.Io;

pub const limit = 128;
// One address may hold a quarter of them, so that others still get in.
pub const address_limit = limit / 4;

pub const Address = [16]u8;

// IPv4 as IPv6 writes it, the same on a listener of either family.
pub fn addressOf(ip: Io.net.IpAddress) Address {
    return switch (ip) {
        .ip4 => |v4| .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff } ++ v4.bytes,
        .ip6 => |v6| v6.bytes,
    };
}

pub fn Table(comptime Handle: type) type {
    return struct {
        const Self = @This();
        const Slot = struct { address: Address, handle: Handle, deadline: ?i64 };

        slots: [limit]?Slot = @splat(null),

        // The new connection's slot, or null when it must be refused.
        pub fn enter(table: *Self, address: Address, handle: Handle, deadline: i64) ?usize {
            var free: ?usize = null;
            var held: usize = 0;
            for (&table.slots, 0..) |*slot, index| {
                if (slot.*) |open| {
                    if (std.mem.eql(u8, &open.address, &address)) held += 1;
                } else if (free == null) free = index;
            }
            if (held >= address_limit) return null;
            const index = free orelse return null;
            table.slots[index] = .{ .address = address, .handle = handle, .deadline = deadline };
            return index;
        }

        // A null deadline is for a client that only listens from now on.
        pub fn setDeadline(table: *Self, index: usize, deadline: ?i64) void {
            table.slots[index].?.deadline = deadline;
        }

        pub fn leave(table: *Self, index: usize) void {
            table.slots[index] = null;
        }

        // The next connection whose time is up, each one once.
        pub fn expired(table: *Self, now: i64) ?Handle {
            for (&table.slots) |*slot| {
                const open = if (slot.*) |*open| open else continue;
                if (now < open.deadline orelse continue) continue;
                open.deadline = null;
                return open.handle;
            }
            return null;
        }
    };
}

fn testAddress(last: u8) Address {
    return addressOf(.{ .ip4 = .{ .bytes = .{ 192, 0, 2, last }, .port = 0 } });
}

test "one address holds a part of the connections, and all of them are limited" {
    var table: Table(usize) = .{};
    for (0..address_limit) |n| try std.testing.expect(table.enter(testAddress(1), n, 0) != null);
    try std.testing.expectEqual(null, table.enter(testAddress(1), 0, 0));
    const other = table.enter(testAddress(2), 0, 0).?;
    table.leave(other);
    // A connection that ends makes room for the next one of its address.
    table.leave(0);
    try std.testing.expectEqual(0, table.enter(testAddress(1), 0, 0).?);
    for ([_]u8{ 2, 3, 4 }) |last| {
        for (0..address_limit) |n| try std.testing.expect(table.enter(testAddress(last), n, 0) != null);
    }
    try std.testing.expectEqual(null, table.enter(testAddress(5), 0, 0));
}

test "a connection whose time is up is named once; a listener never" {
    var table: Table(usize) = .{};
    const late = table.enter(testAddress(1), 10, 100).?;
    const listener = table.enter(testAddress(1), 11, 100).?;
    _ = table.enter(testAddress(1), 12, 200).?;
    table.setDeadline(listener, null);
    try std.testing.expectEqual(null, table.expired(99));
    try std.testing.expectEqual(10, table.expired(100).?);
    try std.testing.expectEqual(null, table.expired(100));
    table.setDeadline(late, 150);
    try std.testing.expectEqual(10, table.expired(300).?);
    try std.testing.expectEqual(12, table.expired(300).?);
    try std.testing.expectEqual(null, table.expired(300));
}
