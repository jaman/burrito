const std = @import("std");
const Io = std.Io;

const logger = @import("logger.zig");
const metadata = @import("metadata.zig");
const install = @import("install.zig");
const wrapper = @import("wrapper.zig");

const MetaStruct = metadata.MetaStruct;

pub fn do_maint(io: Io, args: []const []const u8, install_dir: []const u8) !void {
    var stdout_buf: [64]u8 = undefined;
    var stdout_writer = Io.File.stdout().writer(io, &stdout_buf);
    const stdout = &stdout_writer.interface;

    if (args.len < 1) {
        logger.warn("No sub-command provided!", .{});
    } else {
        if (std.mem.eql(u8, args[0], "uninstall")) {
            try do_uninstall(io, install_dir);
        }

        if (std.mem.eql(u8, args[0], "directory")) {
            try print_install_dir(stdout, install_dir);
        }

        if (std.mem.eql(u8, args[0], "meta")) {
            try print_metadata(stdout);
        }
    }
}

fn confirm() !bool {
    var stdin_buf: [8]u8 = undefined;
    var stdin_reader = Io.File.stdin().reader(std.Options.debug_io, &stdin_buf);
    var stdin = &stdin_reader.interface;

    logger.query("Please confirm this action [y/n]: ", .{});

    if (stdin.takeDelimiterExclusive('\n')) |user_input| {
        if (std.mem.eql(u8, user_input[0..1], "y") or std.mem.eql(u8, user_input[0..1], "Y")) {
            return true;
        }
    } else |err_val| {
        logger.err("Failed to confirm: {t}", .{err_val});
        return err_val;
    }

    return false;
}

fn do_uninstall(io: Io, install_dir: []const u8) !void {
    logger.warn("This will uninstall the application runtime for this Burrito binary!", .{});
    if (try confirm() == false) {
        logger.warn("Uninstall was aborted!", .{});
        logger.info("Quitting.", .{});
        return;
    }

    logger.info("Deleting directory: {s}", .{install_dir});
    try Io.Dir.cwd().deleteTree(io, install_dir);
    logger.info("Uninstall complete!", .{});
    logger.info("Quitting.", .{});
}

fn print_metadata(out: *Io.Writer) !void {
    try out.print("{s}", .{wrapper.RELEASE_METADATA_JSON});
    try out.flush();
}

fn print_install_dir(out: *Io.Writer, install_dir: []const u8) !void {
    try out.print("{s}\n", .{install_dir});
    try out.flush();
}

const running_lock_name = "_running.lock";
const removing_suffix = ".removing";

pub fn hold_running_lock(io: Io, allocator: std.mem.Allocator, install_dir: []const u8) ?Io.File {
    const lock_path = std.fs.path.join(allocator, &.{ install_dir, running_lock_name }) catch return null;
    return Io.Dir.cwd().createFile(io, lock_path, .{ .truncate = false, .lock = .shared }) catch |err| {
        logger.warn("Could not mark this install as running ({t}): {s}", .{ err, lock_path });
        return null;
    };
}

pub fn remove_versions_before_previous(io: Io, install_prefix_path: []const u8, current_install_path: []const u8) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const older = older_installs(io, allocator, install_prefix_path, current_install_path) catch |err| {
        logger.warn("Could not look for older versions in {s}: {t}", .{ install_prefix_path, err });
        return;
    };

    if (older.len < 2) return;

    std.mem.sort(install.Install, older, {}, newer_first);
    for (older[1..]) |old_install| remove_unused_install(io, allocator, old_install);
}

fn older_installs(io: Io, allocator: std.mem.Allocator, install_prefix_path: []const u8, current_install_path: []const u8) ![]install.Install {
    const current_install = (try install.load_install_from_path(io, allocator, current_install_path)) orelse
        return try allocator.alloc(install.Install, 0);

    const prefix_dir = try Io.Dir.cwd().openDir(io, install_prefix_path, .{ .iterate = true });
    defer prefix_dir.close(io);

    var older: std.ArrayList(install.Install) = .empty;
    var entries = prefix_dir.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind != .directory) continue;

        const entry_path = try std.fs.path.join(allocator, &.{ install_prefix_path, entry.name });

        if (std.mem.endsWith(u8, entry.name, removing_suffix)) {
            delete_install_dir(io, entry_path);
            continue;
        }

        if (std.mem.eql(u8, entry_path, current_install_path)) continue;

        const other_install = (try install.load_install_from_path(io, allocator, entry_path)) orelse continue;
        if (!std.mem.eql(u8, current_install.metadata.app_name, other_install.metadata.app_name)) continue;
        if (version_order(current_install.version, other_install.version) != .gt) continue;

        try older.append(allocator, other_install);
    }

    return older.items;
}

fn remove_unused_install(io: Io, allocator: std.mem.Allocator, old_install: install.Install) void {
    const version = old_install.metadata.app_version;

    if (install_running(io, allocator, old_install.install_dir_path)) {
        logger.log_stderr("Kept older version (v{s}): it is running", .{version});
        return;
    }

    const removing_path = std.mem.concat(allocator, u8, &.{ old_install.install_dir_path, removing_suffix }) catch return;
    Io.Dir.cwd().rename(old_install.install_dir_path, Io.Dir.cwd(), removing_path, io) catch |err| {
        logger.log_stderr("Kept older version (v{s}): it could not be moved ({t})", .{ version, err });
        return;
    };

    delete_install_dir(io, removing_path);
    logger.log_stderr("Uninstalled older version (v{s})", .{version});
}

fn install_running(io: Io, allocator: std.mem.Allocator, install_dir: []const u8) bool {
    const lock_path = std.fs.path.join(allocator, &.{ install_dir, running_lock_name }) catch return true;
    const lock_file = Io.Dir.cwd().openFile(io, lock_path, .{ .lock = .exclusive, .lock_nonblocking = true }) catch |err| {
        return err != error.FileNotFound;
    };
    lock_file.close(io);
    return false;
}

fn delete_install_dir(io: Io, install_dir: []const u8) void {
    Io.Dir.cwd().deleteTree(io, install_dir) catch |err| {
        logger.warn("Could not delete {s}: {t}", .{ install_dir, err });
    };
}

fn newer_first(_: void, lhs: install.Install, rhs: install.Install) bool {
    return version_order(lhs.version, rhs.version) == .gt;
}

pub fn version_order(lhs: std.SemanticVersion, rhs: std.SemanticVersion) std.math.Order {
    const order = std.SemanticVersion.order(lhs, rhs);
    if (order != .eq) return order;
    return build_order(lhs.build, rhs.build);
}

fn build_order(lhs: ?[]const u8, rhs: ?[]const u8) std.math.Order {
    const left = lhs orelse return if (rhs == null) .eq else .lt;
    const right = rhs orelse return .gt;

    var left_parts = std.mem.splitScalar(u8, left, '.');
    var right_parts = std.mem.splitScalar(u8, right, '.');
    while (true) {
        const left_part = left_parts.next() orelse return if (right_parts.next() == null) .eq else .lt;
        const right_part = right_parts.next() orelse return .gt;
        const order = identifier_order(left_part, right_part);
        if (order != .eq) return order;
    }
}

fn identifier_order(lhs: []const u8, rhs: []const u8) std.math.Order {
    const left_number = std.fmt.parseUnsigned(u64, lhs, 10) catch null;
    const right_number = std.fmt.parseUnsigned(u64, rhs, 10) catch null;

    if (left_number != null and right_number != null) return std.math.order(left_number.?, right_number.?);
    if (left_number != null) return .lt;
    if (right_number != null) return .gt;
    return std.mem.order(u8, lhs, rhs);
}
