const std = @import("std");
const build_options = @import("build_options");

const version = build_options.version;
const debug_log_path = "/tmp/webtest-tool.debug.log";
var debug_enabled: bool = false;

const ProbeError = error{
    UnsupportedScheme,
    MissingHost,
    InvalidProxy,
    InvalidPort,
    InvalidStatusLine,
    SocksVersion,
    SocksAuth,
    SocksConnect,
    SocksRefused,
    SocksUnreachable,
    SocksRejected,
    HeaderTooLarge,
    UnexpectedEof,
    Timeout,
};

const ParsedUrl = struct {
    raw: []const u8,
    host: []const u8,
    port: u16,
    target: []const u8,
};

const ProxyEndpoint = struct {
    host: []const u8,
    port: u16,
};

const OpenedStream = struct {
    stream: std.net.Stream,
    remote_addr: []const u8,
};

const ProbeSeries = struct {
    allocator: std.mem.Allocator,
    parsed: ParsedUrl,
    proxy_text: []const u8,
    timeout_ms: u32,
    opened: ?OpenedStream = null,

    fn close(self: *ProbeSeries) void {
        if (self.opened) |opened| {
            opened.stream.close();
            self.allocator.free(opened.remote_addr);
            self.opened = null;
        }
    }

    fn reopenWithTimeout(self: *ProbeSeries, timeout_ms: u32) !void {
        self.close();
        self.opened = try openSocks5Stream(self.allocator, self.parsed, self.proxy_text, timeout_ms);
    }
};

const ProbeResult = struct {
    ok: bool,
    status_code: u16,
    elapsed_ms: u32,
    remote_addr: []const u8,
    err_text: []const u8,
};

const TargetConfig = struct {
    id: []u8,
    identity: []u8,
    group: []u8,
    test_port: u16,
    start_script: ?[]u8 = null,
    stop_script: ?[]u8 = null,
    wait_port: ?u16 = null,
    wait_timeout_ms: ?u32 = null,
    previous_latency_ms: ?u32 = null,
};

const TargetResult = struct {
    id: []u8,
    identity: []u8,
    group: []u8,
    test_port: u16,
    state: []const u8,
    latency_ms: ?u32 = null,
    response_code: ?u16 = null,
    err_text: ?[]u8 = null,
    updated_at_ms: i64 = 0,
};

const GroupConfig = struct {
    name: []u8,
    concurrency: u16,
    start_index: usize,
    target_count: usize,
};

const WebtestConfig = struct {
    batch_id: []u8,
    url: []u8,
    timeout_ms: u32,
    retry_timeout_ms: u32,
    warmup: u8,
    attempts: u8,
    concurrency: u16,
    output_json: []u8,
    output_stream: []u8,
    legacy_result_file: ?[]u8 = null,
    legacy_stream_file: ?[]u8 = null,
    legacy_emit_stop: bool = true,
    runtime_root: ?[]u8 = null,
    groups: []GroupConfig,
    targets: []TargetConfig,
};

const Phase = enum {
    idle,
    ready,
    running,
    stopping,
    done,
    failed,
};

const State = struct {
    allocator: std.mem.Allocator,
    mutex: std.Thread.Mutex = .{},
    phase: Phase = .idle,
    stop_requested: bool = false,
    worker_active: bool = false,
    is_daemon: bool = false,
    last_snapshot_ms: i64 = 0,
    last_error: ?[]u8 = null,
    config: ?WebtestConfig = null,
    results: []TargetResult = &.{},
    output_stream_file: ?std.fs.File = null,
    legacy_result_handle: ?std.fs.File = null,
    legacy_stream_handle: ?std.fs.File = null,

    fn closeStreamHandles(self: *State) void {
        if (self.output_stream_file) |f| {
            f.close();
            self.output_stream_file = null;
        }
        if (self.legacy_result_handle) |f| {
            f.close();
            self.legacy_result_handle = null;
        }
        if (self.legacy_stream_handle) |f| {
            f.close();
            self.legacy_stream_handle = null;
        }
    }

    fn clear(self: *State) void {
        self.closeStreamHandles();
        if (self.config) |cfg| {
            self.allocator.free(cfg.batch_id);
            self.allocator.free(cfg.url);
            self.allocator.free(cfg.output_json);
            self.allocator.free(cfg.output_stream);
            if (cfg.legacy_result_file) |path| self.allocator.free(path);
            if (cfg.legacy_stream_file) |path| self.allocator.free(path);
            if (cfg.runtime_root) |path| self.allocator.free(path);
            for (cfg.groups) |g| {
                self.allocator.free(g.name);
            }
            if (cfg.groups.len != 0) self.allocator.free(cfg.groups);
            for (cfg.targets) |t| {
                self.allocator.free(t.id);
                self.allocator.free(t.identity);
                self.allocator.free(t.group);
                if (t.start_script) |path| self.allocator.free(path);
                if (t.stop_script) |path| self.allocator.free(path);
            }
            self.allocator.free(cfg.targets);
            self.config = null;
        }
        for (self.results) |r| {
            self.allocator.free(r.id);
            self.allocator.free(r.identity);
            self.allocator.free(r.group);
            if (r.err_text) |msg| self.allocator.free(msg);
        }
        if (self.results.len != 0) self.allocator.free(self.results);
        self.results = &.{};
        if (self.last_error) |msg| {
            self.allocator.free(msg);
            self.last_error = null;
        }
        self.phase = .idle;
        self.stop_requested = false;
        self.worker_active = false;
    }
};

fn printUsage() void {
    std.debug.print(
        \\webtest-tool {s}
        \\
        \\Usage:
        \\  webtest-tool webtestd [--socket-path <path>]
        \\  webtest-tool run --config <path>
        \\  webtest-tool --help
        \\  webtest-tool --version
        \\
    , .{version});
}

fn debugLog(comptime fmt: []const u8, args: anytype) void {
    if (!debug_enabled) return;
    var file = std.fs.cwd().createFile(debug_log_path, .{ .truncate = false }) catch return;
    defer file.close();
    file.seekFromEnd(0) catch return;
    var buf: [512]u8 = undefined;
    var writer = file.writer(&buf);
    writer.interface.print(fmt ++ "\n", args) catch return;
    writer.interface.flush() catch return;
}

fn parseHttpUrl(arena: std.mem.Allocator, raw_url: []const u8) !ParsedUrl {
    const uri = try std.Uri.parse(raw_url);
    if (!std.mem.eql(u8, uri.scheme, "http")) return ProbeError.UnsupportedScheme;
    const host = try uri.getHostAlloc(arena);
    if (host.len == 0) return ProbeError.MissingHost;

    var target: std.ArrayList(u8) = .empty;
    defer target.deinit(arena);

    const path_text = switch (uri.path) {
        .raw => |v| v,
        .percent_encoded => |v| v,
    };
    if (path_text.len == 0) {
        try target.append(arena, '/');
    } else {
        try target.appendSlice(arena, path_text);
    }
    if (uri.query) |query| {
        try target.append(arena, '?');
        switch (query) {
            .raw => |v| try target.appendSlice(arena, v),
            .percent_encoded => |v| try target.appendSlice(arena, v),
        }
    }

    return .{
        .raw = raw_url,
        .host = host,
        .port = uri.port orelse 80,
        .target = try arena.dupe(u8, target.items),
    };
}

fn parseProxyEndpoint(proxy_text: []const u8) !ProxyEndpoint {
    const prefix = "socks5://127.0.0.1:";
    if (!std.mem.startsWith(u8, proxy_text, prefix)) return ProbeError.InvalidProxy;
    return .{
        .host = "127.0.0.1",
        .port = try std.fmt.parseInt(u16, proxy_text[prefix.len..], 10),
    };
}

fn waitReadable(stream: std.net.Stream, timeout_ms: u32) !void {
    var pfd = [_]std.posix.pollfd{.{
        .fd = stream.handle,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    const rc = try std.posix.poll(&pfd, @intCast(timeout_ms));
    if (rc == 0) return ProbeError.Timeout;
}

fn writeAll(stream: std.net.Stream, bytes: []const u8) !void {
    var sent: usize = 0;
    while (sent < bytes.len) {
        const n = try stream.write(bytes[sent..]);
        if (n == 0) return error.WriteFailed;
        sent += n;
    }
}

fn readExactTimeout(stream: std.net.Stream, buf: []u8, timeout_ms: u32) !void {
    var offset: usize = 0;
    while (offset < buf.len) {
        try waitReadable(stream, timeout_ms);
        const n = try stream.read(buf[offset..]);
        if (n == 0) return ProbeError.UnexpectedEof;
        offset += n;
    }
}

fn openProxyStream(proxy: ProxyEndpoint) !std.net.Stream {
    const addr = try std.net.Address.parseIp4(proxy.host, proxy.port);
    return std.net.tcpConnectToAddress(addr);
}

fn openSocks5Stream(allocator: std.mem.Allocator, parsed: ParsedUrl, proxy_text: []const u8, timeout_ms: u32) !OpenedStream {
    const proxy = try parseProxyEndpoint(proxy_text);
    var stream = try openProxyStream(proxy);
    errdefer stream.close();

    try writeAll(stream, &[_]u8{ 0x05, 0x01, 0x00 });
    var greeting: [2]u8 = undefined;
    try readExactTimeout(stream, &greeting, timeout_ms);
    if (greeting[0] != 0x05) return ProbeError.SocksVersion;
    if (greeting[1] != 0x00) return ProbeError.SocksAuth;

    if (parsed.host.len > 255) return ProbeError.InvalidProxy;
    var request: std.ArrayList(u8) = .empty;
    defer request.deinit(allocator);
    try request.appendSlice(allocator, &[_]u8{ 0x05, 0x01, 0x00, 0x03, @intCast(parsed.host.len) });
    try request.appendSlice(allocator, parsed.host);
    try request.append(allocator, @intCast((parsed.port >> 8) & 0xff));
    try request.append(allocator, @intCast(parsed.port & 0xff));
    try writeAll(stream, request.items);

    var header: [4]u8 = undefined;
    try readExactTimeout(stream, &header, timeout_ms);
    if (header[0] != 0x05) return ProbeError.SocksVersion;
    if (header[1] != 0x00) {
        return switch (header[1]) {
            0x03, 0x04 => ProbeError.SocksUnreachable,
            0x05 => ProbeError.SocksRefused,
            0x02, 0x07, 0x08 => ProbeError.SocksRejected,
            else => ProbeError.SocksConnect,
        };
    }

    switch (header[3]) {
        0x01 => {
            var skip: [6]u8 = undefined;
            try readExactTimeout(stream, &skip, timeout_ms);
        },
        0x03 => {
            var size_buf: [1]u8 = undefined;
            try readExactTimeout(stream, &size_buf, timeout_ms);
            const host_len = size_buf[0];
            const skip = try allocator.alloc(u8, host_len + 2);
            defer allocator.free(skip);
            try readExactTimeout(stream, skip, timeout_ms);
        },
        0x04 => {
            var skip: [18]u8 = undefined;
            try readExactTimeout(stream, &skip, timeout_ms);
        },
        else => return ProbeError.SocksConnect,
    }

    return .{
        .stream = stream,
        .remote_addr = try std.fmt.allocPrint(allocator, "{s}:{d}", .{ proxy.host, proxy.port }),
    };
}

fn readHttpResponseHead(allocator: std.mem.Allocator, stream: std.net.Stream, timeout_ms: u32) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    var temp: [1024]u8 = undefined;
    while (buf.items.len < 16 * 1024) {
        try waitReadable(stream, timeout_ms);
        const n = try stream.read(&temp);
        if (n == 0) break;
        try buf.appendSlice(allocator, temp[0..n]);
        if (std.mem.indexOf(u8, buf.items, "\r\n\r\n") != null) break;
    }
    if (std.mem.indexOf(u8, buf.items, "\r\n\r\n") == null) {
        return if (buf.items.len >= 16 * 1024) ProbeError.HeaderTooLarge else ProbeError.UnexpectedEof;
    }
    return try buf.toOwnedSlice(allocator);
}

fn isRetryableWarmupError(err_name: []const u8) bool {
    return std.mem.eql(u8, err_name, "Timeout") or
        std.mem.eql(u8, err_name, "ConnectionResetByPeer") or
        std.mem.eql(u8, err_name, "BrokenPipe") or
        std.mem.eql(u8, err_name, "UnexpectedEof") or
        std.mem.eql(u8, err_name, "EndOfStream");
}

fn parseStatusCode(head: []const u8) !u16 {
    const line_end = std.mem.indexOf(u8, head, "\r\n") orelse return ProbeError.InvalidStatusLine;
    const line = head[0..line_end];
    var iter = std.mem.splitScalar(u8, line, ' ');
    _ = iter.next() orelse return ProbeError.InvalidStatusLine;
    const code_text = iter.next() orelse return ProbeError.InvalidStatusLine;
    return try std.fmt.parseInt(u16, code_text, 10);
}

fn makeProbeFailure(allocator: std.mem.Allocator, test_port: u16, err_text: []const u8) !ProbeResult {
    return .{
        .ok = false,
        .status_code = 0,
        .elapsed_ms = 0,
        .remote_addr = try std.fmt.allocPrint(allocator, "127.0.0.1:{d}", .{test_port}),
        .err_text = try allocator.dupe(u8, err_text),
    };
}

fn responseRequestsClose(head: []const u8) bool {
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        if (!std.ascii.eqlIgnoreCase(name, "connection")) continue;
        const val = line[colon + 1 ..];
        var tokens = std.mem.splitScalar(u8, val, ',');
        while (tokens.next()) |tok| {
            if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, tok, " \t"), "close")) return true;
        }
    }
    return false;
}

const MonotonicTimer = struct {
    start_ns: i128,

    fn start() MonotonicTimer {
        return .{ .start_ns = nowNs() };
    }

    fn read(self: MonotonicTimer) u64 {
        const cur = nowNs();
        return if (cur > self.start_ns) @intCast(cur - self.start_ns) else 0;
    }

    fn nowNs() i128 {
        if (comptime @import("builtin").os.tag == .linux) {
            const ts = std.posix.clock_gettime(std.posix.CLOCK.MONOTONIC) catch return std.time.nanoTimestamp();
            return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec;
        }
        return std.time.nanoTimestamp();
    }
};

const StreamAttemptOutcome = struct {
    result: ProbeResult,
    server_closed: bool,
};

fn doSingleAttemptOnStream(allocator: std.mem.Allocator, arena: std.mem.Allocator, parsed: ParsedUrl, opened: *OpenedStream, timeout_ms: u32, close_after: bool) !StreamAttemptOutcome {
    var timer = MonotonicTimer.start();
    const req = try std.fmt.allocPrint(
        arena,
        "HEAD {s} HTTP/1.1\r\nHost: {s}\r\nUser-Agent: webtest-tool/{s}\r\nConnection: {s}\r\nAccept: */*\r\n\r\n",
        .{ parsed.target, parsed.host, version, if (close_after) "close" else "keep-alive" },
    );
    try writeAll(opened.stream, req);
    const head = try readHttpResponseHead(arena, opened.stream, timeout_ms);
    const elapsed_ms: u32 = @intCast(@min(timer.read() / std.time.ns_per_ms, std.math.maxInt(u32)));
    const code = try parseStatusCode(head);

    return .{
        .result = .{
            .ok = code >= 200 and code < 400,
            .status_code = code,
            .elapsed_ms = elapsed_ms,
            .remote_addr = try allocator.dupe(u8, opened.remote_addr),
            .err_text = try allocator.dupe(u8, if (code >= 200 and code < 400) "ok" else "bad-status"),
        },
        .server_closed = responseRequestsClose(head),
    };
}

fn doSingleSeriesAttempt(allocator: std.mem.Allocator, series: *ProbeSeries, timeout_ms: u32, close_after: bool) !ProbeResult {
    const was_fresh = series.opened == null;
    if (was_fresh) {
        try series.reopenWithTimeout(timeout_ms);
    }
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const outcome = doSingleAttemptOnStream(allocator, arena, series.parsed, &series.opened.?, timeout_ms, close_after) catch |err| {
        if (was_fresh or err == error.Timeout) {
            series.close();
            return err;
        }
        series.reopenWithTimeout(timeout_ms) catch return err;
        const retry_outcome = doSingleAttemptOnStream(allocator, arena, series.parsed, &series.opened.?, timeout_ms, close_after) catch |retry_err| {
            series.close();
            return retry_err;
        };
        if (close_after or retry_outcome.server_closed) series.close();
        return retry_outcome.result;
    };
    if (close_after or outcome.server_closed) series.close();
    return outcome.result;
}

fn probePort(allocator: std.mem.Allocator, url: []const u8, test_port: u16, timeout_ms: u32, retry_timeout_ms: u32, warmup: u8, attempts: u8) !ProbeResult {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const parsed = try parseHttpUrl(arena, url);
    const effective_attempts: u8 = if (attempts == 0) 1 else attempts;
    const effective_retry_timeout_ms: u32 = if (retry_timeout_ms > timeout_ms) retry_timeout_ms else timeout_ms *| 2;
    var best: ?ProbeResult = null;
    var last_err: ?[]const u8 = null;
    var measure_timeout_ms: u32 = timeout_ms;
    const proxy_text = try std.fmt.allocPrint(arena, "socks5://127.0.0.1:{d}", .{test_port});

    var series = ProbeSeries{
        .allocator = allocator,
        .parsed = parsed,
        .proxy_text = proxy_text,
        .timeout_ms = timeout_ms,
    };
    defer series.close();

    // Stage 1: Warmup with extended-timeout retry ONLY on transient failures.
    // Definitive proxy/connect/HTTP rejections fail fast without wasting the retry window.
    var w: usize = 0;
    while (w < warmup) : (w += 1) {
        var warmup_ok = false;
        if (doSingleSeriesAttempt(allocator, &series, timeout_ms, false)) |res| {
            if (res.ok) {
                warmup_ok = true;
            } else {
                last_err = res.err_text;
            }
        } else |err| {
            last_err = @errorName(err);
        }

        if (!warmup_ok and last_err != null and isRetryableWarmupError(last_err.?)) {
            series.close();
            if (doSingleSeriesAttempt(allocator, &series, effective_retry_timeout_ms, false)) |retry_res| {
                if (retry_res.ok) {
                    warmup_ok = true;
                    measure_timeout_ms = effective_retry_timeout_ms;
                } else {
                    last_err = retry_res.err_text;
                }
            } else |retry_err| {
                last_err = @errorName(retry_err);
            }
        }

        if (!warmup_ok) {
            return makeProbeFailure(allocator, test_port, last_err orelse "failed");
        }
    }

    // Stage 2: Measured attempts on the warm keep-alive connection, taking the minimum RTT.
    var consecutive_timeouts: usize = 0;
    var attempt_idx: usize = 0;
    while (attempt_idx < effective_attempts) : (attempt_idx += 1) {
        const close_after = (attempt_idx + 1 >= effective_attempts);
        var attempt_res: ?ProbeResult = null;
        if (doSingleSeriesAttempt(allocator, &series, measure_timeout_ms, close_after)) |res| {
            attempt_res = res;
        } else |err| {
            last_err = @errorName(err);
            // If warmup was disabled, grant the first attempt a single extended-timeout retry on transient errors.
            if (warmup == 0 and attempt_idx == 0 and effective_retry_timeout_ms > measure_timeout_ms and isRetryableWarmupError(last_err.?)) {
                series.close();
                if (doSingleSeriesAttempt(allocator, &series, effective_retry_timeout_ms, close_after)) |retry_res| {
                    measure_timeout_ms = effective_retry_timeout_ms;
                    attempt_res = retry_res;
                } else |retry_err| {
                    last_err = @errorName(retry_err);
                    return makeProbeFailure(allocator, test_port, last_err orelse "failed");
                }
            } else {
                if (err == error.Timeout) {
                    consecutive_timeouts += 1;
                    if (best == null and consecutive_timeouts >= 2) break;
                } else {
                    consecutive_timeouts = 0;
                }
                continue;
            }
        }

        const res = attempt_res.?;
        consecutive_timeouts = 0;
        if (res.ok) {
            if (best == null or res.elapsed_ms < best.?.elapsed_ms) {
                best = res;
            }
        } else {
            last_err = res.err_text;
        }
    }

    if (best) |res| return res;
    return makeProbeFailure(allocator, test_port, last_err orelse "failed");
}

fn parseU32(text: []const u8) !u32 {
    return try std.fmt.parseInt(u32, text, 10);
}

fn parseU8(text: []const u8) !u8 {
    return try std.fmt.parseInt(u8, text, 10);
}

fn parseOptionalString(allocator: std.mem.Allocator, obj: std.json.ObjectMap, key: []const u8) !?[]u8 {
    if (obj.get(key)) |value| {
        return switch (value) {
            .null => null,
            .string => |v| try allocator.dupe(u8, v),
            else => return error.InvalidConfig,
        };
    }
    return null;
}

fn parseOptionalU16(obj: std.json.ObjectMap, key: []const u8) !?u16 {
    if (obj.get(key)) |value| {
        return switch (value) {
            .null => null,
            .integer => |v| @as(u16, @intCast(v)),
            .number_string => |v| @as(u16, @intCast(try parseU32(v))),
            else => return error.InvalidConfig,
        };
    }
    return null;
}

fn parseOptionalU32(obj: std.json.ObjectMap, key: []const u8) !?u32 {
    if (obj.get(key)) |value| {
        return switch (value) {
            .null => null,
            .integer => |v| @as(u32, @intCast(v)),
            .number_string => |v| try parseU32(v),
            else => return error.InvalidConfig,
        };
    }
    return null;
}

fn parseBoolish(value: std.json.Value) !bool {
    return switch (value) {
        .bool => |v| v,
        .integer => |v| v != 0,
        .number_string => |v| {
            if (std.mem.eql(u8, v, "0")) return false;
            if (std.mem.eql(u8, v, "1")) return true;
            return error.InvalidConfig;
        },
        .string => |v| {
            if (std.ascii.eqlIgnoreCase(v, "true")) return true;
            if (std.ascii.eqlIgnoreCase(v, "false")) return false;
            if (std.mem.eql(u8, v, "0")) return false;
            if (std.mem.eql(u8, v, "1")) return true;
            return error.InvalidConfig;
        },
        else => return error.InvalidConfig,
    };
}

fn nowMs() i64 {
    return std.time.milliTimestamp();
}

fn runShellScript(allocator: std.mem.Allocator, script_path: []const u8, runtime_root: ?[]const u8) bool {
    if (script_path.len == 0) return true;
    debugLog("runShellScript path={s} runtime_root={s}", .{ script_path, runtime_root orelse "" });
    const argv = [_][]const u8{ "/bin/sh", script_path };
    var child = std.process.Child.init(&argv, allocator);
    if (runtime_root) |root| {
        var env_map = std.process.EnvMap.init(allocator);
        defer env_map.deinit();
        env_map.put("WT_RUNTIME_ROOT", root) catch return false;
        child.env_map = &env_map;
        const term = child.spawnAndWait() catch |err| {
            debugLog("runShellScript spawn err={s}", .{@errorName(err)});
            return false;
        };
        debugLog("runShellScript done with env", .{});
        return switch (term) {
            .Exited => |code| code == 0,
            else => false,
        };
    }
    const term = child.spawnAndWait() catch |err| {
        debugLog("runShellScript spawn err={s}", .{@errorName(err)});
        return false;
    };
    debugLog("runShellScript done", .{});
    return switch (term) {
        .Exited => |code| code == 0,
        else => false,
    };
}

fn isLocalPortOpen(port: u16) bool {
    const addr = std.net.Address.parseIp4("127.0.0.1", port) catch return false;
    var stream = std.net.tcpConnectToAddress(addr) catch return false;
    stream.close();
    return true;
}

fn waitLocalPortOpen(port: u16, timeout_ms: u32) bool {
    const interval_ms: u32 = 100;
    var waited_ms: u32 = 0;
    while (true) {
        if (isLocalPortOpen(port)) return true;
        if (waited_ms >= timeout_ms) return false;
        std.Thread.sleep(@as(u64, interval_ms) * std.time.ns_per_ms);
        waited_ms = @min(timeout_ms, waited_ms + interval_ms);
    }
}

fn readFileAllocCompat(allocator: std.mem.Allocator, path: []const u8, max_bytes: usize) ![]u8 {
    var file = try std.fs.openFileAbsolute(path, .{ .mode = .read_only });
    defer file.close();

    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(allocator);

    var buf: [4096]u8 = undefined;
    while (true) {
        const n = try file.read(&buf);
        if (n == 0) break;
        if (list.items.len + n > max_bytes) return error.FileTooBig;
        try list.appendSlice(allocator, buf[0..n]);
    }
    return try list.toOwnedSlice(allocator);
}

fn parseConfigFile(allocator: std.mem.Allocator, path: []const u8) !WebtestConfig {
    debugLog("parseConfigFile path={s}", .{path});
    const bytes = try readFileAllocCompat(allocator, path, 1024 * 1024);
    debugLog("parseConfigFile read bytes={d}", .{bytes.len});
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
    debugLog("parseConfigFile json parsed", .{});
    const root = parsed.value;
    if (root != .object) return error.InvalidConfig;
    const obj = root.object;

    const batch_id = switch (obj.get("batch_id") orelse return error.InvalidConfig) {
        .string => |v| try allocator.dupe(u8, v),
        else => return error.InvalidConfig,
    };
    const url = switch (obj.get("url") orelse return error.InvalidConfig) {
        .string => |v| try allocator.dupe(u8, v),
        else => return error.InvalidConfig,
    };
    const output_json = switch (obj.get("output_json") orelse return error.InvalidConfig) {
        .string => |v| try allocator.dupe(u8, v),
        else => return error.InvalidConfig,
    };
    const output_stream = if (obj.get("output_stream")) |value| switch (value) {
        .null => try allocator.dupe(u8, ""),
        .string => |v| try allocator.dupe(u8, v),
        else => return error.InvalidConfig,
    } else try allocator.dupe(u8, "");
    const legacy_result_file = if (obj.get("legacy_result_file")) |value| switch (value) {
        .null => null,
        .string => |v| if (v.len == 0) null else try allocator.dupe(u8, v),
        else => return error.InvalidConfig,
    } else null;
    const legacy_stream_file = if (obj.get("legacy_stream_file")) |value| switch (value) {
        .null => null,
        .string => |v| if (v.len == 0) null else try allocator.dupe(u8, v),
        else => return error.InvalidConfig,
    } else null;
    const legacy_emit_stop = if (obj.get("legacy_emit_stop")) |value|
        try parseBoolish(value)
    else
        true;
    const runtime_root = if (obj.get("runtime_root")) |value| switch (value) {
        .null => null,
        .string => |v| try allocator.dupe(u8, v),
        else => return error.InvalidConfig,
    } else null;
    const timeout_ms = switch (obj.get("timeout_ms") orelse return error.InvalidConfig) {
        .integer => |v| @as(u32, @intCast(v)),
        .number_string => |v| try parseU32(v),
        else => return error.InvalidConfig,
    };
    const retry_timeout_ms = (try parseOptionalU32(obj, "retry_timeout_ms")) orelse (timeout_ms *| 2);
    const warmup = switch (obj.get("warmup") orelse return error.InvalidConfig) {
        .integer => |v| @as(u8, @intCast(v)),
        .number_string => |v| try parseU8(v),
        else => return error.InvalidConfig,
    };
    const attempts = switch (obj.get("attempts") orelse return error.InvalidConfig) {
        .integer => |v| @as(u8, @intCast(v)),
        .number_string => |v| try parseU8(v),
        else => return error.InvalidConfig,
    };
    const concurrency = switch (obj.get("concurrency") orelse return error.InvalidConfig) {
        .integer => |v| @as(u16, @intCast(v)),
        .number_string => |v| @as(u16, @intCast(try parseU32(v))),
        else => return error.InvalidConfig,
    };

    const ParsedPlan = try parseTargetsPlan(allocator, obj, concurrency);

    return .{
        .batch_id = batch_id,
        .url = url,
        .timeout_ms = timeout_ms,
        .retry_timeout_ms = retry_timeout_ms,
        .warmup = warmup,
        .attempts = attempts,
        .concurrency = concurrency,
        .output_json = output_json,
        .output_stream = output_stream,
        .legacy_result_file = legacy_result_file,
        .legacy_stream_file = legacy_stream_file,
        .legacy_emit_stop = legacy_emit_stop,
        .runtime_root = runtime_root,
        .groups = ParsedPlan.groups,
        .targets = ParsedPlan.targets,
    };
}

const ParsedTargetsPlan = struct {
    groups: []GroupConfig,
    targets: []TargetConfig,
};

fn parseTargetConfig(allocator: std.mem.Allocator, item: std.json.Value, group_name: []const u8) !TargetConfig {
    if (item != .object) return error.InvalidConfig;
    const tobj = item.object;
    const identity = if (tobj.get("identity")) |value| switch (value) {
        .string => |v| try allocator.dupe(u8, v),
        else => return error.InvalidConfig,
    } else switch (tobj.get("id") orelse return error.InvalidConfig) {
        .string => |v| try allocator.dupe(u8, v),
        else => return error.InvalidConfig,
    };
    return .{
        .id = switch (tobj.get("id") orelse return error.InvalidConfig) {
            .string => |v| try allocator.dupe(u8, v),
            else => return error.InvalidConfig,
        },
        .identity = identity,
        .group = try allocator.dupe(u8, group_name),
        .test_port = switch (tobj.get("test_port") orelse return error.InvalidConfig) {
            .integer => |v| @as(u16, @intCast(v)),
            .number_string => |v| @as(u16, @intCast(try parseU32(v))),
            else => return error.InvalidConfig,
        },
        .start_script = try parseOptionalString(allocator, tobj, "start_script"),
        .stop_script = try parseOptionalString(allocator, tobj, "stop_script"),
        .wait_port = try parseOptionalU16(tobj, "wait_port"),
        .wait_timeout_ms = try parseOptionalU32(tobj, "wait_timeout_ms"),
        .previous_latency_ms = try parseOptionalU32(tobj, "previous_latency_ms"),
    };
}

fn parseTargetsPlan(allocator: std.mem.Allocator, obj: std.json.ObjectMap, default_concurrency: u16) !ParsedTargetsPlan {
    if (obj.get("groups")) |groups_val| {
        if (groups_val != .array) return error.InvalidConfig;
        if (groups_val.array.items.len == 0) return error.InvalidConfig;
        var total_targets: usize = 0;
        for (groups_val.array.items) |group_item| {
            if (group_item != .object) return error.InvalidConfig;
            const gobj = group_item.object;
            const targets_val = gobj.get("targets") orelse return error.InvalidConfig;
            if (targets_val != .array) return error.InvalidConfig;
            total_targets += targets_val.array.items.len;
        }

        const groups = try allocator.alloc(GroupConfig, groups_val.array.items.len);
        const targets = try allocator.alloc(TargetConfig, total_targets);
        var target_index: usize = 0;
        for (groups_val.array.items, 0..) |group_item, group_idx| {
            const gobj = group_item.object;
            const raw_name = switch (gobj.get("name") orelse return error.InvalidConfig) {
                .string => |v| v,
                else => return error.InvalidConfig,
            };
            const group_concurrency = (try parseOptionalU16(gobj, "concurrency")) orelse default_concurrency;
            const targets_val = gobj.get("targets") orelse return error.InvalidConfig;
            groups[group_idx] = .{
                .name = try allocator.dupe(u8, raw_name),
                .concurrency = if (group_concurrency == 0) 1 else group_concurrency,
                .start_index = target_index,
                .target_count = targets_val.array.items.len,
            };
            for (targets_val.array.items) |target_item| {
                targets[target_index] = try parseTargetConfig(allocator, target_item, raw_name);
                target_index += 1;
            }
        }
        return .{ .groups = groups, .targets = targets };
    }

    const targets_val = obj.get("targets") orelse return error.InvalidConfig;
    if (targets_val != .array) return error.InvalidConfig;
    const groups = try allocator.alloc(GroupConfig, 1);
    groups[0] = .{
        .name = try allocator.dupe(u8, "default"),
        .concurrency = if (default_concurrency == 0) 1 else default_concurrency,
        .start_index = 0,
        .target_count = targets_val.array.items.len,
    };
    const targets = try allocator.alloc(TargetConfig, targets_val.array.items.len);
    for (targets_val.array.items, 0..) |item, idx| {
        targets[idx] = try parseTargetConfig(allocator, item, "default");
    }
    return .{ .groups = groups, .targets = targets };
}

fn openAppendFile(path: []const u8) !std.fs.File {
    const fd = try std.posix.open(path, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .APPEND = true,
    }, 0o644);
    return .{ .handle = fd };
}

fn writeLineAtomic(file: std.fs.File, line: []const u8) !void {
    var stack_buf: [512]u8 = undefined;
    if (line.len + 1 <= stack_buf.len) {
        @memcpy(stack_buf[0..line.len], line);
        stack_buf[line.len] = '\n';
        try file.writeAll(stack_buf[0 .. line.len + 1]);
    } else {
        try file.writeAll(line);
        try file.writeAll("\n");
    }
}

fn appendJsonlLine(path: []const u8, line: []const u8) !void {
    if (path.len == 0) return;
    var file = try openAppendFile(path);
    defer file.close();
    try writeLineAtomic(file, line);
}

fn writeTextFile(path: []const u8, bytes: []const u8) !void {
    var file = try std.fs.cwd().createFile(path, .{ .truncate = true });
    defer file.close();
    try file.writeAll(bytes);
}

fn writeSnapshot(state: *State) !void {
    debugLog("writeSnapshot enter", .{});
    state.mutex.lock();
    defer state.mutex.unlock();
    const cfg = state.config orelse return;

    var arena_state = std.heap.ArenaAllocator.init(state.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Snapshot = struct {
        batch_id: []const u8,
        url: []const u8,
        phase: []const u8,
        updated_at_ms: i64,
        concurrency: u16,
        timeout_ms: u32,
        warmup: u8,
        attempts: u8,
        groups: []const GroupConfig,
        results: []const TargetResult,
    };

    var writer: std.Io.Writer.Allocating = .init(arena);
    defer writer.deinit();
    try std.json.Stringify.value(Snapshot{
        .batch_id = cfg.batch_id,
        .url = cfg.url,
        .phase = @tagName(state.phase),
        .updated_at_ms = nowMs(),
        .concurrency = cfg.concurrency,
        .timeout_ms = cfg.timeout_ms,
        .warmup = cfg.warmup,
        .attempts = cfg.attempts,
        .groups = cfg.groups,
        .results = state.results,
    }, .{ .whitespace = .indent_2 }, &writer.writer);
    try writer.writer.writeByte('\n');
    try writeTextFile(cfg.output_json, writer.written());
    state.last_snapshot_ms = nowMs();
    debugLog("writeSnapshot ok", .{});
}

fn maybeWriteIntermediateSnapshot(state: *State) void {
    if (!state.is_daemon) return;
    state.mutex.lock();
    const should_write = (nowMs() - state.last_snapshot_ms) >= 2000;
    state.mutex.unlock();
    if (should_write) {
        writeSnapshot(state) catch {};
    }
}

fn appendEvent(state: *State, line: []const u8) void {
    state.mutex.lock();
    defer state.mutex.unlock();
    const cfg = state.config orelse return;
    if (cfg.output_stream.len == 0) return;
    if (state.output_stream_file) |f| {
        writeLineAtomic(f, line) catch {};
    } else {
        appendJsonlLine(cfg.output_stream, line) catch {};
    }
}

fn appendLegacyLine(state: *State, line: []const u8) void {
    state.mutex.lock();
    defer state.mutex.unlock();
    const cfg = state.config orelse return;
    if (state.legacy_result_handle) |f| {
        writeLineAtomic(f, line) catch {};
    } else if (cfg.legacy_result_file) |path| {
        appendJsonlLine(path, line) catch {};
    }
    if (state.legacy_stream_handle) |f| {
        writeLineAtomic(f, line) catch {};
    } else if (cfg.legacy_stream_file) |path| {
        appendJsonlLine(path, line) catch {};
    }
}

fn emitTestingState(state: *State, result: *TargetResult) void {
    const cfg = state.config orelse return;
    var arena_state = std.heap.ArenaAllocator.init(state.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    if (cfg.output_stream.len != 0) {
        var event_writer: std.Io.Writer.Allocating = .init(arena);
        defer event_writer.deinit();
        std.json.Stringify.value(.{
            .type = "state",
            .group = result.group,
            .id = result.id,
            .identity = result.identity,
            .test_port = result.test_port,
            .state = result.state,
            .updated_at_ms = result.updated_at_ms,
        }, .{}, &event_writer.writer) catch {};
        appendEvent(state, event_writer.written());
    }

    if (cfg.legacy_result_file != null or cfg.legacy_stream_file != null) {
        var line_buf: [96]u8 = undefined;
        const line = std.fmt.bufPrint(&line_buf, "{s}>testing...", .{result.id}) catch "";
        if (line.len != 0) appendLegacyLine(state, line);
    }
}

fn emitFinalResult(state: *State, result: *TargetResult) void {
    const cfg = state.config orelse return;
    var arena_state = std.heap.ArenaAllocator.init(state.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    if (cfg.output_stream.len != 0) {
        var event_writer: std.Io.Writer.Allocating = .init(arena);
        defer event_writer.deinit();
        std.json.Stringify.value(.{
            .type = "result",
            .group = result.group,
            .id = result.id,
            .identity = result.identity,
            .test_port = result.test_port,
            .state = result.state,
            .latency_ms = result.latency_ms,
            .response_code = result.response_code,
            .updated_at_ms = result.updated_at_ms,
        }, .{}, &event_writer.writer) catch {};
        appendEvent(state, event_writer.written());
    }

    if (cfg.legacy_result_file != null or cfg.legacy_stream_file != null) {
        var line_buf: [96]u8 = undefined;
        const line = if (std.mem.eql(u8, result.state, "ok") and result.latency_ms != null)
            std.fmt.bufPrint(&line_buf, "{s}>{d}", .{ result.id, result.latency_ms.? }) catch ""
        else if (std.mem.eql(u8, result.state, "timeout"))
            std.fmt.bufPrint(&line_buf, "{s}>timeout", .{result.id}) catch ""
        else if (std.mem.eql(u8, result.state, "stopped"))
            std.fmt.bufPrint(&line_buf, "{s}>stopped", .{result.id}) catch ""
        else
            std.fmt.bufPrint(&line_buf, "{s}>failed", .{result.id}) catch "";
        if (line.len != 0) appendLegacyLine(state, line);
    }
}

fn processTarget(state: *State, idx: usize) void {
    state.mutex.lock();
    const cfg = state.config orelse {
        state.mutex.unlock();
        return;
    };
    const target = cfg.targets[idx];
    const stop_now = state.stop_requested;
    var result = &state.results[idx];
    if (stop_now) {
        result.state = "stopped";
        result.updated_at_ms = nowMs();
        state.mutex.unlock();
        emitFinalResult(state, result);
        maybeWriteIntermediateSnapshot(state);
        return;
    }
    state.mutex.unlock();

    if (target.start_script) |start_script| {
        debugLog("target {s} start hook begin wait_port={d}", .{ result.id, target.wait_port orelse 0 });
        if (!runShellScript(state.allocator, start_script, cfg.runtime_root)) {
            state.mutex.lock();
            result = &state.results[idx];
            result.state = "failed";
            result.updated_at_ms = nowMs();
            result.latency_ms = null;
            result.response_code = null;
            if (result.err_text) |msg| state.allocator.free(msg);
            result.err_text = state.allocator.dupe(u8, "HookStartFailed") catch null;
            state.mutex.unlock();
            emitFinalResult(state, result);
            maybeWriteIntermediateSnapshot(state);
            return;
        }
        if (target.wait_port) |wait_port| {
            const wait_timeout_ms = target.wait_timeout_ms orelse 5000;
            debugLog("target {s} waiting port {d} timeout={d}", .{ result.id, wait_port, wait_timeout_ms });
            if (!waitLocalPortOpen(wait_port, wait_timeout_ms)) {
                debugLog("target {s} wait port timeout", .{result.id});
                if (target.stop_script) |stop_script| {
                    _ = runShellScript(state.allocator, stop_script, cfg.runtime_root);
                }
                state.mutex.lock();
                result = &state.results[idx];
                result.state = "failed";
                result.updated_at_ms = nowMs();
                result.latency_ms = null;
                result.response_code = null;
                if (result.err_text) |msg| state.allocator.free(msg);
                result.err_text = state.allocator.dupe(u8, "HookWaitTimeout") catch null;
                state.mutex.unlock();
                emitFinalResult(state, result);
                maybeWriteIntermediateSnapshot(state);
                return;
            }
            debugLog("target {s} wait port ready", .{result.id});
        }
    }

    state.mutex.lock();
    result = &state.results[idx];
    result.state = "testing";
    result.updated_at_ms = nowMs();
    state.mutex.unlock();
    emitTestingState(state, result);
    maybeWriteIntermediateSnapshot(state);
    debugLog("probe start port={d}", .{cfg.targets[idx].test_port});

    var arena_state = std.heap.ArenaAllocator.init(state.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const probe = probePort(arena, cfg.url, cfg.targets[idx].test_port, cfg.timeout_ms, cfg.retry_timeout_ms, cfg.warmup, cfg.attempts) catch |err| blk: {
        state.mutex.lock();
        result = &state.results[idx];
        result.state = if (err == ProbeError.Timeout) "timeout" else "failed";
        result.updated_at_ms = nowMs();
        result.latency_ms = null;
        result.response_code = null;
        if (result.err_text) |msg| state.allocator.free(msg);
        result.err_text = state.allocator.dupe(u8, @errorName(err)) catch null;
        state.mutex.unlock();
        debugLog("probe fail {s}", .{@errorName(err)});
        break :blk null;
    };

    if (probe) |ok_probe| {
        state.mutex.lock();
        result = &state.results[idx];
        if (ok_probe.ok) {
            result.state = "ok";
            result.latency_ms = ok_probe.elapsed_ms;
            result.response_code = ok_probe.status_code;
        } else {
            result.state = if (std.mem.eql(u8, ok_probe.err_text, "Timeout")) "timeout" else "failed";
            result.latency_ms = null;
            result.response_code = null;
        }
        if (result.err_text) |msg| state.allocator.free(msg);
        result.err_text = state.allocator.dupe(u8, ok_probe.err_text) catch null;
        result.updated_at_ms = nowMs();
        state.mutex.unlock();
        debugLog("probe done state={s}", .{result.state});
    }

    if (target.stop_script) |stop_script| {
        _ = runShellScript(state.allocator, stop_script, cfg.runtime_root);
    }

    emitFinalResult(state, &state.results[idx]);
    maybeWriteIntermediateSnapshot(state);
}

fn workerThread(state: *State, next_index: *std.atomic.Value(usize), start_index: usize, end_index: usize) void {
    while (true) {
        const offset = next_index.fetchAdd(1, .monotonic);
        const idx = start_index + offset;
        if (idx >= end_index) break;
        processTarget(state, idx);
    }
}

fn runGroupWorkers(state: *State, group: GroupConfig) void {
    if (group.target_count == 0) return;
    const start_index = group.start_index;
    const end_index = group.start_index + group.target_count;
    const configured_concurrency = if (group.concurrency == 0) 1 else group.concurrency;
    const worker_count: usize = @min(@as(usize, configured_concurrency), group.target_count);
    var next_index: std.atomic.Value(usize) = .init(0);
    var threads = state.allocator.alloc(std.Thread, worker_count) catch {
        state.mutex.lock();
        state.phase = .failed;
        state.worker_active = false;
        state.mutex.unlock();
        return;
    };
    defer state.allocator.free(threads);

    for (threads, 0..) |*thread, idx| {
        thread.* = std.Thread.spawn(.{}, workerThread, .{ state, &next_index, start_index, end_index }) catch {
            for (threads[0..idx]) |started| started.join();
            state.mutex.lock();
            state.phase = .failed;
            state.worker_active = false;
            state.mutex.unlock();
            return;
        };
    }

    for (threads) |thread| {
        thread.join();
    }
}

fn workerMain(state: *State) void {
    debugLog("worker start", .{});
    state.mutex.lock();
    const cfg = state.config orelse {
        state.worker_active = false;
        state.phase = .failed;
        state.mutex.unlock();
        return;
    };
    state.phase = .running;
    state.stop_requested = false;
    state.worker_active = true;
    state.closeStreamHandles();
    if (cfg.output_stream.len != 0) {
        state.output_stream_file = openAppendFile(cfg.output_stream) catch null;
    }
    if (cfg.legacy_result_file) |path| {
        state.legacy_result_handle = openAppendFile(path) catch null;
    }
    if (cfg.legacy_stream_file) |path| {
        state.legacy_stream_handle = openAppendFile(path) catch null;
    }
    state.mutex.unlock();
    defer {
        state.mutex.lock();
        state.closeStreamHandles();
        state.mutex.unlock();
    }

    if (state.is_daemon) {
        writeSnapshot(state) catch {};
    }

    for (cfg.groups) |group| {
        state.mutex.lock();
        const stop_now = state.stop_requested or state.phase == .failed;
        state.mutex.unlock();
        if (stop_now) break;
        debugLog("group start name={s} concurrency={d} targets={d}", .{ group.name, group.concurrency, group.target_count });
        runGroupWorkers(state, group);
        debugLog("group done name={s}", .{group.name});
    }

    state.mutex.lock();
    state.phase = if (state.stop_requested) .stopping else .done;
    state.worker_active = false;
    state.mutex.unlock();
    writeSnapshot(state) catch {};
    debugLog("worker done phase={s}", .{@tagName(state.phase)});
    if (cfg.legacy_emit_stop) {
        appendLegacyLine(state, "stop>stop");
    }

    if (cfg.output_stream.len != 0) {
        var done_arena_state = std.heap.ArenaAllocator.init(state.allocator);
        defer done_arena_state.deinit();
        var event_writer: std.Io.Writer.Allocating = .init(done_arena_state.allocator());
        defer event_writer.deinit();
        std.json.Stringify.value(.{
            .type = "done",
            .phase = @tagName(state.phase),
            .updated_at_ms = nowMs(),
        }, .{}, &event_writer.writer) catch {};
        appendEvent(state, event_writer.written());
    }
}

fn runBatchOnce(allocator: std.mem.Allocator, config_path: []const u8) !void {
    debugLog("runBatchOnce config={s}", .{config_path});
    var state = State{ .allocator = allocator, .is_daemon = true };
    defer state.clear();

    state.config = try parseConfigFile(state.allocator, config_path);
    debugLog("parseConfig ok", .{});
    const cfg = state.config.?;
    state.results = try state.allocator.alloc(TargetResult, cfg.targets.len);
    for (cfg.targets, 0..) |t, idx| {
        state.results[idx] = .{
            .id = try state.allocator.dupe(u8, t.id),
            .identity = try state.allocator.dupe(u8, t.identity),
            .group = try state.allocator.dupe(u8, t.group),
            .test_port = t.test_port,
            .state = "waiting",
            .updated_at_ms = nowMs(),
        };
    }
    workerMain(&state);
}

fn handleCommand(allocator: std.mem.Allocator, state: *State, command: []const u8) ![]const u8 {
    debugLog("cmd={s}", .{command});
    var parts = std.mem.tokenizeScalar(u8, command, ' ');
    const verb = parts.next() orelse return try allocator.dupe(u8, "invalid\n");

    if (std.mem.eql(u8, verb, "ping")) {
        return try allocator.dupe(u8, "pong\n");
    }

    if (std.mem.eql(u8, verb, "status")) {
        state.mutex.lock();
        defer state.mutex.unlock();
        const cfg = state.config;
        return try std.fmt.allocPrint(
            allocator,
            "{{\"phase\":\"{s}\",\"active\":{s},\"stop_requested\":{s},\"batch_id\":\"{s}\",\"targets\":{d}}}\n",
            .{
                @tagName(state.phase),
                if (state.worker_active) "true" else "false",
                if (state.stop_requested) "true" else "false",
                if (cfg) |cfgv| cfgv.batch_id else "",
                if (cfg) |cfgv| cfgv.targets.len else 0,
            },
        );
    }

    if (std.mem.eql(u8, verb, "stop")) {
        state.mutex.lock();
        defer state.mutex.unlock();
        state.stop_requested = true;
        if (state.phase == .running) state.phase = .stopping;
        return try allocator.dupe(u8, "stopping\n");
    }

    if (std.mem.eql(u8, verb, "run")) {
        const config_path = parts.next() orelse return try allocator.dupe(u8, "invalid\n");
        state.mutex.lock();
        if (state.worker_active) {
            state.mutex.unlock();
            return try allocator.dupe(u8, "busy\n");
        }
        state.clear();
        state.config = parseConfigFile(state.allocator, config_path) catch |err| {
            state.phase = .failed;
            state.last_error = state.allocator.dupe(u8, @errorName(err)) catch null;
            state.mutex.unlock();
            return try std.fmt.allocPrint(allocator, "error:{s}\n", .{@errorName(err)});
        };
        const cfg = state.config.?;
        state.results = try state.allocator.alloc(TargetResult, cfg.targets.len);
        for (cfg.targets, 0..) |t, idx| {
            state.results[idx] = .{
                .id = try state.allocator.dupe(u8, t.id),
                .identity = try state.allocator.dupe(u8, t.identity),
                .group = try state.allocator.dupe(u8, t.group),
                .test_port = t.test_port,
                .state = "waiting",
                .updated_at_ms = nowMs(),
            };
        }
        state.phase = .ready;
        state.stop_requested = false;
        state.worker_active = true;
        state.mutex.unlock();

        const thread = try std.Thread.spawn(.{}, workerMain, .{state});
        thread.detach();
        return try allocator.dupe(u8, "started\n");
    }

    return try allocator.dupe(u8, "unknown-command\n");
}

fn runWebtestd(allocator: std.mem.Allocator, socket_path: []const u8) !void {
    debugLog("webtestd start socket={s}", .{socket_path});
    if (socket_path.len != 0) {
        std.fs.cwd().deleteFile(socket_path) catch {};
    }
    var addr = try std.net.Address.initUnix(socket_path);
    var server = try addr.listen(.{});
    defer {
        server.deinit();
        std.fs.cwd().deleteFile(socket_path) catch {};
    }

    var state = State{ .allocator = allocator, .is_daemon = true };
    defer state.clear();

    while (true) {
        debugLog("accept wait", .{});
        var conn = server.accept() catch |err| {
            debugLog("accept err {s}", .{@errorName(err)});
            continue;
        };
        defer conn.stream.close();
        debugLog("accept ok", .{});

        var read_buf: [1024]u8 = undefined;
        const n = conn.stream.read(&read_buf) catch |err| {
            debugLog("read err {s}", .{@errorName(err)});
            continue;
        };
        if (n == 0) {
            debugLog("read eof", .{});
            continue;
        }
        debugLog("read n={d}", .{n});
        const command = std.mem.trim(u8, read_buf[0..n], " \r\n\t");

        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const response = handleCommand(arena, &state, command) catch |err| {
            debugLog("handle err {s}", .{@errorName(err)});
            continue;
        };
        debugLog("write response", .{});
        conn.stream.writeAll(response) catch |err| {
            debugLog("write err {s}", .{@errorName(err)});
            continue;
        };
    }
}

pub fn main() !void {
    if (std.posix.getenv("WEBTEST_DEBUG")) |v| {
        debug_enabled = std.mem.eql(u8, v, "1");
    }
    const allocator = std.heap.c_allocator;
    const argv = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, argv);

    if (argv.len <= 1 or std.mem.eql(u8, argv[1], "--help") or std.mem.eql(u8, argv[1], "-h")) {
        printUsage();
        return;
    }
    if (std.mem.eql(u8, argv[1], "--version")) {
        std.debug.print("{s}\n", .{version});
        return;
    }
    if (std.mem.eql(u8, argv[1], "run")) {
        if (argv.len != 4 or !std.mem.eql(u8, argv[2], "--config")) return error.InvalidArgument;
        try runBatchOnce(allocator, argv[3]);
        return;
    }
    if (!std.mem.eql(u8, argv[1], "webtestd")) return error.InvalidArgument;

    var socket_path: []const u8 = "/tmp/status-webtest.sock";
    var i: usize = 2;
    while (i < argv.len) : (i += 1) {
        if (std.mem.eql(u8, argv[i], "--socket-path")) {
            i += 1;
            if (i >= argv.len) return error.InvalidArgument;
            socket_path = argv[i];
        } else {
            return error.InvalidArgument;
        }
    }

    try runWebtestd(allocator, socket_path);
}
