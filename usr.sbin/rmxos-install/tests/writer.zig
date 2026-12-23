// The writer, install() with all its steps, against a recorder: no command
// runs, no disk is opened, and every file lies below a scratch directory.
const std = @import("std");
const ri = @import("../rmxos-install.zig");
const sys = @import("engine").sys;
const files = @import("unit.zig");
const t = std.testing;
const plan = ri.plan;
const eql = std.mem.eql;

const guid = 1234567890123456789;
const guid_text = "1234567890123456789";
const pool = "rmxsu221";
const disk = "md9999";
const disk_bytes = 16 * 1024 * plan.mib;
const uuid = "01234567-89ab-cdef-0123-456789abcdef";
const clone = pool ++ "/System/Tag-4dbcd5e";

const geom = "0 MD " ++ disk ++ " 17179869184 512\n1 LABEL gpt/old 17179869184 512\n";
const table_label = "=>  40  33554352  gpt/old  GPT  (16G)\n";
const table_disk = "=>  40  33554352  " ++ disk ++ "  GPT  (16G)\n";

// Commands that only read, and those that leave the layout as it is.
const reads = [_][]const u8{
    "/sbin/sysctl ",       "/sbin/gpart show ", "/sbin/gpart list ", "/sbin/zpool status ", "/sbin/zpool get ",
    "/sbin/zfs list ",     "/sbin/zfs get ",    "/sbin/mount -p",    "/sbin/swapctl -l",    "/sbin/mdconfig -l ",
    "/usr/sbin/diskinfo ", "/bin/cp ",
};
const mounts = [_][]const u8{ "/sbin/zfs mount ", "/sbin/mount_msdosfs ", "/sbin/umount ", "/sbin/zpool export " };

fn startsWithAny(line: []const u8, prefixes: []const []const u8) bool {
    for (prefixes) |prefix| if (std.mem.startsWith(u8, line, prefix)) return true;
    return false;
}

const Bench = struct {
    a: std.mem.Allocator,
    top: [:0]const u8,
    altroot: []const u8,
    partitions: usize = 0,
    destroyed: usize = 0,
    calls: std.ArrayList([]const u8) = .empty,

    // A medium with a stream that is its first record only, and a recorder in place.
    fn start(bench: *Bench, a: std.mem.Allocator, stream_guid: u64) !void {
        const top = try files.scratch(a);
        bench.* = .{ .a = a, .top = top, .altroot = try std.fmt.allocPrint(a, "{s}/new", .{top}) };
        var record: [312]u8 = @splat(0);
        std.mem.writeInt(u64, record[8..16], 0x2F5BACBAC, .little);
        std.mem.writeInt(u64, record[40..48], stream_guid, .little);
        const name = "Pool/Update/main@Tag-4dbcd5e";
        @memcpy(record[56..][0..name.len], name);
        try bench.write("medium/full.zfs", &record);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(&record, &digest, .{});
        try bench.write("medium/catalog.json", try std.fmt.allocPrint(a,
            \\{{"format":"rmxos-catalog-v2","updates":[],"full":{{"label":"rmxOS test","build":"Tag-4dbcd5e","snapshot":"Tag-4dbcd5e",
            \\"commit":"4dbcd5ed45964a20f88af19039500ddf7c68fb11","target_guid":"{s}","stream":"full.zfs","sha256":"{s}","size":312}}}}
        , .{ guid_text, &std.fmt.bytesToHex(digest, .lower) }));
        sys.recorder = .{ .context = bench, .runFn = run };
    }

    fn stop(bench: *Bench) void {
        sys.recorder = null;
        files.clear(bench.a, bench.top);
    }

    fn path(bench: *Bench, rel: []const u8) ![:0]const u8 {
        return std.fmt.allocPrintSentinel(bench.a, "{s}/{s}", .{ bench.top, rel }, 0);
    }

    fn write(bench: *Bench, rel: []const u8, bytes: []const u8) !void {
        try sys.replace(bench.a, try bench.path(rel), bytes);
    }

    fn install(bench: *Bench, swap: []const u8) !u8 {
        const medium = try std.fmt.allocPrint(bench.a, "{s}/medium", .{bench.top});
        const o = try ri.parseAlloc(bench.a, &.{ "--disk", disk, "--catalog", medium, "--pool", pool, "--altroot", bench.altroot, "--swap", swap, "--erase" });
        try ri.validate(o);
        return ri.install(.{ .a = bench.a, .root = bench.top, .fixture = true }, o);
    }

    fn run(context: *anyopaque, argv: []const []const u8, _: ?[:0]const u8) !sys.Result {
        const bench: *Bench = @ptrCast(@alignCast(context));
        const line = try std.mem.join(bench.a, " ", argv);
        try bench.calls.append(bench.a, line);
        return .{ .status = 0, .stderr = "", .stdout = try bench.reply(line, argv) };
    }

    // What the writer reads back from its commands.
    fn reply(bench: *Bench, line: []const u8, argv: []const []const u8) ![]const u8 {
        const is = std.mem.startsWith;
        if (eql(u8, line, "/sbin/sysctl -n kern.geom.conftxt")) return geom;
        if (eql(u8, line, "/sbin/sysctl -n hw.physmem")) return "17179869184\n";
        if (eql(u8, line, "/sbin/gpart show -p")) return if (bench.destroyed == 0) table_label ++ "\n" ++ table_disk else table_disk;
        if (is(u8, line, "/sbin/mdconfig ")) return std.fmt.allocPrint(bench.a, disk ++ "\tvnode\t16G\t{s}/disk.img\n", .{bench.top});
        if (is(u8, line, "/usr/sbin/diskinfo ")) return std.fmt.allocPrint(bench.a, "{s} 512 {d} 33554432 0 0\n", .{ argv[1], disk_bytes });
        if (is(u8, line, "/bin/cp ")) {
            try sys.replace(bench.a, try bench.a.dupeZ(u8, argv[2]), try sys.read(bench.a, try bench.a.dupeZ(u8, argv[1])));
            return "";
        }
        if (is(u8, line, "/sbin/gpart destroy ")) bench.destroyed += 1;
        if (is(u8, line, "/sbin/gpart add ")) {
            bench.partitions += 1;
            return std.fmt.allocPrint(bench.a, disk ++ "p{d} added\n", .{bench.partitions});
        }
        if (is(u8, line, "/sbin/gpart list ")) return "Providers:\n2. Name: " ++ disk ++ "p2\n   rawuuid: " ++ uuid ++ "\nConsumers:\n";
        if (is(u8, line, "/sbin/zpool get ")) return std.fmt.allocPrint(bench.a, "{s}\n", .{bench.altroot});
        if (is(u8, line, "/sbin/zfs list ") and std.mem.indexOf(u8, line, " snapshot ") != null)
            return pool ++ "/Update/main@Tag-4dbcd5e\t" ++ guid_text ++ "\n";
        if (is(u8, line, "/sbin/zfs list ")) return pool ++ "\n";
        if (is(u8, line, "/sbin/zfs get ")) return guid_text ++ "\n";
        if (eql(u8, line, "/sbin/zfs mount " ++ clone)) {
            try bench.write("new/usr/share/zoneinfo/UTC", "zone\n");
            try bench.write("new/boot/loader.efi", "loader\n");
        }
        // The new system goes with its pool, and an empty directory is left.
        if (is(u8, line, "/sbin/zpool export ")) {
            const root = try bench.a.dupeZ(u8, bench.altroot);
            try t.expectEqual(0, sys.c.rename(root, try bench.path("exported")));
            try t.expectEqual(0, sys.c.mkdir(root, 0o755));
        }
        return "";
    }

    // What the writer changed, in order, without mounts and the population of Data.
    fn changes(bench: *Bench) ![]const []const u8 {
        const datasync = try std.fmt.allocPrint(bench.a, "{s}/usr/libexec/rmxos-datasync ", .{bench.altroot});
        var out: std.ArrayList([]const u8) = .empty;
        for (bench.calls.items) |line| {
            if (startsWithAny(line, &reads) or startsWithAny(line, &mounts) or std.mem.startsWith(u8, line, datasync)) continue;
            try out.append(bench.a, line);
        }
        return out.items;
    }
};

// The plan's operations as the writer's commands; `receive` is the engine's.
fn expected(a: std.mem.Allocator, altroot: []const u8, swap: plan.SwapRequest) ![]const []const u8 {
    const p = (try plan.make(a, .{
        .memory_bytes = 16 * 1024 * plan.mib,
        .disks = &.{.{ .device = "/dev/" ++ disk, .size_bytes = disk_bytes }},
        .lookups = .{ .geom = geom, .tables = table_label ++ "\n" ++ table_disk, .pools = "", .mounts = "", .swaps = "" },
        .importable = &.{},
        .target = "/dev/" ++ disk,
        .release = .{ .snapshot = "Tag-4dbcd5e", .commit = "4dbcd5ed45964a20f88af19039500ddf7c68fb11", .guid = guid_text, .stream_size = 312 },
        .pool = .{ .name = pool },
        .swap = swap,
    })).plan;
    const zfs_device = if (p.swap == null) "/dev/" ++ disk ++ "p2" else "/dev/" ++ disk ++ "p3";
    var out: std.ArrayList([]const u8) = .empty;
    for (try plan.operations(a, p, altroot)) |op| switch (op) {
        .command => |argv| {
            const words = try a.dupe([]const u8, argv);
            for (words) |*word| if (eql(u8, word.*, plan.zfs_partition)) {
                word.* = zfs_device;
            };
            try out.append(a, try std.mem.join(a, " ", words));
        },
        .wipe => |device| try out.append(a, try std.fmt.allocPrint(a, "wipe {s}", .{if (eql(u8, device, plan.zfs_partition)) zfs_device else device})),
        .newfs_esp => try out.append(a, "/sbin/newfs_msdos -F 32 -c 1 /dev/" ++ disk ++ "p1"),
        .receive => |r| {
            const snapshot = try std.fmt.allocPrint(a, "{s}/Update/main@{s}", .{ p.pool, r.snapshot });
            try out.appendSlice(a, &.{
                "/sbin/zfs create -o canmount=off " ++ pool ++ "/Update",
                "/sbin/zfs create -o mountpoint=none -o canmount=off " ++ pool ++ "/System",
                "/sbin/zfs receive -u -o mountpoint=none -o canmount=off -o readonly=on " ++ pool ++ "/Update/main",
                try std.fmt.allocPrint(a, "/sbin/zfs clone -o mountpoint=/ -o canmount=noauto -o readonly=on {s} {s}", .{ snapshot, r.boot_environment }),
                try std.fmt.allocPrint(a, "/sbin/zfs hold rmxos-head {s}", .{snapshot}),
                try std.fmt.allocPrint(a, "/sbin/zpool set bootfs={s} {s}", .{ r.boot_environment, p.pool }),
            });
        },
    };
    return out.items;
}

fn expectSame(want: []const []const u8, got: []const []const u8) !void {
    for (0..@max(want.len, got.len)) |i|
        try t.expectEqualStrings(if (i < want.len) want[i] else "(nothing more)", if (i < got.len) got[i] else "(nothing more)");
}

test "the writer runs the plan's operations, in their order: two tables, swap of a size" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var bench: Bench = undefined;
    try bench.start(arena.allocator(), guid);
    defer bench.stop();
    try t.expectEqual(0, try bench.install("2g"));
    try expectSame(try expected(bench.a, bench.altroot, .{ .size = "2g" }), try bench.changes());
    try t.expectEqual(2, bench.destroyed);
    try t.expectEqualStrings("/sbin/zpool export " ++ pool, bench.calls.items[bench.calls.items.len - 1]);
}

test "--swap auto gives swap, and none gives none" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    inline for (.{ .{ "auto", plan.SwapRequest.auto, true }, .{ "none", plan.SwapRequest.none, false } }) |case| {
        var bench: Bench = undefined;
        try bench.start(arena.allocator(), guid);
        defer bench.stop();
        try t.expectEqual(0, try bench.install(case[0]));
        const changes = try bench.changes();
        try expectSame(try expected(bench.a, bench.altroot, case[1]), changes);
        // A tenth of 16 GiB, in whole MiB.
        const line = "/sbin/gpart add -a 1m -s 1638m -t freebsd-swap -l " ++ pool ++ "-swap " ++ disk;
        var found = false;
        for (changes) |change| found = found or eql(u8, change, line);
        try t.expectEqual(case[2], found);
        // The name fstab has for the swap stays only without the disk's own one.
        const conf = try bench.path("exported/private/etc/loader.conf");
        try t.expectEqual(case[2], sys.exists(conf));
        if (case[2]) try t.expectEqualStrings("kern.geom.label.disk_ident.enable=\"0\"\n", try sys.read(bench.a, conf));
    }
}

test "an empty alternate root that was there stays, and one the writer made goes" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    for ([_]bool{ true, false }) |there| {
        var bench: Bench = undefined;
        try bench.start(arena.allocator(), guid);
        defer bench.stop();
        const root = try bench.path("new");
        if (there) try t.expectEqual(0, sys.c.mkdir(root, 0o755));
        try t.expectEqual(0, try bench.install("none"));
        try t.expect(sys.exists(try bench.path("exported/boot/loader.efi")));
        try t.expectEqual(there, sys.exists(root));
    }
}

test "a stream whose header names another snapshot changes nothing" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var bench: Bench = undefined;
    try bench.start(arena.allocator(), guid + 1);
    defer bench.stop();
    try t.expectEqual(1, try bench.install("auto"));
    try t.expect(bench.calls.items.len != 0);
    try expectSame(&.{}, try bench.changes());
}
