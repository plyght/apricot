const std = @import("std");
const contract = @import("adapter.zig");

pub const pair_file = "gitbranches";
pub const stamp_file = "gitfacade";

pub const evidence_media_type = "text/plain";

pub const OperationKind = struct {
    pub const branch_advance = "git-branch-advance";
    pub const head_move = "git-head-move";
    pub const stash = "git-stash";
};

pub const Strategy = struct {
    pub const import = "import";
    pub const fast_forward = "fast-forward";
    pub const in_step = "in-step";
    pub const follow = "follow";
    pub const objects = "objects";
};

pub const Reason = struct {
    pub const native_ahead = "native-ahead";
    pub const diverged = "diverged";
    pub const known = "known";
    pub const unsupported = "unsupported";
};

pub const RefNamespace = struct {
    pub const heads = "heads";
    pub const head = "head";
    pub const mirror = "git-mirror";
};

pub const head_ref_name = "HEAD";
pub const native_branch_scheme = "native-branch";
pub const git_commit_scheme = "git-sha1";

pub fn evidenceField(evidence: []const u8, key: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, evidence, '\n');
    while (lines.next()) |line| {
        if (line.len <= key.len or line[key.len] != '=') continue;
        if (std.mem.eql(u8, line[0..key.len], key)) return line[key.len + 1 ..];
    }
    return null;
}

pub const Absorbed = struct {
    branches: usize = 0,
    diverged: usize = 0,
    refused: usize = 0,
    stashes: usize = 0,
    followed: bool = false,
    branch_buf: [256]u8 = undefined,
    branch_len: usize = 0,
    head_buf: [256]u8 = undefined,
    head_len: usize = 0,

    pub fn branch(self: *const Absorbed) []const u8 {
        return self.branch_buf[0..self.branch_len];
    }

    pub fn head(self: *const Absorbed) []const u8 {
        return self.head_buf[0..self.head_len];
    }

    pub fn any(self: *const Absorbed) bool {
        return self.branches != 0 or self.followed or self.stashes != 0;
    }
};

pub const GitRef = struct {
    name: []u8,
    tip: []u8,
};

pub const GitRefs = struct {
    allocator: std.mem.Allocator,
    head: ?[]u8 = null,
    stash: ?[]u8 = null,
    branches: []GitRef = &.{},

    pub fn deinit(self: *GitRefs) void {
        if (self.head) |h| self.allocator.free(h);
        if (self.stash) |s| self.allocator.free(s);
        for (self.branches) |b| {
            self.allocator.free(b.name);
            self.allocator.free(b.tip);
        }
        self.allocator.free(self.branches);
    }

    pub fn tip(self: *const GitRefs, name: []const u8) ?[]const u8 {
        for (self.branches) |b| if (std.mem.eql(u8, b.name, name)) return b.tip;
        return null;
    }

    pub fn hasBranch(self: *const GitRefs, name: []const u8) bool {
        return self.tip(name) != null;
    }
};

pub const GitDirs = struct {
    io: std.Io,
    head_dir: std.Io.Dir,
    refs_dir: std.Io.Dir,
    shared: bool,

    pub fn close(self: *GitDirs) void {
        if (self.shared) self.refs_dir.close(self.io);
        self.head_dir.close(self.io);
    }
};

pub fn openGitDirs(allocator: std.mem.Allocator, io: std.Io, work_dir: std.Io.Dir) !GitDirs {
    if (work_dir.openDir(io, ".git", .{ .iterate = true })) |dir| {
        return .{ .io = io, .head_dir = dir, .refs_dir = dir, .shared = false };
    } else |_| {}
    const pointer = try work_dir.readFileAlloc(io, ".git", allocator, .limited(4096));
    defer allocator.free(pointer);
    const line = std.mem.trim(u8, pointer, " \t\r\n");
    const prefix = "gitdir: ";
    if (!std.mem.startsWith(u8, line, prefix)) return error.NotAGitRepository;
    const target = line[prefix.len..];
    var head_dir = if (std.fs.path.isAbsolute(target))
        try std.Io.Dir.openDirAbsolute(io, target, .{ .iterate = true })
    else
        try work_dir.openDir(io, target, .{ .iterate = true });
    errdefer head_dir.close(io);
    const common = head_dir.readFileAlloc(io, "commondir", allocator, .limited(4096)) catch
        return .{ .io = io, .head_dir = head_dir, .refs_dir = head_dir, .shared = false };
    defer allocator.free(common);
    const common_line = std.mem.trim(u8, common, " \t\r\n");
    const refs_dir = if (std.fs.path.isAbsolute(common_line))
        try std.Io.Dir.openDirAbsolute(io, common_line, .{ .iterate = true })
    else
        try head_dir.openDir(io, common_line, .{ .iterate = true });
    return .{ .io = io, .head_dir = head_dir, .refs_dir = refs_dir, .shared = true };
}

fn isHex(s: []const u8) bool {
    if (s.len != 40 and s.len != 64) return false;
    for (s) |ch| {
        if (!std.ascii.isHex(ch)) return false;
    }
    return true;
}

fn putBranch(allocator: std.mem.Allocator, list: *std.ArrayList(GitRef), name: []const u8, tip: []const u8) !void {
    for (list.items) |existing| if (std.mem.eql(u8, existing.name, name)) return;
    const owned_name = try allocator.dupe(u8, name);
    errdefer allocator.free(owned_name);
    const owned_tip = try allocator.dupe(u8, tip);
    errdefer allocator.free(owned_tip);
    try list.append(allocator, .{ .name = owned_name, .tip = owned_tip });
}

fn lessThanRef(_: void, a: GitRef, b: GitRef) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

pub fn readGitRefs(allocator: std.mem.Allocator, io: std.Io, work_dir: std.Io.Dir) !GitRefs {
    var dirs = try openGitDirs(allocator, io, work_dir);
    defer dirs.close();

    var refs = GitRefs{ .allocator = allocator };
    errdefer refs.deinit();

    if (dirs.head_dir.readFileAlloc(io, "HEAD", allocator, .limited(4096))) |head| {
        defer allocator.free(head);
        const line = std.mem.trim(u8, head, " \t\r\n");
        const prefix = "ref: refs/heads/";
        if (std.mem.startsWith(u8, line, prefix)) refs.head = try allocator.dupe(u8, line[prefix.len..]);
    } else |_| {}

    var list: std.ArrayList(GitRef) = .empty;
    errdefer {
        for (list.items) |b| {
            allocator.free(b.name);
            allocator.free(b.tip);
        }
        list.deinit(allocator);
    }

    if (dirs.refs_dir.openDir(io, "refs/heads", .{ .iterate = true })) |heads_const| {
        var heads = heads_const;
        defer heads.close(io);
        var walker = try heads.walkSelectively(allocator);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            switch (entry.kind) {
                .directory => walker.enter(io, entry) catch continue,
                .file => {
                    const data = heads.readFileAlloc(io, entry.path, allocator, .limited(4096)) catch continue;
                    defer allocator.free(data);
                    const tip = std.mem.trim(u8, data, " \t\r\n");
                    if (!isHex(tip)) continue;
                    try putBranch(allocator, &list, entry.path, tip);
                },
                else => {},
            }
        }
    } else |_| {}

    if (dirs.refs_dir.readFileAlloc(io, "refs/stash", allocator, .limited(4096))) |data| {
        defer allocator.free(data);
        const tip = std.mem.trim(u8, data, " \t\r\n");
        if (isHex(tip)) refs.stash = try allocator.dupe(u8, tip);
    } else |_| {}

    if (dirs.refs_dir.readFileAlloc(io, "packed-refs", allocator, .unlimited)) |packed_refs| {
        defer allocator.free(packed_refs);
        var lines = std.mem.splitScalar(u8, packed_refs, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#' or line[0] == '^') continue;
            const sep = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
            const tip = line[0..sep];
            const name = line[sep + 1 ..];
            if (!isHex(tip)) continue;
            if (std.mem.startsWith(u8, name, "refs/heads/")) {
                try putBranch(allocator, &list, name["refs/heads/".len..], tip);
            } else if (std.mem.eql(u8, name, "refs/stash") and refs.stash == null) {
                refs.stash = try allocator.dupe(u8, tip);
            }
        }
    } else |_| {}

    std.mem.sort(GitRef, list.items, {}, lessThanRef);
    refs.branches = try list.toOwnedSlice(allocator);
    return refs;
}

pub fn fingerprint(allocator: std.mem.Allocator, io: std.Io, work_dir: std.Io.Dir) ?[32]u8 {
    var dirs = openGitDirs(allocator, io, work_dir) catch return null;
    defer dirs.close();

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    if (dirs.head_dir.readFileAlloc(io, "HEAD", allocator, .limited(4096))) |data| {
        defer allocator.free(data);
        hasher.update("HEAD");
        hasher.update(data);
    } else |_| {}
    for ([_][]const u8{ "packed-refs", "refs/stash" }) |name| {
        const data = dirs.refs_dir.readFileAlloc(io, name, allocator, .unlimited) catch continue;
        defer allocator.free(data);
        hasher.update(name);
        hasher.update(data);
    }
    if (dirs.refs_dir.openDir(io, "refs/heads", .{ .iterate = true })) |heads_const| {
        var heads = heads_const;
        defer heads.close(io);
        if (heads.walkSelectively(allocator)) |walker_const| {
            var walker = walker_const;
            defer walker.deinit();
            while (walker.next(io) catch null) |entry| {
                switch (entry.kind) {
                    .directory => walker.enter(io, entry) catch continue,
                    .file => {
                        const data = heads.readFileAlloc(io, entry.path, allocator, .limited(4096)) catch continue;
                        defer allocator.free(data);
                        hasher.update(entry.path);
                        hasher.update(data);
                    },
                    else => {},
                }
            }
        } else |_| {}
    } else |_| {}
    var out: [32]u8 = undefined;
    hasher.final(&out);
    return out;
}

const NativeView = struct {
    snapshot: contract.Snapshot,

    fn find(self: NativeView, namespace: []const u8, name: []const u8) ?contract.NativeRef {
        for (self.snapshot.refs) |ref| {
            if (std.mem.eql(u8, ref.namespace, namespace) and std.mem.eql(u8, ref.name, name)) return ref;
        }
        return null;
    }

    fn head(self: NativeView) ?[]const u8 {
        const ref = self.find(RefNamespace.head, head_ref_name) orelse return null;
        if (!std.mem.eql(u8, ref.target.scheme, native_branch_scheme)) return null;
        return ref.target.bytes;
    }

    fn exists(self: NativeView, branch: []const u8) bool {
        return self.find(RefNamespace.heads, branch) != null;
    }

    fn mirror(self: NativeView, branch: []const u8) ?[]const u8 {
        const ref = self.find(RefNamespace.mirror, branch) orelse return null;
        if (!std.mem.eql(u8, ref.target.scheme, git_commit_scheme)) return null;
        return ref.target.bytes;
    }
};

const Stamp = struct {
    fingerprint: ?[32]u8,
    head_buf: [256]u8 = undefined,
    head_len: usize = 0,

    fn head(self: *const Stamp) ?[]const u8 {
        if (self.head_len == 0) return null;
        return self.head_buf[0..self.head_len];
    }
};

fn copyName(buf: []u8, name: []const u8) usize {
    const n = @min(name.len, buf.len);
    @memcpy(buf[0..n], name[0..n]);
    return n;
}

fn nullGet(context: *anyopaque, id: contract.NativeId) anyerror!?contract.NativeObject {
    _ = context;
    _ = id;
    return null;
}

pub const Facade = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    work_dir: std.Io.Dir,
    state_dir: std.Io.Dir,
    adapter: contract.Adapter,

    pub fn pairedGitBranch(self: Facade, native_branch: []const u8) ?[]u8 {
        return self.pairLookup(native_branch, 0);
    }

    pub fn pairedNativeBranch(self: Facade, git_branch: []const u8) ?[]u8 {
        return self.pairLookup(git_branch, 1);
    }

    fn pairLookup(self: Facade, name: []const u8, column: usize) ?[]u8 {
        const data = self.state_dir.readFileAlloc(self.io, pair_file, self.allocator, .unlimited) catch return null;
        defer self.allocator.free(data);
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            const sep = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
            const native = line[0..sep];
            const git = line[sep + 1 ..];
            if (native.len == 0 or git.len == 0) continue;
            if (column == 0 and std.mem.eql(u8, native, name)) return self.allocator.dupe(u8, git) catch null;
            if (column == 1 and std.mem.eql(u8, git, name)) return self.allocator.dupe(u8, native) catch null;
        }
        return null;
    }

    pub fn recordPair(self: Facade, native_branch: []const u8, git_branch: []const u8) void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.allocator);
        const data: ?[]u8 = self.state_dir.readFileAlloc(self.io, pair_file, self.allocator, .unlimited) catch null;
        defer if (data) |d| self.allocator.free(d);
        if (data) |d| {
            var lines = std.mem.splitScalar(u8, d, '\n');
            while (lines.next()) |line| {
                const sep = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
                if (std.mem.eql(u8, line[0..sep], native_branch)) continue;
                if (std.mem.eql(u8, line[sep + 1 ..], git_branch)) continue;
                out.appendSlice(self.allocator, line) catch return;
                out.append(self.allocator, '\n') catch return;
            }
        }
        if (!std.mem.eql(u8, native_branch, git_branch)) {
            out.appendSlice(self.allocator, native_branch) catch return;
            out.append(self.allocator, ' ') catch return;
            out.appendSlice(self.allocator, git_branch) catch return;
            out.append(self.allocator, '\n') catch return;
        }
        self.state_dir.writeFile(self.io, .{ .sub_path = pair_file, .data = out.items }) catch {};
    }

    pub fn currentFingerprint(self: Facade) ?[32]u8 {
        return fingerprint(self.allocator, self.io, self.work_dir);
    }

    fn readStamp(self: Facade) ?Stamp {
        const data = self.state_dir.readFileAlloc(self.io, stamp_file, self.allocator, .limited(4096)) catch return null;
        defer self.allocator.free(data);
        const line = std.mem.trimEnd(u8, data, "\n");
        const sep = std.mem.indexOfScalar(u8, line, ' ') orelse return null;
        var stamp = Stamp{ .fingerprint = null };
        const hex = line[0..sep];
        if (hex.len == 64) {
            var bytes: [32]u8 = undefined;
            _ = std.fmt.hexToBytes(&bytes, hex) catch return null;
            stamp.fingerprint = bytes;
        }
        stamp.head_len = copyName(&stamp.head_buf, line[sep + 1 ..]);
        return stamp;
    }

    fn writeStamp(self: Facade, print: ?[32]u8, head: []const u8) void {
        var hex_buf: [64]u8 = undefined;
        const hex: []const u8 = if (print) |p| std.fmt.bufPrint(&hex_buf, "{x}", .{&p}) catch "-" else "-";
        const line = std.fmt.allocPrint(self.allocator, "{s} {s}\n", .{ hex, head }) catch return;
        defer self.allocator.free(line);
        self.state_dir.writeFile(self.io, .{ .sub_path = stamp_file, .data = line }) catch {};
    }

    pub fn absorbIfChanged(self: Facade) !?Absorbed {
        const print = self.currentFingerprint();
        const stamp = self.readStamp();
        if (print != null and stamp != null and stamp.?.fingerprint != null) {
            if (std.mem.eql(u8, &print.?, &stamp.?.fingerprint.?)) return null;
        }
        const prev_head: ?[]const u8 = if (stamp) |*s| s.head() else null;
        const result = try self.absorb(prev_head);
        var refs = self.readGitRefsOrEmpty();
        defer refs.deinit();
        const head: []const u8 = refs.head orelse (prev_head orelse "");
        self.writeStamp(self.currentFingerprint(), head);
        return result;
    }

    fn readGitRefsOrEmpty(self: Facade) GitRefs {
        return readGitRefs(self.allocator, self.io, self.work_dir) catch GitRefs{ .allocator = self.allocator };
    }

    fn operation(kind: []const u8, base: []const u8, observed: []const u8, proof: []const u8) contract.ForeignOperation {
        return .{
            .kind = kind,
            .base_projection = base,
            .observed_projection = observed,
            .evidence_media_type = evidence_media_type,
            .evidence = proof,
        };
    }

    fn evidence(self: Facade, git_branch: []const u8, native_branch: []const u8) ![]u8 {
        return std.fmt.allocPrint(self.allocator, "git={s}\nnative={s}\n", .{ git_branch, native_branch });
    }

    fn importOperation(self: Facade, op: contract.ForeignOperation) !contract.ForeignOutcome {
        var none: u8 = 0;
        return self.adapter.importForeign(op, .{ .context = &none, .getFn = nullGet });
    }

    fn counterpart(self: Facade, refs: *const GitRefs, view: NativeView, git_branch: []const u8, tip: ?[]const u8) ![]u8 {
        if (view.exists(git_branch)) return self.allocator.dupe(u8, git_branch);
        if (self.pairedNativeBranch(git_branch)) |paired| return paired;
        const head = view.head() orelse return self.allocator.dupe(u8, git_branch);
        if (try self.headClaims(refs, view, head, git_branch, tip)) {
            self.recordPair(head, git_branch);
            return self.allocator.dupe(u8, head);
        }
        return self.allocator.dupe(u8, git_branch);
    }

    fn headClaims(self: Facade, refs: *const GitRefs, view: NativeView, head: []const u8, git_branch: []const u8, tip: ?[]const u8) !bool {
        if (self.pairedGitBranch(head)) |elsewhere| {
            self.allocator.free(elsewhere);
            return false;
        }
        if (refs.hasBranch(head)) return false;
        if (!view.exists(head)) return true;
        const mirror = view.mirror(head) orelse return false;
        const t = tip orelse return false;
        if (std.mem.eql(u8, mirror, t)) return true;
        const ev = try self.evidence(git_branch, head);
        defer self.allocator.free(ev);
        const inspection = try self.adapter.inspectForeign(operation(OperationKind.branch_advance, mirror, t, ev));
        return switch (inspection) {
            .importable => true,
            .refused => |r| std.mem.eql(u8, r.reason, Reason.native_ahead),
            .requires_resolution => false,
        };
    }

    fn absorbBranch(self: Facade, refs: *const GitRefs, view: *NativeView, git_branch: []const u8, tip: []const u8, out: *Absorbed) !void {
        const native = try self.counterpart(refs, view.*, git_branch, tip);
        defer self.allocator.free(native);

        var base: []const u8 = "";
        if (view.exists(native)) {
            const mirror = view.mirror(native) orelse {
                out.diverged += 1;
                return;
            };
            if (std.mem.eql(u8, mirror, tip)) return;
            base = mirror;
        }

        const ev = try self.evidence(git_branch, native);
        defer self.allocator.free(ev);
        const op = operation(OperationKind.branch_advance, base, tip, ev);
        switch (try self.adapter.inspectForeign(op)) {
            .importable => |i| {
                if (std.mem.eql(u8, i.strategy, Strategy.in_step)) return;
                switch (try self.importOperation(op)) {
                    .imported => {
                        out.branches += 1;
                        out.branch_len = copyName(&out.branch_buf, native);
                        view.* = .{ .snapshot = try self.adapter.snapshot() };
                    },
                    .requires_resolution => out.diverged += 1,
                    .refused => out.refused += 1,
                }
            },
            .requires_resolution => out.diverged += 1,
            .refused => |r| {
                if (!std.mem.eql(u8, r.reason, Reason.native_ahead)) out.refused += 1;
            },
        }
    }

    pub fn absorb(self: Facade, prev_head: ?[]const u8) !Absorbed {
        var out = Absorbed{};
        var refs = readGitRefs(self.allocator, self.io, self.work_dir) catch return out;
        defer refs.deinit();
        var view = NativeView{ .snapshot = try self.adapter.snapshot() };

        if (refs.head) |gh| {
            if (refs.tip(gh)) |tip| try self.absorbBranch(&refs, &view, gh, tip, &out);
        }
        for (refs.branches) |b| {
            if (refs.head) |gh| {
                if (std.mem.eql(u8, gh, b.name)) continue;
            }
            try self.absorbBranch(&refs, &view, b.name, b.tip, &out);
        }

        if (refs.stash) |stash| {
            const op = operation(OperationKind.stash, "", stash, "");
            if ((try self.adapter.inspectForeign(op)) == .importable) {
                if ((try self.importOperation(op)) == .imported) out.stashes += 1;
            }
        }

        if (refs.head) |gh| {
            if (prev_head) |ph| {
                if (!std.mem.eql(u8, ph, gh)) {
                    const native = try self.counterpart(&refs, view, gh, refs.tip(gh));
                    defer self.allocator.free(native);
                    const current = view.head();
                    if (current == null or !std.mem.eql(u8, current.?, native)) {
                        const ev = try self.evidence(gh, native);
                        defer self.allocator.free(ev);
                        const op = operation(OperationKind.head_move, current orelse "", native, ev);
                        if ((try self.importOperation(op)) == .imported) {
                            out.followed = true;
                            out.head_len = copyName(&out.head_buf, native);
                        }
                    }
                }
            }
        }
        return out;
    }

    pub fn pointHead(self: Facade, native_branch: []const u8) !bool {
        const git_branch = self.pairedGitBranch(native_branch) orelse try self.allocator.dupe(u8, native_branch);
        defer self.allocator.free(git_branch);
        var refs = try readGitRefs(self.allocator, self.io, self.work_dir);
        defer refs.deinit();
        if (!refs.hasBranch(git_branch)) return false;
        var dirs = try openGitDirs(self.allocator, self.io, self.work_dir);
        defer dirs.close();
        const line = try std.fmt.allocPrint(self.allocator, "ref: refs/heads/{s}\n", .{git_branch});
        defer self.allocator.free(line);
        try dirs.head_dir.writeFile(self.io, .{ .sub_path = "HEAD", .data = line });
        return true;
    }
};

const TestVcs = struct {
    arena: std.heap.ArenaAllocator,
    head: []const u8,
    heads: std.StringArrayHashMapUnmanaged([]const u8) = .{},
    mirrors: std.StringArrayHashMapUnmanaged([]const u8) = .{},
    parents: std.StringArrayHashMapUnmanaged([]const u8) = .{},
    refs: std.ArrayList(contract.NativeRef) = .empty,
    imported: usize = 0,
    stashes: usize = 0,
    root: [1]contract.NativeRoot = .{.{ .role = "repository", .id = .{ .scheme = "test", .bytes = "repository" } }},
    affected: [1]contract.NativeRef = undefined,

    const capabilities = [_]contract.Capability{
        .{ .name = "foreign-operation-import", .support = .required },
    };
    const kinds = [_][]const u8{"test-change"};

    fn alloc(self: *TestVcs) std.mem.Allocator {
        return self.arena.allocator();
    }

    fn deinit(self: *TestVcs) void {
        self.arena.deinit();
    }

    fn adapter(self: *TestVcs) contract.Adapter {
        return .{ .context = self, .vtable = &vtable };
    }

    fn cast(context: *anyopaque) *TestVcs {
        return @ptrCast(@alignCast(context));
    }

    fn descends(self: *TestVcs, commit: []const u8, ancestor: []const u8) bool {
        var cur: ?[]const u8 = commit;
        while (cur) |c| {
            if (std.mem.eql(u8, c, ancestor)) return true;
            cur = self.parents.get(c);
        }
        return false;
    }

    fn snapshot(context: *anyopaque) !contract.Snapshot {
        const self = cast(context);
        self.refs.clearRetainingCapacity();
        var it = self.heads.iterator();
        while (it.next()) |entry| {
            try self.refs.append(self.alloc(), .{ .namespace = RefNamespace.heads, .name = entry.key_ptr.*, .target = .{ .scheme = "test-change", .bytes = entry.value_ptr.* }, .mutable = true });
            if (self.mirrors.get(entry.key_ptr.*)) |m| {
                try self.refs.append(self.alloc(), .{ .namespace = RefNamespace.mirror, .name = entry.key_ptr.*, .target = .{ .scheme = git_commit_scheme, .bytes = m }, .mutable = true });
            }
        }
        try self.refs.append(self.alloc(), .{ .namespace = RefNamespace.head, .name = head_ref_name, .target = .{ .scheme = native_branch_scheme, .bytes = self.head }, .mutable = true });
        return .{
            .vcs = "test",
            .format_version = "1",
            .roots = &self.root,
            .refs = self.refs.items,
            .capabilities = &capabilities,
            .closure = .{ .tier = .semantic_lossless, .authoritative_kinds = &kinds, .exclusions = &.{} },
        };
    }

    fn enumerate(_: *anyopaque, _: []const contract.NativeRoot, _: contract.ObjectSink) !void {
        return error.Unsupported;
    }

    fn restore(_: *anyopaque, _: contract.Snapshot, _: contract.ObjectSource) !contract.RestoreReport {
        return error.Unsupported;
    }

    fn project(_: *anyopaque, _: contract.Snapshot, _: contract.ProjectionSink) !void {
        return error.Unsupported;
    }

    fn inspectForeign(context: *anyopaque, op: contract.ForeignOperation) !contract.ForeignInspection {
        const self = cast(context);
        if (std.mem.eql(u8, op.kind, OperationKind.branch_advance)) {
            if (op.base_projection.len == 0) return .{ .importable = .{ .strategy = Strategy.import, .affected_refs = &.{} } };
            if (std.mem.eql(u8, op.base_projection, op.observed_projection)) return .{ .importable = .{ .strategy = Strategy.in_step, .affected_refs = &.{} } };
            if (self.descends(op.observed_projection, op.base_projection)) return .{ .importable = .{ .strategy = Strategy.fast_forward, .affected_refs = &.{} } };
            if (self.descends(op.base_projection, op.observed_projection)) return .{ .refused = .{ .reason = Reason.native_ahead } };
            return .{ .requires_resolution = .{ .reason = Reason.diverged, .affected_refs = &.{} } };
        }
        if (std.mem.eql(u8, op.kind, OperationKind.head_move)) return .{ .importable = .{ .strategy = Strategy.follow, .affected_refs = &.{} } };
        if (std.mem.eql(u8, op.kind, OperationKind.stash)) return .{ .importable = .{ .strategy = Strategy.objects, .affected_refs = &.{} } };
        return .{ .refused = .{ .reason = Reason.unsupported } };
    }

    fn importForeign(context: *anyopaque, op: contract.ForeignOperation, _: contract.ObjectSource) !contract.ForeignOutcome {
        const self = cast(context);
        const inspection = try inspectForeign(context, op);
        switch (inspection) {
            .importable => {},
            .requires_resolution => |r| return .{ .requires_resolution = .{ .reason = r.reason } },
            .refused => |r| return .{ .refused = .{ .reason = r.reason } },
        }
        if (std.mem.eql(u8, op.kind, OperationKind.branch_advance)) {
            const native = evidenceField(op.evidence, "native") orelse return error.MissingEvidence;
            const key = try self.alloc().dupe(u8, native);
            const change = try std.fmt.allocPrint(self.alloc(), "change-of-{s}", .{op.observed_projection});
            try self.heads.put(self.alloc(), key, change);
            try self.mirrors.put(self.alloc(), key, try self.alloc().dupe(u8, op.observed_projection));
            self.imported += 1;
        } else if (std.mem.eql(u8, op.kind, OperationKind.head_move)) {
            self.head = try self.alloc().dupe(u8, op.observed_projection);
        } else if (std.mem.eql(u8, op.kind, OperationKind.stash)) {
            self.stashes += 1;
        }
        return .{ .imported = .{ .roots = &self.root, .tier = .semantic_lossless } };
    }

    const vtable = contract.Adapter.VTable{
        .snapshot = snapshot,
        .enumerate = enumerate,
        .restore = restore,
        .project = project,
        .inspectForeign = inspectForeign,
        .importForeign = importForeign,
    };
};

const TestRepo = struct {
    tmp: std.testing.TmpDir,
    work: std.Io.Dir,
    state: std.Io.Dir,
    arena: std.heap.ArenaAllocator,

    fn init() !TestRepo {
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io, "repo/.git/refs/heads");
        try tmp.dir.createDirPath(io, "repo/.state");
        try tmp.dir.writeFile(io, .{ .sub_path = "repo/.git/HEAD", .data = "ref: refs/heads/main\n" });
        const work = try tmp.dir.openDir(io, "repo", .{ .iterate = true });
        const state = try tmp.dir.openDir(io, "repo/.state", .{ .iterate = true });
        return .{ .tmp = tmp, .work = work, .state = state, .arena = std.heap.ArenaAllocator.init(std.testing.allocator) };
    }

    fn deinit(self: *TestRepo) void {
        const io = std.testing.io;
        self.state.close(io);
        self.work.close(io);
        self.tmp.cleanup();
        self.arena.deinit();
    }

    fn setRef(self: *TestRepo, name: []const u8, tip: []const u8) !void {
        const io = std.testing.io;
        const path = try std.fmt.allocPrint(self.arena.allocator(), ".git/refs/heads/{s}", .{name});
        if (std.fs.path.dirname(path)) |d| try self.work.createDirPath(io, d);
        const data = try std.fmt.allocPrint(self.arena.allocator(), "{s}\n", .{tip});
        try self.work.writeFile(io, .{ .sub_path = path, .data = data });
    }

    fn setHead(self: *TestRepo, name: []const u8) !void {
        const data = try std.fmt.allocPrint(self.arena.allocator(), "ref: refs/heads/{s}\n", .{name});
        try self.work.writeFile(std.testing.io, .{ .sub_path = ".git/HEAD", .data = data });
    }

    fn facade(self: *TestRepo, vcs: *TestVcs) Facade {
        return .{ .allocator = std.testing.allocator, .io = std.testing.io, .work_dir = self.work, .state_dir = self.state, .adapter = vcs.adapter() };
    }
};

const sha_a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const sha_b = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
const sha_c = "cccccccccccccccccccccccccccccccccccccccc";
const sha_d = "dddddddddddddddddddddddddddddddddddddddd";

fn seededVcs(allocator: std.mem.Allocator) !TestVcs {
    var vcs = TestVcs{ .arena = std.heap.ArenaAllocator.init(allocator), .head = "main" };
    errdefer vcs.deinit();
    try vcs.heads.put(vcs.alloc(), "main", "change-a");
    try vcs.mirrors.put(vcs.alloc(), "main", sha_a);
    try vcs.parents.put(vcs.alloc(), sha_b, sha_a);
    try vcs.parents.put(vcs.alloc(), sha_c, sha_a);
    try vcs.parents.put(vcs.alloc(), sha_d, sha_b);
    return vcs;
}

test "a commit made through git on the mirrored branch is imported as a fast-forward" {
    const allocator = std.testing.allocator;
    var repo = try TestRepo.init();
    defer repo.deinit();
    var vcs = try seededVcs(allocator);
    defer vcs.deinit();
    const facade = repo.facade(&vcs);

    try repo.setRef("main", sha_a);
    const quiet = try facade.absorb(null);
    try std.testing.expectEqual(@as(usize, 0), quiet.branches);

    try repo.setRef("main", sha_b);
    const moved = try facade.absorb(null);
    try std.testing.expectEqual(@as(usize, 1), moved.branches);
    try std.testing.expectEqualStrings("main", moved.branch());
    try std.testing.expectEqual(@as(usize, 1), vcs.imported);
    try std.testing.expectEqualStrings("change-of-" ++ sha_b, vcs.heads.get("main").?);

    const again = try facade.absorb(null);
    try std.testing.expectEqual(@as(usize, 0), again.branches);
    try std.testing.expectEqual(@as(usize, 0), again.diverged);
}

test "a diverged git branch is reported and not merged" {
    const allocator = std.testing.allocator;
    var repo = try TestRepo.init();
    defer repo.deinit();
    var vcs = try seededVcs(allocator);
    defer vcs.deinit();
    try vcs.heads.put(vcs.alloc(), "main", "change-b");
    try vcs.mirrors.put(vcs.alloc(), "main", sha_b);
    const facade = repo.facade(&vcs);

    try repo.setRef("main", sha_c);
    const r = try facade.absorb(null);
    try std.testing.expectEqual(@as(usize, 1), r.diverged);
    try std.testing.expectEqual(@as(usize, 0), r.branches);
    try std.testing.expectEqualStrings("change-b", vcs.heads.get("main").?);

    try repo.setRef("main", sha_a);
    const behind = try facade.absorb(null);
    try std.testing.expectEqual(@as(usize, 0), behind.diverged);
    try std.testing.expectEqual(@as(usize, 0), behind.branches);
}

test "git HEAD is followed only after git moved it" {
    const allocator = std.testing.allocator;
    var repo = try TestRepo.init();
    defer repo.deinit();
    var vcs = try seededVcs(allocator);
    defer vcs.deinit();
    const facade = repo.facade(&vcs);

    try repo.setRef("main", sha_a);
    try repo.setRef("topic", sha_a);
    try repo.setHead("topic");

    const first = try facade.absorb(null);
    try std.testing.expect(!first.followed);
    try std.testing.expectEqual(@as(usize, 1), first.branches);
    try std.testing.expect(vcs.heads.get("topic") != null);
    try std.testing.expectEqualStrings("main", vcs.head);

    const second = try facade.absorb("main");
    try std.testing.expect(second.followed);
    try std.testing.expectEqualStrings("topic", second.head());
    try std.testing.expectEqualStrings("topic", vcs.head);
}

test "a git branch under another name stays paired with the native branch it mirrors" {
    const allocator = std.testing.allocator;
    var repo = try TestRepo.init();
    defer repo.deinit();
    var vcs = try seededVcs(allocator);
    defer vcs.deinit();
    const facade = repo.facade(&vcs);

    try repo.setRef("master", sha_b);
    try repo.setHead("master");
    const r = try facade.absorb("master");
    try std.testing.expectEqual(@as(usize, 1), r.branches);
    try std.testing.expectEqualStrings("main", r.branch());
    try std.testing.expect(!r.followed);
    try std.testing.expect(vcs.heads.get("master") == null);
    const paired = facade.pairedGitBranch("main") orelse return error.TestUnexpectedResult;
    defer allocator.free(paired);
    try std.testing.expectEqualStrings("master", paired);

    try std.testing.expect(try facade.pointHead("main"));
    var refs = try readGitRefs(allocator, std.testing.io, repo.work);
    defer refs.deinit();
    try std.testing.expectEqualStrings("master", refs.head.?);
    try std.testing.expect(!(try facade.pointHead("nowhere")));
}

test "absorbIfChanged does the work once per git-side change and keeps the stash" {
    const allocator = std.testing.allocator;
    var repo = try TestRepo.init();
    defer repo.deinit();
    var vcs = try seededVcs(allocator);
    defer vcs.deinit();
    const facade = repo.facade(&vcs);

    try repo.setRef("main", sha_a);
    try std.testing.expect((try facade.absorbIfChanged()) != null);
    try std.testing.expect((try facade.absorbIfChanged()) == null);

    try repo.setRef("main", sha_d);
    try repo.work.writeFile(std.testing.io, .{ .sub_path = ".git/refs/stash", .data = sha_c ++ "\n" });
    const r = (try facade.absorbIfChanged()) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), r.branches);
    try std.testing.expectEqual(@as(usize, 1), r.stashes);
    try std.testing.expect((try facade.absorbIfChanged()) == null);
}

test "packed refs and a gitdir pointer file are read like a plain .git directory" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "store/refs/heads");
    try tmp.dir.writeFile(io, .{ .sub_path = "store/HEAD", .data = "ref: refs/heads/main\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "store/packed-refs", .data = "# pack-refs with: peeled\n" ++ sha_a ++ " refs/heads/main\n" ++ sha_b ++ " refs/heads/feature/x\n^" ++ sha_c ++ "\n" ++ sha_d ++ " refs/stash\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "store/refs/heads/main", .data = sha_c ++ "\n" });
    try tmp.dir.createDirPath(io, "work");
    try tmp.dir.writeFile(io, .{ .sub_path = "work/.git", .data = "gitdir: ../store\n" });
    var work = try tmp.dir.openDir(io, "work", .{ .iterate = true });
    defer work.close(io);

    var refs = try readGitRefs(allocator, io, work);
    defer refs.deinit();
    try std.testing.expectEqualStrings("main", refs.head.?);
    try std.testing.expectEqualStrings(sha_c, refs.tip("main").?);
    try std.testing.expectEqualStrings(sha_b, refs.tip("feature/x").?);
    try std.testing.expectEqualStrings(sha_d, refs.stash.?);
    try std.testing.expectEqual(@as(usize, 2), refs.branches.len);

    const a = fingerprint(allocator, io, work) orelse return error.TestUnexpectedResult;
    try tmp.dir.writeFile(io, .{ .sub_path = "store/refs/heads/main", .data = sha_d ++ "\n" });
    const b = fingerprint(allocator, io, work) orelse return error.TestUnexpectedResult;
    try std.testing.expect(!std.mem.eql(u8, &a, &b));
    try tmp.dir.createDirPath(io, "bare");
    var bare = try tmp.dir.openDir(io, "bare", .{ .iterate = true });
    defer bare.close(io);
    try std.testing.expect(fingerprint(allocator, io, bare) == null);
}

test "an adapter that refuses foreign operations leaves git alone and says so" {
    var repo = try TestRepo.init();
    defer repo.deinit();
    var implementation = contract.AdversarialAdapter{};
    const facade = Facade{ .allocator = std.testing.allocator, .io = std.testing.io, .work_dir = repo.work, .state_dir = repo.state, .adapter = implementation.adapter() };
    try repo.setRef("main", sha_a);
    const r = try facade.absorb("main");
    try std.testing.expectEqual(@as(usize, 1), r.refused);
    try std.testing.expectEqual(@as(usize, 0), r.branches);
    try std.testing.expect(!r.followed);
}
