const std = @import("std");
const carrier = @import("carrier.zig");
const carrier_store = @import("carrier_store.zig");
const git = @import("git_transport.zig");

pub const carrier_chunking: carrier_store.Chunking = .{ .min_size = 64 * 1024, .avg_size = 128 * 1024, .max_size = 512 * 1024 };

pub const ProjectionKind = enum {
    file,
    symlink,
};

pub const ProjectionEntry = struct {
    path: []const u8,
    kind: ProjectionKind,
    executable: bool = false,
    data: []const u8,
};

pub const Signature = struct {
    name: []const u8,
    email: []const u8,
};

pub const Published = struct {
    commit: git.Oid,
    carrier_commit: git.Oid,
    carrier_root: carrier.ContentId,
};

pub const Fetched = struct {
    commit: git.Oid,
    carrier_commit: git.Oid,
    carrier_root: carrier.ContentId,
    carrier_bytes: []u8,

    pub fn deinit(self: Fetched, allocator: std.mem.Allocator) void {
        allocator.free(self.carrier_bytes);
    }
};

pub const FetchOptions = struct {
    known_carrier_commit: ?git.Oid = null,
    known_carrier_ancestors: []const git.Oid = &.{},
    known_carrier_bytes: ?[]const u8 = null,
    known_objects: []const git.Object = &.{},
};

pub const FetchOutcome = union(enum) {
    unchanged: Unchanged,
    fetched: Fetched,

    pub const Unchanged = struct {
        commit: git.Oid,
        carrier_commit: git.Oid,
    };

    pub fn deinit(self: FetchOutcome, allocator: std.mem.Allocator) void {
        switch (self) {
            .fetched => |fetched| fetched.deinit(allocator),
            .unchanged => {},
        }
    }
};

pub const LocalObjects = struct {
    allocator: std.mem.Allocator,
    map: std.AutoHashMap([20]u8, git.Object),

    pub fn init(allocator: std.mem.Allocator) LocalObjects {
        return .{ .allocator = allocator, .map = std.AutoHashMap([20]u8, git.Object).init(allocator) };
    }

    pub fn deinit(self: *LocalObjects) void {
        self.map.deinit();
        self.* = undefined;
    }

    pub fn add(self: *LocalObjects, object: git.Object) !void {
        try self.map.put(object.oid().bytes, object);
    }

    pub fn addCarrier(self: *LocalObjects, encoded_carrier: []const u8, git_limits: git.Limits) !void {
        var plan = carrier_store.split(self.allocator, encoded_carrier, carrier_chunking, carrierStoreLimits(git_limits)) catch return;
        defer plan.deinit(self.allocator);
        var iterator = plan.iterator();
        while (iterator.next()) |chunk| try self.add(.{ .kind = .blob, .data = chunk.bytes });
    }

    pub fn count(self: *const LocalObjects) usize {
        return self.map.count();
    }

    pub fn ids(self: *const LocalObjects, allocator: std.mem.Allocator) ![]git.Oid {
        const list = try allocator.alloc(git.Oid, self.map.count());
        var iterator = self.map.keyIterator();
        var index: usize = 0;
        while (iterator.next()) |key| : (index += 1) list[index] = .{ .bytes = key.* };
        std.mem.sort(git.Oid, list, {}, lessThanOid);
        return list;
    }

    pub fn find(self: *const LocalObjects, oid: git.Oid) ?git.Object {
        return self.map.get(oid.bytes);
    }

    pub fn bases(self: *LocalObjects) git.Bases {
        return .{ .context = self, .find_fn = findBase };
    }

    fn findBase(context: *anyopaque, oid: git.Oid) ?git.Object {
        const self: *LocalObjects = @ptrCast(@alignCast(context));
        return self.find(oid);
    }
};

fn lessThanOid(_: void, a: git.Oid, b: git.Oid) bool {
    return std.mem.order(u8, &a.bytes, &b.bytes) == .lt;
}

const Graph = struct {
    allocator: std.mem.Allocator,
    objects: std.ArrayList(git.Object) = .empty,
    allocations: std.ArrayList([]u8) = .empty,

    fn deinit(self: *Graph) void {
        for (self.allocations.items) |allocation| self.allocator.free(allocation);
        self.allocations.deinit(self.allocator);
        self.objects.deinit(self.allocator);
    }

    fn own(self: *Graph, bytes: []u8) ![]const u8 {
        try self.allocations.append(self.allocator, bytes);
        return bytes;
    }

    fn append(self: *Graph, object: git.Object) !git.Oid {
        const oid = object.oid();
        for (self.objects.items) |existing| if (git.Oid.eql(existing.oid(), oid)) return oid;
        try self.objects.append(self.allocator, object);
        return oid;
    }
};

pub fn publish(
    allocator: std.mem.Allocator,
    smart_http: git.SmartHttp,
    branch: []const u8,
    encoded_carrier: []const u8,
    carrier_root: carrier.ContentId,
    projection: []const ProjectionEntry,
    projection_message: []const u8,
    signature: Signature,
    timestamp: i64,
) !Published {
    try carrier.verifyEncoded(carrier_root, encoded_carrier, .{});
    try validateBranch(branch);
    try validateProjection(projection);
    try validateProjectionMessage(projection_message);
    try validateSignature(signature);

    var graph = Graph{ .allocator = allocator };
    defer graph.deinit();
    const tree = try buildTree(&graph, "", projection, &.{});
    const carrier_tree = try buildCarrierTree(&graph, encoded_carrier, carrier_root, smart_http.limits);

    const advertisement = try smart_http.discover(.receive_pack);
    defer advertisement.deinit();
    const ref_name = try std.fmt.allocPrint(allocator, "refs/heads/{s}", .{branch});
    defer allocator.free(ref_name);
    const old = advertisement.findRef(ref_name) orelse git.Oid.zero;
    const native_ref = try branchCarrierRef(allocator, branch);
    defer allocator.free(native_ref);
    const scoped_carrier = advertisement.findRef(native_ref);
    const legacy_carrier = advertisement.findRef("refs/apricot/native");
    const old_carrier = scoped_carrier orelse legacy_carrier orelse git.Oid.zero;
    const commit_data = try commitPayload(allocator, tree, if (git.Oid.eql(old, git.Oid.zero)) null else old, carrier_root, signature, timestamp, std.mem.trimEnd(u8, projection_message, "\r\n"));
    const owned_commit_data = try graph.own(commit_data);
    const commit = try graph.append(.{ .kind = .commit, .data = owned_commit_data });
    const carrier_commit_data = try commitPayload(allocator, carrier_tree, if (git.Oid.eql(old_carrier, git.Oid.zero)) null else old_carrier, carrier_root, signature, timestamp, "Apricot native carrier");
    const owned_carrier_commit_data = try graph.own(carrier_commit_data);
    const carrier_commit = try graph.append(.{ .kind = .commit, .data = owned_carrier_commit_data });

    const request = try git.buildReceivePackRequest(
        allocator,
        advertisement,
        &.{
            .{ .old = old, .new = commit, .name = ref_name },
            .{ .old = scoped_carrier orelse git.Oid.zero, .new = carrier_commit, .name = native_ref },
        },
        graph.objects.items,
        advertisement.hasCapability("atomic"),
        smart_http.limits,
    );
    defer allocator.free(request);
    const response = try smart_http.rpc(.receive_pack, request);
    try git.validateReceivePackReport(allocator, response.body, smart_http.limits);
    return .{ .commit = commit, .carrier_commit = carrier_commit, .carrier_root = carrier_root };
}

pub fn fetch(
    allocator: std.mem.Allocator,
    smart_http: git.SmartHttp,
    branch: []const u8,
) !Fetched {
    const outcome = try fetchWith(allocator, smart_http, branch, .{});
    return outcome.fetched;
}

pub fn fetchWith(
    allocator: std.mem.Allocator,
    smart_http: git.SmartHttp,
    branch: []const u8,
    options: FetchOptions,
) !FetchOutcome {
    try validateBranch(branch);
    const advertisement = try smart_http.discover(.upload_pack);
    defer advertisement.deinit();
    const ref_name = try std.fmt.allocPrint(allocator, "refs/heads/{s}", .{branch});
    defer allocator.free(ref_name);
    const commit = advertisement.findRef(ref_name) orelse return error.MissingBranch;
    const native_ref = try branchCarrierRef(allocator, branch);
    defer allocator.free(native_ref);
    const carrier_commit = advertisement.findRef(native_ref) orelse advertisement.findRef("refs/apricot/native") orelse return error.MissingCarrierRef;
    if (options.known_carrier_commit) |known| {
        if (git.Oid.eql(known, carrier_commit)) return .{ .unchanged = .{ .commit = commit, .carrier_commit = carrier_commit } };
    }

    var local = LocalObjects.init(allocator);
    defer local.deinit();
    if (options.known_carrier_bytes) |bytes| try local.addCarrier(bytes, smart_http.limits);
    for (options.known_objects) |object| try local.add(object);

    var commit_haves: std.ArrayList(git.Oid) = .empty;
    defer commit_haves.deinit(allocator);
    if (options.known_carrier_commit) |known| try commit_haves.append(allocator, known);
    for (options.known_carrier_ancestors) |ancestor| try commit_haves.append(allocator, ancestor);

    const fetched = negotiate(allocator, smart_http, advertisement, carrier_commit, commit_haves.items, &local) catch |err| switch (err) {
        error.MissingCarrierChunk, error.MissingCommit, error.MissingTree, error.MissingCarrierDescriptor, error.MissingCarrierDescriptorId, error.MissingCarrierRoot, error.MissingCarrierChunks, error.UnresolvedDeltaBase => blk: {
            if (commit_haves.items.len == 0) return err;
            break :blk try negotiate(allocator, smart_http, advertisement, carrier_commit, &.{}, &local);
        },
        else => return err,
    };
    return .{ .fetched = .{
        .commit = commit,
        .carrier_commit = carrier_commit,
        .carrier_root = fetched.root,
        .carrier_bytes = fetched.bytes,
    } };
}

fn negotiate(allocator: std.mem.Allocator, smart_http: git.SmartHttp, advertisement: git.Advertisement, carrier_commit: git.Oid, commit_haves: []const git.Oid, local: *LocalObjects) !Reconstructed {
    const blob_haves = try local.ids(allocator);
    defer allocator.free(blob_haves);
    const haves = try allocator.alloc(git.Oid, commit_haves.len + blob_haves.len);
    defer allocator.free(haves);
    @memcpy(haves[0..commit_haves.len], commit_haves);
    @memcpy(haves[commit_haves.len..], blob_haves);

    const request = try git.buildUploadPackRequest(allocator, advertisement, &.{carrier_commit}, haves, smart_http.limits);
    defer allocator.free(request);
    const response = try smart_http.rpc(.upload_pack, request);
    const side_band = advertisement.hasCapability("side-band-64k");
    const upload = try git.parseUploadPack(allocator, response.body, side_band, smart_http.limits);
    defer allocator.free(upload.pack);
    const decoded = try git.decodePackWith(allocator, upload.pack, smart_http.limits, local.bases());
    defer decoded.deinit();

    const carrier_commit_object = findObject(decoded.objects, carrier_commit, .commit) orelse return error.MissingCommit;
    const carrier_tree = try commitTree(carrier_commit_object.data);
    return reconstructCarrier(allocator, decoded.objects, carrier_tree, smart_http.limits, local);
}

pub fn defaultBranch(allocator: std.mem.Allocator, smart_http: git.SmartHttp) ![]u8 {
    const advertisement = try smart_http.discover(.upload_pack);
    defer advertisement.deinit();
    const prefix = "symref=HEAD:refs/heads/";
    for (advertisement.capabilities) |capability| {
        if (std.mem.startsWith(u8, capability, prefix) and capability.len > prefix.len) {
            const branch = capability[prefix.len..];
            try validateBranch(branch);
            return allocator.dupe(u8, branch);
        }
    }
    if (advertisement.findRef("HEAD")) |head| {
        for (advertisement.refs) |ref| {
            const branch_prefix = "refs/heads/";
            if (std.mem.startsWith(u8, ref.name, branch_prefix) and git.Oid.eql(ref.oid, head)) {
                const branch = ref.name[branch_prefix.len..];
                try validateBranch(branch);
                return allocator.dupe(u8, branch);
            }
        }
    }
    if (advertisement.findRef("refs/heads/main") != null) return allocator.dupe(u8, "main");
    if (advertisement.findRef("refs/heads/master") != null) return allocator.dupe(u8, "master");
    var only: ?[]const u8 = null;
    for (advertisement.refs) |ref| {
        const branch_prefix = "refs/heads/";
        if (!std.mem.startsWith(u8, ref.name, branch_prefix)) continue;
        if (only != null) return error.AmbiguousDefaultBranch;
        only = ref.name[branch_prefix.len..];
    }
    return allocator.dupe(u8, only orelse return error.MissingBranch);
}

pub fn branchCarrierRef(allocator: std.mem.Allocator, branch: []const u8) ![]u8 {
    try validateBranch(branch);
    return std.fmt.allocPrint(allocator, "refs/apricot/carriers/{s}", .{branch});
}

fn buildCarrierTree(graph: *Graph, encoded_carrier: []const u8, carrier_root: carrier.ContentId, git_limits: git.Limits) !git.Oid {
    const limits = carrierStoreLimits(git_limits);
    var plan = try carrier_store.split(graph.allocator, encoded_carrier, carrier_chunking, limits);
    defer plan.deinit(graph.allocator);
    const descriptor = try plan.encodeDescriptor(graph.allocator, limits);
    const descriptor_bytes = try graph.own(descriptor.bytes);

    var chunks_payload: std.ArrayList(u8) = .empty;
    errdefer chunks_payload.deinit(graph.allocator);
    var iterator = plan.iterator();
    while (iterator.next()) |chunk| {
        const oid = try graph.append(.{ .kind = .blob, .data = chunk.bytes });
        var name_buffer: [8]u8 = undefined;
        const name = try chunkName(chunk.index, &name_buffer);
        try appendTreeEntry(graph.allocator, &chunks_payload, "100644", name, oid);
    }
    const chunks_tree = try graph.append(.{ .kind = .tree, .data = try graph.own(try chunks_payload.toOwnedSlice(graph.allocator)) });

    var root_text_buffer: [65]u8 = undefined;
    const root_text = try graph.own(try graph.allocator.dupe(u8, try carrierRootText(carrier_root, &root_text_buffer)));
    var descriptor_id_buffer: [65]u8 = undefined;
    const descriptor_id_text = try graph.own(try graph.allocator.dupe(u8, try storeRootText(descriptor.id, &descriptor_id_buffer)));
    const descriptor_oid = try graph.append(.{ .kind = .blob, .data = descriptor_bytes });
    const descriptor_id_oid = try graph.append(.{ .kind = .blob, .data = descriptor_id_text });
    const root_oid = try graph.append(.{ .kind = .blob, .data = root_text });
    var root_payload: std.ArrayList(u8) = .empty;
    errdefer root_payload.deinit(graph.allocator);
    try appendTreeEntry(graph.allocator, &root_payload, "40000", "chunks", chunks_tree);
    try appendTreeEntry(graph.allocator, &root_payload, "100644", "descriptor", descriptor_oid);
    try appendTreeEntry(graph.allocator, &root_payload, "100644", "descriptor-id", descriptor_id_oid);
    try appendTreeEntry(graph.allocator, &root_payload, "100644", "root", root_oid);
    return graph.append(.{ .kind = .tree, .data = try graph.own(try root_payload.toOwnedSlice(graph.allocator)) });
}

const Reconstructed = struct {
    root: carrier.ContentId,
    bytes: []u8,
};

fn reconstructCarrier(allocator: std.mem.Allocator, objects: []const git.OwnedObject, tree: git.Oid, git_limits: git.Limits, local: ?*const LocalObjects) !Reconstructed {
    const limits = carrierStoreLimits(git_limits);
    const descriptor_blob = try treeChild(objects, tree, "descriptor", .blob);
    const descriptor_id_blob = try treeChild(objects, tree, "descriptor-id", .blob);
    const root_blob = try treeChild(objects, tree, "root", .blob);
    const chunks_tree = try treeChild(objects, tree, "chunks", .tree);
    const descriptor_object = findObject(objects, descriptor_blob, .blob) orelse return error.MissingCarrierDescriptor;
    const descriptor_id_object = findObject(objects, descriptor_id_blob, .blob) orelse return error.MissingCarrierDescriptorId;
    const root_object = findObject(objects, root_blob, .blob) orelse return error.MissingCarrierRoot;
    const descriptor_id = try parseStoreRoot(descriptor_id_object.data);
    try carrier_store.verifyDescriptor(descriptor_object.data, descriptor_id);
    var descriptor = try carrier_store.decode(allocator, descriptor_object.data, limits);
    defer descriptor.deinit(allocator);
    const expected_root = try parseCarrierRoot(root_object.data);

    var blobs = std.AutoHashMap([20]u8, []const u8).init(allocator);
    defer blobs.deinit();
    for (objects) |object| {
        if (object.kind != .blob) continue;
        const oid = (git.Object{ .kind = .blob, .data = object.data }).oid();
        try blobs.put(oid.bytes, object.data);
    }

    const chunks_object = findObject(objects, chunks_tree, .tree) orelse return error.MissingCarrierChunks;
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    try output.ensureTotalCapacity(allocator, std.math.cast(usize, descriptor.descriptor.total_length) orelse return error.ResourceLimitExceeded);
    var sink = CarrierSink{ .allocator = allocator, .bytes = &output };
    var assembler = try carrier_store.Assembler.init(descriptor.descriptor, limits);
    var offset: usize = 0;
    for (descriptor.descriptor.chunks, 0..) |_, index| {
        const entry = try nextTreeEntry(chunks_object.data, &offset);
        var expected_name_buffer: [8]u8 = undefined;
        const expected_name = try chunkName(@intCast(index), &expected_name_buffer);
        if (!std.mem.eql(u8, entry.mode, "100644") or !std.mem.eql(u8, entry.name, expected_name)) return error.InvalidCarrierChunkTree;
        const bytes = blobs.get(entry.oid.bytes) orelse blk: {
            const held = local orelse return error.MissingCarrierChunk;
            const object = held.find(entry.oid) orelse return error.MissingCarrierChunk;
            if (object.kind != .blob) return error.MissingCarrierChunk;
            break :blk object.data;
        };
        try assembler.push(@intCast(index), bytes, sink.sink());
    }
    if (offset != chunks_object.data.len) return error.InvalidCarrierChunkTree;
    _ = try assembler.finish();
    const result = try output.toOwnedSlice(allocator);
    try carrier.verifyEncoded(expected_root, result, .{});
    return .{ .root = expected_root, .bytes = result };
}

const CarrierSink = struct {
    allocator: std.mem.Allocator,
    bytes: *std.ArrayList(u8),

    fn sink(self: *CarrierSink) carrier_store.Sink {
        return .{ .context = self, .writeFn = write };
    }

    fn write(context: *anyopaque, bytes: []const u8) !void {
        const self: *CarrierSink = @ptrCast(@alignCast(context));
        try self.bytes.appendSlice(self.allocator, bytes);
    }
};

const TreeEntry = struct {
    mode: []const u8,
    name: []const u8,
    oid: git.Oid,
};

fn nextTreeEntry(data: []const u8, offset: *usize) !TreeEntry {
    if (offset.* >= data.len) return error.InvalidCarrierChunkTree;
    const space = std.mem.indexOfScalarPos(u8, data, offset.*, ' ') orelse return error.InvalidTree;
    const nul = std.mem.indexOfScalarPos(u8, data, space + 1, 0) orelse return error.InvalidTree;
    if (data.len - nul - 1 < 20) return error.InvalidTree;
    defer offset.* = nul + 21;
    return .{
        .mode = data[offset.*..space],
        .name = data[space + 1 .. nul],
        .oid = .{ .bytes = data[nul + 1 ..][0..20].* },
    };
}

fn appendTreeEntry(allocator: std.mem.Allocator, payload: *std.ArrayList(u8), mode: []const u8, name: []const u8, oid: git.Oid) !void {
    try payload.appendSlice(allocator, mode);
    try payload.append(allocator, ' ');
    try payload.appendSlice(allocator, name);
    try payload.append(allocator, 0);
    try payload.appendSlice(allocator, &oid.bytes);
}

fn chunkName(index: u32, buffer: *[8]u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "{d:0>8}", .{index}) catch return error.ResourceLimitExceeded;
}

fn carrierStoreLimits(git_limits: git.Limits) carrier_store.Limits {
    return .{
        .max_chunks = git_limits.max_objects,
        .max_total_bytes = git_limits.max_pack,
        .max_descriptor_bytes = @min(64 * 1024 * 1024, git_limits.max_object),
    };
}

fn buildTree(graph: *Graph, prefix: []const u8, projection: []const ProjectionEntry, metadata: []const ProjectionEntry) !git.Oid {
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(graph.allocator);
    try collectChildNames(graph.allocator, &names, prefix, projection);
    try collectChildNames(graph.allocator, &names, prefix, metadata);
    std.mem.sort([]const u8, names.items, {}, lessThanString);

    var payload: std.ArrayList(u8) = .empty;
    errdefer payload.deinit(graph.allocator);
    for (names.items) |name| {
        const full_path = if (prefix.len == 0)
            try graph.allocator.dupe(u8, name)
        else
            try std.fmt.allocPrint(graph.allocator, "{s}/{s}", .{ prefix, name });
        defer graph.allocator.free(full_path);
        const leaf = findEntry(full_path, projection) orelse findEntry(full_path, metadata);
        const child_oid = if (leaf) |entry|
            try graph.append(.{ .kind = .blob, .data = entry.data })
        else
            try buildTree(graph, full_path, projection, metadata);
        const mode = if (leaf) |entry| switch (entry.kind) {
            .symlink => "120000",
            .file => if (entry.executable) "100755" else "100644",
        } else "40000";
        try payload.appendSlice(graph.allocator, mode);
        try payload.append(graph.allocator, ' ');
        try payload.appendSlice(graph.allocator, name);
        try payload.append(graph.allocator, 0);
        try payload.appendSlice(graph.allocator, &child_oid.bytes);
    }
    const owned = try graph.own(try payload.toOwnedSlice(graph.allocator));
    return graph.append(.{ .kind = .tree, .data = owned });
}

fn collectChildNames(allocator: std.mem.Allocator, names: *std.ArrayList([]const u8), prefix: []const u8, entries: []const ProjectionEntry) !void {
    for (entries) |entry| {
        const remainder = if (prefix.len == 0) entry.path else blk: {
            if (!std.mem.startsWith(u8, entry.path, prefix) or entry.path.len <= prefix.len or entry.path[prefix.len] != '/') continue;
            break :blk entry.path[prefix.len + 1 ..];
        };
        const name = if (std.mem.indexOfScalar(u8, remainder, '/')) |slash| remainder[0..slash] else remainder;
        var present = false;
        for (names.items) |existing| if (std.mem.eql(u8, existing, name)) {
            present = true;
            break;
        };
        if (!present) try names.append(allocator, name);
    }
}

fn findEntry(path: []const u8, entries: []const ProjectionEntry) ?ProjectionEntry {
    for (entries) |entry| if (std.mem.eql(u8, path, entry.path)) return entry;
    return null;
}

fn validateProjection(entries: []const ProjectionEntry) !void {
    for (entries, 0..) |entry, index| {
        if (!validPath(entry.path)) return error.InvalidProjectionPath;
        for (entries[0..index]) |earlier| {
            if (std.mem.eql(u8, earlier.path, entry.path)) return error.DuplicateProjectionPath;
            if (isParent(earlier.path, entry.path) or isParent(entry.path, earlier.path)) return error.ProjectionPathConflict;
        }
    }
}

fn validPath(path: []const u8) bool {
    if (path.len == 0 or std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, 0) != null) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    return true;
}

fn isParent(parent: []const u8, child: []const u8) bool {
    return child.len > parent.len and std.mem.startsWith(u8, child, parent) and child[parent.len] == '/';
}

fn validateBranch(branch: []const u8) !void {
    if (branch.len == 0 or branch.len > 255 or std.mem.indexOfAny(u8, branch, "\x00\r\n ~^:?*[\\") != null or std.mem.indexOf(u8, branch, "..") != null) return error.InvalidBranch;
}

fn validateSignature(signature: Signature) !void {
    if (signature.name.len == 0 or signature.email.len == 0) return error.InvalidSignature;
    if (std.mem.indexOfAny(u8, signature.name, "\x00\r\n<>") != null) return error.InvalidSignature;
    if (std.mem.indexOfAny(u8, signature.email, "\x00\r\n<> ") != null) return error.InvalidSignature;
}

fn validateProjectionMessage(message: []const u8) !void {
    if (std.mem.trimEnd(u8, message, "\r\n").len == 0 or std.mem.indexOfScalar(u8, message, 0) != null) return error.InvalidProjectionMessage;
}

fn commitPayload(allocator: std.mem.Allocator, tree: git.Oid, parent: ?git.Oid, root: carrier.ContentId, signature: Signature, timestamp: i64, subject: []const u8) ![]u8 {
    var tree_hex: [40]u8 = undefined;
    var parent_hex: [40]u8 = undefined;
    var root_hex: [64]u8 = undefined;
    const root_text = std.fmt.bufPrint(&root_hex, "{x}", .{root.bytes}) catch unreachable;
    if (parent) |parent_oid| {
        return std.fmt.allocPrint(
            allocator,
            "tree {s}\nparent {s}\nauthor {s} <{s}> {d} +0000\ncommitter {s} <{s}> {d} +0000\n\n{s}\n\nCarrier-Root: {s}\n",
            .{ tree.format(&tree_hex), parent_oid.format(&parent_hex), signature.name, signature.email, timestamp, signature.name, signature.email, timestamp, subject, root_text },
        );
    }
    return std.fmt.allocPrint(
        allocator,
        "tree {s}\nauthor {s} <{s}> {d} +0000\ncommitter {s} <{s}> {d} +0000\n\n{s}\n\nCarrier-Root: {s}\n",
        .{ tree.format(&tree_hex), signature.name, signature.email, timestamp, signature.name, signature.email, timestamp, subject, root_text },
    );
}

fn carrierRootText(root: carrier.ContentId, buffer: *[65]u8) ![]const u8 {
    const text = std.fmt.bufPrint(buffer[0..64], "{x}", .{root.bytes}) catch return error.InvalidCarrierRoot;
    buffer[64] = '\n';
    return buffer[0 .. text.len + 1];
}

fn storeRootText(root: carrier_store.ContentId, buffer: *[65]u8) ![]const u8 {
    const text = std.fmt.bufPrint(buffer[0..64], "{x}", .{root.bytes}) catch return error.InvalidCarrierStoreRoot;
    buffer[64] = '\n';
    return buffer[0 .. text.len + 1];
}

fn parseCarrierRoot(data: []const u8) !carrier.ContentId {
    const text = std.mem.trim(u8, data, " \t\r\n");
    if (text.len != 64) return error.InvalidCarrierRoot;
    var bytes: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&bytes, text) catch return error.InvalidCarrierRoot;
    return .{ .bytes = bytes };
}

fn parseStoreRoot(data: []const u8) !carrier_store.ContentId {
    const text = std.mem.trim(u8, data, " \t\r\n");
    if (text.len != 64) return error.InvalidCarrierStoreRoot;
    var bytes: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&bytes, text) catch return error.InvalidCarrierStoreRoot;
    return .{ .bytes = bytes };
}

fn findObject(objects: []const git.OwnedObject, oid: git.Oid, kind: git.ObjectType) ?git.OwnedObject {
    for (objects) |object| {
        if (object.kind == kind and git.Oid.eql((git.Object{ .kind = object.kind, .data = object.data }).oid(), oid)) return object;
    }
    return null;
}

fn commitTree(data: []const u8) !git.Oid {
    if (!std.mem.startsWith(u8, data, "tree ") or data.len < 45 or data[45] != '\n') return error.InvalidCommit;
    return git.Oid.fromHex(data[5..45]);
}

fn treeChild(objects: []const git.OwnedObject, tree_oid: git.Oid, name: []const u8, kind: git.ObjectType) !git.Oid {
    const tree = findObject(objects, tree_oid, .tree) orelse return error.MissingTree;
    var offset: usize = 0;
    while (offset < tree.data.len) {
        const space = std.mem.indexOfScalarPos(u8, tree.data, offset, ' ') orelse return error.InvalidTree;
        const nul = std.mem.indexOfScalarPos(u8, tree.data, space + 1, 0) orelse return error.InvalidTree;
        if (tree.data.len - nul - 1 < 20) return error.InvalidTree;
        const mode = tree.data[offset..space];
        const child_name = tree.data[space + 1 .. nul];
        const oid = git.Oid{ .bytes = tree.data[nul + 1 ..][0..20].* };
        if (std.mem.eql(u8, child_name, name)) {
            const actual_kind: git.ObjectType = if (std.mem.eql(u8, mode, "40000")) .tree else .blob;
            if (actual_kind != kind) return error.InvalidTree;
            return oid;
        }
        offset = nul + 21;
    }
    return error.MissingTreeEntry;
}

fn lessThanString(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.order(u8, left, right) == .lt;
}

test "commit payload uses the supplied signature for author and committer" {
    const allocator = std.testing.allocator;
    const tree = try git.Oid.fromHex("1111111111111111111111111111111111111111");
    const parent = try git.Oid.fromHex("2222222222222222222222222222222222222222");
    const root = carrier.ContentId{ .bytes = [_]u8{0x33} ** 32 };
    const payload = try commitPayload(allocator, tree, parent, root, .{ .name = "Native User", .email = "native@example.com" }, 123, "Projection");
    defer allocator.free(payload);
    try std.testing.expect(std.mem.indexOf(u8, payload, "author Native User <native@example.com> 123 +0000\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "committer Native User <native@example.com> 123 +0000\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\n\nProjection\n\nCarrier-Root:") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "Apricot <apricot@localhost>") == null);
}

test "projection messages reject empty values and null bytes" {
    try std.testing.expectError(error.InvalidProjectionMessage, validateProjectionMessage(""));
    try std.testing.expectError(error.InvalidProjectionMessage, validateProjectionMessage("\r\n"));
    try std.testing.expectError(error.InvalidProjectionMessage, validateProjectionMessage("release\x00message"));
}

test "commit signatures reject injection and incomplete identities" {
    try std.testing.expectError(error.InvalidSignature, validateSignature(.{ .name = "", .email = "native@example.com" }));
    try std.testing.expectError(error.InvalidSignature, validateSignature(.{ .name = "Native\nUser", .email = "native@example.com" }));
    try std.testing.expectError(error.InvalidSignature, validateSignature(.{ .name = "Native User", .email = "native @example.com" }));
}

test "native carrier references are branch scoped" {
    const main_ref = try branchCarrierRef(std.testing.allocator, "main");
    defer std.testing.allocator.free(main_ref);
    const topic_ref = try branchCarrierRef(std.testing.allocator, "topic/native");
    defer std.testing.allocator.free(topic_ref);
    try std.testing.expectEqualStrings("refs/apricot/carriers/main", main_ref);
    try std.testing.expectEqualStrings("refs/apricot/carriers/topic/native", topic_ref);
    try std.testing.expectError(error.InvalidBranch, branchCarrierRef(std.testing.allocator, "bad..branch"));
}

test "exact multichunk carrier stays outside the projection tree and reconstructs" {
    const allocator = std.testing.allocator;
    const native = try allocator.alloc(u8, carrier_chunking.max_size * 2 + 137);
    defer allocator.free(native);
    for (native, 0..) |*byte, index| byte.* = @truncate(index *% 193 +% 29);
    const objects = [_]carrier.NativeObject{carrier.NativeObject.create("root", "opaque", native)};
    const refs = [_]carrier.NativeRef{.{ .name = "main", .target_native_id = "root" }};
    const manifest = carrier.Manifest{
        .vcs = "fixture",
        .repository_id = "repo",
        .chunk_size = 1024,
        .objects = &objects,
        .refs = &refs,
        .projection_mappings = &.{},
    };
    const encoded = try carrier.encode(allocator, manifest, .{});
    defer encoded.deinit(allocator);
    var graph = Graph{ .allocator = allocator };
    defer graph.deinit();
    const projection = [_]ProjectionEntry{
        .{ .path = "src/main.zig", .kind = .file, .executable = false, .data = "pub fn main() void {}" },
        .{ .path = "run", .kind = .file, .executable = true, .data = "#!/bin/sh\n" },
    };
    const tree = try buildTree(&graph, "", &projection, &.{});
    const carrier_tree = try buildCarrierTree(&graph, encoded.bytes, encoded.root, .{});
    var owned: std.ArrayList(git.OwnedObject) = .empty;
    defer {
        for (owned.items) |object| object.deinit(allocator);
        owned.deinit(allocator);
    }
    for (graph.objects.items) |object| try owned.append(allocator, .{ .kind = object.kind, .data = try allocator.dupe(u8, object.data) });
    try std.testing.expectError(error.MissingTreeEntry, treeChild(owned.items, tree, ".apricot", .tree));
    try std.testing.expectError(error.MissingTreeEntry, treeChild(owned.items, carrier_tree, "carrier", .blob));
    const chunks_tree = try treeChild(owned.items, carrier_tree, "chunks", .tree);
    const chunks_object = findObject(owned.items, chunks_tree, .tree).?;
    var offset: usize = 0;
    var count: usize = 0;
    while (offset < chunks_object.data.len) : (count += 1) _ = try nextTreeEntry(chunks_object.data, &offset);
    try std.testing.expect(count >= 3);
    const fetched = try reconstructCarrier(allocator, owned.items, carrier_tree, .{}, null);
    defer allocator.free(fetched.bytes);
    try std.testing.expect(fetched.root.eql(encoded.root));
    try std.testing.expectEqualSlices(u8, encoded.bytes, fetched.bytes);
}

test "missing carrier chunk is rejected" {
    const allocator = std.testing.allocator;
    const native = try allocator.alloc(u8, carrier_chunking.max_size + 1);
    defer allocator.free(native);
    @memset(native, 0xa5);
    const objects = [_]carrier.NativeObject{carrier.NativeObject.create("root", "opaque", native)};
    const refs = [_]carrier.NativeRef{.{ .name = "main", .target_native_id = "root" }};
    const manifest = carrier.Manifest{
        .vcs = "fixture",
        .repository_id = "repo",
        .chunk_size = 1024,
        .objects = &objects,
        .refs = &refs,
        .projection_mappings = &.{},
    };
    const encoded = try carrier.encode(allocator, manifest, .{});
    defer encoded.deinit(allocator);
    var graph = Graph{ .allocator = allocator };
    defer graph.deinit();
    const carrier_tree = try buildCarrierTree(&graph, encoded.bytes, encoded.root, .{});
    var owned: std.ArrayList(git.OwnedObject) = .empty;
    defer {
        for (owned.items) |object| object.deinit(allocator);
        owned.deinit(allocator);
    }
    for (graph.objects.items) |object| try owned.append(allocator, .{ .kind = object.kind, .data = try allocator.dupe(u8, object.data) });
    const chunks_tree = try treeChild(owned.items, carrier_tree, "chunks", .tree);
    const chunks_object = findObject(owned.items, chunks_tree, .tree).?;
    var offset: usize = 0;
    const first = try nextTreeEntry(chunks_object.data, &offset);
    for (owned.items, 0..) |object, index| {
        if (object.kind == .blob and git.Oid.eql((git.Object{ .kind = .blob, .data = object.data }).oid(), first.oid)) {
            var removed = owned.orderedRemove(index);
            removed.deinit(allocator);
            break;
        }
    }
    try std.testing.expectError(error.MissingCarrierChunk, reconstructCarrier(allocator, owned.items, carrier_tree, .{}, null));
}

const FakeForge = struct {
    allocator: std.mem.Allocator,
    objects: []const git.Object,
    commit: git.Oid,
    carrier_commit: git.Oid,
    responses: std.ArrayList([]u8) = .empty,
    honours_blob_haves: bool = true,
    downloaded: usize = 0,
    haves_seen: usize = 0,
    objects_sent: usize = 0,
    requests_served: usize = 0,

    fn deinit(self: *FakeForge) void {
        for (self.responses.items) |response| self.allocator.free(response);
        self.responses.deinit(self.allocator);
    }

    fn http(self: *FakeForge) git.Http {
        return .{ .context = self, .request_fn = request };
    }

    fn smart(self: *FakeForge) git.SmartHttp {
        return .{ .allocator = self.allocator, .http = self.http(), .base_url = "http://forge.test/repo.git" };
    }

    fn findObject(self: *FakeForge, oid: git.Oid) ?git.Object {
        for (self.objects) |object| if (object.oid().eql(oid)) return object;
        return null;
    }

    fn markReachable(self: *FakeForge, oid: git.Oid, excluded: *std.AutoHashMap([20]u8, void)) !void {
        if (excluded.contains(oid.bytes)) return;
        const object = self.findObject(oid) orelse return;
        try excluded.put(oid.bytes, {});
        switch (object.kind) {
            .commit => {
                var lines = std.mem.splitScalar(u8, object.data, '\n');
                while (lines.next()) |line| {
                    if (line.len == 0) break;
                    if (std.mem.startsWith(u8, line, "tree ") or std.mem.startsWith(u8, line, "parent ")) {
                        const hex = line[line.len - 40 ..];
                        try self.markReachable(try git.Oid.fromHex(hex), excluded);
                    }
                }
            },
            .tree => {
                var offset: usize = 0;
                while (offset < object.data.len) {
                    const entry = try nextTreeEntry(object.data, &offset);
                    try self.markReachable(entry.oid, excluded);
                }
            },
            else => {},
        }
    }

    fn request(context: *anyopaque, http_request: git.HttpRequest) anyerror!git.HttpResponse {
        const self: *FakeForge = @ptrCast(@alignCast(context));
        const allocator = self.allocator;
        var body: std.ArrayList(u8) = .empty;
        errdefer body.deinit(allocator);
        if (http_request.method == .get) {
            var commit_hex: [40]u8 = undefined;
            var carrier_hex: [40]u8 = undefined;
            var line: [160]u8 = undefined;
            try git.appendPkt(&body, allocator, "# service=git-upload-pack\n", .{});
            try git.appendFlush(&body, allocator);
            try git.appendPkt(&body, allocator, try std.fmt.bufPrint(&line, "{s} refs/heads/main\x00side-band-64k no-progress\n", .{self.commit.format(&commit_hex)}), .{});
            try git.appendPkt(&body, allocator, try std.fmt.bufPrint(&line, "{s} refs/apricot/carriers/main\n", .{self.carrier_commit.format(&carrier_hex)}), .{});
            try git.appendFlush(&body, allocator);
            const owned = try body.toOwnedSlice(allocator);
            try self.responses.append(allocator, owned);
            return .{ .status = 200, .content_type = "application/x-git-upload-pack-advertisement", .body = owned };
        }
        var haves: std.ArrayList(git.Oid) = .empty;
        defer haves.deinit(allocator);
        var iterator = git.PktIterator{ .input = http_request.body, .limits = .{} };
        while (try iterator.next()) |pkt| {
            if (pkt.kind != .data) continue;
            if (std.mem.startsWith(u8, pkt.data, "have ")) try haves.append(allocator, try git.Oid.fromHex(pkt.data[5..45]));
        }
        self.haves_seen += haves.items.len;
        self.requests_served += 1;
        var excluded = std.AutoHashMap([20]u8, void).init(allocator);
        defer excluded.deinit();
        for (haves.items) |have| {
            const held = self.findObject(have) orelse continue;
            if (held.kind == .commit) {
                try self.markReachable(have, &excluded);
            } else if (self.honours_blob_haves) {
                try excluded.put(have.bytes, {});
            }
        }
        var selected: std.ArrayList(git.Object) = .empty;
        defer selected.deinit(allocator);
        for (self.objects) |object| {
            if (!excluded.contains(object.oid().bytes)) try selected.append(allocator, object);
        }
        self.objects_sent = selected.items.len;
        const pack = try git.encodePack(allocator, selected.items, .{});
        defer allocator.free(pack);
        try git.appendPkt(&body, allocator, if (haves.items.len == 0) "NAK\n" else "ACK 0000000000000000000000000000000000000000\n", .{});
        var offset: usize = 0;
        while (offset < pack.len) {
            const count = @min(pack.len - offset, 65000);
            var payload: std.ArrayList(u8) = .empty;
            defer payload.deinit(allocator);
            try payload.append(allocator, 1);
            try payload.appendSlice(allocator, pack[offset..][0..count]);
            try git.appendPkt(&body, allocator, payload.items, .{});
            offset += count;
        }
        try git.appendFlush(&body, allocator);
        const owned = try body.toOwnedSlice(allocator);
        try self.responses.append(allocator, owned);
        self.downloaded += owned.len;
        return .{ .status = 200, .content_type = "application/x-git-upload-pack-result", .body = owned };
    }
};

fn encodeFixtureCarrier(allocator: std.mem.Allocator, payload: []const u8, extra: ?carrier.NativeObject) !carrier.EncodedManifest {
    var objects: [3]carrier.NativeObject = undefined;
    objects[0] = carrier.NativeObject.create("a-object", "opaque", payload[0 .. payload.len / 2]);
    var count: usize = 1;
    if (extra) |object| {
        objects[count] = object;
        count += 1;
    }
    objects[count] = carrier.NativeObject.create("z-object", "opaque", payload[payload.len / 2 ..]);
    count += 1;
    return carrier.encode(allocator, .{
        .vcs = "fixture",
        .repository_id = "repo",
        .chunk_size = 1024 * 1024,
        .objects = objects[0..count],
        .refs = &.{},
        .projection_mappings = &.{},
    }, .{});
}

fn appendCarrierCommit(graph: *Graph, encoded: carrier.EncodedManifest, parent: ?git.Oid) !git.Oid {
    const carrier_tree = try buildCarrierTree(graph, encoded.bytes, encoded.root, .{});
    const payload = try commitPayload(graph.allocator, carrier_tree, parent, encoded.root, .{ .name = "Fixture", .email = "fixture@example.com" }, 1_700_000_000, "Apricot native carrier");
    return graph.append(.{ .kind = .commit, .data = try graph.own(payload) });
}

test "fetch negotiates with held chunks and short circuits an unchanged carrier" {
    const allocator = std.testing.allocator;
    const payload = try allocator.alloc(u8, 3 * 1024 * 1024);
    defer allocator.free(payload);
    var prng = std.Random.DefaultPrng.init(11);
    prng.random().bytes(payload);
    const first = try encodeFixtureCarrier(allocator, payload, null);
    defer first.deinit(allocator);
    const second = try encodeFixtureCarrier(allocator, payload, carrier.NativeObject.create("m-object", "opaque", "one small change\n"));
    defer second.deinit(allocator);

    var graph = Graph{ .allocator = allocator };
    defer graph.deinit();
    const first_commit = try appendCarrierCommit(&graph, first, null);
    const second_commit = try appendCarrierCommit(&graph, second, first_commit);
    const projection_commit = try graph.append(.{ .kind = .blob, .data = "projection stand-in" });

    var forge = FakeForge{ .allocator = allocator, .objects = graph.objects.items, .commit = projection_commit, .carrier_commit = first_commit };
    defer forge.deinit();
    const cold = try fetchWith(allocator, forge.smart(), "main", .{});
    defer cold.deinit(allocator);
    try std.testing.expectEqualSlices(u8, first.bytes, cold.fetched.carrier_bytes);
    try std.testing.expect(cold.fetched.carrier_commit.eql(first_commit));
    try std.testing.expectEqual(@as(usize, 0), forge.haves_seen);
    const all_objects = graph.objects.items.len;
    try std.testing.expectEqual(all_objects, forge.objects_sent);
    const cold_bytes = forge.downloaded;

    const unchanged = try fetchWith(allocator, forge.smart(), "main", .{ .known_carrier_commit = first_commit, .known_carrier_bytes = first.bytes });
    defer unchanged.deinit(allocator);
    try std.testing.expect(unchanged == .unchanged);
    try std.testing.expect(unchanged.unchanged.carrier_commit.eql(first_commit));
    try std.testing.expectEqual(cold_bytes, forge.downloaded);

    forge.carrier_commit = second_commit;
    forge.downloaded = 0;
    const warm = try fetchWith(allocator, forge.smart(), "main", .{ .known_carrier_commit = first_commit, .known_carrier_bytes = first.bytes });
    defer warm.deinit(allocator);
    try std.testing.expectEqualSlices(u8, second.bytes, warm.fetched.carrier_bytes);
    try std.testing.expect(warm.fetched.carrier_root.eql(second.root));
    try std.testing.expect(warm.fetched.carrier_commit.eql(second_commit));
    try std.testing.expect(forge.haves_seen > 0);
    try std.testing.expect(forge.objects_sent * 2 < all_objects);
    try std.testing.expect(forge.downloaded * 5 < cold_bytes);

    forge.downloaded = 0;
    const stale = try fetchWith(allocator, forge.smart(), "main", .{ .known_carrier_commit = first_commit });
    defer stale.deinit(allocator);
    try std.testing.expectEqualSlices(u8, second.bytes, stale.fetched.carrier_bytes);
    try std.testing.expect(stale.fetched.carrier_commit.eql(second_commit));
}

test "fetch relies on the previous carrier commit when the forge ignores blob haves" {
    const allocator = std.testing.allocator;
    const payload = try allocator.alloc(u8, 3 * 1024 * 1024);
    defer allocator.free(payload);
    var prng = std.Random.DefaultPrng.init(23);
    prng.random().bytes(payload);
    const first = try encodeFixtureCarrier(allocator, payload, null);
    defer first.deinit(allocator);
    const second = try encodeFixtureCarrier(allocator, payload, carrier.NativeObject.create("m-object", "opaque", "one small change\n"));
    defer second.deinit(allocator);

    var graph = Graph{ .allocator = allocator };
    defer graph.deinit();
    const first_commit = try appendCarrierCommit(&graph, first, null);
    const second_commit = try appendCarrierCommit(&graph, second, first_commit);
    const projection_commit = try graph.append(.{ .kind = .blob, .data = "projection stand-in" });
    const all_objects = graph.objects.items.len;

    var forge = FakeForge{ .allocator = allocator, .objects = graph.objects.items, .commit = projection_commit, .carrier_commit = second_commit, .honours_blob_haves = false };
    defer forge.deinit();

    const blobs_only = try fetchWith(allocator, forge.smart(), "main", .{ .known_carrier_bytes = first.bytes });
    defer blobs_only.deinit(allocator);
    try std.testing.expectEqualSlices(u8, second.bytes, blobs_only.fetched.carrier_bytes);
    try std.testing.expectEqual(all_objects, forge.objects_sent);
    const ignored_bytes = forge.downloaded;

    forge.downloaded = 0;
    forge.requests_served = 0;
    const warm = try fetchWith(allocator, forge.smart(), "main", .{ .known_carrier_commit = first_commit, .known_carrier_bytes = first.bytes });
    defer warm.deinit(allocator);
    try std.testing.expectEqualSlices(u8, second.bytes, warm.fetched.carrier_bytes);
    try std.testing.expect(warm.fetched.carrier_root.eql(second.root));
    try std.testing.expectEqual(@as(usize, 1), forge.requests_served);
    try std.testing.expect(forge.objects_sent * 2 < all_objects);
    try std.testing.expect(forge.downloaded * 5 < ignored_bytes);

    forge.downloaded = 0;
    forge.requests_served = 0;
    const without_bytes = try fetchWith(allocator, forge.smart(), "main", .{ .known_carrier_commit = first_commit });
    defer without_bytes.deinit(allocator);
    try std.testing.expectEqualSlices(u8, second.bytes, without_bytes.fetched.carrier_bytes);
    try std.testing.expectEqual(@as(usize, 2), forge.requests_served);
    try std.testing.expectEqual(all_objects, forge.objects_sent);
}
