// rmxos-install(8): write a whole fresh disk in the shape every update leaves.
// GPT with an ESP, optional swap and one ZFS partition; the pool as the image
// builder creates its own; softwareupdate's engine receives the full stream,
// clones, holds rmxos-head and sets bootfs; then Data, its seeds and the ESP.
// UEFI only. Runs as root; RMXOS_SU_FIXTURE confines a host run to md disks
// backed below that directory and rmxsu pools.
const std = @import("std");
const owner = @import("owner.zig");
const engine = @import("engine");
const sys = engine.sys;
const catalog = engine.catalog;
const Ctx = sys.Ctx;
const dirent = @cImport(@cInclude("dirent.h"));
pub const Profile = @import("profile.zig").Profile;

pub const usage =
    \\usage: rmxos-install --disk DISK --catalog DIR|URL [--profile disk|live|vm|plan]
    \\                     [--profile-file FILE] [--console LIST] [--owner now|later]
    \\                     [--hostname NAME --user NAME --key FILE] [--pool NAME] [--altroot DIR]
    \\                     [--swap SIZE|auto|none] [--zone NAME] [--erase]
    \\
;

pub const Options = struct {
    disk: []const u8 = "",
    catalog: []const u8 = "",
    hostname: []const u8 = "",
    user: []const u8 = "",
    key: []const u8 = "",
    console: []const u8 = "",
    pool: []const u8 = "Pool",
    altroot: []const u8 = "/mnt",
    swap: ?[]const u8 = null,
    zone: []const u8 = "UTC",
    erase: bool = false,
    profile: Profile = .{ .text = "" },
    owner_now: bool = false,
};

const esp_size = "260m";
const swap_suffix = "-swap";
// Data as the image builder makes it (sealed_compose.ex receive_and_clone).
pub const data_sets = [_]struct { name: []const u8, mountpoint: []const u8, insensitive: bool = false }{
    .{ .name = "private", .mountpoint = "/private" },
    .{ .name = "Users", .mountpoint = "/Users", .insensitive = true },
    .{ .name = "Library", .mountpoint = "/Library" },
    .{ .name = "local", .mountpoint = "/usr/local" },
};
const consoles = [_][]const u8{ "comconsole", "efi", "vidconsole", "nullconsole", "spinconsole" };

const value_options = [_][]const u8{ "--disk", "--catalog", "--hostname", "--user", "--key", "--console", "--pool", "--altroot", "--zone", "--swap", "--profile", "--profile-file", "--owner" };

pub fn parse(args: []const []const u8) !Options {
    return parseAlloc(std.heap.page_allocator, args);
}
pub fn parseAlloc(a: std.mem.Allocator, args: []const []const u8) !Options {
    var p = try Profile.builtin("disk");
    var selected = false;
    var profile_at: usize = 0;
    while (profile_at < args.len) : (profile_at += 1) {
        if (eq(args[profile_at], "--erase")) continue;
        if (profile_at + 1 == args.len) return error.Usage;
        if (eq(args[profile_at], "--profile") or eq(args[profile_at], "--profile-file")) {
            if (selected) return error.Usage;
            selected = true;
            p = if (eq(args[profile_at], "--profile")) try Profile.builtin(args[profile_at + 1]) else try Profile.parse(sys.read(a, try a.dupeZ(u8, args[profile_at + 1])) catch return error.InvalidProfile);
        }
        profile_at += 1;
    }
    // A profile with an unknown console is refused even if an option overrides it.
    if (!consoleList(p.console)) return error.InvalidConsole;
    var o = Options{ .pool = p.pool, .console = p.console, .swap = p.swap, .owner_now = p.owner_now, .profile = p };
    var seen = [_]bool{false} ** (value_options.len + 1);
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const x = args[i];
        if (eq(x, "--erase")) {
            if (seen[value_options.len]) return error.Usage;
            seen[value_options.len] = true;
            o.erase = true;
            continue;
        }
        const k = for (value_options, 0..) |name, n| {
            if (eq(x, name)) break n;
        } else return error.Usage;
        if (seen[k] or i + 1 == args.len) return error.Usage;
        seen[k] = true;
        i += 1;
        const v = args[i];
        switch (k) {
            0 => o.disk = v,
            1 => o.catalog = v,
            2 => o.hostname = v,
            3 => o.user = v,
            4 => o.key = v,
            5 => o.console = v,
            6 => o.pool = v,
            7 => o.altroot = v,
            8 => o.zone = v,
            9 => o.swap = if (eq(v, "none")) null else v,
            10, 11 => {},
            12 => {
                if (!eq(v, "now") and !eq(v, "later")) return error.Usage;
                o.owner_now = eq(v, "now");
            },
            else => unreachable,
        }
    }
    for ([_][]const u8{ o.disk, o.catalog }) |v| if (v.len == 0) return error.Usage;
    if (seen[2] != seen[3] or seen[3] != seen[4]) return error.Usage;
    if (seen[2] and (o.hostname.len == 0 or o.user.len == 0 or o.key.len == 0)) return error.Usage;
    try owner.optionSet(o.hostname, o.user, o.key);
    if (seen[2]) {
        if (seen[12] and !o.owner_now) return error.Usage;
        o.owner_now = true;
    }
    if (o.owner_now and o.hostname.len == 0) return error.Usage;
    return o;
}
fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

// Every check that needs no command and no write.
pub fn validate(o: Options) !void {
    if (!wholeDisk(diskName(o.disk))) return error.InvalidDisk;
    try owner.optionSet(o.hostname, o.user, o.key);
    if (o.hostname.len != 0) {
        if (!hostname(o.hostname)) return error.InvalidHostname;
        if (!userName(o.user)) return error.InvalidUser;
    }
    if (!consoleList(o.console)) return error.InvalidConsole;
    if (o.pool.len == 0 or o.pool.len > 64 or !std.ascii.isAlphabetic(o.pool[0])) return error.InvalidPool;
    for (o.pool) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-' and ch != '.') return error.InvalidPool;
    for ([_][]const u8{ "mirror", "raidz", "draid", "spare" }) |reserved|
        if (std.mem.startsWith(u8, o.pool, reserved)) return error.InvalidPool;
    if (eq(o.pool, "log")) return error.InvalidPool;
    if (o.altroot.len < 2 or o.altroot[0] != '/' or std.mem.trimEnd(u8, o.altroot, "/").len == 0 or std.mem.indexOf(u8, o.altroot, "..") != null) return error.InvalidAltroot;
    if (o.zone.len == 0 or o.zone[0] == '/' or std.mem.indexOf(u8, o.zone, "..") != null) return error.InvalidZone;
    for (o.zone) |ch| if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "/_+-", ch) == null) return error.InvalidZone;
    if (o.swap) |s| {
        // GPT stores at most 36 UTF-16 units; pool names are ASCII.
        if (o.pool.len + swap_suffix.len > 36) return error.InvalidSwapLabel;
        if (eq(s, "auto")) return;
        if (s.len < 2) return error.InvalidSwap;
        for (s[0 .. s.len - 1]) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidSwap;
        if (std.mem.indexOfScalar(u8, "kmgKMG", s[s.len - 1]) == null) return error.InvalidSwap;
        if (std.mem.trim(u8, s[0 .. s.len - 1], "0").len == 0) return error.InvalidSwap;
    }
}
pub fn diskName(d: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, d, "/dev/")) d[5..] else d;
}
// A whole disk (md0, ada0, nda1, vtbd0), never a partition or label.
fn wholeDisk(d: []const u8) bool {
    var i: usize = 0;
    while (i < d.len and std.ascii.isLower(d[i])) i += 1;
    if (i == 0 or i == d.len) return false;
    for (d[i..]) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}
pub const hostname = owner.hostname;
pub const userName = owner.userName;
fn consoleList(text: []const u8) bool {
    var parts = std.mem.splitScalar(u8, text, ',');
    while (parts.next()) |p| {
        var known = false;
        for (consoles) |k| known = known or eq(p, k);
        if (!known) return false;
    }
    return true;
}
// One OpenSSH public key line.
pub const publicKey = owner.publicKey;
// The ESP's loader.env: the machine's console lines and nothing else.
pub fn loaderEnv(a: std.mem.Allocator, console: []const u8) ![]const u8 {
    const serial = std.mem.indexOf(u8, console, "comconsole") != null;
    return std.fmt.allocPrint(a, "console={s}\n{s}", .{ console, if (serial) "comconsole_speed=115200\n" else "" });
}
// rc.conf: the template's lines, ours replacing any of the same name.
pub const rcConf = owner.rcConf;
pub const macDoRule = owner.macDoRule;

const Run = struct {
    ctx: Ctx,
    o: Options,
    disk: []const u8,
    tables: []const []const u8,
    made: std.ArrayList([]const u8) = .empty,
    esp: []const u8 = "",
    swap_uuid: ?[]const u8 = null,
    pool_created: bool = false,
    esp_mounted: ?[]const u8 = null,
    esp_dir: ?[:0]const u8 = null,
    firmware_check: FirmwarePreflight,
    firmware: []const u8 = "",

    fn did(self: *Run, comptime f: []const u8, args: anytype) !void {
        try self.made.append(self.ctx.a, try self.ctx.fmt(f, args));
    }
    fn cmd(self: *Run, argv: []const []const u8) ![]const u8 {
        return sys.capture(self.ctx, argv);
    }
    fn at(self: *Run, p: []const u8) ![:0]const u8 {
        return std.fmt.allocPrintSentinel(self.ctx.a, "{s}{s}", .{ std.mem.trimEnd(u8, self.o.altroot, "/"), p }, 0);
    }
};

pub fn main(init: std.process.Init.Minimal) u8 {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ctx = Ctx.init(a);
    const argv = init.args.toSlice(a) catch return 1;
    const o = parseAlloc(a, argv[1..]) catch |err| {
        sys.writeAll(2, usage) catch {};
        sys.writeAll(2, std.fmt.allocPrint(a, "rmxos-install: {s}; nothing written\n", .{@errorName(err)}) catch return 1) catch {};
        return 2;
    };
    validate(o) catch |err| return refuse(ctx, "{s}; nothing written", .{@errorName(err)});
    return install(ctx, o) catch |err| refuse(ctx, "{s}{s}{s}; nothing written", .{ @errorName(err), if (sys.failure.len > 0) ": " else "", sys.failure });
}
fn refuse(ctx: Ctx, comptime f: []const u8, args: anytype) u8 {
    sys.writeAll(2, std.fmt.allocPrint(ctx.a, "rmxos-install: " ++ f ++ "\n", args) catch return 1) catch {};
    return 1;
}

fn install(ctx: Ctx, requested: Options) !u8 {
    var o = requested;
    // Refusals before any write.
    const firmware = try firmwarePreflight(ctx, o.profile, FirmwareExec{ .ctx = ctx });
    if (firmware == .refusal) return refuse(ctx, "{s}", .{firmware.refusal});
    const key = if (o.key.len == 0) "" else publicKey(sys.read(ctx.a, try ctx.z(o.key)) catch return refuse(ctx, "{s}: unreadable; nothing written", .{o.key})) catch
        return refuse(ctx, "{s}: not one OpenSSH public key line; nothing written", .{o.key});
    const loaded = catalog.load(ctx, o.catalog, false) catch |err| return refuse(ctx, "catalog {s}: {s}; nothing written", .{ o.catalog, @errorName(err) });
    const full = loaded.catalog.full orelse return refuse(ctx, "catalog {s} has no full stream; nothing written", .{o.catalog});
    const disk = diskName(o.disk);
    const checked = try diskRefusal(ctx, o, disk);
    if (checked.refusal) |why| return refuse(ctx, "{s}: {s}; nothing written", .{ disk, why });
    const pools = sys.capture(ctx, &.{ "/sbin/zpool", "list", "-H", "-o", "name" }) catch
        return refuse(ctx, "cannot read imported pool names; nothing written", .{});
    var names = std.mem.tokenizeAny(u8, pools, " \t\r\n");
    while (names.next()) |n| if (eq(n, o.pool)) return refuse(ctx, "a pool named {s} is already imported; nothing written", .{o.pool});
    if (ctx.fixture and !std.mem.startsWith(u8, o.pool, "rmxsu")) return refuse(ctx, "{s}: a host run acts only on rmxsu pools; nothing written", .{o.pool});
    if (ctx.fixture and !std.mem.startsWith(u8, o.altroot, try ctx.fmt("{s}/", .{ctx.root}))) return refuse(ctx, "{s}: a host run's alternate root lies below {s}; nothing written", .{ o.altroot, ctx.root });
    if (!emptyOrAbsent(try ctx.z(o.altroot))) return refuse(ctx, "{s} is not an empty directory; nothing written", .{o.altroot});
    const stream = (try engine.verifiedStreamFile(ctx, full.update(), loaded.source)) orelse
        return refuse(ctx, "full stream verification failed; nothing written", .{});
    if (try engine.verifiedStreamHeader(ctx, full.update(), stream, "0") == null)
        return refuse(ctx, "full stream verification failed; nothing written", .{});

    if (o.swap) |swap| {
        if (eq(swap, "auto")) {
            const memory = try sys.capture(ctx, &.{ "/sbin/sysctl", "-n", "hw.physmem" });
            const size = autoSwapMib(try std.fmt.parseInt(u64, sys.trim(memory), 10), try mediaSize(ctx, try ctx.fmt("/dev/{s}", .{disk})));
            if (size == 0) return refuse(ctx, "disk too small for automatic swap; nothing written", .{});
            o.swap = try ctx.fmt("{d}m", .{size});
        }
    }
    var r = Run{ .ctx = ctx, .o = o, .disk = disk, .tables = checked.tables, .firmware_check = firmware };
    const clone = try ctx.fmt("{s}/System/{s}", .{ o.pool, full.snapshot });
    steps(&r, key, loaded.source, loaded.catalog.lineage, full, clone) catch |err| {
        const cause = sys.failure;
        settle(&r);
        // Stay in the partial-write failure path even if formatting runs out
        // of memory; the outer catch is only for pre-write refusals.
        const list = std.mem.join(ctx.a, ", ", r.made.items) catch "unavailable";
        return refuse(ctx, "{s}{s}{s}; made: {s}; left on {s} (rerun with --erase)", .{ @errorName(err), if (cause.len > 0) ": " else "", cause, if (list.len > 0) list else "nothing", disk });
    };
    const summary = installSummary(ctx.a, o, full.label, disk, clone, r.firmware) catch return 0;
    sys.writeAll(1, summary) catch {};
    return 0;
}

pub fn installSummary(a: std.mem.Allocator, o: Options, label: []const u8, disk: []const u8, clone: []const u8, firmware: []const u8) ![]const u8 {
    const owner_text = if (o.user.len == 0) "no first user yet" else "first user ";
    return std.fmt.allocPrint(a, "Installed {s} on {s}: pool {s} boots {s}; {s}{s}; console {s}; {s}.\n", .{ label, disk, o.pool, clone, owner_text, o.user, o.console, firmware });
}

// A new directory below the context's /tmp, as softwareupdate mounts the ESP:
// the running root may be read-only (a live medium's sealed root), and the
// alternate root's parent need not be writable.
pub fn espMount(ctx: Ctx) ![:0]const u8 {
    try sys.mkdirs(ctx.a, try ctx.path("/tmp"));
    const dir = try ctx.a.dupeZ(u8, try ctx.path("/tmp/rmxos-install-esp-XXXXXX"));
    if (sys.c.mkdtemp(dir.ptr) == null) return error.EspMountPoint;
    return dir;
}
fn emptyOrAbsent(p: [:0]const u8) bool {
    const dir = dirent.opendir(p) orelse return !sys.exists(p);
    defer _ = dirent.closedir(dir);
    while (dirent.readdir(dir)) |ent| {
        const name = std.mem.span(@as([*:0]const u8, @ptrCast(&ent.*.d_name)));
        if (!eq(name, ".") and !eq(name, "..")) return false;
    }
    return true;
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
fn diskProviders(a: std.mem.Allocator, disk: []const u8, text: []const u8) ![]const Provider {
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

fn partitionTables(a: std.mem.Allocator, text: []const u8) ![]const []const u8 {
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

fn hasProvider(names: []const []const u8, provider: []const u8) bool {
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

fn diskRefusal(ctx: Ctx, o: Options, disk: []const u8) !DiskCheck {
    const dev = try ctx.fmt("/dev/{s}", .{disk});
    if (!sys.exists(try ctx.z(dev))) return .{ .refusal = "no such disk" };
    if (ctx.fixture) {
        if (!std.mem.startsWith(u8, disk, "md")) return .{ .refusal = "a host run writes only md disks" };
        const list = sys.capture(ctx, &.{ "/sbin/mdconfig", "-l", "-v", "-u", disk[2..] }) catch return .{ .refusal = "cannot read attached md" };
        // md0  vnode  8192M  /path/disk.img  <label>
        var cols = std.mem.tokenizeAny(u8, list, " \t\r\n");
        for (0..3) |_| _ = cols.next();
        const backing = cols.next() orelse "";
        if (!std.mem.startsWith(u8, backing, try ctx.fmt("{s}/", .{ctx.root}))) return .{ .refusal = "a host run writes only an md backed below its fixture directory" };
    }
    const checked = try diskUse(ctx.a, disk, .{
        .geom = sys.capture(ctx, &.{ "/sbin/sysctl", "-n", "kern.geom.conftxt" }) catch null,
        .tables = sys.capture(ctx, &.{ "/sbin/gpart", "show", "-p" }) catch null,
        .pools = sys.capture(ctx, &.{ "/sbin/zpool", "status", "-P" }) catch null,
        .mounts = sys.capture(ctx, &.{ "/sbin/mount", "-p" }) catch null,
        .swaps = sys.capture(ctx, &.{ "/sbin/swapctl", "-l" }) catch null,
    });
    if (checked.refusal != null) return checked;
    if (!o.erase) {
        if (checked.has_table) return .{ .refusal = "holds a partition table (--erase to overwrite it)" };
        if (!try zeroEnds(ctx, dev)) return .{ .refusal = "is not empty (--erase to overwrite it)" };
    }
    return checked;
}
fn hasWord(text: []const u8, word: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (words.next()) |w| if (eq(w, word)) return true;
    return false;
}

const mib = 1024 * 1024;
pub fn autoSwapMib(memory: u64, disk: u64) u64 {
    return @min(std.math.clamp(memory, 2048 * mib, 8192 * mib), disk / 10) / mib;
}

fn mediaSize(ctx: Ctx, dev: []const u8) !u64 {
    const text = try sys.capture(ctx, &.{ "/usr/sbin/diskinfo", dev });
    var cols = std.mem.tokenizeAny(u8, text, " \t\r\n");
    _ = cols.next();
    _ = cols.next();
    return std.fmt.parseInt(u64, cols.next() orelse return error.DiskInfo, 10);
}
// True when the first and last MiB of `dev` read as zeros.
fn zeroEnds(ctx: Ctx, dev: []const u8) !bool {
    const size = try mediaSize(ctx, dev);
    const fd = sys.c.open(try ctx.z(dev), sys.c.O_RDONLY);
    if (fd < 0) return error.OpenDisk;
    defer _ = sys.c.close(fd);
    const buf = try ctx.a.alloc(u8, mib);
    for ([_]u64{ 0, if (size > mib) size - mib else 0 }) |off| {
        const n = sys.c.pread(fd, buf.ptr, buf.len, @intCast(off));
        if (n < 0) return error.ReadDisk;
        for (buf[0..@intCast(n)]) |b| if (b != 0) return false;
    }
    return true;
}
// Zero the first and last MiB: no partition table or pool label survives.
fn wipeEnds(ctx: Ctx, dev: []const u8) !void {
    const size = try mediaSize(ctx, dev);
    const fd = sys.c.open(try ctx.z(dev), sys.c.O_WRONLY);
    if (fd < 0) return error.OpenDisk;
    defer _ = sys.c.close(fd);
    const buf = try ctx.a.alloc(u8, mib);
    @memset(buf, 0);
    for ([_]u64{ 0, if (size > mib) size - mib else 0 }) |off| {
        if (sys.c.pwrite(fd, buf.ptr, @min(buf.len, size), @intCast(off)) < 0) return error.WipeDisk;
    }
}

fn steps(r: *Run, key: []const u8, source: []const u8, lineage: []const u8, full: catalog.Full, clone: []const u8) !void {
    const ctx = r.ctx;
    const o = r.o;
    const disk = r.disk;
    const swap_label = if (o.swap != null) try ctx.fmt("{s}" ++ swap_suffix, .{o.pool}) else "";
    if (o.erase) {
        for (r.tables, 0..) |table, i| {
            if (i != 0) {
                // A previous destroy may also have removed another view of
                // the same GPT.
                const remaining = try partitionTables(ctx.a, try r.cmd(&.{ "/sbin/gpart", "show", "-p" }));
                if (!hasProvider(remaining, table)) continue;
            }
            _ = try r.cmd(&.{ "/sbin/gpart", "destroy", "-F", table });
        }
        try wipeEnds(ctx, try ctx.fmt("/dev/{s}", .{disk}));
        try r.did("erased {s}", .{disk});
    }
    // GPT, the ESP, optional swap and one ZFS partition. UEFI only.
    _ = try r.cmd(&.{ "/sbin/gpart", "create", "-s", "gpt", disk });
    try r.did("GPT on {s}", .{disk});
    const esp = try added(ctx, try r.cmd(&.{ "/sbin/gpart", "add", "-a", "1m", "-s", esp_size, "-t", "efi", disk }));
    r.esp = esp;
    try r.did("ESP {s}", .{esp});
    if (o.swap) |size| {
        const swap = try added(ctx, try r.cmd(&.{ "/sbin/gpart", "add", "-a", "1m", "-s", size, "-t", "freebsd-swap", "-l", swap_label, disk }));
        try r.did("swap {s}", .{swap});
        r.swap_uuid = try partitionUuid(try r.cmd(&.{ "/sbin/gpart", "list", disk }), swap);
    }
    const part = try added(ctx, try r.cmd(&.{ "/sbin/gpart", "add", "-a", "1m", "-t", "freebsd-zfs", disk }));
    try r.did("ZFS partition {s}", .{part});
    try wipeEnds(ctx, try ctx.fmt("/dev/{s}", .{part}));
    _ = try r.cmd(&.{ "/sbin/newfs_msdos", "-F", "32", "-c", "1", try ctx.fmt("/dev/{s}", .{esp}) });
    try r.did("FAT32 filesystem on ESP {s}", .{esp});

    // The pool as the image builder creates its own.
    try sys.mkdirs(ctx.a, o.altroot);
    _ = try r.cmd(&.{ "/sbin/zpool", "create", "-R", o.altroot, "-o", "cachefile=none", "-o", "ashift=12", "-O", "mountpoint=none", "-O", "atime=off", "-O", "compression=lz4", o.pool, try ctx.fmt("/dev/{s}", .{part}) });
    r.pool_created = true;
    try r.did("pool {s}", .{o.pool});

    // One engine: receive, clone, hold rmxos-head and bootfs.
    const env = try engine.open(ctx, .{ .pool = .{ .name = o.pool, .altroot = o.altroot } });
    if (try engine.installTarget(ctx, env, full.update(), source, lineage) != 0) {
        sys.failure = "the engine's install refused (its line above)";
        return error.EngineInstall;
    }
    try r.did("boot environment {s} (bootfs)", .{clone});

    // Data as the image builder makes it, populated from the base's template.
    _ = try r.cmd(&.{ "/sbin/zfs", "mount", clone });
    try checkProfileRoot(ctx, o);
    _ = try r.cmd(&.{ "/sbin/zfs", "create", "-o", "mountpoint=none", "-o", "canmount=off", try ctx.fmt("{s}/Data", .{o.pool}) });
    for (data_sets) |d| {
        const ds = try ctx.fmt("{s}/Data/{s}", .{ o.pool, d.name });
        const mp = try ctx.fmt("mountpoint={s}", .{d.mountpoint});
        if (d.insensitive)
            _ = try r.cmd(&.{ "/sbin/zfs", "create", "-o", "canmount=noauto", "-o", mp, "-o", "casesensitivity=insensitive", ds })
        else
            _ = try r.cmd(&.{ "/sbin/zfs", "create", "-o", "canmount=noauto", "-o", mp, ds });
        _ = try r.cmd(&.{ "/sbin/zfs", "mount", ds });
    }
    try r.did("Data {s}/Data", .{o.pool});
    _ = try r.cmd(&.{ try r.at("/usr/libexec/rmxos-datasync"), "--template", try r.at("/System/Library/Templates/Data"), "--data", std.mem.trimEnd(u8, o.altroot, "/") });
    try r.did("Data populated", .{});

    try seeds(r, key, full.label, clone);
    try applyProfileData(ctx, o);
    try r.did("seeds", .{});
    try espFiles(r);

    // Nothing stays mounted; the next import is the machine's own.
    _ = try r.cmd(&.{ "/sbin/zpool", "export", o.pool });
    r.pool_created = false;
    _ = sys.c.rmdir(try ctx.z(o.altroot));
}

// Kept separate so the profile's Data effects can be checked without a disk.
pub fn applyProfileData(ctx: Ctx, o: Options) !void {
    try checkProfileRoot(ctx, o);
    var data = std.mem.tokenizeScalar(u8, try o.profile.extras(ctx.a, "data"), '\n');
    while (data.next()) |path| {
        const at = try ctx.z(try ctx.fmt("{s}{s}", .{ std.mem.trimEnd(u8, o.altroot, "/"), path }));
        try sys.mkdirs(ctx.a, std.fs.path.dirname(at).?);
        const fd = sys.c.open(at, sys.c.O_WRONLY | sys.c.O_CREAT | sys.c.O_EXCL, @as(sys.c.mode_t, 0o600));
        if (fd < 0) return if (sys.c.__error().* == sys.c.EEXIST) error.ProfileDataPathExists else error.CreateProfileData;
        _ = sys.c.close(fd);
    }

    const loader_conf = try o.profile.extras(ctx.a, "loader_conf");
    if (loader_conf.len == 0) return;
    const path = try ctx.z(try ctx.fmt("{s}/private/etc/loader.conf", .{std.mem.trimEnd(u8, o.altroot, "/")}));
    try sys.replace(ctx.a, path, loader_conf);
    if (sys.c.geteuid() == 0 and sys.c.chown(path, 0, 0) != 0) return error.LoaderConfOwner;
    if (sys.c.chmod(path, 0o644) != 0) return error.LoaderConfMode;
}

// The received clone is now mounted, but no Data or seed writes have begun.
pub fn checkProfileRoot(ctx: Ctx, o: Options) !void {
    const root = std.mem.trimEnd(u8, o.altroot, "/");
    if (o.profile.requires_sealed and sys.c.access(try ctx.z(try ctx.fmt("{s}/System/Library/Templates/Data.build", .{root})), sys.c.F_OK) != 0)
        return error.SealedImageRequired;
    var data = std.mem.tokenizeScalar(u8, try o.profile.extras(ctx.a, "data"), '\n');
    while (data.next()) |path| {
        // Data's copy of a template link would carry the file outside Data.
        var end: usize = 1;
        while (end <= path.len) : (end += 1) {
            if (end < path.len and path[end] != '/') continue;
            var st: sys.c.struct_stat = undefined;
            if (sys.c.lstat(try ctx.z(try ctx.fmt("{s}/System/Library/Templates/Data{s}", .{ root, path[0..end] })), &st) != 0) break;
            if (st.st_mode & sys.c.S_IFMT == sys.c.S_IFLNK) return error.TemplateDataPathLinked;
        }
        if (sys.exists(try ctx.z(try ctx.fmt("{s}/System/Library/Templates/Data{s}", .{ root, path }))))
            return error.TemplateDataPathExists;
    }
}

// gpart add prints "<provider> added".
fn added(ctx: Ctx, out: []const u8) ![]const u8 {
    var words = std.mem.tokenizeAny(u8, out, " \t\r\n");
    const name = words.next() orelse return error.GpartOutput;
    if (!eq(words.next() orelse "", "added")) return error.GpartOutput;
    return ctx.a.dupe(u8, name);
}

pub fn partitionUuid(listed: []const u8, provider: []const u8) ![]const u8 {
    var lines = std.mem.splitScalar(u8, listed, '\n');
    var selected = false;
    while (lines.next()) |raw| {
        const line = sys.trim(raw);
        if (eq(line, "Consumers:")) break;
        var words = std.mem.tokenizeAny(u8, line, " \t");
        const first = words.next() orelse continue;
        const field = words.next() orelse continue;
        if (std.mem.endsWith(u8, first, ".") and eq(field, "Name:")) {
            selected = eq(words.next() orelse "", provider);
        } else if (selected and eq(first, "rawuuid:")) {
            if (field.len != 36 or words.next() != null) return error.GpartUuid;
            for (field, 0..) |ch, i| {
                const valid = switch (i) {
                    8, 13, 18, 23 => ch == '-',
                    else => std.ascii.isHex(ch),
                };
                if (!valid) return error.GpartUuid;
            }
            return field;
        }
    }
    return error.GpartUuid;
}

fn seeds(r: *Run, key: []const u8, label: []const u8, clone: []const u8) !void {
    const ctx = r.ctx;
    const o = r.o;
    const rc = try r.at("/private/etc/rc.conf");
    var settings = try o.profile.extras(ctx.a, "rc");
    if (r.swap_uuid) |uuid| {
        const fstab = try r.at("/private/etc/fstab");
        var st: sys.c.struct_stat = undefined;
        const existing = if (sys.c.lstat(fstab, &st) == 0) existing: {
            if (st.st_mode & sys.c.S_IFMT != sys.c.S_IFREG) return error.InvalidFstab;
            break :existing try sys.read(ctx.a, fstab);
        } else if (sys.c.__error().* == sys.c.ENOENT) "" else return error.ReadFstab;
        try sys.replace(ctx.a, fstab, try swapFstab(ctx.a, existing, uuid));
        settings = try ctx.fmt("{s}dumpdev=\"AUTO\"\n", .{settings});
    }
    try sys.replace(ctx.a, rc, try owner.machineRcConf(ctx.a, sys.read(ctx.a, rc) catch "", settings));
    if (o.hostname.len != 0) {
        try owner.apply(ctx, o.altroot, .{ .hostname = o.hostname, .user = o.user, .key = key });
        try r.did("user {s}, root locked", .{o.user});
    }

    const zone = sys.read(ctx.a, try r.at(try ctx.fmt("/usr/share/zoneinfo/{s}", .{o.zone}))) catch return error.UnknownZone;
    const localtime = try r.at("/private/etc/localtime");
    try sys.replace(ctx.a, localtime, zone);
    if (sys.c.chmod(localtime, 0o444) != 0) return error.Localtime;
    try sys.replace(ctx.a, try r.at("/private/var/db/zoneinfo"), try ctx.fmt("{s}\n", .{o.zone}));

    // The lifecycle state's first line, on the new Data.
    try engine.recordInstalled(.{ .a = ctx.a, .root = std.mem.trimEnd(u8, o.altroot, "/"), .fixture = ctx.fixture }, label, clone);
}

pub fn swapFstab(a: std.mem.Allocator, existing: []const u8, uuid: []const u8) ![]const u8 {
    const entry = try std.fmt.allocPrint(a, "/dev/gptid/{s} none swap sw 0 0", .{uuid});
    defer a.free(entry);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var found = false;
    var lines = std.mem.splitScalar(u8, existing, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 and lines.index == null) break;
        if (eq(line, entry)) {
            if (found) continue;
            found = true;
        }
        try out.print(a, "{s}\n", .{line});
    }
    if (!found) try out.print(a, "{s}\n", .{entry});
    return out.toOwnedSlice(a);
}

fn espFiles(r: *Run) !void {
    const ctx = r.ctx;
    const dir = try espMount(ctx);
    r.esp_dir = dir;
    _ = try r.cmd(&.{ "/sbin/mount_msdosfs", try ctx.fmt("/dev/{s}", .{r.esp}), dir });
    r.esp_mounted = dir;
    // Every loader path an update refreshes, and loader.env: the engine's table.
    const loader = try sys.read(ctx.a, try r.at("/boot/loader.efi"));
    try engine.esp.populate(ctx, dir, loader, try ctx.fmt("{s}{s}", .{ try r.o.profile.extras(ctx.a, "loader"), try loaderEnv(ctx.a, r.o.console) }));
    try r.did("ESP files", .{});
    r.firmware = firmwareEntry(ctx, dir, r.firmware_check, FirmwareExec{ .ctx = ctx });
    if (std.mem.startsWith(u8, r.firmware, "no firmware entry"))
        ctx.out("{s}\n", .{r.firmware})
    else
        r.did("{s}", .{r.firmware}) catch {};
    _ = try r.cmd(&.{ "/sbin/umount", dir });
    r.esp_mounted = null;
    _ = sys.c.rmdir(dir);
    r.esp_dir = null;
}

const efi_global_boot = "8be4df61-93ca-11d2-aa0d-00e098032b8c-Boot";
const efi_label = "rmxOS";
const efibootmgr = "/usr/sbin/efibootmgr";
const efivar = "/usr/sbin/efivar";

fn bootNumber(text: []const u8) bool {
    if (text.len != 4) return false;
    for (text) |ch| if (!std.ascii.isHex(ch)) return false;
    return true;
}

const FirmwareExec = struct {
    ctx: Ctx,

    pub fn exists(_: FirmwareExec, path: [:0]const u8) bool {
        return sys.c.access(path, sys.c.X_OK) == 0;
    }
    pub fn capture(self: FirmwareExec, argv: []const []const u8) ![]const u8 {
        return sys.capture(self.ctx, argv);
    }
};

const FirmwarePreflight = union(enum) {
    skip: []const u8,
    refusal: []const u8,
    ready,
};

pub fn firmwarePreflight(ctx: Ctx, profile: Profile, exec: anytype) !FirmwarePreflight {
    if (ctx.fixture) return .{ .skip = "no firmware entry (host fixture)" };
    if (profile.firmware == .none) return .{ .skip = "no firmware entry (profile)" };
    const saved_failure = sys.failure;
    defer sys.failure = saved_failure;
    sys.failure = "";
    const method = sys.trim(exec.capture(&.{ "/sbin/sysctl", "-n", "machdep.bootmethod" }) catch
        return .{ .skip = "no firmware entry (boot method unavailable)" });
    if (!eq(method, "UEFI")) return .{ .skip = try ctx.fmt("no firmware entry (boot method {s})", .{method}) };
    for ([_][:0]const u8{ efibootmgr, efivar }) |path| {
        if (!exec.exists(path))
            return .{ .refusal = try ctx.fmt("{s} is unavailable; nothing written", .{path}) };
    }
    _ = exec.capture(&.{ efivar, "--list" }) catch |err|
        return .{ .refusal = try ctx.fmt(efivar ++ " --list: {s}; nothing written", .{firmwareCause(err)}) };
    return .ready;
}

fn firmwareCause(err: anyerror) []const u8 {
    return if (sys.failure.len > 0) sys.failure else @errorName(err);
}

pub fn firmwareEntry(ctx: Ctx, esp_dir: []const u8, preflight: FirmwarePreflight, exec: anytype) []const u8 {
    switch (preflight) {
        .skip => |reason| return reason,
        .refusal => unreachable,
        .ready => {},
    }
    const saved_failure = sys.failure;
    defer sys.failure = saved_failure;
    sys.failure = "";
    return selectFirmwareEntry(ctx, esp_dir, exec) catch |err|
        ctx.fmt("no firmware entry in the boot order ({s})", .{firmwareCause(err)}) catch
        "no firmware entry in the boot order";
}

fn selectFirmwareEntry(ctx: Ctx, esp_dir: []const u8, exec: anytype) ![]const u8 {
    const loader = try ctx.fmt("{s}/efi/freebsd/loader.efi", .{esp_dir});
    const created = try exec.capture(&.{ efibootmgr, "--create", "--activate", "--label", efi_label, "--loader", loader });
    const number = createdBootNumber(created) catch |err|
        return ctx.fmt("firmware entry created, number not read ({s})", .{firmwareCause(err)}) catch
            "firmware entry created, number not read";
    _ = exec.capture(&.{ efibootmgr, "--bootnext", "--bootnum", number }) catch |err|
        return ctx.fmt("firmware entry Boot{s} first in the boot order; next boot not set ({s})", .{ number, firmwareCause(err) }) catch
            "firmware entry first in the boot order; next boot not set";
    removeOlderFirmwareEntries(exec, number) catch |err|
        return ctx.fmt("firmware entry Boot{s} selected for next boot; older entries not all removed ({s})", .{ number, firmwareCause(err) }) catch
            "firmware entry selected for next boot; older entries not all removed";
    return ctx.fmt("firmware entry Boot{s} selected for next boot", .{number}) catch
        "firmware entry selected for next boot";
}

fn removeOlderFirmwareEntries(exec: anytype, number: []const u8) !void {
    // efibootmgr's ordinary listing only includes BootOrder members. Read the
    // global Boot#### variables and compare their complete UTF-16 descriptions.
    const listed = try exec.capture(&.{ efivar, "--list" });
    var vars = std.mem.tokenizeScalar(u8, listed, '\n');
    while (vars.next()) |name| {
        if (!std.mem.startsWith(u8, name, efi_global_boot)) continue;
        const old = name[efi_global_boot.len..];
        if (!bootNumber(old) or std.ascii.eqlIgnoreCase(old, number)) continue;
        const entry = try exec.capture(&.{ efivar, "--print", "--binary", "--no-name", "--name", name });
        // EFI_LOAD_OPTION: 32-bit attributes, 16-bit path length, description.
        if (entry.len >= 6 and std.mem.startsWith(u8, entry[6..], "r\x00m\x00x\x00O\x00S\x00\x00\x00"))
            _ = try exec.capture(&.{ efibootmgr, "--delete", "--bootnum", old });
    }
}

fn createdBootNumber(created: []const u8) ![]const u8 {
    // Creation prepends the new number to BootOrder even when other entries
    // have exactly the same description.
    var lines = std.mem.tokenizeScalar(u8, created, '\n');
    const prefix = "BootOrder  :";
    const order = while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, prefix)) break line[prefix.len..];
    } else return error.FirmwareEntryNotFound;
    var numbers = std.mem.tokenizeAny(u8, order, " ,\t");
    const number = numbers.next() orelse return error.FirmwareEntryNotFound;
    if (!bootNumber(number)) return error.FirmwareEntryNotFound;
    while (lines.next()) |line| {
        if (line.len < 11 or (line[0] != ' ' and line[0] != '+') or !eq(line[1..5], "Boot")) continue;
        if (std.ascii.eqlIgnoreCase(line[5..9], number) and eq(line[9..], "* " ++ efi_label)) return number;
    }
    return error.FirmwareEntryNotFound;
}

// After a failure: unmount and export, so the disk can be inspected or rerun.
fn settle(r: *Run) void {
    if (r.esp_mounted) |dir| _ = sys.run(r.ctx.a, &.{ "/sbin/umount", dir }, null) catch {};
    // rmdir removes only an empty directory: never a still-mounted ESP's files.
    if (r.esp_dir) |dir| _ = sys.c.rmdir(dir);
    if (r.pool_created) {
        const out = sys.run(r.ctx.a, &.{ "/sbin/zpool", "export", "-f", r.o.pool }, null) catch null;
        if (out != null and out.?.status == 0) r.did("pool {s} exported", .{r.o.pool}) catch {};
    }
}

test {
    _ = @import("tests/unit.zig");
}
