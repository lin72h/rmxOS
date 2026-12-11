const std = @import("std");
const disk_rules = @import("disk_rules");
const wire = @import("wire.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const eq = wire.eq;

pub const Disk = struct {
    device: []const u8,
    model: []const u8,
    serial: []const u8,
    sizeBytes: u64,
    bootMedium: bool,

    pub fn identity(disk: Disk) wire.Identity {
        return .{ .device = disk.device, .model = disk.model, .serial = disk.serial, .sizeBytes = disk.sizeBytes };
    }
};

const Cpu = struct { model: []const u8, architecture: []const u8, x86_64_v3: bool };
const Interface = struct { id: []const u8, name: []const u8, mac: []const u8 };
const Keyboard = struct { id: []const u8, name: []const u8 };

pub const Hardware = struct {
    cpu: Cpu,
    memoryBytes: u64,
    disks: []const Disk,
    interfaces: []const Interface,

    pub fn findDisk(hw: Hardware, device: []const u8) ?usize {
        for (hw.disks, 0..) |disk, index| {
            if (eq(disk.device, device)) return index;
        }
        return null;
    }

    pub fn hasInterface(hw: Hardware, id: []const u8) bool {
        for (hw.interfaces) |interface| {
            if (eq(interface.id, id)) return true;
        }
        return false;
    }
};

pub const Outcome = enum { ok, @"fail-preparing", @"fail-midway" };

pub const Snapshot = struct {
    hardware: Hardware,
    checks: []const disk_rules.DiskCheck,
    timeline: Outcome,
};

pub const Provider = struct {
    context: *const anyopaque,
    readFn: *const fn (*const anyopaque, Allocator, Io) anyerror!Snapshot,

    pub fn read(provider: Provider, a: Allocator, io: Io) !Snapshot {
        return provider.readFn(provider.context, a, io);
    }
};

pub const Fixture = struct {
    path: []const u8,

    const File = struct {
        cpu: Cpu,
        memoryBytes: u64,
        disks: []const wire.Identity,
        interfaces: []const Interface,
        lookups: disk_rules.DiskLookups,
        bootDevice: []const u8,
        timeline: Outcome,
    };

    pub fn provider(fixture: *const Fixture) Provider {
        return .{ .context = fixture, .readFn = read };
    }

    fn read(context: *const anyopaque, a: Allocator, io: Io) !Snapshot {
        const fixture: *const Fixture = @ptrCast(@alignCast(context));
        const bytes = try Io.Dir.cwd().readFileAlloc(io, fixture.path, a, .limited(1024 * 1024));
        const file = try std.json.parseFromSliceLeaky(File, a, bytes, .{ .allocate = .alloc_always });
        const disks = try a.alloc(Disk, file.disks.len);
        const checks = try a.alloc(disk_rules.DiskCheck, file.disks.len);
        var found_boot = false;
        for (file.disks, disks, checks) |disk, *out, *check| {
            const name = std.mem.cutPrefix(u8, disk.device, "/dev/") orelse return error.InvalidFixture;
            check.* = try disk_rules.diskUse(a, name, file.lookups);
            const boot = eq(file.bootDevice, disk.device);
            if (boot and check.refusal == null) return error.InvalidFixture;
            found_boot = found_boot or boot;
            out.* = .{
                .device = disk.device,
                .model = disk.model,
                .serial = disk.serial,
                .sizeBytes = disk.sizeBytes,
                .bootMedium = boot,
            };
        }
        if (!found_boot) return error.InvalidFixture;
        return .{
            .hardware = .{ .cpu = file.cpu, .memoryBytes = file.memoryBytes, .disks = disks, .interfaces = file.interfaces },
            .checks = checks,
            .timeline = file.timeline,
        };
    }
};

pub const Lists = struct {
    keyboards: []const Keyboard,
    time_zones: []const []const u8,
    reserved: std.StringHashMapUnmanaged(void),

    pub fn read(a: Allocator, io: Io, root: []const u8) !Lists {
        var dir = try Io.Dir.cwd().openDir(io, root, .{});
        defer dir.close(io);
        var keyboards: std.ArrayList(Keyboard) = .empty;
        const index = try dir.readFileAlloc(io, "usr/share/vt/keymaps/INDEX.keymaps", a, .limited(1024 * 1024));
        var rows = std.mem.tokenizeScalar(u8, index, '\n');
        while (rows.next()) |row| {
            const filename, const rest = std.mem.cutScalar(u8, row, ':') orelse continue;
            const language, const name = std.mem.cutScalar(u8, rest, ':') orelse continue;
            const id = std.mem.cutSuffix(u8, filename, ".kbd") orelse continue;
            if (!eq(language, "en") and language.len != 0) continue;
            try keyboards.append(a, .{ .id = id, .name = name });
        }
        var zones: std.ArrayList([]const u8) = .empty;
        const table = try dir.readFileAlloc(io, "usr/share/zoneinfo/zone.tab", a, .limited(1024 * 1024));
        rows = std.mem.tokenizeScalar(u8, table, '\n');
        while (rows.next()) |row| {
            if (row[0] == '#') continue;
            var columns = std.mem.splitScalar(u8, row, '\t');
            _ = columns.next();
            _ = columns.next();
            const zone = columns.next() orelse return error.InvalidZoneTable;
            try zones.append(a, zone);
        }
        var reserved: std.StringHashMapUnmanaged(void) = .empty;
        for ([_][]const u8{ "etc/master.passwd", "etc/group" }) |path| {
            const contents = try dir.readFileAlloc(io, path, a, .limited(1024 * 1024));
            rows = std.mem.tokenizeScalar(u8, contents, '\n');
            while (rows.next()) |row| {
                if (row[0] == '#') continue;
                const name, _ = std.mem.cutScalar(u8, row, ':') orelse return error.InvalidAccountList;
                try reserved.put(a, name, {});
            }
        }
        if (keyboards.items.len == 0 or zones.items.len == 0 or reserved.count() == 0) return error.EmptyServiceList;
        return .{ .keyboards = keyboards.items, .time_zones = zones.items, .reserved = reserved };
    }

    pub fn hasKeyboard(lists: Lists, id: []const u8) bool {
        for (lists.keyboards) |keyboard| {
            if (eq(keyboard.id, id)) return true;
        }
        return false;
    }
};
