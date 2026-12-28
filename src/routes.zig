const std = @import("std");
const WebSocket = std.http.Server.WebSocket;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const volt = @import("volt");

const State = @import("State.zig");
const Peer = @import("Peer.zig");
const p2p = @import("p2p.zig");
const WebSocketExtractor = volt.extract.WebSocket;

const log = std.log.scoped(.routes);

pub const AppState = *State;

const Router = volt.Router(AppState);

pub fn router(allocator: Allocator, state: AppState) !Router {
    var r: Router = .init(state);
    errdefer r.deinit(allocator);

    try r.get(allocator, "/ws", webSockets);
    try r.get(allocator, "/blocks", blocks);
    try r.get(allocator, "/transactions", transactions);
    try r.post(allocator, "/transactions", createTransaction);
    try r.post(allocator, "/blocks", createBlock);

    return r;
}

fn webSockets(
    ctx: volt.Context,
    state: AppState,
    peer_uri_header: volt.extract.Header("Blox-Peer-Uri"),
) !volt.Response {
    const peer_uri = peer_uri_header.value;
    const peer = Peer.parse(state.allocator, peer_uri) catch {
        return .badRequest(ctx.req_arena, "Invalid Blox-Peer-Uri header", null);
    };
    defer peer.release(ctx.io, state.allocator);

    var peer_key_buffer: [64]u8 = undefined;
    const peer_key = peer.print(&peer_key_buffer) catch {
        return .badRequest(ctx.req_arena, "Invalid Blox-Peer-Uri host", null);
    };

    const ws_ext = try WebSocketExtractor.init(ctx);
    var ws = ws_ext.socket;

    try state.addPeer(ctx.io, peer);
    defer state.removePeerIfMatch(ctx.io, peer_key, peer) catch {};

    log.info("Peer {s} connected", .{peer_key});
    var sub_task = try ctx.io.concurrent(subscribe, .{
        ctx.io,
        state.allocator,
        &peer.message_queue,
        &ws,
    });
    defer sub_task.cancel(ctx.io) catch {};

    state.sendToPeer(ctx.io, peer) catch |err| {
        log.warn("Failed to send initial chain to peer {s}: {s}", .{ peer_key, @errorName(err) });
    };

    var msg_buf: std.ArrayList(u8) = .empty;
    defer msg_buf.deinit(state.allocator);

    while (true) {
        const msg = p2p.readWsMessage(ws.input, state.allocator, &msg_buf, true) catch |err| {
            log.warn("Error reading message from peer {s}: {s}", .{ peer_key, @errorName(err) });
            break;
        };
        switch (msg.opcode) {
            .connection_close => {
                log.info("Peer {s} disconnected", .{peer_key});
                break;
            },
            .text => {
                log.info("Received update from inbound peer {s}", .{peer_key});
                p2p.update(ctx.io, state.allocator, state, peer, msg.data) catch |err| {
                    log.warn("Ignoring invalid message from inbound peer {s}: {s}", .{ peer_key, @errorName(err) });
                };
            },
            else => continue,
        }
    }

    return .empty;
}

fn subscribe(
    io: Io,
    allocator: Allocator,
    peer_queue: *std.Io.Queue([]const u8),
    ws: *WebSocket,
) !void {
    while (true) {
        const update = try peer_queue.getOne(io);
        defer allocator.free(update);
        try ws.writeMessage(update, .text);
        try ws.flush();
    }
}

fn blocks(ctx: volt.Context, state: AppState) !volt.Response {
    var writer = std.Io.Writer.Allocating.init(ctx.req_arena);
    try state.printChain(ctx.io, &writer.writer);
    const content = writer.written();
    return .json(ctx.req_arena, .ok, content, null);
}

fn createBlock(
    ctx: volt.Context,
    state: AppState,
) !volt.Response {
    try state.mineAndBroadcastBlock(ctx.io);
    return .ok(ctx.req_arena, "Block mined successfully", null);
}

fn transactions(ctx: volt.Context, state: AppState) !volt.Response {
    var writer = std.Io.Writer.Allocating.init(ctx.req_arena);
    try state.printTransactions(ctx.io, &writer.writer);
    const content = writer.written();
    return .json(ctx.req_arena, .ok, content, null);
}

fn createTransaction(
    ctx: volt.Context,
    state: AppState,
    transaction_request: volt.extract.Json(TransactionRequest),
) !volt.Response {
    const payload = transaction_request.value;
    state.createTransaction(ctx.io, payload.recipient, payload.amount) catch |err| {
        return switch (err) {
            error.AmountExceedsBalance => .text(ctx.req_arena, .unprocessable_content, @errorName(err), null),
            error.InvalidRecipientAddress,
            error.InvalidCharacter,
            error.InvalidLength,
            error.NonCanonical,
            error.IdentityElement,
            error.NotSquare,
            => .text(ctx.req_arena, .bad_request, @errorName(err), null),
            else => .text(ctx.req_arena, .internal_server_error, @errorName(err), null),
        };
    };

    return .ok(ctx.req_arena, "Transaction created successfully", null);
}

const TransactionRequest = struct {
    recipient: []u8,
    amount: u64,
};
