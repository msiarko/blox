const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Peer = @import("Peer.zig");
const Block = @import("core/Block.zig");
const Blockchain = @import("core/Blockchain.zig");
const Transaction = @import("core/Transaction.zig");
const Ledger = @import("core/Ledger.zig").Ledger;
const Network = @import("core/Network.zig").Network;
const log = std.log.scoped(.state);

const Self = @This();

allocator: Allocator,
lock: Io.Mutex,
ledger: Ledger,
network: Network,

pub fn init(
    io: Io,
    allocator: Allocator,
    self_peer: *Peer,
    known_peers: []const *Peer,
) !Self {
    var ledger = try Ledger.init(io, allocator);
    errdefer ledger.deinit();

    var network = try Network.init(io, allocator, self_peer, known_peers);
    errdefer network.deinit(io);

    return .{
        .allocator = allocator,
        .lock = .init,
        .ledger = ledger,
        .network = network,
    };
}

pub fn deinit(self: *Self, io: Io) void {
    self.ledger.deinit();
    self.network.deinit(io);
}

pub fn printChain(
    self: *Self,
    io: Io,
    writer: *std.Io.Writer,
) !void {
    try self.lock.lock(io);
    defer self.lock.unlock(io);
    var stringify: std.json.Stringify = .{ .writer = writer, .options = .{} };
    try stringify.write(&self.ledger.chain);
}

pub fn printTransactions(
    self: *Self,
    io: Io,
    writer: *std.Io.Writer,
) !void {
    try self.lock.lock(io);
    defer self.lock.unlock(io);
    var stringify: std.json.Stringify = .{ .writer = writer, .options = .{} };
    try stringify.write(&self.ledger.transaction_pool);
}

pub fn createTransaction(
    self: *Self,
    io: Io,
    recipient: []const u8,
    amount: u64,
) !void {
    try self.lock.lock(io);
    defer self.lock.unlock(io);
    try self.ledger.createTransaction(io, recipient, amount);
    if (self.ledger.transaction_pool.getTransaction(self.ledger.wallet.public_key)) |tx| {
        try self.network.broadcastTransaction(io, &tx, null);
    }
}

pub fn addTransaction(
    self: *Self,
    io: Io,
    tx: Transaction,
    source_peer: ?*Peer,
) !void {
    try self.lock.lock(io);
    defer self.lock.unlock(io);

    if (self.ledger.transaction_pool.transactions.get(tx.id)) |existing| {
        const existing_sig = existing.input.signature.toBytes();
        const incoming_sig = tx.input.signature.toBytes();
        if (existing.input.timestamp == tx.input.timestamp and
            std.mem.eql(u8, &existing_sig, &incoming_sig))
        {
            var owned = tx;
            owned.deinit(self.allocator);
            return;
        }
    }

    const tx_id = tx.id;
    try self.ledger.addTransaction(tx);
    if (self.ledger.transaction_pool.transactions.get(tx_id)) |stored| {
        try self.network.broadcastTransaction(io, &stored, source_peer);
    }
}

pub fn createPeer(
    self: *Self,
    io: Io,
    address: []const u8,
) !void {
    try self.lock.lock(io);
    defer self.lock.unlock(io);
    try self.network.createPeer(io, address);
}

pub fn addPeer(
    self: *Self,
    io: Io,
    peer: *Peer,
) !void {
    try self.lock.lock(io);
    defer self.lock.unlock(io);
    try self.network.addPeer(io, peer);
}

pub fn removePeer(
    self: *Self,
    io: Io,
    key: []const u8,
) !void {
    try self.lock.lock(io);
    defer self.lock.unlock(io);
    self.network.removePeer(io, key);
}

pub fn removePeerIfMatch(
    self: *Self,
    io: Io,
    key: []const u8,
    peer: *Peer,
) !void {
    try self.lock.lock(io);
    defer self.lock.unlock(io);
    self.network.removePeerIfMatch(io, key, peer);
}

pub fn snapshotPeers(self: *Self, io: Io, allocator: Allocator) ![]*Peer {
    try self.lock.lock(io);
    defer self.lock.unlock(io);

    const count = self.network.peers.count();
    const list = try allocator.alloc(*Peer, count);
    var i: usize = 0;
    var it = self.network.peers.valueIterator();
    while (it.next()) |peer_ptr| {
        const peer = peer_ptr.*;
        peer.retain();
        list[i] = peer;
        i += 1;
    }
    return list;
}

pub fn sendToPeer(
    self: *Self,
    io: Io,
    peer: *Peer,
) !void {
    try self.lock.lock(io);
    defer self.lock.unlock(io);
    try self.network.sendToPeer(io, peer, &self.ledger.chain);
}

pub fn mineBlock(
    self: *Self,
    io: Io,
) !void {
    try self.mineBlockInternal(io, false);
}

pub fn mineAndBroadcastBlock(
    self: *Self,
    io: Io,
) !void {
    try self.mineBlockInternal(io, true);
}

fn mineBlockInternal(
    self: *Self,
    io: Io,
    broadcast: bool,
) !void {
    while (true) {
        const snapshot = blk: {
            try self.lock.lock(io);
            defer self.lock.unlock(io);
            const last = try self.ledger.chain.getLastBlock();
            const data = try self.ledger.serializeTransactionPool(self.allocator);
            break :blk .{
                .prev = Block{
                    .prev_hash = last.prev_hash,
                    .hash = last.hash,
                    .timestamp = last.timestamp,
                    .nonce = last.nonce,
                    .difficulty = last.difficulty,
                    .data = "",
                },
                .data = data,
            };
        };
        defer self.allocator.free(snapshot.data);

        // Perform Proof-of-Work outside state.lock so HTTP and P2P handlers stay responsive.
        var mined = try Block.init(io, self.allocator, &snapshot.prev, snapshot.data);

        try self.lock.lock(io);
        defer self.lock.unlock(io);

        self.ledger.commitMinedBlock(mined) catch |err| {
            mined.deinit(self.allocator);
            if (err == error.StaleBlock) continue;
            return err;
        };

        if (broadcast) {
            const last = try self.ledger.chain.getLastBlock();
            try self.network.broadcastNewBlock(io, &last, null);
        }
        return;
    }
}

pub fn replaceChain(
    self: *Self,
    io: Io,
    chain: *const Blockchain,
) !void {
    try self.lock.lock(io);
    defer self.lock.unlock(io);
    try self.ledger.replaceChain(chain);
}

pub fn broadcastChain(self: *Self, io: Io) !void {
    try self.lock.lock(io);
    defer self.lock.unlock(io);
    try self.network.broadcastChain(io, &self.ledger.chain, null);
}

pub fn appendBlock(
    self: *Self,
    io: Io,
    block: *const Block,
    source_peer: ?*Peer,
) !void {
    try self.lock.lock(io);
    defer self.lock.unlock(io);
    try self.ledger.appendBlock(block);
    try self.network.broadcastNewBlock(io, block, source_peer);
}

pub fn broadcastNewBlock(self: *Self, io: Io) !void {
    try self.lock.lock(io);
    defer self.lock.unlock(io);
    const last = try self.ledger.chain.getLastBlock();
    try self.network.broadcastNewBlock(io, &last, null);
}

pub fn requestChainFromPeer(self: *Self, io: Io, peer: ?*Peer) !void {
    try self.lock.lock(io);
    defer self.lock.unlock(io);
    try self.network.broadcastRequestChain(io, peer);
}

test "addPeer frees old entry on duplicate" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const self_address = try Io.net.IpAddress.parse("127.0.0.1", 8080);
    const self_peer = try Peer.createFromAddress(allocator, self_address);
    defer self_peer.release(io, allocator);

    var state = try Self.init(io, allocator, self_peer, &[_]*Peer{});
    defer state.deinit(io);

    const peer_address = try Io.net.IpAddress.parse("127.0.0.1", 9090);
    const peer = try Peer.createFromAddress(allocator, peer_address);
    defer peer.release(io, allocator);

    try state.addPeer(io, peer);

    // Add again to test freeing old entry
    const peer2 = try Peer.createFromAddress(allocator, peer_address);
    defer peer2.release(io, allocator);
    try state.addPeer(io, peer2);
}

test "deinit doesn't crash" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const self_address = try Io.net.IpAddress.parse("127.0.0.1", 8080);
    const self_peer = try Peer.createFromAddress(allocator, self_address);
    defer self_peer.release(io, allocator);

    var state = try Self.init(io, allocator, self_peer, &[_]*Peer{});

    const peer_address = try Io.net.IpAddress.parse("127.0.0.1", 9090);
    const peer = try Peer.createFromAddress(allocator, peer_address);
    defer peer.release(io, allocator);

    try state.addPeer(io, peer);

    state.deinit(io);
}
