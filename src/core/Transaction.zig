const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Stringify = std.json.Stringify;
const ecdsa = std.crypto.sign.ecdsa.EcdsaSecp256k1Sha256;
const PublicKey = ecdsa.PublicKey;
const Signature = ecdsa.Signature;
const uuid = @import("uuid.zig");
const Wallet = @import("Wallet.zig");
const Random = std.Random;
const h = @import("hash.zig");

pub const Input = struct {
    timestamp: i64,
    amount: u64,
    address: PublicKey,
    signature: Signature,
};

pub const Output = struct {
    amount: u64,
    address: PublicKey,
};

pub const Json = struct {
    pub const InputJson = struct {
        timestamp: i64,
        amount: u64,
        address: []const u8,
        signature: []const u8,
    };

    pub const OutputJson = struct {
        amount: u64,
        address: []const u8,
    };

    id: []const u8,
    input: InputJson,
    outputs: []const OutputJson,

    pub fn toTransaction(self: *const Json, allocator: Allocator) !Self {
        if (self.id.len != uuid.length) return error.InvalidTransactionId;
        var id: uuid.Guid = undefined;
        @memcpy(&id, self.id);

        if (self.input.address.len != PublicKey.compressed_sec1_encoded_length * 2)
            return error.InvalidAddressLength;
        var input_addr_bytes: [PublicKey.compressed_sec1_encoded_length]u8 = undefined;
        _ = try std.fmt.hexToBytes(&input_addr_bytes, self.input.address);

        if (self.input.signature.len != Signature.encoded_length * 2)
            return error.InvalidSignatureLength;
        var sig_bytes: [Signature.encoded_length]u8 = undefined;
        _ = try std.fmt.hexToBytes(&sig_bytes, self.input.signature);

        const input = Input{
            .timestamp = self.input.timestamp,
            .amount = self.input.amount,
            .address = try PublicKey.fromSec1(&input_addr_bytes),
            .signature = Signature.fromBytes(sig_bytes),
        };

        var outputs = try std.ArrayList(Output).initCapacity(allocator, self.outputs.len);
        errdefer outputs.deinit(allocator);
        for (self.outputs) |o| {
            if (o.address.len != PublicKey.compressed_sec1_encoded_length * 2)
                return error.InvalidAddressLength;
            var out_addr_bytes: [PublicKey.compressed_sec1_encoded_length]u8 = undefined;
            _ = try std.fmt.hexToBytes(&out_addr_bytes, o.address);
            outputs.appendAssumeCapacity(.{
                .amount = o.amount,
                .address = try PublicKey.fromSec1(&out_addr_bytes),
            });
        }

        return .{
            .id = id,
            .input = input,
            .outputs = outputs,
        };
    }
};

const Self = @This();

id: uuid.Guid,
input: Input,
outputs: std.ArrayList(Output),

pub fn init(
    io: Io,
    allocator: Allocator,
    rand: Random,
    sender: *const Wallet,
    recipient: PublicKey,
    amount: u64,
) !Self {
    if (amount > sender.balance) return error.AmountExceedsBalance;
    var transaction: Self = .{
        .id = uuid.genV4(rand),
        .input = undefined,
        .outputs = try .initCapacity(allocator, 2),
    };
    errdefer transaction.outputs.deinit(allocator);

    transaction.outputs.appendAssumeCapacity(.{
        .amount = sender.balance - amount,
        .address = sender.public_key,
    });
    transaction.outputs.appendAssumeCapacity(.{
        .amount = amount,
        .address = recipient,
    });

    try Self.sign(io, allocator, &transaction, sender);
    return transaction;
}

pub fn verify(self: *const Self, allocator: Allocator) !bool {
    _ = allocator;
    const digest = self.signingHash();
    self.input.signature.verify(
        &digest,
        self.input.address,
    ) catch return false;

    return true;
}

pub fn update(
    self: *Self,
    io: Io,
    allocator: Allocator,
    sender: *const Wallet,
    recipient: PublicKey,
    amount: u64,
) !void {
    if (self.outputs.items.len == 0) return error.NoOutputs;
    const sender_output = blk: {
        const sender_addr = sender.public_key.toCompressedSec1();
        for (self.outputs.items) |*o| {
            const o_addr = o.address.toCompressedSec1();
            if (std.mem.eql(u8, &o_addr, &sender_addr)) break :blk o;
        }

        break :blk null;
    } orelse return error.SenderOutputNotFound;

    if (amount > sender_output.amount) return error.AmountExceedsBalance;

    sender_output.amount -= amount;
    errdefer sender_output.amount += amount;

    try self.outputs.append(
        allocator,
        .{ .amount = amount, .address = recipient },
    );
    errdefer _ = self.outputs.pop();

    try Self.sign(io, allocator, self, sender);
}

pub fn deinit(self: *Self, allocator: Allocator) void {
    self.outputs.deinit(allocator);
    self.* = undefined;
}

fn signingHash(self: *const Self) h.Hash {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(&self.id);
    hasher.update(&std.mem.toBytes(self.input.timestamp));
    hasher.update(&std.mem.toBytes(self.input.amount));
    const sender_addr = self.input.address.toCompressedSec1();
    hasher.update(&sender_addr);
    for (self.outputs.items) |*o| {
        hasher.update(&std.mem.toBytes(o.amount));
        const out_addr = o.address.toCompressedSec1();
        hasher.update(&out_addr);
    }
    return hasher.finalResult();
}

fn sign(io: std.Io, allocator: Allocator, transaction: *Self, sender: *const Wallet) !void {
    _ = allocator;
    transaction.input = .{
        .timestamp = Io.Timestamp.now(io, .real).toMilliseconds(),
        .amount = sender.balance,
        .address = sender.public_key,
        .signature = undefined,
    };
    transaction.input.signature = try sender.sign(transaction.signingHash());
}

pub fn jsonStringify(self: *const Self, stringify: *Stringify) !void {
    try stringify.beginObject();

    try stringify.objectField("id");
    try stringify.write(self.id);

    try stringify.objectField("input");
    try stringify.beginObject();
    try stringify.objectField("timestamp");
    try stringify.write(self.input.timestamp);
    try stringify.objectField("amount");
    try stringify.write(self.input.amount);
    try stringify.objectField("address");
    try stringify.write(std.fmt.bytesToHex(self.input.address.toCompressedSec1(), .lower)[0..]);
    try stringify.objectField("signature");
    try stringify.write(std.fmt.bytesToHex(self.input.signature.toBytes(), .lower)[0..]);
    try stringify.endObject();

    try stringify.objectField("outputs");
    try stringify.beginArray();
    for (self.outputs.items) |*o| {
        try stringify.beginObject();
        try stringify.objectField("amount");
        try stringify.write(o.amount);
        try stringify.objectField("address");
        try stringify.write(std.fmt.bytesToHex(o.address.toCompressedSec1(), .lower)[0..]);
        try stringify.endObject();
    }
    try stringify.endArray();

    try stringify.endObject();
}

test "init returns transaction when amount is less than wallet's balance" {
    const wallet: Wallet = .init(std.testing.io, 1000);
    var default_rand = Random.DefaultPrng.init(std.testing.random_seed);
    const rand = default_rand.random();
    const public_key = ecdsa.KeyPair.generate(std.testing.io).public_key;

    var transaction = try Self.init(
        std.testing.io,
        std.testing.allocator,
        rand,
        &wallet,
        public_key,
        200,
    );
    defer transaction.deinit(std.testing.allocator);

    try std.testing.expectEqual(800, transaction.outputs.items[0].amount);
    const wallet_addr = wallet.public_key.toUncompressedSec1();
    const out_addr0 = transaction.outputs.items[0].address.toUncompressedSec1();
    try std.testing.expectEqualSlices(u8, &wallet_addr, &out_addr0);

    try std.testing.expectEqual(200, transaction.outputs.items[1].amount);
    const pub_addr = public_key.toUncompressedSec1();
    const out_addr1 = transaction.outputs.items[1].address.toUncompressedSec1();
    try std.testing.expectEqualSlices(u8, &pub_addr, &out_addr1);
}

test "init returns AmountExceedsBalace error when amount is greater than wallet's balance" {
    const wallet: Wallet = .init(std.testing.io, 100);
    var default_rand = Random.DefaultPrng.init(std.testing.random_seed);
    const rand = default_rand.random();
    const public_key = ecdsa.KeyPair.generate(std.testing.io).public_key;

    const result = Self.init(
        std.testing.io,
        std.testing.allocator,
        rand,
        &wallet,
        public_key,
        200,
    );

    try std.testing.expectError(error.AmountExceedsBalance, result);
}

test "init sets input amount to wallet's balance" {
    const wallet: Wallet = .init(std.testing.io, 1000);
    var default_rand = Random.DefaultPrng.init(std.testing.random_seed);
    const rand = default_rand.random();
    const public_key = ecdsa.KeyPair.generate(std.testing.io).public_key;

    var transaction = try Self.init(
        std.testing.io,
        std.testing.allocator,
        rand,
        &wallet,
        public_key,
        200,
    );
    defer transaction.deinit(std.testing.allocator);

    try std.testing.expectEqual(1000, transaction.input.amount);
}

test "verify returns true for valid transaction" {
    const wallet: Wallet = .init(std.testing.io, 1000);
    var default_rand = Random.DefaultPrng.init(std.testing.random_seed);
    const rand = default_rand.random();
    const public_key = ecdsa.KeyPair.generate(std.testing.io).public_key;

    var transaction = try Self.init(
        std.testing.io,
        std.testing.allocator,
        rand,
        &wallet,
        public_key,
        200,
    );
    defer transaction.deinit(std.testing.allocator);

    try std.testing.expect(try transaction.verify(std.testing.allocator));
}

test "verify returns false for tampered transaction" {
    const wallet: Wallet = .init(std.testing.io, 1000);
    var default_rand = Random.DefaultPrng.init(std.testing.random_seed);
    const rand = default_rand.random();
    const public_key = ecdsa.KeyPair.generate(std.testing.io).public_key;

    var transaction = try Self.init(
        std.testing.io,
        std.testing.allocator,
        rand,
        &wallet,
        public_key,
        200,
    );
    defer transaction.deinit(std.testing.allocator);

    transaction.outputs.items[0].amount = 900;

    try std.testing.expect(!try transaction.verify(std.testing.allocator));
}

test "update modifies outputs and re-signs transaction" {
    const wallet: Wallet = .init(std.testing.io, 1000);
    var default_rand = Random.DefaultPrng.init(std.testing.random_seed);
    const rand = default_rand.random();
    const recipient1 = ecdsa.KeyPair.generate(std.testing.io).public_key;
    const recipient2 = ecdsa.KeyPair.generate(std.testing.io).public_key;

    var transaction = try Self.init(
        std.testing.io,
        std.testing.allocator,
        rand,
        &wallet,
        recipient1,
        200,
    );
    defer transaction.deinit(std.testing.allocator);

    try transaction.update(
        std.testing.io,
        std.testing.allocator,
        &wallet,
        recipient2,
        300,
    );

    try std.testing.expectEqual(500, transaction.outputs.items[0].amount);
    const wallet_addr = wallet.public_key.toUncompressedSec1();
    const out_addr0 = transaction.outputs.items[0].address.toUncompressedSec1();
    try std.testing.expectEqualSlices(u8, &wallet_addr, &out_addr0);

    try std.testing.expectEqual(200, transaction.outputs.items[1].amount);
    const rec1_addr = recipient1.toUncompressedSec1();
    const out_addr1 = transaction.outputs.items[1].address.toUncompressedSec1();
    try std.testing.expectEqualSlices(u8, &rec1_addr, &out_addr1);

    try std.testing.expectEqual(300, transaction.outputs.items[2].amount);
    const rec2_addr = recipient2.toUncompressedSec1();
    const out_addr2 = transaction.outputs.items[2].address.toUncompressedSec1();
    try std.testing.expectEqualSlices(u8, &rec2_addr, &out_addr2);

    try std.testing.expect(try transaction.verify(std.testing.allocator));
}

test "json round-trip preserves and verifies transaction" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const wallet: Wallet = .init(io, 1000);
    var default_rand = Random.DefaultPrng.init(std.testing.random_seed);
    const recipient = ecdsa.KeyPair.generate(io).public_key;

    var transaction = try Self.init(io, allocator, default_rand.random(), &wallet, recipient, 250);
    defer transaction.deinit(allocator);

    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var stringify: Stringify = .{ .writer = &out.writer, .options = .{} };
    try stringify.write(&transaction);

    var parsed = try std.json.parseFromSlice(Json, allocator, out.written(), .{});
    defer parsed.deinit();

    var decoded = try parsed.value.toTransaction(allocator);
    defer decoded.deinit(allocator);

    try std.testing.expectEqualSlices(u8, &transaction.id, &decoded.id);
    try std.testing.expectEqual(transaction.input.amount, decoded.input.amount);
    try std.testing.expectEqual(transaction.outputs.items.len, decoded.outputs.items.len);
    try std.testing.expect(try decoded.verify(allocator));
}

test "verify returns false when id or timestamp is tampered" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const wallet: Wallet = .init(io, 1000);
    var default_rand = Random.DefaultPrng.init(std.testing.random_seed);
    const recipient = ecdsa.KeyPair.generate(io).public_key;

    var tx1 = try Self.init(io, allocator, default_rand.random(), &wallet, recipient, 200);
    defer tx1.deinit(allocator);
    tx1.id[0] = if (tx1.id[0] == 'a') 'b' else 'a';
    try std.testing.expect(!try tx1.verify(allocator));

    var tx2 = try Self.init(io, allocator, default_rand.random(), &wallet, recipient, 200);
    defer tx2.deinit(allocator);
    tx2.input.timestamp += 1;
    try std.testing.expect(!try tx2.verify(allocator));
}
