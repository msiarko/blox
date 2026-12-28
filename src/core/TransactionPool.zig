const std = @import("std");
const Allocator = std.mem.Allocator;
const Stringify = std.json.Stringify;
const ecdsa = std.crypto.sign.ecdsa.EcdsaSecp256k1Sha256;
const Transaction = @import("Transaction.zig");
const g = @import("uuid.zig");

const Self = @This();

transactions: std.AutoHashMap(g.Guid, Transaction),
address_index: std.AutoHashMap([33]u8, g.Guid),

pub const init: Self = .{
    .transactions = .empty,
    .address_index = .empty,
};

pub fn addOrUpdate(self: *Self, allocator: Allocator, transaction: Transaction) !void {
    const addr = transaction.input.address.toCompressedSec1();
    try self.transactions.ensureUnusedCapacity(allocator, 1);
    try self.address_index.ensureUnusedCapacity(allocator, 1);

    if (self.address_index.get(addr)) |existing_id| {
        if (!std.mem.eql(u8, &existing_id, &transaction.id)) {
            if (self.transactions.fetchRemove(existing_id)) |old_kv| {
                var old_tx = old_kv.value;
                old_tx.deinit(allocator);
            }
        }
    }

    if (self.transactions.getEntry(transaction.id)) |e| {
        e.value_ptr.*.deinit(allocator);
        e.value_ptr.* = transaction;
    } else {
        self.transactions.putAssumeCapacity(transaction.id, transaction);
    }

    self.address_index.putAssumeCapacity(addr, transaction.id);
}

pub fn removeById(self: *Self, allocator: Allocator, id: g.Guid) void {
    if (self.transactions.fetchRemove(id)) |kv| {
        var tx = kv.value;
        const addr = tx.input.address.toCompressedSec1();
        if (self.address_index.get(addr)) |indexed_id| {
            if (std.mem.eql(u8, &indexed_id, &id)) {
                _ = self.address_index.remove(addr);
            }
        }
        tx.deinit(allocator);
    }
}

pub fn removeConfirmedFromBlockData(self: *Self, allocator: Allocator, block_data: []const u8) !void {
    if (block_data.len == 0) return;
    var parsed = std.json.parseFromSlice(
        []const Transaction.Json,
        allocator,
        block_data,
        .{ .allocate = .alloc_always },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    defer parsed.deinit();

    for (parsed.value) |tx_json| {
        if (tx_json.id.len != g.length) continue;
        var id: g.Guid = undefined;
        @memcpy(&id, tx_json.id);
        self.removeById(allocator, id);
    }
}

pub fn clear(self: *Self, allocator: Allocator) void {
    var it = self.transactions.valueIterator();
    while (it.next()) |transaction| {
        transaction.deinit(allocator);
    }
    self.transactions.clearRetainingCapacity();
    self.address_index.clearRetainingCapacity();
}

pub fn getTransaction(self: *const Self, address: ecdsa.PublicKey) ?Transaction {
    const addr = address.toCompressedSec1();
    if (self.address_index.get(addr)) |id| {
        return self.transactions.get(id);
    }
    return null;
}

pub fn deinit(self: *Self, allocator: Allocator) void {
    var it = self.transactions.valueIterator();
    while (it.next()) |transaction| {
        transaction.deinit(allocator);
    }
    self.transactions.deinit(allocator);
    self.address_index.deinit(allocator);
    self.* = undefined;
}

pub fn jsonStringify(self: *const Self, stringify: *Stringify) !void {
    try stringify.beginArray();
    var it = self.transactions.valueIterator();
    while (it.next()) |transaction| {
        try stringify.write(transaction);
    }
    try stringify.endArray();
}

test "addOrUpdate should add a transaction to the pool" {
    const Wallet = @import("Wallet.zig");
    const Random = std.Random;
    const wallet: Wallet = .init(std.testing.io, 1000);
    var default_rand = Random.DefaultPrng.init(std.testing.random_seed);
    const rand = default_rand.random();
    const public_key = ecdsa.KeyPair.generate(std.testing.io).public_key;

    const transaction = try Transaction.init(
        std.testing.io,
        std.testing.allocator,
        rand,
        &wallet,
        public_key,
        200,
    );

    var pool: Self = .init;
    defer pool.deinit(std.testing.allocator);

    try pool.addOrUpdate(std.testing.allocator, transaction);
    const retrieved = pool.transactions.get(transaction.id).?;
    try std.testing.expectEqual(transaction.id, retrieved.id);
}

test "addOrUpdate should replace an existing transaction with the same ID" {
    const Wallet = @import("Wallet.zig");
    const Random = std.Random;
    const wallet: Wallet = .init(std.testing.io, 1000);
    var default_rand = Random.DefaultPrng.init(std.testing.random_seed);
    const rand = default_rand.random();
    const public_key = ecdsa.KeyPair.generate(std.testing.io).public_key;

    const transaction1 = try Transaction.init(
        std.testing.io,
        std.testing.allocator,
        rand,
        &wallet,
        public_key,
        200,
    );

    var transaction2 = try Transaction.init(
        std.testing.io,
        std.testing.allocator,
        rand,
        &wallet,
        public_key,
        300,
    );

    try std.testing.expect(transaction2.outputs.items[0].amount != transaction1.outputs.items[0].amount);

    // Force transaction2 to have the same ID as transaction1
    transaction2.id = transaction1.id;

    var pool: Self = .init;
    defer pool.deinit(std.testing.allocator);

    try pool.addOrUpdate(std.testing.allocator, transaction1);
    try pool.addOrUpdate(std.testing.allocator, transaction2);

    const retrieved = pool.transactions.get(transaction1.id).?;
    try std.testing.expectEqual(transaction2.outputs.items[0].amount, retrieved.outputs.items[0].amount);
}
