const std = @import("std");
const transport = @import("git_transport.zig");
const native_http = @import("http_client.zig");

/// How hard to try again when the network says nothing useful.
///
/// A push is one large POST; a forge behind a load balancer answers a small
/// fraction of them with a 5xx or drops the connection outright, and with no
/// retry that surfaces to the user as a failed push they have to notice and
/// repeat by hand. Only requests that never reached a decision are repeated:
/// a 4xx is an answer and is returned as one.
pub const Retry = struct {
    attempts: u8 = 3,
    base_delay_ms: u64 = 250,

    fn delayFor(self: Retry, attempt: u8) u64 {
        return self.base_delay_ms * (@as(u64, 1) << @min(attempt, 5));
    }
};

/// Transport-level failures worth repeating: the request did not arrive, or the
/// answer did not come back. Anything else is a real answer or a bug, and
/// repeating it just wastes the user's time.
fn isTransient(err: anyerror) bool {
    return switch (err) {
        error.ConnectionResetByPeer,
        error.ConnectionTimedOut,
        error.ConnectionRefused,
        error.TemporaryNameServerFailure,
        error.NetworkUnreachable,
        error.HostLacksNetworkAddresses,
        error.EndOfStream,
        error.ReadFailed,
        error.WriteFailed,
        error.TlsInitializationFailed,
        error.UnexpectedReadFailure,
        error.UnexpectedWriteFailure,
        => true,
        else => false,
    };
}

pub const Client = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    credentials: ?native_http.Credentials = null,
    last_response: ?native_http.Response = null,
    retry: Retry = .{},
    /// How many attempts the last request needed. One means it worked first try.
    attempts_taken: u8 = 0,

    fn sleep(self: *Client, ms: u64) void {
        std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(@intCast(ms)), .awake) catch {};
    }

    pub fn deinit(self: *Client) void {
        if (self.last_response) |response| response.deinit(self.allocator);
        self.last_response = null;
    }

    pub fn http(self: *Client) transport.Http {
        return .{ .context = self, .request_fn = request };
    }

    fn request(context: *anyopaque, value: transport.HttpRequest) !transport.HttpResponse {
        const self: *Client = @ptrCast(@alignCast(context));
        if (self.last_response) |response| response.deinit(self.allocator);
        self.last_response = null;

        var content_type: ?[]const u8 = null;
        var accept: ?[]const u8 = null;
        for (value.headers) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "Content-Type")) {
                content_type = header.value;
            } else if (std.ascii.eqlIgnoreCase(header.name, "Accept")) {
                accept = header.value;
            } else {
                return error.UnsupportedHeader;
            }
        }
        const request_value = native_http.Request{
            .method = switch (value.method) {
                .get => .GET,
                .post => .POST,
            },
            .url = value.url,
            .payload = if (value.method == .post) value.body else null,
            .content_type = content_type,
            .accept = accept,
            .credentials = self.credentials,
        };

        var attempt: u8 = 0;
        const response = while (true) {
            attempt += 1;
            self.attempts_taken = attempt;
            const last_attempt = attempt >= self.retry.attempts;
            if (native_http.execute(self.allocator, self.io, request_value)) |ok| {
                if (last_attempt or !transport.statusIsTransient(@intFromEnum(ok.status))) break ok;
                ok.deinit(self.allocator);
            } else |err| {
                if (last_attempt or !isTransient(err)) return err;
            }
            self.sleep(self.retry.delayFor(attempt - 1));
        };
        if (response.body.len > value.max_response_bytes) {
            response.deinit(self.allocator);
            return error.ResponseTooLarge;
        }
        self.last_response = response;
        return .{
            .status = @intFromEnum(response.status),
            .content_type = response.content_type,
            .body = response.body,
        };
    }
};

test "a retry schedule backs off and only repeats what never got an answer" {
    const retry = Retry{};
    try std.testing.expectEqual(@as(u64, 250), retry.delayFor(0));
    try std.testing.expectEqual(@as(u64, 500), retry.delayFor(1));
    try std.testing.expectEqual(@as(u64, 1000), retry.delayFor(2));

    try std.testing.expect(isTransient(error.ConnectionResetByPeer));
    try std.testing.expect(isTransient(error.EndOfStream));
    // A rejected pack, a bad URL, or a bug is an answer: repeating it is noise.
    try std.testing.expect(!isTransient(error.BadPktLine));
    try std.testing.expect(!isTransient(error.OutOfMemory));
}

test "client exposes provider-neutral http interface" {
    var client = Client{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .credentials = .{ .username = "user", .password = "token" },
    };
    try std.testing.expect(@intFromPtr(client.http().context) == @intFromPtr(&client));
}
