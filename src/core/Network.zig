const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.network);
const Stringify = std.json.Stringify;

const Peer = @import("../Peer.zig");
const Blockchain = @import("Blockchain.zig");
const Block = @import("Block.zig");
const Transaction = @import("Transaction.zig");

pub const MessageType = enum {
    blockchain,
    transaction,
    new_block,
    request_chain,
};

pub const Network = struct {
    const Self = @This();

    self_peer: *Peer,
    peers: std.StringHashMap(*Peer),
    allocator: Allocator,

    pub fn init(io: Io, allocator: Allocator, self_peer: *Peer, known_peers: []const *Peer) !Self {
        self_peer.retain();
        errdefer self_peer.release(io, allocator);

        var network: Self = .{
            .self_peer = self_peer,
            .peers = .empty,
            .allocator = allocator,
        };
        errdefer {
            var it = network.peers.iterator();
            while (it.next()) |entry| {
                entry.value_ptr.*.release(io, allocator);
                allocator.free(entry.key_ptr.*);
            }
            network.peers.deinit(allocator);
        }

        for (known_peers) |peer| {
            try network.addPeer(io, peer);
        }

        return network;
    }

    pub fn deinit(self: *Self, io: Io) void {
        var it = self.peers.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.*.release(io, self.allocator);
            self.allocator.free(entry.key_ptr.*);
        }
        self.peers.deinit(self.allocator);
        self.self_peer.release(io, self.allocator);
    }

    pub fn createPeer(self: *Self, io: Io, address: []const u8) !void {
        const peer = try Peer.parse(self.allocator, address);
        defer peer.release(io, self.allocator);

        try self.addPeer(io, peer);

        var peer_key_buffer: [64]u8 = undefined;
        const peer_key = try peer.print(&peer_key_buffer);

        log.info("Peer {s} added", .{peer_key});
    }

    pub fn addPeer(self: *Self, io: Io, peer: *Peer) !void {
        var key_buf: [64]u8 = undefined;
        const key = try peer.print(&key_buf);

        const key_dup = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(key_dup);

        peer.retain();
        errdefer peer.release(io, self.allocator);

        if (try self.peers.fetchPut(self.allocator, key_dup, peer)) |old| {
            old.value.release(io, self.allocator);
            self.allocator.free(key_dup);
        }
    }

    pub fn removePeer(self: *Self, io: Io, key: []const u8) void {
        if (self.peers.fetchRemove(key)) |kv| {
            self.allocator.free(kv.key);
            kv.value.release(io, self.allocator);
        }
    }

    pub fn removePeerIfMatch(self: *Self, io: Io, key: []const u8, peer: *Peer) void {
        if (self.peers.get(key)) |current| {
            if (current == peer) {
                self.removePeer(io, key);
            }
        }
    }

    fn broadcastRaw(self: *Self, io: Io, msg: []const u8, exclude: ?*Peer) void {
        var it = self.peers.valueIterator();
        while (it.next()) |peer_ptr| {
            const peer = peer_ptr.*;
            if (exclude) |ex| {
                if (peer == ex) continue;
            }
            peer.sendMessage(io, self.allocator, msg) catch |err| {
                var buf: [64]u8 = undefined;
                const peer_str = peer.print(&buf) catch "unknown";
                log.warn("Failed to enqueue message for peer {s}: {s}", .{ peer_str, @errorName(err) });
            };
        }
    }

    pub fn sendToPeer(self: *Self, io: Io, peer: *Peer, chain: *const Blockchain) !void {
        var allocating = Io.Writer.Allocating.init(self.allocator);
        defer allocating.deinit();

        try allocating.writer.print("{{\"type\": {d}, \"data\": ", .{@intFromEnum(MessageType.blockchain)});
        var stringify: Stringify = .{ .writer = &allocating.writer, .options = .{} };
        try stringify.write(chain);
        try allocating.writer.print("}}", .{});

        const msg = allocating.written();
        try peer.sendMessage(io, self.allocator, msg);
    }

    pub fn broadcastChain(self: *Self, io: Io, chain: *const Blockchain, exclude: ?*Peer) !void {
        if (self.peers.count() == 0) return;

        var allocating = Io.Writer.Allocating.init(self.allocator);
        defer allocating.deinit();

        try allocating.writer.print("{{\"type\": {d}, \"data\": ", .{@intFromEnum(MessageType.blockchain)});
        var stringify: Stringify = .{ .writer = &allocating.writer, .options = .{} };
        try stringify.write(chain);
        try allocating.writer.print("}}", .{});

        self.broadcastRaw(io, allocating.written(), exclude);
    }

    pub fn broadcastNewBlock(self: *Self, io: Io, block: *const Block, exclude: ?*Peer) !void {
        if (self.peers.count() == 0) return;

        var allocating = Io.Writer.Allocating.init(self.allocator);
        defer allocating.deinit();

        try allocating.writer.print("{{\"type\": {d}, \"data\": ", .{@intFromEnum(MessageType.new_block)});
        var stringify: Stringify = .{ .writer = &allocating.writer, .options = .{} };
        try stringify.write(block);
        try allocating.writer.print("}}", .{});

        self.broadcastRaw(io, allocating.written(), exclude);
    }

    pub fn broadcastTransaction(self: *Self, io: Io, tx: *const Transaction, exclude: ?*Peer) !void {
        if (self.peers.count() == 0) return;

        var allocating = Io.Writer.Allocating.init(self.allocator);
        defer allocating.deinit();

        try allocating.writer.print("{{\"type\": {d}, \"data\": ", .{@intFromEnum(MessageType.transaction)});
        var stringify: Stringify = .{ .writer = &allocating.writer, .options = .{} };
        try stringify.write(tx);
        try allocating.writer.print("}}", .{});

        self.broadcastRaw(io, allocating.written(), exclude);
    }

    pub fn broadcastRequestChain(self: *Self, io: Io, target_peer: ?*Peer) !void {
        if (self.peers.count() == 0 and target_peer == null) return;

        const msg = try self.allocator.print("{{\"type\": {d}}}", .{@intFromEnum(MessageType.request_chain)});
        defer self.allocator.free(msg);

        if (target_peer) |peer| {
            try peer.sendMessage(io, self.allocator, msg);
        } else {
            self.broadcastRaw(io, msg, null);
        }
    }
};
