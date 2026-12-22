// SPDX-License-Identifier: BSD-2-Clause
// launchd jobs for the cases of this directory (op-144). A listener's name must
// be declared under MachServices by the job that listens on it, so a case that
// listens either runs its server as a job (start) or, when it looks at both
// ends in one process, runs itself as one (runCase).
const std = @import("std");
const c = @cImport({
    @cInclude("sys/cdefs.h");
    @cInclude("sys/types.h");
    // sys/time.h's bintime inlines do not translate; hide them as the
    // launchd cases do.
    @cUndef("__BSD_VISIBLE");
    @cDefine("__BSD_VISIBLE", "0");
    @cInclude("sys/time.h");
    @cUndef("__BSD_VISIBLE");
    @cDefine("__BSD_VISIBLE", "1");
    @cInclude("sys/stat.h");
    @cInclude("sys/sysctl.h");
    @cInclude("sys/wait.h");
    @cInclude("atf-c.h");
    @cInclude("fcntl.h");
    @cInclude("stdio.h");
    @cInclude("stdlib.h");
    @cInclude("time.h");
    @cInclude("unistd.h");
});

pub const Env = struct { key: []const u8, value: []const u8 };
pub const Spec = struct {
    label: []const u8,
    services: []const []const u8,
    args: []const []const u8, // after the program, which is this one
    env: []const Env = &.{},
    at_load: bool = false,
};
const PATH = 160;
const Files = struct {
    label: [PATH:0]u8 = @splat(0),
    plist: [PATH:0]u8 = @splat(0),
    out: [PATH:0]u8 = @splat(0),
    result: [PATH:0]u8 = @splat(0),
    once: [PATH:0]u8 = @splat(0),
};
var files: [2]Files = @splat(.{});
var file_count: usize = 0;
var fifos: [4][PATH:0]u8 = @splat(@splat(0));
var fifo_count: usize = 0;
var registered = false;

fn need(ok: bool, what: [*:0]const u8) void {
    if (!ok) c.atf_tc_fail("setup: %s", what);
}
fn nowMs() u64 {
    var t: c.timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &t);
    return @as(u64, @intCast(t.tv_sec)) * 1000 + @as(u64, @intCast(t.tv_nsec)) / 1_000_000;
}
fn text(buffer: anytype, comptime format: []const u8, args: anytype) [:0]const u8 {
    return std.fmt.bufPrintZ(buffer, format, args) catch c.atf_tc_fail("setup: a name is too long");
}
fn span(buffer: *const [PATH:0]u8) []const u8 {
    return std.mem.sliceTo(buffer, 0);
}

// This program's own file, whatever argv[0] says: launchd starts it from "/".
var self_buffer: [1024:0]u8 = @splat(0);
pub fn selfPath() [:0]const u8 {
    var mib = [_]c_int{ c.CTL_KERN, c.KERN_PROC, c.KERN_PROC_PATHNAME, -1 };
    var size: usize = self_buffer.len;
    need(c.sysctl(&mib, mib.len, &self_buffer, &size, null, 0) == 0, "this program's path");
    return std.mem.sliceTo(&self_buffer, 0);
}

fn launchctl(args: []const [*:0]const u8) c_int {
    var argv: [6:null]?[*:0]const u8 = @splat(null);
    argv[0] = "/bin/launchctl";
    for (args, 1..) |a, i| argv[i] = a;
    const pid = c.fork();
    if (pid < 0) return -1;
    if (pid == 0) {
        _ = c.execv(argv[0].?, @ptrCast(&argv));
        c._exit(127);
    }
    var status: c_int = 0;
    if (c.waitpid(pid, &status, 0) != pid) return -1;
    return status;
}

// Unloads every job and removes what this file made; also at exit.
pub fn removeAll() callconv(.c) void {
    for (files[0..file_count]) |*f| {
        _ = launchctl(&.{ "unload", &f.plist });
        for ([_][*:0]const u8{ &f.plist, &f.out, &f.result, &f.once }) |p| _ = c.unlink(p);
    }
    file_count = 0;
    for (fifos[0..fifo_count]) |*p| _ = c.unlink(p);
    fifo_count = 0;
}
fn register() void {
    if (registered) return;
    registered = true;
    need(c.atexit(&removeAll) == 0, "register the cleanup");
}

fn put(f: *c.FILE, s: []const u8) void {
    need(c.fwrite(s.ptr, 1, s.len, f) == s.len, "write the job's plist");
}
fn putString(f: *c.FILE, s: []const u8) void {
    put(f, "<string>");
    put(f, s);
    put(f, "</string>");
}
fn putKey(f: *c.FILE, key: []const u8, value: []const u8) void {
    put(f, "<key>");
    put(f, key);
    put(f, "</key>");
    putString(f, value);
}

// Loads the job into the system domain. Its standard output and error go to a
// file that output() prints. It uses the library this process selected.
pub fn start(spec: Spec) void {
    register();
    need(file_count < files.len, "room for a job");
    const j = &files[file_count];
    j.* = .{};
    _ = text(&j.label, "{s}", .{spec.label});
    _ = text(&j.plist, "/tmp/{s}.plist", .{spec.label});
    _ = text(&j.out, "/tmp/{s}.out", .{spec.label});
    _ = text(&j.result, "/tmp/{s}.result", .{spec.label});
    _ = text(&j.once, "/tmp/{s}.once", .{spec.label});
    const f: *c.FILE = c.fopen(&j.plist, "wx") orelse c.atf_tc_fail("setup: create the job's plist");
    file_count += 1;
    put(f, "<?xml version=\"1.0\"?><plist version=\"1.0\"><dict>");
    putKey(f, "Label", spec.label);
    put(f, "<key>LimitLoadToSessionType</key><array><string>System</string></array>");
    if (spec.services.len != 0) {
        put(f, "<key>MachServices</key><dict>");
        for (spec.services) |s| {
            put(f, "<key>");
            put(f, s);
            put(f, "</key><true/>");
        }
        put(f, "</dict>");
    }
    if (spec.at_load) put(f, "<key>RunAtLoad</key><true/>");
    put(f, "<key>ThrottleInterval</key><integer>0</integer><key>ProgramArguments</key><array>");
    putString(f, selfPath());
    for (spec.args) |a| putString(f, a);
    put(f, "</array>");
    putKey(f, "StandardOutPath", span(&j.out));
    putKey(f, "StandardErrorPath", span(&j.out));
    put(f, "<key>EnvironmentVariables</key><dict>");
    if (c.getenv("LD_LIBRARY_PATH")) |p| putKey(f, "LD_LIBRARY_PATH", std.mem.span(p));
    for (spec.env) |e| putKey(f, e.key, e.value);
    put(f, "</dict></dict></plist>\n");
    need(c.fclose(f) == 0, "write the job's plist");
    need(launchctl(&.{ "bootstrap", "system", &j.plist }) == 0, "load the job");
}

// The wait status of the job's last exit, once it has run and is not running.
// launchctl prints LastExitStatus 0 for a job that never ran, too: the caller
// knows whether it did.
pub fn lastExit(label: []const u8) ?i64 {
    var command: [PATH + 32:0]u8 = @splat(0);
    const pipe = c.popen(text(&command, "/bin/launchctl list {s} 2>/dev/null", .{label}), "r") orelse return null;
    var buffer: [8192]u8 = undefined;
    const got = buffer[0..c.fread(&buffer, 1, buffer.len, pipe)];
    _ = c.pclose(pipe);
    if (std.mem.indexOf(u8, got, "\"PID\"") != null) return null;
    const key = "\"LastExitStatus\":";
    const at = std.mem.indexOf(u8, got, key) orelse return null;
    const rest = std.mem.trimStart(u8, got[at + key.len ..], " =");
    var end: usize = 0;
    while (end < rest.len and (rest[end] == '-' or std.ascii.isDigit(rest[end]))) end += 1;
    return std.fmt.parseInt(i64, rest[0..end], 10) catch null;
}
// Until a job that is to fail has done so, or ms.
pub fn waitFailure(label: []const u8, ms: u64) ?i64 {
    const from = nowMs();
    while (nowMs() - from < ms) {
        if (lastExit(label)) |status| if (status != 0) return status;
        _ = c.usleep(100_000);
    }
    return null;
}
// lastExit, after waiting up to ms for a job that has run to exit.
pub fn waitExit(label: []const u8, ms: u64) ?i64 {
    const from = nowMs();
    while (true) {
        if (lastExit(label)) |status| return status;
        if (nowMs() - from >= ms) return null;
        _ = c.usleep(100_000);
    }
}

fn readFile(path: [*:0]const u8, buffer: []u8) []u8 {
    const f = c.fopen(path, "r") orelse return buffer[0..0];
    defer _ = c.fclose(f);
    return buffer[0..c.fread(buffer.ptr, 1, buffer.len, f)];
}
// What the newest job wrote, on this process's standard output.
var out_buffer: [65536]u8 = undefined;
pub fn output() []const u8 {
    if (file_count == 0) return "";
    return outputOf(file_count - 1);
}
// The same of the job that was started as number i, from 0.
pub fn outputOf(i: usize) []const u8 {
    const got = readFile(&files[i].out, &out_buffer);
    _ = c.fflush(null);
    _ = c.write(1, got.ptr, got.len);
    return got;
}

// A FIFO between a case and its job, open here for both ends so that neither
// side waits for the other to open it. The job opens it by its path.
pub const Fifo = struct { fd: c_int, path: [:0]const u8 };
pub fn fifo(label: []const u8, name: []const u8) Fifo {
    register();
    need(fifo_count < fifos.len, "room for a FIFO");
    const path = text(&fifos[fifo_count], "/tmp/{s}.{s}", .{ label, name });
    need(c.mkfifo(path, 0o600) == 0, "make a FIFO");
    fifo_count += 1;
    const fd = c.open(path, c.O_RDWR | c.O_CLOEXEC);
    need(fd >= 0, "open a FIFO");
    return .{ .fd = fd, .path = path };
}

// ---- A case as a job --------------------------------------------------------

const TAG = "RMX_TEST_JOB_PID";
const ONCE = "RMX_TEST_JOB_ONCE";
// Whether this process is the job that runCase started.
pub fn inside() bool {
    return c.getenv(TAG) != null;
}
// The number in this case's service names: the pid of the process that ran the
// case, in the job as well.
pub fn casePid() c_int {
    const value = c.getenv(TAG) orelse return c.getpid();
    return c.atoi(value);
}
// Before anything else in main(): launchd starts a job again for a message its
// service still holds, and a case runs once.
pub fn once() void {
    const path = c.getenv(ONCE) orelse return;
    const fd = c.open(path, c.O_CREAT | c.O_EXCL | c.O_WRONLY | c.O_CLOEXEC, @as(c_int, 0o600));
    if (fd < 0) c._exit(0);
    _ = c.close(fd);
}
// Runs this program's case as a job that declares services, prints what it
// wrote, and ends this case as it ended.
pub fn runCase(case: []const u8, label: []const u8, services: []const []const u8, ms: u64) noreturn {
    var pid: [16:0]u8 = @splat(0);
    var result: [PATH:0]u8 = @splat(0);
    var marker: [PATH:0]u8 = @splat(0);
    const result_path = text(&result, "/tmp/{s}.result", .{label});
    start(.{
        .label = label,
        .services = services,
        .args = &.{ "-r", result_path, case },
        .env = &.{
            .{ .key = TAG, .value = text(&pid, "{d}", .{c.getpid()}) },
            .{ .key = ONCE, .value = text(&marker, "/tmp/{s}.once", .{label}) },
            .{ .key = "__RUNNING_INSIDE_ATF_RUN", .value = "internal-yes-value" },
        },
        .at_load = true,
    });
    var buffer: [512]u8 = undefined;
    var got: []u8 = buffer[0..0];
    var status: ?i64 = null;
    const from = nowMs();
    var looked = from;
    while (nowMs() - from < ms) {
        got = readFile(result_path, &buffer);
        if (got.len != 0 and got[got.len - 1] == '\n') break;
        // A case that died left no result: ask launchd now and then.
        if (nowMs() - looked >= 1000) {
            looked = nowMs();
            status = lastExit(label);
            if (status != null and status.? != 0) break;
        }
        _ = c.usleep(20_000);
    }
    _ = output();
    if (std.mem.eql(u8, got, "passed\n")) c.atf_tc_pass();
    if (got.len == 0) c.atf_tc_fail("the job of this case left no result (wait status %d)", @as(c_int, @intCast(status orelse -1)));
    c.atf_tc_fail("in the job of this case: %.*s", @as(c_int, @intCast(got.len - 1)), got.ptr);
}
