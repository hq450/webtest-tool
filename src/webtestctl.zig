const std = @import("std");
const build_options = @import("build_options");

const version = build_options.version;

const Options = struct {
    socket_path: []const u8 = "/tmp/status-webtest.sock",
    command: []const u8,
};

fn printUsage() void {
    std.debug.print(
        \\webtestctl {s}
        \\
        \\Usage:
        \\  webtestctl [--socket-path <path>] ping
        \\  webtestctl [--socket-path <path>] status
        \\  webtestctl [--socket-path <path>] stop
        \\  webtestctl [--socket-path <path>] run --config <path>
        \\  webtestctl [--socket-path <path>] send <raw-command>
        \\  webtestctl follow --file <path> --stream <path> --prefix <str> --view <str> --cursor-file <path>
        \\  webtestctl --help
        \\  webtestctl --version
        \\
    , .{version});
}

const FollowOptions = struct {
    file_path: []const u8,
    stream_path: []const u8,
    prefix: []const u8,
    view: []const u8,
    cursor_file: []const u8,
};

fn parseFollowOptions(argv: []const [:0]u8) !FollowOptions {
    var file_path: ?[]const u8 = null;
    var stream_path: ?[]const u8 = null;
    var prefix: ?[]const u8 = null;
    var view: ?[]const u8 = null;
    var cursor_file: ?[]const u8 = null;
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (i + 1 >= argv.len) return error.InvalidArgument;
        i += 1;
        const val = argv[i];
        if (std.mem.eql(u8, arg, "--file")) {
            file_path = val;
        } else if (std.mem.eql(u8, arg, "--stream")) {
            stream_path = val;
        } else if (std.mem.eql(u8, arg, "--prefix")) {
            prefix = val;
        } else if (std.mem.eql(u8, arg, "--view")) {
            view = val;
        } else if (std.mem.eql(u8, arg, "--cursor-file")) {
            cursor_file = val;
        } else {
            return error.InvalidArgument;
        }
    }
    return .{
        .file_path = file_path orelse return error.InvalidArgument,
        .stream_path = stream_path orelse return error.InvalidArgument,
        .prefix = prefix orelse return error.InvalidArgument,
        .view = view orelse return error.InvalidArgument,
        .cursor_file = cursor_file orelse return error.InvalidArgument,
    };
}

fn readFileAllocCompat(allocator: std.mem.Allocator, file: std.fs.File, max_bytes: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var chunk: [8192]u8 = undefined;
    while (true) {
        const n = try file.read(&chunk);
        if (n == 0) break;
        if (out.items.len + n > max_bytes) return error.FileTooBig;
        try out.appendSlice(allocator, chunk[0..n]);
    }
    return out.toOwnedSlice(allocator);
}

fn emitSnapshot(allocator: std.mem.Allocator, file_path: []const u8, prefix: []const u8, stdout: std.fs.File) !void {
    const file = std.fs.cwd().openFile(file_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer file.close();

    const data = try readFileAllocCompat(allocator, file, 8 * 1024 * 1024);
    defer allocator.free(data);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);

    try out.appendSlice(allocator, prefix);
    try out.appendSlice(allocator, "_BEGIN__\n");

    var chunk_lines: usize = 0;
    var line_start: usize = 0;
    var pos: usize = 0;
    while (pos <= data.len) : (pos += 1) {
        if (pos == data.len or data[pos] == '\n') {
            if (pos == data.len and line_start == data.len) break;
            var line = data[line_start..pos];
            if (line.len > 0 and line[line.len - 1] == '\r') {
                line = line[0 .. line.len - 1];
            }
            if (chunk_lines == 0) {
                try out.appendSlice(allocator, prefix);
                try out.appendSlice(allocator, "_CHUNK__");
            }
            try out.appendSlice(allocator, line);
            try out.appendSlice(allocator, "__FSS_NL__");
            chunk_lines += 1;
            if (chunk_lines == 64) {
                try out.append(allocator, '\n');
                chunk_lines = 0;
            }
            line_start = pos + 1;
        }
    }
    if (chunk_lines > 0) {
        try out.append(allocator, '\n');
    }
    try out.appendSlice(allocator, prefix);
    try out.appendSlice(allocator, "_END__\n");

    try stdout.writeAll(out.items);
}

fn runFollow(allocator: std.mem.Allocator, opts: FollowOptions) !void {
    var prev_view_buf: [128]u8 = undefined;
    var prev_view: []const u8 = "";
    var prev_inode: u64 = 0;
    var prev_offset: u64 = 0;
    var had_cursor = false;

    if (std.fs.cwd().openFile(opts.cursor_file, .{})) |cf| {
        defer cf.close();
        var cbuf: [256]u8 = undefined;
        const cn = cf.readAll(&cbuf) catch 0;
        const trimmed = std.mem.trim(u8, cbuf[0..cn], " \t\r\n");
        var it = std.mem.splitScalar(u8, trimmed, '\t');
        const v_part = it.next() orelse "";
        const i_part = it.next() orelse "";
        const o_part = it.next() orelse "";
        if (v_part.len > 0 and v_part.len <= prev_view_buf.len and i_part.len > 0 and o_part.len > 0) {
            @memcpy(prev_view_buf[0..v_part.len], v_part);
            prev_view = prev_view_buf[0..v_part.len];
            prev_inode = std.fmt.parseInt(u64, i_part, 10) catch 0;
            prev_offset = std.fmt.parseInt(u64, o_part, 10) catch 0;
            had_cursor = true;
        }
    } else |_| {}

    var cur_inode: u64 = 0;
    var cur_size: u64 = 0;
    var stream_exists = false;
    if (std.fs.cwd().openFile(opts.stream_path, .{})) |sf| {
        defer sf.close();
        // Use posix.fstat (fstat64) instead of sf.stat() (statx) for Linux 2.6.36 compatibility.
        if (std.posix.fstat(sf.handle)) |st| {
            cur_inode = @intCast(st.ino);
            cur_size = @intCast(@max(st.size, 0));
            stream_exists = true;
        } else |_| {}
    } else |_| {}

    const stdout = std.fs.File.stdout();
    var new_offset: u64 = prev_offset;

    if (!had_cursor or !std.mem.eql(u8, opts.view, prev_view) or cur_inode != prev_inode or cur_size < prev_offset) {
        try emitSnapshot(allocator, opts.file_path, opts.prefix, stdout);
        new_offset = cur_size;
    } else if (stream_exists and cur_size > prev_offset) {
        const sf = try std.fs.cwd().openFile(opts.stream_path, .{});
        defer sf.close();
        try sf.seekTo(prev_offset);
        const to_read: usize = @intCast(@min(cur_size - prev_offset, 4 * 1024 * 1024));
        const buf = try allocator.alloc(u8, to_read);
        defer allocator.free(buf);
        const n = try sf.readAll(buf);
        // Only consume up to the last complete newline so partial writes are never torn.
        var valid_len: usize = 0;
        if (std.mem.lastIndexOfScalar(u8, buf[0..n], '\n')) |nl_pos| {
            valid_len = nl_pos + 1;
        }
        if (valid_len > 0) {
            const is_test_live = std.mem.eql(u8, opts.view, "test-live");
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(allocator);
            var start: usize = 0;
            for (buf[0..valid_len], 0..) |ch, idx| {
                if (ch == '\n') {
                    var line = buf[start..idx];
                    if (line.len > 0 and line[line.len - 1] == '\r') {
                        line = line[0 .. line.len - 1];
                    }
                    if (is_test_live and std.mem.eql(u8, line, "refresh>snapshot")) {
                        if (out.items.len > 0) {
                            try stdout.writeAll(out.items);
                            out.clearRetainingCapacity();
                        }
                        try emitSnapshot(allocator, opts.file_path, opts.prefix, stdout);
                    } else {
                        try out.appendSlice(allocator, line);
                        try out.append(allocator, '\n');
                    }
                    start = idx + 1;
                }
            }
            if (out.items.len > 0) {
                try stdout.writeAll(out.items);
            }
            new_offset = prev_offset + valid_len;
        }
    }

    if (!had_cursor or !std.mem.eql(u8, opts.view, prev_view) or cur_inode != prev_inode or new_offset != prev_offset) {
        var line_buf: [256]u8 = undefined;
        const state_line = try std.fmt.bufPrint(&line_buf, "{s}\t{d}\t{d}\n", .{ opts.view, cur_inode, new_offset });
        const cf = try std.fs.cwd().createFile(opts.cursor_file, .{ .truncate = true });
        defer cf.close();
        try cf.writeAll(state_line);
    }
}

fn mapCommand(allocator: std.mem.Allocator, cmd: []const u8, argv: []const [:0]u8, index: *usize) !?[]const u8 {
    if (std.mem.eql(u8, cmd, "ping")) return "ping";
    if (std.mem.eql(u8, cmd, "status")) return "status";
    if (std.mem.eql(u8, cmd, "stop")) return "stop";
    if (std.mem.eql(u8, cmd, "run")) {
        index.* += 1;
        if (index.* >= argv.len or !std.mem.eql(u8, argv[index.*], "--config")) return error.InvalidArgument;
        index.* += 1;
        if (index.* >= argv.len) return error.InvalidArgument;
        return try std.fmt.allocPrint(allocator, "run {s}", .{argv[index.*]});
    }
    return null;
}

fn parseOptions(allocator: std.mem.Allocator, argv: []const [:0]u8) !Options {
    var socket_path: []const u8 = "/tmp/status-webtest.sock";
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--socket-path")) {
            i += 1;
            if (i >= argv.len) return error.InvalidArgument;
            socket_path = argv[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "send")) {
            i += 1;
            if (i >= argv.len) return error.InvalidArgument;
            return .{
                .socket_path = socket_path,
                .command = try allocator.dupe(u8, argv[i]),
            };
        }
        if (try mapCommand(allocator, arg, argv, &i)) |mapped| {
            return .{
                .socket_path = socket_path,
                .command = mapped,
            };
        }
        return error.InvalidArgument;
    }
    return error.InvalidArgument;
}

fn writeAll(stream: std.net.Stream, bytes: []const u8) !void {
    var sent: usize = 0;
    while (sent < bytes.len) {
        const n = try stream.write(bytes[sent..]);
        if (n == 0) return error.WriteFailed;
        sent += n;
    }
}

fn readAndPrintAll(stream: std.net.Stream) !void {
    const stdout = std.fs.File.stdout();
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = stream.read(&buf) catch |err| switch (err) {
            error.ConnectionResetByPeer => break,
            else => return err,
        };
        if (n == 0) break;
        try stdout.writeAll(buf[0..n]);
    }
}

pub fn main() !void {
    var gpa_state = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();

    const argv = try std.process.argsAlloc(gpa);
    defer std.process.argsFree(gpa, argv);

    if (argv.len <= 1) {
        printUsage();
        return;
    }

    if (std.mem.eql(u8, argv[1], "--help") or std.mem.eql(u8, argv[1], "-h")) {
        printUsage();
        return;
    }
    if (std.mem.eql(u8, argv[1], "--version")) {
        try std.fs.File.stdout().writeAll(version ++ "\n");
        return;
    }
    if (std.mem.eql(u8, argv[1], "follow")) {
        const fopts = parseFollowOptions(argv[2..]) catch {
            printUsage();
            return error.InvalidArgument;
        };
        try runFollow(gpa, fopts);
        return;
    }

    const opts = parseOptions(gpa, argv[1..]) catch {
        printUsage();
        return error.InvalidArgument;
    };

    // The peer can reply and close as soon as it reads the command.
    const request = try std.mem.concat(gpa, u8, &.{ opts.command, "\n" });
    defer gpa.free(request);
    var attempt: usize = 0;
    while (attempt < 2) : (attempt += 1) {
        var stream = std.net.connectUnixSocket(opts.socket_path) catch |err| {
            if ((err == error.ConnectionRefused or err == error.FileNotFound) and attempt == 0) {
                std.Thread.sleep(200 * std.time.ns_per_ms);
                continue;
            }
            return err;
        };
        defer stream.close();

        writeAll(stream, request) catch |err| {
            if (err == error.BrokenPipe and attempt == 0) {
                std.Thread.sleep(200 * std.time.ns_per_ms);
                continue;
            }
            return err;
        };
        try readAndPrintAll(stream);
        return;
    }
}
