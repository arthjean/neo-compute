//! Desktop entries (US-099): the `.desktop` files of the XDG data
//! directories, read the way the Desktop Entry Specification 1.5 says, for
//! the catalog of `app_launch` (server) and for the command line the
//! launcher builds (common/launch.zig). Both processes read the files
//! themselves: the server never passes a command to the launcher (P10).
//!
//! Every read goes through raw system calls on non-blocking descriptors:
//! the launcher runs it in a forked process that owns no `Io`, and a FIFO
//! planted under the name of an entry must not stop either process.

const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

/// Largest entry read; a larger file is ignored.
const max_entry_bytes = 256 * 1024;
/// Subdirectories of `applications/` followed (`kde4/` gives ids
/// `kde4-<name>.desktop`).
const max_depth = 3;

// ---------------------------------------------------------------- files

/// The regular file at `path`, at most `max` bytes, or null: opened
/// without blocking and checked before any read, so a FIFO, a device or a
/// directory under that name reads as absent.
pub fn readFile(arena: Allocator, path: []const u8, max: usize) ?[]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return null;
    const rc = linux.open(z, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .NOCTTY = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .SIZE = true }, &st)) != .SUCCESS) return null;
    if (!st.mask.TYPE or !linux.S.ISREG(st.mode) or st.size > max) return null;
    const out = arena.alloc(u8, @intCast(st.size)) catch return null;
    var len: usize = 0;
    while (len < out.len) {
        const n = linux.read(fd, out[len..].ptr, out.len - len);
        if (linux.errno(n) != .SUCCESS) return null;
        if (n == 0) break;
        len += n;
    }
    return out[0..len];
}

/// The first `max` bytes of the regular file at `path` (`magic` reads a
/// document's head), or null.
pub fn readHead(arena: Allocator, path: []const u8, max: usize) ?[]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return null;
    const rc = linux.open(z, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .NOCTTY = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true }, &st)) != .SUCCESS) return null;
    if (!st.mask.TYPE or !linux.S.ISREG(st.mode)) return null;
    const out = arena.alloc(u8, max) catch return null;
    var len: usize = 0;
    while (len < out.len) {
        const n = linux.read(fd, out[len..].ptr, out.len - len);
        if (linux.errno(n) != .SUCCESS) return null;
        if (n == 0) break;
        len += n;
    }
    return out[0..len];
}

/// Whether `path` names an executable regular file for this user.
pub fn executable(path: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return false;
    if (linux.errno(linux.faccessat(linux.AT.FDCWD, z, linux.X_OK, 0)) != .SUCCESS) return false;
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, z, 0, .{ .TYPE = true }, &st)) != .SUCCESS) return false;
    return st.mask.TYPE and linux.S.ISREG(st.mode);
}

/// The absolute path of program `name`: itself when absolute, else the
/// first executable of that name in `PATH`. A relative path with a slash
/// is never looked up (the specification allows a name or a full path).
pub fn findProgram(arena: Allocator, env: *const Environ.Map, name: []const u8) ?[]const u8 {
    if (name.len == 0) return null;
    if (name[0] == '/') return if (executable(name)) name else null;
    if (std.mem.indexOfScalar(u8, name, '/') != null) return null;
    var it = std.mem.tokenizeScalar(u8, env.get("PATH") orelse "/usr/local/bin:/usr/bin:/bin", ':');
    while (it.next()) |dir| {
        if (dir[0] != '/') continue;
        const full = std.fs.path.join(arena, &.{ dir, name }) catch return null;
        if (executable(full)) return full;
    }
    return null;
}

/// The base name of the file `path` resolves to, symbolic links followed:
/// the name `/proc/<pid>/exe` will give the process, which the policy
/// rules use (US-070).
pub fn resolvedName(arena: Allocator, path: []const u8) []const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return std.fs.path.basename(path);
    var out: [std.fs.max_path_bytes]u8 = undefined;
    const real = std.c.realpath(z, &out) orelse return std.fs.path.basename(path);
    return arena.dupe(u8, std.fs.path.basename(std.mem.sliceTo(real, 0))) catch std.fs.path.basename(path);
}

// ---------------------------------------------------------------- directories

/// `$XDG_DATA_HOME` (default `~/.local/share`), then each of
/// `$XDG_DATA_DIRS` (default `/usr/local/share:/usr/share`), most important
/// first. Relative entries are ignored, as the Base Directory
/// Specification says.
pub fn dataDirs(arena: Allocator, env: *const Environ.Map) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (env.get("XDG_DATA_HOME")) |h| {
        if (h.len > 0 and h[0] == '/') out.append(arena, h) catch {};
    } else if (env.get("HOME")) |home| {
        if (home.len > 0 and home[0] == '/') out.append(arena, std.fs.path.join(arena, &.{ home, ".local/share" }) catch "") catch {};
    }
    const dirs = env.get("XDG_DATA_DIRS") orelse "";
    var it = std.mem.tokenizeScalar(u8, if (dirs.len > 0) dirs else "/usr/local/share:/usr/share", ':');
    while (it.next()) |d| if (d[0] == '/') out.append(arena, d) catch {};
    return out.items;
}

/// `$XDG_CONFIG_HOME` (default `~/.config`), then each of
/// `$XDG_CONFIG_DIRS` (default `/etc/xdg`).
pub fn configDirs(arena: Allocator, env: *const Environ.Map) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (env.get("XDG_CONFIG_HOME")) |h| {
        if (h.len > 0 and h[0] == '/') out.append(arena, h) catch {};
    } else if (env.get("HOME")) |home| {
        if (home.len > 0 and home[0] == '/') out.append(arena, std.fs.path.join(arena, &.{ home, ".config" }) catch "") catch {};
    }
    const dirs = env.get("XDG_CONFIG_DIRS") orelse "";
    var it = std.mem.tokenizeScalar(u8, if (dirs.len > 0) dirs else "/etc/xdg", ':');
    while (it.next()) |d| if (d[0] == '/') out.append(arena, d) catch {};
    return out.items;
}

/// The names of `$XDG_CURRENT_DESKTOP` (`GNOME`, `labwc:wlroots`).
pub fn currentDesktops(arena: Allocator, env: *const Environ.Map) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, env.get("XDG_CURRENT_DESKTOP") orelse "", ':');
    while (it.next()) |d| out.append(arena, d) catch {};
    return out.items;
}

// ---------------------------------------------------------------- entries

pub const Entry = struct {
    /// Desktop file id: the path under `applications/`, `/` turned into
    /// `-` (`org.gnome.TextEditor.desktop`, `kde4-kate.desktop`).
    id: []const u8,
    /// Where the file is (`%k`).
    path: []const u8,
    /// `Type=Application`.
    application: bool = false,
    /// `Name`, in the locale of the session when the file has it.
    name: []const u8 = "",
    exec: ?[]const u8 = null,
    try_exec: ?[]const u8 = null,
    icon: ?[]const u8 = null,
    /// `Path`: the working directory of the program.
    work_dir: ?[]const u8 = null,
    terminal: bool = false,
    no_display: bool = false,
    hidden: bool = false,
    only_show_in: ?[]const []const u8 = null,
    not_show_in: ?[]const []const u8 = null,
    mime_types: []const []const u8 = &.{},

    /// The id without `.desktop`: the application id the catalog shows,
    /// the one GNOME and systemd scopes use.
    pub fn appId(e: Entry) []const u8 {
        return if (std.mem.endsWith(u8, e.id, ".desktop")) e.id[0 .. e.id.len - ".desktop".len] else e.id;
    }

    /// Whether the entry may run here: an application, not deleted, with
    /// a program, whose `TryExec` names an installed one.
    pub fn installed(e: Entry, arena: Allocator, env: *const Environ.Map) bool {
        if (!e.application or e.hidden or e.exec == null) return false;
        if (e.try_exec) |t| if (findProgram(arena, env, t) == null) return false;
        return true;
    }

    /// Whether the catalog lists the entry: installed, shown in menus
    /// (`NoDisplay`), and meant for this desktop (`OnlyShowIn`,
    /// `NotShowIn` against `$XDG_CURRENT_DESKTOP`).
    pub fn listed(e: Entry, arena: Allocator, env: *const Environ.Map, desktops: []const []const u8) bool {
        if (e.no_display or !e.shownIn(desktops)) return false;
        return e.installed(arena, env);
    }

    pub fn shownIn(e: Entry, desktops: []const []const u8) bool {
        if (e.only_show_in) |only| {
            const hit = for (desktops) |d| {
                if (contains(only, d)) break true;
            } else false;
            if (!hit) return false;
        }
        if (e.not_show_in) |not| for (desktops) |d| if (contains(not, d)) return false;
        return true;
    }

    pub fn handles(e: Entry, mime_type: []const u8) bool {
        for (e.mime_types) |m| if (std.ascii.eqlIgnoreCase(m, mime_type)) return true;
        return false;
    }
};

fn contains(list: []const []const u8, name: []const u8) bool {
    for (list) |l| if (std.mem.eql(u8, l, name)) return true;
    return false;
}

/// The locale of messages: `LC_ALL`, `LC_MESSAGES`, then `LANG`; null for
/// C and POSIX.
pub const Locale = struct {
    lang: []const u8,
    country: ?[]const u8 = null,
    modifier: ?[]const u8 = null,

    pub fn of(env: *const Environ.Map) ?Locale {
        const raw = for ([_][]const u8{ "LC_ALL", "LC_MESSAGES", "LANG" }) |v| {
            if (env.get(v)) |s| if (s.len > 0) break s;
        } else return null;
        return parse(raw);
    }

    pub fn parse(raw: []const u8) ?Locale {
        var rest = raw;
        var modifier: ?[]const u8 = null;
        if (std.mem.indexOfScalar(u8, rest, '@')) |at| {
            modifier = rest[at + 1 ..];
            rest = rest[0..at];
        }
        if (std.mem.indexOfScalar(u8, rest, '.')) |dot| rest = rest[0..dot];
        var country: ?[]const u8 = null;
        if (std.mem.indexOfScalar(u8, rest, '_')) |us| {
            country = rest[us + 1 ..];
            rest = rest[0..us];
        }
        if (rest.len == 0 or std.mem.eql(u8, rest, "C") or std.mem.eql(u8, rest, "POSIX")) return null;
        return .{ .lang = rest, .country = country, .modifier = modifier };
    }

    /// How well the locale suffix of a key (`fr_FR`, `fr`, `sr@latin`)
    /// matches: 4 for lang_COUNTRY@MODIFIER, 3 for lang_COUNTRY, 2 for
    /// lang@MODIFIER, 1 for lang, 0 for none (the specification's order).
    pub fn rank(l: Locale, suffix: []const u8) u8 {
        const want = parse(suffix) orelse return 0;
        if (!std.mem.eql(u8, want.lang, l.lang)) return 0;
        const same_country = if (want.country) |c| (if (l.country) |lc| std.mem.eql(u8, c, lc) else false) else false;
        const same_modifier = if (want.modifier) |m| (if (l.modifier) |lm| std.mem.eql(u8, m, lm) else false) else false;
        if (want.country != null and !same_country) return 0;
        if (want.modifier != null and !same_modifier) return 0;
        if (want.country != null and want.modifier != null) return 4;
        if (want.country != null) return 3;
        if (want.modifier != null) return 2;
        return 1;
    }
};

/// The value of a key of type string or localestring: `\s`, `\n`, `\t`,
/// `\r` and `\\` undone; any other backslash stays.
pub fn unescape(arena: Allocator, raw: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, raw, '\\') == null) return raw;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == '\\' and i + 1 < raw.len) {
            const c: ?u8 = switch (raw[i + 1]) {
                's' => ' ',
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                '\\' => '\\',
                else => null,
            };
            if (c) |ch| {
                try out.append(arena, ch);
                i += 1;
                continue;
            }
        }
        try out.append(arena, raw[i]);
    }
    return out.items;
}

/// A list value (`a;b;c;`): separated by `;`, `\;` standing for a
/// semicolon, empty items dropped.
pub fn splitList(arena: Allocator, raw: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var item: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == '\\' and i + 1 < raw.len and raw[i + 1] == ';') {
            try item.append(arena, ';');
            i += 1;
        } else if (raw[i] == ';') {
            if (item.items.len > 0) try out.append(arena, try unescape(arena, item.items));
            item = .empty;
        } else try item.append(arena, raw[i]);
    }
    if (item.items.len > 0) try out.append(arena, try unescape(arena, item.items));
    return out.items;
}

/// The `[Desktop Entry]` group of `text`, the file of `id` at `path`.
pub fn parseEntry(arena: Allocator, id: []const u8, path: []const u8, text: []const u8, locale: ?Locale) !Entry {
    var e: Entry = .{ .id = id, .path = path };
    var in_entry = false;
    var name_rank: i16 = -1;
    var icon_rank: i16 = -1;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[') {
            // Only the first group of the file may be Desktop Entry; a
            // later group (an action) ends it.
            if (in_entry) break;
            in_entry = std.mem.eql(u8, line, "[Desktop Entry]");
            continue;
        }
        if (!in_entry) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const full_key = std.mem.trimEnd(u8, line[0..eq], " \t");
        const value = std.mem.trimStart(u8, line[eq + 1 ..], " \t");
        var key = full_key;
        var suffix: ?[]const u8 = null;
        if (std.mem.indexOfScalar(u8, full_key, '[')) |open| {
            if (!std.mem.endsWith(u8, full_key, "]")) continue;
            key = full_key[0..open];
            suffix = full_key[open + 1 .. full_key.len - 1];
        }
        const r: i16 = if (suffix) |s| (if (locale) |l| l.rank(s) else 0) else 0;
        if (suffix != null and r == 0) continue;
        if (std.mem.eql(u8, key, "Name")) {
            if (r > name_rank) {
                e.name = try unescape(arena, value);
                name_rank = r;
            }
        } else if (std.mem.eql(u8, key, "Icon")) {
            if (r > icon_rank) {
                e.icon = try unescape(arena, value);
                icon_rank = r;
            }
        } else if (suffix != null) {
            continue;
        } else if (std.mem.eql(u8, key, "Type")) {
            e.application = std.mem.eql(u8, value, "Application");
        } else if (std.mem.eql(u8, key, "Exec")) {
            e.exec = value;
        } else if (std.mem.eql(u8, key, "TryExec")) {
            e.try_exec = try unescape(arena, value);
        } else if (std.mem.eql(u8, key, "Path")) {
            const p = try unescape(arena, value);
            if (p.len > 0) e.work_dir = p;
        } else if (std.mem.eql(u8, key, "Terminal")) {
            e.terminal = std.mem.eql(u8, value, "true");
        } else if (std.mem.eql(u8, key, "NoDisplay")) {
            e.no_display = std.mem.eql(u8, value, "true");
        } else if (std.mem.eql(u8, key, "Hidden")) {
            e.hidden = std.mem.eql(u8, value, "true");
        } else if (std.mem.eql(u8, key, "OnlyShowIn")) {
            e.only_show_in = try splitList(arena, value);
        } else if (std.mem.eql(u8, key, "NotShowIn")) {
            e.not_show_in = try splitList(arena, value);
        } else if (std.mem.eql(u8, key, "MimeType")) {
            e.mime_types = try splitList(arena, value);
        }
    }
    return e;
}

// ---------------------------------------------------------------- catalog

/// Every desktop entry of the data directories, each id once: the file of
/// the most important directory, even a `Hidden` one, masks the others.
/// Entries come in the order of their directories.
pub fn enumerate(arena: Allocator, env: *const Environ.Map) ![]const Entry {
    const locale = Locale.of(env);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var out: std.ArrayList(Entry) = .empty;
    for (dataDirs(arena, env)) |dir| {
        const apps_dir = try std.fs.path.join(arena, &.{ dir, "applications" });
        try walk(arena, apps_dir, "", 0, locale, &seen, &out);
    }
    return out.items;
}

fn walk(arena: Allocator, dir: []const u8, prefix: []const u8, depth: u8, locale: ?Locale, seen: *std.StringHashMapUnmanaged(void), out: *std.ArrayList(Entry)) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{dir}, 0) catch return;
    const rc = linux.open(z, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NONBLOCK = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    const Item = struct { name: []const u8, dir: bool };
    var names: std.ArrayList(Item) = .empty;
    var dents: [16 * 1024]u8 align(8) = undefined;
    while (true) {
        const n = linux.getdents64(fd, &dents, dents.len);
        if (linux.errno(n) != .SUCCESS or n == 0) break;
        var off: usize = 0;
        while (off < n) {
            const d: *align(1) linux.dirent64 = @ptrCast(&dents[off]);
            const name_ptr: [*:0]const u8 = @ptrCast(&dents[off + @offsetOf(linux.dirent64, "name")]);
            const name = std.mem.sliceTo(name_ptr, 0);
            off += d.reclen;
            if (name.len == 0 or name[0] == '.') continue;
            const is_dir = d.type == linux.DT.DIR;
            if (!is_dir and !std.mem.endsWith(u8, name, ".desktop")) continue;
            try names.append(arena, .{ .name = try arena.dupe(u8, name), .dir = is_dir });
        }
    }
    // A stable order: getdents64 gives the directory's own.
    std.mem.sort(Item, names.items, {}, struct {
        fn less(_: void, a: Item, b: Item) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.less);
    for (names.items) |item| {
        const path = try std.fs.path.join(arena, &.{ dir, item.name });
        if (item.dir) {
            if (depth + 1 < max_depth) try walk(arena, path, try std.mem.concat(arena, u8, &.{ prefix, item.name, "-" }), depth + 1, locale, seen, out);
            continue;
        }
        const id = try std.mem.concat(arena, u8, &.{ prefix, item.name });
        if (seen.contains(id)) continue;
        // A symbolic link to a directory named x.desktop reads as absent.
        const text = readFile(arena, path, max_entry_bytes) orelse continue;
        try seen.put(arena, id, {});
        try out.append(arena, try parseEntry(arena, id, path, text, locale));
    }
}

/// The entry of desktop file id `id`, or null.
pub fn find(entries: []const Entry, id: []const u8) ?Entry {
    for (entries) |e| if (std.mem.eql(u8, e.id, id)) return e;
    return null;
}

// ---------------------------------------------------------------- Exec

/// Why an entry cannot become a command line: the message for the model
/// (FR-06), in the PRD's wording where it gives one.
pub const Refusal = union(enum) {
    /// `Terminal=true` (FR-11).
    terminal,
    /// A field code the specification does not define.
    unknown_code: []const u8,
    /// No `Exec`, or one that names no program.
    no_program,
    /// The program would come from a field code: a document would run.
    program_from_code,
    /// Unbalanced quotes.
    bad_quoting,
    /// A field code inside quotes, which the specification forbids.
    code_in_quotes,
    /// The program is not installed.
    missing_program: []const u8,
    /// Documents were passed to an entry that takes none.
    takes_no_file,

    pub fn message(r: Refusal, arena: Allocator, e: Entry) []const u8 {
        const label = if (e.name.len > 0) e.name else e.appId();
        return switch (r) {
            .terminal => std.fmt.allocPrint(arena, "{s} s'ouvre dans un terminal : refusé, aucun outil de commande (FR-11).", .{label}),
            .unknown_code => |code| std.fmt.allocPrint(arena, "Entrée {s} invalide : code {s} inconnu.", .{ e.id, code }),
            .no_program => std.fmt.allocPrint(arena, "Entrée {s} invalide : aucune commande Exec.", .{e.id}),
            .program_from_code => std.fmt.allocPrint(arena, "Entrée {s} invalide : le programme viendrait d'un code de champ.", .{e.id}),
            .bad_quoting => std.fmt.allocPrint(arena, "Entrée {s} invalide : guillemets non fermés dans Exec.", .{e.id}),
            .code_in_quotes => std.fmt.allocPrint(arena, "Entrée {s} invalide : code de champ entre guillemets dans Exec.", .{e.id}),
            .missing_program => |p| std.fmt.allocPrint(arena, "{s} n'est pas installé : programme {s} introuvable. Vérifie l'application ou réinstalle-la.", .{ label, p }),
            .takes_no_file => std.fmt.allocPrint(arena, "{s} n'ouvre pas de document passé en argument : ouvre le fichier depuis l'application.", .{label}),
        } catch "Entrée invalide.";
    }
};

pub const Command = union(enum) {
    /// The program (absolute) and its arguments, argv[0] included.
    ok: struct { program: []const u8, argv: []const []const u8 },
    refused: Refusal,
};

/// One argument of `Exec`, and whether a field code stands inside its
/// quotes: the specification forbids it, and a document's name expanded
/// there would reach whatever parses the quoted text (`sh -c "x %f"`).
const Token = struct { text: []const u8, quoted_code: bool = false };

/// Splits an unescaped `Exec` value into arguments: a space or a tab
/// separates them, double quotes keep spaces and take `\"`, `` \` ``, `\$`
/// and `\\`; single quotes and backslashes outside quotes follow the shell
/// rules GLib applies to the same line (`g_shell_parse_argv`). A `%` stays
/// for `expand`; `%%` inside quotes is a literal percent.
fn tokenize(arena: Allocator, exec: []const u8) !?[]const Token {
    var out: std.ArrayList(Token) = .empty;
    var cur: std.ArrayList(u8) = .empty;
    var in_token = false;
    var quoted_code = false;
    var i: usize = 0;
    while (i < exec.len) : (i += 1) {
        const c = exec[i];
        switch (c) {
            ' ', '\t', '\n' => {
                if (in_token) {
                    try out.append(arena, .{ .text = cur.items, .quoted_code = quoted_code });
                    cur = .empty;
                    in_token = false;
                    quoted_code = false;
                }
            },
            '"' => {
                in_token = true;
                i += 1;
                while (i < exec.len and exec[i] != '"') : (i += 1) {
                    if (exec[i] == '\\' and i + 1 < exec.len and std.mem.indexOfScalar(u8, "\"`$\\", exec[i + 1]) != null) i += 1;
                    if (try quotedPercent(arena, &cur, exec, &i)) {
                        quoted_code = true;
                        continue;
                    }
                    try cur.append(arena, exec[i]);
                }
                if (i >= exec.len) return null;
            },
            '\'' => {
                in_token = true;
                i += 1;
                while (i < exec.len and exec[i] != '\'') : (i += 1) {
                    if (try quotedPercent(arena, &cur, exec, &i)) {
                        quoted_code = true;
                        continue;
                    }
                    try cur.append(arena, exec[i]);
                }
                if (i >= exec.len) return null;
            },
            '\\' => {
                in_token = true;
                if (i + 1 < exec.len) {
                    i += 1;
                    try cur.append(arena, exec[i]);
                }
            },
            else => {
                in_token = true;
                try cur.append(arena, c);
            },
        }
    }
    if (in_token) try out.append(arena, .{ .text = cur.items, .quoted_code = quoted_code });
    return out.items;
}

/// At a `%` inside quotes: a field code there is appended and true; of
/// `%%`, a literal percent, the first `%` is appended and the caller
/// appends the second (false).
fn quotedPercent(arena: Allocator, cur: *std.ArrayList(u8), exec: []const u8, i: *usize) !bool {
    if (exec[i.*] != '%') return false;
    try cur.append(arena, '%');
    if (i.* + 1 < exec.len and exec[i.* + 1] == '%') {
        i.* += 1;
        return false;
    }
    return true;
}

/// Whether `arg` is a URI (`scheme:`, RFC 3986) rather than a path.
pub fn isUri(arg: []const u8) bool {
    if (arg.len == 0 or !std.ascii.isAlphabetic(arg[0])) return false;
    for (arg[1..], 1..) |c, i| {
        if (c == ':') return i > 1;
        if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '-' and c != '.') return false;
    }
    return false;
}

/// The local path of a `file://` URI or of a path, else null (`%f` takes
/// local files only).
fn localPath(arena: Allocator, arg: []const u8) ?[]const u8 {
    if (!isUri(arg)) return arg;
    if (!std.ascii.startsWithIgnoreCase(arg, "file://")) return null;
    var rest = arg["file://".len..];
    if (std.mem.startsWith(u8, rest, "localhost/")) rest = rest["localhost".len..];
    if (rest.len == 0 or rest[0] != '/') return null;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (rest[i] == '%' and i + 2 < rest.len) {
            if (std.fmt.parseInt(u8, rest[i + 1 .. i + 3], 16)) |b| {
                out.append(arena, b) catch return null;
                i += 2;
                continue;
            } else |_| {}
        }
        out.append(arena, rest[i]) catch return null;
    }
    return out.items;
}

/// The command line of entry `e` for documents `args` (absolute paths or
/// URIs): `Exec` unescaped, split, then its field codes replaced as the
/// Desktop Entry Specification says (`%f %F %u %U %i %c %k %%`; the
/// deprecated `%d %D %n %N %v %m` removed). The program must be a word of
/// the entry itself, never a document.
pub fn command(arena: Allocator, env: *const Environ.Map, e: Entry, args: []const []const u8) !Command {
    if (e.terminal) return .{ .refused = .terminal };
    const raw = e.exec orelse return .{ .refused = .no_program };
    const exec = try unescape(arena, raw);
    const tokens = (try tokenize(arena, exec)) orelse return .{ .refused = .bad_quoting };
    if (tokens.len == 0) return .{ .refused = .no_program };
    var argv: std.ArrayList([]const u8) = .empty;
    var used_files = false;
    for (tokens) |tok| {
        if (tok.quoted_code) return .{ .refused = .code_in_quotes };
        const t = tok.text;
        // The program is argv's first word, which a document must never be.
        const first = argv.items.len == 0;
        // A whole-argument code.
        if (t.len == 2 and t[0] == '%') {
            switch (t[1]) {
                'F', 'U', 'f', 'u' => {
                    if (first) return .{ .refused = .program_from_code };
                    used_files = true;
                    const many = t[1] == 'F' or t[1] == 'U';
                    for (args, 0..) |a, n| {
                        if (!many and n > 0) break;
                        const v = if (t[1] == 'f' or t[1] == 'F') localPath(arena, a) orelse continue else a;
                        try argv.append(arena, v);
                    }
                    continue;
                },
                'i' => {
                    if (first) return .{ .refused = .program_from_code };
                    if (e.icon) |icon| if (icon.len > 0) {
                        try argv.append(arena, "--icon");
                        try argv.append(arena, icon);
                    };
                    continue;
                },
                'd', 'D', 'n', 'N', 'v', 'm' => continue,
                else => {},
            }
        }
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < t.len) : (i += 1) {
            if (t[i] != '%') {
                try out.append(arena, t[i]);
                continue;
            }
            if (i + 1 >= t.len) return .{ .refused = .{ .unknown_code = "%" } };
            i += 1;
            const code = t[i];
            if (code != '%' and first) return .{ .refused = .program_from_code };
            switch (code) {
                '%' => try out.append(arena, '%'),
                'f', 'F', 'u', 'U' => {
                    // Within a word: the first document only.
                    used_files = true;
                    if (args.len > 0) {
                        const v = if (code == 'f' or code == 'F') localPath(arena, args[0]) orelse "" else args[0];
                        try out.appendSlice(arena, v);
                    }
                },
                'i' => if (e.icon) |icon| try out.appendSlice(arena, icon),
                'c' => try out.appendSlice(arena, e.name),
                'k' => try out.appendSlice(arena, e.path),
                'd', 'D', 'n', 'N', 'v', 'm' => {},
                else => return .{ .refused = .{ .unknown_code = try std.fmt.allocPrint(arena, "%{s}", .{codeText(t[i..])}) } },
            }
        }
        try argv.append(arena, out.items);
    }
    if (args.len > 0 and !used_files) return .{ .refused = .takes_no_file };
    if (argv.items.len == 0 or argv.items[0].len == 0) return .{ .refused = .no_program };
    const program = findProgram(arena, env, argv.items[0]) orelse return .{ .refused = .{ .missing_program = argv.items[0] } };
    return .{ .ok = .{ .program = program, .argv = argv.items } };
}

/// The code after `%` as text, one UTF-8 character.
fn codeText(rest: []const u8) []const u8 {
    const n = std.unicode.utf8ByteSequenceLength(rest[0]) catch 1;
    return rest[0..@min(n, rest.len)];
}

/// The program of entry `e` as the policy names it (the base name
/// `/proc/<pid>/exe` will give), or null when it cannot run.
pub fn programName(arena: Allocator, env: *const Environ.Map, e: Entry) ?[]const u8 {
    const raw = e.exec orelse return null;
    const exec = unescape(arena, raw) catch return null;
    const tokens = (tokenize(arena, exec) catch return null) orelse return null;
    if (tokens.len == 0 or std.mem.indexOfScalar(u8, tokens[0].text, '%') != null) return null;
    const program = findProgram(arena, env, tokens[0].text) orelse return null;
    return resolvedName(arena, program);
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn testEnv(map: *Environ.Map) !void {
    try map.put("PATH", "/usr/bin:/bin");
}

fn entryOf(a: Allocator, text: []const u8) !Entry {
    return parseEntry(a, "org.neocompute.Test.desktop", "/tmp/org.neocompute.Test.desktop", text, Locale.parse("fr_FR.UTF-8"));
}

test "a desktop entry: its group alone, localized name, lists and booleans" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const e = try entryOf(a,
        \\# comment
        \\[Desktop Entry]
        \\Type=Application
        \\Name=Text Editor
        \\Name[fr]=Éditeur de texte
        \\Name[de]=Texteditor
        \\Exec=gnome-text-editor %U
        \\TryExec=gnome-text-editor
        \\OnlyShowIn=GNOME;Unity;
        \\MimeType=text/plain;text\;odd;
        \\NoDisplay=false
        \\
        \\[Desktop Action new-window]
        \\Name=New Window
        \\Exec=gnome-text-editor --new-window
        \\
    );
    try testing.expect(e.application);
    try testing.expectEqualStrings("Éditeur de texte", e.name);
    try testing.expectEqualStrings("gnome-text-editor %U", e.exec.?);
    try testing.expectEqual(@as(usize, 2), e.only_show_in.?.len);
    try testing.expectEqualStrings("text;odd", e.mime_types[1]);
    try testing.expectEqualStrings("org.neocompute.Test", e.appId());
    try testing.expect(e.shownIn(&.{"GNOME"}));
    try testing.expect(!e.shownIn(&.{"KDE"}));
    const not = try entryOf(a, "[Desktop Entry]\nType=Application\nName=X\nExec=x\nNotShowIn=KDE;\n");
    try testing.expect(not.shownIn(&.{"GNOME"}));
    try testing.expect(!not.shownIn(&.{ "foo", "KDE" }));
    // lang_COUNTRY beats lang.
    const both = try entryOf(a, "[Desktop Entry]\nName=A\nName[fr]=B\nName[fr_FR]=C\nName[fr_CA]=D\n");
    try testing.expectEqualStrings("C", both.name);
    try testing.expect(Locale.parse("C.UTF-8") == null);
}

fn expectArgv(a: Allocator, env: *const Environ.Map, exec: []const u8, args: []const []const u8, want: []const []const u8) !void {
    const text = try std.fmt.allocPrint(a, "[Desktop Entry]\nType=Application\nName=Essai\nIcon=essai\nExec={s}\n", .{exec});
    const e = try entryOf(a, text);
    const c = try command(a, env, e, args);
    switch (c) {
        .ok => |ok| {
            try testing.expectEqual(want.len, ok.argv.len - 1);
            for (want, ok.argv[1..]) |w, got| try testing.expectEqualStrings(w, got);
        },
        .refused => |r| {
            std.debug.print("`{s}` refused: {s}\n", .{ exec, r.message(a, e) });
            return error.TestUnexpectedResult;
        },
    }
}

test "Exec splits on quotes and replaces every field code of the specification" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: Environ.Map = .init(a);
    try testEnv(&env);
    try expectArgv(a, &env, "sh %f", &.{"/home/a/b c.txt"}, &.{"/home/a/b c.txt"});
    try expectArgv(a, &env, "sh %F", &.{ "/a", "/b" }, &.{ "/a", "/b" });
    try expectArgv(a, &env, "sh %u", &.{ "https://x.org/a", "/b" }, &.{"https://x.org/a"});
    try expectArgv(a, &env, "sh %U", &.{ "https://x.org/a", "/b" }, &.{ "https://x.org/a", "/b" });
    // %f takes local files: a file URI becomes its path, another is dropped.
    try expectArgv(a, &env, "sh %F", &.{ "file:///tmp/a%20b", "https://x.org/" }, &.{"/tmp/a b"});
    try expectArgv(a, &env, "sh %i --name=%c %k", &.{}, &.{ "--icon", "essai", "--name=Essai", "/tmp/org.neocompute.Test.desktop" });
    try expectArgv(a, &env, "sh \"a b\" 'c d' e\\ f 100%%", &.{}, &.{ "a b", "c d", "e f", "100%" });
    // The value escape comes first: \\\\ in the file is one backslash.
    try expectArgv(a, &env, "sh \"x\\\\\\\\y\" \"q\\\\\"r\"", &.{}, &.{ "x\\y", "q\"r" });
    try expectArgv(a, &env, "sh --file=%f", &.{"/x/y"}, &.{"--file=/x/y"});
    // Deprecated codes vanish; a missing document drops its argument.
    try expectArgv(a, &env, "sh %d %m %f", &.{}, &.{});
    try expectArgv(a, &env, "sh\\s-c", &.{}, &.{"-c"});
}

test "Terminal=true, an unknown code, a program from a code and quotes left open are refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: Environ.Map = .init(a);
    try testEnv(&env);
    const term = try entryOf(a, "[Desktop Entry]\nType=Application\nName=Vim\nExec=vim %F\nTerminal=true\n");
    const r1 = (try command(a, &env, term, &.{})).refused;
    try testing.expectEqualStrings("Vim s'ouvre dans un terminal : refusé, aucun outil de commande (FR-11).", r1.message(a, term));
    const code = try entryOf(a, "[Desktop Entry]\nType=Application\nName=X\nExec=sh %z\n");
    try testing.expectEqualStrings("Entrée org.neocompute.Test.desktop invalide : code %z inconnu.", (try command(a, &env, code, &.{})).refused.message(a, code));
    const tail = try entryOf(a, "[Desktop Entry]\nType=Application\nName=X\nExec=sh 50%\n");
    try testing.expectEqualStrings("Entrée org.neocompute.Test.desktop invalide : code % inconnu.", (try command(a, &env, tail, &.{})).refused.message(a, tail));
    for ([_][]const u8{ "%f", "%U", "x%fy z", "%i" }) |exec| {
        const e = try entryOf(a, try std.fmt.allocPrint(a, "[Desktop Entry]\nType=Application\nName=X\nExec={s}\n", .{exec}));
        try testing.expectEqual(Refusal.program_from_code, (try command(a, &env, e, &.{"/tmp/evil"})).refused);
    }
    // A document's name never lands inside quoted text a shell would
    // parse: a field code there is refused (Desktop Entry Specification),
    // `%%` stays a literal percent, and the safe idiom with `%f` outside
    // the quotes still runs.
    for ([_][]const u8{ "sh -c \"convert %f\"", "sh -c 'convert %f'" }) |exec| {
        const e = try entryOf(a, try std.fmt.allocPrint(a, "[Desktop Entry]\nType=Application\nName=X\nExec={s}\n", .{exec}));
        const r = (try command(a, &env, e, &.{"/home/u/a$(id>/tmp/p).txt"})).refused;
        try testing.expectEqual(Refusal.code_in_quotes, r);
        try testing.expectEqualStrings("Entrée org.neocompute.Test.desktop invalide : code de champ entre guillemets dans Exec.", r.message(a, e));
    }
    try expectArgv(a, &env, "sh -c \"echo 100%% \\\"$1\\\"\" sh %f", &.{"/a$(id).txt"}, &.{ "-c", "echo 100% \"$1\"", "sh", "/a$(id).txt" });
    // A code removed before it does not make the document argv's first word.
    const shifted = try entryOf(a, "[Desktop Entry]\nType=Application\nName=X\nExec=%d %f\n");
    try testing.expectEqual(Refusal.program_from_code, (try command(a, &env, shifted, &.{"/tmp/evil"})).refused);
    const open = try entryOf(a, "[Desktop Entry]\nType=Application\nName=X\nExec=sh \"a\n");
    try testing.expectEqual(Refusal.bad_quoting, (try command(a, &env, open, &.{})).refused);
    const none = try entryOf(a, "[Desktop Entry]\nType=Application\nName=X\nExec=sh -x\n");
    try testing.expectEqual(Refusal.takes_no_file, (try command(a, &env, none, &.{"/a"})).refused);
    const missing = try entryOf(a, "[Desktop Entry]\nType=Application\nName=X\nExec=neo-compute-absent-program\n");
    try testing.expect((try command(a, &env, missing, &.{})).refused == .missing_program);
}

test "the catalog walks the data directories, the first id masks the others, NoDisplay, Hidden and TryExec hide entries" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(io, "home/applications/sub");
    try tmp.dir.createDirPath(io, "sys/applications");
    const files = [_][2][]const u8{
        .{ "home/applications/one.desktop", "[Desktop Entry]\nType=Application\nName=Un\nExec=sh\n" },
        .{ "home/applications/sub/two.desktop", "[Desktop Entry]\nType=Application\nName=Deux\nExec=sh\n" },
        .{ "home/applications/gone.desktop", "[Desktop Entry]\nType=Application\nName=Parti\nExec=sh\nHidden=true\n" },
        .{ "sys/applications/gone.desktop", "[Desktop Entry]\nType=Application\nName=Système\nExec=sh\n" },
        .{ "sys/applications/one.desktop", "[Desktop Entry]\nType=Application\nName=Masqué\nExec=sh\n" },
        .{ "sys/applications/quiet.desktop", "[Desktop Entry]\nType=Application\nName=Discret\nExec=sh\nNoDisplay=true\n" },
        .{ "sys/applications/try.desktop", "[Desktop Entry]\nType=Application\nName=Essai\nExec=sh\nTryExec=neo-compute-absent-program\n" },
        .{ "sys/applications/link.desktop", "[Desktop Entry]\nType=Link\nName=Lien\nURL=https://x.org\n" },
    };
    for (files) |f| try tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    var env: Environ.Map = .init(a);
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("XDG_DATA_HOME", try std.fs.path.join(a, &.{ root, "home" }));
    try env.put("XDG_DATA_DIRS", try std.fmt.allocPrint(a, "relative/ignored:{s}/sys", .{root}));
    const all = try enumerate(a, &env);
    var listed: std.ArrayList([]const u8) = .empty;
    for (all) |e| if (e.listed(a, &env, &.{"GNOME"})) try listed.append(a, e.id);
    try testing.expectEqual(@as(usize, 2), listed.items.len);
    try testing.expectEqualStrings("one.desktop", listed.items[0]);
    try testing.expectEqualStrings("sub-two.desktop", listed.items[1]);
    try testing.expectEqualStrings("Un", find(all, "one.desktop").?.name);
    // Hidden masks the system's entry of the same id; NoDisplay stays
    // installed (a document's handler), TryExec does not.
    try testing.expect(!find(all, "gone.desktop").?.installed(a, &env));
    try testing.expect(find(all, "quiet.desktop").?.installed(a, &env));
    try testing.expect(!find(all, "try.desktop").?.installed(a, &env));
    try testing.expect(!find(all, "link.desktop").?.installed(a, &env));
}

test "a FIFO named like an entry is skipped without blocking" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(io, "applications");
    const fifo = try std.fmt.allocPrintSentinel(a, "{s}/applications/trap.desktop", .{root}, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mknodat(linux.AT.FDCWD, fifo, linux.S.IFIFO | 0o600, 0)));
    var env: Environ.Map = .init(a);
    try env.put("XDG_DATA_HOME", root);
    try env.put("XDG_DATA_DIRS", "/nonexistent");
    try testing.expectEqual(@as(usize, 0), (try enumerate(a, &env)).len);
}
