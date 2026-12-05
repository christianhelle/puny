//! Finds GGUF models that puny, LM Studio, Unsloth Studio (Hugging Face hub
//! cache) and Ollama already keep on disk, and maps a model id back to the
//! file llama.cpp should load. Other tools' stores are only ever read.

const std = @import("std");
const client = @import("../client.zig");

/// Environment and home values that decide where each source lives. Passed in
/// explicitly so tests can point every root at a fixture tree.
pub const Env = struct {
    home: ?[]const u8 = null,
    hf_hub_cache: ?[]const u8 = null,
    hf_home: ?[]const u8 = null,
    ollama_models: ?[]const u8 = null,
    /// Ollama's system-service store on Linux. Null elsewhere.
    ollama_system_dir: ?[]const u8 = null,
};

/// Directories that exist and hold models. A null root is skipped.
pub const Roots = struct {
    local: ?[]const u8 = null,
    lmstudio: ?[]const u8 = null,
    hf_hub: ?[]const u8 = null,
    ollama: ?[]const u8 = null,
};

const Entry = struct {
    id: []const u8,
    display: []const u8,
    provider: []const u8,
};

const ollama_manifest_layer = "application/vnd.ollama.image.model";
const ollama_default_host = "registry.ollama.ai";

const Layer = struct {
    mediaType: []const u8 = "",
    digest: []const u8 = "",
};

const Manifest = struct {
    layers: ?[]const Layer = null,
};

/// True for a GGUF file that llama.cpp can open on its own. Projector files
/// and non-first split shards are skipped, since llama.cpp loads the rest of a
/// split model from the first shard.
pub fn isLoadableGguf(name: []const u8) bool {
    if (!std.ascii.endsWithIgnoreCase(name, ".gguf")) return false;
    if (std.ascii.startsWithIgnoreCase(name, "mmproj")) return false;
    const stem = name[0 .. name.len - ".gguf".len];
    if (splitShardIndex(stem)) |index| return index == 1;
    return true;
}

/// Parses a trailing `-NNNNN-of-MMMMM` split marker from a file stem.
fn splitShardIndex(stem: []const u8) ?u32 {
    const marker_len = "-00001-of-00001".len;
    if (stem.len < marker_len) return null;
    const tail = stem[stem.len - marker_len ..];
    if (tail[0] != '-' or !std.mem.eql(u8, tail[6..10], "-of-")) return null;
    const index = std.fmt.parseInt(u32, tail[1..6], 10) catch return null;
    _ = std.fmt.parseInt(u32, tail[10..15], 10) catch return null;
    return index;
}

/// Replaces a leading `~` with `home`. Other paths are copied unchanged.
pub fn expandHome(allocator: std.mem.Allocator, path: []const u8, home: ?[]const u8) ![]u8 {
    if (path.len == 0 or path[0] != '~') return allocator.dupe(u8, path);
    if (path.len > 1 and path[1] != '/' and path[1] != '\\') return allocator.dupe(u8, path);
    const h = home orelse return allocator.dupe(u8, path);
    const rest = std.mem.trimStart(u8, path[1..], "/\\");
    if (rest.len == 0) return allocator.dupe(u8, h);
    return std.fs.path.join(allocator, &.{ h, rest });
}

fn acceptAny(name: []const u8) bool {
    _ = name;
    return true;
}

fn dirExists(io: std.Io, path: []const u8) bool {
    var dir = std.Io.Dir.cwd().openDir(io, path, .{}) catch return false;
    dir.close(io);
    return true;
}

fn joinHome(allocator: std.mem.Allocator, home: ?[]const u8, parts: []const []const u8) !?[]const u8 {
    const h = home orelse return null;
    var all: std.ArrayList([]const u8) = .empty;
    try all.append(allocator, h);
    try all.appendSlice(allocator, parts);
    return try std.fs.path.join(allocator, all.items);
}

/// Collects paths of files under `dir_path` that `accept` takes. Paths are
/// relative to `dir_path` with `/` separators. `levels` is how many
/// subdirectory levels to descend into.
fn collectFiles(
    arena: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    prefix: []const u8,
    levels: usize,
    accept: *const fn ([]const u8) bool,
    out: *std.ArrayList([]const u8),
) !void {
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        const rel = if (prefix.len == 0)
            try arena.dupe(u8, entry.name)
        else
            try std.fmt.allocPrint(arena, "{s}/{s}", .{ prefix, entry.name });
        switch (entry.kind) {
            .file, .sym_link => if (accept(entry.name)) try out.append(arena, rel),
            .directory => if (levels > 0) {
                const child = try std.fs.path.join(arena, &.{ dir_path, entry.name });
                try collectFiles(arena, io, child, rel, levels - 1, accept, out);
            },
            else => {},
        }
    }
}

fn slashCount(rel: []const u8) usize {
    return std.mem.count(u8, rel, "/");
}

fn baseName(rel: []const u8) []const u8 {
    const at = std.mem.lastIndexOfScalar(u8, rel, '/') orelse return rel;
    return rel[at + 1 ..];
}

/// `file.gguf` becomes `file`.
fn displayName(arena: std.mem.Allocator, file_name: []const u8) ![]const u8 {
    return arena.dupe(u8, file_name[0 .. file_name.len - ".gguf".len]);
}

fn lessByDisplay(_: void, a: Entry, b: Entry) bool {
    return std.mem.lessThan(u8, a.display, b.display);
}

fn sortEntries(entries: []Entry) void {
    std.mem.sort(Entry, entries, {}, lessByDisplay);
}

fn scanLocal(arena: std.mem.Allocator, io: std.Io, root: []const u8, out: *std.ArrayList(Entry)) !void {
    var files: std.ArrayList([]const u8) = .empty;
    try collectFiles(arena, io, root, "", 0, isLoadableGguf, &files);
    const start = out.items.len;
    for (files.items) |rel| {
        try out.append(arena, .{
            .id = try std.fmt.allocPrint(arena, "local:{s}", .{rel}),
            .display = try displayName(arena, rel),
            .provider = "puny",
        });
    }
    sortEntries(out.items[start..]);
}

fn scanLmStudio(arena: std.mem.Allocator, io: std.Io, root: []const u8, out: *std.ArrayList(Entry)) !void {
    var files: std.ArrayList([]const u8) = .empty;
    try collectFiles(arena, io, root, "", 2, isLoadableGguf, &files);
    const start = out.items.len;
    for (files.items) |rel| {
        // Only <publisher>/<repo>/<file>.gguf is a model layout LM Studio writes.
        if (slashCount(rel) != 2) continue;
        try out.append(arena, .{
            .id = try std.fmt.allocPrint(arena, "lmstudio:{s}", .{rel}),
            .display = try displayName(arena, baseName(rel)),
            .provider = "LM Studio",
        });
    }
    sortEntries(out.items[start..]);
}

/// Reads `refs/main` for a Hugging Face repo, trimmed. Null when absent.
fn readRef(arena: std.mem.Allocator, io: std.Io, repo_dir: []const u8) ?[]const u8 {
    const path = std.fs.path.join(arena, &.{ repo_dir, "refs", "main" }) catch return null;
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(256)) catch return null;
    const rev = std.mem.trim(u8, data, &std.ascii.whitespace);
    return if (rev.len == 0) null else rev;
}

fn scanHfHub(arena: std.mem.Allocator, io: std.Io, root: []const u8, out: *std.ArrayList(Entry)) !void {
    var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return;
    defer dir.close(io);
    const start = out.items.len;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        const prefix = "models--";
        if (!std.mem.startsWith(u8, entry.name, prefix)) continue;
        const body = entry.name[prefix.len..];
        const sep = std.mem.indexOf(u8, body, "--") orelse continue;
        const org = body[0..sep];
        const repo = body[sep + 2 ..];
        const repo_dir = try std.fs.path.join(arena, &.{ root, entry.name });

        var revs: std.ArrayList([]const u8) = .empty;
        if (readRef(arena, io, repo_dir)) |rev| {
            try revs.append(arena, rev);
        } else {
            const snapshots = try std.fs.path.join(arena, &.{ repo_dir, "snapshots" });
            var snap_dir = std.Io.Dir.cwd().openDir(io, snapshots, .{ .iterate = true }) catch continue;
            defer snap_dir.close(io);
            var snap_it = snap_dir.iterate();
            while (snap_it.next(io) catch null) |snap| {
                if (snap.kind == .directory) try revs.append(arena, try arena.dupe(u8, snap.name));
            }
        }

        var seen: std.ArrayList([]const u8) = .empty;
        for (revs.items) |rev| {
            const snap = try std.fs.path.join(arena, &.{ repo_dir, "snapshots", rev });
            var files: std.ArrayList([]const u8) = .empty;
            try collectFiles(arena, io, snap, "", 2, isLoadableGguf, &files);
            for (files.items) |rel| {
                if (contains(seen.items, rel)) continue;
                try seen.append(arena, rel);
                const provider_name = if (std.mem.eql(u8, org, "unsloth")) "Unsloth Studio" else "Hugging Face";
                try out.append(arena, .{
                    .id = try std.fmt.allocPrint(arena, "hf:{s}/{s}/{s}", .{ org, repo, rel }),
                    .display = try displayName(arena, baseName(rel)),
                    .provider = provider_name,
                });
            }
        }
    }
    sortEntries(out.items[start..]);
}

fn contains(items: []const []const u8, needle: []const u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

/// Ollama names a manifest `host/namespace/model/tag`, and the registry's own
/// `library` namespace on its default host gets the short `model:tag` form.
fn ollamaName(arena: std.mem.Allocator, rel: []const u8) ![]const u8 {
    var parts: [4][]const u8 = undefined;
    var it = std.mem.splitScalar(u8, rel, '/');
    var n: usize = 0;
    while (it.next()) |part| {
        if (n == parts.len) return error.BadManifestPath;
        parts[n] = part;
        n += 1;
    }
    if (n != 4) return error.BadManifestPath;
    const host = parts[0];
    const ns = parts[1];
    const model = parts[2];
    const tag = parts[3];
    if (std.mem.eql(u8, host, ollama_default_host) and std.mem.eql(u8, ns, "library")) {
        return std.fmt.allocPrint(arena, "{s}:{s}", .{ model, tag });
    }
    return std.fmt.allocPrint(arena, "{s}/{s}/{s}:{s}", .{ host, ns, model, tag });
}

/// The manifest path (relative to `manifests/`) for an Ollama model name.
fn ollamaManifestRel(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
    const colon = std.mem.lastIndexOfScalar(u8, name, ':') orelse return error.ModelNotFound;
    const base = name[0..colon];
    const tag = name[colon + 1 ..];
    const slash_count = slashCount(base);
    if (slash_count == 0) {
        return std.fmt.allocPrint(arena, "{s}/library/{s}/{s}", .{ ollama_default_host, base, tag });
    }
    if (slash_count == 2) return std.fmt.allocPrint(arena, "{s}/{s}", .{ base, tag });
    return error.ModelNotFound;
}

/// Path of the GGUF blob behind an Ollama manifest, or null when the manifest
/// is unreadable, cloud-only, has no model layer, or the blob is not GGUF.
fn ollamaBlobPath(arena: std.mem.Allocator, io: std.Io, root: []const u8, manifest_rel: []const u8) ?[]const u8 {
    const manifest_path = std.fs.path.join(arena, &.{ root, "manifests", manifest_rel }) catch return null;
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, manifest_path, arena, .limited(1024 * 1024)) catch return null;
    const manifest = std.json.parseFromSliceLeaky(Manifest, arena, bytes, .{ .ignore_unknown_fields = true }) catch return null;
    const layers = manifest.layers orelse return null;
    for (layers) |layer| {
        if (!std.mem.eql(u8, layer.mediaType, ollama_manifest_layer)) continue;
        const digest = arena.dupe(u8, layer.digest) catch return null;
        _ = std.mem.replaceScalar(u8, digest, ':', '-');
        const blob = std.fs.path.join(arena, &.{ root, "blobs", digest }) catch return null;
        return if (hasGgufMagic(io, blob)) blob else null;
    }
    return null;
}

fn hasGgufMagic(io: std.Io, path: []const u8) bool {
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    defer file.close(io);
    var magic: [4]u8 = undefined;
    const n = file.readPositionalAll(io, &magic, 0) catch return false;
    return n == magic.len and std.mem.eql(u8, &magic, "GGUF");
}

fn scanOllama(arena: std.mem.Allocator, io: std.Io, root: []const u8, out: *std.ArrayList(Entry)) !void {
    const manifests = try std.fs.path.join(arena, &.{ root, "manifests" });
    var files: std.ArrayList([]const u8) = .empty;
    try collectFiles(arena, io, manifests, "", 3, acceptAny, &files);
    const start = out.items.len;
    for (files.items) |rel| {
        if (slashCount(rel) != 3) continue;
        if (ollamaBlobPath(arena, io, root, rel) == null) continue;
        const name = ollamaName(arena, rel) catch continue;
        try out.append(arena, .{
            .id = try std.fmt.allocPrint(arena, "ollama:{s}", .{name}),
            .display = name,
            .provider = "Ollama",
        });
    }
    sortEntries(out.items[start..]);
}

/// Discovers each source's root. A root is kept only when its directory exists.
pub fn discoverRoots(allocator: std.mem.Allocator, io: std.Io, env: Env, local_dir: []const u8) !Roots {
    const local = try expandHome(allocator, local_dir, env.home);

    const lm_settings_path = try joinHome(allocator, env.home, &.{ ".lmstudio", "settings.json" });
    const lm_downloads = if (lm_settings_path) |path| lmStudioDownloads(allocator, io, path) else null;
    const lm_candidates = [_]?[]const u8{
        lm_downloads,
        try joinHome(allocator, env.home, &.{ ".lmstudio", "models" }),
        try joinHome(allocator, env.home, &.{ ".cache", "lm-studio", "models" }),
    };

    const hf_candidates = [_]?[]const u8{
        env.hf_hub_cache,
        if (env.hf_home) |hf_home| try std.fs.path.join(allocator, &.{ hf_home, "hub" }) else null,
        try joinHome(allocator, env.home, &.{ ".cache", "huggingface", "hub" }),
    };

    const ollama_candidates = [_]?[]const u8{
        env.ollama_models,
        try joinHome(allocator, env.home, &.{ ".ollama", "models" }),
        env.ollama_system_dir,
    };

    return .{
        .local = if (dirExists(io, local)) local else null,
        .lmstudio = firstExistingDir(io, &lm_candidates),
        .hf_hub = firstExistingDir(io, &hf_candidates),
        .ollama = firstExistingDir(io, &ollama_candidates),
    };
}

fn firstExistingDir(io: std.Io, candidates: []const ?[]const u8) ?[]const u8 {
    for (candidates) |candidate| {
        const path = candidate orelse continue;
        if (dirExists(io, path)) return path;
    }
    return null;
}

/// The `downloadsFolder` LM Studio stores in its settings file, if any.
fn lmStudioDownloads(allocator: std.mem.Allocator, io: std.Io, settings_path: []const u8) ?[]const u8 {
    const Settings = struct {
        downloadsFolder: ?[]const u8 = null,
    };
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, settings_path, allocator, .limited(1024 * 1024)) catch return null;
    const parsed = std.json.parseFromSliceLeaky(Settings, allocator, bytes, .{ .ignore_unknown_fields = true }) catch return null;
    const folder = parsed.downloadsFolder orelse return null;
    return if (folder.len == 0) null else folder;
}

/// Lists every discovered GGUF, ordered by source (puny, LM Studio, Hugging
/// Face, Ollama) and then by name. Context windows are not known until a
/// model is loaded, so `context_length` is 0.
pub fn listAll(allocator: std.mem.Allocator, io: std.Io, roots: Roots) !client.Owned(client.ModelsList) {
    const arena = try allocator.create(std.heap.ArenaAllocator);
    errdefer allocator.destroy(arena);
    arena.* = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    var entries: std.ArrayList(Entry) = .empty;
    if (roots.local) |root| try scanLocal(a, io, root, &entries);
    if (roots.lmstudio) |root| try scanLmStudio(a, io, root, &entries);
    if (roots.hf_hub) |root| try scanHfHub(a, io, root, &entries);
    if (roots.ollama) |root| try scanOllama(a, io, root, &entries);

    const models = try a.alloc(client.Model, entries.items.len);
    for (entries.items, 0..) |entry, i| {
        // Same file name from two sources: qualify the display name with the provider.
        var repeats = false;
        for (entries.items, 0..) |other, j| {
            if (i != j and std.mem.eql(u8, other.display, entry.display)) repeats = true;
        }
        const display = if (repeats)
            try std.fmt.allocPrint(a, "{s} ({s})", .{ entry.display, entry.provider })
        else
            entry.display;
        models[i] = .{
            .id = entry.id,
            .display_name = display,
            .provider = entry.provider,
            .context_length = 0,
        };
    }

    return .{
        .allocator = allocator,
        .body = try allocator.dupe(u8, ""),
        .parsed = .{
            .arena = arena,
            .value = .{ .models = models },
        },
    };
}

/// Maps a model id from `listAll` to the GGUF path llama.cpp should load.
/// The returned slice is owned by `allocator`.
pub fn resolvePath(allocator: std.mem.Allocator, io: std.Io, roots: Roots, id: []const u8) ![]u8 {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const path = try resolveScratch(scratch.allocator(), io, roots, id);
    return allocator.dupe(u8, path);
}

/// True when a path component is `..`, split on either separator. A name
/// such as `model..gguf` is fine.
fn hasParentComponent(locator: []const u8) bool {
    var parts = std.mem.tokenizeAny(u8, locator, "/\\");
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return true;
    }
    return false;
}

fn resolveScratch(a: std.mem.Allocator, io: std.Io, roots: Roots, id: []const u8) ![]const u8 {
    const colon = std.mem.indexOfScalar(u8, id, ':') orelse return error.UnknownModelSource;
    const source = id[0..colon];
    const locator = id[colon + 1 ..];
    if (hasParentComponent(locator)) return error.ModelNotFound;

    if (std.mem.eql(u8, source, "local")) {
        const root = roots.local orelse return error.ModelNotFound;
        return std.fs.path.join(a, &.{ root, locator });
    }
    if (std.mem.eql(u8, source, "lmstudio")) {
        const root = roots.lmstudio orelse return error.ModelNotFound;
        return std.fs.path.join(a, &.{ root, locator });
    }
    if (std.mem.eql(u8, source, "hf")) {
        const root = roots.hf_hub orelse return error.ModelNotFound;
        const first = std.mem.indexOfScalar(u8, locator, '/') orelse return error.ModelNotFound;
        const second_rel = locator[first + 1 ..];
        const second = std.mem.indexOfScalar(u8, second_rel, '/') orelse return error.ModelNotFound;
        const org = locator[0..first];
        const repo = second_rel[0..second];
        const rel = second_rel[second + 1 ..];
        const repo_dir = try std.fmt.allocPrint(a, "{s}/models--{s}--{s}", .{ root, org, repo });
        return resolveHfFile(a, io, repo_dir, rel);
    }
    if (std.mem.eql(u8, source, "ollama")) {
        const root = roots.ollama orelse return error.ModelNotFound;
        const rel = try ollamaManifestRel(a, locator);
        return ollamaBlobPath(a, io, root, rel) orelse error.ModelNotFound;
    }
    return error.UnknownModelSource;
}

/// Finds `rel` in the snapshot pinned by `refs/main`, then in any other snapshot.
fn resolveHfFile(a: std.mem.Allocator, io: std.Io, repo_dir: []const u8, rel: []const u8) ![]const u8 {
    if (readRef(a, io, repo_dir)) |rev| {
        const path = try std.fs.path.join(a, &.{ repo_dir, "snapshots", rev, rel });
        if (fileExists(io, path)) return path;
    }
    const snapshots = try std.fs.path.join(a, &.{ repo_dir, "snapshots" });
    var snap_dir = std.Io.Dir.cwd().openDir(io, snapshots, .{ .iterate = true }) catch return error.ModelNotFound;
    defer snap_dir.close(io);
    var it = snap_dir.iterate();
    while (it.next(io) catch null) |snap| {
        if (snap.kind != .directory) continue;
        const path = try std.fs.path.join(a, &.{ repo_dir, "snapshots", snap.name, rel });
        if (fileExists(io, path)) return path;
    }
    return error.ModelNotFound;
}

fn fileExists(io: std.Io, path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

// ── Tests ────────────────────────────────────────────────────────────

test "isLoadableGguf accepts GGUF files and skips projectors and extra shards" {
    try std.testing.expect(isLoadableGguf("gemma-3-4b-it-Q4_K_M.gguf"));
    try std.testing.expect(isLoadableGguf("MODEL.GGUF"));
    try std.testing.expect(isLoadableGguf("model-00001-of-00002.gguf"));
    try std.testing.expect(!isLoadableGguf("model-00002-of-00002.gguf"));
    try std.testing.expect(!isLoadableGguf("mmproj-model-f16.gguf"));
    try std.testing.expect(!isLoadableGguf("model.gguf.part"));
    try std.testing.expect(!isLoadableGguf("model.gguf.incomplete"));
    try std.testing.expect(!isLoadableGguf("README.md"));
}

test "expandHome replaces a leading tilde with home" {
    const allocator = std.testing.allocator;
    const expanded = try expandHome(allocator, "~/.cache/puny/models", "/home/u");
    defer allocator.free(expanded);
    const expected = try std.fs.path.join(allocator, &.{ "/home/u", ".cache/puny/models" });
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, expanded);

    const plain = try expandHome(allocator, "/abs/models", "/home/u");
    defer allocator.free(plain);
    try std.testing.expectEqualStrings("/abs/models", plain);

    const no_home = try expandHome(allocator, "~/models", null);
    defer allocator.free(no_home);
    try std.testing.expectEqualStrings("~/models", no_home);

    const not_home_dir = try expandHome(allocator, "~user/models", "/home/u");
    defer allocator.free(not_home_dir);
    try std.testing.expectEqualStrings("~user/models", not_home_dir);
}

fn writeFixture(io: std.Io, tmp: std.testing.TmpDir, rel: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(rel)) |parent| try tmp.dir.createDirPath(io, parent);
    try tmp.dir.writeFile(io, .{ .sub_path = rel, .data = data });
}

fn tmpPath(arena: std.mem.Allocator, tmp: std.testing.TmpDir, parts: []const []const u8) ![]const u8 {
    const sub: []const u8 = &tmp.sub_path;
    var all: std.ArrayList([]const u8) = .empty;
    try all.appendSlice(arena, &.{ ".zig-cache", "tmp", sub });
    try all.appendSlice(arena, parts);
    return std.fs.path.join(arena, all.items);
}

fn expectModel(models: []const client.Model, id: []const u8, display: []const u8, provider_name: []const u8) !void {
    for (models) |m| {
        if (!std.mem.eql(u8, m.id, id)) continue;
        try std.testing.expectEqualStrings(display, m.display_name);
        try std.testing.expectEqualStrings(provider_name, m.provider);
        return;
    }
    std.debug.print("missing model id: {s}\n", .{id});
    return error.TestExpectedModel;
}

test "listAll finds LM Studio models and skips projectors" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    try writeFixture(io, tmp, "lmstudio/lmstudio-community/gemma-3-4b-it-GGUF/gemma-3-4b-it-Q4_K_M.gguf", "x");
    try writeFixture(io, tmp, "lmstudio/lmstudio-community/gemma-3-4b-it-GGUF/mmproj-model-f16.gguf", "x");
    try writeFixture(io, tmp, "lmstudio/stray.gguf", "x");

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const lm_root = try tmpPath(arena_state.allocator(), tmp, &.{"lmstudio"});

    var owned = try listAll(std.testing.allocator, io, .{ .lmstudio = lm_root });
    defer owned.deinit();
    const models = owned.value().models;
    try std.testing.expectEqual(@as(usize, 1), models.len);
    try expectModel(models, "lmstudio:lmstudio-community/gemma-3-4b-it-GGUF/gemma-3-4b-it-Q4_K_M.gguf", "gemma-3-4b-it-Q4_K_M", "LM Studio");
}

test "listAll finds puny local models in the top level only" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    try writeFixture(io, tmp, "local/qwen.gguf", "x");
    try writeFixture(io, tmp, "local/nested/deep.gguf", "x");

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const root = try tmpPath(arena_state.allocator(), tmp, &.{"local"});

    var owned = try listAll(std.testing.allocator, io, .{ .local = root });
    defer owned.deinit();
    const models = owned.value().models;
    try std.testing.expectEqual(@as(usize, 1), models.len);
    try expectModel(models, "local:qwen.gguf", "qwen", "puny");
}

test "listAll finds Hugging Face and Unsloth models in the snapshot pinned by refs/main" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    const repo = "hub/models--unsloth--Qwen3.8-27B-GGUF";
    try writeFixture(io, tmp, repo ++ "/refs/main", "abc123\n");
    try writeFixture(io, tmp, repo ++ "/snapshots/abc123/Qwen3.8-27B-Q4_K_M.gguf", "x");
    try writeFixture(io, tmp, repo ++ "/snapshots/abc123/UD-Q4_K_XL/Qwen3.8-27B-UD-Q4_K_XL-00001-of-00002.gguf", "x");
    try writeFixture(io, tmp, repo ++ "/snapshots/abc123/UD-Q4_K_XL/Qwen3.8-27B-UD-Q4_K_XL-00002-of-00002.gguf", "x");
    try writeFixture(io, tmp, repo ++ "/snapshots/abc123/mmproj-BF16.gguf", "x");
    try writeFixture(io, tmp, repo ++ "/snapshots/old999/Stale.gguf", "x");
    try writeFixture(io, tmp, "hub/models--someone--tiny-GGUF/snapshots/r1/tiny.gguf", "x");
    try writeFixture(io, tmp, "hub/datasets--a--b/snapshots/r1/data.gguf", "x");

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const hub = try tmpPath(arena_state.allocator(), tmp, &.{"hub"});

    var owned = try listAll(std.testing.allocator, io, .{ .hf_hub = hub });
    defer owned.deinit();
    const models = owned.value().models;
    try std.testing.expectEqual(@as(usize, 3), models.len);
    try expectModel(models, "hf:unsloth/Qwen3.8-27B-GGUF/Qwen3.8-27B-Q4_K_M.gguf", "Qwen3.8-27B-Q4_K_M", "Unsloth Studio");
    try expectModel(models, "hf:unsloth/Qwen3.8-27B-GGUF/UD-Q4_K_XL/Qwen3.8-27B-UD-Q4_K_XL-00001-of-00002.gguf", "Qwen3.8-27B-UD-Q4_K_XL-00001-of-00002", "Unsloth Studio");
    try expectModel(models, "hf:someone/tiny-GGUF/tiny.gguf", "tiny", "Hugging Face");
}

test "listAll finds Ollama GGUF blobs and skips cloud and non-GGUF models" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    const root = "ollama";
    try writeFixture(io, tmp, root ++ "/manifests/registry.ollama.ai/library/ornith-1.5/9b", "{\"schemaVersion\":2,\"layers\":[{\"mediaType\":\"application/vnd.ollama.image.model\",\"digest\":\"sha256:aaaa\",\"size\":5}]}");
    try writeFixture(io, tmp, root ++ "/blobs/sha256-aaaa", "GGUFrest");
    try writeFixture(io, tmp, root ++ "/manifests/registry.ollama.ai/library/kimi-k2.5/cloud", "{\"schemaVersion\":2,\"layers\":null}");
    try writeFixture(io, tmp, root ++ "/manifests/registry.ollama.ai/library/newarch/latest", "{\"layers\":[{\"mediaType\":\"application/vnd.ollama.image.model\",\"digest\":\"sha256:bbbb\"}]}");
    try writeFixture(io, tmp, root ++ "/blobs/sha256-bbbb", "NOTG");
    try writeFixture(io, tmp, root ++ "/manifests/hf.co/someuser/somerepo/Q4_K_M", "{\"layers\":[{\"mediaType\":\"application/vnd.ollama.image.model\",\"digest\":\"sha256:cccc\"}]}");
    try writeFixture(io, tmp, root ++ "/blobs/sha256-cccc", "GGUFmore");

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const ollama_root = try tmpPath(arena_state.allocator(), tmp, &.{root});

    var owned = try listAll(std.testing.allocator, io, .{ .ollama = ollama_root });
    defer owned.deinit();
    const models = owned.value().models;
    try std.testing.expectEqual(@as(usize, 2), models.len);
    try expectModel(models, "ollama:hf.co/someuser/somerepo:Q4_K_M", "hf.co/someuser/somerepo:Q4_K_M", "Ollama");
    try expectModel(models, "ollama:ornith-1.5:9b", "ornith-1.5:9b", "Ollama");
}

test "discoverRoots reads LM Studio's downloads folder and honors HF cache env precedence" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // Settings JSON wants forward slashes so no backslash escaping is needed.
    const sub: []const u8 = &tmp.sub_path;
    const downloads = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/custom_downloads", .{sub});
    try writeFixture(io, tmp, "custom_downloads/model.gguf", "x");
    const settings = try std.fmt.allocPrint(a, "{{\"downloadsFolder\":\"{s}\",\"other\":1}}", .{downloads});
    try writeFixture(io, tmp, "home/.lmstudio/settings.json", settings);
    try writeFixture(io, tmp, "cache_override/x", "x");
    try writeFixture(io, tmp, "hf_home/hub/x", "x");

    const home = try tmpPath(a, tmp, &.{"home"});
    const cache_override = try tmpPath(a, tmp, &.{"cache_override"});
    const hf_home = try tmpPath(a, tmp, &.{"hf_home"});

    const roots = try discoverRoots(a, io, .{ .home = home, .hf_home = hf_home, .hf_hub_cache = cache_override }, "~/nothere");
    try std.testing.expectEqualStrings(downloads, roots.lmstudio.?);
    try std.testing.expectEqualStrings(cache_override, roots.hf_hub.?);
    try std.testing.expect(roots.local == null);

    // Without HF_HUB_CACHE, HF_HOME/hub is used.
    const roots_hf_home = try discoverRoots(a, io, .{ .home = home, .hf_home = hf_home }, "~/nothere");
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ hf_home, "hub" }), roots_hf_home.hf_hub.?);
}

test "resolvePath maps every listed id back to its file" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    try writeFixture(io, tmp, "lm/pub/repo/model.gguf", "x");
    try writeFixture(io, tmp, "hub/models--unsloth--Q-GGUF/refs/main", "rev1");
    try writeFixture(io, tmp, "hub/models--unsloth--Q-GGUF/snapshots/rev1/sub/m.gguf", "x");

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const roots = Roots{
        .lmstudio = try tmpPath(a, tmp, &.{"lm"}),
        .hf_hub = try tmpPath(a, tmp, &.{"hub"}),
    };

    const lm_path = try resolvePath(std.testing.allocator, io, roots, "lmstudio:pub/repo/model.gguf");
    defer std.testing.allocator.free(lm_path);
    try std.testing.expect(std.mem.endsWith(u8, lm_path, "model.gguf"));
    try std.testing.expect(fileExists(io, lm_path));

    const hf_path = try resolvePath(std.testing.allocator, io, roots, "hf:unsloth/Q-GGUF/sub/m.gguf");
    defer std.testing.allocator.free(hf_path);
    try std.testing.expect(fileExists(io, hf_path));
}

test "resolvePath accepts filenames that contain two dots" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    try writeFixture(io, tmp, "local/model..gguf", "x");

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const roots = Roots{ .local = try tmpPath(a, tmp, &.{"local"}) };

    const path = try resolvePath(std.testing.allocator, io, roots, "local:model..gguf");
    defer std.testing.allocator.free(path);
    try std.testing.expect(fileExists(io, path));
}

test "resolvePath rejects traversal and unknown sources" {
    const roots = Roots{ .local = "/models", .lmstudio = "/lm" };
    try std.testing.expectError(error.ModelNotFound, resolvePath(std.testing.allocator, std.testing.io, roots, "local:../secret.gguf"));
    try std.testing.expectError(error.ModelNotFound, resolvePath(std.testing.allocator, std.testing.io, roots, "lmstudio:pub/../../secret.gguf"));
    try std.testing.expectError(error.ModelNotFound, resolvePath(std.testing.allocator, std.testing.io, roots, "lmstudio:pub\\..\\secret.gguf"));
    try std.testing.expectError(error.ModelNotFound, resolvePath(std.testing.allocator, std.testing.io, roots, "local:.."));
    try std.testing.expectError(error.UnknownModelSource, resolvePath(std.testing.allocator, std.testing.io, roots, "mystery:x.gguf"));
    try std.testing.expectError(error.UnknownModelSource, resolvePath(std.testing.allocator, std.testing.io, roots, "no-colon"));
    try std.testing.expectError(error.ModelNotFound, resolvePath(std.testing.allocator, std.testing.io, roots, "hf:org/repo/x.gguf"));
}

test "listAll qualifies display names that repeat across sources" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    try writeFixture(io, tmp, "local/same.gguf", "x");
    try writeFixture(io, tmp, "lm/p/r/same.gguf", "x");

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var owned = try listAll(std.testing.allocator, io, .{
        .local = try tmpPath(a, tmp, &.{"local"}),
        .lmstudio = try tmpPath(a, tmp, &.{"lm"}),
    });
    defer owned.deinit();
    const models = owned.value().models;
    try std.testing.expectEqual(@as(usize, 2), models.len);
    try std.testing.expectEqualStrings("same (puny)", models[0].display_name);
    try std.testing.expectEqualStrings("same (LM Studio)", models[1].display_name);
}
