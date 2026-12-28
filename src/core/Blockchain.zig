const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const options = @import("options");
pub const Block = @import("Block.zig");
const Transaction = @import("Transaction.zig");
const uuid = @import("uuid.zig");
const PublicKey = std.crypto.sign.ecdsa.EcdsaSecp256k1Sha256.PublicKey;
const Hash = Block.Hash;

const Self = @This();

blocks: std.MultiArrayList(Block),

pub fn init(allocator: Allocator) !Self {
    var blocks: std.MultiArrayList(Block) = try .initCapacity(allocator, 8);
    const genesis = try Block.genesis(allocator);
    try blocks.append(allocator, genesis);
    return .{ .blocks = blocks };
}

pub fn deinit(self: *Self, allocator: Allocator) void {
    for (0..self.blocks.len) |i| {
        var b = self.blocks.get(i);
        b.deinit(allocator);
    }

    self.blocks.deinit(allocator);
    self.* = undefined;
}

pub fn add(
    self: *Self,
    io: Io,
    allocator: Allocator,
    data: []const u8,
) !void {
    const prev_block = try self.getLastBlock();
    const block = try Block.init(io, allocator, &prev_block, data);
    try self.blocks.append(allocator, block);
}

pub fn getLastBlock(self: *const Self) !Block {
    if (self.blocks.len == 0) return error.EmptyBlockchain;
    return self.blocks.get(self.blocks.len - 1);
}

pub fn isValid(self: *const Self, allocator: Allocator) !bool {
    if (self.blocks.len == 0) return false;

    var expected_genesis = try Block.genesis(allocator);
    defer expected_genesis.deinit(allocator);
    const first = self.blocks.get(0);
    if (!first.eql(&expected_genesis)) return false;

    var balances: std.AutoHashMap([33]u8, u64) = .empty;
    defer balances.deinit(allocator);

    var seen_tx_ids: std.AutoHashMap(uuid.Guid, void) = .empty;
    defer seen_tx_ids.deinit(allocator);

    for (1..self.blocks.len) |i| {
        const prev = self.blocks.get(i - 1);
        const curr = self.blocks.get(i);
        if (!std.mem.eql(u8, &curr.prev_hash, &prev.hash) or
            !curr.isHashValid() or
            curr.difficulty != Block.adjustDifficulty(&prev, curr.timestamp) or
            curr.data.len == 0)
            return false;

        var parsed = std.json.parseFromSlice(
            []const Transaction.Json,
            allocator,
            curr.data,
            .{ .allocate = .alloc_always },
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        defer parsed.deinit();

        for (parsed.value) |tx_json| {
            var tx = tx_json.toTransaction(allocator) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return false,
            };
            defer tx.deinit(allocator);

            const id_entry = try seen_tx_ids.getOrPut(allocator, tx.id);
            if (id_entry.found_existing) return false;

            if (!try tx.verify(allocator)) return false;

            const addr = tx.input.address.toCompressedSec1();
            const bal = balances.get(addr) orelse options.initial_balance;
            if (tx.input.amount > bal) return false;

            var out_sum: u64 = 0;
            for (tx.outputs.items) |o| {
                out_sum = std.math.add(u64, out_sum, o.amount) catch return false;
            }
            if (out_sum != tx.input.amount) return false;

            try balances.put(allocator, addr, bal - tx.input.amount);
            for (tx.outputs.items) |o| {
                const o_addr = o.address.toCompressedSec1();
                const ob = balances.get(o_addr) orelse options.initial_balance;
                const new_bal = std.math.add(u64, ob, o.amount) catch return false;
                try balances.put(allocator, o_addr, new_bal);
            }
        }
    }

    return true;
}

pub fn calculateBalance(self: *const Self, allocator: Allocator, public_key: PublicKey) !u64 {
    var balances: std.AutoHashMap([33]u8, u64) = .empty;
    defer balances.deinit(allocator);

    for (1..self.blocks.len) |i| {
        const curr = self.blocks.get(i);
        if (curr.data.len == 0) continue;

        var parsed = std.json.parseFromSlice(
            []const Transaction.Json,
            allocator,
            curr.data,
            .{ .allocate = .alloc_always },
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        defer parsed.deinit();

        for (parsed.value) |tx_json| {
            var tx = tx_json.toTransaction(allocator) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            defer tx.deinit(allocator);

            const addr = tx.input.address.toCompressedSec1();
            const bal = balances.get(addr) orelse options.initial_balance;
            try balances.put(allocator, addr, bal -| tx.input.amount);

            for (tx.outputs.items) |o| {
                const o_addr = o.address.toCompressedSec1();
                const ob = balances.get(o_addr) orelse options.initial_balance;
                try balances.put(allocator, o_addr, ob +| o.amount);
            }
        }
    }

    const target_addr = public_key.toCompressedSec1();
    return balances.get(target_addr) orelse options.initial_balance;
}

pub fn fromSlice(allocator: Allocator, slice: []const Block) !Self {
    if (slice.len == 0) return error.EmptySlice;
    var blocks: std.MultiArrayList(Block) = try .initCapacity(allocator, slice.len);
    errdefer {
        for (0..blocks.len) |i| {
            var b = blocks.get(i);
            b.deinit(allocator);
        }
        blocks.deinit(allocator);
    }
    for (slice) |item| {
        try blocks.append(allocator, .{
            .timestamp = item.timestamp,
            .prev_hash = item.prev_hash,
            .hash = item.hash,
            .nonce = item.nonce,
            .difficulty = item.difficulty,
            .data = try allocator.dupe(u8, item.data),
        });
    }

    return .{ .blocks = blocks };
}

pub fn replace(
    self: *Self,
    allocator: Allocator,
    chain: *const Self,
) !void {
    if (self.blocks.len >= chain.blocks.len) return error.ShortBlockchain;
    if (!try chain.isValid(allocator)) return error.InvalidChain;
    if (self.blocks.len > 0) {
        const self_genesis = self.blocks.get(0);
        const chain_genesis = chain.blocks.get(0);
        if (!self_genesis.eql(&chain_genesis)) return error.InvalidChain;
    }

    var common_len: usize = 0;
    while (common_len < self.blocks.len) : (common_len += 1) {
        const self_block = self.blocks.get(common_len);
        const chain_block = chain.blocks.get(common_len);
        if (!self_block.eql(&chain_block)) break;
    }

    try self.blocks.ensureTotalCapacity(allocator, chain.blocks.len);

    const new_count = chain.blocks.len - common_len;
    const cloned_data = try allocator.alloc([]u8, new_count);
    var cloned_count: usize = 0;
    errdefer {
        for (cloned_data[0..cloned_count]) |d| allocator.free(d);
        allocator.free(cloned_data);
    }

    for (common_len..chain.blocks.len, 0..) |src_idx, dst_idx| {
        const b = chain.blocks.get(src_idx);
        cloned_data[dst_idx] = try allocator.dupe(u8, b.data);
        cloned_count += 1;
    }
    defer allocator.free(cloned_data);

    for (common_len..self.blocks.len) |i| {
        var old_block = self.blocks.get(i);
        old_block.deinit(allocator);
    }
    self.blocks.len = common_len;

    for (common_len..chain.blocks.len, 0..) |src_idx, dst_idx| {
        const b = chain.blocks.get(src_idx);
        self.blocks.appendAssumeCapacity(.{
            .timestamp = b.timestamp,
            .prev_hash = b.prev_hash,
            .hash = b.hash,
            .nonce = b.nonce,
            .difficulty = b.difficulty,
            .data = cloned_data[dst_idx],
        });
    }
}

pub fn jsonStringify(self: *const Self, stringify: *std.json.Stringify) !void {
    try stringify.beginArray();
    for (0..self.blocks.len) |i| {
        const b = self.blocks.get(i);
        try stringify.write(b);
    }
    try stringify.endArray();
}

test "blockchain starts with genesis block" {
    const allocator = std.testing.allocator;
    var genesis_block = try Block.genesis(allocator);
    defer genesis_block.deinit(allocator);

    var blockchain: Self = try .init(allocator);
    defer blockchain.deinit(allocator);

    const first_block = &blockchain.blocks.get(0);

    try std.testing.expect(genesis_block.eql(first_block));
}

test "blockchain adds new block" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var blockchain: Self = try .init(allocator);
    defer blockchain.deinit(allocator);

    try blockchain.add(io, allocator, "[]");

    const last_block = try blockchain.getLastBlock();
    try std.testing.expectEqualSlices(u8, "[]", last_block.data);
}

test "blockchain is valid if no data corrupted" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var blockchain: Self = try .init(allocator);
    defer blockchain.deinit(allocator);

    try blockchain.add(io, allocator, "[]");
    try std.testing.expect(try blockchain.isValid(allocator));
}

test "blockchain is not valid if data corrupted" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var blockchain: Self = try .init(allocator);
    defer blockchain.deinit(allocator);

    try blockchain.add(io, allocator, "[]");
    const block = try blockchain.getLastBlock();
    try blockchain.add(io, allocator, "[]");

    @constCast(block.data)[0] = '{'; // Break the JSON or hash

    try std.testing.expect(!try blockchain.isValid(allocator));
}

test "blockchain replaces if chain is valid" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var initial: Self = try .init(allocator);
    defer initial.deinit(allocator);

    var blockchain: Self = try .init(allocator);
    defer blockchain.deinit(allocator);

    try blockchain.add(io, allocator, "[]");
    try blockchain.add(io, allocator, "[]");

    try initial.replace(allocator, &blockchain);
    try std.testing.expect(initial.blocks.len == blockchain.blocks.len);
}

test "blockchain not replaces if incoming chain is shorter" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var initial: Self = try .init(allocator);
    defer initial.deinit(allocator);

    try initial.add(io, allocator, "[]");
    var blockchain: Self = try .init(allocator);
    defer blockchain.deinit(allocator);

    try blockchain.replace(allocator, &initial);
    try initial.add(io, allocator, "[]");

    try std.testing.expectError(error.ShortBlockchain, initial.replace(allocator, &blockchain));
}

test "blockchain not replaces if incoming chain is same length" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var initial: Self = try .init(allocator);
    defer initial.deinit(allocator);

    try initial.add(io, allocator, "[]");
    var blockchain: Self = try .init(allocator);
    defer blockchain.deinit(allocator);

    try blockchain.replace(allocator, &initial);

    try std.testing.expectError(error.ShortBlockchain, initial.replace(allocator, &blockchain));
}

test "blockchain not replaces if incoming chain is invalid" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var initial: Self = try .init(allocator);
    defer initial.deinit(allocator);

    try initial.add(io, allocator, "[]");
    var blockchain: Self = try .init(allocator);
    defer blockchain.deinit(allocator);

    try blockchain.replace(allocator, &initial);
    try blockchain.add(io, allocator, "[]");

    const last_block = try blockchain.getLastBlock();
    @constCast(last_block.data)[0] = '{';

    try std.testing.expectError(error.InvalidChain, initial.replace(allocator, &blockchain));
}

test "fromSlice frees memory on OOM" {
    const allocator = std.testing.allocator;
    var genesis_block = try Block.genesis(allocator);
    defer genesis_block.deinit(allocator);

    const data1 = "[]";
    var block1 = try Block.init(std.testing.io, allocator, &genesis_block, data1);
    defer block1.deinit(allocator);

    const data2 = "[]";
    var block2 = try Block.init(std.testing.io, allocator, &block1, data2);
    defer block2.deinit(allocator);

    const blocks_slice = &[_]Block{ genesis_block, block1, block2 };

    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 3 });
    const failing_alloc = failing.allocator();

    _ = fromSlice(failing_alloc, blocks_slice) catch |err| {
        try std.testing.expectEqual(error.OutOfMemory, err);
        return;
    };
    return error.TestExpectedOomFailure;
}

test "replace frees memomy on OOM during append" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var initial = try init(allocator);
    defer initial.deinit(allocator);
    initial.blocks.shrinkAndFree(allocator, 1);

    var blockchain = try init(allocator);
    defer blockchain.deinit(allocator);

    try blockchain.add(io, allocator, "[]");

    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 1 });
    const failing_alloc = failing.allocator();

    _ = initial.replace(failing_alloc, &blockchain) catch |err| {
        try std.testing.expectEqual(error.OutOfMemory, err);
        return;
    };
    return error.TestExpectedOomFailure;
}

test "blockchain validates blocks containing real transactions and rejects replays" {
    const Wallet = @import("Wallet.zig");
    const TransactionPool = @import("TransactionPool.zig");
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const wallet = Wallet.init(io, 500);
    const recipient = std.crypto.sign.ecdsa.EcdsaSecp256k1Sha256.KeyPair.generate(io).public_key;
    var prng = std.Random.DefaultPrng.init(std.testing.random_seed);

    var pool: TransactionPool = .init;
    defer pool.deinit(allocator);
    try wallet.createTransaction(io, allocator, prng.random(), recipient, 100, &pool);

    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var stringify: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    try stringify.write(&pool);

    var chain: Self = try .init(allocator);
    defer chain.deinit(allocator);

    try chain.add(io, allocator, out.written());
    try std.testing.expect(try chain.isValid(allocator));
    try std.testing.expectEqual(@as(u64, 400), try chain.calculateBalance(allocator, wallet.public_key));
    try std.testing.expectEqual(@as(u64, 600), try chain.calculateBalance(allocator, recipient));

    // Replaying the exact same transaction in a second block must be rejected
    try chain.add(io, allocator, out.written());
    try std.testing.expect(!try chain.isValid(allocator));
}

test "blockchain rejects tampered genesis block" {
    const allocator = std.testing.allocator;
    var chain: Self = try .init(allocator);
    defer chain.deinit(allocator);

    const g = chain.blocks.get(0);
    @constCast(g.data)[0] = 'X';
    try std.testing.expect(!try chain.isValid(allocator));
}

test "blockchain replace resolves forks to longer valid chain" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var chain_a: Self = try .init(allocator);
    defer chain_a.deinit(allocator);
    try chain_a.add(io, allocator, "[]");

    var chain_b: Self = try .init(allocator);
    defer chain_b.deinit(allocator);
    try chain_b.add(io, allocator, "[]");
    try chain_b.add(io, allocator, "[]");

    try chain_a.replace(allocator, &chain_b);
    try std.testing.expectEqual(chain_b.blocks.len, chain_a.blocks.len);
    for (0..chain_b.blocks.len) |i| {
        const a_blk = chain_a.blocks.get(i);
        const b_blk = chain_b.blocks.get(i);
        try std.testing.expect(a_blk.eql(&b_blk));
    }
}
