const std = @import("std");
const wire = @import("wire.zig");
const machine = @import("machine.zig");
const connections = @import("connections.zig");
const Service = @import("service.zig").Service;
const Timeline = @import("timeline.zig").Timeline;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Reply = wire.Reply;
const eq = wire.eq;

// A client has this long to send its head, and then as long again for its body.
const request_ms = 10_000;
// What is read and dropped of a refused body, so that the refusal arrives:
// a close with bytes unread resets the connection.
const refused_body_bytes = 1024 * 1024;

const Options = struct {
    address: []const u8 = "0.0.0.0:8080",
    fixture: []const u8 = "ok",
    speed: f64 = 1,
    lists_root: []const u8 = "fixtures/lists",
    web_root: ?[]const u8 = null,

    fn parse(args: []const [:0]const u8) !Options {
        var options: Options = .{};
        var index: usize = 1;
        while (index < args.len) : (index += 2) {
            if (index + 1 == args.len) return error.MissingFlagValue;
            const name = args[index];
            const value = args[index + 1];
            if (eq(name, "--listen")) options.address = value else if (eq(name, "--fixture")) options.fixture = value else if (eq(name, "--speed")) options.speed = try std.fmt.parseFloat(f64, value) else if (eq(name, "--lists-root")) options.lists_root = value else if (eq(name, "--web-root")) options.web_root = value else return error.UnknownFlag;
        }
        if (!std.math.isFinite(options.speed) or options.speed <= 0 or options.speed > 1000) return error.InvalidSpeed;
        return options;
    }
};

const Server = struct {
    service: *Service,
    a: Allocator,
    io: Io,
    web: ?Io.Dir,
    lock: Io.Mutex = .init,
    open: connections.Table(Io.net.Stream) = .{},

    fn now(server: *Server) i64 {
        return Io.Clock.awake.now(server.io).toMilliseconds();
    }

    fn enter(server: *Server, stream: Io.net.Stream) ?usize {
        server.lock.lockUncancelable(server.io);
        defer server.lock.unlock(server.io);
        return server.open.enter(connections.addressOf(stream.socket.address), stream, server.now() + request_ms);
    }

    fn setDeadline(server: *Server, slot: usize, deadline: ?i64) void {
        server.lock.lockUncancelable(server.io);
        defer server.lock.unlock(server.io);
        server.open.setDeadline(slot, deadline);
    }

    // The slot goes first: a stream in the table is never a closed one.
    fn leave(server: *Server, slot: usize, stream: Io.net.Stream) void {
        {
            server.lock.lockUncancelable(server.io);
            defer server.lock.unlock(server.io);
            server.open.leave(slot);
        }
        stream.close(server.io);
    }

    // A read that waits for a late client ends as if the client had closed.
    // The other direction stays open for the answer.
    fn endLateRequests(server: *Server) void {
        while (true) {
            Io.sleep(server.io, .fromMilliseconds(100), .awake) catch return;
            server.lock.lockUncancelable(server.io);
            defer server.lock.unlock(server.io);
            while (server.open.expired(server.now())) |stream| stream.shutdown(server.io, .recv) catch {};
        }
    }

    fn connection(server: *Server, stream: Io.net.Stream, slot: usize) void {
        defer server.leave(slot, stream);
        var receive: [8192]u8 = undefined;
        defer std.crypto.secureZero(u8, &receive);
        var send: [4096]u8 = undefined;
        var reader = stream.reader(server.io, &receive);
        var writer = stream.writer(server.io, &send);
        var http = std.http.Server.init(&reader.interface, &writer.interface);
        var request = http.receiveHead() catch return;
        server.setDeadline(slot, server.now() + request_ms);
        var scratch = std.heap.ArenaAllocator.init(server.a);
        defer scratch.deinit();
        server.serve(scratch.allocator(), &request, stream.socket.handle, slot) catch |err| switch (err) {
            error.WriteFailed, error.ReadFailed, error.Canceled => {},
            else => std.log.err("request processing failed: {s}", .{@errorName(err)}),
        };
    }

    fn serve(server: *Server, a: Allocator, req: *std.http.Server.Request, socket: Io.net.Socket.Handle, slot: usize) !void {
        // The library also takes a head that ends in CR CR LF, and its header
        // iterator then finds no end of the last line.
        if (!std.mem.endsWith(u8, req.head_buffer, "\r\n\r\n"))
            return respond(req, try Reply.invalid(a, "The request head does not end in an empty line"));
        const path, const query = if (std.mem.cutScalar(u8, req.head.target, '?')) |parts|
            .{ parts[0], @as(?[]const u8, parts[1]) }
        else
            .{ req.head.target, null };
        if (req.head.method == .GET and !std.mem.startsWith(u8, path, "/api/"))
            return server.staticPage(a, req, path);

        const prefix = "/api/v1/";
        const route = if (std.mem.cutPrefix(u8, path, prefix)) |name| std.meta.stringToEnum(wire.Route, name) else null;
        const route_name = route orelse return respond(req, try Reply.invalid(a, "Unknown API method or path"));
        const method: std.http.Method = if (route_name.post()) .POST else .GET;
        if (req.head.method != method) return respond(req, try Reply.invalid(a, "Unknown API method or path"));
        if (query != null and route_name != .events) return respond(req, try Reply.invalid(a, "Unknown query parameter"));
        const cursor_query = if (query) |value| try a.dupe(u8, value) else null;

        var auth: ?[]const u8 = null;
        var last_id: ?[]const u8 = null;
        var content_type: ?[]const u8 = null;
        var content_length = false;
        var transfer_encoding = false;
        var headers = req.iterateHeaders();
        while (headers.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "authorization")) {
                if (auth != null) return respond(req, try Reply.invalid(a, "Duplicate authorization"));
                auth = header.value;
            } else if (route_name == .events and std.ascii.eqlIgnoreCase(header.name, "last-event-id")) {
                if (last_id != null) return respond(req, try Reply.invalid(a, "Duplicate Last-Event-ID"));
                last_id = try a.dupe(u8, header.value);
            } else if (std.ascii.eqlIgnoreCase(header.name, "content-type")) {
                if (content_type != null) return respond(req, try Reply.invalid(a, "Duplicate content type"));
                content_type = header.value;
            } else if (std.ascii.eqlIgnoreCase(header.name, "content-length")) {
                if (content_length) return respond(req, try Reply.invalid(a, "Duplicate content length"));
                content_length = true;
            } else if (std.ascii.eqlIgnoreCase(header.name, "transfer-encoding")) {
                if (transfer_encoding) return respond(req, try Reply.invalid(a, "Duplicate transfer encoding"));
                transfer_encoding = true;
            }
        }
        if (content_length and transfer_encoding) return respond(req, try Reply.invalid(a, "Conflicting body headers"));
        const token = if (auth) |value| blk: {
            const text = std.mem.cutPrefix(u8, value, "Bearer ") orelse
                return respond(req, try Reply.invalid(a, "Invalid bearer token syntax"));
            if (text.len != 64) return respond(req, try Reply.invalid(a, "Invalid bearer token syntax"));
            for (text) |byte| {
                if (!std.ascii.isDigit(byte) and (byte < 'a' or byte > 'f'))
                    return respond(req, try Reply.invalid(a, "Invalid bearer token syntax"));
            }
            break :blk try a.dupe(u8, text);
        } else "";
        var input: wire.Object = .{};
        defer if (input.get("password")) |password| {
            if (password == .string) std.crypto.secureZero(u8, @constCast(password.string));
        };
        if (method == .GET) {
            if ((req.head.content_length orelse 0) != 0 or transfer_encoding)
                return respond(req, try Reply.invalid(a, "GET requests have no body"));
        } else {
            const type_header = content_type orelse "";
            const mime = if (std.mem.cutScalar(u8, type_header, ';')) |parts| parts[0] else type_header;
            if (!eq(std.mem.trim(u8, mime, " \t"), "application/json"))
                return respond(req, try Reply.invalid(a, "Content-Type must be application/json"));
            if ((req.head.content_length orelse 0) > 65536)
                return respond(req, try Reply.invalid(a, "Request body exceeds 64 KiB"));
            const buffer = try a.alloc(u8, 65537);
            defer std.crypto.secureZero(u8, buffer);
            var body_buffer: [4096]u8 = undefined;
            defer std.crypto.secureZero(u8, &body_buffer);
            const body = try req.readerExpectContinue(&body_buffer);
            const size = body.readSliceShort(buffer) catch return respond(req, try Reply.invalid(a, "Malformed request body"));
            if (size == buffer.len) {
                _ = body.discardShort(refused_body_bytes) catch {};
                return respond(req, try Reply.invalid(a, "Request body exceeds 64 KiB"));
            }
            input = wire.decode(a, buffer[0..size]) catch return respond(req, try Reply.invalid(a, "Malformed JSON object"));
        }

        const reply = server.service.handle(a, .{
            .route = route_name,
            .token = token,
            .input = input,
            .query = cursor_query,
            .last_id = last_id,
        }) catch |err| {
            std.log.err("service request failed: {s}", .{@errorName(err)});
            return req.respond("Installer internal error", .{ .status = .internal_server_error, .keep_alive = false });
        };
        switch (reply) {
            .json => try respond(req, reply),
            .events => |after| {
                server.setDeadline(slot, null);
                try server.events(req, after, socket);
            },
        }
    }

    fn events(server: *Server, req: *std.http.Server.Request, after: usize, socket: Io.net.Socket.Handle) !void {
        // SSE is a sequence of complete frames. Write through to the HTTP
        // output so a live reader receives each frame before the next event.
        var stream = try req.respondStreaming(&.{}, .{ .respond_options = .{
            .keep_alive = false,
            .transfer_encoding = .none,
            .extra_headers = &.{
                .{ .name = "content-type", .value = "text/event-stream" },
                .{ .name = "cache-control", .value = "no-store" },
                .{ .name = "x-accel-buffering", .value = "no" },
            },
        } });
        try stream.flush();
        var cursor = after;
        var heartbeat = server.now() + 15000;
        while (true) {
            const entry = try server.service.event(cursor);
            if (entry.terminal) return stream.end();
            if (entry.frame) |frame| {
                try stream.writer.writeAll(frame);
                try stream.flush();
                cursor += 1;
                continue;
            }
            const now_ms = server.now();
            if (now_ms >= heartbeat) {
                try stream.writer.writeAll(": keep-alive\n\n");
                try stream.flush();
                heartbeat = now_ms + 15000;
            }
            var fds = [_]std.posix.pollfd{.{ .fd = socket, .events = 0, .revents = 0 }};
            if (try std.posix.poll(&fds, 20) != 0) return;
        }
    }

    fn staticPage(server: *Server, a: Allocator, req: *std.http.Server.Request, path: []const u8) !void {
        if ((req.head.content_length orelse 0) != 0 or req.head.transfer_encoding != .none)
            return respond(req, try Reply.invalid(a, "GET requests have no body"));
        const root = server.web orelse {
            if (!eq(path, "/")) return notFound(req);
            return sendFile(req, "text/html; charset=utf-8", "<!doctype html><meta charset=utf-8><title>rmxOS Installer</title><h1>org.rmxos.installer " ++ wire.version ++ "</h1>");
        };
        const relative = if (eq(path, "/")) "index.html" else std.mem.cutPrefix(u8, path, "/") orelse return notFound(req);
        const deep = try a.dupe(u8, relative);
        const decoded = std.Uri.percentDecodeInPlace(deep);
        if (std.mem.indexOfAny(u8, decoded, "\x00\\") != null) return notFound(req);

        var dir = root;
        defer if (dir.handle != root.handle) dir.close(server.io);
        var components = std.mem.splitScalar(u8, decoded, '/');
        while (components.next()) |component| {
            if (component.len == 0 or eq(component, ".") or eq(component, "..")) return notFound(req);
            if (components.peek() == null) {
                const file = dir.openFile(server.io, component, .{ .follow_symlinks = false, .allow_directory = false }) catch return notFound(req);
                defer file.close(server.io);
                const status = try file.stat(server.io);
                if (status.kind != .file) return notFound(req);
                var buffer: [4096]u8 = undefined;
                var reader = file.reader(server.io, &buffer);
                const data = try reader.interface.allocRemaining(a, .limited(32 * 1024 * 1024));
                return sendFile(req, mimeType(component), data);
            }
            const subdir = dir.openDir(server.io, component, .{ .follow_symlinks = false }) catch return notFound(req);
            if (dir.handle != root.handle) dir.close(server.io);
            dir = subdir;
        }
        return notFound(req);
    }
};

fn mimeType(path: []const u8) []const u8 {
    const extension = std.fs.path.extension(path);
    const types = .{
        .{ ".html", "text/html; charset=utf-8" }, .{ ".css", "text/css" },
        .{ ".js", "text/javascript" },            .{ ".mjs", "text/javascript" },
        .{ ".json", "application/json" },         .{ ".wasm", "application/wasm" },
        .{ ".svg", "image/svg+xml" },             .{ ".png", "image/png" },
        .{ ".woff2", "font/woff2" },
    };
    inline for (types) |entry| {
        if (eq(extension, entry[0])) return entry[1];
    }
    return "application/octet-stream";
}

fn notFound(req: *std.http.Server.Request) !void {
    try req.respond("", .{ .status = .not_found, .keep_alive = false });
}

fn sendFile(req: *std.http.Server.Request, mime: []const u8, bytes: []const u8) !void {
    try req.respond(bytes, .{
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "content-type", .value = mime },
            .{ .name = "cache-control", .value = "no-store" },
        },
    });
}

fn respond(req: *std.http.Server.Request, reply: Reply) !void {
    const has_body = req.head.content_length != null or req.head.transfer_encoding != .none;
    if (req.server.reader.state == .received_head and req.head.method.requestHasBody() and has_body) {
        const body = try req.readerExpectContinue(&.{});
        _ = body.discardShort(refused_body_bytes) catch {};
    }
    try req.respond(reply.json.body, .{
        .status = reply.json.status,
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "application/json" },
            .{ .name = "cache-control", .value = "no-store" },
        },
    });
}

fn printCode(service: *Service, io: Io) !void {
    const code = try service.issueCode();
    var buffer: [256]u8 = undefined;
    var out = Io.File.stdout().writer(io, &buffer);
    try out.interface.print("Pairing code: {s}\n", .{&code});
    try out.interface.flush();
}

fn console(service: *Service, io: Io) void {
    var buffer: [4096]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(io, &buffer);
    while (true) {
        const byte = input.interface.takeByte() catch return;
        if (byte == '\n') printCode(service, io) catch |err| {
            std.log.err("console code issuance failed: {s}", .{@errorName(err)});
        };
    }
}

fn runTimeline(service: *Service, io: Io) void {
    while (true) {
        Io.sleep(io, .fromMilliseconds(20), .awake) catch return;
        service.tick() catch |err| {
            std.log.err("timeline processing failed: {s}", .{@errorName(err)});
            return;
        };
    }
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len == 2 and eq(args[1], "--help")) {
        var buf: [512]u8 = undefined;
        var out = Io.File.stdout().writer(io, &buf);
        try out.interface.writeAll("rmxos-installer " ++ wire.version ++ "\n" ++
            "  --listen ADDRESS:PORT  --fixture NAME|PATH  --speed NUMBER\n" ++
            "  --lists-root DIRECTORY  --web-root DIRECTORY\n");
        return out.interface.flush();
    }
    const options = try Options.parse(args);
    const address = try Io.net.IpAddress.parseLiteral(options.address);
    const fixtures = &.{ "ok", "old-cpu", "fail-midway", "fail-preparing", "virtio" };
    const fixture: machine.Fixture = .{
        .path = if (wire.contains(fixtures, options.fixture))
            try std.fmt.allocPrint(a, "fixtures/{s}.json", .{options.fixture})
        else
            options.fixture,
    };
    var preflight = std.heap.ArenaAllocator.init(init.gpa);
    defer preflight.deinit();
    _ = try fixture.provider().read(preflight.allocator(), io);
    _ = preflight.reset(.free_all);

    const lists = try machine.Lists.read(a, io, options.lists_root);
    const web = if (options.web_root) |path| try Io.Dir.cwd().openDir(io, path, .{}) else null;
    var timeline: Timeline = .{ .speed = options.speed };
    var service = try Service.init(init.gpa, io, fixture.provider(), lists, timeline.engine());
    var server: Server = .{ .service = &service, .a = init.gpa, .io = io, .web = web };
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    try printCode(&service, io);
    const console_thread = try std.Thread.spawn(.{}, console, .{ &service, io });
    console_thread.detach();
    const timer_thread = try std.Thread.spawn(.{}, runTimeline, .{ &service, io });
    timer_thread.detach();
    const late_thread = try std.Thread.spawn(.{}, Server.endLateRequests, .{&server});
    late_thread.detach();
    while (true) {
        const stream = listener.accept(io) catch |err| switch (err) {
            error.Canceled => return err,
            // The client was gone before its turn came.
            error.ConnectionAborted => continue,
            // Such as no descriptor left: connections that end give some back.
            else => {
                std.log.err("accept failed: {s}", .{@errorName(err)});
                try Io.sleep(io, .fromMilliseconds(100), .awake);
                continue;
            },
        };
        const slot = server.enter(stream) orelse {
            stream.close(io);
            continue;
        };
        const thread = std.Thread.spawn(.{}, Server.connection, .{ &server, stream, slot }) catch {
            server.leave(slot, stream);
            continue;
        };
        thread.detach();
    }
}

test {
    _ = connections;
    _ = @import("wire.zig");
    _ = @import("service.zig");
}
