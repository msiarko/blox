const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Uri = std.Uri;
const IpAddress = Io.net.IpAddress;
const log = std.log;

const Self = @This();

pub const queue_capacity = 32;

uri: std.Uri,
uri_buf: []const u8,
message_queue: Io.Queue([]const u8),
buffer: [][]const u8,
ref_count: std.atomic.Value(usize),

pub fn create(allocator: Allocator, peer_uri: []const u8) !*Self {
    const uri_copy = try allocator.dupe(u8, peer_uri);
    errdefer allocator.free(uri_copy);

    const parsed_uri = try Uri.parse(uri_copy);
    const buffer = try allocator.alloc([]const u8, queue_capacity);
    errdefer allocator.free(buffer);

    const self = try allocator.create(Self);
    self.* = .{
        .uri = parsed_uri,
        .uri_buf = uri_copy,
        .buffer = buffer,
        .message_queue = .init(buffer),
        .ref_count = .init(1),
    };
    return self;
}

pub fn retain(self: *Self) void {
    const prev = self.ref_count.fetchAdd(1, .monotonic);
    std.debug.assert(prev > 0);
}

pub fn release(self: *Self, io: Io, allocator: Allocator) void {
    if (self.ref_count.fetchSub(1, .acq_rel) == 1) {
        self.deinit(io, allocator);
        allocator.destroy(self);
    }
}

pub fn deinit(self: *Self, io: Io, allocator: Allocator) void {
    var pending: [queue_capacity][]const u8 = undefined;
    while (true) {
        const n = self.message_queue.get(io, &pending, 0) catch 0;
        if (n == 0) break;
        for (pending[0..n]) |msg| allocator.free(msg);
    }
    self.message_queue.close(io);
    allocator.free(self.buffer);
    allocator.free(self.uri_buf);
    self.* = undefined;
}

pub fn sendMessage(self: *Self, io: Io, allocator: Allocator, msg: []const u8) !void {
    const owned_msg = try allocator.dupe(u8, msg);
    errdefer allocator.free(owned_msg);

    const items = [_][]const u8{owned_msg};
    const put_count = self.message_queue.put(io, &items, 0) catch |err| {
        var buf: [64]u8 = undefined;
        const peer_str = self.print(&buf) catch "unknown";
        log.warn("Failed to send update to peer {s}: {s}", .{ peer_str, @errorName(err) });
        return err;
    };
    if (put_count == 0) {
        var old: [1][]const u8 = undefined;
        const n = self.message_queue.get(io, &old, 0) catch 0;
        for (old[0..n]) |stale| allocator.free(stale);
        self.message_queue.putOne(io, owned_msg) catch |err| {
            var buf: [64]u8 = undefined;
            const peer_str = self.print(&buf) catch "unknown";
            log.warn("Failed to send update to peer {s}: {s}", .{ peer_str, @errorName(err) });
            return err;
        };
    }
}

pub fn getHost(self: *const Self) ![]const u8 {
    if (self.uri.host) |host| {
        return switch (host) {
            .raw => |h| h,
            .percent_encoded => |h| h,
        };
    }
    return error.UriHostMissing;
}

pub fn getPort(self: *const Self) u16 {
    return self.uri.port orelse 80;
}

pub fn getAddress(self: *const Self) !IpAddress {
    const host = try self.getHost();
    const port = self.getPort();
    return try IpAddress.parse(host, port);
}

pub fn print(self: *const Self, buffer: []u8) ![]u8 {
    const host = try self.getHost();
    const port = self.getPort();
    return std.mem.print(buffer, "{s}:{d}", .{ host, port });
}

pub fn parse(allocator: Allocator, peer_uri: []const u8) !*Self {
    return create(allocator, peer_uri);
}

pub fn createFromAddress(allocator: Allocator, address: IpAddress) !*Self {
    const ip = address.ip4.bytes;
    const uri_string = try allocator.print(
        "ws://{d}.{d}.{d}.{d}:{d}",
        .{ ip[0], ip[1], ip[2], ip[3], address.getPort() },
    );
    errdefer allocator.free(uri_string);

    const parsed_uri = try Uri.parse(uri_string);
    const buffer = try allocator.alloc([]const u8, queue_capacity);
    errdefer allocator.free(buffer);

    const self = try allocator.create(Self);
    self.* = .{
        .uri = parsed_uri,
        .uri_buf = uri_string,
        .buffer = buffer,
        .message_queue = .init(buffer),
        .ref_count = .init(1),
    };
    return self;
}

test "peer owns uri copy and frees queued messages on release" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var uri_buf: [32]u8 = undefined;
    const uri_slice = try std.fmt.bufPrint(&uri_buf, "ws://127.0.0.1:8085", .{});

    const peer = try create(allocator, uri_slice);
    defer peer.release(io, allocator);

    // Overwrite original buffer to verify Peer owns its URI memory
    @memset(&uri_buf, 'X');
    try std.testing.expectEqualStrings("127.0.0.1", try peer.getHost());
    try std.testing.expectEqual(@as(u16, 8085), peer.getPort());

    // Queue multiple messages without dropping any
    try peer.sendMessage(io, allocator, "msg-1");
    try peer.sendMessage(io, allocator, "msg-2");

    const first = try peer.message_queue.getOne(io);
    defer allocator.free(first);
    try std.testing.expectEqualStrings("msg-1", first);
    // Leave msg-2 unread to verify release/deinit frees queued messages without leaking
}
