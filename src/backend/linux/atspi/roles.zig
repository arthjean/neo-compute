//! AT-SPI roles and states in the core's terms (US-086). A role the core
//! has no name for keeps its AT-SPI name (`Element.role_name`). The values
//! are AtspiRole and AtspiStateType of at-spi2-core 2.62
//! (xml/Accessible.xml, GetRole and GetState).

const std = @import("std");
const core = @import("core");
const Role = core.uitree.Role;

pub const password_text = 40;
pub const frame = 23;
pub const dialog = 16;
pub const scroll_bar = 48;
pub const scroll_pane = 49;
pub const viewport = 68;
pub const text = 61;
pub const entry = 79;
pub const label = 29;
pub const combo_box = 11;
pub const push_button = 43;
pub const toggle_button = 62;
pub const static = 116;
pub const list_item = 32;
pub const check_box = 7;
pub const document_web = 95;

/// One AT-SPI role: its name as at-spi2-core writes it, lowercase, and
/// the core role, null when the core has none.
const Entry = struct { name: []const u8, role: ?Role };

const table = [_]Entry{
    .{ .name = "invalid", .role = null },
    .{ .name = "accelerator_label", .role = .text },
    .{ .name = "alert", .role = .window },
    .{ .name = "animation", .role = .image },
    .{ .name = "arrow", .role = .button },
    .{ .name = "calendar", .role = .calendar },
    .{ .name = "canvas", .role = .image },
    .{ .name = "check_box", .role = .checkbox },
    .{ .name = "check_menu_item", .role = .menuitem },
    .{ .name = "color_chooser", .role = .window },
    .{ .name = "column_header", .role = .headeritem },
    .{ .name = "combo_box", .role = .combobox },
    .{ .name = "date_editor", .role = .edit },
    .{ .name = "desktop_icon", .role = .listitem },
    .{ .name = "desktop_frame", .role = .pane },
    .{ .name = "dial", .role = .slider },
    .{ .name = "dialog", .role = .window },
    .{ .name = "directory_pane", .role = .pane },
    .{ .name = "drawing_area", .role = .image },
    .{ .name = "file_chooser", .role = .window },
    .{ .name = "filler", .role = .pane },
    .{ .name = "focus_traversable", .role = null },
    .{ .name = "font_chooser", .role = .window },
    .{ .name = "frame", .role = .window },
    .{ .name = "glass_pane", .role = .pane },
    .{ .name = "html_container", .role = .pane },
    .{ .name = "icon", .role = .image },
    .{ .name = "image", .role = .image },
    .{ .name = "internal_frame", .role = .pane },
    .{ .name = "label", .role = .text },
    .{ .name = "layered_pane", .role = .pane },
    .{ .name = "list", .role = .list },
    .{ .name = "list_item", .role = .listitem },
    .{ .name = "menu", .role = .menu },
    .{ .name = "menu_bar", .role = .menubar },
    .{ .name = "menu_item", .role = .menuitem },
    .{ .name = "option_pane", .role = .pane },
    .{ .name = "page_tab", .role = .tabitem },
    .{ .name = "page_tab_list", .role = .tab },
    .{ .name = "panel", .role = .pane },
    .{ .name = "password_text", .role = .edit },
    .{ .name = "popup_menu", .role = .menu },
    .{ .name = "progress_bar", .role = .progressbar },
    .{ .name = "button", .role = .button },
    .{ .name = "radio_button", .role = .radio },
    .{ .name = "radio_menu_item", .role = .menuitem },
    .{ .name = "root_pane", .role = .pane },
    .{ .name = "row_header", .role = .headeritem },
    .{ .name = "scroll_bar", .role = .scrollbar },
    .{ .name = "scroll_pane", .role = .pane },
    .{ .name = "separator", .role = .separator },
    .{ .name = "slider", .role = .slider },
    .{ .name = "spin_button", .role = .spinner },
    .{ .name = "split_pane", .role = .pane },
    .{ .name = "status_bar", .role = .statusbar },
    .{ .name = "table", .role = .table },
    .{ .name = "table_cell", .role = .dataitem },
    .{ .name = "table_column_header", .role = .headeritem },
    .{ .name = "table_row_header", .role = .headeritem },
    .{ .name = "tearoff_menu_item", .role = .menuitem },
    .{ .name = "terminal", .role = .edit },
    .{ .name = "text", .role = .edit },
    .{ .name = "toggle_button", .role = .button },
    .{ .name = "tool_bar", .role = .toolbar },
    .{ .name = "tool_tip", .role = .tooltip },
    .{ .name = "tree", .role = .tree },
    .{ .name = "tree_table", .role = .tree },
    .{ .name = "unknown", .role = .unknown },
    .{ .name = "viewport", .role = .pane },
    .{ .name = "window", .role = .window },
    .{ .name = "extended", .role = null },
    .{ .name = "header", .role = .group },
    .{ .name = "footer", .role = .group },
    .{ .name = "paragraph", .role = .text },
    .{ .name = "ruler", .role = null },
    .{ .name = "application", .role = .window },
    .{ .name = "autocomplete", .role = .combobox },
    .{ .name = "editbar", .role = .edit },
    .{ .name = "embedded", .role = .pane },
    .{ .name = "entry", .role = .edit },
    .{ .name = "chart", .role = .image },
    .{ .name = "caption", .role = .text },
    .{ .name = "document_frame", .role = .document },
    .{ .name = "heading", .role = .text },
    .{ .name = "page", .role = .pane },
    .{ .name = "section", .role = .group },
    .{ .name = "redundant_object", .role = null },
    .{ .name = "form", .role = .group },
    .{ .name = "link", .role = .link },
    .{ .name = "input_method_window", .role = .window },
    .{ .name = "table_row", .role = .dataitem },
    .{ .name = "tree_item", .role = .treeitem },
    .{ .name = "document_spreadsheet", .role = .document },
    .{ .name = "document_presentation", .role = .document },
    .{ .name = "document_text", .role = .document },
    .{ .name = "document_web", .role = .document },
    .{ .name = "document_email", .role = .document },
    .{ .name = "comment", .role = .group },
    .{ .name = "list_box", .role = .list },
    .{ .name = "grouping", .role = .group },
    .{ .name = "image_map", .role = .image },
    .{ .name = "notification", .role = .pane },
    .{ .name = "info_bar", .role = .statusbar },
    .{ .name = "level_bar", .role = .progressbar },
    .{ .name = "title_bar", .role = .titlebar },
    .{ .name = "block_quote", .role = .group },
    .{ .name = "audio", .role = null },
    .{ .name = "video", .role = null },
    .{ .name = "definition", .role = .text },
    .{ .name = "article", .role = .group },
    .{ .name = "landmark", .role = .group },
    .{ .name = "log", .role = .group },
    .{ .name = "marquee", .role = .text },
    .{ .name = "math", .role = .text },
    .{ .name = "rating", .role = .slider },
    .{ .name = "timer", .role = .text },
    .{ .name = "static", .role = .text },
    .{ .name = "math_fraction", .role = .text },
    .{ .name = "math_root", .role = .text },
    .{ .name = "subscript", .role = .text },
    .{ .name = "superscript", .role = .text },
    .{ .name = "description_list", .role = .list },
    .{ .name = "description_term", .role = .listitem },
    .{ .name = "description_value", .role = .text },
    .{ .name = "footnote", .role = .text },
    .{ .name = "content_deletion", .role = .text },
    .{ .name = "content_insertion", .role = .text },
    .{ .name = "mark", .role = .text },
    .{ .name = "suggestion", .role = .text },
    .{ .name = "push_button_menu", .role = .splitbutton },
    .{ .name = "switch", .role = .checkbox },
};

/// The core role of AT-SPI role `r` and, when the core has none, the
/// AT-SPI name to show. A text that cannot be typed into is text, not an
/// edit field (GTK 4 gives role `text` to both).
pub fn of(r: u32, editable: bool) struct { Role, ?[]const u8 } {
    if (r >= table.len) return .{ .unknown, "?" };
    const e = table[r];
    const role = e.role orelse return .{ .unknown, e.name };
    if (role == .edit and !editable and r != password_text) return .{ .text, null };
    return .{ role, null };
}

/// The AT-SPI name of role `r`.
fn name(r: u32) []const u8 {
    return if (r < table.len) table[r].name else "?";
}

/// AtspiStateType bits.
pub const State = enum(u6) {
    active = 1,
    busy = 3,
    checked = 4,
    collapsed = 5,
    defunct = 6,
    editable = 7,
    enabled = 8,
    expandable = 9,
    expanded = 10,
    focusable = 11,
    focused = 12,
    horizontal = 14,
    iconified = 15,
    modal = 16,
    multi_line = 17,
    multiselectable = 18,
    pressed = 20,
    selectable = 22,
    selected = 23,
    sensitive = 24,
    showing = 25,
    single_line = 26,
    vertical = 29,
    visible = 30,
    indeterminate = 32,
    checkable = 41,
    read_only = 43,
};

/// The two words of GetState as one set.
pub const States = struct {
    bits: u64 = 0,

    pub fn of(words: []const u32) States {
        var s: States = .{};
        if (words.len > 0) s.bits |= words[0];
        if (words.len > 1) s.bits |= @as(u64, words[1]) << 32;
        return s;
    }

    pub fn has(s: States, st: State) bool {
        return s.bits & (@as(u64, 1) << @backingInt(st)) != 0;
    }

    /// The core's states. `enabled`: GTK 4 gives SENSITIVE alone, Chromium
    /// and Qt ENABLED too, so either one is enough.
    pub fn toCore(s: States) core.uitree.States {
        return .{
            .focused = s.has(.focused),
            .disabled = !(s.has(.sensitive) or s.has(.enabled)),
            .checked = s.has(.checked),
            .mixed = s.has(.indeterminate) and (s.has(.checkable) or s.has(.checked)),
            .expanded = s.has(.expandable) and s.has(.expanded),
            .collapsed = s.has(.expandable) and !s.has(.expanded),
            .selected = s.has(.selected),
            .offscreen = !s.has(.showing) or !s.has(.visible),
        };
    }
};

/// The interfaces an element offers, from GetInterfaces or Cache.GetItems.
pub const Interfaces = packed struct(u16) {
    component: bool = false,
    action: bool = false,
    text: bool = false,
    editable_text: bool = false,
    value: bool = false,
    selection: bool = false,
    application: bool = false,
    _pad: u9 = 0,

    pub fn of(names: []const []const u8) Interfaces {
        var i: Interfaces = .{};
        for (names) |n| {
            const short = if (std.mem.startsWith(u8, n, "org.a11y.atspi.")) n["org.a11y.atspi.".len..] else continue;
            if (std.mem.eql(u8, short, "Component")) i.component = true;
            if (std.mem.eql(u8, short, "Action")) i.action = true;
            if (std.mem.eql(u8, short, "Text")) i.text = true;
            if (std.mem.eql(u8, short, "EditableText")) i.editable_text = true;
            if (std.mem.eql(u8, short, "Value")) i.value = true;
            if (std.mem.eql(u8, short, "Selection")) i.selection = true;
            if (std.mem.eql(u8, short, "Application")) i.application = true;
        }
        return i;
    }
};

/// The actions a snapshot shows for an element, from what it is: action
/// names cost a round trip per action, and only an action reads them
/// (`Live`). GTK 4 labels expose clipboard actions that act on nothing a
/// model would aim at.
pub fn actions(r: u32, s: States, ifs: Interfaces) core.uitree.Actions {
    const role, _ = of(r, s.has(.editable));
    return .{
        .invoke = switch (role) {
            .button, .link, .menuitem, .tabitem, .splitbutton => true,
            else => false,
        },
        .toggle = s.has(.checkable) or role == .checkbox or role == .radio,
        .value = (ifs.editable_text and s.has(.editable)) or (r == entry and s.has(.editable)),
        .expand_collapse = s.has(.expandable),
        .select = s.has(.selectable),
    };
}

const testing = std.testing;

test "every AT-SPI role of at-spi2-core 2.62 has an entry, in order" {
    try testing.expectEqual(@as(usize, 131), table.len);
    try testing.expectEqualStrings("password_text", name(password_text));
    try testing.expectEqualStrings("document_web", name(document_web));
    try testing.expectEqualStrings("switch", name(130));
}

test "a role the core has no name for keeps its AT-SPI name" {
    const r, const n = of(74, false);
    try testing.expectEqual(Role.unknown, r);
    try testing.expectEqualStrings("ruler", n.?);
    const b, const none = of(43, false);
    try testing.expectEqual(Role.button, b);
    try testing.expect(none == null);
}

test "a GTK 4 text is an edit field only when editable; a password field always is" {
    try testing.expectEqual(Role.edit, of(text, true)[0]);
    try testing.expectEqual(Role.text, of(text, false)[0]);
    try testing.expectEqual(Role.edit, of(password_text, false)[0]);
}

test "GTK 4 sensitive is enabled, a hidden element is off screen" {
    // The fixture's frame: SENSITIVE, SHOWING, VISIBLE (measured).
    const s = States.of(&.{ 1124073472, 0 });
    try testing.expect(!s.toCore().disabled);
    try testing.expect(!s.toCore().offscreen);
    // Chromium's hidden tab contents: ENABLED and SENSITIVE alone.
    const hidden = States.of(&.{ (1 << 8) | (1 << 24), 0 });
    try testing.expect(hidden.toCore().offscreen);
    try testing.expect(States.of(&.{ 0, 1 << (41 - 32) }).has(.checkable));
}
