// The one installer plan. rmxos-installer's Review and the disk rmxos-install
// writes both come from it: one computation from the machine facts, the
// chosen disk and the release on the medium. Plain Zig with no FreeBSD call,
// since the service also runs on macOS arm64.
const std = @import("std");
pub const disk = @import("disk.zig");
const Allocator = std.mem.Allocator;

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub const mib: u64 = 1024 * 1024;
pub const esp_size = "260m";
pub const esp_bytes: u64 = 260 * mib;
pub const alignment_bytes: u64 = mib;
pub const swap_suffix = "-swap";
// Partitions start at 1 MiB (gpart add -a 1m), and the backup GPT takes the
// disk's last sectors, which the 1 MiB alignment rounds to a MiB.
pub const gpt_overhead_bytes: u64 = 2 * mib;
// A disk is too small when the ZFS partition left after the ESP and the swap
// is smaller than twice the full stream's size from the catalog: room for
// the release and one update.
pub const zfs_stream_factor: u64 = 2;
// Automatic pool names, the first free one wins.
pub const pool_names = [_][]const u8{ "Pool", "Pool2", "Pool3" };
// The pool's properties, as the image builder creates its own.
pub const compression = "lz4";
pub const atime = "off";

// Data as the image builder makes it (sealed_compose.ex receive_and_clone).
pub const DataSet = struct { name: []const u8, mountpoint: []const u8, insensitive: bool = false };
pub const data_sets = [_]DataSet{
    .{ .name = "private", .mountpoint = "/private" },
    .{ .name = "Users", .mountpoint = "/Users", .insensitive = true },
    .{ .name = "Library", .mountpoint = "/Library" },
    .{ .name = "local", .mountpoint = "/usr/local" },
};

// Memory clamped to 2-8 GiB, then at most a tenth of the disk, rounded down
// to MiB. Below 20 GiB swap is a tenth of the disk (op-964's decision).
pub fn autoSwapMib(memory: u64, disk_bytes: u64) u64 {
    return @min(std.math.clamp(memory, 2048 * mib, 8192 * mib), disk_bytes / 10) / mib;
}

// The release on the medium: its catalog's full stream.
pub const Release = struct {
    snapshot: []const u8, // Tag-<7 hex> for a build; the boot environment's last name
    commit: ?[]const u8 = null, // 40 lowercase hex digits, when the catalog has it
    guid: []const u8, // the full stream's target GUID, decimal
    stream_size: u64,
};

// The release from a catalog's bytes: format rmxos-catalog-v2 and its full
// stream (softwareupdate/catalog.zig checks the rest when it loads one).
pub fn releaseFromCatalog(a: Allocator, bytes: []const u8) !Release {
    const Full = struct { snapshot: []const u8, commit: ?[]const u8 = null, target_guid: []const u8, size: u64 };
    const Catalog = struct { format: []const u8, full: ?Full = null };
    const c = std.json.parseFromSliceLeaky(Catalog, a, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return error.MalformedCatalog;
    if (!eq(c.format, "rmxos-catalog-v2")) return error.MalformedCatalog;
    const f = c.full orelse return error.NoFullStream;
    // As softwareupdate/catalog.zig checks it: 40 lowercase hex digits.
    if (f.commit) |commit| if (commit.len != 40 or !isHex(commit)) return error.MalformedCatalog;
    return .{ .snapshot = f.snapshot, .commit = f.commit, .guid = f.target_guid, .stream_size = f.size };
}

pub const PoolRequest = union(enum) { auto, name: []const u8 };
// `size` is gpart's text: digits and k, m or g.
pub const SwapRequest = union(enum) { none, auto, size: []const u8 };

pub const Disk = struct { device: []const u8, size_bytes: u64, boot_medium: bool = false };

pub const Input = struct {
    memory_bytes: u64,
    disks: []const Disk,
    lookups: disk.DiskLookups,
    // Every importable pool's name on every disk, the target's own included;
    // null when they could not be read.
    importable: ?[]const []const u8,
    target: []const u8, // "/dev/ada0"
    release: Release,
    pool: PoolRequest = .auto,
    swap: SwapRequest = .auto,
    erase: bool = true,
};

pub const Refusal = struct {
    reason: Reason,
    message: []const u8,
    pub const Reason = enum { unknown_disk, boot_medium, unknown_lookup, disk_in_use, too_small, names_taken, pool_taken, release };
};

pub const Swap = struct { bytes: u64, size: []const u8, label: []const u8 };

pub const Plan = struct {
    device: []const u8,
    name: []const u8, // the disk without /dev/
    disk_bytes: u64,
    erase: bool,
    tables: []const []const u8, // partition tables to destroy, labels first
    swap: ?Swap,
    zfs_bytes: u64, // left for ZFS after the GPT, the ESP and the swap
    pool: []const u8,
    boot_environment: []const u8, // <pool>/System/<snapshot>
    release: Release,
};

pub const Outcome = union(enum) { plan: Plan, refusal: Refusal };

fn refuse(a: Allocator, reason: Refusal.Reason, comptime f: []const u8, args: anytype) !Outcome {
    return .{ .refusal = .{ .reason = reason, .message = try std.fmt.allocPrint(a, f, args) } };
}

// Pool names in `zpool status` or `zpool import` text ("  pool: NAME").
pub fn poolNames(a: Allocator, text: []const u8) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var rows = std.mem.tokenizeScalar(u8, text, '\n');
    while (rows.next()) |row| {
        const rest = std.mem.cutPrefix(u8, std.mem.trimStart(u8, row, " \t"), "pool:") orelse continue;
        const name = std.mem.trim(u8, rest, " \t\r");
        if (name.len != 0) try names.append(a, name);
    }
    return names.items;
}

// gpart's size text (digits and k, m or g) in bytes.
pub fn sizeBytes(text: []const u8) !u64 {
    if (text.len < 2) return error.InvalidSwap;
    const n = std.fmt.parseInt(u64, text[0 .. text.len - 1], 10) catch return error.InvalidSwap;
    const unit: u64 = switch (text[text.len - 1]) {
        'k', 'K' => 1024,
        'm', 'M' => mib,
        'g', 'G' => 1024 * mib,
        else => return error.InvalidSwap,
    };
    return std.math.mul(u64, n, unit) catch error.InvalidSwap;
}

fn isHex(text: []const u8) bool {
    for (text) |ch| if (!std.ascii.isDigit(ch) and !(ch >= 'a' and ch <= 'f')) return false;
    return true;
}

fn taken(names: []const []const u8, name: []const u8) bool {
    for (names) |n| if (eq(n, name)) return true;
    return false;
}

pub fn make(a: Allocator, in: Input) !Outcome {
    const target = for (in.disks) |d| {
        if (eq(d.device, in.target)) break d;
    } else return refuse(a, .unknown_disk, "{s}: no such disk", .{in.target});
    if (target.boot_medium) return refuse(a, .boot_medium, "{s} is the boot medium", .{in.target});
    const name = std.mem.cutPrefix(u8, in.target, "/dev/") orelse in.target;

    const importable = in.importable orelse return refuse(a, .unknown_lookup, "cannot read importable pools", .{});
    const check = try disk.diskUse(a, name, in.lookups);
    if (check.refusal) |why| return refuse(a, if (std.mem.startsWith(u8, why, "cannot read")) .unknown_lookup else .disk_in_use, "{s}", .{why});

    const r = in.release;
    if (r.snapshot.len == 0 or std.mem.indexOfAny(u8, r.snapshot, "/@ \t\n") != null)
        return refuse(a, .release, "the release has no usable snapshot name", .{});
    _ = std.fmt.parseInt(u64, r.guid, 10) catch return refuse(a, .release, "the release GUID is not a decimal number", .{});
    if (r.stream_size == 0) return refuse(a, .release, "the release stream is empty", .{});
    if (r.commit) |commit| {
        if (commit.len != 40 or !isHex(commit)) return refuse(a, .release, "the release commit is not 40 lowercase hex digits", .{});
        if (std.mem.startsWith(u8, r.snapshot, "Tag-") and !eq(r.snapshot[4..], commit[0..@min(7, commit.len)]))
            return refuse(a, .release, "release {s} does not name commit {s}", .{ r.snapshot, commit });
    }

    var names: std.ArrayList([]const u8) = .empty;
    try names.appendSlice(a, try poolNames(a, in.lookups.pools.?));
    try names.appendSlice(a, importable);
    const pool = switch (in.pool) {
        .name => |n| if (taken(names.items, n))
            return refuse(a, .pool_taken, "a pool named {s} is already imported or importable", .{n})
        else
            n,
        .auto => for (pool_names) |n| {
            if (!taken(names.items, n)) break n;
        } else return refuse(a, .names_taken, "pools named Pool, Pool2 and Pool3 already exist", .{}),
    };

    const label = try std.fmt.allocPrint(a, "{s}" ++ swap_suffix, .{pool});
    const swap: ?Swap = switch (in.swap) {
        .none => null,
        .auto => blk: {
            const size = autoSwapMib(in.memory_bytes, target.size_bytes);
            if (size == 0) return refuse(a, .too_small, "disk too small for automatic swap", .{});
            break :blk .{ .bytes = size * mib, .size = try std.fmt.allocPrint(a, "{d}m", .{size}), .label = label };
        },
        .size => |text| .{ .bytes = sizeBytes(text) catch return error.InvalidSwap, .size = text, .label = label },
    };

    const used = gpt_overhead_bytes + esp_bytes + (if (swap) |s| s.bytes else 0);
    const zfs_bytes = if (target.size_bytes > used) target.size_bytes - used else 0;
    const needed = std.math.mul(u64, zfs_stream_factor, r.stream_size) catch std.math.maxInt(u64);
    if (zfs_bytes < needed)
        return refuse(a, .too_small, "disk too small: {d} bytes left for ZFS after the ESP and swap, {d} needed (twice the release stream)", .{ zfs_bytes, needed });

    return .{ .plan = .{
        .device = in.target,
        .name = name,
        .disk_bytes = target.size_bytes,
        .erase = in.erase,
        .tables = check.tables,
        .swap = swap,
        .zfs_bytes = zfs_bytes,
        .pool = pool,
        .boot_environment = try std.fmt.allocPrint(a, "{s}/System/{s}", .{ pool, r.snapshot }),
        .release = r,
    } };
}

// ---- The writer's commands, rendered from the plan -------------------------

pub const Argv = []const []const u8;

pub fn tableDestroy(a: Allocator, table: []const u8) !Argv {
    return a.dupe([]const u8, &.{ "/sbin/gpart", "destroy", "-F", table });
}
pub fn gptCreate(a: Allocator, p: Plan) !Argv {
    return a.dupe([]const u8, &.{ "/sbin/gpart", "create", "-s", "gpt", p.name });
}
pub fn espAdd(a: Allocator, p: Plan) !Argv {
    return a.dupe([]const u8, &.{ "/sbin/gpart", "add", "-a", "1m", "-s", esp_size, "-t", "efi", p.name });
}
pub fn swapAdd(a: Allocator, p: Plan, s: Swap) !Argv {
    return a.dupe([]const u8, &.{ "/sbin/gpart", "add", "-a", "1m", "-s", s.size, "-t", "freebsd-swap", "-l", s.label, p.name });
}
pub fn zfsAdd(a: Allocator, p: Plan) !Argv {
    return a.dupe([]const u8, &.{ "/sbin/gpart", "add", "-a", "1m", "-t", "freebsd-zfs", p.name });
}
// `partition` is the freebsd-zfs partition's device, known once it is added.
pub fn poolCreate(a: Allocator, p: Plan, altroot: []const u8, partition: []const u8) !Argv {
    return a.dupe([]const u8, &.{ "/sbin/zpool", "create", "-R", altroot, "-o", "cachefile=none", "-o", "ashift=12", "-O", "mountpoint=none", "-O", "atime=" ++ atime, "-O", "compression=" ++ compression, p.pool, partition });
}
pub fn dataParent(a: Allocator, p: Plan) !Argv {
    return a.dupe([]const u8, &.{ "/sbin/zfs", "create", "-o", "mountpoint=none", "-o", "canmount=off", try std.fmt.allocPrint(a, "{s}/Data", .{p.pool}) });
}
pub fn dataCreate(a: Allocator, p: Plan, d: DataSet) !Argv {
    const ds = try std.fmt.allocPrint(a, "{s}/Data/{s}", .{ p.pool, d.name });
    const mp = try std.fmt.allocPrint(a, "mountpoint={s}", .{d.mountpoint});
    if (d.insensitive) return a.dupe([]const u8, &.{ "/sbin/zfs", "create", "-o", "canmount=noauto", "-o", mp, "-o", "casesensitivity=insensitive", ds });
    return a.dupe([]const u8, &.{ "/sbin/zfs", "create", "-o", "canmount=noauto", "-o", mp, ds });
}

// The writer's disk operations in order. The ZFS partition's device and the
// alternate root are named by these placeholders until the writer runs.
pub const zfs_partition = "<freebsd-zfs partition>";
pub const Op = union(enum) {
    command: Argv,
    wipe: []const u8, // zero the device's first and last MiB
    newfs_esp, // FAT32 on the ESP the esp command added
    receive: struct { snapshot: []const u8, guid: []const u8, stream_size: u64, commit: ?[]const u8, boot_environment: []const u8 },
};

pub fn operations(a: Allocator, p: Plan, altroot: []const u8) ![]const Op {
    var ops: std.ArrayList(Op) = .empty;
    if (p.erase) {
        for (p.tables) |table| try ops.append(a, .{ .command = try tableDestroy(a, table) });
        try ops.append(a, .{ .wipe = p.device });
    }
    try ops.append(a, .{ .command = try gptCreate(a, p) });
    try ops.append(a, .{ .command = try espAdd(a, p) });
    if (p.swap) |s| try ops.append(a, .{ .command = try swapAdd(a, p, s) });
    try ops.append(a, .{ .command = try zfsAdd(a, p) });
    try ops.append(a, .{ .wipe = zfs_partition });
    try ops.append(a, .newfs_esp);
    try ops.append(a, .{ .command = try poolCreate(a, p, altroot, zfs_partition) });
    try ops.append(a, .{ .receive = .{ .snapshot = p.release.snapshot, .guid = p.release.guid, .stream_size = p.release.stream_size, .commit = p.release.commit, .boot_environment = p.boot_environment } });
    try ops.append(a, .{ .command = try dataParent(a, p) });
    for (data_sets) |d| try ops.append(a, .{ .command = try dataCreate(a, p, d) });
    return ops.items;
}

// ---- The service's Review, projected from the plan --------------------------

// Shapes of installer-schema-0.6.0.json's Layout; null fields are left out.
pub const Partition = struct { type: []const u8, sizeBytes: ?u64 = null, allocation: ?[]const u8 = null };
pub const Dataset = struct { name: []const u8, mountpoint: []const u8, caseSensitivity: ?[]const u8 = null, casePreserving: ?bool = null };
pub const Layout = struct {
    partitionTable: []const u8 = "GPT",
    alignmentBytes: u64 = alignment_bytes,
    partitions: []const Partition,
    pool: struct { name: []const u8, compression: []const u8 = compression, atime: []const u8 = atime },
    bootEnvironment: []const u8,
    dataDatasets: []const Dataset,
};
pub const firmware_action = "Create the firmware's boot entry rmxOS, select it for the next boot, and remove older entries named rmxOS, also those of other disks";
pub const Review = struct {
    layout: Layout,
    destructiveActions: []const []const u8,
    // versions.baseImageCommit: the release's commit, 12 hex digits.
    baseImageCommit: ?[]const u8,
};

// The schema's PoolName and boot environment patterns.
fn poolNameOk(n: []const u8) bool {
    if (n.len == 0 or n.len > 64 or !std.ascii.isAlphabetic(n[0])) return false;
    for (n) |ch| if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "_.-", ch) == null) return false;
    for ([_][]const u8{ "mirror", "raidz", "draid", "spare" }) |r| if (std.mem.startsWith(u8, n, r)) return false;
    return !eq(n, "log");
}
fn releaseNameOk(s: []const u8) bool {
    if (std.mem.cutPrefix(u8, s, "Tag-")) |h| return h.len == 7 and isHex(h);
    const v = std.mem.cutPrefix(u8, s, "Release-v") orelse return false;
    const core, const pre = std.mem.cutScalar(u8, v, '-') orelse .{ v, null };
    var parts = std.mem.splitScalar(u8, core, '.');
    var n: usize = 0;
    while (parts.next()) |part| : (n += 1) {
        if (part.len == 0) return false;
        for (part) |ch| if (!std.ascii.isDigit(ch)) return false;
    }
    if (n != 3) return false;
    if (pre) |p| {
        if (p.len == 0) return false;
        for (p) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '.' and ch != '-') return false;
    }
    return true;
}

pub fn review(a: Allocator, p: Plan) !Review {
    if (!poolNameOk(p.pool) or !releaseNameOk(p.release.snapshot)) return error.ReviewName;
    var parts: std.ArrayList(Partition) = .empty;
    try parts.append(a, .{ .type = "efi", .sizeBytes = esp_bytes });
    if (p.swap) |s| try parts.append(a, .{ .type = "freebsd-swap", .sizeBytes = s.bytes });
    try parts.append(a, .{ .type = "freebsd-zfs", .allocation = "remainder" });
    var sets: std.ArrayList(Dataset) = .empty;
    for (data_sets) |d| try sets.append(a, .{
        .name = try std.fmt.allocPrint(a, "{s}/Data/{s}", .{ p.pool, d.name }),
        .mountpoint = d.mountpoint,
        .caseSensitivity = if (d.insensitive) "insensitive" else null,
        .casePreserving = if (d.insensitive) true else null,
    });
    const short: ?[]const u8 = if (p.release.commit) |c| c[0..12] else null;
    var actions: std.ArrayList([]const u8) = .empty;
    try actions.append(a, try std.fmt.allocPrint(a, "Erase all existing partitions and data on {s}", .{p.device}));
    try actions.append(a, "Write a new GPT partition table");
    try actions.append(a, "Create the EFI partition");
    if (p.swap) |s| try actions.append(a, try std.fmt.allocPrint(a, "Create swap partition {s} of {d} MiB", .{ s.label, s.bytes / mib }));
    try actions.append(a, try std.fmt.allocPrint(a, "Create ZFS pool {s} in the remaining space, with {s} compression and atime {s}", .{ p.pool, compression, atime }));
    try actions.append(a, try std.fmt.allocPrint(a, "Receive {s}{s}{s}{s} and create boot environment {s}", .{ p.release.snapshot, if (short != null) " (commit " else "", short orelse "", if (short != null) ")" else "", p.boot_environment }));
    try actions.append(a, try std.fmt.allocPrint(a, "Create {s}/Data/private, {s}/Data/Users (case-insensitive, case-preserving), {s}/Data/Library and {s}/Data/local", .{ p.pool, p.pool, p.pool, p.pool }));
    try actions.append(a, "Write loader.efi; copy and configure rmxOS");
    // Outside the disk: rmxos-install.zig's firmwareEntry.
    try actions.append(a, firmware_action);
    return .{
        .layout = .{ .partitions = parts.items, .pool = .{ .name = p.pool }, .bootEnvironment = p.boot_environment, .dataDatasets = sets.items },
        .destructiveActions = actions.items,
        .baseImageCommit = short,
    };
}

// ---- Review against the writer's operations ---------------------------------

pub const Field = enum { esp, swap, pool, pool_properties, release, data };

fn option(argv: Argv, flag: []const u8, key: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i + 1 < argv.len) : (i += 1) {
        if (!eq(argv[i], flag)) continue;
        if (std.mem.cutPrefix(u8, argv[i + 1], key)) |v| return v;
    }
    return null;
}
fn gpartAdd(ops: []const Op, kind: []const u8) ?Argv {
    for (ops) |op| switch (op) {
        .command => |argv| if (argv.len > 2 and eq(argv[1], "add") and eq(option(argv, "-t", "") orelse "", kind)) return argv,
        else => {},
    };
    return null;
}

// The first field where the Review and the writer's operations differ, read
// back from each separately (sizes from gpart's text, names from argv); null
// when they agree on the ESP, swap, pool, release identity and Data layout.
pub fn disagreement(a: Allocator, r: Review, ops: []const Op) !?Field {
    const parts = r.layout.partitions;
    // ESP
    const esp = gpartAdd(ops, "efi") orelse return .esp;
    if (parts.len == 0 or !eq(parts[0].type, "efi") or parts[0].sizeBytes != try sizeBytes(option(esp, "-s", "").?)) return .esp;
    // Pool
    const pool_argv = for (ops) |op| switch (op) {
        .command => |argv| if (argv.len > 3 and eq(argv[0], "/sbin/zpool") and eq(argv[1], "create")) break argv,
        else => {},
    } else return .pool;
    if (!eq(pool_argv[pool_argv.len - 2], r.layout.pool.name)) return .pool;
    if (!eq(option(pool_argv, "-O", "compression=") orelse "", r.layout.pool.compression) or
        !eq(option(pool_argv, "-O", "atime=") orelse "", r.layout.pool.atime)) return .pool_properties;
    // Swap: present in both with the same size and the pool's label, or in neither.
    const review_swap: ?u64 = if (parts.len == 3 and eq(parts[1].type, "freebsd-swap")) parts[1].sizeBytes else null;
    if (gpartAdd(ops, "freebsd-swap")) |argv| {
        if (review_swap == null or review_swap.? != try sizeBytes(option(argv, "-s", "").?)) return .swap;
        if (!eq(option(argv, "-l", "").?, try std.fmt.allocPrint(a, "{s}" ++ swap_suffix, .{r.layout.pool.name}))) return .swap;
    } else if (review_swap != null) return .swap;
    // Release: the received snapshot's boot environment and its commit.
    const rec = for (ops) |op| switch (op) {
        .receive => |x| break x,
        else => {},
    } else return .release;
    if (!eq(rec.boot_environment, r.layout.bootEnvironment)) return .release;
    if (!eq(rec.boot_environment, try std.fmt.allocPrint(a, "{s}/System/{s}", .{ pool_argv[pool_argv.len - 2], rec.snapshot }))) return .release;
    const short: ?[]const u8 = if (rec.commit) |c| c[0..12] else null;
    if ((short == null) != (r.baseImageCommit == null)) return .release;
    if (short != null and !eq(short.?, r.baseImageCommit.?)) return .release;
    // Data: each `zfs create ... <pool>/Data/<name>` in order.
    var n: usize = 0;
    for (ops) |op| switch (op) {
        .command => |argv| {
            if (argv.len < 3 or !eq(argv[0], "/sbin/zfs") or !eq(argv[1], "create")) continue;
            const ds = argv[argv.len - 1];
            if (std.mem.endsWith(u8, ds, "/Data")) continue;
            if (n >= r.layout.dataDatasets.len) return .data;
            const want = r.layout.dataDatasets[n];
            const insensitive = eq(option(argv, "-o", "casesensitivity=") orelse "", "insensitive");
            if (!eq(ds, want.name) or !eq(option(argv, "-o", "mountpoint=") orelse "", want.mountpoint) or
                insensitive != (want.caseSensitivity != null and eq(want.caseSensitivity.?, "insensitive")))
                return .data;
            n += 1;
        },
        else => {},
    };
    if (n != r.layout.dataDatasets.len) return .data;
    return null;
}

// ---- Tests -------------------------------------------------------------------

const t = std.testing;
const gib: u64 = 1024 * mib;

// ok.json's machine: ada0 256 GiB target, da0 the boot medium.
const ok_lookups: disk.DiskLookups = .{
    .geom = "0 DISK ada0 274877906944 512\n0 DISK da0 34359738368 512\n1 PART da0p1 272629760 512\n1 PART da0p2 34078720000 512\n2 LABEL gpt/Install-rmxOS 34078720000 512\n",
    .tables = "=> 40 67108784 da0 GPT (32G)\n",
    .pools = "  pool: Install-rmxOS\n    /dev/gpt/Install-rmxOS ONLINE\n",
    .mounts = "Install-rmxOS/ROOT/default / zfs ro 0 0\n",
    .swaps = "",
};
const ok_disks = [_]Disk{
    .{ .device = "/dev/ada0", .size_bytes = 256 * gib },
    .{ .device = "/dev/da0", .size_bytes = 32 * gib, .boot_medium = true },
};
// /Users/me/wip-mach/stage/op723/published/catalog.json's full stream.
const release_4dbcd5e: Release = .{ .snapshot = "Tag-4dbcd5e", .commit = "4dbcd5ed45964a20f88af19039500ddf7c68fb11", .guid = "17252328299317702936", .stream_size = 1417320768 };

fn okInput() Input {
    return .{ .memory_bytes = 16 * gib, .disks = &ok_disks, .lookups = ok_lookups, .importable = &.{}, .target = "/dev/ada0", .release = release_4dbcd5e };
}

// The plan, and its Review checked against the writer's operations.
fn agreed(a: Allocator, in: Input) !Plan {
    const p = (try make(a, in)).plan;
    const r = try review(a, p);
    try t.expectEqual(@as(?Field, null), try disagreement(a, r, try operations(a, p, "/mnt")));
    return p;
}
fn refused(a: Allocator, in: Input) !Refusal {
    return switch (try make(a, in)) {
        .refusal => |r| r,
        .plan => error.TestExpectedRefusal,
    };
}

test "ok: Pool, 8192 MiB swap, the release's boot environment" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const p = try agreed(arena.allocator(), okInput());
    try t.expectEqualStrings("Pool", p.pool);
    try t.expectEqual(@as(u64, 8192 * mib), p.swap.?.bytes);
    try t.expectEqualStrings("Pool-swap", p.swap.?.label);
    try t.expectEqualStrings("Pool/System/Tag-4dbcd5e", p.boot_environment);
}

test "the Review names what changes in the firmware" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const actions = (try review(a, try agreed(a, okInput()))).destructiveActions;
    try t.expectEqualStrings("Create the firmware's boot entry rmxOS, select it for the next boot, and remove older entries named rmxOS, also those of other disks", actions[actions.len - 1]);
}

test "collision: an importable Pool on a second disk gives Pool2 and 8192 MiB swap" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var in = okInput();
    in.importable = &.{"Pool"};
    const p = try agreed(arena.allocator(), in);
    try t.expectEqualStrings("Pool2", p.pool);
    try t.expectEqual(@as(u64, 8192 * mib), p.swap.?.bytes);
    try t.expectEqualStrings("Pool2/System/Tag-4dbcd5e", p.boot_environment);
    const r = try review(arena.allocator(), p);
    try t.expectEqualStrings("Pool2/Data/Users", r.layout.dataDatasets[1].name);
    try t.expectEqualStrings("4dbcd5ed4596", r.baseImageCommit.?);
}

test "an imported pool's name counts as taken, as an importable one does" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var in = okInput();
    in.lookups.pools = "  pool: Pool\n    /dev/ada1p3 ONLINE\n";
    in.importable = &.{"Pool2"};
    try t.expectEqualStrings("Pool3", (try agreed(arena.allocator(), in)).pool);
}

test "a 16 GiB disk: 1638 MiB swap, accepted when the stream fits" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var in = okInput();
    const disks = [_]Disk{ .{ .device = "/dev/ada0", .size_bytes = 16 * gib }, ok_disks[1] };
    in.disks = &disks;
    const p = try agreed(arena.allocator(), in);
    try t.expectEqual(@as(u64, 1638 * mib), p.swap.?.bytes);
    try t.expectEqual(@as(u64, 16 * gib - 2 * mib - 260 * mib - 1638 * mib), p.zfs_bytes);
}

test "all three names taken is refused" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var in = okInput();
    in.importable = &.{ "Pool", "Pool2", "Pool3" };
    try t.expectEqual(Refusal.Reason.names_taken, (try refused(arena.allocator(), in)).reason);
}

test "too small: ZFS left under twice the stream; the boundary byte is accepted" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var in = okInput();
    const small = [_]Disk{ .{ .device = "/dev/ada0", .size_bytes = 3 * gib }, ok_disks[1] };
    in.disks = &small;
    // 3 GiB: swap 307 MiB, ZFS 3221225472 - 2 - 260 - 307 MiB = 2624585728 < 2834641536.
    const r = try refused(a, in);
    try t.expectEqual(Refusal.Reason.too_small, r.reason);
    try t.expectEqualStrings("disk too small: 2624585728 bytes left for ZFS after the ESP and swap, 2834641536 needed (twice the release stream)", r.message);
    // Without swap the ZFS partition is exactly twice the stream: accepted.
    in.swap = .none;
    const exact = [_]Disk{ .{ .device = "/dev/ada0", .size_bytes = 2 * release_4dbcd5e.stream_size + 262 * mib }, ok_disks[1] };
    in.disks = &exact;
    _ = try agreed(a, in);
    const short = [_]Disk{ .{ .device = "/dev/ada0", .size_bytes = exact[0].size_bytes - 1 }, ok_disks[1] };
    in.disks = &short;
    try t.expectEqual(Refusal.Reason.too_small, (try refused(a, in)).reason);
}

test "unknown lookups are refused: importable pools, and each diskUse lookup" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var in = okInput();
    in.importable = null;
    try t.expectEqualStrings("cannot read importable pools", (try refused(a, in)).message);
    inline for (.{ "geom", "tables", "pools", "mounts", "swaps" }) |field| {
        in = okInput();
        @field(in.lookups, field) = null;
        const r = try refused(a, in);
        try t.expectEqual(Refusal.Reason.unknown_lookup, r.reason);
    }
}

test "the boot medium and an unknown disk are refused, each with its own reason" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var in = okInput();
    in.target = "/dev/da0";
    try t.expectEqual(Refusal.Reason.boot_medium, (try refused(arena.allocator(), in)).reason);
    in.target = "/dev/nda9";
    try t.expectEqual(Refusal.Reason.unknown_disk, (try refused(arena.allocator(), in)).reason);
}

test "release: a catalog with and without commit; a tag that names another commit" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const with =
        \\{"format":"rmxos-catalog-v2","lineage":"main","updates":[],"full":{"build":"Tag-4dbcd5e","commit":"4dbcd5ed45964a20f88af19039500ddf7c68fb11",
        \\"label":"Tag-4dbcd5e","sha256":"84968d0a21df62e7c46943877de7bde690852664bd717e4208f8b39e5342e699","size":1417320768,
        \\"snapshot":"Tag-4dbcd5e","stream":"Tag-4dbcd5e.full.zfs","target_guid":"17252328299317702936"}}
    ;
    const r = try releaseFromCatalog(a, with);
    try t.expectEqualDeep(release_4dbcd5e, r);
    const without = try std.mem.replaceOwned(u8, a, with, "\"commit\":\"4dbcd5ed45964a20f88af19039500ddf7c68fb11\",", "");
    const r2 = try releaseFromCatalog(a, without);
    try t.expectEqual(@as(?[]const u8, null), r2.commit);
    // Without a commit the plan stands; the Review has no commit to show.
    var in = okInput();
    in.release = r2;
    const p = try agreed(a, in);
    try t.expectEqual(@as(?[]const u8, null), (try review(a, p)).baseImageCommit);
    in.release.commit = "5148d68aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    try t.expectEqual(Refusal.Reason.release, (try refused(a, in)).reason);
    try t.expectError(error.NoFullStream, releaseFromCatalog(a, "{\"format\":\"rmxos-catalog-v2\",\"updates\":[]}"));
    try t.expectError(error.MalformedCatalog, releaseFromCatalog(a, "{\"format\":\"rmxos-catalog-v1\"}"));
    const short_commit = try std.mem.replaceOwned(u8, a, with, "4dbcd5ed45964a20f88af19039500ddf7c68fb11", "4dbcd5e");
    try t.expectError(error.MalformedCatalog, releaseFromCatalog(a, short_commit));
}

test "the comparison finds each field that differs" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = (try make(a, okInput())).plan;
    const ops = try operations(a, p, "/mnt");
    const good = try review(a, p);
    var r = good;
    r.layout.pool.name = "Pool2";
    try t.expectEqual(@as(?Field, .pool), try disagreement(a, r, ops));
    r = good;
    r.layout.partitions = &.{ good.layout.partitions[0], .{ .type = "freebsd-swap", .sizeBytes = 4096 * mib }, good.layout.partitions[2] };
    try t.expectEqual(@as(?Field, .swap), try disagreement(a, r, ops));
    r = good;
    r.layout.partitions = &.{ good.layout.partitions[0], good.layout.partitions[2] };
    try t.expectEqual(@as(?Field, .swap), try disagreement(a, r, ops));
    r = good;
    r.layout.bootEnvironment = "Pool/System/Tag-5148d68";
    try t.expectEqual(@as(?Field, .release), try disagreement(a, r, ops));
    r = good;
    r.baseImageCommit = "5148d68aaaaa";
    try t.expectEqual(@as(?Field, .release), try disagreement(a, r, ops));
    r = good;
    var sets = try a.dupe(Dataset, good.layout.dataDatasets);
    sets[1].caseSensitivity = null;
    r.layout.dataDatasets = sets;
    try t.expectEqual(@as(?Field, .data), try disagreement(a, r, ops));
    r = good;
    r.layout.dataDatasets = good.layout.dataDatasets[0..3];
    try t.expectEqual(@as(?Field, .data), try disagreement(a, r, ops));
}

test "explicit Pool and no swap render today's gpart, zpool and zfs argv" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var in = okInput();
    in.pool = .{ .name = "Pool" };
    in.swap = .none;
    in.erase = false;
    const p = try agreed(a, in);
    // rmxos-install.zig steps() at f88ce54ea909, with o.pool = "Pool", disk ada0, altroot /mnt.
    const want = [_][]const []const u8{
        &.{ "/sbin/gpart", "create", "-s", "gpt", "ada0" },
        &.{ "/sbin/gpart", "add", "-a", "1m", "-s", "260m", "-t", "efi", "ada0" },
        &.{ "/sbin/gpart", "add", "-a", "1m", "-t", "freebsd-zfs", "ada0" },
        &.{ "/sbin/zpool", "create", "-R", "/mnt", "-o", "cachefile=none", "-o", "ashift=12", "-O", "mountpoint=none", "-O", "atime=off", "-O", "compression=lz4", "Pool", "/dev/ada0p2" },
        &.{ "/sbin/zfs", "create", "-o", "mountpoint=none", "-o", "canmount=off", "Pool/Data" },
        &.{ "/sbin/zfs", "create", "-o", "canmount=noauto", "-o", "mountpoint=/private", "Pool/Data/private" },
        &.{ "/sbin/zfs", "create", "-o", "canmount=noauto", "-o", "mountpoint=/Users", "-o", "casesensitivity=insensitive", "Pool/Data/Users" },
        &.{ "/sbin/zfs", "create", "-o", "canmount=noauto", "-o", "mountpoint=/Library", "Pool/Data/Library" },
        &.{ "/sbin/zfs", "create", "-o", "canmount=noauto", "-o", "mountpoint=/usr/local", "Pool/Data/local" },
    };
    const got = [_]Argv{
        try gptCreate(a, p),                         try espAdd(a, p),                   try zfsAdd(a, p),
        try poolCreate(a, p, "/mnt", "/dev/ada0p2"), try dataParent(a, p),               try dataCreate(a, p, data_sets[0]),
        try dataCreate(a, p, data_sets[1]),          try dataCreate(a, p, data_sets[2]), try dataCreate(a, p, data_sets[3]),
    };
    for (want, got) |w, g| try t.expectEqualDeep(w, g);
    // With swap auto the swap command is today's, size from autoSwapMib.
    in.swap = .auto;
    const q = (try make(a, in)).plan;
    try t.expectEqualDeep(@as([]const []const u8, &.{ "/sbin/gpart", "add", "-a", "1m", "-s", "8192m", "-t", "freebsd-swap", "-l", "Pool-swap", "ada0" }), try swapAdd(a, q, q.swap.?));
}

test "the operations in order, with two tables and swap" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var in = okInput();
    in.lookups.geom = "0 DISK ada0 274877906944 512\n1 LABEL gpt/old 274877906944 512\n";
    in.lookups.tables = "=> 40 2008 ada0 GPT (256G)\n\n=> 40 2008 gpt/old GPT (256G)\n";
    const ops = try operations(a, (try make(a, in)).plan, "/mnt");
    const want = [_]Op{
        .{ .command = &.{ "/sbin/gpart", "destroy", "-F", "gpt/old" } },
        .{ .command = &.{ "/sbin/gpart", "destroy", "-F", "ada0" } },
        .{ .wipe = "/dev/ada0" },
        .{ .command = &.{ "/sbin/gpart", "create", "-s", "gpt", "ada0" } },
        .{ .command = &.{ "/sbin/gpart", "add", "-a", "1m", "-s", "260m", "-t", "efi", "ada0" } },
        .{ .command = &.{ "/sbin/gpart", "add", "-a", "1m", "-s", "8192m", "-t", "freebsd-swap", "-l", "Pool-swap", "ada0" } },
        .{ .command = &.{ "/sbin/gpart", "add", "-a", "1m", "-t", "freebsd-zfs", "ada0" } },
        .{ .wipe = zfs_partition },
        .newfs_esp,
        .{ .command = &.{ "/sbin/zpool", "create", "-R", "/mnt", "-o", "cachefile=none", "-o", "ashift=12", "-O", "mountpoint=none", "-O", "atime=off", "-O", "compression=lz4", "Pool", zfs_partition } },
        .{ .receive = .{ .snapshot = "Tag-4dbcd5e", .guid = "17252328299317702936", .stream_size = 1417320768, .commit = "4dbcd5ed45964a20f88af19039500ddf7c68fb11", .boot_environment = "Pool/System/Tag-4dbcd5e" } },
        .{ .command = &.{ "/sbin/zfs", "create", "-o", "mountpoint=none", "-o", "canmount=off", "Pool/Data" } },
        .{ .command = &.{ "/sbin/zfs", "create", "-o", "canmount=noauto", "-o", "mountpoint=/private", "Pool/Data/private" } },
        .{ .command = &.{ "/sbin/zfs", "create", "-o", "canmount=noauto", "-o", "mountpoint=/Users", "-o", "casesensitivity=insensitive", "Pool/Data/Users" } },
        .{ .command = &.{ "/sbin/zfs", "create", "-o", "canmount=noauto", "-o", "mountpoint=/Library", "Pool/Data/Library" } },
        .{ .command = &.{ "/sbin/zfs", "create", "-o", "canmount=noauto", "-o", "mountpoint=/usr/local", "Pool/Data/local" } },
    };
    try t.expectEqual(want.len, ops.len);
    for (want, ops) |w, got| try t.expectEqualDeep(w, got);
    in.erase = false;
    try t.expectEqualDeep(want[3], (try operations(a, (try make(a, in)).plan, "/mnt"))[0]);
}

test "explicit pool names: refused when imported or importable; explicit swap sizes" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var in = okInput();
    in.pool = .{ .name = "Install-rmxOS" };
    try t.expectEqual(Refusal.Reason.pool_taken, (try refused(a, in)).reason);
    in.pool = .{ .name = "rmxsu964" };
    in.importable = &.{"rmxsu964"};
    try t.expectEqual(Refusal.Reason.pool_taken, (try refused(a, in)).reason);
    in.importable = &.{};
    in.swap = .{ .size = "2g" };
    const p = try agreed(a, in);
    try t.expectEqual(@as(u64, 2048 * mib), p.swap.?.bytes);
    try t.expectEqualStrings("2g", p.swap.?.size);
    try t.expectEqualStrings("rmxsu964-swap", p.swap.?.label);
}

test "autoSwapMib at op-952's 72 points (stage/op952/swap-difference.tsv)" {
    const mems = [_]u64{ 1, 2, 4, 8, 16, 32 };
    const disks_mib = [_]u64{ 8192, 10240, 12288, 16384, 19456, 20479, 20480, 21504, 32768, 65536, 131072, 262144 };
    // Rows of the table, memory-major: the value for memory 1, 2, 4 and 8 GiB
    // is the same for 16 and 32 GiB except where the memory term is smaller.
    const want = [_][12]u64{
        .{ 819, 1024, 1228, 1638, 1945, 2047, 2048, 2048, 2048, 2048, 2048, 2048 },
        .{ 819, 1024, 1228, 1638, 1945, 2047, 2048, 2048, 2048, 2048, 2048, 2048 },
        .{ 819, 1024, 1228, 1638, 1945, 2047, 2048, 2150, 3276, 4096, 4096, 4096 },
        .{ 819, 1024, 1228, 1638, 1945, 2047, 2048, 2150, 3276, 6553, 8192, 8192 },
        .{ 819, 1024, 1228, 1638, 1945, 2047, 2048, 2150, 3276, 6553, 8192, 8192 },
        .{ 819, 1024, 1228, 1638, 1945, 2047, 2048, 2150, 3276, 6553, 8192, 8192 },
    };
    for (mems, want) |m, row| for (disks_mib, row) |d, w| try t.expectEqual(w, autoSwapMib(m * gib, d * mib));
}

test "pool names from zpool status and zpool import text" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const names = try poolNames(arena.allocator(), "  pool: Install-rmxOS\n state: ONLINE\n   pool: Pool2\nconfig:\n");
    try t.expectEqual(@as(usize, 2), names.len);
    try t.expectEqualStrings("Pool2", names[1]);
}
