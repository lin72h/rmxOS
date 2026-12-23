const std = @import("std");
const machine = @import("machine.zig");
const wire = @import("wire.zig");
const timeline = @import("timeline.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Reply = wire.Reply;
const Route = wire.Route;
const Step = wire.Step;
const Value = wire.Value;
const eq = wire.eq;

const mode = "dry-run";
const base_commit = "037de5d0d52c";
const versions = .{ .contract = wire.version, .installerBuild = "rmxos-installer-" ++ wire.version, .baseImageCommit = base_commit };
const boot_environment = "Pool/System/Tag-" ++ base_commit[0..7];
const planner = machine.plan;

// The 0.6.0 golden answer above holds for a fixture without a catalog; with
// the medium's catalog the release identity comes from its full commit.
const Versions = struct { contract: []const u8, installerBuild: []const u8, baseImageCommit: []const u8 };
fn versionsOf(snapshot: machine.Snapshot) Versions {
    const commit = if (snapshot.planning) |p| p.release.commit.?[0..12] else base_commit;
    return .{ .contract = versions.contract, .installerBuild = versions.installerBuild, .baseImageCommit = commit };
}
const Digest = [32]u8;

const Pairing = struct {
    code: [6]u8 = undefined,
    issued: std.StaticBitSet(1_000_000) = .initEmpty(),
    attempts: u8 = 0,
    used: bool = false,

    fn issue(pairing: *Pairing, io: Io) !void {
        if (pairing.issued.count() == 1_000_000) return error.ConsoleCodesExhausted;
        while (true) {
            var random: u32 = undefined;
            try io.randomSecure(std.mem.asBytes(&random));
            if (random >= 4_294_000_000) continue;
            const code = random % 1_000_000;
            if (pairing.issued.isSet(code)) continue;
            pairing.issued.set(code);
            _ = try std.fmt.bufPrint(&pairing.code, "{d:0>6}", .{code});
            pairing.attempts = 0;
            pairing.used = false;
            return;
        }
    }

    const Claim = union(enum) { paired, wrong: u8, locked: []const u8 };

    fn claim(pairing: *Pairing, code: []const u8, running: bool, written: bool) Claim {
        if (written) return .{ .locked = "install-started" };
        if (running) return .{ .locked = "install-running" };
        if (pairing.attempts == 5) return .{ .locked = "attempts-exhausted" };
        if (pairing.used) return .{ .locked = "code-used" };
        if (code.len == 6 and std.crypto.timing_safe.eql([6]u8, pairing.code, code[0..6].*)) {
            pairing.used = true;
            return .paired;
        }
        pairing.attempts += 1;
        if (pairing.attempts == 5) return .{ .locked = "attempts-exhausted" };
        return .{ .wrong = 5 - pairing.attempts };
    }
};

const Answer = struct {
    arena: std.heap.ArenaAllocator,
    public: ?Value = null,

    fn replace(answer: *Answer, input: anytype) !void {
        var next = std.heap.ArenaAllocator.init(answer.arena.child_allocator);
        errdefer next.deinit();
        const a = next.allocator();
        const bytes = try std.json.Stringify.valueAlloc(a, input, .{});
        const value = try std.json.parseFromSliceLeaky(Value, a, bytes, .{});
        answer.arena.deinit();
        answer.* = .{ .arena = next, .public = value };
    }
};

// The tokens given out, by their digests, oldest first. One that has paired
// stays; of the others only the newest are kept, since anybody can ask for one.
const Clients = struct {
    const unpaired_limit = 1024;

    known: std.AutoArrayHashMapUnmanaged(Digest, struct { paired: bool }) = .empty,
    unpaired: usize = 0,

    fn contains(clients: *const Clients, token: Digest) bool {
        return clients.known.contains(token);
    }

    fn add(clients: *Clients, a: Allocator, token: Digest) !void {
        try clients.known.putNoClobber(a, token, .{ .paired = false });
        clients.unpaired += 1;
        if (clients.unpaired <= unpaired_limit) return;
        const oldest = for (clients.known.values(), 0..) |client, index| {
            if (!client.paired) break index;
        } else unreachable;
        clients.known.orderedRemoveAt(oldest);
        clients.unpaired -= 1;
    }

    fn setPaired(clients: *Clients, token: Digest) void {
        const client = clients.known.getPtr(token).?;
        if (client.paired) return;
        client.paired = true;
        clients.unpaired -= 1;
    }
};

const State = struct {
    mode: []const u8 = mode,
    sessionId: []const u8,
    stepReached: Step,
    access: enum { paired, @"read-only" },
    installStarted: bool,
    firstWrite: bool,
};

const Journal = struct {
    entries: std.ArrayList([]const u8) = .empty,
    terminal: bool = false,

    fn append(journal: *Journal, a: Allocator, event: anytype) !void {
        const id = journal.entries.items.len + 1;
        const frame = try std.fmt.allocPrint(a, "id: {d}\ndata: {f}\n\n", .{
            id, std.json.fmt(.{ .id = id, .event = event }, .{}),
        });
        errdefer a.free(frame);
        try journal.entries.append(a, frame);
    }
};

pub const Service = struct {
    a: Allocator,
    io: Io,
    provider: machine.Provider,
    lists: machine.Lists,
    engine: timeline.Engine,
    mutex: Io.Mutex = .init,
    pairing: Pairing = .{},
    clients: Clients = .{},
    session_id: [36]u8 = undefined,
    owner: ?Digest = null,
    disk: Answer,
    system: Answer,
    network: Answer,
    account: Answer,
    password: [128]u8 = @splat(0),
    password_len: usize = 0,
    journal: Journal = .{},
    logs: std.ArrayList([]const u8) = .empty,
    running: bool = false,
    attempt: usize = 0,
    first_write: bool = false,
    report: ?Value = null,
    // The planned boot environment and release commit for the Done report,
    // set when an install starts from a plan.
    release_be: ?[]u8 = null,
    release_commit: ?[]u8 = null,

    pub fn init(a: Allocator, io: Io, provider: machine.Provider, lists: machine.Lists, engine: timeline.Engine) !Service {
        var service: Service = .{
            .a = a,
            .io = io,
            .provider = provider,
            .lists = lists,
            .engine = engine,
            .disk = .{ .arena = .init(a) },
            .system = .{ .arena = .init(a) },
            .network = .{ .arena = .init(a) },
            .account = .{ .arena = .init(a) },
        };
        var random: [16]u8 = undefined;
        try io.randomSecure(&random);
        random[6] = (random[6] & 0x0f) | 0x40;
        random[8] = (random[8] & 0x3f) | 0x80;
        const hex = std.fmt.bytesToHex(random, .lower);
        _ = try std.fmt.bufPrint(&service.session_id, "{s}-{s}-{s}-{s}-{s}", .{ hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..32] });
        return service;
    }

    pub fn issueCode(service: *Service) ![6]u8 {
        try service.mutex.lock(service.io);
        defer service.mutex.unlock(service.io);
        try service.pairing.issue(service.io);
        return service.pairing.code;
    }

    fn step(service: *const Service) Step {
        if (service.report != null) return .finish;
        if (service.running) return .install;
        if (service.owner == null) return .session;
        if (service.disk.public == null) return .disk;
        if (service.system.public == null) return .system;
        if (service.network.public == null) return .network;
        if (service.account.public == null) return .account;
        return .review;
    }

    fn owns(service: *const Service, token: Digest) bool {
        return if (service.owner) |owner| std.crypto.timing_safe.eql(Digest, owner, token) else false;
    }

    fn state(service: *const Service, token: Digest) State {
        return .{
            .sessionId = &service.session_id,
            .stepReached = service.step(),
            .access = if (service.owns(token)) .paired else .@"read-only",
            .installStarted = service.running or service.report != null,
            .firstWrite = service.first_write,
        };
    }

    fn allowed(service: *const Service, target: Step, exact: bool) bool {
        const current = service.step();
        if (exact) return current == target;
        return @intFromEnum(current) >= @intFromEnum(target) and @intFromEnum(current) <= @intFromEnum(Step.review);
    }

    fn outOfOrder(service: *const Service, a: Allocator, step_attempted: Step) !Reply {
        return Reply.make(a, .conflict, .{ ._tag = "StepOutOfOrder", .expected = service.step(), .actual = step_attempted });
    }

    fn notPaired(a: Allocator, message: []const u8) !Reply {
        return Reply.make(a, .forbidden, .{ ._tag = "NotPaired", .message = message });
    }

    fn tokenDigest(text: []const u8) Digest {
        var out: Digest = undefined;
        std.crypto.hash.sha2.Sha256.hash(text, &out, .{});
        return out;
    }

    fn emit(service: *Service, item: anytype) !void {
        try service.journal.append(service.a, item);
    }

    fn phase(service: *Service, name: []const u8, fraction: f64) !void {
        try service.emit(.{ ._tag = "Phase", .phase = name });
        try service.emit(.{ ._tag = "Progress", .fraction = fraction });
    }

    fn log(service: *Service, level: []const u8, line: []const u8) !void {
        const retained = try service.a.dupe(u8, line);
        errdefer service.a.free(retained);
        try service.logs.ensureUnusedCapacity(service.a, 1);
        try service.emit(.{ ._tag = "Log", .level = level, .line = line });
        service.logs.appendAssumeCapacity(retained);
    }

    const Report = struct {
        outcome: []const u8,
        reason: ?[]const u8 = null,
        message: ?[]const u8 = null,
        log: ?[]const []const u8 = null,
        attempt: ?usize = null,
        bootEnvironment: ?[]const u8 = null,
        installerBuild: ?[]const u8 = null,
        baseImageCommit: ?[]const u8 = null,
    };

    fn reportValue(a: Allocator, report: Report) !Value {
        const bytes = try std.json.Stringify.valueAlloc(a, report, .{ .emit_null_optional_fields = false });
        defer a.free(bytes);
        return std.json.parseFromSliceLeaky(Value, a, bytes, .{ .allocate = .alloc_always });
    }

    fn failAttempt(service: *Service, preparing: bool, message: []const u8) !void {
        try service.log("error", message);
        const report: Report = .{
            .outcome = "failure",
            .reason = if (preparing) "preparation-failed" else "install-failed",
            .message = message,
            .log = service.logs.items,
            .attempt = if (preparing) service.attempt else null,
        };
        service.running = false;
        if (preparing) {
            var scratch = std.heap.ArenaAllocator.init(service.a);
            defer scratch.deinit();
            try service.emit(.{ ._tag = "Failed", .report = try reportValue(scratch.allocator(), report) });
        } else {
            service.report = try reportValue(service.a, report);
            try service.emit(.{ ._tag = "Failed", .report = service.report.? });
            service.journal.terminal = true;
            service.clearPassword();
        }
    }

    fn clearPassword(service: *Service) void {
        std.crypto.secureZero(u8, &service.password);
        service.password_len = 0;
    }

    fn now(service: *Service) i64 {
        return Io.Clock.awake.now(service.io).toMilliseconds();
    }

    fn advance(service: *Service) !void {
        const time = service.now();
        while (service.running) {
            const signal = try service.engine.poll(time) orelse break;
            switch (signal) {
                .phase => |phase_name| try service.emit(.{ ._tag = "Phase", .phase = phase_name }),
                .progress => |fraction| try service.emit(.{ ._tag = "Progress", .fraction = fraction }),
                .log => |entry| try service.log(@tagName(entry.level), entry.line),
                .first_write => {
                    service.first_write = true;
                    try service.emit(.{ ._tag = "FirstWrite", .disk = service.disk.public.? });
                },
                .install_failed => |message| try service.failAttempt(false, message),
                .preparation_failed => |message| try service.failAttempt(true, message),
                .done => {
                    service.report = try reportValue(service.a, .{
                        .outcome = "success",
                        .bootEnvironment = service.release_be orelse boot_environment,
                        .installerBuild = versions.installerBuild,
                        .baseImageCommit = service.release_commit orelse versions.baseImageCommit,
                    });
                    service.running = false;
                    try service.emit(.{ ._tag = "Done", .report = service.report.? });
                    service.journal.terminal = true;
                    service.clearPassword();
                },
            }
        }
    }

    pub fn tick(service: *Service) !void {
        try service.mutex.lock(service.io);
        defer service.mutex.unlock(service.io);
        try service.advance();
    }

    pub fn event(service: *Service, after: usize) !struct { frame: ?[]const u8, terminal: bool } {
        try service.mutex.lock(service.io);
        defer service.mutex.unlock(service.io);
        try service.advance();
        const entries = service.journal.entries.items;
        return .{
            .frame = if (after < entries.len) entries[after] else null,
            .terminal = service.journal.terminal and after >= entries.len,
        };
    }

    fn plan(service: *Service, a: Allocator) !Plan {
        const disk = service.disk.public.?;
        return .{
            .disk = disk,
            .system = service.system.public.?,
            .network = service.network.public.?,
            .account = service.account.public.?,
            .destructiveActions = .{
                try std.fmt.allocPrint(a, "Erase all existing partitions and data on {s}", .{disk.object.get("device").?.string}),
                "Write a new GPT partition table",
                "Create the EFI partition",
                "Create ZFS pool Pool in the remaining space, with lz4 compression and atime off",
                "Create boot environment " ++ boot_environment,
                "Create Pool/Data/private, Pool/Data/Users (case-insensitive, case-preserving), Pool/Data/Library and Pool/Data/local",
                "Write loader.efi; copy and configure rmxOS",
            },
        };
    }

    const Plan = struct {
        disk: Value,
        system: Value,
        network: Value,
        account: Value,
        destructiveActions: [7][]const u8,
        layout: @TypeOf(layout) = layout,
    };

    const layout = .{
        .partitionTable = "GPT",
        .alignmentBytes = 1048576,
        .partitions = .{ .{ .type = "efi", .sizeBytes = 260 * 1024 * 1024 }, .{ .type = "freebsd-zfs", .allocation = "remainder" } },
        .pool = .{ .name = "Pool", .compression = "lz4", .atime = "off" },
        .bootEnvironment = boot_environment,
        .dataDatasets = .{
            .{ .name = "Pool/Data/private", .mountpoint = "/private" },
            .{ .name = "Pool/Data/Users", .mountpoint = "/Users", .caseSensitivity = "insensitive", .casePreserving = true },
            .{ .name = "Pool/Data/Library", .mountpoint = "/Library" },
            .{ .name = "Pool/Data/local", .mountpoint = "/usr/local" },
        },
    };

    // The planner's refusal as the service answers it: the boot medium as
    // TargetIsBootMedium, every other refusal as InvalidRequest (400).
    fn planned(a: Allocator, snapshot: machine.Snapshot, device: []const u8) !union(enum) { plan: planner.Plan, reply: Reply } {
        switch (try snapshot.planFor(a, device)) {
            .plan => |p| return .{ .plan = p },
            .refusal => |r| {
                if (r.reason == .boot_medium) {
                    const index = snapshot.hardware.findDisk(device).?;
                    return .{ .reply = try Reply.make(a, .unprocessable_entity, .{ ._tag = "TargetIsBootMedium", .disk = snapshot.hardware.disks[index].identity() }) };
                }
                return .{ .reply = try Reply.invalid(a, r.message) };
            },
        }
    }

    fn diskMismatch(a: Allocator, expected: wire.Identity, received: wire.Identity) !Reply {
        return Reply.make(a, .conflict, .{ ._tag = "DiskIdentityMismatch", .expected = expected, .received = received });
    }

    fn checkDisk(a: Allocator, snapshot: machine.Snapshot, received: wire.Identity) !?Reply {
        const index = snapshot.hardware.findDisk(received.device) orelse return try Reply.invalid(a, "Unknown target device");
        const disk = snapshot.hardware.disks[index];
        if (disk.bootMedium) return try Reply.make(a, .unprocessable_entity, .{ ._tag = "TargetIsBootMedium", .disk = disk.identity() });
        if (!disk.identity().matches(received)) return try diskMismatch(a, disk.identity(), received);
        if (snapshot.checks[index].refusal) |reason| return try Reply.invalid(a, reason);
        return null;
    }

    fn checkSystem(service: *const Service, a: Allocator, system: Value) !?Reply {
        const zone = system.object.get("timeZone").?.string;
        const keyboard = system.object.get("keyboardLayout").?.string;
        if (!wire.contains(service.lists.time_zones, zone)) return try Reply.invalid(a, "Time zone is not in the installer's list");
        if (!service.lists.hasKeyboard(keyboard)) return try Reply.invalid(a, "Keyboard layout is not in the installer's list");
        return null;
    }

    const Request = struct {
        route: Route,
        token: []const u8,
        input: wire.Object,
        query: ?[]const u8 = null,
        last_id: ?[]const u8 = null,
    };

    pub fn handle(service: *Service, a: Allocator, request: Request) !Reply {
        try service.mutex.lock(service.io);
        defer service.mutex.unlock(service.io);
        try service.advance();
        const route = request.route;
        const input = request.input;
        var token = tokenDigest(request.token);
        const known = service.clients.contains(token);
        if (route != .session and route != .pair) {
            if (!known) return notPaired(a, "Obtain a browser token from session first");
            if (route.post() and !service.owns(token)) return notPaired(a, "This browser is read-only");
        }
        wire.validate(route, input) catch return Reply.invalid(a, "Request does not match the installer schema");

        switch (route) {
            .session, .pair => {
                const snapshot = try service.provider.read(a, service.io);
                if (!snapshot.hardware.cpu.x86_64_v3) return Reply.make(a, .unprocessable_entity, .{
                    ._tag = "UnsupportedCpu",
                    .minimum = "x86-64-v3",
                    .cpu = snapshot.hardware.cpu.model,
                });
                if ((route == .pair or request.token.len != 0) and !known) return notPaired(a, "Obtain a browser token from session first");
                if (route == .pair) {
                    switch (service.pairing.claim(input.get("code").?.string, service.running, service.first_write)) {
                        .locked => |reason| return Reply.make(a, .locked, .{ ._tag = "PairingLocked", .reason = reason }),
                        .wrong => |left| return Reply.make(a, .forbidden, .{ ._tag = "PairingCodeIncorrect", .attemptsLeft = left }),
                        .paired => {
                            const transfer = service.owner != null and !service.owns(token);
                            service.owner = token;
                            service.clients.setPaired(token);
                            try service.emit(.{ ._tag = "SessionChanged", .change = if (transfer) "transferred" else "paired" });
                            return Reply.ok(a, .{ .state = service.state(token) });
                        },
                    }
                }
                var new_token: [64]u8 = undefined;
                const text = if (request.token.len != 0) request.token else blk: {
                    var random: [32]u8 = undefined;
                    try service.io.randomSecure(&random);
                    new_token = std.fmt.bytesToHex(random, .lower);
                    token = tokenDigest(&new_token);
                    try service.clients.add(service.a, token);
                    break :blk &new_token;
                };
                return Reply.ok(a, .{ .mode = mode, .clientToken = text, .state = service.state(token), .hardware = snapshot.hardware, .versions = versionsOf(snapshot) });
            },
            .disks => {
                const snapshot = try service.provider.read(a, service.io);
                return Reply.ok(a, .{ .disks = snapshot.hardware.disks });
            },
            .draft => return Reply.ok(a, .{ .draft = .{
                .disk = service.disk.public,
                .system = service.system.public,
                .network = service.network.public,
                .account = service.account.public,
            } }),
            .keyboards => return Reply.ok(a, .{ .keyboards = service.lists.keyboards }),
            .timezones => return Reply.ok(a, .{ .timeZones = service.lists.time_zones }),
            .disk => {
                if (!service.allowed(.disk, false)) return service.outOfOrder(a, .disk);
                const snapshot = try service.provider.read(a, service.io);
                const selected = try wire.identity(input);
                if (try checkDisk(a, snapshot, selected)) |failure| return failure;
                if (snapshot.planning != null) switch (try planned(a, snapshot, selected.device)) {
                    .reply => |failure| return failure,
                    .plan => {},
                };
                try service.disk.replace(selected);
                return Reply.ok(a, .{ .disk = selected, .state = service.state(token) });
            },
            .system => {
                if (!service.allowed(.system, false)) return service.outOfOrder(a, .system);
                const system = input.get("system").?;
                if (try service.checkSystem(a, system)) |failure| return failure;
                try service.system.replace(system);
                return Reply.ok(a, .{ .system = system, .state = service.state(token) });
            },
            .network => {
                if (!service.allowed(.network, false)) return service.outOfOrder(a, .network);
                const network = input.get("network").?;
                const snapshot = try service.provider.read(a, service.io);
                if (!snapshot.hardware.hasInterface(network.object.get("interfaceId").?.string)) return Reply.invalid(a, "Unknown network interface");
                try service.network.replace(network);
                return Reply.ok(a, .{ .network = network, .state = service.state(token) });
            },
            .account => {
                if (!service.allowed(.account, false)) return service.outOfOrder(a, .account);
                const name = input.get("shortName").?.string;
                if (service.lists.reserved.contains(name)) return Reply.invalid(a, try std.fmt.allocPrint(a, "The account name \"{s}\" is reserved by the base image", .{name}));
                const password = if (input.get("password")) |value| value.string else "";
                if (service.password_len != 0 and password.len == 0) return Reply.invalid(a, "Editing this account requires a password");
                const keys = if (input.get("sshPublicKeys")) |value| value.array.items else &.{};
                const account = .{
                    .fullName = input.get("fullName").?.string,
                    .shortName = name,
                    .passwordSet = password.len != 0,
                    .sshPublicKeys = keys,
                    .uid = 501,
                    .group = "staff",
                    .memberOf = .{"wheel"},
                    .home = try std.fmt.allocPrint(a, "/Users/{s}", .{name}),
                };
                try service.account.replace(account);
                service.clearPassword();
                @memcpy(service.password[0..password.len], password);
                service.password_len = password.len;
                return Reply.ok(a, .{ .account = account, .state = service.state(token) });
            },
            .review => {
                if (!service.allowed(.review, true)) return service.outOfOrder(a, .review);
                const snapshot = try service.provider.read(a, service.io);
                if (snapshot.planning != null) {
                    const device = service.disk.public.?.object.get("device").?.string;
                    switch (try planned(a, snapshot, device)) {
                        .reply => |failure| return failure,
                        .plan => |p| {
                            const r = planner.review(a, p) catch return Reply.invalid(a, "The release name does not fit a boot environment");
                            return Reply.ok(a, .{ .plan = .{
                                .disk = service.disk.public.?,
                                .system = service.system.public.?,
                                .network = service.network.public.?,
                                .account = service.account.public.?,
                                .layout = r.layout,
                                .destructiveActions = r.destructiveActions,
                            }, .state = service.state(token) });
                        },
                    }
                }
                return Reply.ok(a, .{ .plan = try service.plan(a), .state = service.state(token) });
            },
            .install => {
                if (service.first_write) return Reply.make(a, .conflict, .{ ._tag = "InstallAlreadyStarted" });
                if (!service.allowed(.review, true)) return service.outOfOrder(a, .review);
                const received = try wire.identity(input);
                const selected = try std.json.parseFromValueLeaky(wire.Identity, a, service.disk.public.?, .{});
                if (!selected.matches(received)) return diskMismatch(a, selected, received);
                const snapshot = try service.provider.read(a, service.io);
                if (try checkDisk(a, snapshot, selected)) |failure| return failure;
                if (try service.checkSystem(a, service.system.public.?)) |failure| return failure;
                if (!snapshot.hardware.cpu.x86_64_v3 or
                    !snapshot.hardware.hasInterface(service.network.public.?.object.get("interfaceId").?.string) or
                    service.lists.reserved.contains(service.account.public.?.object.get("shortName").?.string))
                    return Reply.invalid(a, "Installation plan no longer matches the machine");
                if (snapshot.planning != null) switch (try planned(a, snapshot, selected.device)) {
                    .reply => |failure| return failure,
                    .plan => |p| {
                        const be = try service.a.dupe(u8, p.boot_environment);
                        errdefer service.a.free(be);
                        const commit = try service.a.dupe(u8, p.release.commit.?[0..12]);
                        if (service.release_be) |old| service.a.free(old);
                        if (service.release_commit) |old| service.a.free(old);
                        service.release_be = be;
                        service.release_commit = commit;
                    },
                };
                try service.engine.start(.{
                    .disk = selected,
                    .system = service.system.public.?,
                    .network = service.network.public.?,
                    .account = service.account.public.?,
                    .password = service.password[0..service.password_len],
                    .dry_run_outcome = snapshot.timeline,
                    .start_ms = service.now(),
                });
                service.running = true;
                service.attempt += 1;
                try service.phase("preparing", 0);
                return Reply.ok(a, .{ .dryRun = true, .state = service.state(token) });
            },
            .cancel => {
                if (service.first_write) return Reply.make(a, .conflict, .{ ._tag = "CancelTooLate" });
                if (!service.allowed(.install, true)) return service.outOfOrder(a, .install);
                try service.engine.cancel();
                service.running = false;
                try service.emit(.{
                    ._tag = "Cancelled",
                    .attempt = service.attempt,
                    .reason = "before-first-write",
                    .message = "Installation cancelled before the first write. The plan can be reviewed and installed again.",
                });
                return Reply.ok(a, .{ .cancelled = true, .state = service.state(token) });
            },
            .events => return .{ .events = wire.cursor(request.query, request.last_id, service.journal.entries.items.len) catch
                return Reply.invalid(a, "Invalid or conflicting event cursor") },
            .finish => {
                if (!service.allowed(.finish, true)) return service.outOfOrder(a, .finish);
                return Reply.ok(a, .{ .report = service.report.?, .state = service.state(token) });
            },
            .reboot => {
                if (!service.allowed(.finish, true)) return service.outOfOrder(a, .finish);
                if (!eq(service.report.?.object.get("outcome").?.string, "success")) return Reply.invalid(a, "A failed installation cannot be rebooted by this endpoint");
                return Reply.ok(a, .{ .dryRun = true, .rebootRequested = true });
            },
        }
    }
};

test "pairing counts and install boundaries" {
    var pairing: Pairing = .{ .code = "123456".* };
    for ([_]u8{ 4, 3, 2, 1 }) |left| try std.testing.expectEqual(left, pairing.claim("000000", false, false).wrong);
    try std.testing.expectEqualStrings("attempts-exhausted", pairing.claim("000000", false, false).locked);
    try std.testing.expectEqualStrings("attempts-exhausted", pairing.claim("123456", false, false).locked);
    pairing.attempts = 0;
    try std.testing.expectEqualStrings("install-running", pairing.claim("123456", true, false).locked);
    try std.testing.expect(pairing.claim("123456", false, false) == .paired);
    try std.testing.expectEqualStrings("code-used", pairing.claim("123456", false, false).locked);
    try std.testing.expectEqualStrings("install-started", pairing.claim("123456", true, true).locked);
}

test "step edits stay open until install" {
    var service: Service = undefined;
    service.report = null;
    service.running = false;
    service.owner = null;
    try std.testing.expectEqual(Step.session, service.step());
    service.owner = @splat(0);
    service.disk.public = null;
    try std.testing.expectEqual(Step.disk, service.step());
    try std.testing.expect(!service.allowed(.system, false));
    service.disk.public = .null;
    service.system.public = .null;
    service.network.public = .null;
    service.account.public = .null;
    try std.testing.expect(service.allowed(.review, true));
    try std.testing.expect(service.allowed(.disk, false));
    service.running = true;
    try std.testing.expect(!service.allowed(.disk, false));
    try std.testing.expect(service.allowed(.install, true));
    service.running = false;
    try std.testing.expect(service.allowed(.review, true));
}

test "retry journal keeps positive increasing frame IDs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var journal: Journal = .{};
    try journal.append(arena.allocator(), .{ ._tag = "Cancelled" });
    try journal.append(arena.allocator(), .{ ._tag = "Phase" });
    try std.testing.expectEqualStrings("id: 1\ndata: {\"id\":1,\"event\":{\"_tag\":\"Cancelled\"}}\n\n", journal.entries.items[0]);
    try std.testing.expectEqualStrings("id: 2\ndata: {\"id\":2,\"event\":{\"_tag\":\"Phase\"}}\n\n", journal.entries.items[1]);
}

// A service with the fixtures' lists and machine, driven as main.zig drives it.
const TestBench = struct {
    fixture: machine.Fixture = .{ .path = "fixtures/plan-ok.json" },
    other_serial: bool = false,
    dry_run: timeline.Timeline = .{ .speed = 1 },
    service: Service = undefined,
    token: []const u8 = "",

    fn start(bench: *TestBench, a: Allocator) !void {
        const io = std.testing.io;
        const lists = try machine.Lists.read(a, io, "fixtures/lists");
        bench.service = try Service.init(a, io, .{ .context = bench, .readFn = read }, lists, bench.dry_run.engine());
        _ = try bench.service.issueCode();
    }

    fn read(context: *const anyopaque, a: Allocator, io: Io) !machine.Snapshot {
        const bench: *const TestBench = @ptrCast(@alignCast(context));
        const snapshot = try bench.fixture.provider().read(a, io);
        if (bench.other_serial) @constCast(&snapshot.hardware.disks[0]).serial = "ANOTHER-DISK";
        return snapshot;
    }

    fn call(bench: *TestBench, a: Allocator, route: Route, body: []const u8, status: std.http.Status) !Value {
        const reply = try bench.service.handle(a, .{ .route = route, .token = bench.token, .input = try wire.decode(a, body) });
        std.testing.expectEqual(status, reply.json.status) catch |err| {
            std.debug.print("{s}: {s}\n", .{ @tagName(route), reply.json.body });
            return err;
        };
        return std.json.parseFromSliceLeaky(Value, a, reply.json.body, .{});
    }

    fn pair(bench: *TestBench, a: Allocator) !void {
        bench.token = (try bench.call(a, .session, "{}", .ok)).object.get("clientToken").?.string;
        _ = try bench.call(a, .pair, try std.fmt.allocPrint(a, "{{\"code\":\"{s}\"}}", .{&bench.service.pairing.code}), .ok);
    }

    const disk = "\"disk\":{\"device\":\"/dev/ada0\",\"model\":\"Mock SSD\",\"serial\":\"MOCK-SSD-001\",\"sizeBytes\":274877906944}";

    fn account(bench: *TestBench, a: Allocator, password: []const u8) !void {
        _ = try bench.call(a, .account, try std.fmt.allocPrint(a, "{{\"fullName\":\"A B\",\"shortName\":\"anna\",\"password\":\"{s}\"}}", .{password}), .ok);
    }

    fn answer(bench: *TestBench, a: Allocator) !void {
        try bench.pair(a);
        _ = try bench.call(a, .disk, "{" ++ disk ++ "}", .ok);
        _ = try bench.call(a, .system, "{\"system\":{\"hostName\":\"rx9\",\"timeZone\":\"Pacific/Auckland\",\"keyboardLayout\":\"us\"}}", .ok);
        _ = try bench.call(a, .network, "{\"network\":{\"mode\":\"dhcp\",\"interfaceId\":\"em0\"}}", .ok);
        try bench.account(a, "first-long-password");
    }
};

test "of the tokens that never paired only the newest are kept" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bench: TestBench = .{};
    try bench.start(a);
    try bench.pair(a);
    const paired = bench.token;
    bench.token = "";
    const early = (try bench.call(a, .session, "{}", .ok)).object.get("clientToken").?.string;
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    for (0..Clients.unpaired_limit + 50) |_| {
        _ = try bench.call(scratch.allocator(), .session, "{}", .ok);
        _ = scratch.reset(.retain_capacity);
    }
    const last = (try bench.call(a, .session, "{}", .ok)).object.get("clientToken").?.string;
    try std.testing.expectEqual(Clients.unpaired_limit, bench.service.clients.unpaired);
    try std.testing.expectEqual(Clients.unpaired_limit + 1, bench.service.clients.known.count());
    bench.token = paired;
    _ = try bench.call(a, .disks, "{}", .ok);
    bench.token = last;
    _ = try bench.call(a, .disks, "{}", .ok);
    bench.token = early;
    _ = try bench.call(a, .disks, "{}", .forbidden);
}

test "Install looks at the disk again: another disk under the name is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bench: TestBench = .{};
    try bench.start(a);
    try bench.answer(a);
    const install = "{\"confirmErase\":true," ++ TestBench.disk ++ "}";
    bench.other_serial = true;
    const refusal = try bench.call(a, .install, install, .conflict);
    try std.testing.expectEqualStrings("DiskIdentityMismatch", refusal.object.get("_tag").?.string);
    try std.testing.expect(!bench.service.running);
    bench.other_serial = false;
    _ = try bench.call(a, .install, install, .ok);
}

test "a new password leaves nothing of the old one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bench: TestBench = .{};
    try bench.start(a);
    try bench.answer(a);
    try bench.account(a, "short-one");
    try std.testing.expectEqual("short-one".len, bench.service.password_len);
    try std.testing.expectEqualStrings("short-one", bench.service.password[0..bench.service.password_len]);
    try std.testing.expect(std.mem.allEqual(u8, bench.service.password[bench.service.password_len..], 0));
}
