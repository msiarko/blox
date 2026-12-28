const std = @import("std");
const fmt = std.fmt;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const h = @import("hash.zig");
const builtin = @import("builtin");

const options = @import("options");

pub const Hash = h.Hash;
const Timestamp = i64;
const Nonce = u64;
const Difficulty = u16;

const Self = @This();

prev_hash: h.Hash,
hash: h.Hash,
timestamp: Timestamp,
nonce: Nonce,
data: []const u8,
difficulty: Difficulty,

pub fn genesis(allocator: Allocator) !Self {
    const hash = hashBlockData(
        options.genesis_timestamp,
        options.genesis_prev_hash,
        options.genesis_nonce,
        options.genesis_difficulty,
        options.genesis_data,
    );

    return .{
        .timestamp = options.genesis_timestamp,
        .prev_hash = options.genesis_prev_hash,
        .hash = hash,
        .nonce = options.genesis_nonce,
        .difficulty = options.genesis_difficulty,
        .data = try allocator.dupe(u8, options.genesis_data),
    };
}

pub fn deinit(self: *@This(), allocator: Allocator) void {
    allocator.free(self.data);
    self.* = undefined;
}

pub fn init(
    io: Io,
    allocator: Allocator,
    prev_block: *const Self,
    data: []const u8,
) !Self {
    if (data.len == 0) return error.EmptyData;
    const result = generateHash(io, prev_block, data);
    return .{
        .timestamp = result.timestamp,
        .prev_hash = prev_block.hash,
        .hash = result.hash,
        .nonce = result.nonce,
        .difficulty = result.difficulty,
        .data = try allocator.dupe(u8, data),
    };
}

pub fn isHashValid(self: *const Self) bool {
    const generated_hash = hashBlockData(
        self.timestamp,
        self.prev_hash,
        self.nonce,
        self.difficulty,
        self.data,
    );
    return std.mem.eql(u8, &generated_hash, &self.hash) and
        checkDifficulty(self.hash, self.difficulty);
}

pub fn eql(self: *const Self, other: *const Self) bool {
    return self.timestamp == other.timestamp and
        std.mem.eql(u8, &self.prev_hash, &other.prev_hash) and
        std.mem.eql(u8, &self.hash, &other.hash) and
        self.nonce == other.nonce and
        self.difficulty == other.difficulty and
        std.mem.eql(u8, self.data, other.data);
}

const GenerateHashResult = struct {
    hash: h.Hash,
    nonce: Nonce,
    timestamp: Timestamp,
    difficulty: Difficulty,
};

pub fn checkDifficulty(hash: h.Hash, difficulty: Difficulty) bool {
    const zero_bytes = difficulty / 8;
    const zero_bits = difficulty % 8;
    if (zero_bytes > hash.len) return false;
    if (zero_bytes > 0) {
        if (!std.mem.allEqual(u8, hash[0..zero_bytes], 0)) return false;
    }
    if (zero_bits > 0 and zero_bytes < hash.len) {
        const mask: u8 = @as(u8, 0xFF) << @intCast(8 - zero_bits);
        if ((hash[zero_bytes] & mask) != 0) return false;
    }
    return true;
}

fn generateHash(
    io: Io,
    prev_block: *const Self,
    data: []const u8,
) GenerateHashResult {
    var nonce: Nonce = 0;
    var difficulty = prev_block.difficulty;
    while (true) : (nonce +%= 1) {
        const timestamp = Io.Timestamp.now(io, .real).toMilliseconds();
        difficulty = adjustDifficulty(prev_block, timestamp);
        const generated_hash = hashBlockData(
            timestamp,
            prev_block.hash,
            nonce,
            difficulty,
            data,
        );

        if (checkDifficulty(generated_hash, difficulty)) {
            return .{
                .hash = generated_hash,
                .nonce = nonce,
                .timestamp = timestamp,
                .difficulty = difficulty,
            };
        }
    }
}

pub fn adjustDifficulty(prev_block: *const Self, timestamp: i64) Difficulty {
    if (prev_block.timestamp +| options.mine_rate_ms > timestamp)
        return @min(h.digest_length * 8, prev_block.difficulty +| 1);

    return @max(1, prev_block.difficulty -| 1);
}

fn hashBlockData(
    timestamp: Timestamp,
    prev_hash: h.Hash,
    nonce: Nonce,
    difficulty: Difficulty,
    data: []const u8,
) h.Hash {
    return h.hash(&.{
        &std.mem.toBytes(timestamp),
        &prev_hash,
        data,
        &std.mem.toBytes(nonce),
        &std.mem.toBytes(difficulty),
    });
}

pub fn jsonStringify(self: *const Self, stringify: *std.json.Stringify) !void {
    try stringify.beginObject();

    try stringify.objectField("timestamp");
    try stringify.write(self.timestamp);

    try stringify.objectField("prev_hash");
    try stringify.write(std.fmt.bytesToHex(self.prev_hash, .lower)[0..]);

    try stringify.objectField("hash");
    try stringify.write(std.fmt.bytesToHex(self.hash, .lower)[0..]);

    try stringify.objectField("nonce");
    try stringify.write(self.nonce);

    try stringify.objectField("difficulty");
    try stringify.write(self.difficulty);

    try stringify.objectField("data");
    try stringify.write(self.data);

    try stringify.endObject();
}

test "first mined block prev hash matches genesis hash" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const data = "Some data";
    var genesis_block = try genesis(allocator);
    defer genesis_block.deinit(allocator);

    var block: Self = try .init(io, allocator, &genesis_block, data);
    defer block.deinit(allocator);

    try std.testing.expectEqual(genesis_block.hash, block.prev_hash);
}

test "init block data matches input" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const data = "some data";
    var genesis_block = try genesis(allocator);
    defer genesis_block.deinit(allocator);

    var block: Self = try .init(io, allocator, &genesis_block, data);
    defer block.deinit(allocator);

    try std.testing.expectEqualSlices(u8, data, block.data);
}

test "init block with empty data fails" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    const data = "";
    var genesis_block = try genesis(allocator);
    defer genesis_block.deinit(allocator);

    const block = Self.init(io, allocator, &genesis_block, data);
    try std.testing.expectError(error.EmptyData, block);
}

test "adjustDifficulty never drops below 1" {
    const allocator = std.testing.allocator;
    var prev = try genesis(allocator);
    defer prev.deinit(allocator);
    prev.difficulty = 1;

    try std.testing.expectEqual(@as(Difficulty, 1), adjustDifficulty(&prev, prev.timestamp + 100_000));
}

test "isHashValid rejects hash that does not satisfy difficulty" {
    const allocator = std.testing.allocator;
    var block = try genesis(allocator);
    defer block.deinit(allocator);
    block.difficulty = 128;
    block.hash = hashBlockData(
        block.timestamp,
        block.prev_hash,
        block.nonce,
        block.difficulty,
        block.data,
    );

    try std.testing.expect(!block.isHashValid());
}
