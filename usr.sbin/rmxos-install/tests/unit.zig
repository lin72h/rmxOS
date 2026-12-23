// Host unit tests: zig test (see Makefile's test target); no command runs.
const std = @import("std");
const ri = @import("../rmxos-install.zig");
const t = std.testing;
const owner = @import("../owner.zig");
const admin = @import("../rmxos-owner.zig");
const seed = @import("../rmxos-owner-seed.zig");

test "owner options are all supplied or all absent" {
    const bare = [_][]const u8{ "--disk", "md5", "--catalog", "/c", "--console", "efi" };
    try ri.validate(try ri.parse(&bare));
    for ([_][]const u8{ "--hostname", "--user", "--key" }) |name| {
        const partial = bare ++ [_][]const u8{ name, "x" };
        try t.expectError(error.Usage, ri.parse(&partial));
    }
    try t.expectError(error.Usage, ri.parse(&(bare ++ [_][]const u8{ "--hostname", "", "--user", "", "--key", "" })));
    try t.expectError(error.Usage, admin.parse(&.{ "--user", "lin" }));
    try t.expectError(error.InvalidHostname, admin.parse(&.{ "--user", "lin", "--hostname", "-bad", "--key", "/key" }));
    try t.expectError(error.InvalidUser, admin.parse(&.{ "--user", "root", "--hostname", "host", "--key", "/key" }));
    try t.expectError(error.InvalidAltroot, admin.parse(&.{ "--user", "lin", "--hostname", "host", "--key", "/key", "--altroot", "new" }));
    // macOS-style switches are not rmxos-owner options.
    try t.expectError(error.Usage, admin.parse(&.{ "-addUser", "lin", "-hostName", "host", "-sshPublicKey", "/key" }));
    try t.expectEqualStrings("/", (try admin.parse(&.{ "--hostname", "host", "--user", "lin", "--key", "/key" })).altroot);
    // The installer's owner options, in its order, mean the same here.
    const o = try admin.parse(&.{ "--hostname", "host-1.example", "--user", "lin", "--key", "/k.pub", "--altroot", "/new" });
    const i = try ri.parse(&.{ "--disk", "md5", "--catalog", "/c", "--console", "efi", "--hostname", "host-1.example", "--user", "lin", "--key", "/k.pub", "--altroot", "/new" });
    for ([_][2][]const u8{ .{ o.hostname, i.hostname }, .{ o.user, i.user }, .{ o.key, i.key }, .{ o.altroot, i.altroot } }) |pair| try t.expectEqualStrings(pair[1], pair[0]);
}

test "machine state contains no owner and owner formatting preserves installed bytes" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const template = "zfs_enable=\"YES\"\nhostname=\"template\"\nkld_list=\"old\"\n";
    const machine = try owner.machineRcConf(a, template, "");
    try t.expectEqualStrings("zfs_enable=\"YES\"\nifconfig_DEFAULT=\"DHCP\"\nsshd_enable=\"YES\"\n", machine);
    try t.expectEqualStrings(try ri.rcConf(a, template, "host"), try owner.rcConf(a, machine, "host"));
}

const args = [_][]const u8{ "--disk", "md5", "--catalog", "/c", "--hostname", "host-1.example", "--user", "lin", "--key", "/k.pub", "--console", "comconsole,efi" };

const topology =
    \\0 MD md5 8589934592 512
    \\1 PART md5p1 8589934080 512
    \\2 ELI md5p1.eli 8589933568 512
    \\3 NOP md5p1.eli.nop 8589933568 512
    \\4 LABEL gpt/test 8589933568 512
    \\1 MIRROR mirror/test 8589933568 512
    \\0 MD md50 8589934592 512
    \\1 NOP md50.nop 8589934592 512
;
const lookups = ri.DiskLookups{ .geom = topology, .tables = "", .pools = "", .mounts = "", .swaps = "" };

test "disk use follows layered providers and exact words" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "md5", "md5p1", "md5p1.eli", "md5p1.eli.nop", "gpt/test", "mirror/test" }) |provider| {
        inline for (.{ .{ "pools", "is in an imported pool" }, .{ "mounts", "is mounted" }, .{ "swaps", "is in use as swap" } }) |field| {
            var inputs = lookups;
            @field(inputs, field[0]) = try std.fmt.allocPrint(a, "before\t/dev/{s}\nafter", .{provider});
            const result = try ri.diskUse(a, "md5", inputs);
            try t.expectEqualStrings(try std.fmt.allocPrint(a, "/dev/{s} {s}", .{ provider, field[1] }), result.refusal.?);
        }
    }
    var inputs = lookups;
    inputs.pools = "/dev/md50 /dev/md50.nop /dev/md5p1.eli.nop.extra prefix/dev/md5 /dev/md5suffix";
    try t.expect((try ri.diskUse(a, "md5", inputs)).refusal == null);
    inputs.geom = "0 MD md5 8192 512\n1 NOP md5.nop 8192 512\n0 MD md50 8192 512\n";
    inputs.pools = "/dev/md5.nop";
    try t.expectEqualStrings("/dev/md5.nop is in an imported pool", (try ri.diskUse(a, "md5", inputs)).refusal.?);
}

test "every failed lookup refuses even if other lookups are empty" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    inline for (.{ .{ "geom", "GEOM tree" }, .{ "tables", "partition tables" }, .{ "pools", "imported pool status" }, .{ "mounts", "mounts" }, .{ "swaps", "swap" } }) |field| {
        var inputs = lookups;
        @field(inputs, field[0]) = null;
        try t.expectEqualStrings("cannot read " ++ field[1], (try ri.diskUse(arena.allocator(), "md5", inputs)).refusal.?);
    }
}

test "GEOM lookup must describe the disk and valid levels" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "", "0 MD md50 8192 512\n", "broken", "0 MD\n", "0 MD md5 8192 512\n3 NOP md5.nop 8192 512\n" }) |geom| {
        var inputs = lookups;
        inputs.geom = geom;
        try t.expectEqualStrings("cannot read GEOM tree for disk", (try ri.diskUse(arena.allocator(), "md5", inputs)).refusal.?);
    }
}

test "table presence includes an empty GPT and matches the whole disk" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var inputs = lookups;
    inputs.tables = "=> 40 100 md50 GPT (1G)\n40 100 - free -\n";
    try t.expect(!(try ri.diskUse(arena.allocator(), "md5", inputs)).has_table);
    inputs.tables = "=> 40 100 md5 GPT (1G)\n40 100 - free -\n";
    try t.expect((try ri.diskUse(arena.allocator(), "md5", inputs)).has_table);
    inputs.tables = "=> 40 100\n";
    try t.expectEqualStrings("cannot read partition tables", (try ri.diskUse(arena.allocator(), "md5", inputs)).refusal.?);
}

test "disk use finds tables on direct label providers" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const labels = .{
        "diskid/DISK-BHYVE-C803-9978-C638",
        "diskid/DISK-BHYVE-424D-6220-D86F",
    };
    const inputs = ri.DiskLookups{
        .geom =
        \\0 DISK vtbd1 67143168 512 hd 0 sc 0
        \\1 LABEL diskid/DISK-BHYVE-424D-6220-D86F 67143168 512 i 0 o 0
        \\2 PART diskid/DISK-BHYVE-424D-6220-D86Fp1 67108864 512 i 1 o 17408 ty efi xs GPT xt c12a7328-f81f-11d2-ba4b-00a0c93ec93b
        \\1 PART vtbd1p1 67108864 512 i 1 o 17408 ty efi xs GPT xt c12a7328-f81f-11d2-ba4b-00a0c93ec93b
        \\2 LABEL gptid/ec08ea8c-e14b-11f1-067b-ff9d86f8dced 67108864 512 i 0 o 0
        \\0 DISK vtbd0 13157565952 512 hd 0 sc 0
        \\1 LABEL diskid/DISK-BHYVE-C803-9978-C638 13157565952 512 i 0 o 0
        \\2 PART diskid/DISK-BHYVE-C803-9978-C638p2 12884901888 512 i 2 o 272647168 ty freebsd-zfs xs GPT xt 516e7cba-6ecf-11d6-8ff8-00022d09712b
        \\2 PART diskid/DISK-BHYVE-C803-9978-C638p1 272629760 512 i 1 o 17408 ty efi xs GPT xt c12a7328-f81f-11d2-ba4b-00a0c93ec93b
        ,
        .tables =
        \\=>    34  131072    vtbd1  GPT  (64M)
        \\      34  131072  vtbd1p1  efi  (64M)
        \\
        \\=>      34  25698304    diskid/DISK-BHYVE-C803-9978-C638  GPT  (12G)
        \\        34    532480  diskid/DISK-BHYVE-C803-9978-C638p1  efi  (260M)
        \\    532514  25165824  diskid/DISK-BHYVE-C803-9978-C638p2  freebsd-zfs  (12G)
        \\
        \\=>    34  131072    diskid/DISK-BHYVE-424D-6220-D86F  GPT  (64M)
        \\      34  131072  diskid/DISK-BHYVE-424D-6220-D86Fp1  efi  (64M)
        \\
        \\=> 34 100 gptid/ec08ea8c-e14b-11f1-067b-ff9d86f8dced GPT (64M)
        ,
        .pools = "",
        .mounts = "",
        .swaps = "",
    };
    const labeled = try ri.diskUse(a, "vtbd0", inputs);
    try t.expect(labeled.has_table and labeled.refusal == null);
    try t.expectEqual(@as(usize, 1), labeled.tables.len);
    try t.expectEqualStrings(labels[0], labeled.tables[0]);
    const both = try ri.diskUse(a, "vtbd1", inputs);
    try t.expect(both.has_table and both.refusal == null);
    try t.expectEqual(@as(usize, 2), both.tables.len);
    try t.expectEqualStrings(labels[1], both.tables[0]);
    try t.expectEqualStrings("vtbd1", both.tables[1]);
}

test "options: required, each once, defaults" {
    const o = try ri.parse(&args);
    try t.expectEqualStrings("md5", o.disk);
    try t.expectEqualStrings("Pool", o.pool);
    try t.expectEqualStrings("/mnt", o.altroot);
    try t.expectEqualStrings("UTC", o.zone);
    try t.expect(o.swap == null and !o.erase);
    try ri.validate(o);
    try t.expectEqualStrings("comconsole,efi", (try ri.parse(args[0 .. args.len - 2])).console);
    try t.expectError(error.Usage, ri.parse(&(args ++ [_][]const u8{ "--disk", "md6" })));
    try t.expectError(error.Usage, ri.parse(&(args ++ [_][]const u8{ "--erase", "--erase" })));
    try t.expectError(error.Usage, ri.parse(&(args ++ [_][]const u8{"--pool"})));
    try t.expectError(error.Usage, ri.parse(&(args ++ [_][]const u8{ "--bios", "x" })));
    const e = try ri.parse(&(args ++ [_][]const u8{ "--erase", "--swap", "2g", "--pool", "rmxsu584", "--altroot", "/stage/a" }));
    try t.expect(e.erase and std.mem.eql(u8, e.swap.?, "2g"));
    try ri.validate(e);
}

test "validation refuses before any command" {
    const base = try ri.parse(&args);
    const bad = [_]struct { field: []const u8, value: []const u8, err: anyerror }{
        .{ .field = "disk", .value = "md5p1", .err = error.InvalidDisk },
        .{ .field = "disk", .value = "gpt/efiboot0", .err = error.InvalidDisk },
        .{ .field = "disk", .value = "/dev/", .err = error.InvalidDisk },
        .{ .field = "hostname", .value = "-x", .err = error.InvalidHostname },
        .{ .field = "hostname", .value = "a..b", .err = error.InvalidHostname },
        .{ .field = "user", .value = "root", .err = error.InvalidUser },
        .{ .field = "user", .value = "Lin", .err = error.InvalidUser },
        .{ .field = "console", .value = "serial", .err = error.InvalidConsole },
        .{ .field = "pool", .value = "9pool", .err = error.InvalidPool },
        .{ .field = "altroot", .value = "/", .err = error.InvalidAltroot },
        .{ .field = "altroot", .value = "mnt", .err = error.InvalidAltroot },
        .{ .field = "zone", .value = "../etc", .err = error.InvalidZone },
        .{ .field = "swap", .value = "2x", .err = error.InvalidSwap },
    };
    for (bad) |b| {
        var o = base;
        inline for (.{ "disk", "hostname", "user", "console", "pool", "altroot", "zone" }) |f| {
            if (std.mem.eql(u8, b.field, f)) @field(o, f) = b.value;
        }
        if (std.mem.eql(u8, b.field, "swap")) o.swap = b.value;
        try t.expectError(b.err, ri.validate(o));
    }
    try t.expectEqualStrings("ada0", ri.diskName("/dev/ada0"));
}

test "public key: one OpenSSH line" {
    try t.expectEqualStrings("ssh-ed25519 AAAA lin@host", try ri.publicKey("ssh-ed25519 AAAA lin@host\n"));
    try t.expectError(error.InvalidKey, ri.publicKey("ssh-ed25519 AAAA a\nssh-rsa BBBB b\n"));
    try t.expectError(error.InvalidKey, ri.publicKey("-----BEGIN OPENSSH PRIVATE KEY-----\n"));
    try t.expectError(error.InvalidKey, ri.publicKey(""));
}

test "install summary reports whether a first user was created" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var o = try ri.parse(&.{ "--disk", "md5", "--catalog", "/c", "--owner", "later", "--console", "efi" });
    try t.expectEqualStrings(
        "Installed Tag on md5: pool Pool boots Pool/System/Tag; no first user yet; console efi; no firmware entry (host fixture).\n",
        try ri.installSummary(a, o, "Tag", "md5", "Pool/System/Tag", "no firmware entry (host fixture)"),
    );
    o = try ri.parse(&args);
    try t.expectEqualStrings(
        "Installed Tag on md5: pool Pool boots Pool/System/Tag; first user lin; console comconsole,efi; firmware entry Boot001A selected for next boot.\n",
        try ri.installSummary(a, o, "Tag", "md5", "Pool/System/Tag", "firmware entry Boot001A selected for next boot"),
    );
}

test "seed texts: loader.env console only, rc.conf, mac_do rule" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("console=comconsole,efi\ncomconsole_speed=115200\n", try ri.loaderEnv(a, "comconsole,efi"));
    try t.expectEqualStrings("console=efi\n", try ri.loaderEnv(a, "efi"));
    const rc = try ri.rcConf(a, "zfs_enable=\"YES\"\nhostname=\"old\"\n", "host-1");
    try t.expectEqualStrings("zfs_enable=\"YES\"\nhostname=\"host-1\"\nifconfig_DEFAULT=\"DHCP\"\nsshd_enable=\"YES\"\nkld_list=\"mac_do\"\n", rc);
    try t.expectEqualStrings("security.mac.do.rules=\"uid=1001>uid=0,gid=*,+gid=*\"\n", try ri.macDoRule(a, "1001"));
}

const engine = @import("engine");
const sys = engine.sys;
const dirent = @cImport(@cInclude("dirent.h"));

// A scratch directory below $TMPDIR (default /tmp); `clear` removes it.
pub fn scratch(a: std.mem.Allocator) ![:0]const u8 {
    const base = if (sys.c.getenv("TMPDIR")) |p| std.mem.span(p) else "/tmp";
    const p = try std.fmt.allocPrintSentinel(a, "{s}/rmxos-install-unit-XXXXXX", .{std.mem.trimEnd(u8, base, "/")}, 0);
    if (sys.c.mkdtemp(p.ptr) == null) return error.Scratch;
    return p;
}
pub fn clear(a: std.mem.Allocator, p: [:0]const u8) void {
    const d = dirent.opendir(p) orelse {
        _ = sys.c.unlink(p);
        return;
    };
    var names: std.ArrayList([:0]const u8) = .empty;
    while (dirent.readdir(d)) |ent| {
        const name = std.mem.span(@as([*:0]const u8, @ptrCast(&ent.*.d_name)));
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        names.append(a, std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ p, name }, 0) catch continue) catch continue;
    }
    _ = dirent.closedir(d);
    for (names.items) |n| clear(a, n);
    _ = sys.c.rmdir(p);
}

test "ESP files: the engine's populate writes every loader path and loader.env" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const top = try scratch(a);
    defer clear(a, top);
    const ctx = sys.Ctx{ .a = a, .root = "", .fixture = true };
    const dir = try std.fmt.allocPrint(a, "{s}/esp", .{top});
    try engine.esp.populate(ctx, dir, "the root's loader\n", try ri.loaderEnv(a, "comconsole"));
    try t.expectEqualStrings("EFI/BOOT/BOOTX64.EFI", engine.esp.loaders[0]);
    try t.expectEqualStrings("efi/freebsd/loader.efi", engine.esp.loaders[1]);
    for (engine.esp.loaders ++ [_][]const u8{engine.esp.loader_env}, 0..) |rel, i| {
        const p = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dir, rel }, 0);
        const want = if (i < engine.esp.loaders.len) "the root's loader\n" else "console=comconsole\ncomconsole_speed=115200\n";
        try t.expectEqualStrings(want, try sys.read(a, p));
        try t.expect(!sys.exists(try std.fmt.allocPrintSentinel(a, "{s}.new", .{p}, 0)));
    }
    // A path that cannot be written names itself.
    const blocked = try std.fmt.allocPrint(a, "{s}/blocked", .{top});
    try sys.replace(a, try std.fmt.allocPrintSentinel(a, "{s}/EFI", .{blocked}, 0), "a file where a directory goes\n");
    try t.expectError(error.EspFiles, engine.esp.populate(ctx, blocked, "x", "y"));
    try t.expect(std.mem.startsWith(u8, sys.failure, "EFI/BOOT/BOOTX64.EFI: mkdir: "));
}

// Stands in for every command owner.applyWith runs: records each argv, fails
// the program named, answers usershow with this process's ids (so chown works
// unprivileged) and locks root in the scratch master.passwd as pw would.
const Recorder = struct {
    a: std.mem.Allocator,
    root: []const u8,
    fail: ?[]const u8 = null,
    calls: std.ArrayList([]const u8) = .empty,
    config: ?[]const u8 = null,
    pub fn capture(self: *Recorder, argv: []const []const u8) ![]const u8 {
        try self.calls.append(self.a, try std.mem.join(self.a, " ", argv));
        if (self.fail) |f| if (std.mem.eql(u8, argv[0], f)) return error.CommandFailed;
        const verb = if (argv.len > 3) argv[3] else "";
        if (std.mem.eql(u8, verb, "useradd")) {
            for (argv, 0..) |x, i| if (std.mem.eql(u8, x, "-C")) {
                self.config = try sys.read(self.a, try self.a.dupeZ(u8, argv[i + 1]));
            };
        }
        if (std.mem.eql(u8, verb, "usershow")) return std.fmt.allocPrint(self.a, "owner:*:{d}:{d}::0:0:owner:/Users/owner:/bin/sh\n", .{ sys.c.getuid(), sys.c.getgid() });
        if (std.mem.eql(u8, verb, "lock")) {
            const pw = try std.fmt.allocPrintSentinel(self.a, "{s}/private/etc/master.passwd", .{self.root}, 0);
            const text = try sys.read(self.a, pw);
            try t.expect(std.mem.startsWith(u8, text, "root::"));
            try sys.replace(self.a, pw, try std.fmt.allocPrint(self.a, "root:*LOCKED*:{s}", .{text["root:".len..]}));
        }
        return "";
    }
};
const root_line = "root::0:0::0:0:Charlie &:/root:/bin/sh\n";
const template_passwd = root_line ++ "toor:*:0:0::0:0:Bourne-again Superuser:/root:\n";
fn ownerRoot(a: std.mem.Allocator) ![:0]const u8 {
    const top = try scratch(a);
    for ([_][]const u8{ "/private/etc", "/Users", "/private/var/run", "/private/var/db/rmxos" }) |d| try sys.mkdirs(a, try std.fmt.allocPrint(a, "{s}{s}", .{ top, d }));
    try sys.replace(a, try std.fmt.allocPrintSentinel(a, "{s}/private/etc/master.passwd", .{top}, 0), template_passwd);
    try sys.replace(a, try std.fmt.allocPrintSentinel(a, "{s}/private/etc/rc.conf", .{top}, 0), "zfs_enable=\"YES\"\n");
    return top;
}
fn file(a: std.mem.Allocator, top: []const u8, rel: []const u8) ![:0]const u8 {
    return std.fmt.allocPrintSentinel(a, "{s}{s}", .{ top, rel }, 0);
}

test "owner: live only on the running root, after the files and before the lock; pw logs nowhere elsewhere" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ctx = sys.Ctx{ .a = a, .root = "", .fixture = false };
    // The exact root rmxos-owner defaults to and rmxos-owner-seed passes.
    try t.expect(owner.live(ctx, "/"));
    for ([_][]const u8{ "//", "/.", "/mnt", "/Users/me/wip-mach/stage/op647/fixture/mnt" }) |r| try t.expect(!owner.live(ctx, r));
    try t.expect(!owner.live(.{ .a = a, .root = "", .fixture = true }, "/"));
    try t.expectEqualStrings("logfile = no\n", try owner.pwConfig(a, ""));
    try t.expectEqualStrings("defaultclass = staff\nlogfile = no\n", try owner.pwConfig(a, "defaultclass = staff"));
    try t.expectEqualStrings("defaultclass = staff\nlogfile = no\n", try owner.pwConfig(a, "defaultclass = staff\n"));

    const v = owner.Values{ .hostname = "op647", .user = "owner", .key = "ssh-ed25519 AAAAC3Nza owner@op647\n" };
    const uid = try std.fmt.allocPrint(a, "{d}", .{sys.c.getuid()});
    const rule = try owner.ruleValue(a, uid);
    const live = try owner.liveCommands(a, "op647", uid);
    try t.expectEqualStrings("/bin/hostname op647", try std.mem.join(a, " ", live[0]));
    try t.expectEqualStrings("/sbin/kldload -n mac_do", try std.mem.join(a, " ", live[1]));
    try t.expectEqualStrings(try std.fmt.allocPrint(a, "/sbin/sysctl security.mac.do.rules={s}", .{rule}), try std.mem.join(a, " ", live[2]));

    // The running system: every command, in order.
    {
        const top = try ownerRoot(a);
        defer clear(a, top);
        const etc = try std.fmt.allocPrint(a, "{s}/private/etc", .{top});
        var r = Recorder{ .a = a, .root = top };
        try owner.applyWith(ctx, top, v, true, &r);
        const want = [_][]const u8{
            try std.fmt.allocPrint(a, "/usr/sbin/pw -V {s} useradd -n owner -d /Users/owner -s /bin/sh -c owner -w no", .{etc}),
            try std.fmt.allocPrint(a, "/usr/sbin/pw -V {s} usershow -n owner", .{etc}),
            "/bin/hostname op647",
            "/sbin/kldload -n mac_do",
            try std.fmt.allocPrint(a, "/sbin/sysctl security.mac.do.rules={s}", .{rule}),
            try std.fmt.allocPrint(a, "/usr/sbin/pw -V {s} lock root", .{etc}),
            try std.fmt.allocPrint(a, "/usr/sbin/pwd_mkdb -d {s} -p {s}/master.passwd", .{ etc, etc }),
        };
        try t.expectEqual(want.len, r.calls.items.len);
        for (want, r.calls.items) |w, got| try t.expectEqualStrings(w, got);
        try t.expect(r.config == null);
        // The live value is the line sysctl.conf now holds.
        try t.expectEqualStrings(try owner.macDoRule(a, uid), try sys.read(a, try file(a, top, "/private/etc/sysctl.conf")));
        try t.expect(std.mem.startsWith(u8, try sys.read(a, try file(a, top, "/private/etc/master.passwd")), "root:*LOCKED*:"));
        try t.expectEqualStrings("owner\n", try sys.read(a, try file(a, top, "/private/var/db/rmxos/owner")));
    }
    // Any other root: files only; useradd logs nowhere, keeping the root's pw.conf.
    {
        const top = try ownerRoot(a);
        defer clear(a, top);
        const etc = try std.fmt.allocPrint(a, "{s}/private/etc", .{top});
        try sys.replace(a, try file(a, top, "/private/etc/pw.conf"), "defaultclass = staff");
        var r = Recorder{ .a = a, .root = top };
        try owner.applyWith(ctx, top, v, false, &r);
        const want = [_][]const u8{
            try std.fmt.allocPrint(a, "/usr/sbin/pw -V {s} useradd -n owner -d /Users/owner -s /bin/sh -c owner -w no -C {s}{s}", .{ etc, top, owner.pw_config }),
            try std.fmt.allocPrint(a, "/usr/sbin/pw -V {s} usershow -n owner", .{etc}),
            try std.fmt.allocPrint(a, "/usr/sbin/pw -V {s} lock root", .{etc}),
            try std.fmt.allocPrint(a, "/usr/sbin/pwd_mkdb -d {s} -p {s}/master.passwd", .{ etc, etc }),
        };
        try t.expectEqual(want.len, r.calls.items.len);
        for (want, r.calls.items) |w, got| try t.expectEqualStrings(w, got);
        try t.expectEqualStrings("defaultclass = staff\nlogfile = no\n", r.config.?);
        try t.expect(!sys.exists(try file(a, top, owner.pw_config)));
        try t.expectEqualStrings("defaultclass = staff", try sys.read(a, try file(a, top, "/private/etc/pw.conf")));
        try t.expectEqualStrings("owner\n", try sys.read(a, try file(a, top, "/private/var/db/rmxos/owner")));
    }
    // A failure of each live command: the files are written, root is as it was.
    for (live, 0..) |argv, i| {
        const top = try ownerRoot(a);
        defer clear(a, top);
        var r = Recorder{ .a = a, .root = top, .fail = argv[0] };
        try t.expectError(error.CommandFailed, owner.applyWith(ctx, top, v, true, &r));
        try t.expectEqual(3 + i, r.calls.items.len);
        try t.expect(std.mem.startsWith(u8, r.calls.items[r.calls.items.len - 1], argv[0]));
        for (r.calls.items) |c| try t.expect(std.mem.indexOf(u8, c, " lock root") == null and !std.mem.startsWith(u8, c, "/usr/sbin/pwd_mkdb"));
        try t.expectEqualStrings(template_passwd, try sys.read(a, try file(a, top, "/private/etc/master.passwd")));
        try t.expect(!sys.exists(try file(a, top, "/private/var/db/rmxos/owner")));
        try t.expectEqualStrings(v.key, try sys.read(a, try file(a, top, "/Users/owner/.ssh/authorized_keys")));
        try t.expectEqualStrings(try owner.macDoRule(a, uid), try sys.read(a, try file(a, top, "/private/etc/sysctl.conf")));
    }
}

test "owner seed: a mount directory left by an earlier run is reused; anything else refuses" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const top = try scratch(a);
    defer clear(a, top);
    const mode = struct {
        fn of(p: [:0]const u8) !sys.c.mode_t {
            var st: sys.c.struct_stat = undefined;
            if (sys.c.lstat(p, &st) != 0) return error.Stat;
            return st.st_mode;
        }
    }.of;
    const dir = try file(a, top, "/m");
    try seed.mountDirectory(dir);
    try t.expectEqual(@as(sys.c.mode_t, sys.c.S_IFDIR | 0o700), try mode(dir));
    try t.expectEqual(@as(c_int, 0), sys.c.chmod(dir, 0o755));
    try seed.mountDirectory(dir);
    try t.expectEqual(@as(sys.c.mode_t, sys.c.S_IFDIR | 0o700), try mode(dir));
    const plain = try file(a, top, "/f");
    try sys.replace(a, plain, "not a directory\n");
    try t.expectError(error.MountDirectory, seed.mountDirectory(plain));
    try t.expectEqualStrings("not a directory\n", try sys.read(a, plain));
    const link = try file(a, top, "/l");
    try t.expectEqual(@as(c_int, 0), sys.c.symlink(dir, link));
    try t.expectError(error.MountDirectory, seed.mountDirectory(link));
    try t.expectEqual(@as(sys.c.mode_t, sys.c.S_IFLNK), (try mode(link)) & sys.c.S_IFMT);
}

// PID 1 starts launchd with no open descriptors, so launchd opens /dev/null
// for its own stdio (sbin/launchd/launchd.c testfd_or_openfd) and a job
// without StandardErrorPath inherits it. The reader's one diagnostic line is
// its stderr: the job sends stderr to the console, once, at load.
test "owner seed job: stderr is the console; one run at load" {
    const plist = @embedFile("../org.rmxos.owner-seed.plist");
    for ([_][]const u8{
        "<key>Label</key><string>org.rmxos.owner-seed</string>",
        "<array><string>/usr/sbin/rmxos-owner-seed</string></array>",
        "<key>StandardErrorPath</key><string>/dev/console</string>",
        "<key>RunAtLoad</key><true/>",
        "<key>KeepAlive</key><false/>",
        "<key>LaunchOnlyOnce</key><true/>",
    }) |line| try t.expect(std.mem.indexOf(u8, plist, line) != null);
    try t.expect(std.mem.indexOf(u8, plist, "StandardOutPath") == null);
}

const this_boot = "0123456789abcdef0123456789abcdef\n";

test "console getty job: keep alive, five second throttle and console stderr" {
    const plist = @embedFile("console-getty.plist");
    // Ignore layout whitespace, as the source plist is indented XML.
    var compact: [plist.len]u8 = undefined;
    var len: usize = 0;
    for (plist) |ch| {
        if (!std.ascii.isWhitespace(ch)) {
            compact[len] = ch;
            len += 1;
        }
    }
    for ([_][]const u8{
        "<key>KeepAlive</key><true/>",
        "<key>ThrottleInterval</key><integer>5</integer>",
        "<key>StandardErrorPath</key><string>/dev/console</string>",
        "<key>ProgramArguments</key><array><string>/usr/libexec/rmxos-console-getty</string></array>",
    }) |field| try t.expect(std.mem.indexOf(u8, compact[0..len], field) != null);
}

test "console waits for this boot's reader, with a 60 second fallback" {
    const gate = @import("../rmxos-console-getty.zig");
    // kern.boot_id not readable yet (ENXIO before random(4) is seeded):
    // wait before 60 s, whatever the record says; the fallback at 60 s.
    for ([_]?[]const u8{ null, this_boot }) |rec| {
        for ([_]i64{ 0, 100, 30_000, 59_900 }) |ms| try t.expectEqual(gate.Decision.wait, gate.decide(null, rec, ms));
        for ([_]i64{ 60_000, 60_100 }) |ms| try t.expectEqual(gate.Decision.timeout, gate.decide(null, rec, ms));
    }
    // A missing, stale (another boot's key, op-660's kern.boottime form) or
    // partial or longer record never releases the console.
    for ([_]?[]const u8{ null, "", "fedcba9876543210fedcba9876543210\n", "1763371086:466771\n", this_boot[0..32], this_boot[0..1], this_boot ++ "x" }) |rec| {
        for ([_]i64{ 0, 59_900 }) |ms| try t.expectEqual(gate.Decision.wait, gate.decide(this_boot, rec, ms));
        try t.expectEqual(gate.Decision.timeout, gate.decide(this_boot, rec, 60_000));
    }
    // This boot's record releases it at any time; no wall clock is read.
    for ([_]i64{ 0, 59_900, 60_000 }) |ms| try t.expectEqual(gate.Decision.ready, gate.decide(this_boot, this_boot, ms));
    // The live key is 32 hex digits and a line end, the same on every read.
    var first: completion.Id = undefined;
    var again: completion.Id = undefined;
    const key = try completion.boot(&first);
    try t.expectEqual(@as(usize, 33), key.len);
    for (key[0..32]) |ch| try t.expect(std.ascii.isDigit(ch) or (ch >= 'a' and ch <= 'f'));
    try t.expectEqualStrings(key, try completion.boot(&again));
}

const completion = @import("../seed-completion.zig");
const Key = struct {
    fails: usize,
    calls: usize = 0,
    sleeps: usize = 0,
    pub fn id(self: *Key, buf: *completion.Id) ![]const u8 {
        self.calls += 1;
        if (self.calls <= self.fails) return error.BootId;
        buf.* = this_boot.*;
        return buf;
    }
    pub fn sleep(self: *Key) void {
        self.sleeps += 1;
    }
};

test "owner reader writes this boot's record once the key reads, within 60 s" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const top = try scratch(a);
    defer clear(a, top);
    try t.expectEqual(@as(c_int, 0), sys.c.mkdir(try file(a, top, "/db"), 0o755));
    const dir = try file(a, top, "/db/rmxos");
    const rec = try file(a, top, "/db/rmxos/owner-seed.done");
    var bytes: [@sizeOf(completion.Id) + 1]u8 = undefined;
    // Three failed reads, then the key: the directory is made, the record
    // is the key, and no temporary file is left.
    var k = Key{ .fails = 3 };
    try t.expect(completion.finishAt(&k, dir, rec));
    try t.expectEqual(@as(usize, 3), k.sleeps);
    try t.expectEqualStrings(this_boot, completion.record(rec, &bytes).?);
    try t.expect(!sys.exists(try file(a, top, "/db/rmxos/owner-seed.done.new")));
    // A stale record is replaced whole.
    try sys.replace(a, rec, "1763371086:466771\n");
    k = Key{ .fails = 0 };
    try t.expect(completion.finishAt(&k, dir, rec));
    try t.expectEqualStrings(this_boot, completion.record(rec, &bytes).?);
    // A key that never reads: 600 polls of 100 ms, then nothing written.
    try t.expectEqual(@as(c_int, 0), sys.c.unlink(rec));
    k = Key{ .fails = std.math.maxInt(usize) };
    try t.expect(!completion.finishAt(&k, dir, rec));
    try t.expectEqual(@as(usize, 600), k.sleeps);
    try t.expectEqual(@as(usize, 601), k.calls);
    try t.expect(completion.record(rec, &bytes) == null);
    // No parent for the directory: refused, nothing written.
    k = Key{ .fails = 0 };
    try t.expect(!completion.finishAt(&k, try file(a, top, "/none/rmxos"), try file(a, top, "/none/rmxos/owner-seed.done")));
}

test "owner reader: no RMXOWNER volume is silent on a root without /private" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const top = try scratch(a);
    defer clear(a, top);
    const root = try file(a, top, "/root");
    try t.expectEqual(@as(c_int, 0), sys.c.mkdir(root, 0o755));
    const ctx = sys.Ctx{ .a = a, .root = top, .fixture = true };
    try t.expect(!try seed.wanted(ctx, root, try file(a, top, "/no-volume")));
    // With a volume the owner check follows; on such a root it cannot read
    // /private/etc, which the reader once hit first on every boot.
    const volume = try file(a, top, "/volume");
    try sys.replace(a, volume, "");
    try t.expectError(error.Open, seed.wanted(ctx, root, volume));
}

fn refusedPool(name: []const u8) !void {
    var o = try ri.parse(&args);
    o.pool = name;
    try t.expectError(error.InvalidPool, ri.validate(o));
}
fn acceptedPool(name: []const u8) !void {
    var o = try ri.parse(&args);
    o.pool = name;
    try ri.validate(o);
}
fn swapSize(size: []const u8, refused: bool) !void {
    var o = try ri.parse(&args);
    o.swap = size;
    if (refused) try t.expectError(error.InvalidSwap, ri.validate(o)) else try ri.validate(o);
}
test "reserved pool mirror refuses before writes" {
    try refusedPool("mirror");
}
test "reserved pool mirrorless refuses before writes" {
    try refusedPool("mirrorless");
}
test "reserved pool raidz1 refuses before writes" {
    try refusedPool("raidz1");
}
test "reserved pool draidx refuses before writes" {
    try refusedPool("draidx");
}
test "reserved pool spare refuses before writes" {
    try refusedPool("spare");
}
test "reserved pool log refuses before writes" {
    try refusedPool("log");
}
test "zero swap 0m refuses before writes" {
    try swapSize("0m", true);
    try swapSize("0000m", true);
}
test "zero swap 0g refuses before writes" {
    try swapSize("0g", true);
}
test "pool logs is allowed" {
    try acceptedPool("logs");
}
test "pool Mirror is allowed (case sensitive reservation)" {
    try acceptedPool("Mirror");
}
test "pool Pool is allowed" {
    try acceptedPool("Pool");
}
test "swap 1m is allowed" {
    try swapSize("1m", false);
}

test "image profile disk is the default" {
    const o = try ri.parse(&.{ "--disk", "md5", "--catalog", "/c" });
    try t.expectEqualStrings("Pool", o.pool);
    try t.expectEqualStrings("comconsole,efi", o.console);
}
test "image profile live has its own pool" {
    const o = try ri.parse(&.{ "--disk", "md5", "--catalog", "/c", "--profile", "live" });
    try t.expectEqualStrings("Install-rmxOS", o.pool);
}
test "image profile vm parses" {
    const o = try ri.parse(&.{ "--disk", "md5", "--catalog", "/c", "--profile", "vm" });
    try t.expectEqualStrings("Pool", o.pool);
    try t.expectEqualStrings("comconsole", o.console);
    try t.expect(o.swap == null);
}
test "image options override profile independent of argument order" {
    const o = try ri.parse(&.{ "--disk", "md5", "--catalog", "/c", "--pool", "Custom", "--swap", "1m", "--console", "efi", "--profile", "live" });
    try t.expectEqualStrings("Custom", o.pool);
    try t.expectEqualStrings("efi", o.console);
    try t.expectEqualStrings("1m", o.swap.?);
}
test "image profile unknown is refused before writes" {
    try t.expectError(error.InvalidProfile, ri.parse(&.{ "--disk", "md5", "--catalog", "/c", "--profile", "broken" }));
}

test "vm profile refuses a root without the sealed mark" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(std.Io.Threaded.global_single_threaded.io(), ".", a);
    var o = try ri.parse(&.{ "--disk", "md5", "--catalog", "/c", "--profile", "vm" });
    o.altroot = root;
    try t.expectError(error.SealedImageRequired, ri.applyProfileData(.{ .a = a, .root = "", .fixture = false }, o));
}

test "profile data cannot blank a path held by the template" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(std.Io.Threaded.global_single_threaded.io(), ".", a);
    const ctx: @import("engine").sys.Ctx = .{ .a = a, .root = "", .fixture = false };
    var o = try ri.parse(&.{ "--disk", "md5", "--catalog", "/c" });
    o.altroot = root;
    o.profile = try ri.Profile.parse("pool=Pool\nconsole=efi\nswap=none\nowner=later\ndata=/private/etc/kept\n");
    const template = try ctx.z(try ctx.fmt("{s}/System/Library/Templates/Data/private/etc", .{root}));
    try @import("engine").sys.mkdirs(a, template);
    try @import("engine").sys.replace(a, try ctx.z(try ctx.fmt("{s}/kept", .{template})), "template bytes\n");
    try @import("engine").sys.mkdirs(a, try ctx.z(try ctx.fmt("{s}/private/etc", .{root})));
    const data_path = try ctx.z(try ctx.fmt("{s}/private/etc/kept", .{root}));
    try @import("engine").sys.replace(a, data_path, "installed bytes\n");
    try t.expectError(error.TemplateDataPathExists, ri.applyProfileData(ctx, o));
    try t.expectEqualStrings("installed bytes\n", try @import("engine").sys.read(a, data_path));
}

test "plan profile is sealed and ownerless" {
    const o = try ri.parse(&.{ "--disk", "md5", "--catalog", "/c", "--profile", "plan" });
    try t.expectEqualStrings("Pool", o.pool);
    try t.expectEqualStrings("comconsole", o.console);
    try t.expect(!o.owner_now and o.swap == null and o.profile.requires_sealed);
}

test "vm profile accepts the sealed mark and creates its marker" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(std.Io.Threaded.global_single_threaded.io(), ".", a);
    const ctx: @import("engine").sys.Ctx = .{ .a = a, .root = "", .fixture = false };
    var o = try ri.parse(&.{ "--disk", "md5", "--catalog", "/c", "--profile", "vm" });
    o.altroot = root;
    try @import("engine").sys.mkdirs(a, try ctx.z(try ctx.fmt("{s}/System/Library/Templates", .{root})));
    try @import("engine").sys.replace(a, try ctx.z(try ctx.fmt("{s}/System/Library/Templates/Data.build", .{root})), "commit\n");
    try ri.applyProfileData(ctx, o);
    try t.expect(@import("engine").sys.exists(try ctx.z(try ctx.fmt("{s}/private/var/db/firstboot", .{root}))));
}

test "profile data exclusive creation preserves an existing seed" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(std.Io.Threaded.global_single_threaded.io(), ".", a);
    const ctx: @import("engine").sys.Ctx = .{ .a = a, .root = "", .fixture = false };
    var o = try ri.parse(&.{ "--disk", "md5", "--catalog", "/c" });
    o.altroot = root;
    o.profile = try ri.Profile.parse("pool=Pool\nconsole=efi\nswap=none\nowner=later\ndata=/private/seed\n");
    try @import("engine").sys.mkdirs(a, try ctx.z(try ctx.fmt("{s}/private", .{root})));
    const path = try ctx.z(try ctx.fmt("{s}/private/seed", .{root}));
    try @import("engine").sys.replace(a, path, "keep seed\n");
    try t.expectError(error.ProfileDataPathExists, ri.applyProfileData(ctx, o));
    try t.expectEqualStrings("keep seed\n", try @import("engine").sys.read(a, path));
}

test "profile rc lines replace earlier assignments to the same key" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const template =
        \\# network defaults
        \\hostname="template"
        \\sshd_enable="YES"
        \\zfs_enable="NO"
        \\  zfs_enable="YES"
    ;
    const machine =
        \\# network defaults
        \\  zfs_enable="YES"
        \\ifconfig_DEFAULT="DHCP"
        \\sshd_enable="NO"
        \\
    ;
    for ([_][2][]const u8{
        .{ "live", machine ++ "hostname=\"rmxos-installer\"\n" },
        .{ "plan", machine },
    }) |case| {
        const p = try ri.Profile.builtin(case[0]);
        const conf = try owner.machineRcConf(a, template, try p.extras(a, "rc"));
        try t.expectEqualStrings(case[1], conf);
        try t.expectEqualStrings(
            "# network defaults\n  zfs_enable=\"YES\"\nhostname=\"owner-host\"\nifconfig_DEFAULT=\"DHCP\"\nsshd_enable=\"YES\"\nkld_list=\"mac_do\"\n",
            try owner.rcConf(a, conf, "owner-host"),
        );
    }
}

test "loader profile settings are single loader.env words" {
    const base = "pool=Pool\nconsole=efi\nswap=none\nowner=later\n";
    const word = "devmatch_blocklist=if_rtw88";
    const p = try ri.Profile.parse(base ++ "loader=" ++ word ++ "\n");
    const a = t.allocator;
    const actual = try p.extras(a, "loader");
    defer a.free(actual);
    try t.expectEqualStrings(word ++ "\n", actual);
    const max = "a=" ++ ("b" ** 125);
    _ = try ri.Profile.parse(base ++ "loader=" ++ max ++ "\n");
    for ([_][]const u8{
        "devmatch_blocklist=\"if_rtw88\"",
        "a='b'",
        "a=b c",
        "a=b\tc",
        "a=b ",
        "a=b\t",
        "-v",
        "-a=b",
        "=b",
        max ++ "b",
    }) |invalid| {
        const text = try std.fmt.allocPrint(a, base ++ "loader={s}\n", .{invalid});
        defer a.free(text);
        try t.expectError(error.InvalidProfile, ri.Profile.parse(text));
    }
    for ([_][]const u8{ "disk", "live", "vm", "plan" }) |name| _ = try ri.Profile.builtin(name);
}

test "profile data refuses a path through a template symlink before Data is written" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try scratch(a);
    defer clear(a, root);
    // The link's target is an empty directory: nothing named f exists there.
    const outside = try scratch(a);
    defer clear(a, outside);
    const ctx: @import("engine").sys.Ctx = .{ .a = a, .root = "", .fixture = false };
    var o = try ri.parse(&.{ "--disk", "md5", "--catalog", "/c" });
    o.altroot = root;
    o.profile = try ri.Profile.parse("pool=Pool\nconsole=efi\nswap=none\nowner=later\ndata=/private/var/db/linked/f\n");
    const db = try ctx.fmt("{s}/System/Library/Templates/Data/private/var/db", .{root});
    try sys.mkdirs(a, db);
    try t.expectEqual(@as(c_int, 0), sys.c.symlink(outside, try ctx.z(try ctx.fmt("{s}/linked", .{db}))));
    try t.expectError(error.TemplateDataPathLinked, ri.checkProfileRoot(ctx, o));
    try t.expectError(error.TemplateDataPathLinked, ri.applyProfileData(ctx, o));
    try t.expect(!sys.exists(try ctx.z(try ctx.fmt("{s}/private", .{root}))));
    try t.expect(!sys.exists(try ctx.z(try ctx.fmt("{s}/f", .{outside}))));
    // A link as the last component is refused the same way.
    o.profile = try ri.Profile.parse("pool=Pool\nconsole=efi\nswap=none\nowner=later\ndata=/private/var/db/linked\n");
    try t.expectError(error.TemplateDataPathLinked, ri.checkProfileRoot(ctx, o));
    // A real directory in the template still takes a new file.
    try sys.mkdirs(a, try ctx.fmt("{s}/real", .{db}));
    o.profile = try ri.Profile.parse("pool=Pool\nconsole=efi\nswap=none\nowner=later\ndata=/private/var/db/real/f\n");
    try ri.applyProfileData(ctx, o);
    try t.expect(sys.exists(try ctx.z(try ctx.fmt("{s}/private/var/db/real/f", .{root}))));
}

test "the ESP mounts on a new directory under the context's /tmp, not beside the alternate root" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const top = try scratch(a);
    defer clear(a, top);
    // A host run's context: its /tmp does not exist yet.
    const ctx = sys.Ctx{ .a = a, .root = top, .fixture = true };
    const one = try ri.espMount(ctx);
    const two = try ri.espMount(ctx);
    const prefix = try std.fmt.allocPrint(a, "{s}/tmp/rmxos-install-esp-", .{top});
    for ([_][:0]const u8{ one, two }) |dir| {
        try t.expect(std.mem.startsWith(u8, dir, prefix) and dir.len == prefix.len + 6);
        const d = dirent.opendir(dir) orelse return error.TestUnexpectedResult;
        defer _ = dirent.closedir(d);
        var entries: usize = 0;
        while (dirent.readdir(d)) |_| entries += 1;
        try t.expectEqual(@as(usize, 2), entries);
    }
    try t.expect(!std.mem.eql(u8, one, two));
    // The default alternate root's sibling is never made.
    const o = try ri.parse(&.{ "--disk", "md5", "--catalog", "/c" });
    try t.expect(std.mem.indexOf(u8, one, o.altroot) == null and std.mem.indexOf(u8, one, ".esp") == null);
}

fn expectPreservedRc(template: []const u8) !void {
    const later = "k=\"c\"\n";
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const want = try std.fmt.allocPrint(a, "{s}ifconfig_DEFAULT=\"DHCP\"\nsshd_enable=\"YES\"\n{s}", .{ template, later });
    try t.expectEqualStrings(want, try owner.machineRcConf(a, template, later));
}

test "machine rc preserves continued assignments and blank lines" {
    try expectPreservedRc("# settings\n\nk=\"a \\\n b\"\n");
    try expectPreservedRc("other=\"a \\\nk=b\\\n c\"\n");
}

test "machine rc preserves multiple assignments and semicolons" {
    try expectPreservedRc("k=\"a\" j=\"b\"\n");
    try expectPreservedRc("k=\"a\"; j=\"b\"\n");
}

test "machine rc preserves export assignments" {
    try expectPreservedRc("export k=\"a\"\n");
}

test "machine rc preserves machine comments while dropping template owner assignments" {
    const defaults = "ifconfig_DEFAULT=\"DHCP\"\nsshd_enable=\"YES\"\n";
    const kept = "ntpd_enable=\"YES\" # note\n";
    for ([_][]const u8{
        "hostname=\"t\" # note\n",
        "hostname=\"t\" # this backslash is in a comment \\\n",
        "hostname=t\\\\\n",
        "export\t hostname=\"t\"\n",
        "sshd_enable=NO; service sshd stop\n",
        "ifconfig_DEFAULT=NO hostname=\"t\"\n",
        "kld_list=\"a b\" # note\n",
    }) |prefix| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const template = try std.mem.concat(a, u8, &.{ prefix, kept });
        try t.expectEqualStrings(kept ++ defaults, try owner.machineRcConf(a, template, ""));
    }
}

test "machine rc preserves the setting after a continued owner assignment" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const kept = "ntpd_enable=\"YES\" # note\n";
    const want = kept ++ "ifconfig_DEFAULT=\"DHCP\"\nsshd_enable=\"YES\"\n";
    for ([_][]const u8{
        "hostname=\"a \\\n b \\\n c\"\n" ++ kept,
        "export kld_list=\"a \\\n b \\\n c\"\n" ++ kept,
    }) |template| {
        try t.expectEqualStrings(want, try owner.machineRcConf(arena.allocator(), template, ""));
    }
}

test "machine rc drops adjacent hostname and kld_list with comments" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const template = "hostname=\"t\" # note\nkld_list=\"a b\" # note\n";
    const want = "ifconfig_DEFAULT=\"DHCP\"\nsshd_enable=\"YES\"\n";
    try t.expectEqualStrings(want, try owner.machineRcConf(arena.allocator(), template, ""));
}

test "loader rejects a carriage return in its name" {
    const base = "pool=Pool\nconsole=efi\nswap=none\nowner=later\n";
    try t.expectError(error.InvalidProfile, ri.Profile.parse(base ++ "loader=a\r=b\n"));
}

test "loader rejects a carriage return in its value" {
    const base = "pool=Pool\nconsole=efi\nswap=none\nowner=later\n";
    try t.expectError(error.InvalidProfile, ri.Profile.parse(base ++ "loader=a=b\rc\n"));
}

test "loader rejects other control bytes" {
    const base = "pool=Pool\nconsole=efi\nswap=none\nowner=later\n";
    for ([_][]const u8{ "a=\x1f", "a=\x7f", "a=b\r" }) |word| {
        const text = try std.fmt.allocPrint(t.allocator, base ++ "loader={s}\n", .{word});
        defer t.allocator.free(text);
        try t.expectError(error.InvalidProfile, ri.Profile.parse(text));
    }
}

const loader_conf_profile = "pool=Pool\nconsole=efi\nswap=none\nowner=later\n";

test "loader_conf profile accepts a quoted microcode setting" {
    const line = "cpu_microcode_load=\"YES\"";
    const profile = try ri.Profile.parse(loader_conf_profile ++ "loader_conf=" ++ line ++ "\n");
    const extra = try profile.extras(t.allocator, "loader_conf");
    defer t.allocator.free(extra);
    try t.expectEqualStrings(line ++ "\n", extra);
}

test "loader_conf profile rejects invalid assignments" {
    for ([_][]const u8{ "a=b", "a=\"b\"c\"", "-a=\"b\"", "a=\"b\rc\"", "a=\"b\"\r", "a=\"b\x7fc\"" }) |line| {
        const text = try std.fmt.allocPrint(t.allocator, loader_conf_profile ++ "loader_conf={s}\n", .{line});
        defer t.allocator.free(text);
        try t.expectError(error.InvalidProfile, ri.Profile.parse(text));
    }
}

fn expectInvalidLoaderConf(comptime line: []const u8) !void {
    try t.expectError(error.InvalidProfile, ri.Profile.parse(loader_conf_profile ++ "loader_conf=" ++ line ++ "\n"));
}

test "loader_conf syntax rejects a leading underscore" {
    try expectInvalidLoaderConf("_a=\"b\"");
}

test "loader_conf syntax rejects a trailing backslash" {
    try expectInvalidLoaderConf("a=\"x\\\"");
}

test "loader_conf syntax rejects a trailing dollar sign" {
    try expectInvalidLoaderConf("a=\"$\"");
}

test "loader_conf syntax rejects an unclosed variable" {
    try expectInvalidLoaderConf("a=\"${x\"");
}

test "loader_conf syntax rejects an empty braced variable" {
    try expectInvalidLoaderConf("a=\"${}\"");
}

test "loader_conf syntax rejects a hyphen after a dollar sign" {
    try expectInvalidLoaderConf("a=\"$-\"");
}

test "loader_conf syntax preserves accepted names, escapes and variable references" {
    const assignments = [_][]const u8{
        "a=\"C:\\new\"",
        "a=\"${module_blacklist} foo\"",
        "a=\"$x\"",
        "a1=\"b\"",
        "a=\"\\$\"",
        "a=\"x\\\\\"",
    };
    inline for (assignments) |line| {
        const profile = try ri.Profile.parse(loader_conf_profile ++ "loader_conf=" ++ line ++ "\n");
        const extra = try profile.extras(t.allocator, "loader_conf");
        defer t.allocator.free(extra);
        try t.expectEqualStrings(line ++ "\n", extra);
    }
}

test "loader_conf profile writes Data settings in order and skips an empty profile" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(std.Io.Threaded.global_single_threaded.io(), ".", a);
    const ctx: sys.Ctx = .{ .a = a, .root = "", .fixture = false };
    const path = try ctx.z(try ctx.fmt("{s}/private/etc/loader.conf", .{root}));
    var o = try ri.parse(&.{ "--disk", "md5", "--catalog", "/c" });
    o.altroot = root;

    for ([_][]const u8{ "disk", "live", "vm", "plan" }) |name| {
        const profile = try ri.Profile.builtin(name);
        try t.expectEqualStrings("", try profile.extras(a, "loader_conf"));
    }
    try ri.applyProfileData(ctx, o);
    try t.expect(!sys.exists(path));

    o.profile = try ri.Profile.parse(loader_conf_profile ++
        "loader_conf=rmxos_loader_probe=\"op901\"\nloader=boot_verbose=YES\nloader_conf=cpu_microcode_load=\"YES\"\n");
    try ri.applyProfileData(ctx, o);
    try t.expectEqualStrings("rmxos_loader_probe=\"op901\"\ncpu_microcode_load=\"YES\"\n", try sys.read(a, path));
    // With swap the installer's own line is first, so a profile can change it.
    o.swap = "auto";
    try ri.applyProfileData(ctx, o);
    try t.expectEqualStrings(ri.swap_loader_conf ++ "rmxos_loader_probe=\"op901\"\ncpu_microcode_load=\"YES\"\n", try sys.read(a, path));
    o.swap = null;
    try ri.applyProfileData(ctx, o);
    var st: sys.c.struct_stat = undefined;
    try t.expectEqual(@as(c_int, 0), sys.c.lstat(path, &st));
    try t.expectEqual(@as(sys.c.mode_t, 0o644), st.st_mode & 0o777);
    if (sys.c.geteuid() == 0) {
        try t.expectEqual(@as(sys.c.uid_t, 0), st.st_uid);
        try t.expectEqual(@as(sys.c.gid_t, 0), st.st_gid);
    }
}

test "auto swap caps memory and disk space in whole MiB" {
    const gib = 1024 * 1024 * 1024;
    for ([_]struct { memory: u64, large: u64, small: u64 }{
        .{ .memory = 4 * gib, .large = 4096, .small = 1024 },
        .{ .memory = 16 * gib, .large = 4096, .small = 1024 },
        .{ .memory = gib, .large = 2048, .small = 1024 },
    }) |case| {
        try t.expectEqual(case.large, ri.autoSwapMib(case.memory, 40 * gib));
        try t.expectEqual(case.small, ri.autoSwapMib(case.memory, 10 * gib));
    }
    try t.expectEqual(@as(u64, 8192), ri.autoSwapMib(16 * gib, 100 * gib));
    try t.expectEqual(@as(u64, 1024), ri.autoSwapMib(4 * gib, 10 * gib + 9 * 1024 * 1024));
    try ri.validate(try ri.parse(&.{ "--disk", "md0", "--catalog", "/catalog", "--swap", "auto" }));
    for ([_][]const u8{ "disk", "live", "vm", "plan" }) |name| {
        try t.expectEqual(@as(?[]const u8, null), (try ri.Profile.builtin(name)).swap);
    }
}

test "swap fstab keeps template lines and writes the GPT device once" {
    const existing = "# template\n/dev/other none swap sw 0 0";
    const uuid = "812d8bc8-cf3b-4899-855a-b2dc1dc831c1";
    const line = "/dev/gptid/812d8bc8-cf3b-4899-855a-b2dc1dc831c1 none swap sw 0 0\n";
    const want = existing ++ "\n" ++ line;
    for ([_][]const u8{ existing, want, want ++ line }) |input| {
        const actual = try ri.swapFstab(t.allocator, input, uuid);
        defer t.allocator.free(actual);
        try t.expectEqualStrings(want, actual);
    }
}

test "swap UUID lookup selects the exact provider" {
    const listed =
        \\Geom name: md5
        \\Providers:
        \\1. Name: md5p1
        \\   rawuuid: 240b0e9b-7410-4f3a-ac65-922882575dcc
        \\2. Name: md5p2
        \\   rawuuid: 812d8bc8-cf3b-4899-855a-b2dc1dc831c1
        \\   label: Pool-swap
        \\3. Name: md5p3
        \\   rawuuid: invalid
        \\Consumers:
        \\1. Name: md5
    ;
    try t.expectEqualStrings("812d8bc8-cf3b-4899-855a-b2dc1dc831c1", try ri.partitionUuid(listed, "md5p2"));
    for ([_][]const u8{ "md5", "md5p", "md5p3", "md5p20" }) |provider|
        try t.expectError(error.GpartUuid, ri.partitionUuid(listed, provider));
}

const FirmwareRecorder = struct {
    a: std.mem.Allocator,
    method: []const u8,
    fail: ?[]const u8 = null,
    missing: ?[]const u8 = null,
    unreadable_create: bool = false,
    calls: std.ArrayList([]const u8) = .empty,

    pub fn exists(self: *FirmwareRecorder, path: [:0]const u8) bool {
        self.calls.append(self.a, path) catch unreachable;
        return !std.mem.eql(u8, path, self.missing orelse "");
    }

    pub fn capture(self: *FirmwareRecorder, argv: []const []const u8) ![]const u8 {
        try self.calls.append(self.a, try std.mem.join(self.a, " ", argv));
        if (std.mem.eql(u8, argv[0], "/sbin/sysctl")) return self.method;
        if (std.mem.eql(u8, argv[1], self.fail orelse "")) {
            sys.failure = "firmware command refused";
            return error.CommandFailed;
        }
        if (std.mem.eql(u8, argv[1], "--list")) return "8be4df61-93ca-11d2-aa0d-00e098032b8c-Boot0009\n" ++
            "8be4df61-93ca-11d2-aa0d-00e098032b8c-Boot000A\n" ++
            "8be4df61-93ca-11d2-aa0d-00e098032b8c-Boot001a\n" ++
            "8be4df61-93ca-11d2-aa0d-00e098032b8c-Boot00FF\n" ++
            "8be4df61-93ca-11d2-aa0d-00e098032b8c-BootOrder\n" ++
            "11111111-2222-3333-4444-555555555555-Boot005A\n";
        if (std.mem.eql(u8, argv[1], "--print")) {
            const old_entry = "\x01\x00\x00\x00\x04\x00r\x00m\x00x\x00O\x00S\x00";
            if (std.mem.endsWith(u8, argv[5], "Boot00FF")) return old_entry ++ " \x00X\x00\x00\x00";
            return old_entry ++ "\x00\x00";
        }
        if (std.mem.eql(u8, argv[1], "--create"))
            return if (self.unreadable_create) "" else "BootOrder  : 001A, 0009, 00FF\n Boot001A* rmxOS\n+Boot0009* rmxOS\n Boot00FF* rmxOS X\n";
        return "";
    }
};

test "firmware profile accepts only one entry or none setting" {
    const profile = "pool=Pool\nconsole=efi\nswap=none\nowner=later\n";
    try t.expectEqual(ri.Profile.Firmware.none, (try ri.Profile.parse(profile)).firmware);
    try t.expectEqual(ri.Profile.Firmware.none, (try ri.Profile.parse(profile ++ "firmware=none\n")).firmware);
    try t.expectEqual(ri.Profile.Firmware.entry, (try ri.Profile.parse(profile ++ "firmware=entry\n")).firmware);
    try t.expectError(error.InvalidProfile, ri.Profile.parse(profile ++ "firmware=yes\n"));
    try t.expectError(error.InvalidProfile, ri.Profile.parse(profile ++ "firmware=none\nfirmware=entry\n"));
}

test "firmware commands replace exact labels and select the active entry" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ctx = sys.Ctx{ .a = a, .root = "", .fixture = false };
    var exec = FirmwareRecorder{ .a = a, .method = "UEFI\n" };
    const preflight = try ri.firmwarePreflight(ctx, try ri.Profile.builtin("disk"), &exec);
    try t.expect(preflight == .ready);
    const result = ri.firmwareEntry(ctx, "/tmp/test esp", preflight, &exec);
    try t.expectEqualStrings("firmware entry Boot001A selected for next boot", result);
    const expected = [_][]const u8{
        "/sbin/sysctl -n machdep.bootmethod",
        "/usr/sbin/efibootmgr",
        "/usr/sbin/efivar",
        "/usr/sbin/efivar --list",
        "/usr/sbin/efibootmgr --create --activate --label rmxOS --loader /tmp/test esp/efi/freebsd/loader.efi",
        "/usr/sbin/efibootmgr --bootnext --bootnum 001A",
        "/usr/sbin/efivar --list",
        "/usr/sbin/efivar --print --binary --no-name --name 8be4df61-93ca-11d2-aa0d-00e098032b8c-Boot0009",
        "/usr/sbin/efibootmgr --delete --bootnum 0009",
        "/usr/sbin/efivar --print --binary --no-name --name 8be4df61-93ca-11d2-aa0d-00e098032b8c-Boot000A",
        "/usr/sbin/efibootmgr --delete --bootnum 000A",
        "/usr/sbin/efivar --print --binary --no-name --name 8be4df61-93ca-11d2-aa0d-00e098032b8c-Boot00FF",
    };
    try t.expectEqual(expected.len, exec.calls.items.len);
    for (expected, exec.calls.items) |want, got| try t.expectEqualStrings(want, got);
}

test "firmware commands are skipped for BIOS, vm and host fixtures" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ctx = sys.Ctx{ .a = a, .root = "", .fixture = false };
    const disk = try ri.Profile.builtin("disk");
    var bios = FirmwareRecorder{ .a = a, .method = "BIOS\n" };
    try t.expectEqualStrings("no firmware entry (boot method BIOS)", (try ri.firmwarePreflight(ctx, disk, &bios)).skip);
    try t.expectEqual(@as(usize, 1), bios.calls.items.len);
    try t.expectEqualStrings("/sbin/sysctl -n machdep.bootmethod", bios.calls.items[0]);
    var uefi = FirmwareRecorder{ .a = a, .method = "UEFI\n" };
    for ([_][]const u8{ "live", "vm", "plan" }) |name| {
        try t.expectEqualStrings("no firmware entry (profile)", (try ri.firmwarePreflight(ctx, try ri.Profile.builtin(name), &uefi)).skip);
    }
    try t.expectEqualStrings("no firmware entry (host fixture)", (try ri.firmwarePreflight(.{ .a = a, .root = "/fixture", .fixture = true }, disk, &uefi)).skip);
    try t.expectEqual(@as(usize, 0), uefi.calls.items.len);
}

test "firmware commands refuse before disk writes when preflight fails" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ctx = sys.Ctx{ .a = a, .root = "", .fixture = false };
    const disk = try ri.Profile.builtin("disk");
    var exec = FirmwareRecorder{ .a = a, .method = "UEFI\n", .fail = "--list" };
    try t.expectEqualStrings("/usr/sbin/efivar --list: firmware command refused; nothing written", (try ri.firmwarePreflight(ctx, disk, &exec)).refusal);
    try t.expectEqual(@as(usize, 4), exec.calls.items.len);
    try t.expectEqualStrings("/usr/sbin/efivar --list", exec.calls.items[3]);
    for ([_][]const u8{ "/usr/sbin/efibootmgr", "/usr/sbin/efivar" }, 2..) |path, count| {
        exec.calls.clearRetainingCapacity();
        exec.missing = path;
        const want = try std.fmt.allocPrint(a, "{s} is unavailable; nothing written", .{path});
        try t.expectEqualStrings(want, (try ri.firmwarePreflight(ctx, disk, &exec)).refusal);
        try t.expectEqual(count, exec.calls.items.len);
    }
}

fn expectFirmwareFailure(fail: ?[]const u8, steps: []const []const u8, closing: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ctx = sys.Ctx{ .a = a, .root = "", .fixture = false };
    const disk = try ri.Profile.builtin("disk");
    var exec = FirmwareRecorder{ .a = a, .method = "UEFI\n" };
    const preflight = try ri.firmwarePreflight(ctx, disk, &exec);
    exec.fail = fail;
    exec.unreadable_create = fail == null;
    exec.calls.clearRetainingCapacity();
    const result = ri.firmwareEntry(ctx, "/esp", preflight, &exec);
    try t.expectEqual(steps.len, exec.calls.items.len);
    for (exec.calls.items, steps) |call, step| {
        var words = std.mem.tokenizeScalar(u8, call, ' ');
        _ = words.next();
        try t.expectEqualStrings(step, words.next().?);
    }
    const summary = try ri.installSummary(a, .{ .console = "efi" }, "rmxOS", "md5", "Pool/System/main", result);
    try t.expectEqualStrings(closing, summary);
}

const firmware_summary_prefix = "Installed rmxOS on md5: pool Pool boots Pool/System/main; no first user yet; console efi; ";
const firmware_cleanup_summary = firmware_summary_prefix ++
    "firmware entry Boot001A selected for next boot; older entries not all removed (firmware command refused).\n";

test "firmware summary after create fails" {
    try expectFirmwareFailure("--create", &.{"--create"}, firmware_summary_prefix ++
        "no firmware entry in the boot order (firmware command refused).\n");
}

test "firmware summary after create returns no boot number" {
    try expectFirmwareFailure(null, &.{"--create"}, firmware_summary_prefix ++
        "firmware entry created, number not read (FirmwareEntryNotFound).\n");
}

test "firmware summary after bootnext fails without cleanup" {
    try expectFirmwareFailure("--bootnext", &.{ "--create", "--bootnext" }, firmware_summary_prefix ++
        "firmware entry Boot001A first in the boot order; next boot not set (firmware command refused).\n");
}

test "firmware summary after cleanup listing fails" {
    try expectFirmwareFailure("--list", &.{ "--create", "--bootnext", "--list" }, firmware_cleanup_summary);
}

test "firmware summary after cleanup print fails" {
    try expectFirmwareFailure("--print", &.{ "--create", "--bootnext", "--list", "--print" }, firmware_cleanup_summary);
}

test "firmware summary after cleanup delete fails" {
    try expectFirmwareFailure("--delete", &.{ "--create", "--bootnext", "--list", "--print", "--delete" }, firmware_cleanup_summary);
}
