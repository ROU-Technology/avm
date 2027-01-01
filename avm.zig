//! avm — Araba Version Manager and toolchain shim.
//!
//! One binary, two personalities, selected by argv[0]:
//!   * invoked as `araba` / `araba-lsp` / `araba-dap` (hardlink/symlink in
//!     ~/.avm/bin): resolve the real tool in strict order and exec it:
//!       1. $ARABA_TOOLCHAIN (bin/<tool>, else <tool> directly)
//!       2. walk up from CWD for .araba/toolchain/bin/<tool>
//!       3. walk up from CWD for .araba-toolchain pin ->
//!          ~/.avm/toolchains/<version>/bin/<tool> (auto-download +
//!          SHA-256 verify + atomic extract if missing, unless
//!          AVM_NO_AUTO_INSTALL=1 or --offline is in the args). A pin that
//!          cannot be satisfied is a hard error — never fall through to a
//!          different version silently.
//!       4. ~/.avm/default toolchain
//!       5. fail non-zero with an actionable message
//!   * invoked as `avm`: manager subcommands (install, use/default, list,
//!     uninstall, which, env, setup-editor, wrapper init).
//!
//! Zero dependencies beyond Zig std (0.16). The tar.gz extractor reads the
//! whole archive into memory (compressed bundles are tens of MB; the
//! simplicity is worth more than the RAM) and implements ustar + GNU
//! longname + prefix fields, rejecting absolute paths and `..` escapes.
//! Windows: process replacement is unavailable there, so the shim spawns
//! and waits, propagating the exit code. Zip bundles are not extracted by
//! avm (use tools/arabaw/arabaw.ps1, which uses tar.exe); the URL is still
//! resolved and printed before the clear unsupported-extraction error.

const std = @import("std");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const avm_version = "0.1.0";

const shim_tools = [_][]const u8{ "araba", "araba-lsp", "araba-dap" };

const Host = struct {
    name: []const u8, // e.g. "linux-x86_64" (in archive file names)
    key: []const u8, // e.g. "linux_x86_64" (in .araba-toolchain)
    archive: []const u8, // e.g. "araba-linux-x86_64.tar.gz"
};

const Pin = struct {
    version: ?[]const u8 = null,
    dist_url: ?[]const u8 = null,
    sha_for_host: ?[]const u8 = null,
};

const Ctx = struct {
    alloc: Allocator,
    io: Io,
    environ_map: *std.process.Environ.Map,
    allow_auto_install: bool = true,
    notes: std.ArrayList(u8) = .empty,

    fn env(self: *Ctx, name: []const u8) ?[]const u8 {
        return self.environ_map.get(name);
    }

    fn note(self: *Ctx, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.allocPrint(self.alloc, fmt, args) catch return;
        self.notes.appendSlice(self.alloc, s) catch return;
        self.notes.append(self.alloc, '\n') catch return;
    }
};

/// Embedded wrapper templates. These are byte-identical copies of
/// tools/arabaw/arabaw{,.ps1} (kept inside this package because @embedFile
/// cannot reach outside it); tools/avm/test_avm.sh asserts they match.
const arabaw_template = @embedFile("arabaw.template");
const arabaw_ps1_template = @embedFile("arabaw.ps1.template");

pub fn main(init: std.process.Init) u8 {
    return realMain(init) catch |err| {
        var buf: [4096]u8 = undefined;
        var w = std.Io.File.stderr().writer(init.io, &buf);
        w.interface.print("avm: error: {t}\n", .{err}) catch {};
        w.interface.flush() catch {};
        return 1;
    };
}

fn realMain(init: std.process.Init) !u8 {
    var ctx = Ctx{ .alloc = init.arena.allocator(), .io = init.io, .environ_map = init.environ_map };
    const args_z = try std.process.Args.toSlice(init.minimal.args, ctx.alloc);
    var args: std.ArrayList([]const u8) = .empty;
    for (args_z) |a| try args.append(ctx.alloc, a);
    const argv = args.items;

    const argv0: []const u8 = if (argv.len > 0) argv[0] else "avm";
    const base = baseName(argv0);
    const tool_base = stripExeSuffix(base);

    for (shim_tools) |t| {
        if (std.mem.eql(u8, tool_base, t)) {
            return shimMain(&ctx, tool_base, argv);
        }
    }
    return managerMain(&ctx, argv);
}

// ---------------------------------------------------------------------------
// Small output helpers
// ---------------------------------------------------------------------------

fn printOut(ctx: *Ctx, comptime fmt: []const u8, args: anytype) void {
    var buf: [8192]u8 = undefined;
    var w = std.Io.File.stdout().writer(ctx.io, &buf);
    w.interface.print(fmt, args) catch {};
    w.interface.flush() catch {};
}

fn printErr(ctx: *Ctx, comptime fmt: []const u8, args: anytype) void {
    var buf: [8192]u8 = undefined;
    var w = std.Io.File.stderr().writer(ctx.io, &buf);
    w.interface.print(fmt, args) catch {};
    w.interface.flush() catch {};
}

// ---------------------------------------------------------------------------
// Path / file helpers (all absolute-path based, via Io.Dir)
// ---------------------------------------------------------------------------

fn baseName(path: []const u8) []const u8 {
    var end = path.len;
    while (end > 0 and (path[end - 1] == '/' or path[end - 1] == '\\')) end -= 1;
    var i = end;
    while (i > 0) {
        i -= 1;
        if (path[i] == '/' or path[i] == '\\') return path[i + 1 .. end];
    }
    return path[0..end];
}

fn stripExeSuffix(name: []const u8) []const u8 {
    if (std.mem.endsWith(u8, name, ".exe")) return name[0 .. name.len - 4];
    return name;
}

fn isWindows() bool {
    return builtin.os.tag == .windows;
}

fn exeFileName(ctx: *Ctx, tool: []const u8) ![]const u8 {
    if (isWindows()) return std.fmt.allocPrint(ctx.alloc, "{s}.exe", .{tool});
    return ctx.alloc.dupe(u8, tool);
}

fn join(ctx: *Ctx, parts: []const []const u8) ![]u8 {
    return std.fs.path.join(ctx.alloc, parts);
}

fn parentDir(path: []const u8) []const u8 {
    return std.fs.path.dirname(path) orelse ".";
}

fn statKind(ctx: *Ctx, path: []const u8) ?std.Io.File.Kind {
    const st = std.Io.Dir.cwd().statFile(ctx.io, path, .{}) catch return null;
    return st.kind;
}

fn existsAny(ctx: *Ctx, path: []const u8) bool {
    return statKind(ctx, path) != null;
}

fn existsFile(ctx: *Ctx, path: []const u8) bool {
    const kind = statKind(ctx, path) orelse return false;
    return kind == .file;
}

fn readFileAbs(ctx: *Ctx, path: []const u8) ![]u8 {
    const parent = parentDir(path);
    const base = std.fs.path.basename(path);
    var dir = try std.Io.Dir.openDirAbsolute(ctx.io, parent, .{});
    defer dir.close(ctx.io);
    return dir.readFileAlloc(ctx.io, base, ctx.alloc, .unlimited);
}

fn mkdirAllAbs(ctx: *Ctx, path: []const u8) !void {
    std.Io.Dir.cwd().createDirPath(ctx.io, path) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
}

fn writeFileAbs(ctx: *Ctx, path: []const u8, data: []const u8) !void {
    const parent = parentDir(path);
    try mkdirAllAbs(ctx, parent);
    var dir = try std.Io.Dir.openDirAbsolute(ctx.io, parent, .{});
    defer dir.close(ctx.io);
    try dir.writeFile(ctx.io, .{
        .sub_path = std.fs.path.basename(path),
        .data = data,
        .flags = .{ .read = true, .truncate = true },
    });
}

fn setExecutable(ctx: *Ctx, path: []const u8, mode: u32) void {
    if (comptime isWindows()) return;
    const parent = parentDir(path);
    var dir = std.Io.Dir.openDirAbsolute(ctx.io, parent, .{}) catch return;
    defer dir.close(ctx.io);
    var file = dir.openFile(ctx.io, std.fs.path.basename(path), .{ .mode = .read_write }) catch return;
    defer file.close(ctx.io);
    file.setPermissions(ctx.io, std.Io.File.Permissions.fromMode(@intCast(mode))) catch {};
}

fn deleteTreeAbs(ctx: *Ctx, path: []const u8) void {
    const parent = parentDir(path);
    var dir = std.Io.Dir.openDirAbsolute(ctx.io, parent, .{}) catch return;
    defer dir.close(ctx.io);
    dir.deleteTree(ctx.io, std.fs.path.basename(path)) catch {};
}

fn deleteFileAbs(ctx: *Ctx, path: []const u8) void {
    const parent = parentDir(path);
    var dir = std.Io.Dir.openDirAbsolute(ctx.io, parent, .{}) catch return;
    defer dir.close(ctx.io);
    dir.deleteFile(ctx.io, std.fs.path.basename(path)) catch {};
}

fn renameAbs(ctx: *Ctx, old_path: []const u8, new_path: []const u8) !void {
    return std.Io.Dir.renameAbsolute(old_path, new_path, ctx.io);
}

fn cwdAlloc(ctx: *Ctx) ![]u8 {
    const p = try std.process.currentPathAlloc(ctx.io, ctx.alloc);
    return p[0..p.len];
}

fn homeDir(ctx: *Ctx) ![]const u8 {
    if (ctx.env("HOME")) |h| if (h.len > 0) return h;
    if (isWindows()) {
        if (ctx.env("USERPROFILE")) |h| if (h.len > 0) return h;
    }
    return error.NoHomeDir;
}

fn avmHome(ctx: *Ctx) ![]const u8 {
    if (ctx.env("AVM_HOME")) |h| if (h.len > 0) return h;
    const home = try homeDir(ctx);
    return join(ctx, &.{ home, ".avm" });
}

fn trimWs(s: []const u8) []const u8 {
    var start: usize = 0;
    var end = s.len;
    while (start < end and std.ascii.isWhitespace(s[start])) start += 1;
    while (end > start and std.ascii.isWhitespace(s[end - 1])) end -= 1;
    return s[start..end];
}

fn normalizeVersion(ctx: *Ctx, raw: []const u8) ![]const u8 {
    var v = trimWs(raw);
    // First whitespace-delimited token only.
    for (v, 0..) |c, i| {
        if (std.ascii.isWhitespace(c)) {
            v = v[0..i];
            break;
        }
    }
    if (v.len > 1 and v[0] == 'v' and std.ascii.isDigit(v[1])) v = v[1..];
    return ctx.alloc.dupe(u8, v);
}

fn hostInfo(ctx: *Ctx) ?Host {
    const os = builtin.os.tag;
    const arch = builtin.cpu.arch;
    const name: []const u8 = switch (os) {
        .linux => switch (arch) {
            .x86_64 => "linux-x86_64",
            .aarch64 => "linux-arm64",
            else => return null,
        },
        .macos => switch (arch) {
            .aarch64 => "macos-arm64",
            .x86_64 => "macos-x86_64",
            else => return null,
        },
        .windows => switch (arch) {
            .x86_64 => "windows-x86_64",
            else => return null,
        },
        else => return null,
    };
    const key = ctx.alloc.dupe(u8, std.mem.replaceOwned(u8, ctx.alloc, name, "-", "_") catch return null) catch return null;
    const archive = std.fmt.allocPrint(ctx.alloc, "araba-{s}{s}", .{ name, if (isWindows()) ".zip" else ".tar.gz" }) catch return null;
    return .{ .name = name, .key = key, .archive = archive };
}

fn randomHex(ctx: *Ctx) ![]const u8 {
    var bytes: [4]u8 = undefined;
    ctx.io.random(&bytes);
    var out: [8]u8 = undefined;
    const hex = "0123456789abcdef";
    for (bytes, 0..) |b, i| {
        out[i * 2] = hex[b >> 4];
        out[i * 2 + 1] = hex[b & 0xf];
    }
    return ctx.alloc.dupe(u8, &out);
}

fn sha256Hex(ctx: *Ctx, data: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    var out: [64]u8 = undefined;
    const hex = "0123456789abcdef";
    for (digest, 0..) |b, i| {
        out[i * 2] = hex[b >> 4];
        out[i * 2 + 1] = hex[b & 0xf];
    }
    return ctx.alloc.dupe(u8, &out);
}

fn lowerDup(ctx: *Ctx, s: []const u8) ![]u8 {
    const out = try ctx.alloc.alloc(u8, s.len);
    for (s, 0..) |c, i| out[i] = std.ascii.toLower(c);
    return out;
}

// ---------------------------------------------------------------------------
// .araba-toolchain parsing (tolerant substring extraction)
// ---------------------------------------------------------------------------

fn cleanComments(ctx: *Ctx, text: []const u8) ![]u8 {
    const buf = try ctx.alloc.dupe(u8, text);
    var i: usize = 0;
    while (i + 1 < buf.len) {
        const preceded = i == 0 or std.ascii.isWhitespace(buf[i - 1]);
        if (preceded and buf[i] == '/' and buf[i + 1] == '/') {
            while (i < buf.len and buf[i] != '\n') : (i += 1) buf[i] = ' ';
            continue;
        }
        i += 1;
    }
    return buf;
}

fn extractField(text: []const u8, field: []const u8) ?[]const u8 {
    const needle = std.fmt.allocPrint(std.heap.page_allocator, ".{s}", .{field}) catch return null;
    defer std.heap.page_allocator.free(needle);
    const idx = std.mem.indexOf(u8, text, needle) orelse return null;
    const rest = text[idx + needle.len ..];
    const eq = std.mem.indexOfScalar(u8, rest, '=') orelse return null;
    const after_eq = rest[eq + 1 ..];
    const q1 = std.mem.indexOfScalar(u8, after_eq, '"') orelse return null;
    const val = after_eq[q1 + 1 ..];
    const q2 = std.mem.indexOfScalar(u8, val, '"') orelse return null;
    return val[0..q2];
}

fn parsePin(ctx: *Ctx, path: []const u8) !Pin {
    const raw = try readFileAbs(ctx, path);
    const text = try cleanComments(ctx, raw);
    var pin = Pin{};
    if (extractField(text, "version")) |v| pin.version = try normalizeVersion(ctx, v);
    if (extractField(text, "dist_url")) |v| pin.dist_url = trimWs(v);
    if (hostInfo(ctx)) |h| {
        if (extractField(text, h.key)) |v| pin.sha_for_host = trimWs(v);
    }
    return pin;
}

fn findPinFile(ctx: *Ctx) !?[]const u8 {
    var dir: []const u8 = try cwdAlloc(ctx);
    while (true) {
        const cand = try join(ctx, &.{ dir, ".araba-toolchain" });
        if (existsFile(ctx, cand)) return cand;
        const parent = std.fs.path.dirname(dir) orelse break;
        if (std.mem.eql(u8, parent, dir)) break;
        dir = parent;
    }
    return null;
}

fn findProjectLocal(ctx: *Ctx, tool: []const u8) !?[]const u8 {
    var dir: []const u8 = try cwdAlloc(ctx);
    while (true) {
        const exe = try exeFileName(ctx, tool);
        const cand = try join(ctx, &.{ dir, ".araba/toolchain/bin", exe });
        if (existsFile(ctx, cand)) return cand;
        const parent = std.fs.path.dirname(dir) orelse break;
        if (std.mem.eql(u8, parent, dir)) break;
        dir = parent;
    }
    return null;
}

// ---------------------------------------------------------------------------
// Downloading (file://, std.http fetch, curl fallback)
// ---------------------------------------------------------------------------

fn stripFileScheme(url: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, url, "file://")) return null;
    var rest = url["file://".len..];
    if (std.mem.startsWith(u8, rest, "localhost/")) rest = rest["localhost".len..];
    return rest;
}

fn downloadBytes(ctx: *Ctx, url: []const u8) ![]u8 {
    if (stripFileScheme(url)) |path| {
        const abs = if (std.fs.path.isAbsolute(path)) path else try join(ctx, &.{ try cwdAlloc(ctx), path });
        return readFileAbs(ctx, abs);
    }
    if (std.mem.startsWith(u8, url, "https://") or std.mem.startsWith(u8, url, "http://")) {
        if (httpFetch(ctx, url)) |bytes| return bytes else |_| {
            printErr(ctx, "avm: std.http fetch failed for {s}; falling back to curl\n", .{url});
            return curlDownload(ctx, url);
        }
    }
    return error.UnsupportedUrlScheme;
}

fn httpFetch(ctx: *Ctx, url: []const u8) ![]u8 {
    var client: std.http.Client = .{ .allocator = ctx.alloc, .io = ctx.io };
    defer client.deinit();
    var aw: std.Io.Writer.Allocating = .init(ctx.alloc);
    const result = try client.fetch(.{
        .location = .{ .url = url },
        .response_writer = &aw.writer,
    });
    if (result.status != .ok) return error.HttpStatus;
    return ctx.alloc.dupe(u8, aw.writer.buffer[0..aw.writer.end]);
}

fn curlDownload(ctx: *Ctx, url: []const u8) ![]u8 {
    const home = try avmHome(ctx);
    try mkdirAllAbs(ctx, home);
    const dest = try join(ctx, &.{ home, try std.fmt.allocPrint(ctx.alloc, ".download-{s}", .{try randomHex(ctx)}) });
    defer deleteFileAbs(ctx, dest);
    var child = std.process.spawn(ctx.io, .{
        .argv = &.{ "curl", "-fsSL", "-o", dest, url },
    }) catch return error.NoCurl;
    const term = child.wait(ctx.io) catch return error.NoCurl;
    switch (term) {
        .exited => |c| if (c != 0) return error.DownloadFailed,
        else => return error.DownloadFailed,
    }
    return readFileAbs(ctx, dest);
}

fn tryDownloadText(ctx: *Ctx, url: []const u8) ?[]const u8 {
    return downloadBytes(ctx, url) catch null;
}

fn parseSums(text: []const u8, archive: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line_raw| {
        const line = trimWs(line_raw);
        if (line.len == 0) continue;
        if (std.mem.indexOf(u8, line, archive) == null) continue;
        // SHA256SUMS format: "<hex>  <name>" or "<hex> *<name>".
        var idx: usize = 0;
        while (idx < line.len and !std.ascii.isWhitespace(line[idx])) idx += 1;
        if (idx == 0 or idx >= line.len) continue;
        return line[0..idx];
    }
    return null;
}

fn defaultDistUrl(ctx: *Ctx, version: []const u8) ![]const u8 {
    return std.fmt.allocPrint(ctx.alloc, "https://github.com/ROU-Technology/araba-dist/releases/download/v{s}", .{version});
}

fn joinUrl(ctx: *Ctx, base: []const u8, leaf: []const u8) ![]const u8 {
    var b = base;
    while (b.len > 0 and b[b.len - 1] == '/') b = b[0 .. b.len - 1];
    return std.fmt.allocPrint(ctx.alloc, "{s}/{s}", .{ b, leaf });
}

// ---------------------------------------------------------------------------
// tar.gz extraction (in-memory ustar parser)
// ---------------------------------------------------------------------------

fn cStrField(field: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, field, 0) orelse field.len;
    return field[0..end];
}

fn parseTarNumber(field: []const u8) u64 {
    if (field.len == 0) return 0;
    // GNU base-256 encoding: high bit of the first byte set, big-endian.
    if (field[0] & 0x80 != 0) {
        var v: u64 = field[0] & 0x7f;
        for (field[1..]) |b| v = (v << 8) | b;
        return v;
    }
    var v: u64 = 0;
    for (field) |c| {
        if (c == 0 or c == ' ') {
            if (v != 0) break;
            continue;
        }
        if (c < '0' or c > '7') break;
        v = v * 8 + (c - '0');
    }
    return v;
}

fn sanitizeTarPath(ctx: *Ctx, raw: []const u8) ![]const u8 {
    var p = raw;
    while (std.mem.startsWith(u8, p, "./")) p = p[2..];
    if (p.len == 0 or p[0] == '/' or p[0] == '\\') return error.UnsafeTarPath;
    if (std.mem.indexOfScalar(u8, p, '\\') != null and std.fs.path.isAbsolute(p)) return error.UnsafeTarPath;
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, p, '/');
    while (it.next()) |comp| {
        if (comp.len == 0 or std.mem.eql(u8, comp, ".")) continue;
        if (std.mem.eql(u8, comp, "..")) return error.UnsafeTarPath;
        try parts.append(ctx.alloc, comp);
    }
    if (parts.items.len == 0) return error.UnsafeTarPath;
    return std.mem.join(ctx.alloc, "/", parts.items);
}

fn extractTarGz(ctx: *Ctx, gz: []const u8, dest_dir: []const u8) !void {
    var in_reader: std.Io.Reader = .fixed(gz);
    const window = try ctx.alloc.alloc(u8, std.compress.flate.max_window_len);
    var decomp = std.compress.flate.Decompress.init(&in_reader, .gzip, window);
    const raw = decomp.reader.allocRemaining(ctx.alloc, .unlimited) catch |err| {
        printErr(ctx, "avm: failed to decompress toolchain archive: {t}\n", .{err});
        return err;
    };

    var long_name: ?[]const u8 = null;
    var offset: usize = 0;
    while (offset + 512 <= raw.len) {
        const header = raw[offset .. offset + 512];
        var all_zero = true;
        for (header) |b| if (b != 0) {
            all_zero = false;
            break;
        };
        if (all_zero) break;

        const size64 = parseTarNumber(header[124..136]);
        const size: usize = @intCast(size64);
        const mode64 = parseTarNumber(header[100..108]);
        const typeflag = header[156];
        const data_start = offset + 512;
        if (data_start + size > raw.len) {
            printErr(ctx, "avm: truncated tar archive\n", .{});
            return error.TruncatedTar;
        }
        const data = raw[data_start .. data_start + size];

        var name = cStrField(header[0..100]);
        // ustar prefix field (offset 345, len 155) when magic is present.
        const is_ustar = std.mem.startsWith(u8, header[257..262], "ustar");
        var prefix: []const u8 = if (is_ustar) cStrField(header[345..500]) else "";
        if (long_name) |ln| {
            name = ln;
            long_name = null;
            prefix = "";
        }

        switch (typeflag) {
            'L' => { // GNU longname for the next entry
                long_name = try ctx.alloc.dupe(u8, trimWs(cStrField(data)));
            },
            'x', 'g' => { // pax extended header: skip
            },
            '5' => { // directory
                // Archives created with `tar -C dir .` start with a `./` entry
                // for the root itself; that names dest_dir and is skipped, not
                // an unsafe path.
                const raw_name = if (prefix.len > 0)
                    try std.fmt.allocPrint(ctx.alloc, "{s}/{s}", .{ prefix, name })
                else
                    name;
                var trimmed = raw_name;
                while (std.mem.startsWith(u8, trimmed, "./")) trimmed = trimmed[2..];
                while (trimmed.len > 0 and trimmed[trimmed.len - 1] == '/') trimmed = trimmed[0 .. trimmed.len - 1];
                // NOTE: no `continue` here — the offset advance below must run
                // for every entry, root included.
                if (trimmed.len != 0 and !std.mem.eql(u8, trimmed, ".")) {
                    const full = try join(ctx, &.{ dest_dir, try sanitizeTarPath(ctx, raw_name) });
                    try mkdirAllAbs(ctx, full);
                }
            },
            '0', 0 => { // regular file
                const joined_name = if (prefix.len > 0)
                    try std.fmt.allocPrint(ctx.alloc, "{s}/{s}", .{ prefix, name })
                else
                    try ctx.alloc.dupe(u8, name);
                const rel = try sanitizeTarPath(ctx, joined_name);
                const full = try join(ctx, &.{ dest_dir, rel });
                const parent = parentDir(full);
                try mkdirAllAbs(ctx, parent);
                var dir = try std.Io.Dir.openDirAbsolute(ctx.io, parent, .{});
                defer dir.close(ctx.io);
                var file = try dir.createFile(ctx.io, std.fs.path.basename(full), .{ .read = true, .truncate = true });
                defer file.close(ctx.io);
                try file.writeStreamingAll(ctx.io, data);
                if (mode64 != 0 and builtin.os.tag != .windows) {
                    file.setPermissions(ctx.io, std.Io.File.Permissions.fromMode(@intCast(mode64 & 0o777))) catch {};
                }
            },
            '1', '2' => { // hard/symbolic link: bundles must not rely on these
                printErr(ctx, "avm: warning: skipping tar link entry '{s}'\n", .{name});
            },
            else => { // unknown type: skip its data (handled by offset math)
            },
        }
        offset = data_start + @as(usize, @intCast((size64 + 511) / 512 * 512));
    }
}

// ---------------------------------------------------------------------------
// install
// ---------------------------------------------------------------------------

fn installToolchain(ctx: *Ctx, version_in: []const u8, dist_url_in: ?[]const u8, expected_sha_in: ?[]const u8) !void {
    const version = try normalizeVersion(ctx, version_in);
    if (version.len == 0) return error.InvalidVersion;

    const home = try avmHome(ctx);
    const toolchains_dir = try join(ctx, &.{ home, "toolchains" });
    const dest = try join(ctx, &.{ toolchains_dir, version });
    const dest_araba = try join(ctx, &.{ dest, "bin", try exeFileName(ctx, "araba") });
    if (existsFile(ctx, dest_araba)) {
        printOut(ctx, "avm: toolchain {s} already installed at {s}\n", .{ version, dest });
        return;
    }

    const host = hostInfo(ctx) orelse {
        printErr(ctx, "avm: unsupported host {s}/{s} (supported: linux-x86_64, linux-arm64, macos-arm64, macos-x86_64, windows-x86_64)\n", .{ @tagName(builtin.os.tag), @tagName(builtin.cpu.arch) });
        return error.UnsupportedHost;
    };
    const dist_url = if (dist_url_in) |u| u else try defaultDistUrl(ctx, version);
    const url = try joinUrl(ctx, dist_url, host.archive);

    if (isWindows()) {
        // Resolve/print the URL correctly, then fail clearly: avm does not
        // extract .zip bundles (arabaw.ps1 does, via tar.exe).
        printErr(ctx, "avm: windows archive URL would be {s}\n", .{url});
        printErr(ctx, "avm: zip extraction is unsupported in avm; use arabaw.ps1 (tar.exe) on Windows\n", .{});
        return error.UnsupportedHost;
    }

    // Expected digest: explicit (pin) argument, else a pin in CWD for this
    // version, else the release SHA256SUMS (best effort).
    var expected: ?[]const u8 = null;
    if (expected_sha_in) |s| {
        const t = trimWs(s);
        if (t.len > 0) expected = t;
    }
    if (expected == null) {
        if (try findPinFile(ctx)) |pin_path| {
            if (parsePin(ctx, pin_path)) |pin| {
                if (pin.sha_for_host) |s| {
                    const t = trimWs(s);
                    const version_ok = pin.version == null or std.mem.eql(u8, pin.version.?, version);
                    if (t.len > 0 and version_ok) expected = t;
                }
            } else |_| {}
        }
    }
    if (expected == null) {
        const sums_url = try joinUrl(ctx, dist_url, try std.fmt.allocPrint(ctx.alloc, "araba-{s}-SHA256SUMS", .{host.name}));
        if (tryDownloadText(ctx, sums_url)) |sums| {
            if (parseSums(sums, host.archive)) |digest| expected = digest;
        }
    }

    printErr(ctx, "avm: downloading {s}\n", .{url});
    const bytes = try downloadBytes(ctx, url);

    if (expected) |exp| {
        const actual = try sha256Hex(ctx, bytes);
        const exp_norm = try lowerDup(ctx, trimWs(exp));
        if (!std.mem.eql(u8, actual, exp_norm)) {
            printErr(ctx, "avm: SHA-256 mismatch for {s}\n  expected {s}\n  got      {s}\n  (nothing extracted)\n", .{ host.archive, exp_norm, actual });
            return error.ShaMismatch;
        }
        printErr(ctx, "avm: SHA-256 verified\n", .{});
    } else {
        printErr(ctx, "avm: warning: no SHA-256 available for {s}; installing unverified\n", .{host.archive});
    }

    try mkdirAllAbs(ctx, toolchains_dir);
    const tmp_dir = try join(ctx, &.{ toolchains_dir, try std.fmt.allocPrint(ctx.alloc, ".tmp-{s}-{s}", .{ version, try randomHex(ctx) }) });
    try mkdirAllAbs(ctx, tmp_dir);
    errdefer deleteTreeAbs(ctx, tmp_dir);

    try extractTarGz(ctx, bytes, tmp_dir);

    // Bundle root: tmp_dir itself, or a single wrapping directory.
    var bundle_root: []const u8 = tmp_dir;
    {
        const probe = try join(ctx, &.{ tmp_dir, "bin", try exeFileName(ctx, "araba") });
        if (!existsFile(ctx, probe)) {
            var found: ?[]const u8 = null;
            var dir = try std.Io.Dir.openDirAbsolute(ctx.io, tmp_dir, .{ .iterate = true });
            defer dir.close(ctx.io);
            var it = dir.iterate();
            while (true) {
                const entry = it.next(ctx.io) catch break orelse break;
                if (entry.kind != .directory and entry.kind != .sym_link) continue;
                const cand = try join(ctx, &.{ entry.name, "bin", try exeFileName(ctx, "araba") });
                const cand_full = try join(ctx, &.{ tmp_dir, cand });
                if (existsFile(ctx, cand_full)) {
                    found = try join(ctx, &.{ tmp_dir, entry.name });
                    break;
                }
            }
            if (found) |f| {
                bundle_root = f;
            } else {
                printErr(ctx, "avm: archive {s} does not contain bin/araba\n", .{host.archive});
                return error.InvalidBundle;
            }
        }
    }

    if (existsAny(ctx, dest)) {
        printErr(ctx, "avm: toolchain {s} appeared during install; keeping existing at {s}\n", .{ version, dest });
        deleteTreeAbs(ctx, tmp_dir);
        return;
    }
    try renameAbs(ctx, bundle_root, dest);
    if (!std.mem.eql(u8, bundle_root, tmp_dir)) deleteTreeAbs(ctx, tmp_dir);
    // Belt and braces: tools are shipped executable; ensure it bit-for-bit.
    for (shim_tools) |t| {
        const p = try join(ctx, &.{ dest, "bin", try exeFileName(ctx, t) });
        if (existsFile(ctx, p)) setExecutable(ctx, p, 0o755);
    }
    printOut(ctx, "avm: installed toolchain {s} to {s}\n", .{ version, dest });
}

// ---------------------------------------------------------------------------
// Resolution (shared by shim, which, wrapper-init version probe)
// ---------------------------------------------------------------------------

fn resolveDefaultVersion(ctx: *Ctx) !?[]const u8 {
    const home = try avmHome(ctx);
    const def_path = try join(ctx, &.{ home, "default" });
    const kind = statKind(ctx, def_path) orelse return null;
    if (kind == .directory) {
        // Symlink (followed by stat) to a toolchain dir: version is basename.
        const real = std.Io.Dir.realPathFileAbsoluteAlloc(ctx.io, def_path, ctx.alloc) catch return null;
        return try normalizeVersion(ctx, baseName(real[0..real.len]));
    }
    const text = readFileAbs(ctx, def_path) catch return null;
    const v = try normalizeVersion(ctx, text);
    if (v.len == 0) return null;
    return v;
}

const ResolveMode = enum { shim, query };

fn resolveTool(ctx: *Ctx, tool: []const u8, mode: ResolveMode) !?[]const u8 {
    const exe = try exeFileName(ctx, tool);

    // 1. $ARABA_TOOLCHAIN
    if (ctx.env("ARABA_TOOLCHAIN")) |tc| {
        if (tc.len > 0) {
            const cand1 = try join(ctx, &.{ tc, "bin", exe });
            if (existsFile(ctx, cand1)) return cand1;
            ctx.note("  $ARABA_TOOLCHAIN/bin/{s} — not found", .{exe});
            const cand2 = try join(ctx, &.{ tc, exe });
            if (existsFile(ctx, cand2)) return cand2;
            ctx.note("  $ARABA_TOOLCHAIN/{s} — not found", .{exe});
        }
    } else {
        ctx.note("  $ARABA_TOOLCHAIN — unset", .{});
    }

    // 2. Project-local .araba/toolchain/bin (walk up from CWD)
    if (try findProjectLocal(ctx, tool)) |p| return p;
    ctx.note("  ./.araba/toolchain/bin/{s} (walked up from CWD) — not found", .{exe});

    // 3. .araba-toolchain pin (walk up from CWD)
    const home = try avmHome(ctx);
    if (try findPinFile(ctx)) |pin_path| {
        const pin = parsePin(ctx, pin_path) catch blk: {
            ctx.note("  {s} — could not parse", .{pin_path});
            break :blk Pin{};
        };
        if (pin.version) |version| {
            const cached = try join(ctx, &.{ home, "toolchains", version, "bin", exe });
            if (existsFile(ctx, cached)) return cached;
            ctx.note("  toolchain {s} from {s} — not installed ({s})", .{ version, pin_path, cached });
            if (mode == .shim and ctx.allow_auto_install) {
                installToolchain(ctx, version, pin.dist_url, pin.sha_for_host) catch |err| {
                    ctx.note("  auto-install of {s} failed ({t})", .{ version, err });
                };
                if (existsFile(ctx, cached)) return cached;
            }
            // A pin that cannot be satisfied must not fall through to the
            // default toolchain (that would silently run another version).
            return null;
        }
        ctx.note("  {s} — no .version field; ignoring pin", .{pin_path});
    } else {
        ctx.note("  .araba-toolchain (walked up from CWD) — not found", .{});
    }

    // 4. Default toolchain
    if (try resolveDefaultVersion(ctx)) |version| {
        const cand = try join(ctx, &.{ home, "toolchains", version, "bin", exe });
        if (existsFile(ctx, cand)) return cand;
        ctx.note("  ~/.avm/default toolchain {s} — {s} not found", .{ version, cand });
    } else {
        ctx.note("  ~/.avm/default — not set (run: avm use <version>)", .{});
    }

    return null;
}

// ---------------------------------------------------------------------------
// Shim mode
// ---------------------------------------------------------------------------

fn shimMain(ctx: *Ctx, tool: []const u8, argv: []const []const u8) !u8 {
    var offline = false;
    for (argv[1..]) |a| {
        if (std.mem.eql(u8, a, "--offline")) offline = true;
    }
    const no_auto = ctx.env("AVM_NO_AUTO_INSTALL") != null and std.mem.eql(u8, ctx.env("AVM_NO_AUTO_INSTALL").?, "1");
    ctx.allow_auto_install = !offline and !no_auto;

    const resolved = try resolveTool(ctx, tool, .shim);
    if (resolved == null) {
        printErr(ctx, "avm: cannot find '{s}' to run.\nsearched (strict order):\n", .{tool});
        if (ctx.notes.items.len > 0) printErr(ctx, "{s}", .{ctx.notes.items});
        printErr(ctx, "fix: run `avm install <version>` (or ./arabaw setup in a pinned project),\n     set ARABA_TOOLCHAIN, or place a toolchain at .araba/toolchain/bin/{s}.\n", .{tool});
        return 1;
    }
    const path = resolved.?;

    var exec_argv: std.ArrayList([]const u8) = .empty;
    try exec_argv.append(ctx.alloc, path);
    for (argv[1..]) |a| try exec_argv.append(ctx.alloc, a);

    if (std.process.can_replace) {
        const replaced: std.process.ReplaceError!void = std.process.replace(ctx.io, .{ .argv = exec_argv.items });
        replaced catch |err| {
            printErr(ctx, "avm: failed to exec {s}: {t}\n", .{ path, err });
            return 1;
        };
        unreachable;
    } else {
        // Windows path: spawn + wait, propagate the child's exit code.
        var child = std.process.spawn(ctx.io, .{ .argv = exec_argv.items }) catch |err| {
            printErr(ctx, "avm: failed to spawn {s}: {t}\n", .{ path, err });
            return 1;
        };
        const term = child.wait(ctx.io) catch return 1;
        return switch (term) {
            .exited => |code| code,
            .signal => |sig| blk: {
                printErr(ctx, "avm: {s} terminated by signal {t}\n", .{ path, sig });
                break :blk 1;
            },
            else => 1,
        };
    }
}

// ---------------------------------------------------------------------------
// Manager subcommands
// ---------------------------------------------------------------------------

fn usageText() []const u8 {
    return
    \\avm — Araba Version Manager
    \\
    \\Usage:
    \\  avm install <version> [--dist-url <url>]   download + install a toolchain
    \\  avm use <version> | avm default <version>  set the default toolchain
    \\  avm list                                   list installed toolchains
    \\  avm uninstall <version> [--force]          remove a toolchain
    \\  avm which [araba|araba-lsp|araba-dap]      print the resolved tool path
    \\  avm env [--shell bash|zsh|fish|powershell] print PATH setup snippet
    \\  avm setup-editor [zed|vscode|winc]         print editor LSP config
    \\  avm wrapper init [--version <ver>]         write ./arabaw + ./.araba-toolchain
    \\
    \\Shims: install this binary as ~/.avm/bin/araba{,-lsp,-dap} (or put
    \\~/.avm/bin on PATH); the shim resolves $ARABA_TOOLCHAIN, then
    \\.araba/toolchain/bin, then the .araba-toolchain pin, then the default.
    \\
    ;
}

fn findFlagValue(args: []const []const u8, name: []const u8) ?[]const u8 {
    for (args, 0..) |a, i| {
        if (std.mem.eql(u8, a, name)) {
            if (i + 1 < args.len) return args[i + 1];
            return null;
        }
        const prefix = std.fmt.allocPrint(std.heap.page_allocator, "{s}=", .{name}) catch continue;
        defer std.heap.page_allocator.free(prefix);
        if (std.mem.startsWith(u8, a, prefix)) return a[prefix.len..];
    }
    return null;
}

fn firstPositional(args: []const []const u8, flags_with_value: []const []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.startsWith(u8, a, "--")) {
            var consumes = false;
            for (flags_with_value) |f| {
                if (std.mem.eql(u8, a, f)) consumes = true;
            }
            if (consumes) i += 1;
            continue;
        }
        if (a.len > 0 and a[0] == '-') continue;
        return a;
    }
    return null;
}

fn cmdInstall(ctx: *Ctx, args: []const []const u8) !u8 {
    const version = firstPositional(args, &.{"--dist-url"}) orelse {
        printErr(ctx, "usage: avm install <version> [--dist-url <url>]\n", .{});
        return 1;
    };
    const dist_url = findFlagValue(args, "--dist-url");
    installToolchain(ctx, version, dist_url, null) catch return 1;
    return 0;
}

fn cmdUse(ctx: *Ctx, args: []const []const u8) !u8 {
    const version_raw = firstPositional(args, &.{}) orelse {
        printErr(ctx, "usage: avm use <version>\n", .{});
        return 1;
    };
    const version = try normalizeVersion(ctx, version_raw);
    const home = try avmHome(ctx);
    try mkdirAllAbs(ctx, try join(ctx, &.{ home, "bin" }));
    const def_path = try join(ctx, &.{ home, "default" });
    try writeFileAbs(ctx, def_path, try std.fmt.allocPrint(ctx.alloc, "{s}\n", .{version}));
    const tool_path = try join(ctx, &.{ home, "toolchains", version, "bin", try exeFileName(ctx, "araba") });
    if (!existsFile(ctx, tool_path)) {
        printErr(ctx, "avm: warning: toolchain {s} is not installed yet (run: avm install {s})\n", .{ version, version });
    }
    printOut(ctx, "avm: default toolchain set to {s}\n", .{version});
    return 0;
}

fn cmdList(ctx: *Ctx) !u8 {
    const home = try avmHome(ctx);
    const toolchains_dir = try join(ctx, &.{ home, "toolchains" });
    const def_version = try resolveDefaultVersion(ctx);
    var dir = std.Io.Dir.openDirAbsolute(ctx.io, toolchains_dir, .{ .iterate = true }) catch {
        printOut(ctx, "no toolchains installed (run: avm install <version>)\n", .{});
        return 0;
    };
    defer dir.close(ctx.io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (true) {
        const entry = it.next(ctx.io) catch break orelse break;
        if (entry.name.len == 0 or entry.name[0] == '.') continue;
        if (entry.kind != .directory and entry.kind != .sym_link) continue;
        try names.append(ctx.alloc, try ctx.alloc.dupe(u8, entry.name));
    }
    if (names.items.len == 0) {
        printOut(ctx, "no toolchains installed (run: avm install <version>)\n", .{});
        return 0;
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
    for (names.items) |name| {
        const is_def = def_version != null and std.mem.eql(u8, def_version.?, name);
        if (is_def) {
            printOut(ctx, "{s} (default)\n", .{name});
        } else {
            printOut(ctx, "{s}\n", .{name});
        }
    }
    return 0;
}

fn cmdUninstall(ctx: *Ctx, args: []const []const u8) !u8 {
    var force = false;
    for (args) |a| if (std.mem.eql(u8, a, "--force")) {
        force = true;
    };
    const version_raw = firstPositional(args, &.{}) orelse {
        printErr(ctx, "usage: avm uninstall <version> [--force]\n", .{});
        return 1;
    };
    const version = try normalizeVersion(ctx, version_raw);
    if (!force) {
        if (try resolveDefaultVersion(ctx)) |def| {
            if (std.mem.eql(u8, def, version)) {
                printErr(ctx, "avm: '{s}' is the default toolchain; switch first (`avm use <other>`) or pass --force\n", .{version});
                return 1;
            }
        }
    }
    const home = try avmHome(ctx);
    const dest = try join(ctx, &.{ home, "toolchains", version });
    if (!existsAny(ctx, dest)) {
        printErr(ctx, "avm: toolchain {s} is not installed\n", .{version});
        return 1;
    }
    deleteTreeAbs(ctx, dest);
    printOut(ctx, "avm: removed toolchain {s}\n", .{version});
    return 0;
}

fn validToolName(tool: []const u8) bool {
    for (shim_tools) |t| if (std.mem.eql(u8, tool, t)) return true;
    return false;
}

fn cmdWhich(ctx: *Ctx, args: []const []const u8) !u8 {
    const tool = firstPositional(args, &.{}) orelse "araba";
    if (!validToolName(tool)) {
        printErr(ctx, "avm: unknown tool '{s}' (expected araba, araba-lsp, or araba-dap)\n", .{tool});
        return 1;
    }
    const resolved = try resolveTool(ctx, tool, .query);
    if (resolved == null) {
        printErr(ctx, "avm: no {s} found. searched:\n", .{tool});
        if (ctx.notes.items.len > 0) printErr(ctx, "{s}", .{ctx.notes.items});
        return 1;
    }
    printOut(ctx, "{s}\n", .{resolved.?});
    return 0;
}

fn cmdEnv(ctx: *Ctx, args: []const []const u8) !u8 {
    const shell_arg = findFlagValue(args, "--shell");
    const shell: Shell = blk: {
        if (shell_arg) |s| break :blk normalizeShell(s);
        if (ctx.env("SHELL")) |sh| break :blk normalizeShell(sh);
        break :blk .bash;
    };
    const home = try avmHome(ctx);
    const home_dir = homeDir(ctx) catch "";
    const is_homed_avm = home_dir.len > 0 and std.mem.eql(u8, home, join(ctx, &.{ home_dir, ".avm" }) catch "");
    const bin_display = if (is_homed_avm) "$HOME/.avm/bin" else try join(ctx, &.{ home, "bin" });

    switch (shell) {
        .fish => printOut(ctx, "set -gx PATH \"{s}\" $PATH\n", .{bin_display}),
        .powershell => {
            const ps_bin = if (is_homed_avm) "$HOME\\.avm\\bin" else try join(ctx, &.{ home, "bin" });
            printOut(ctx, "$env:PATH = \"{s};\" + $env:PATH\n", .{ps_bin});
        },
        else => printOut(ctx, "export PATH=\"{s}:$PATH\"\n", .{bin_display}),
    }
    return 0;
}

const Shell = enum { bash, zsh, fish, powershell };

fn normalizeShell(s: []const u8) Shell {
    const b = baseName(s);
    if (std.mem.indexOf(u8, b, "fish") != null) return .fish;
    if (std.mem.indexOf(u8, b, "powershell") != null or std.mem.indexOf(u8, b, "pwsh") != null) return .powershell;
    if (std.mem.indexOf(u8, b, "zsh") != null) return .zsh;
    return .bash;
}

fn cmdSetupEditor(ctx: *Ctx, args: []const []const u8) !u8 {
    const home = try avmHome(ctx);
    const lsp_path = try join(ctx, &.{ home, "bin", try exeFileName(ctx, "araba-lsp") });
    const editor = firstPositional(args, &.{});

    const print_zed = struct {
        fn f(c: *Ctx, p: []const u8) void {
            printOut(c, "# Zed: set lsp.araba-lsp.binary.path — merge into ~/.config/zed/settings.json (or <project>/.zed/settings.json):\n", .{});
            printOut(c, "{{\n  \"lsp\": {{\n    \"araba-lsp\": {{\n      \"binary\": {{\n        \"path\": \"{s}\"\n      }}\n    }}\n  }}\n}}\n", .{p});
        }
    }.f;
    const print_vscode = struct {
        fn f(c: *Ctx, p: []const u8) void {
            printOut(c, "# VS Code: merge into user settings.json:\n", .{});
            printOut(c, "{{\n  \"araba.lsp.path\": \"{s}\"\n}}\n", .{p});
        }
    }.f;
    const print_winc = struct {
        fn f(c: *Ctx, p: []const u8) void {
            _ = p;
            printOut(c, "# Winc: no LSP path setting needed — the plugin finds araba-lsp via\n", .{});
            printOut(c, "# its localBin list (.araba/toolchain/bin, zig-out/bin) and then PATH.\n", .{});
            printOut(c, "# Ensure the avm shims are on PATH (`avm env` snippet in your shell\n", .{});
            printOut(c, "# profile, then restart Winc). Per-project ./arabaw lsp also works.\n", .{});
        }
    }.f;

    if (editor) |e| {
        if (std.mem.eql(u8, e, "zed")) {
            print_zed(ctx, lsp_path);
        } else if (std.mem.eql(u8, e, "vscode")) {
            print_vscode(ctx, lsp_path);
        } else if (std.mem.eql(u8, e, "winc")) {
            print_winc(ctx, lsp_path);
        } else {
            printErr(ctx, "usage: avm setup-editor [zed|vscode|winc]\n", .{});
            return 1;
        }
    } else {
        print_zed(ctx, lsp_path);
        printOut(ctx, "\n", .{});
        print_vscode(ctx, lsp_path);
        printOut(ctx, "\n", .{});
        print_winc(ctx, lsp_path);
    }
    return 0;
}

fn probeDefaultVersion(ctx: *Ctx) ?[]const u8 {
    const version_opt = resolveDefaultVersion(ctx) catch return null;
    const version = version_opt orelse return null;
    const home = avmHome(ctx) catch return null;
    const exe = exeFileName(ctx, "araba") catch return null;
    const tool_path = join(ctx, &.{ home, "toolchains", version, "bin", exe }) catch return null;
    if (!existsFile(ctx, tool_path)) return null;
    const result = std.process.run(ctx.alloc, ctx.io, .{
        .argv = &.{ tool_path, "--version" },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch return null;
    // First token that looks like an x.y.z version.
    var tokens = std.mem.tokenizeAny(u8, result.stdout, " \t\r\n");
    while (tokens.next()) |tok| {
        if (tok.len >= 3 and std.ascii.isDigit(tok[0])) {
            var has_dot = false;
            var ok = true;
            for (tok) |c| {
                if (c == '.') has_dot = true;
                if (!(std.ascii.isDigit(c) or c == '.' or std.ascii.isAlphanumeric(c) or c == '-' or c == '+')) ok = false;
            }
            if (ok and has_dot) return normalizeVersion(ctx, tok) catch null;
        }
    }
    return null;
}

fn cmdWrapperInit(ctx: *Ctx, args: []const []const u8) !u8 {
    const version: []const u8 = blk: {
        if (findFlagValue(args, "--version")) |v| {
            const n = try normalizeVersion(ctx, v);
            if (n.len > 0) break :blk n;
        }
        if (probeDefaultVersion(ctx)) |v| break :blk v;
        break :blk "0.1.0";
    };
    const dist_url = try defaultDistUrl(ctx, version);

    // Best-effort digest for the current host from the release SHA256SUMS.
    var digests = std.StringHashMap([]const u8).init(ctx.alloc);
    const host_keys = [_][]const u8{ "linux_x86_64", "linux_arm64", "macos_arm64", "macos_x86_64", "windows_x86_64" };
    for (host_keys) |k| try digests.put(k, "");
    const skip_fetch = ctx.env("AVM_WRAPPER_SKIP_SHA_FETCH") != null and std.mem.eql(u8, ctx.env("AVM_WRAPPER_SKIP_SHA_FETCH").?, "1");
    if (!skip_fetch) {
        if (hostInfo(ctx)) |h| {
            const sums_url = try joinUrl(ctx, dist_url, try std.fmt.allocPrint(ctx.alloc, "araba-{s}-SHA256SUMS", .{h.name}));
            if (tryDownloadText(ctx, sums_url)) |sums| {
                if (parseSums(sums, h.archive)) |d| try digests.put(h.key, d);
            }
        }
    }

    var pin_text: std.ArrayList(u8) = .empty;
    const aw = ctx.alloc;
    try pin_text.appendSlice(aw, ".{\n");
    try pin_text.appendSlice(aw, "    // Generated by `avm wrapper init`. Empty sha256 digests mean\n    // \"unverified\": fill via the release araba-<host>-SHA256SUMS.\n");
    try pin_text.appendSlice(aw, try std.fmt.allocPrint(aw, "    .version = \"{s}\",\n", .{version}));
    try pin_text.appendSlice(aw, try std.fmt.allocPrint(aw, "    .dist_url = \"{s}\",\n", .{dist_url}));
    try pin_text.appendSlice(aw, "    .sha256 = .{\n");
    for (host_keys) |k| {
        const d = digests.get(k) orelse "";
        if (d.len == 0) {
            try pin_text.appendSlice(aw, try std.fmt.allocPrint(aw, "        // fill via avm install or release SHA256SUMS\n        .{s} = \"\",\n", .{k}));
        } else {
            try pin_text.appendSlice(aw, try std.fmt.allocPrint(aw, "        .{s} = \"{s}\",\n", .{ k, d }));
        }
    }
    try pin_text.appendSlice(aw, "    },\n}\n");

    const cwd = try cwdAlloc(ctx);
    const arabaw_path = try join(ctx, &.{ cwd, "arabaw" });
    const ps1_path = try join(ctx, &.{ cwd, "arabaw.ps1" });
    const pin_path = try join(ctx, &.{ cwd, ".araba-toolchain" });

    try writeFileAbs(ctx, arabaw_path, arabaw_template);
    setExecutable(ctx, arabaw_path, 0o755);
    try writeFileAbs(ctx, ps1_path, arabaw_ps1_template);
    try writeFileAbs(ctx, pin_path, pin_text.items);

    printOut(ctx, "avm: wrote {s}\n", .{arabaw_path});
    printOut(ctx, "avm: wrote {s}\n", .{ps1_path});
    printOut(ctx, "avm: wrote {s} (version {s})\n", .{ pin_path, version });
    return 0;
}

fn managerMain(ctx: *Ctx, argv: []const []const u8) !u8 {
    if (argv.len < 2) {
        printOut(ctx, "{s}", .{usageText()});
        return 0;
    }
    const cmd = argv[1];
    const rest = argv[2..];

    if (std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h") or std.mem.eql(u8, cmd, "help")) {
        printOut(ctx, "{s}", .{usageText()});
        return 0;
    }
    if (std.mem.eql(u8, cmd, "--version") or std.mem.eql(u8, cmd, "-V")) {
        printOut(ctx, "avm {s} (Araba version manager)\n", .{avm_version});
        return 0;
    }
    if (std.mem.eql(u8, cmd, "install")) return cmdInstall(ctx, rest);
    if (std.mem.eql(u8, cmd, "use") or std.mem.eql(u8, cmd, "default")) return cmdUse(ctx, rest);
    if (std.mem.eql(u8, cmd, "list")) return cmdList(ctx);
    if (std.mem.eql(u8, cmd, "uninstall")) return cmdUninstall(ctx, rest);
    if (std.mem.eql(u8, cmd, "which")) return cmdWhich(ctx, rest);
    if (std.mem.eql(u8, cmd, "env")) return cmdEnv(ctx, rest);
    if (std.mem.eql(u8, cmd, "setup-editor")) return cmdSetupEditor(ctx, rest);
    if (std.mem.eql(u8, cmd, "wrapper")) {
        if (rest.len > 0 and std.mem.eql(u8, rest[0], "init")) return cmdWrapperInit(ctx, rest[1..]);
        printErr(ctx, "usage: avm wrapper init [--version <ver>]\n", .{});
        return 1;
    }
    printErr(ctx, "avm: unknown subcommand '{s}'\n\n{s}", .{ cmd, usageText() });
    return 1;
}
