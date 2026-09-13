const std = @import("std");

pub const magic = "APCTSTR\x00";
pub const current_version: u16 = 2;
pub const fixed_layout_version: u16 = 1;

pub const Limits = struct {
    min_chunk_bytes: u32 = 64 * 1024,
    max_chunk_bytes: u32 = 16 * 1024 * 1024,
    max_chunks: u32 = 1_000_000,
    max_total_bytes: u64 = 1024 * 1024 * 1024 * 1024,
    max_descriptor_bytes: usize = 64 * 1024 * 1024,
};

pub const Chunking = struct {
    min_size: u32 = 256 * 1024,
    avg_size: u32 = 1024 * 1024,
    max_size: u32 = 4 * 1024 * 1024,

    pub fn fixed(chunk_size: u32) Chunking {
        return .{ .min_size = chunk_size, .avg_size = chunk_size, .max_size = chunk_size };
    }
};

pub const GearTable = [256]u64;

pub const gear: GearTable = blk: {
    @setEvalBranchQuota(10_000);
    var table: [256]u64 = undefined;
    var state: u64 = 0x9e3779b97f4a7c15;
    for (&table) |*entry| {
        state +%= 0x9e3779b97f4a7c15;
        var z = state;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        z = z ^ (z >> 31);
        entry.* = z;
    }
    break :blk table;
};

pub const Boundary = struct {
    offset: usize,
    length: usize,
};

pub const Chunker = struct {
    data: []const u8,
    position: usize = 0,
    min_size: usize,
    max_size: usize,
    mask_small: u64,
    mask_large: u64,
    normal_size: usize,

    pub fn init(data: []const u8, chunking: Chunking) Chunker {
        const bits = log2Int(chunking.avg_size);
        return .{
            .data = data,
            .min_size = chunking.min_size,
            .max_size = chunking.max_size,
            .mask_small = maskOf(bits + 1),
            .mask_large = maskOf(bits - 1),
            .normal_size = chunking.avg_size,
        };
    }

    pub fn next(self: *Chunker) ?Boundary {
        const remaining = self.data.len - self.position;
        if (remaining == 0) return null;
        const start = self.position;
        if (remaining <= self.min_size) {
            self.position = self.data.len;
            return .{ .offset = start, .length = remaining };
        }
        const normal = @min(remaining, self.normal_size);
        const limit = @min(remaining, self.max_size);
        const window = self.data[start..][0..limit];
        var fingerprint: u64 = 0;
        var index: usize = self.min_size;
        while (index < normal) : (index += 1) {
            fingerprint = (fingerprint << 1) +% gear[window[index]];
            if ((fingerprint & self.mask_small) == 0) {
                self.position = start + index + 1;
                return .{ .offset = start, .length = index + 1 };
            }
        }
        while (index < limit) : (index += 1) {
            fingerprint = (fingerprint << 1) +% gear[window[index]];
            if ((fingerprint & self.mask_large) == 0) {
                self.position = start + index + 1;
                return .{ .offset = start, .length = index + 1 };
            }
        }
        self.position = start + limit;
        return .{ .offset = start, .length = limit };
    }
};

fn maskOf(bits: u6) u64 {
    return (@as(u64, 1) << bits) - 1;
}

fn log2Int(value: u32) u6 {
    return @intCast(31 - @clz(value));
}

pub const ContentId = struct {
    bytes: [32]u8,

    pub fn eql(a: ContentId, b: ContentId) bool {
        return std.crypto.timing_safe.eql([32]u8, a.bytes, b.bytes);
    }
};

pub const ChunkRecord = struct {
    offset: u64,
    length: u32,
    id: ContentId,
};

pub const Descriptor = struct {
    version: u16 = current_version,
    chunking: Chunking,
    total_length: u64,
    root: ContentId,
    chunks: []const ChunkRecord,
};

pub const EncodedDescriptor = struct {
    id: ContentId,
    bytes: []u8,

    pub fn deinit(self: EncodedDescriptor, allocator: std.mem.Allocator) void {
        allocator.free(self.bytes);
    }
};

pub const OwnedDescriptor = struct {
    descriptor: Descriptor,
    chunks: []ChunkRecord,

    pub fn deinit(self: *OwnedDescriptor, allocator: std.mem.Allocator) void {
        allocator.free(self.chunks);
        self.* = undefined;
    }
};

pub const Chunk = struct {
    index: u32,
    offset: u64,
    bytes: []const u8,
    id: ContentId,
};

pub const ChunkIterator = struct {
    carrier: []const u8,
    records: []const ChunkRecord,
    index: u32 = 0,

    pub fn next(self: *ChunkIterator) ?Chunk {
        if (self.index >= self.records.len) return null;
        const record = self.records[self.index];
        const start: usize = @intCast(record.offset);
        defer self.index += 1;
        return .{
            .index = self.index,
            .offset = record.offset,
            .bytes = self.carrier[start .. start + record.length],
            .id = record.id,
        };
    }
};

pub const SplitPlan = struct {
    carrier: []const u8,
    descriptor: Descriptor,
    records: []ChunkRecord,

    pub fn deinit(self: *SplitPlan, allocator: std.mem.Allocator) void {
        allocator.free(self.records);
        self.* = undefined;
    }

    pub fn iterator(self: SplitPlan) ChunkIterator {
        return .{ .carrier = self.carrier, .records = self.records };
    }

    pub fn encodeDescriptor(self: SplitPlan, allocator: std.mem.Allocator, limits: Limits) !EncodedDescriptor {
        return encode(allocator, self.descriptor, limits);
    }
};

pub fn split(allocator: std.mem.Allocator, carrier: []const u8, chunking: Chunking, limits: Limits) !SplitPlan {
    try validateChunking(chunking, limits);
    if (carrier.len > limits.max_total_bytes) return error.ResourceLimitExceeded;
    var records: std.ArrayList(ChunkRecord) = .empty;
    errdefer records.deinit(allocator);
    var chunker = Chunker.init(carrier, chunking);
    while (chunker.next()) |boundary| {
        if (records.items.len >= limits.max_chunks) return error.ResourceLimitExceeded;
        const bytes = carrier[boundary.offset..][0..boundary.length];
        try records.append(allocator, .{
            .offset = boundary.offset,
            .length = @intCast(boundary.length),
            .id = contentId("carrier-store-chunk-v1", bytes),
        });
    }
    const owned = try records.toOwnedSlice(allocator);
    return .{
        .carrier = carrier,
        .records = owned,
        .descriptor = .{
            .chunking = chunking,
            .total_length = carrier.len,
            .root = rootId(carrier),
            .chunks = owned,
        },
    };
}

pub fn encode(allocator: std.mem.Allocator, descriptor: Descriptor, limits: Limits) !EncodedDescriptor {
    try validate(descriptor, limits);
    const header = headerLength(descriptor.version);
    const record_bytes = std.math.mul(usize, descriptor.chunks.len, 44) catch return error.ResourceLimitExceeded;
    const total = std.math.add(usize, header, record_bytes) catch return error.ResourceLimitExceeded;
    if (total > limits.max_descriptor_bytes) return error.ResourceLimitExceeded;
    const bytes = try allocator.alloc(u8, total);
    errdefer allocator.free(bytes);
    var offset: usize = 0;
    writeRaw(bytes, &offset, magic);
    writeInt(u16, bytes, &offset, descriptor.version);
    if (descriptor.version == fixed_layout_version) {
        writeInt(u32, bytes, &offset, descriptor.chunking.max_size);
    } else {
        writeInt(u32, bytes, &offset, descriptor.chunking.min_size);
        writeInt(u32, bytes, &offset, descriptor.chunking.avg_size);
        writeInt(u32, bytes, &offset, descriptor.chunking.max_size);
    }
    writeInt(u64, bytes, &offset, descriptor.total_length);
    writeRaw(bytes, &offset, &descriptor.root.bytes);
    writeInt(u32, bytes, &offset, @intCast(descriptor.chunks.len));
    for (descriptor.chunks) |chunk| {
        writeInt(u64, bytes, &offset, chunk.offset);
        writeInt(u32, bytes, &offset, chunk.length);
        writeRaw(bytes, &offset, &chunk.id.bytes);
    }
    return .{ .id = contentId("carrier-store-descriptor-v1", bytes), .bytes = bytes };
}

pub fn decode(allocator: std.mem.Allocator, bytes: []const u8, limits: Limits) !OwnedDescriptor {
    if (bytes.len > limits.max_descriptor_bytes or bytes.len < headerLength(fixed_layout_version)) return error.MalformedDescriptor;
    var cursor: usize = 0;
    if (!std.mem.eql(u8, try readRaw(bytes, &cursor, magic.len), magic)) return error.InvalidMagic;
    const version = try readInt(u16, bytes, &cursor);
    if (version != fixed_layout_version and version != current_version) return error.UnsupportedVersion;
    const chunking: Chunking = if (version == fixed_layout_version)
        Chunking.fixed(try readInt(u32, bytes, &cursor))
    else
        .{
            .min_size = try readInt(u32, bytes, &cursor),
            .avg_size = try readInt(u32, bytes, &cursor),
            .max_size = try readInt(u32, bytes, &cursor),
        };
    const total_length = try readInt(u64, bytes, &cursor);
    var root: ContentId = undefined;
    @memcpy(&root.bytes, try readRaw(bytes, &cursor, 32));
    const count = try readInt(u32, bytes, &cursor);
    if (count > limits.max_chunks) return error.ResourceLimitExceeded;
    const expected_records = std.math.mul(usize, count, 44) catch return error.ResourceLimitExceeded;
    const expected_length = std.math.add(usize, headerLength(version), expected_records) catch return error.ResourceLimitExceeded;
    if (bytes.len != expected_length) return error.MalformedDescriptor;
    const records = try allocator.alloc(ChunkRecord, count);
    errdefer allocator.free(records);
    for (records) |*record| {
        record.offset = try readInt(u64, bytes, &cursor);
        record.length = try readInt(u32, bytes, &cursor);
        @memcpy(&record.id.bytes, try readRaw(bytes, &cursor, 32));
    }
    const owned = OwnedDescriptor{
        .chunks = records,
        .descriptor = .{
            .version = version,
            .chunking = chunking,
            .total_length = total_length,
            .root = root,
            .chunks = records,
        },
    };
    try validate(owned.descriptor, limits);
    return owned;
}

pub fn validate(descriptor: Descriptor, limits: Limits) !void {
    if (descriptor.version != fixed_layout_version and descriptor.version != current_version) return error.UnsupportedVersion;
    if (descriptor.total_length > limits.max_total_bytes or descriptor.chunks.len > limits.max_chunks) return error.ResourceLimitExceeded;
    if (descriptor.version == fixed_layout_version) return validateFixedLayout(descriptor, limits);
    try validateChunking(descriptor.chunking, limits);
    var expected_offset: u64 = 0;
    for (descriptor.chunks, 0..) |chunk, index| {
        if (chunk.offset != expected_offset) return error.InvalidChunkLayout;
        if (chunk.length == 0 or chunk.length > descriptor.chunking.max_size) return error.InvalidChunkLayout;
        if (index + 1 < descriptor.chunks.len and chunk.length < descriptor.chunking.min_size) return error.InvalidChunkLayout;
        expected_offset = std.math.add(u64, expected_offset, chunk.length) catch return error.InvalidChunkLayout;
    }
    if (expected_offset != descriptor.total_length) return error.InvalidChunkLayout;
}

fn validateFixedLayout(descriptor: Descriptor, limits: Limits) !void {
    const chunking = descriptor.chunking;
    if (chunking.min_size != chunking.max_size or chunking.avg_size != chunking.max_size) return error.InvalidChunkSize;
    const chunk_size = chunking.max_size;
    if (chunk_size < limits.min_chunk_bytes or chunk_size > limits.max_chunk_bytes) return error.InvalidChunkSize;
    const expected_count = chunkCountU64(descriptor.total_length, chunk_size);
    if (descriptor.chunks.len != expected_count) return error.InvalidChunkLayout;
    var expected_offset: u64 = 0;
    for (descriptor.chunks, 0..) |chunk, index| {
        if (chunk.offset != expected_offset) return error.InvalidChunkLayout;
        const remaining = descriptor.total_length - expected_offset;
        const expected_length: u32 = @intCast(@min(remaining, chunk_size));
        if (chunk.length != expected_length or chunk.length == 0) return error.InvalidChunkLayout;
        if (index + 1 < descriptor.chunks.len and chunk.length != chunk_size) return error.InvalidChunkLayout;
        expected_offset = std.math.add(u64, expected_offset, chunk.length) catch return error.InvalidChunkLayout;
    }
    if (expected_offset != descriptor.total_length) return error.InvalidChunkLayout;
}

pub fn validateChunking(chunking: Chunking, limits: Limits) !void {
    if (chunking.min_size < limits.min_chunk_bytes or chunking.max_size > limits.max_chunk_bytes) return error.InvalidChunkSize;
    if (chunking.min_size >= chunking.avg_size or chunking.avg_size >= chunking.max_size) return error.InvalidChunkSize;
}

fn headerLength(version: u16) usize {
    return if (version == fixed_layout_version) 58 else 66;
}
pub const Sink = struct {
    context: *anyopaque,
    writeFn: *const fn (*anyopaque, []const u8) anyerror!void,

    pub fn write(self: Sink, bytes: []const u8) !void {
        try self.writeFn(self.context, bytes);
    }
};

pub const Assembler = struct {
    descriptor: Descriptor,
    next_index: usize = 0,
    received: u64 = 0,
    hasher: std.crypto.hash.sha2.Sha256,

    pub fn init(descriptor: Descriptor, limits: Limits) !Assembler {
        try validate(descriptor, limits);
        return .{ .descriptor = descriptor, .hasher = rootHasher(descriptor.total_length) };
    }

    pub fn push(self: *Assembler, index: u32, bytes: []const u8, sink: Sink) !void {
        if (index != self.next_index) return error.UnexpectedChunk;
        if (self.next_index >= self.descriptor.chunks.len) return error.UnexpectedChunk;
        const expected = self.descriptor.chunks[self.next_index];
        if (bytes.len != expected.length) return error.InvalidChunkLength;
        if (!contentId("carrier-store-chunk-v1", bytes).eql(expected.id)) return error.ChunkIntegrityFailure;
        try sink.write(bytes);
        self.hasher.update(bytes);
        self.received = std.math.add(u64, self.received, bytes.len) catch return error.ResourceLimitExceeded;
        self.next_index += 1;
    }

    pub fn finish(self: *Assembler) !ContentId {
        if (self.next_index != self.descriptor.chunks.len or self.received != self.descriptor.total_length) return error.IncompleteCarrier;
        var bytes: [32]u8 = undefined;
        self.hasher.final(&bytes);
        const actual = ContentId{ .bytes = bytes };
        if (!actual.eql(self.descriptor.root)) return error.CarrierIntegrityFailure;
        return actual;
    }
};

pub fn verifyDescriptor(encoded: []const u8, expected: ContentId) !void {
    if (!contentId("carrier-store-descriptor-v1", encoded).eql(expected)) return error.DescriptorIntegrityFailure;
}

pub fn rootId(bytes: []const u8) ContentId {
    var hasher = rootHasher(bytes.len);
    hasher.update(bytes);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return .{ .bytes = digest };
}

fn contentId(domain: []const u8, bytes: []const u8) ContentId {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("apricot\x00");
    hasher.update(domain);
    hasher.update("\x00");
    var length: [8]u8 = undefined;
    std.mem.writeInt(u64, &length, bytes.len, .big);
    hasher.update(&length);
    hasher.update(bytes);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return .{ .bytes = digest };
}

fn rootHasher(total_length: u64) std.crypto.hash.sha2.Sha256 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("apricot\x00carrier-store-root-v1\x00");
    var length: [8]u8 = undefined;
    std.mem.writeInt(u64, &length, total_length, .big);
    hasher.update(&length);
    return hasher;
}

fn chunkCountU64(total_length: u64, chunk_size: u32) u64 {
    if (total_length == 0) return 0;
    return (total_length - 1) / chunk_size + 1;
}

fn writeRaw(destination: []u8, offset: *usize, bytes: []const u8) void {
    @memcpy(destination[offset.* .. offset.* + bytes.len], bytes);
    offset.* += bytes.len;
}

fn writeInt(comptime T: type, destination: []u8, offset: *usize, value: T) void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .big);
    writeRaw(destination, offset, &bytes);
}

fn readRaw(source: []const u8, offset: *usize, length: usize) ![]const u8 {
    const end = std.math.add(usize, offset.*, length) catch return error.MalformedDescriptor;
    if (end > source.len) return error.MalformedDescriptor;
    defer offset.* = end;
    return source[offset.*..end];
}

fn readInt(comptime T: type, source: []const u8, offset: *usize) !T {
    const bytes = try readRaw(source, offset, @sizeOf(T));
    return std.mem.readInt(T, bytes[0..@sizeOf(T)], .big);
}

const ArraySink = struct {
    bytes: std.ArrayList(u8) = .empty,
    allocator: std.mem.Allocator,

    fn sink(self: *ArraySink) Sink {
        return .{ .context = self, .writeFn = write };
    }

    fn write(context: *anyopaque, bytes: []const u8) !void {
        const self: *ArraySink = @ptrCast(@alignCast(context));
        try self.bytes.appendSlice(self.allocator, bytes);
    }
};

const test_chunking = Chunking{ .min_size = 64 * 1024, .avg_size = 128 * 1024, .max_size = 256 * 1024 };

test "arbitrary binary carrier round trips through descriptor and streaming assembly" {
    const allocator = std.testing.allocator;
    var carrier = try allocator.alloc(u8, 200_003);
    defer allocator.free(carrier);
    for (carrier, 0..) |*byte, index| byte.* = @truncate(index *% 131 +% 17);
    carrier[0] = 0;
    carrier[1] = 0xff;

    var plan = try split(allocator, carrier, test_chunking, .{});
    defer plan.deinit(allocator);
    var encoded = try plan.encodeDescriptor(allocator, .{});
    defer encoded.deinit(allocator);
    try verifyDescriptor(encoded.bytes, encoded.id);
    var decoded = try decode(allocator, encoded.bytes, .{});
    defer decoded.deinit(allocator);
    try std.testing.expectEqual(current_version, decoded.descriptor.version);
    try std.testing.expectEqual(test_chunking, decoded.descriptor.chunking);

    var output = ArraySink{ .allocator = allocator };
    defer output.bytes.deinit(allocator);
    var assembler = try Assembler.init(decoded.descriptor, .{});
    var iterator = plan.iterator();
    while (iterator.next()) |chunk| try assembler.push(chunk.index, chunk.bytes, output.sink());
    const recovered_root = try assembler.finish();
    try std.testing.expect(recovered_root.eql(plan.descriptor.root));
    try std.testing.expectEqualSlices(u8, carrier, output.bytes.items);
}

test "reorder omission and tampering are rejected" {
    const allocator = std.testing.allocator;
    const carrier = ([_]u8{0x41} ** (256 * 1024 + 7))[0..];
    var plan = try split(allocator, carrier, test_chunking, .{});
    defer plan.deinit(allocator);
    var output = ArraySink{ .allocator = allocator };
    defer output.bytes.deinit(allocator);

    var iterator = plan.iterator();
    const first = iterator.next().?;
    const second = iterator.next().?;
    var reordered = try Assembler.init(plan.descriptor, .{});
    try std.testing.expectError(error.UnexpectedChunk, reordered.push(second.index, second.bytes, output.sink()));

    var omitted = try Assembler.init(plan.descriptor, .{});
    try omitted.push(first.index, first.bytes, output.sink());
    try std.testing.expectError(error.IncompleteCarrier, omitted.finish());

    var corrupt = try allocator.dupe(u8, first.bytes);
    defer allocator.free(corrupt);
    corrupt[9] ^= 0x80;
    var tampered = try Assembler.init(plan.descriptor, .{});
    try std.testing.expectError(error.ChunkIntegrityFailure, tampered.push(first.index, corrupt, output.sink()));
}

test "descriptor tampering and abusive bounds are rejected" {
    const allocator = std.testing.allocator;
    const carrier = ([_]u8{0x5a} ** (64 * 1024))[0..];
    var plan = try split(allocator, carrier, test_chunking, .{});
    defer plan.deinit(allocator);
    var encoded = try plan.encodeDescriptor(allocator, .{});
    defer encoded.deinit(allocator);
    encoded.bytes[20] ^= 1;
    try std.testing.expectError(error.DescriptorIntegrityFailure, verifyDescriptor(encoded.bytes, encoded.id));
    try std.testing.expectError(error.ResourceLimitExceeded, decode(allocator, encoded.bytes, .{ .max_total_bytes = 1 }));

    var malformed = plan.descriptor;
    var records = try allocator.dupe(ChunkRecord, malformed.chunks);
    defer allocator.free(records);
    records[0].offset = 1;
    malformed.chunks = records;
    try std.testing.expectError(error.InvalidChunkLayout, validate(malformed, .{}));

    try std.testing.expectError(error.InvalidChunkSize, split(allocator, carrier, .{ .min_size = 1024, .avg_size = 2048, .max_size = 4096 }, .{}));
    try std.testing.expectError(error.InvalidChunkSize, split(allocator, carrier, .{ .min_size = 256 * 1024, .avg_size = 128 * 1024, .max_size = 512 * 1024 }, .{}));
}

test "logical carrier larger than sixty four mebibytes validates without large allocation" {
    const allocator = std.testing.allocator;
    const chunk_size: u32 = 1024 * 1024;
    const count: usize = 65;
    const total_length: u64 = count * chunk_size;
    const records = try allocator.alloc(ChunkRecord, count);
    defer allocator.free(records);
    var repeated = [_]u8{0x7c} ** 4096;
    const nominal_id = contentId("carrier-store-chunk-v1", &repeated);
    for (records, 0..) |*record, index| {
        record.* = .{ .offset = index * chunk_size, .length = chunk_size, .id = nominal_id };
    }
    const descriptor = Descriptor{
        .chunking = .{},
        .total_length = total_length,
        .root = .{ .bytes = [_]u8{0} ** 32 },
        .chunks = records,
    };
    try validate(descriptor, .{});
    var encoded = try encode(allocator, descriptor, .{});
    defer encoded.deinit(allocator);
    var decoded = try decode(allocator, encoded.bytes, .{});
    defer decoded.deinit(allocator);
    try std.testing.expectEqual(total_length, decoded.descriptor.total_length);
    try std.testing.expectEqual(count, decoded.descriptor.chunks.len);

    const fixed = Descriptor{
        .version = fixed_layout_version,
        .chunking = Chunking.fixed(chunk_size),
        .total_length = total_length,
        .root = .{ .bytes = [_]u8{0} ** 32 },
        .chunks = records,
    };
    try validate(fixed, .{});
    var fixed_encoded = try encode(allocator, fixed, .{});
    defer fixed_encoded.deinit(allocator);
    var fixed_decoded = try decode(allocator, fixed_encoded.bytes, .{});
    defer fixed_decoded.deinit(allocator);
    try std.testing.expectEqual(fixed_layout_version, fixed_decoded.descriptor.version);
    try std.testing.expectEqual(count, fixed_decoded.descriptor.chunks.len);
}

test "fixed layout descriptors remain readable and assemble" {
    const allocator = std.testing.allocator;
    const chunk_size: u32 = 64 * 1024;
    var carrier = try allocator.alloc(u8, 200_003);
    defer allocator.free(carrier);
    for (carrier, 0..) |*byte, index| byte.* = @truncate(index *% 71 +% 3);
    const count = (carrier.len - 1) / chunk_size + 1;
    const records = try allocator.alloc(ChunkRecord, count);
    defer allocator.free(records);
    for (records, 0..) |*record, index| {
        const offset = index * chunk_size;
        const bytes = carrier[offset..@min(carrier.len, offset + chunk_size)];
        record.* = .{ .offset = offset, .length = @intCast(bytes.len), .id = contentId("carrier-store-chunk-v1", bytes) };
    }
    const descriptor = Descriptor{
        .version = fixed_layout_version,
        .chunking = Chunking.fixed(chunk_size),
        .total_length = carrier.len,
        .root = rootId(carrier),
        .chunks = records,
    };
    var encoded = try encode(allocator, descriptor, .{});
    defer encoded.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 58 + count * 44), encoded.bytes.len);
    try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, encoded.bytes[magic.len..][0..2], .big));
    var decoded = try decode(allocator, encoded.bytes, .{});
    defer decoded.deinit(allocator);
    try std.testing.expectEqual(fixed_layout_version, decoded.descriptor.version);
    try std.testing.expectEqual(Chunking.fixed(chunk_size), decoded.descriptor.chunking);

    var output = ArraySink{ .allocator = allocator };
    defer output.bytes.deinit(allocator);
    var assembler = try Assembler.init(decoded.descriptor, .{});
    var iterator = ChunkIterator{ .carrier = carrier, .records = decoded.descriptor.chunks };
    while (iterator.next()) |chunk| try assembler.push(chunk.index, chunk.bytes, output.sink());
    _ = try assembler.finish();
    try std.testing.expectEqualSlices(u8, carrier, output.bytes.items);

    var shifted = try allocator.dupe(ChunkRecord, records);
    defer allocator.free(shifted);
    shifted[0].length -= 1;
    shifted[1].offset -= 1;
    shifted[1].length += 1;
    var invalid = descriptor;
    invalid.chunks = shifted;
    try std.testing.expectError(error.InvalidChunkLayout, validate(invalid, .{}));
}

test "content defined boundaries match the reference implementation" {
    const allocator = std.testing.allocator;
    const data = try allocator.alloc(u8, 4 * 1024 * 1024);
    defer allocator.free(data);
    var hasher = std.crypto.hash.Blake3.init(.{});
    hasher.update("superdetermine cdc boundary pin");
    hasher.final(data);
    var chunker = Chunker.init(data, .{});
    const expected = [_]usize{ 1240328, 1907079, 1046897 };
    for (expected) |length| try std.testing.expectEqual(length, chunker.next().?.length);
    try std.testing.expect(chunker.next() == null);
}

test "chunker covers input exactly and is deterministic" {
    const allocator = std.testing.allocator;
    const data = try allocator.alloc(u8, 5 * 1024 * 1024);
    defer allocator.free(data);
    var prng = std.Random.DefaultPrng.init(42);
    prng.random().bytes(data);
    var expected: usize = 0;
    var count: usize = 0;
    var first = Chunker.init(data, .{});
    while (first.next()) |boundary| {
        try std.testing.expectEqual(expected, boundary.offset);
        try std.testing.expect(boundary.length >= 256 * 1024 or expected + boundary.length == data.len);
        try std.testing.expect(boundary.length <= 4 * 1024 * 1024);
        expected += boundary.length;
        count += 1;
    }
    try std.testing.expectEqual(data.len, expected);
    try std.testing.expect(count > 1);
    var second = Chunker.init(data, .{});
    var third = Chunker.init(data, .{});
    while (second.next()) |a| {
        const b = third.next().?;
        try std.testing.expectEqual(a.offset, b.offset);
        try std.testing.expectEqual(a.length, b.length);
    }
    try std.testing.expect(third.next() == null);
}

test "small change to an encoded store keeps most chunk blobs" {
    const allocator = std.testing.allocator;
    const carrier = @import("carrier.zig");
    const object_count = 16;
    const object_size = 256 * 1024;
    const payload = try allocator.alloc(u8, object_count * object_size);
    defer allocator.free(payload);
    var prng = std.Random.DefaultPrng.init(7);
    prng.random().bytes(payload);
    var names: [object_count][9]u8 = undefined;
    var objects: [object_count]carrier.NativeObject = undefined;
    for (&objects, 0..) |*object, index| {
        const name = try std.fmt.bufPrint(&names[index], "object-{d:0>2}", .{index});
        object.* = carrier.NativeObject.create(name, "moment", payload[index * object_size ..][0..object_size]);
    }
    const before = try carrier.encode(allocator, .{
        .vcs = "fixture",
        .repository_id = "repo",
        .chunk_size = 1024 * 1024,
        .objects = &objects,
        .refs = &.{},
        .projection_mappings = &.{},
    }, .{});
    defer before.deinit(allocator);

    var changed: [object_count + 1]carrier.NativeObject = undefined;
    @memcpy(changed[0..8], objects[0..8]);
    changed[8] = carrier.NativeObject.create("object-07a", "moment", "one small appended change\n");
    @memcpy(changed[9..], objects[8..]);
    const after = try carrier.encode(allocator, .{
        .vcs = "fixture",
        .repository_id = "repo",
        .chunk_size = 1024 * 1024,
        .objects = &changed,
        .refs = &.{},
        .projection_mappings = &.{},
    }, .{});
    defer after.deinit(allocator);
    try std.testing.expect(after.bytes.len > before.bytes.len);

    var before_plan = try split(allocator, before.bytes, test_chunking, .{});
    defer before_plan.deinit(allocator);
    var after_plan = try split(allocator, after.bytes, test_chunking, .{});
    defer after_plan.deinit(allocator);
    var shared: usize = 0;
    for (after_plan.records) |record| {
        for (before_plan.records) |prior| {
            if (prior.id.eql(record.id)) {
                shared += 1;
                break;
            }
        }
    }
    try std.testing.expect(after_plan.records.len >= 16);
    try std.testing.expect(shared * 10 > after_plan.records.len * 9);
    try std.testing.expect(shared < after_plan.records.len);
}
