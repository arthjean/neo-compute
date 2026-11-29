//! The type of a document and the application that opens it (US-124):
//! the shared-mime-info database of the XDG data directories (`globs2`,
//! then `magic` on the file's first bytes, with `aliases` and
//! `subclasses`), and the default application of the XDG MIME Applications
//! Associations specification (the chain of `mimeapps.list` files).
//! Nothing here runs a program: the launcher starts the application it
//! names (common/launch.zig).

const std = @import("std");
const linux = std.os.linux;
const desktop = @import("desktop.zig");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

/// Bytes of a document `magic` reads.
pub const head_bytes = 16 * 1024;

/// Types that run code rather than show a document (FR-25): executables,
/// libraries, scripts (shared-mime-info makes them subclasses of
/// `application/x-executable`), desktop entries and AppImages.
const program_types = [_][]const u8{
    "application/x-executable",
    "application/x-pie-executable",
    "application/x-sharedlib",
    "application/x-shellscript",
    "text/x-shellscript",
    "application/x-desktop",
    "application/vnd.appimage",
    "application/x-iso9660-appimage",
    "application/x-ms-dos-executable",
    "application/x-msdownload",
    "application/x-msi",
    // What the core refuses by extension (`.lnk`, `.url`, `.bat`, `.jar`),
    // read here from the content of a file whose name does not say it.
    "application/x-ms-shortcut",
    "application/x-mswinurl",
    "application/x-bat",
    "application/java-archive",
};

const Glob = struct { weight: u16, type: []const u8, pattern: []const u8, case_sensitive: bool };

const Rule = struct {
    indent: u16,
    offset: u32,
    range: u32,
    value: []const u8,
    mask: ?[]const u8,
};

const Section = struct { priority: u16, type: []const u8, rules: []const Rule };

pub const Database = struct {
    globs: []const Glob = &.{},
    magic: []const Section = &.{},
    /// Alias to canonical type.
    aliases: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// Type to its declared parents.
    parents: std.StringHashMapUnmanaged([]const []const u8) = .empty,

    /// The database of every data directory, the most important first.
    pub fn load(arena: Allocator, env: *const Environ.Map) !Database {
        var db: Database = .{};
        var globs: std.ArrayList(Glob) = .empty;
        var magic: std.ArrayList(Section) = .empty;
        // `__NOGLOBS__` in a more important directory drops the globs of
        // the less important ones for that type.
        var noglobs: std.StringHashMapUnmanaged(void) = .empty;
        for (desktop.dataDirs(arena, env)) |dir| {
            const mime_dir = try std.fs.path.join(arena, &.{ dir, "mime" });
            var dir_noglobs: std.StringHashMapUnmanaged(void) = .empty;
            if (desktop.readFile(arena, try std.fs.path.join(arena, &.{ mime_dir, "globs2" }), 4 << 20)) |text|
                try parseGlobs(arena, text, &globs, &noglobs, &dir_noglobs);
            var it = dir_noglobs.keyIterator();
            while (it.next()) |k| try noglobs.put(arena, k.*, {});
            if (desktop.readFile(arena, try std.fs.path.join(arena, &.{ mime_dir, "magic" }), 8 << 20)) |bytes|
                parseMagic(arena, bytes, &magic) catch {};
            if (desktop.readFile(arena, try std.fs.path.join(arena, &.{ mime_dir, "aliases" }), 4 << 20)) |text| {
                var lines = std.mem.tokenizeScalar(u8, text, '\n');
                while (lines.next()) |line| {
                    var f = std.mem.tokenizeScalar(u8, line, ' ');
                    const alias = f.next() orelse continue;
                    const canonical = f.next() orelse continue;
                    const r = try db.aliases.getOrPut(arena, alias);
                    if (!r.found_existing) r.value_ptr.* = canonical;
                }
            }
            if (desktop.readFile(arena, try std.fs.path.join(arena, &.{ mime_dir, "subclasses" }), 4 << 20)) |text| {
                var lines = std.mem.tokenizeScalar(u8, text, '\n');
                while (lines.next()) |line| {
                    var f = std.mem.tokenizeScalar(u8, line, ' ');
                    const child = f.next() orelse continue;
                    const parent = f.next() orelse continue;
                    const r = try db.parents.getOrPut(arena, child);
                    const old: []const []const u8 = if (r.found_existing) r.value_ptr.* else &.{};
                    for (old) |p| {
                        if (std.mem.eql(u8, p, parent)) break;
                    } else r.value_ptr.* = try std.mem.concat(arena, []const u8, &.{ old, &.{parent} });
                }
            }
        }
        db.globs = globs.items;
        // Highest priority first, the order of the files for equal ones.
        std.mem.sort(Section, magic.items, {}, struct {
            fn more(_: void, a: Section, b: Section) bool {
                return a.priority > b.priority;
            }
        }.more);
        db.magic = magic.items;
        return db;
    }

    pub fn unalias(db: *const Database, t: []const u8) []const u8 {
        return db.aliases.get(t) orelse t;
    }

    /// The type of the file named `name` from its glob patterns, or null:
    /// the highest weight, then the longest pattern.
    pub fn byName(db: *const Database, arena: Allocator, name: []const u8) ?[]const u8 {
        const lower = std.ascii.allocLowerString(arena, name) catch return null;
        var best: ?Glob = null;
        for (db.globs) |g| {
            if (!globMatch(g.pattern, if (g.case_sensitive) name else lower)) continue;
            if (best) |b| {
                if (g.weight < b.weight or (g.weight == b.weight and g.pattern.len <= b.pattern.len)) continue;
            }
            best = g;
        }
        return if (best) |b| db.unalias(b.type) else null;
    }

    /// The type `magic` gives the first bytes of a file, or null.
    pub fn byContent(db: *const Database, data: []const u8) ?[]const u8 {
        for (db.magic) |s| {
            for (s.rules, 0..) |r, i| {
                if (r.indent == 0 and ruleTree(s.rules, i, data)) return db.unalias(s.type);
            }
        }
        return null;
    }

    /// The type of a file: its name's globs, else its first bytes'
    /// `magic`, else `text/plain` for text and `application/octet-stream`
    /// otherwise, as shared-mime-info recommends.
    pub fn typeOf(db: *const Database, arena: Allocator, path: []const u8, head: []const u8) []const u8 {
        if (db.byName(arena, std.fs.path.basename(path))) |t| return t;
        if (db.byContent(head)) |t| return t;
        return if (looksLikeText(head)) "text/plain" else "application/octet-stream";
    }

    /// `t` and every type it is a subclass of, nearest first: the declared
    /// parents, and `text/plain` for any `text/*` (implicit in the
    /// specification). `application/octet-stream` is left out: an
    /// application for any bytes is no default for a document.
    pub fn ancestry(db: *const Database, arena: Allocator, t: []const u8) []const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        out.append(arena, db.unalias(t)) catch return out.items;
        var i: usize = 0;
        while (i < out.items.len and out.items.len < 32) : (i += 1) {
            const cur = out.items[i];
            const declared = db.parents.get(cur) orelse &.{};
            const implicit: []const []const u8 = if (std.mem.startsWith(u8, cur, "text/") and !std.mem.eql(u8, cur, "text/plain")) &.{"text/plain"} else &.{};
            for ([_][]const []const u8{ declared, implicit }) |list| for (list) |p| {
                const canon = db.unalias(p);
                if (std.mem.eql(u8, canon, "application/octet-stream")) continue;
                for (out.items) |have| {
                    if (std.mem.eql(u8, have, canon)) break;
                } else out.append(arena, canon) catch return out.items;
            };
        }
        return out.items;
    }

    /// The program type `t` is, or is a subclass of, or null (FR-25).
    pub fn programType(db: *const Database, arena: Allocator, t: []const u8) ?[]const u8 {
        for (db.ancestry(arena, t)) |a| for (program_types) |p| if (std.mem.eql(u8, a, p)) return t;
        return null;
    }
};

fn looksLikeText(data: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(data[0..utf8Cut(data)])) return false;
    for (data) |c| if (c < 0x20 and c != '\t' and c != '\n' and c != '\r' and c != 0x0c and c != 0x1b) return false;
    return true;
}

/// The length of `data` without a UTF-8 sequence cut at its end (a head
/// read stops anywhere).
fn utf8Cut(data: []const u8) usize {
    var n = data.len;
    var back: usize = 0;
    while (n > 0 and back < 4 and data[n - 1] & 0xC0 == 0x80) {
        n -= 1;
        back += 1;
    }
    if (n > 0 and data[n - 1] >= 0xC0) {
        const want = std.unicode.utf8ByteSequenceLength(data[n - 1]) catch return data.len;
        if (want > back + 1) return n - 1;
    }
    return data.len;
}

fn parseGlobs(arena: Allocator, text: []const u8, out: *std.ArrayList(Glob), noglobs: *const std.StringHashMapUnmanaged(void), dir_noglobs: *std.StringHashMapUnmanaged(void)) !void {
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        const c1 = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const c2 = std.mem.indexOfScalarPos(u8, line, c1 + 1, ':') orelse continue;
        const weight = std.fmt.parseInt(u16, line[0..c1], 10) catch continue;
        const t = line[c1 + 1 .. c2];
        var pattern = line[c2 + 1 ..];
        var cs = false;
        if (std.mem.lastIndexOfScalar(u8, pattern, ':')) |c3| {
            var flags = std.mem.tokenizeScalar(u8, pattern[c3 + 1 ..], ',');
            var known = true;
            while (flags.next()) |f| {
                if (std.mem.eql(u8, f, "cs")) cs = true else known = false;
            }
            if (known) pattern = pattern[0..c3] else cs = false;
        }
        if (std.mem.eql(u8, pattern, "__NOGLOBS__")) {
            try dir_noglobs.put(arena, t, {});
            continue;
        }
        if (noglobs.contains(t)) continue;
        try out.append(arena, .{ .weight = weight, .type = t, .pattern = if (cs) pattern else try std.ascii.allocLowerString(arena, pattern), .case_sensitive = cs });
    }
}

/// `fnmatch` without flags: `*`, `?` and bracket expressions (`[a-z]`,
/// `[!0-9]`).
pub fn globMatch(pattern: []const u8, name: []const u8) bool {
    var p: usize = 0;
    var n: usize = 0;
    var star_p: ?usize = null;
    var star_n: usize = 0;
    while (n < name.len) {
        if (p < pattern.len) {
            switch (pattern[p]) {
                '*' => {
                    star_p = p;
                    star_n = n;
                    p += 1;
                    continue;
                },
                '?' => {
                    p += 1;
                    n += 1;
                    continue;
                },
                '[' => if (bracket(pattern[p..], name[n])) |len| {
                    if (len > 0) {
                        p += len;
                        n += 1;
                        continue;
                    }
                },
                else => if (pattern[p] == name[n]) {
                    p += 1;
                    n += 1;
                    continue;
                },
            }
        }
        if (star_p) |sp| {
            p = sp + 1;
            star_n += 1;
            n = star_n;
            continue;
        }
        return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

/// The length of the bracket expression at the start of `pattern` when it
/// matches `c`, 0 when it does not, null when it is no bracket expression
/// (a literal `[`).
fn bracket(pattern: []const u8, c: u8) ?usize {
    var i: usize = 1;
    var negate = false;
    if (i < pattern.len and (pattern[i] == '!' or pattern[i] == '^')) {
        negate = true;
        i += 1;
    }
    var hit = false;
    var first = true;
    while (i < pattern.len and (first or pattern[i] != ']')) : (first = false) {
        if (i + 2 < pattern.len and pattern[i + 1] == '-' and pattern[i + 2] != ']') {
            if (c >= pattern[i] and c <= pattern[i + 2]) hit = true;
            i += 3;
        } else {
            if (c == pattern[i]) hit = true;
            i += 1;
        }
    }
    if (i >= pattern.len) return null;
    return if (hit != negate) i + 1 else 0;
}

fn parseMagic(arena: Allocator, bytes: []const u8, out: *std.ArrayList(Section)) !void {
    const header = "MIME-Magic\x00\n";
    if (!std.mem.startsWith(u8, bytes, header)) return error.Malformed;
    var i: usize = header.len;
    while (i < bytes.len) {
        if (bytes[i] != '[') return error.Malformed;
        const close = std.mem.indexOfScalarPos(u8, bytes, i, ']') orelse return error.Malformed;
        const head = bytes[i + 1 .. close];
        const colon = std.mem.indexOfScalar(u8, head, ':') orelse return error.Malformed;
        const priority = std.fmt.parseInt(u16, head[0..colon], 10) catch return error.Malformed;
        const t = head[colon + 1 ..];
        i = close + 1;
        if (i >= bytes.len or bytes[i] != '\n') return error.Malformed;
        i += 1;
        var rules: std.ArrayList(Rule) = .empty;
        while (i < bytes.len and bytes[i] != '[') {
            var indent: u16 = 0;
            while (i < bytes.len and std.ascii.isDigit(bytes[i])) : (i += 1) indent = indent *| 10 +| (bytes[i] - '0');
            if (i >= bytes.len or bytes[i] != '>') return error.Malformed;
            i += 1;
            var offset: u32 = 0;
            while (i < bytes.len and std.ascii.isDigit(bytes[i])) : (i += 1) offset = offset *| 10 +| (bytes[i] - '0');
            if (i + 3 > bytes.len or bytes[i] != '=') return error.Malformed;
            const len = std.mem.readInt(u16, bytes[i + 1 ..][0..2], .big);
            i += 3;
            if (i + len > bytes.len) return error.Malformed;
            var value = bytes[i .. i + len];
            i += len;
            var mask: ?[]const u8 = null;
            if (i < bytes.len and bytes[i] == '&') {
                if (i + 1 + len > bytes.len) return error.Malformed;
                mask = bytes[i + 1 .. i + 1 + len];
                i += 1 + len;
            }
            var word: u32 = 1;
            if (i < bytes.len and bytes[i] == '~') {
                i += 1;
                word = 0;
                while (i < bytes.len and std.ascii.isDigit(bytes[i])) : (i += 1) word = word *| 10 +| (bytes[i] - '0');
            }
            var range: u32 = 1;
            if (i < bytes.len and bytes[i] == '+') {
                i += 1;
                range = 0;
                while (i < bytes.len and std.ascii.isDigit(bytes[i])) : (i += 1) range = range *| 10 +| (bytes[i] - '0');
            }
            if (i >= bytes.len or bytes[i] != '\n') return error.Malformed;
            i += 1;
            // Values of words wider than a byte are big-endian in the
            // file: swapped on this little-endian host.
            if ((word == 2 or word == 4) and len % word == 0 and @import("builtin").cpu.arch.endian() == .little) {
                value = try swapWords(arena, value, word);
                if (mask) |m| mask = try swapWords(arena, m, word);
            }
            try rules.append(arena, .{ .indent = indent, .offset = offset, .range = @max(range, 1), .value = value, .mask = mask });
        }
        try out.append(arena, .{ .priority = priority, .type = t, .rules = rules.items });
    }
}

fn swapWords(arena: Allocator, bytes: []const u8, word: u32) ![]const u8 {
    const out = try arena.dupe(u8, bytes);
    var i: usize = 0;
    while (i + word <= out.len) : (i += word) std.mem.reverse(u8, out[i .. i + word]);
    return out;
}

fn ruleMatches(r: Rule, data: []const u8) bool {
    var o: usize = r.offset;
    const end = @as(usize, r.offset) + r.range;
    while (o < end and o + r.value.len <= data.len) : (o += 1) {
        const window = data[o .. o + r.value.len];
        const same = if (r.mask) |m| blk: {
            for (window, r.value, m) |d, v, k| if (d & k != v & k) break :blk false;
            break :blk true;
        } else std.mem.eql(u8, window, r.value);
        if (same) return true;
    }
    return false;
}

/// Rule `i` and, when it has nested rules, one of them.
fn ruleTree(rules: []const Rule, i: usize, data: []const u8) bool {
    if (!ruleMatches(rules[i], data)) return false;
    const indent = rules[i].indent;
    var j = i + 1;
    var children = false;
    while (j < rules.len and rules[j].indent > indent) : (j += 1) {
        if (rules[j].indent != indent + 1) continue;
        children = true;
        if (ruleTree(rules, j, data)) return true;
    }
    return !children;
}

// ---------------------------------------------------------------- mimeapps.list

/// The `mimeapps.list` files in the order of the specification: for
/// `$XDG_CONFIG_HOME`, each of `$XDG_CONFIG_DIRS`, then `applications/` of
/// `$XDG_DATA_HOME` and each of `$XDG_DATA_DIRS`, the
/// `<desktop>-mimeapps.list` of each name of `$XDG_CURRENT_DESKTOP`
/// (lowercase) before `mimeapps.list`.
pub fn mimeappsFiles(arena: Allocator, env: *const Environ.Map) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const desktops = desktop.currentDesktops(arena, env);
    var dirs: std.ArrayList([]const u8) = .empty;
    dirs.appendSlice(arena, desktop.configDirs(arena, env)) catch return out.items;
    for (desktop.dataDirs(arena, env)) |d| dirs.append(arena, std.fs.path.join(arena, &.{ d, "applications" }) catch continue) catch return out.items;
    for (dirs.items) |dir| {
        for (desktops) |name| {
            const lower = std.ascii.allocLowerString(arena, name) catch continue;
            out.append(arena, std.fmt.allocPrint(arena, "{s}/{s}-mimeapps.list", .{ dir, lower }) catch continue) catch {};
        }
        out.append(arena, std.fmt.allocPrint(arena, "{s}/mimeapps.list", .{dir}) catch continue) catch {};
    }
    return out.items;
}

const Group = enum { none, default, added, removed };

/// The ids one group of a `mimeapps.list` gives `type` (aliases undone on
/// both sides).
const Lists = struct {
    default: []const []const u8 = &.{},
    added: []const []const u8 = &.{},
    removed: []const []const u8 = &.{},
};

fn listsOf(arena: Allocator, db: *const Database, text: []const u8, t: []const u8) Lists {
    var out: Lists = .{};
    var group: Group = .none;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[') {
            group = if (std.mem.eql(u8, line, "[Default Applications]"))
                .default
            else if (std.mem.eql(u8, line, "[Added Associations]"))
                .added
            else if (std.mem.eql(u8, line, "[Removed Associations]"))
                .removed
            else
                .none;
            continue;
        }
        if (group == .none) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        if (!std.mem.eql(u8, db.unalias(key), t)) continue;
        const ids = desktop.splitList(arena, std.mem.trim(u8, line[eq + 1 ..], " \t")) catch continue;
        const slot = switch (group) {
            .default => &out.default,
            .added => &out.added,
            .removed => &out.removed,
            .none => unreachable,
        };
        slot.* = std.mem.concat(arena, []const u8, &.{ slot.*, ids }) catch slot.*;
    }
    return out;
}

fn has(list: []const []const u8, id: []const u8) bool {
    for (list) |l| if (std.mem.eql(u8, l, id)) return true;
    return false;
}

/// The application that opens a document of type `t`: for `t` then each
/// type it is a subclass of, the first installed id of
/// `[Default Applications]` along the chain of files; else, in the same
/// order, the first installed id of `[Added Associations]` and then an
/// installed entry whose `MimeType` lists the type, skipping the ids a
/// more important file's `[Removed Associations]` names. Null when no
/// application opens the type.
pub fn defaultApp(arena: Allocator, env: *const Environ.Map, db: *const Database, entries: []const desktop.Entry, t: []const u8) ?desktop.Entry {
    const files = mimeappsFiles(arena, env);
    var texts: std.ArrayList(?[]const u8) = .empty;
    for (files) |f| texts.append(arena, desktop.readFile(arena, f, 1 << 20)) catch return null;
    const types = db.ancestry(arena, t);
    for (types) |ty| {
        for (texts.items) |maybe| {
            const text = maybe orelse continue;
            const lists = listsOf(arena, db, text, ty);
            for (lists.default) |id| if (installed(arena, env, entries, id)) |e| return e;
        }
    }
    for (types) |ty| {
        var removed: std.ArrayList([]const u8) = .empty;
        for (texts.items) |maybe| {
            const text = maybe orelse continue;
            const lists = listsOf(arena, db, text, ty);
            removed.appendSlice(arena, lists.removed) catch {};
            for (lists.added) |id| {
                if (has(removed.items, id)) continue;
                if (installed(arena, env, entries, id)) |e| return e;
            }
        }
        for (entries) |e| {
            if (!e.handles(ty) and !handlesAlias(db, e, ty)) continue;
            if (has(removed.items, e.id)) continue;
            if (e.installed(arena, env)) return e;
        }
    }
    return null;
}

fn handlesAlias(db: *const Database, e: desktop.Entry, t: []const u8) bool {
    for (e.mime_types) |m| if (std.mem.eql(u8, db.unalias(m), t)) return true;
    return false;
}

fn installed(arena: Allocator, env: *const Environ.Map, entries: []const desktop.Entry, id: []const u8) ?desktop.Entry {
    const e = desktop.find(entries, id) orelse return null;
    return if (e.installed(arena, env)) e else null;
}

// ---------------------------------------------------------------- what a path is

pub const Kind = enum { file, directory, missing };

/// What `app_launch` with a path needs to know of it, read from the file
/// system alone.
pub const Document = struct {
    kind: Kind,
    /// Absolute, symbolic links resolved.
    full: []const u8,
    /// Its type (`inode/directory` for a folder).
    type: []const u8 = "",
    /// What makes it a program, when it is one (FR-25): `fichier
    /// exécutable` for an execute bit, else its program type.
    program: ?[]const u8 = null,
    /// The entry that opens it, when one does.
    app: ?desktop.Entry = null,
};

/// The document at `path`, relative to the working directory when not
/// absolute.
pub fn document(arena: Allocator, env: *const Environ.Map, path: []const u8) Document {
    var z_buf: [std.fs.max_path_bytes]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&z_buf, "{s}", .{path}, 0) catch return .{ .kind = .missing, .full = path };
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real = std.c.realpath(z, &real_buf) orelse return .{ .kind = .missing, .full = path };
    const full = arena.dupe(u8, std.mem.sliceTo(real, 0)) catch return .{ .kind = .missing, .full = path };
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, real, 0, .{ .TYPE = true, .MODE = true }, &st)) != .SUCCESS) return .{ .kind = .missing, .full = full };
    const db = Database.load(arena, env) catch return .{ .kind = .missing, .full = full };
    const entries = desktop.enumerate(arena, env) catch &.{};
    if (linux.S.ISDIR(st.mode)) {
        return .{ .kind = .directory, .full = full, .type = "inode/directory", .app = defaultApp(arena, env, &db, entries, "inode/directory") };
    }
    if (!linux.S.ISREG(st.mode)) return .{ .kind = .missing, .full = full };
    const head = desktop.readHead(arena, full, head_bytes) orelse "";
    const t = db.typeOf(arena, full, head);
    var doc: Document = .{ .kind = .file, .full = full, .type = t };
    if (st.mode & 0o111 != 0) {
        doc.program = "fichier exécutable";
    } else if (db.programType(arena, t)) |p| {
        doc.program = p;
    } else if (db.byContent(head)) |by_content| {
        // A name that hides a program: its bytes say what it is.
        if (db.programType(arena, by_content)) |p| doc.program = p;
    }
    if (doc.program == null) doc.app = defaultApp(arena, env, &db, entries, t);
    return doc;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "fnmatch: stars, question marks and brackets" {
    try testing.expect(globMatch("*.txt", "notes.txt"));
    try testing.expect(!globMatch("*.txt", "notes.txt.bak"));
    try testing.expect(globMatch("*.so.[0-9]*", "libx.so.6"));
    try testing.expect(!globMatch("*.so.[0-9]*", "libx.so.x"));
    try testing.expect(globMatch("makefile", "makefile"));
    try testing.expect(globMatch("?akefile", "makefile"));
    try testing.expect(globMatch("[!a]x", "bx"));
    try testing.expect(!globMatch("[!a]x", "ax"));
    try testing.expect(globMatch("*", ""));
    try testing.expect(globMatch("a*b*c", "aXXbYYc"));
}

/// A data directory with a small MIME database and applications.
const Fixture = struct {
    tmp: testing.TmpDir,
    root: []const u8,
    env: Environ.Map,

    fn init(a: Allocator) !Fixture {
        const io = testing.io;
        var f: Fixture = .{ .tmp = testing.tmpDir(.{}), .root = "", .env = .init(a) };
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        f.root = try a.dupe(u8, buf[0..try f.tmp.dir.realPath(io, &buf)]);
        for ([_][]const u8{ "data/mime", "data/applications", "config", "docs" }) |d| try f.tmp.dir.createDirPath(io, d);
        const magic = "MIME-Magic\x00\n[60:application/x-executable]\n>0=\x00\x04\x7fELF\n[50:application/pdf]\n>0=\x00\x05%PDF-\n[40:image/x-test]\n>0=\x00\x02AB\n1>4=\x00\x02CD\n1>4=\x00\x02EF\n";
        const files = [_][2][]const u8{
            .{ "data/mime/globs2", "# generated\n50:text/plain:*.txt\n50:text/x-log:*.log\n50:application/x-desktop:*.desktop\n50:text/x-shellscript:*.sh\n60:text/x-readme:readme*\n50:application/x-old:*.old\n10:text/x-cs:*.CS:cs\n" },
            .{ "data/mime/magic", magic },
            .{ "data/mime/aliases", "application/x-old application/pdf\n" },
            .{ "data/mime/subclasses", "text/x-log text/plain\ntext/x-shellscript application/x-executable\napplication/x-desktop text/plain\n" },
            .{ "data/applications/editor.desktop", "[Desktop Entry]\nType=Application\nName=Éditeur\nExec=sh %F\nMimeType=text/plain;\n" },
            .{ "data/applications/viewer.desktop", "[Desktop Entry]\nType=Application\nName=Visionneuse\nExec=sh %U\nMimeType=application/pdf;\n" },
            .{ "data/applications/other.desktop", "[Desktop Entry]\nType=Application\nName=Autre\nExec=sh %f\nMimeType=application/pdf;text/plain;\n" },
            .{ "data/applications/files.desktop", "[Desktop Entry]\nType=Application\nName=Fichiers\nExec=sh %U\nNoDisplay=true\nMimeType=inode/directory;\n" },
            .{ "data/applications/mimeapps.list", "[Default Applications]\ntext/plain=absent.desktop;editor.desktop;\n" },
            .{ "config/gnome-mimeapps.list", "[Default Applications]\napplication/pdf=other.desktop\n" },
            .{ "config/mimeapps.list", "[Default Applications]\napplication/pdf=viewer.desktop\n[Removed Associations]\ntext/plain=editor.desktop;\n" },
            .{ "docs/notes.txt", "bonjour\n" },
            .{ "docs/app.log", "x\n" },
            .{ "docs/report", "%PDF-1.7\n" },
            .{ "docs/elf.txt", "\x7fELFxxxx" },
            .{ "docs/bin", "\x00\x01\x02\x03" },
            .{ "docs/run.sh", "#!/bin/sh\n" },
            .{ "docs/x.desktop", "[Desktop Entry]\n" },
            .{ "docs/image", "ABxxEF" },
            .{ "docs/README.md", "#\n" },
        };
        for (files) |p| try f.tmp.dir.writeFile(io, .{ .sub_path = p[0], .data = p[1] });
        try f.tmp.dir.writeFile(io, .{ .sub_path = "docs/tool", .data = "#!/bin/sh\n", .flags = .{ .permissions = .executable_file } });
        try f.env.put("PATH", "/usr/bin:/bin");
        try f.env.put("XDG_DATA_HOME", try std.fs.path.join(a, &.{ f.root, "data" }));
        try f.env.put("XDG_DATA_DIRS", "/nonexistent");
        try f.env.put("XDG_CONFIG_HOME", try std.fs.path.join(a, &.{ f.root, "config" }));
        try f.env.put("XDG_CONFIG_DIRS", "/nonexistent");
        try f.env.put("XDG_CURRENT_DESKTOP", "GNOME");
        return f;
    }

    fn doc(f: *Fixture, a: Allocator, name: []const u8) !Document {
        return document(a, &f.env, try std.fs.path.join(a, &.{ f.root, "docs", name }));
    }

    fn deinit(f: *Fixture) void {
        f.tmp.cleanup();
    }
};

test "a document's type comes from globs2, then from magic when no pattern matches" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f: Fixture = try .init(a);
    defer f.deinit();
    try testing.expectEqualStrings("text/plain", (try f.doc(a, "notes.txt")).type);
    // Highest weight, then longest pattern; `cs` keeps case.
    try testing.expectEqualStrings("text/x-readme", (try f.doc(a, "README.md")).type);
    const db = try Database.load(a, &f.env);
    try testing.expect(db.byName(a, "x.cs") == null);
    try testing.expectEqualStrings("text/x-cs", db.byName(a, "x.CS").?);
    // An alias is undone.
    try testing.expectEqualStrings("application/pdf", db.byName(a, "a.old").?);
    // No pattern: magic, nested rules included, then text or bytes.
    try testing.expectEqualStrings("application/pdf", (try f.doc(a, "report")).type);
    try testing.expectEqualStrings("image/x-test", (try f.doc(a, "image")).type);
    try testing.expectEqualStrings("application/octet-stream", (try f.doc(a, "bin")).type);
    try testing.expectEqualStrings("inode/directory", document(a, &f.env, f.root).type);
    try testing.expectEqual(Kind.missing, (try f.doc(a, "absent")).kind);
}

test "an executable document is a program: its x bit, an executable type, a desktop entry, a name that hides an ELF" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f: Fixture = try .init(a);
    defer f.deinit();
    try testing.expectEqualStrings("fichier exécutable", (try f.doc(a, "tool")).program.?);
    try testing.expectEqualStrings("text/x-shellscript", (try f.doc(a, "run.sh")).program.?);
    try testing.expectEqualStrings("application/x-desktop", (try f.doc(a, "x.desktop")).program.?);
    try testing.expectEqualStrings("application/x-executable", (try f.doc(a, "elf.txt")).program.?);
    try testing.expect((try f.doc(a, "notes.txt")).program == null);
    try testing.expect((try f.doc(a, "tool")).app == null);
}

test "the default application follows the mimeapps.list chain, desktop variant first, then associations and parents" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f: Fixture = try .init(a);
    defer f.deinit();
    // gnome-mimeapps.list of XDG_CONFIG_HOME comes before its mimeapps.list.
    try testing.expectEqualStrings("other.desktop", (try f.doc(a, "report")).app.?.id);
    // An absent id is skipped for the next one.
    try testing.expectEqualStrings("editor.desktop", (try f.doc(a, "notes.txt")).app.?.id);
    // text/x-log has no default: its parent text/plain's.
    try testing.expectEqualStrings("editor.desktop", (try f.doc(a, "app.log")).app.?.id);
    // A folder: an entry that declares inode/directory, hidden from menus.
    try testing.expectEqualStrings("files.desktop", document(a, &f.env, f.root).app.?.id);
    // No default: an entry whose MimeType lists the type, minus the
    // removed associations.
    const db = try Database.load(a, &f.env);
    const entries = try desktop.enumerate(a, &f.env);
    try testing.expect(defaultApp(a, &f.env, &db, entries, "image/x-test") == null);
    try f.tmp.dir.deleteFile(testing.io, "data/applications/mimeapps.list");
    // editor.desktop comes first by name, but a more important file
    // removes its association.
    try testing.expectEqualStrings("other.desktop", defaultApp(a, &f.env, &db, entries, "text/plain").?.id);
    const files = mimeappsFiles(a, &f.env);
    try testing.expect(std.mem.endsWith(u8, files[0], "config/gnome-mimeapps.list"));
    try testing.expect(std.mem.endsWith(u8, files[1], "config/mimeapps.list"));
}

test "the system's database types its own files" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: Environ.Map = .init(a);
    try env.put("XDG_DATA_HOME", "/nonexistent");
    const db = try Database.load(a, &env);
    if (db.globs.len == 0) return error.SkipZigTest;
    try testing.expectEqualStrings("text/plain", db.byName(a, "notes.txt").?);
    const sh = desktop.readHead(a, "/bin/sh", head_bytes) orelse return error.SkipZigTest;
    try testing.expect(db.programType(a, db.byContent(sh).?) != null);
    // A Windows shortcut, a batch file and an Internet shortcut run code
    // through their handler: refused like their extensions in the core.
    for ([_][]const u8{ "a.lnk", "a.bat", "a.url", "a.jar" }) |name| {
        const t = db.byName(a, name) orelse continue;
        try testing.expect(db.programType(a, t) != null);
    }
    // A shortcut's bytes under a name that does not say it.
    var lnk: [80]u8 = @splat(0);
    @memcpy(lnk[0..20], "L\x00\x00\x00\x01\x14\x02\x00\x00\x00\x00\x00\xc0\x00\x00\x00\x00\x00\x00\x46");
    if (db.byContent(&lnk)) |t| if (std.mem.eql(u8, t, "application/x-ms-shortcut")) try testing.expect(db.programType(a, t) != null);
}
