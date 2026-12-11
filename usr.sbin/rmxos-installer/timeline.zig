const machine = @import("machine.zig");
const wire = @import("wire.zig");

pub const Signal = union(enum) {
    phase: enum { partitioning, copying, configuring, complete },
    progress: f64,
    log: struct { level: enum { info, @"error" }, line: []const u8 },
    first_write,
    done,
    preparation_failed: []const u8,
    install_failed: []const u8,
};

pub const Input = struct {
    disk: wire.Identity,
    system: wire.Value,
    network: wire.Value,
    account: wire.Value,
    password: []const u8,
    dry_run_outcome: machine.Outcome,
    start_ms: i64,
};

// Start may consume the password through a descriptor. The other input
// views stay valid until cancellation or a terminal engine signal.
// The service serializes start, cancel and poll with its state transitions.
pub const Engine = struct {
    context: *anyopaque,
    startFn: *const fn (*anyopaque, Input) anyerror!void,
    cancelFn: *const fn (*anyopaque) anyerror!void,
    pollFn: *const fn (*anyopaque, i64) anyerror!?Signal,

    pub fn start(engine: Engine, input: Input) !void {
        try engine.startFn(engine.context, input);
    }

    pub fn cancel(engine: Engine) !void {
        try engine.cancelFn(engine.context);
    }

    pub fn poll(engine: Engine, now_ms: i64) !?Signal {
        return engine.pollFn(engine.context, now_ms);
    }
};

pub const Timeline = struct {
    speed: f64,
    attempt: ?Attempt = null,

    pub fn engine(timeline: *Timeline) Engine {
        return .{ .context = timeline, .startFn = start, .cancelFn = cancel, .pollFn = poll };
    }

    fn start(context: *anyopaque, input: Input) !void {
        const timeline: *Timeline = @ptrCast(@alignCast(context));
        timeline.attempt = .{ .outcome = input.dry_run_outcome, .start_ms = input.start_ms };
    }

    fn cancel(context: *anyopaque) !void {
        const timeline: *Timeline = @ptrCast(@alignCast(context));
        timeline.attempt = null;
    }

    fn poll(context: *anyopaque, now_ms: i64) !?Signal {
        const timeline: *Timeline = @ptrCast(@alignCast(context));
        if (timeline.attempt) |*attempt| return attempt.poll(now_ms, timeline.speed);
        return null;
    }
};

const Attempt = struct {
    outcome: machine.Outcome,
    start_ms: i64,
    next: usize = 0,

    fn poll(attempt: *Attempt, now_ms: i64, speed: f64) ?Signal {
        const milestones = [_]struct { ms: f64, signal: Signal, only: ?machine.Outcome = null }{
            .{ .ms = 2000, .signal = .{ .log = .{ .level = .info, .line = "DRY RUN: validating fixed GPT and ZFS plan; no disk access" } } },
            .{ .ms = 5000, .signal = if (attempt.outcome == .@"fail-preparing") .{
                .preparation_failed = "DRY RUN: simulated base image hash check failure before the first write",
            } else .first_write },
            .{ .ms = 5000, .signal = .{ .phase = .partitioning } },
            .{ .ms = 5000, .signal = .{ .progress = 0.2 } },
            .{ .ms = 10000, .signal = .{ .phase = .copying } },
            .{ .ms = 10000, .signal = .{ .progress = 0.5 } },
            .{ .ms = 10000, .signal = .{ .log = .{ .level = .info, .line = "DRY RUN: copying base image" } } },
            .{ .ms = 10000, .signal = .{ .install_failed = "Simulated copy failure after the first write" }, .only = .@"fail-midway" },
            .{ .ms = 16000, .signal = .{ .phase = .configuring } },
            .{ .ms = 16000, .signal = .{ .progress = 0.8 } },
            .{ .ms = 20000, .signal = .{ .phase = .complete } },
            .{ .ms = 20000, .signal = .{ .progress = 1 } },
            .{ .ms = 20000, .signal = .done },
        };
        while (attempt.next < milestones.len and milestones[attempt.next].only != null and
            milestones[attempt.next].only.? != attempt.outcome) : (attempt.next += 1)
        {}
        if (attempt.next == milestones.len) return null;
        const milestone = milestones[attempt.next];
        if (@as(f64, @floatFromInt(now_ms - attempt.start_ms)) < milestone.ms / speed) return null;
        attempt.next = switch (milestone.signal) {
            .preparation_failed, .install_failed => milestones.len,
            else => attempt.next + 1,
        };
        return milestone.signal;
    }
};

test "scaled timeline stops preparation before FirstWrite" {
    const expect = @import("std").testing.expect;
    var attempt: Attempt = .{ .outcome = .@"fail-preparing", .start_ms = 100 };
    try expect(attempt.poll(299, 10) == null);
    try expect(attempt.poll(300, 10).? == .log);
    try expect(attempt.poll(599, 10) == null);
    try expect(attempt.poll(600, 10).? == .preparation_failed);
    try expect(attempt.poll(10_000, 10) == null);
}
