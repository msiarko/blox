const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const DefaultPrng = std.Random.DefaultPrng;
const Ecdsa = std.crypto.sign.ecdsa.EcdsaSecp256k1Sha256;
const Stringify = std.json.Stringify;

const Blockchain = @import("Blockchain.zig");
const Transaction = @import("Transaction.zig");
const TransactionPool = @import("TransactionPool.zig");
const Wallet = @import("Wallet.zig");
const Block = @import("Block.zig");

pub const Ledger = struct {
    const Self = @This();

    chain: Blockchain,
    transaction_pool: TransactionPool,
    wallet: Wallet,
    allocator: Allocator,
    prng: std.Random.DefaultPrng,

    pub fn init(io: Io, allocator: Allocator) !Self {
        const wallet: Wallet = .init(io, null);

        var chain: Blockchain = try .init(allocator);
        errdefer chain.deinit(allocator);

        return .{
            .allocator = allocator,
            .chain = chain,
            .transaction_pool = .init,
            .wallet = wallet,
            .prng = DefaultPrng.init(@intCast(Io.Timestamp.now(io, .real).toMilliseconds())),
        };
    }

    pub fn deinit(self: *Self) void {
        self.chain.deinit(self.allocator);
        self.transaction_pool.deinit(self.allocator);
    }

    pub fn syncWalletBalance(self: *Self) !void {
        self.wallet.balance = try self.chain.calculateBalance(self.allocator, self.wallet.public_key);
    }

    pub fn createTransaction(self: *Self, io: Io, recipient_addr: []const u8, amount: u64) !void {
        if (recipient_addr.len != Ecdsa.PublicKey.compressed_sec1_encoded_length * 2)
            return error.InvalidRecipientAddress;

        var buf: [Ecdsa.PublicKey.compressed_sec1_encoded_length]u8 = undefined;
        const sec1 = try std.fmt.hexToBytes(&buf, recipient_addr);
        const pub_key = try Ecdsa.PublicKey.fromSec1(sec1);
        try self.wallet.createTransaction(
            io,
            self.allocator,
            self.prng.random(),
            pub_key,
            amount,
            &self.transaction_pool,
        );
    }

    pub fn addTransaction(self: *Self, tx: Transaction) !void {
        if (!try tx.verify(self.allocator)) return error.InvalidTransaction;

        const bal = try self.chain.calculateBalance(self.allocator, tx.input.address);
        if (tx.input.amount > bal) return error.AmountExceedsBalance;

        var out_sum: u64 = 0;
        for (tx.outputs.items) |o| {
            out_sum = std.math.add(u64, out_sum, o.amount) catch return error.InvalidTransaction;
        }
        if (out_sum != tx.input.amount) return error.InvalidTransaction;

        try self.transaction_pool.addOrUpdate(self.allocator, tx);
    }

    pub fn serializeTransactionPool(self: *const Self, allocator: Allocator) ![]u8 {
        var allocating = Io.Writer.Allocating.init(allocator);
        errdefer allocating.deinit();

        var stringify: Stringify = .{ .writer = &allocating.writer, .options = .{} };
        try stringify.write(&self.transaction_pool);
        return allocating.toOwnedSlice();
    }

    pub fn commitMinedBlock(self: *Self, block: Block) !void {
        const last = try self.chain.getLastBlock();
        if (!std.mem.eql(u8, &block.prev_hash, &last.hash)) return error.StaleBlock;
        if (!block.isHashValid() or block.difficulty != Block.adjustDifficulty(&last, block.timestamp))
            return error.InvalidChain;

        try self.chain.blocks.append(self.allocator, block);
        if (!try self.chain.isValid(self.allocator)) {
            _ = self.chain.blocks.pop();
            return error.InvalidChain;
        }

        try self.transaction_pool.removeConfirmedFromBlockData(self.allocator, block.data);
        try self.syncWalletBalance();
    }

    pub fn mineBlock(self: *Self, io: Io) !void {
        const prev_block = try self.chain.getLastBlock();
        const data = try self.serializeTransactionPool(self.allocator);
        defer self.allocator.free(data);

        var block = try Block.init(io, self.allocator, &prev_block, data);
        errdefer block.deinit(self.allocator);

        try self.commitMinedBlock(block);
    }

    pub fn appendBlock(self: *Self, block: *const Block) !void {
        const last = try self.chain.getLastBlock();
        if (!std.mem.eql(u8, &block.prev_hash, &last.hash)) return error.InvalidChain;
        if (!block.isHashValid()) return error.InvalidChain;
        if (block.difficulty != Block.adjustDifficulty(&last, block.timestamp)) return error.InvalidChain;

        const data = try self.allocator.dupe(u8, block.data);
        errdefer self.allocator.free(data);

        try self.chain.blocks.append(self.allocator, .{
            .timestamp = block.timestamp,
            .prev_hash = block.prev_hash,
            .hash = block.hash,
            .nonce = block.nonce,
            .difficulty = block.difficulty,
            .data = data,
        });

        if (!try self.chain.isValid(self.allocator)) {
            const popped = self.chain.blocks.pop().?;
            self.allocator.free(popped.data);
            return error.InvalidChain;
        }

        try self.transaction_pool.removeConfirmedFromBlockData(self.allocator, block.data);
        try self.syncWalletBalance();
    }

    pub fn replaceChain(self: *Self, chain: *const Blockchain) !void {
        try self.chain.replace(self.allocator, chain);
        for (1..self.chain.blocks.len) |i| {
            const b = self.chain.blocks.get(i);
            try self.transaction_pool.removeConfirmedFromBlockData(self.allocator, b.data);
        }
        try self.syncWalletBalance();
    }
};

test "ledger starts with only genesis block" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var ledger = try Ledger.init(io, allocator);
    defer ledger.deinit();

    try std.testing.expectEqual(@as(usize, 1), ledger.chain.blocks.len);
}

test "ledger updates wallet balance and prunes pool across consecutive blocks" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var ledger = try Ledger.init(io, allocator);
    defer ledger.deinit();

    const recipient = Ecdsa.KeyPair.generate(io).public_key;
    const recipient_hex = std.fmt.bytesToHex(recipient.toCompressedSec1(), .lower);

    try ledger.createTransaction(io, &recipient_hex, 150);
    try ledger.mineBlock(io);

    try std.testing.expectEqual(@as(u64, 350), ledger.wallet.balance);
    try std.testing.expectEqual(@as(usize, 0), ledger.transaction_pool.transactions.count());
    try std.testing.expect(try ledger.chain.isValid(allocator));

    // Second transaction must use updated balance (350) and remain valid on-chain
    try ledger.createTransaction(io, &recipient_hex, 100);
    try ledger.mineBlock(io);

    try std.testing.expectEqual(@as(u64, 250), ledger.wallet.balance);
    try std.testing.expect(try ledger.chain.isValid(allocator));
}

test "ledger appendBlock prunes confirmed transactions and updates balance" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var ledger_a = try Ledger.init(io, allocator);
    defer ledger_a.deinit();

    var ledger_b = try Ledger.init(io, allocator);
    defer ledger_b.deinit();

    const b_hex = std.fmt.bytesToHex(ledger_b.wallet.public_key.toCompressedSec1(), .lower);
    try ledger_a.createTransaction(io, &b_hex, 120);

    // Put a copy of A's transaction into B's pool before mining
    const a_tx = ledger_a.transaction_pool.getTransaction(ledger_a.wallet.public_key).?;
    const a_tx_copy: Transaction = .{
        .id = a_tx.id,
        .input = a_tx.input,
        .outputs = try a_tx.outputs.clone(allocator),
    };
    try ledger_b.addTransaction(a_tx_copy);
    try std.testing.expectEqual(@as(usize, 1), ledger_b.transaction_pool.transactions.count());

    try ledger_a.mineBlock(io);
    const mined = try ledger_a.chain.getLastBlock();
    try ledger_b.appendBlock(&mined);

    try std.testing.expectEqual(@as(u64, 620), ledger_b.wallet.balance);
    try std.testing.expectEqual(@as(usize, 0), ledger_b.transaction_pool.transactions.count());
}
