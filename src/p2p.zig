const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const DefaultPrng = std.Random.DefaultPrng;
const ecdsa = std.crypto.sign.ecdsa.EcdsaSecp256k1Sha256;
const PublicKey = ecdsa.PublicKey;
const Signature = ecdsa.Signature;

const Blockchain = @import("core/Blockchain.zig");
const Block = Blockchain.Block;
const Transaction = @import("core/Transaction.zig");
const uuid = @import("core/uuid.zig");

const Peer = @import("Peer.zig");
const AppState = @import("routes.zig").AppState;
const MessageType = @import("core/Network.zig").MessageType;

const log = std.log.scoped(.p2p);

pub const max_ws_message_size: usize = 16 * 1024 * 1024;

pub const WsOpcode = enum(u4) {
    continuation = 0,
    text = 1,
    binary = 2,
    connection_close = 8,
    ping = 9,
    pong = 10,
    _,
};

pub const WsMessage = struct {
    opcode: WsOpcode,
    data: []const u8,
};

fn readExact(reader: *Io.Reader, buf: []u8) !void {
    var writer = Io.Writer.fixed(buf);
    try reader.streamExact(&writer, buf.len);
}

pub fn readWsMessage(
    reader: *Io.Reader,
    allocator: Allocator,
    msg_buf: *std.ArrayList(u8),
    require_masked: bool,
) !WsMessage {
    msg_buf.clearRetainingCapacity();
    var message_opcode: ?WsOpcode = null;

    while (true) {
        var header: [2]u8 = undefined;
        try readExact(reader, &header);

        const fin = (header[0] & 0x80) != 0;
        const opcode: WsOpcode = @fromBackingInt(@intCast(header[0] & 0x0F));
        const is_masked = (header[1] & 0x80) != 0;
        if (require_masked and !is_masked) return error.MissingMaskBit;

        var payload_len: usize = header[1] & 0x7F;
        if (payload_len == 126) {
            var ext: [2]u8 = undefined;
            try readExact(reader, &ext);
            payload_len = std.mem.readInt(u16, &ext, .big);
        } else if (payload_len == 127) {
            var ext: [8]u8 = undefined;
            try readExact(reader, &ext);
            payload_len = std.math.cast(usize, std.mem.readInt(u64, &ext, .big)) orelse
                return error.MessageTooLarge;
        }

        var mask_key: [4]u8 = undefined;
        if (is_masked) try readExact(reader, &mask_key);

        switch (opcode) {
            .connection_close => {
                if (payload_len > 125) return error.InvalidControlFrame;
                var discard_buf: [125]u8 = undefined;
                if (payload_len > 0) try readExact(reader, discard_buf[0..payload_len]);
                return .{ .opcode = .connection_close, .data = &.{} };
            },
            .ping, .pong => {
                if (payload_len > 125) return error.InvalidControlFrame;
                var discard_buf: [125]u8 = undefined;
                if (payload_len > 0) try readExact(reader, discard_buf[0..payload_len]);
                continue;
            },
            .text, .binary => {
                if (message_opcode != null) return error.UnexpectedOpCode;
                message_opcode = opcode;
            },
            .continuation => {
                if (message_opcode == null) return error.UnexpectedOpCode;
            },
            _ => return error.UnexpectedOpCode,
        }

        const new_total = std.math.add(usize, msg_buf.items.len, payload_len) catch
            return error.MessageTooLarge;
        if (new_total > max_ws_message_size) return error.MessageTooLarge;

        const start = msg_buf.items.len;
        try msg_buf.resize(allocator, new_total);
        const frame_slice = msg_buf.items[start..new_total];
        try readExact(reader, frame_slice);
        if (is_masked) {
            for (frame_slice, 0..) |*b, i| b.* ^= mask_key[i % 4];
        }

        if (fin) {
            return .{
                .opcode = message_opcode.?,
                .data = msg_buf.items,
            };
        }
    }
}

pub const ClientWebSocket = struct {
    const Self = @This();

    input: *Io.Reader,
    output: *Io.Writer,
    rng: DefaultPrng,

    pub const Opcode = WsOpcode;
    pub const Message = WsMessage;

    pub fn init(
        io: Io,
        input: *Io.Reader,
        output: *Io.Writer,
    ) Self {
        return .{
            .input = input,
            .output = output,
            .rng = DefaultPrng.init(@bitCast(@as(i64, @truncate(Io.Timestamp.now(io, .real).toMicroseconds())))),
        };
    }

    pub fn writeMessage(
        self: *Self,
        data: []const u8,
        opcode: Opcode,
    ) !void {
        var mask: [4]u8 = undefined;
        self.rng.random().bytes(&mask);

        try self.output.writeAll(&.{0x80 | @as(u8, @backingInt(opcode))});

        if (data.len < 126) {
            try self.output.writeAll(&.{0x80 | @as(u8, @intCast(data.len))});
        } else if (data.len <= 0xFFFF) {
            var buf: [3]u8 = undefined;
            buf[0] = 0x80 | 126;
            std.mem.writeInt(u16, buf[1..3], @intCast(data.len), .big);
            try self.output.writeAll(&buf);
        } else {
            var buf: [9]u8 = undefined;
            buf[0] = 0x80 | 127;
            std.mem.writeInt(u64, buf[1..9], @intCast(data.len), .big);
            try self.output.writeAll(&buf);
        }

        try self.output.writeAll(&mask);

        var i: usize = 0;
        while (i < data.len) {
            const end = @min(i + 1024, data.len);
            var chunk: [1024]u8 = undefined;
            for (i..end) |j| chunk[j - i] = data[j] ^ mask[j % 4];
            try self.output.writeAll(chunk[0 .. end - i]);
            i = end;
        }
    }

    pub fn connect(
        io: Io,
        state: AppState,
        peer: *Peer,
        reader: *Io.net.Stream.Reader,
        writer: *Io.net.Stream.Writer,
    ) !Self {
        var key_bytes: [16]u8 = undefined;
        var rng = DefaultPrng.init(
            @bitCast(@as(i64, @truncate(Io.Timestamp.now(io, .real).toMicroseconds()))),
        );
        rng.random().bytes(&key_bytes);
        var key_buf: [std.base64.standard.Encoder.calcSize(16)]u8 = undefined;
        const key = std.base64.standard.Encoder.encode(&key_buf, &key_bytes);

        var host_buf: [128]u8 = undefined;
        const host_header = try peer.print(&host_buf);

        var uri_buf: [128]u8 = undefined;
        var fixed_writer = Io.Writer.fixed(&uri_buf);
        try state.network.self_peer.uri.format(&fixed_writer);
        const blox_peer_uri = fixed_writer.buffered();
        const path_raw = switch (peer.uri.path) {
            .raw => |p| p,
            .percent_encoded => |p| p,
        };
        const path = if (path_raw.len == 0) "/ws" else path_raw;

        var handshake_buf: [512]u8 = undefined;
        const handshake = try std.mem.print(
            &handshake_buf,
            "GET {s} HTTP/1.1\r\n" ++
                "Host: {s}\r\n" ++
                "Upgrade: websocket\r\n" ++
                "Connection: Upgrade\r\n" ++
                "Sec-WebSocket-Key: {s}\r\n" ++
                "Sec-WebSocket-Version: 13\r\n" ++
                "Blox-Peer-Uri: {s}\r\n\r\n",
            .{ path, host_header, key, blox_peer_uri },
        );

        try writer.interface.writeAll(handshake);
        try writer.interface.flush();

        var got101 = false;
        while (true) {
            const line = try reader.interface.takeDelimiter('\n');
            if (line) |l| {
                const trimmed = std.mem.trim(u8, l, " \r\n");
                if (trimmed.len == 0) break;
                if (std.mem.startsWith(u8, trimmed, "HTTP/1.1 101")) got101 = true;
            } else break;
        }
        if (!got101) return error.WebSocketUpgradeFailed;

        return .init(io, &reader.interface, &writer.interface);
    }

    pub fn flush(self: *Self) !void {
        try self.output.flush();
    }
};

pub fn update(
    io: Io,
    allocator: Allocator,
    state: AppState,
    source_peer: ?*Peer,
    json: []const u8,
) !void {
    var ast = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer ast.deinit();

    if (ast.value != .object) return error.InvalidPayload;
    const obj = ast.value.object;

    const type_val = obj.get("type") orelse return error.InvalidPayload;
    if (type_val != .integer) return error.InvalidPayload;

    const msg_type: MessageType = switch (type_val.integer) {
        @intFromEnum(MessageType.blockchain) => .blockchain,
        @intFromEnum(MessageType.transaction) => .transaction,
        @intFromEnum(MessageType.new_block) => .new_block,
        @intFromEnum(MessageType.request_chain) => .request_chain,
        else => return error.InvalidPayload,
    };

    switch (msg_type) {
        .blockchain => {
            const data_val = obj.get("data") orelse return error.InvalidPayload;
            const parsed = try std.json.parseFromValue([]const BlockJson, allocator, data_val, .{});
            defer parsed.deinit();

            const blocks: []Block = try allocator.alloc(Block, parsed.value.len);
            defer allocator.free(blocks);

            for (parsed.value, blocks) |*item, *block| {
                block.* = item.toBlock() catch |err| {
                    log.warn("Peer sent block with invalid fields ({s}), ignoring chain", .{@errorName(err)});
                    return;
                };
            }

            var new_chain: Blockchain = try .fromSlice(allocator, blocks);
            defer new_chain.deinit(allocator);

            state.replaceChain(io, &new_chain) catch |err| {
                if (err == error.OutOfMemory) return err;
                log.info("Did not replace chain ({s})", .{@errorName(err)});
                return;
            };
            log.info("Chain replaced from peer update", .{});
        },
        .new_block => {
            const data_val = obj.get("data") orelse return error.InvalidPayload;
            const parsed = try std.json.parseFromValue(BlockJson, allocator, data_val, .{});
            defer parsed.deinit();

            const block = parsed.value.toBlock() catch |err| {
                log.warn("Peer sent invalid block ({s})", .{@errorName(err)});
                return;
            };

            state.appendBlock(io, &block, source_peer) catch |err| {
                if (err == error.OutOfMemory) return err;
                log.info("Could not append block ({s}), requesting full chain...", .{@errorName(err)});
                try state.requestChainFromPeer(io, source_peer);
                return;
            };
            log.info("Appended new block from peer", .{});
        },
        .request_chain => {
            if (source_peer) |peer| {
                try state.sendToPeer(io, peer);
            } else {
                try state.broadcastChain(io);
            }
        },
        .transaction => {
            const data_val = obj.get("data") orelse return error.InvalidPayload;
            const parsed = try std.json.parseFromValue(Transaction.Json, allocator, data_val, .{});
            defer parsed.deinit();

            var tx = parsed.value.toTransaction(allocator) catch |err| {
                if (err == error.OutOfMemory) return err;
                log.warn("Peer sent invalid transaction ({s})", .{@errorName(err)});
                return;
            };

            state.addTransaction(io, tx, source_peer) catch |err| {
                tx.deinit(allocator);
                if (err == error.OutOfMemory) return err;
                log.info("Rejected transaction from peer ({s})", .{@errorName(err)});
                return;
            };
            log.info("Added transaction from peer", .{});
        },
    }
}

pub fn connectAll(
    io: Io,
    allocator: Allocator,
    state: AppState,
) !void {
    const peers = try state.snapshotPeers(io, allocator);
    defer {
        for (peers) |p| p.release(io, allocator);
        allocator.free(peers);
    }

    if (peers.len == 0) {
        return;
    }

    var peer_connections: Io.Group = .init;
    defer peer_connections.cancel(io);

    for (peers) |peer| {
        try peer_connections.concurrent(io, connect, .{ io, allocator, state, peer });
    }

    return peer_connections.await(io);
}

fn connect(
    io: Io,
    allocator: Allocator,
    state: AppState,
    peer: *Peer,
) Io.Cancelable!void {
    var delay_ms: i64 = 1_000;
    while (true) {
        const session_ok = blk: {
            startPeerSession(io, allocator, state, peer) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => return error.Canceled,
                else => {
                    const host = peer.getHost() catch return error.Canceled;
                    const port = peer.getPort();
                    log.warn(
                        "Peer {s}:{d} session ended ({s}), reconnecting in {d} ms",
                        .{ host, port, @errorName(err), delay_ms },
                    );
                    break :blk false;
                },
            };
            break :blk true;
        };

        if (session_ok) delay_ms = 1_000;
        Io.sleep(io, Io.Duration.fromMilliseconds(delay_ms), .real) catch return error.Canceled;
        delay_ms = @min(delay_ms * 2, 30_000);
    }
}

fn startPeerSession(
    io: Io,
    allocator: Allocator,
    state: AppState,
    peer: *Peer,
) !void {
    const address = try peer.getAddress();
    var stream = address.connect(io, .{ .mode = .stream }) catch |err| {
        const host = peer.getHost() catch return err;
        log.warn("Cannot connect to {s}:{d}: {s}", .{ host, peer.getPort(), @errorName(err) });
        return err;
    };
    defer stream.close(io);

    var write_buf: [4096]u8 = undefined;
    var writer = stream.writer(io, &write_buf);

    var read_buf: [4096]u8 = undefined;
    var reader = stream.reader(io, &read_buf);

    var ws = try ClientWebSocket.connect(io, state, peer, &reader, &writer);
    defer ws.flush() catch {};

    try state.addPeer(io, peer);

    var publish_task = try io.concurrent(publish, .{ io, allocator, &peer.message_queue, &ws });
    defer publish_task.cancel(io) catch {};

    try state.sendToPeer(io, peer);

    var msg_buf: std.ArrayList(u8) = .empty;
    defer msg_buf.deinit(allocator);

    while (true) {
        const msg = try readWsMessage(ws.input, allocator, &msg_buf, false);

        switch (msg.opcode) {
            .text => {
                var buf: [128]u8 = undefined;
                const peer_key = peer.print(&buf) catch "unknown";
                log.info("Received update from peer {s}", .{peer_key});
                update(io, allocator, state, peer, msg.data) catch |err| {
                    if (err == error.OutOfMemory) return err;
                    log.warn("Ignoring invalid message from peer {s}: {s}", .{ peer_key, @errorName(err) });
                };
            },
            .connection_close => {
                var buf: [128]u8 = undefined;
                const peer_key = peer.print(&buf) catch "unknown";
                log.info("Peer {s} closed the connection gracefully, will reconnect", .{peer_key});
                return;
            },
            else => continue,
        }
    }
}

fn publish(
    io: Io,
    allocator: Allocator,
    updates_queue: *Io.Queue([]const u8),
    ws: *ClientWebSocket,
) !void {
    while (true) {
        const msg = try updates_queue.getOne(io);
        defer allocator.free(msg);
        try ws.writeMessage(msg, .text);
        try ws.flush();
    }
}

pub const BlockJson = struct {
    prev_hash: []const u8,
    hash: []const u8,
    timestamp: i64,
    nonce: u64,
    difficulty: u16,
    data: []const u8,

    pub fn toBlock(self: *const BlockJson) !Block {
        var prev_hash: Block.Hash = undefined;
        var hash: Block.Hash = undefined;

        if (self.prev_hash.len != prev_hash.len * 2 or self.hash.len != hash.len * 2)
            return error.InvalidHashLength;

        _ = try std.fmt.hexToBytes(&prev_hash, self.prev_hash);
        _ = try std.fmt.hexToBytes(&hash, self.hash);

        return .{
            .prev_hash = prev_hash,
            .hash = hash,
            .timestamp = self.timestamp,
            .nonce = self.nonce,
            .difficulty = self.difficulty,
            .data = self.data,
        };
    }
};

test "BlockJson.toBlock rejects short hash hex" {
    const bad: BlockJson = .{
        .prev_hash = "00",
        .hash = "00",
        .timestamp = 1,
        .nonce = 0,
        .difficulty = 1,
        .data = "[]",
    };
    try std.testing.expectError(error.InvalidHashLength, bad.toBlock());
}

test "update handles new_block, transaction, and invalid message type safely" {
    const State = @import("State.zig");
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const self_addr = try Io.net.IpAddress.parse("127.0.0.1", 8080);
    const self_peer = try Peer.createFromAddress(allocator, self_addr);
    defer self_peer.release(io, allocator);

    var state_a = try State.init(io, allocator, self_peer, &[_]*Peer{});
    defer state_a.deinit(io);

    var state_b = try State.init(io, allocator, self_peer, &[_]*Peer{});
    defer state_b.deinit(io);

    // Invalid enum value must return InvalidPayload instead of panicking
    try std.testing.expectError(error.InvalidPayload, update(io, allocator, &state_b, null, "{\"type\": 99}"));

    // Create a transaction on state_a and deliver via .transaction message to state_b
    const b_hex = std.fmt.bytesToHex(state_b.ledger.wallet.public_key.toCompressedSec1(), .lower);
    try state_a.createTransaction(io, &b_hex, 50);
    const tx = state_a.ledger.transaction_pool.getTransaction(state_a.ledger.wallet.public_key).?;

    var tx_msg: Io.Writer.Allocating = .init(allocator);
    defer tx_msg.deinit();
    try tx_msg.writer.print("{{\"type\": {d}, \"data\": ", .{@intFromEnum(MessageType.transaction)});
    var tx_str: std.json.Stringify = .{ .writer = &tx_msg.writer, .options = .{} };
    try tx_str.write(&tx);
    try tx_msg.writer.print("}}", .{});

    try update(io, allocator, &state_b, null, tx_msg.written());
    try std.testing.expectEqual(@as(usize, 1), state_b.ledger.transaction_pool.transactions.count());

    // Mine block on state_a and deliver via .new_block message to state_b (must not invalid-free)
    try state_a.mineBlock(io);
    const mined = try state_a.ledger.chain.getLastBlock();

    var blk_msg: Io.Writer.Allocating = .init(allocator);
    defer blk_msg.deinit();
    try blk_msg.writer.print("{{\"type\": {d}, \"data\": ", .{@intFromEnum(MessageType.new_block)});
    var blk_str: std.json.Stringify = .{ .writer = &blk_msg.writer, .options = .{} };
    try blk_str.write(&mined);
    try blk_msg.writer.print("}}", .{});

    try update(io, allocator, &state_b, null, blk_msg.written());
    try std.testing.expectEqual(@as(usize, 2), state_b.ledger.chain.blocks.len);
    try std.testing.expectEqual(@as(u64, 550), state_b.ledger.wallet.balance);
    try std.testing.expectEqual(@as(usize, 0), state_b.ledger.transaction_pool.transactions.count());
}

test "readWsMessage handles messages larger than 4KB" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const payload = try allocator.alloc(u8, 10_000);
    defer allocator.free(payload);
    @memset(payload, 'A');

    var wire: Io.Writer.Allocating = .init(allocator);
    defer wire.deinit();

    var dummy_in = Io.Reader.fixed(&.{});
    var client_ws = ClientWebSocket.init(io, &dummy_in, &wire.writer);
    try client_ws.writeMessage(payload, .text);
    try client_ws.flush();

    var reader = Io.Reader.fixed(wire.written());
    var msg_buf: std.ArrayList(u8) = .empty;
    defer msg_buf.deinit(allocator);

    const msg = try readWsMessage(&reader, allocator, &msg_buf, true);
    try std.testing.expectEqual(WsOpcode.text, msg.opcode);
    try std.testing.expectEqualSlices(u8, payload, msg.data);
}
