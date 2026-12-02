"""The GTK 4 fixture of the Linux selftests (US-076).

Run with `python3 -I` inside a test session (tools/linux-session). It opens
"Fixture neo-compute" and writes every event it receives, one timestamped
JSON line each, to the file NC_FIXTURE_LOG names, so a selftest proves the
real effect of an action rather than the call that asked for it.

  gtk_fixture.py [--fullscreen] [--app-id ID] [--steal-focus-after N]
  gtk_fixture.py --role decoy [--fullscreen] [--animate] [--app-id ID]
  gtk_fixture.py --role canvas [--fullscreen] [--app-id ID]
  gtk_fixture.py --role swatch [--size WxH] [--min-size WxH] [--app-id ID]
  gtk_fixture.py --role clip [--app-id ID]
  gtk_fixture.py --role marks [--size WxH] [--app-id ID]
  gtk_fixture.py --role notify [--app-id ID]
  gtk_fixture.py --role many [--count N] [--app-id ID]

The marks role paints solid color rectangles of odd sizes on white, each a
named control of the layout ("mark:<n>"), so a selftest finds each one in a
capture and compares it with the rectangle the fixture wrote (US-096).

The clip role owns and reads the clipboard on signals (US-098): SIGUSR1
copies "nc-clip-<n> é" (n counts the copies), SIGUSR2 copies "nc-secret"
with the x-kde-passwordManagerHint format a password manager adds,
SIGWINCH copies 9,000 digits, and SIGHUP reads the clipboard's text,
logging "copied" or "pasted" with it.

The swatch role paints its whole window one color, red first (probe A25,
US-095). SIGUSR2 moves to the next color (green, blue, then red again) and
SIGUSR1 starts or stops an animation that repaints it at every frame; each
paint logs "drawn" with the color's index, so a probe knows what the
client last drew. --size sets the window's default size, --min-size the
size its painted area asks for: Mutter keeps a window that large even past
the display's edges (US-103's 2560x1440 window). Its buttons
"Animer" and "Arrêter" start and stop that animation, and "Rien" only
logs its click: an action whose effect AT-SPI never reports (US-096).

The decoy role holds the user's place in the background selftest (US-100):
it logs every key it receives. With --animate it repaints a strip at
every frame, a window above the target that never stops changing.

The main role's buttons "Ouvrir une fenêtre" and "Ouvrir plus tard" open a
second window, "Fenêtre ouverte neo-compute", at once or 600 ms after the
click, and log "opened": a window of the target that takes the focus on
its own (US-101). SIGUSR2 closes those windows. "Inactif" is never
enabled: an action on it waits until its precondition times out.

The notify role (US-101, the token probe) is the target that a user
brings to the front through the Shell: its button "Notifier" sends a
critical notification through org.freedesktop.Notifications, as libnotify
does, with a default action; when the Shell signals ActivationToken then
ActionInvoked, the window is focused with that token
(gtk_window_set_startup_id). "Se présenter" calls gtk_window_present, for
which GTK asks Mutter for a token of its own. "Inactif" is never enabled.
Each step is logged.

The many role opens N small windows, "Fenêtre <i> neo-compute" (1 to N,
--count, 50 by default), and logs "many" once every one of them is mapped:
the desktop of 50 windows the window_list budget is stated for (US-115).

The canvas role is one drawing area filling the window, which logs its
pointer motions, clicks and releases in its own coordinates (EP-024).
With --steal-focus-after N, the text view gives the keyboard focus to the
button "Valider" as soon as it has received N insertions, and logs
"focus-stolen": a text whose field goes away midway (US-092).

Each line holds "t" (Unix time, seconds), "mono_ns" (CLOCK_MONOTONIC, the
clock of the selftests) and "event". Once its window has settled, and again
after each change of its size, the fixture writes a "layout" line with the
rectangle of each control and of each label ("label:<text>") in the
coordinates of its surface. Each control is named by its label
(labelled-by), as in a well-written application (US-086). The button
"Ajouter" makes a button "Apparu" appear 600 ms later and logs "appeared"
then (US-088). SIGUSR1 closes the open popovers. A password field's value
never reaches the log: only its length.
"""

import json
import os
import sys
import time

MISSING = "PyGObject et GTK 4 requis : installe python3-gobject et gtk4."

try:
    import gi

    gi.require_version("Gtk", "4.0")
    gi.require_version("Gdk", "4.0")
    from gi.repository import Gdk, Gio, GLib, Gtk
except (ImportError, ValueError):
    print(MISSING, file=sys.stderr)
    sys.exit(77)


class Log:
    def __init__(self, path):
        self.file = open(path, "a", buffering=1, encoding="utf-8") if path else None

    def write(self, event, **fields):
        line = {"t": time.time(), "mono_ns": time.monotonic_ns(), "event": event}
        line.update(fields)
        text = json.dumps(line, ensure_ascii=False)
        if self.file:
            self.file.write(text + "\n")
        else:
            print(text, flush=True)


def modifiers(state):
    names = []
    for flag, name in (
        (Gdk.ModifierType.SHIFT_MASK, "shift"),
        (Gdk.ModifierType.CONTROL_MASK, "control"),
        (Gdk.ModifierType.ALT_MASK, "alt"),
        (Gdk.ModifierType.SUPER_MASK, "super"),
        (Gdk.ModifierType.META_MASK, "meta"),
        (Gdk.ModifierType.LOCK_MASK, "lock"),
    ):
        if state & flag:
            names.append(name)
    return names


def name_of(widget):
    """The nearest named control holding `widget`."""
    while widget is not None:
        name = widget.get_name()
        if name and not name.startswith("Gtk"):
            return name
        widget = widget.get_parent()
    return None


class Fixture:
    def __init__(self, app, args, log):
        self.log = log
        self.args = args
        self.window = Gtk.ApplicationWindow(application=app)
        self.controls = {}
        self.labels = {}
        if args.role == "decoy":
            self.window.set_title("Leurre neo-compute")
            self.build_decoy()
        elif args.role == "canvas":
            self.window.set_title("Canevas neo-compute")
            self.build_canvas()
        elif args.role == "swatch":
            self.window.set_title("Nuancier neo-compute")
            self.build_swatch()
        elif args.role == "marks":
            self.window.set_title("Repères neo-compute")
            self.build_marks()
        elif args.role == "notify":
            self.window.set_title("Notifieur neo-compute")
            self.build_notify()
        elif args.role == "clip":
            self.window.set_title("Presse-papiers neo-compute")
            self.copies = 0
            self.window.set_child(self.named(Gtk.Label(label="Presse-papiers"), "clip"))
        else:
            self.window.set_title("Fixture neo-compute")
            self.build_main()
        self.window.set_default_size(*(args.size or (1000, 760)))
        self.window.connect("notify::is-active", self.on_active)
        keys = Gtk.EventControllerKey()
        keys.set_propagation_phase(Gtk.PropagationPhase.CAPTURE)
        keys.connect("key-pressed", self.on_key, True)
        keys.connect("key-released", self.on_key, False)
        self.window.add_controller(keys)
        if args.role == "main":
            click = Gtk.GestureClick(button=0)
            click.set_propagation_phase(Gtk.PropagationPhase.CAPTURE)
            click.connect("pressed", self.on_click)
            click.connect("released", self.on_release)
            self.window.add_controller(click)
            scroll = Gtk.EventControllerScroll(flags=Gtk.EventControllerScrollFlags.BOTH_AXES)
            scroll.set_propagation_phase(Gtk.PropagationPhase.CAPTURE)
            scroll.connect("scroll", self.on_scroll)
            self.window.add_controller(scroll)
        if args.fullscreen:
            self.window.fullscreen()
        self.window.connect("map", lambda *_: GLib.timeout_add(200, self.write_layout))
        self.last_size = None
        self.written_size = None
        self.window.present()

    def named(self, widget, name):
        widget.set_name(name)
        self.controls[name] = widget
        return widget

    def build_decoy(self):
        label = self.named(Gtk.Label(label="Leurre : chaque touche reçue est journalisée"), "decoy")
        label.set_hexpand(True)
        label.set_vexpand(True)
        if not self.args.animate:
            self.window.set_child(label)
            return
        self.frames = 0
        strip = self.named(Gtk.DrawingArea(content_height=40), "animation")
        strip.set_hexpand(True)
        strip.set_draw_func(lambda _a, cr, w, _h: (cr.set_source_rgb(0.2, 0.2, 0.2), cr.paint(), cr.set_source_rgb(0.9, 0.6, 0.1), cr.rectangle((self.frames * 7) % max(w, 1), 0, 60, 40), cr.fill()))

        def step(widget, _clock):
            self.frames += 1
            widget.queue_draw()
            return True

        strip.add_tick_callback(step)
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        box.append(strip)
        box.append(label)
        self.window.set_child(box)

    NOTIFY_TITLE = "Notification neo-compute"

    def build_notify(self):
        self.token = ""
        self.notification = 0
        self.bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
        self.bus.signal_subscribe(
            "org.freedesktop.Notifications", "org.freedesktop.Notifications", None,
            "/org/freedesktop/Notifications", None, Gio.DBusSignalFlags.NONE, self.on_notification)
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        send = self.named(Gtk.Button(label="Notifier"), "notify")
        send.connect("clicked", lambda *_: self.notify())
        present = self.named(Gtk.Button(label="Se présenter"), "present")
        present.connect("clicked", lambda *_: self.present_self())
        # Never enabled: ui_act waits for it, an action that runs while the
        # user clicks the notification.
        idle = self.named(Gtk.Button(label="Inactif"), "disabled")
        idle.set_sensitive(False)
        box.append(send)
        box.append(present)
        box.append(idle)
        self.window.set_child(box)

    def notify(self):
        hints = {"urgency": GLib.Variant("y", 2)}
        reply = self.bus.call_sync(
            "org.freedesktop.Notifications", "/org/freedesktop/Notifications",
            "org.freedesktop.Notifications", "Notify",
            GLib.Variant("(susssasa{sv}i)", ("neo-compute", 0, "", Fixture.NOTIFY_TITLE, "Ouvre le notifieur", ["default", "Ouvrir"], hints, -1)),
            GLib.VariantType("(u)"), Gio.DBusCallFlags.NONE, -1, None)
        self.notification = reply.unpack()[0]
        self.log.write("notified", id=self.notification)

    def on_notification(self, _bus, _sender, _path, _iface, signal, params):
        values = params.unpack()
        if values[0] != self.notification:
            return
        if signal == "ActivationToken":
            self.token = values[1]
            self.log.write("activation-token", token=self.token)
        elif signal == "ActionInvoked":
            self.log.write("action-invoked", action=values[1], token=self.token)
            self.window.set_startup_id(self.token)

    def present_self(self):
        self.window.present()
        self.log.write("presented")

    def build_canvas(self):
        canvas = self.named(Gtk.DrawingArea(), "canvas")
        canvas.set_hexpand(True)
        canvas.set_vexpand(True)
        canvas.set_draw_func(lambda _a, cr, w, h: (cr.set_source_rgb(0.95, 0.95, 0.9), cr.paint()))
        pointer = Gtk.EventControllerMotion()
        pointer.connect("motion", lambda _c, x, y: self.log.write("pointer", control="canvas", x=x, y=y))
        canvas.add_controller(pointer)
        click = Gtk.GestureClick(button=0)
        click.connect("pressed", lambda g, n, x, y: self.log.write("click", control="canvas", button=g.get_current_button(), n_press=n, x=x, y=y))
        click.connect("released", lambda g, n, x, y: self.log.write("release", control="canvas", button=g.get_current_button(), x=x, y=y))
        canvas.add_controller(click)
        scroll = Gtk.EventControllerScroll(flags=Gtk.EventControllerScrollFlags.BOTH_AXES)
        scroll.connect("scroll", self.on_scroll)
        canvas.add_controller(scroll)
        self.window.set_child(canvas)

    SWATCHES = ((0.9, 0.1, 0.1), (0.1, 0.8, 0.1), (0.1, 0.2, 0.9))

    # Position, size and color of each mark, in the white canvas.
    MARKS = (
        ((24, 20), (61, 23), (0.85, 0.0, 0.0)),
        ((150, 48), (37, 41), (0.0, 0.6, 0.0)),
        ((300, 30), (83, 17), (0.0, 0.0, 0.85)),
        ((60, 160), (29, 59), (0.85, 0.0, 0.85)),
        ((240, 190), (101, 33), (0.0, 0.6, 0.6)),
        ((420, 120), (45, 45), (0.0, 0.0, 0.0)),
    )

    def build_marks(self):
        canvas = Gtk.Fixed()
        canvas.set_hexpand(True)
        canvas.set_vexpand(True)
        white = Gtk.DrawingArea()
        white.set_draw_func(lambda _a, cr, _w, _h: (cr.set_source_rgb(1, 1, 1), cr.paint()))
        white.set_hexpand(True)
        white.set_vexpand(True)
        overlay = Gtk.Overlay()
        overlay.set_child(white)
        overlay.add_overlay(canvas)
        for i, ((x, y), (w, h), rgb) in enumerate(Fixture.MARKS):
            area = self.named(Gtk.DrawingArea(), "mark:%d" % i)
            area.set_content_width(w)
            area.set_content_height(h)
            area.set_size_request(w, h)
            area.set_draw_func(lambda _a, cr, _w, _h, c=rgb: (cr.set_source_rgb(*c), cr.paint()))
            canvas.put(area, x, y)
        self.window.set_child(overlay)

    def build_swatch(self):
        self.swatch = 0
        self.tick = None
        self.frames = 0
        area = self.named(Gtk.DrawingArea(), "swatch")
        area.set_hexpand(True)
        area.set_vexpand(True)
        if self.args.min_size:
            area.set_size_request(*self.args.min_size)

        def draw(_a, cr, _w, _h):
            r, g, b = Fixture.SWATCHES[self.swatch]
            # The animation steps the shade through 8 levels, 2 apart, so
            # that each frame changes pixels without leaving the swatch's
            # color (within 14 of it). Two levels alternating aliased: a
            # stream that records every other frame saw the same one.
            shade = (self.frames % 8) * 2 / 255 if self.tick is not None else 0.0
            cr.set_source_rgb(r - shade, g, b)
            cr.paint()
            self.log.write("drawn", swatch=self.swatch, frame=self.frames)

        area.set_draw_func(draw)
        row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
        for label, on in (("Animer", True), ("Arrêter", False), ("Rien", None)):
            button = self.named(Gtk.Button(label=label), "button:" + label)
            button.connect("clicked", self.on_swatch_button, label, on)
            row.append(button)
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        box.append(row)
        box.append(area)
        self.window.set_child(box)

    def on_swatch_button(self, _button, label, on):
        self.log.write("clicked", name=label)
        if on is not None and (self.tick is None) == on:
            self.toggle_animation()

    def copy(self, secret, long=False):
        clipboard = self.window.get_clipboard()
        if long:
            text = "0123456789" * 900
            clipboard.set(text)
        elif secret:
            text = "nc-secret"
            providers = [
                Gdk.ContentProvider.new_for_bytes("text/plain;charset=utf-8", GLib.Bytes.new(text.encode())),
                Gdk.ContentProvider.new_for_bytes("x-kde-passwordManagerHint", GLib.Bytes.new(b"secret")),
            ]
            clipboard.set_content(Gdk.ContentProvider.new_union(providers))
        else:
            self.copies += 1
            text = "nc-clip-%d é" % self.copies
            clipboard.set(text)
        self.log.write("copied", text=text[:40], length=len(text), secret=secret)
        return True

    def paste(self):
        clipboard = self.window.get_clipboard()

        def done(cb, result):
            try:
                text = cb.read_text_finish(result)
            except GLib.Error as e:
                self.log.write("pasted", error=e.message)
                return
            self.log.write("pasted", text=text, length=len(text or ""))

        clipboard.read_text_async(None, done)
        return True

    def next_swatch(self):
        self.swatch = (self.swatch + 1) % len(Fixture.SWATCHES)
        self.controls["swatch"].queue_draw()
        self.log.write("swatch", swatch=self.swatch)
        return True

    def toggle_animation(self):
        area = self.controls["swatch"]
        if self.tick is None:

            def step(widget, _clock):
                self.frames += 1
                widget.queue_draw()
                return True

            self.tick = area.add_tick_callback(step)
            self.log.write("animation", on=True)
        else:
            area.remove_tick_callback(self.tick)
            self.tick = None
            self.log.write("animation", on=False)
        return True

    def build_main(self):
        grid = Gtk.Grid(column_spacing=12, row_spacing=8, margin_top=12, margin_bottom=12, margin_start=12, margin_end=12)
        self.window.set_child(grid)
        row = 0

        def add(label, widget, width=1, named=None):
            nonlocal row
            text = Gtk.Label(label=label, xalign=0)
            self.labels["label:" + label] = text
            grid.attach(text, 0, row, 1, 1)
            grid.attach(widget, 1, row, width, 1)
            # The mnemonic widget of a label is labelled by it (GTK 4).
            text.set_mnemonic_widget(named or widget)
            row += 1

        button = self.named(Gtk.Button(label="Valider"), "button")
        button.connect("clicked", lambda *_: self.log.write("activate", control="button"))
        add("Bouton", button)

        check = self.named(Gtk.CheckButton(label="Case à cocher"), "checkbox")
        check.connect("toggled", lambda w: self.log.write("value", control="checkbox", value=w.get_active()))
        add("Case", check)

        entry = self.named(Gtk.Entry(placeholder_text="Champ de texte"), "entry")
        entry.connect("changed", lambda w: self.log.write("text", control="entry", value=w.get_text()))
        add("Texte", entry)

        password = self.named(Gtk.PasswordEntry(show_peek_icon=True), "password")
        password.connect("changed", lambda w: self.log.write("text", control="password", length=len(w.get_text())))
        add("Mot de passe", password)

        scale = self.named(Gtk.Scale.new_with_range(Gtk.Orientation.HORIZONTAL, 0, 100, 1), "slider")
        scale.set_hexpand(True)
        scale.connect("value-changed", lambda w: self.log.write("value", control="slider", value=w.get_value()))
        add("Curseur", scale)

        listbox = Gtk.ListBox()
        for i in range(1, 31):
            listbox.append(Gtk.Label(label=f"Entrée {i}", xalign=0))
        listbox.connect("row-selected", self.on_row)
        scrolled = self.named(Gtk.ScrolledWindow(min_content_height=120), "list")
        scrolled.set_child(listbox)
        scrolled.get_vadjustment().connect("value-changed", lambda adj: self.log.write("scroll", control="list", value=adj.get_value()))
        add("Liste", scrolled, named=listbox)

        dropdown = self.named(Gtk.DropDown.new_from_strings(["Un", "Deux", "Trois", "Quatre"]), "dropdown")
        dropdown.connect("notify::selected", lambda w, _: self.log.write("value", control="dropdown", value=w.get_selected()))
        add("Liste déroulante", dropdown)

        text = Gtk.TextView()
        self.inserts = 0

        def inserted(_b, _it, s, _n):
            self.log.write("text", control="textview", inserted=s)
            self.inserts += 1
            if self.args.steal_after and self.inserts == self.args.steal_after:
                self.controls["button"].grab_focus()
                self.log.write("focus-stolen", control="textview", after=self.inserts)

        text.get_buffer().connect("insert-text", inserted)
        frame = self.named(Gtk.ScrolledWindow(min_content_height=80), "textview")
        frame.set_child(text)
        add("Zone de texte", frame, named=text)

        drag = self.named(self.zone("Glisse-moi"), "drag-source")
        source = Gtk.DragSource(actions=Gdk.DragAction.COPY)
        source.connect("prepare", lambda *_: Gdk.ContentProvider.new_for_value("nc-drag"))
        drag.add_controller(source)
        drop = self.named(self.zone("Dépose ici"), "drop-target")
        target = Gtk.DropTarget.new(str, Gdk.DragAction.COPY)
        target.connect("drop", self.on_drop)
        drop.add_controller(target)
        zones = Gtk.Box(spacing=12)
        zones.append(drag)
        zones.append(drop)
        add("Glisser-déposer", zones)

        hover = self.named(self.zone("Survole-moi"), "hover")
        motion = Gtk.EventControllerMotion()
        motion.connect("enter", lambda _c, x, y: self.log.write("enter", control="hover", x=x, y=y))
        motion.connect("leave", lambda _c: self.log.write("leave", control="hover"))
        hover.add_controller(motion)
        add("Survol", hover)

        late = Gtk.Box(spacing=12)
        adder = self.named(Gtk.Button(label="Ajouter"), "add")
        adder.connect("clicked", lambda *_: GLib.timeout_add(600, self.appear, late))
        late.append(adder)
        # In the same row, so the fixture's minimum size stays under the
        # rectangles windows-manage asks for.
        self.opened = []
        now = self.named(Gtk.Button(label="Ouvrir une fenêtre"), "open-window")
        now.connect("clicked", lambda *_: self.open_window(0))
        later = self.named(Gtk.Button(label="Ouvrir plus tard"), "open-later")
        later.connect("clicked", lambda *_: self.open_window(600))
        # Never enabled: ui_act waits for it (US-054), an action that runs
        # for Session.enable_wait_ms.
        idle = self.named(Gtk.Button(label="Inactif"), "disabled")
        idle.set_sensitive(False)
        late.append(now)
        late.append(later)
        late.append(idle)
        add("Apparition", late)

        canvas = self.named(Gtk.DrawingArea(content_width=400, content_height=120), "canvas")
        canvas.set_draw_func(lambda _a, cr, w, h: (cr.set_source_rgb(0.9, 0.9, 0.95), cr.paint()))
        pointer = Gtk.EventControllerMotion()
        pointer.connect("motion", lambda _c, x, y: self.log.write("pointer", control="canvas", x=x, y=y))
        canvas.add_controller(pointer)
        add("Canevas", canvas)


    def open_window(self, delay_ms):
        def show():
            win = Gtk.Window(application=self.window.get_application(), title="Fenêtre ouverte neo-compute")
            win.set_default_size(360, 200)
            win.set_child(Gtk.Label(label="Fenêtre ouverte"))
            win.present()
            self.opened.append(win)
            self.log.write("opened", delay_ms=delay_ms)
            return False

        if delay_ms:
            GLib.timeout_add(delay_ms, show)
        else:
            show()

    def close_opened(self):
        for win in self.opened:
            win.destroy()
        self.opened = []
        self.log.write("closed-opened")
        return True

    def appear(self, box):
        box.append(Gtk.Button(label="Apparu"))
        self.log.write("appeared", control="add")
        return False

    def zone(self, text):
        label = Gtk.Label(label=text)
        label.set_size_request(160, 48)
        box = Gtk.Box()
        box.append(label)
        box.add_css_class("frame")
        return box

    def on_row(self, _listbox, row):
        if row is not None:
            self.log.write("value", control="list", value=row.get_index())

    def on_drop(self, _target, value, x, y):
        self.log.write("drop", control="drop-target", value=value, x=x, y=y)
        return True

    def on_active(self, window, _):
        self.log.write("active", value=window.is_active())

    def on_key(self, _controller, keyval, keycode, state, pressed):
        if name_of(self.window.get_focus()) == "password":
            # The keys typed in the password field would spell its value.
            self.log.write("key", pressed=pressed, control="password", modifiers=modifiers(state))
            return False
        self.log.write(
            "key",
            pressed=pressed,
            keysym=keyval,
            name=Gdk.keyval_name(keyval),
            keycode=keycode,
            modifiers=modifiers(state),
        )
        return False

    def on_click(self, gesture, n_press, x, y):
        picked = self.window.pick(x, y, Gtk.PickFlags.DEFAULT)
        # sx, sy: surface coordinates, those of the layout's rectangles.
        ox, oy = self.window.get_surface_transform()
        self.log.write("click", button=gesture.get_current_button(), n_press=n_press, x=x, y=y, sx=x + ox, sy=y + oy, control=name_of(picked))

    def on_release(self, gesture, n_press, x, y):
        self.log.write("release", button=gesture.get_current_button(), n_press=n_press, x=x, y=y)

    def on_scroll(self, _controller, dx, dy):
        self.log.write("wheel", dx=dx, dy=dy)
        return False

    def write_layout(self):
        # Written once the window has settled: full screen reached when
        # asked, and the same size over two checks 100 ms apart; then
        # checked again every 200 ms, and written after each change.
        size = (self.window.get_width(), self.window.get_height())
        if (self.args.fullscreen and not self.window.is_fullscreen()) or size != self.last_size:
            self.last_size = size
            GLib.timeout_add(100, self.write_layout)
            return False
        if size == self.written_size:
            GLib.timeout_add(200, self.write_layout)
            return False
        self.written_size = size
        GLib.timeout_add(200, self.write_layout)
        # Widget coordinates plus the surface transform (client-side
        # decorations and shadow) give surface coordinates.
        ox, oy = self.window.get_surface_transform()
        rects = {}
        for name, widget in list(self.controls.items()) + list(self.labels.items()):
            ok, bounds = widget.compute_bounds(self.window)
            if ok:
                rects[name] = [
                    round(bounds.get_x() + ox, 1),
                    round(bounds.get_y() + oy, 1),
                    round(bounds.get_width(), 1),
                    round(bounds.get_height(), 1),
                ]
        self.log.write(
            "layout",
            title=self.window.get_title(),
            active=self.window.is_active(),
            role=self.args.role,
            app_id=self.window.get_application().get_application_id(),
            surface=[self.window.get_width(), self.window.get_height()],
            controls=rects,
        )
        return False


class Args:
    def __init__(self, argv):
        self.role = "main"
        self.fullscreen = False
        self.app_id = "org.neocompute.Fixture"
        self.steal_after = 0
        self.size = None
        self.min_size = None
        self.animate = False
        self.count = 50
        i = 0
        while i < len(argv):
            a = argv[i]
            if a == "--role" and i + 1 < len(argv):
                self.role = argv[i + 1]
                i += 1
            elif a == "--app-id" and i + 1 < len(argv):
                self.app_id = argv[i + 1]
                i += 1
            elif a == "--steal-focus-after" and i + 1 < len(argv):
                self.steal_after = int(argv[i + 1])
                i += 1
            elif a == "--size" and i + 1 < len(argv):
                w, _, h = argv[i + 1].partition("x")
                self.size = (int(w), int(h))
                i += 1
            elif a == "--min-size" and i + 1 < len(argv):
                w, _, h = argv[i + 1].partition("x")
                self.min_size = (int(w), int(h))
                i += 1
            elif a == "--count" and i + 1 < len(argv):
                self.count = int(argv[i + 1])
                i += 1
            elif a == "--fullscreen":
                self.fullscreen = True
            elif a == "--animate":
                self.animate = True
            else:
                raise SystemExit(f"argument inconnu : {a}\n" + __doc__)
            i += 1
        if self.role not in ("main", "decoy", "canvas", "swatch", "clip", "marks", "notify", "many"):
            raise SystemExit("--role attend main, decoy, canvas, swatch, clip, marks, notify ou many")
        if self.role == "decoy" and self.app_id == "org.neocompute.Fixture":
            self.app_id = "org.neocompute.Decoy"
        if self.role == "canvas" and self.app_id == "org.neocompute.Fixture":
            self.app_id = "org.neocompute.Canvas"
        if self.role == "swatch" and self.app_id == "org.neocompute.Fixture":
            self.app_id = "org.neocompute.Swatch"
        if self.role == "marks" and self.app_id == "org.neocompute.Fixture":
            self.app_id = "org.neocompute.Marks"
        if self.role == "clip" and self.app_id == "org.neocompute.Fixture":
            self.app_id = "org.neocompute.Clip"
        if self.role == "notify" and self.app_id == "org.neocompute.Fixture":
            self.app_id = "org.neocompute.Notifier"
        if self.role == "many" and self.app_id == "org.neocompute.Fixture":
            self.app_id = "org.neocompute.Many"


def on_signal(number, callback):
    try:
        gi.require_version("GLibUnix", "2.0")
        from gi.repository import GLibUnix

        GLibUnix.signal_add(GLib.PRIORITY_DEFAULT, number, callback)
    except (ImportError, ValueError):
        GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, number, callback)


def close_popovers(keep):
    """SIGUSR1 closes every open popover: a selftest that opened the
    drop-down closes it without a key (US-087)."""
    def walk(widget):
        if isinstance(widget, Gtk.Popover):
            widget.popdown()
        child = widget.get_first_child()
        while child is not None:
            walk(child)
            child = child.get_next_sibling()
    for fixture in keep:
        walk(fixture.window)
    return True


def open_many(app, args, log, keep):
    """The many role: `args.count` small titled windows, "many" logged once
    each one is mapped."""
    mapped = []

    def on_map(window):
        mapped.append(window)
        if len(mapped) == args.count:
            log.write("many", count=len(mapped))

    for i in range(1, args.count + 1):
        window = Gtk.ApplicationWindow(application=app)
        window.set_title(f"Fenêtre {i} neo-compute")
        window.set_default_size(220, 120)
        window.set_child(Gtk.Label(label=f"Fenêtre {i}"))
        window.connect("map", on_map)
        keep.append(window)
        window.present()


def main():
    args = Args(sys.argv[1:])
    log = Log(os.environ.get("NC_FIXTURE_LOG"))
    app = Gtk.Application(application_id=args.app_id, flags=Gio.ApplicationFlags.NON_UNIQUE)
    keep = []
    if args.role == "many":
        app.connect("activate", lambda a: open_many(a, args, log, keep))
    else:
        app.connect("activate", lambda a: keep.append(Fixture(a, args, log)))
    on_signal(15, app.quit)
    if args.role == "swatch":
        on_signal(10, lambda: all(f.toggle_animation() for f in keep))
        on_signal(12, lambda: all(f.next_swatch() for f in keep))
    elif args.role == "clip":
        on_signal(10, lambda: all(f.copy(False) for f in keep))
        on_signal(12, lambda: all(f.copy(True) for f in keep))
        on_signal(1, lambda: all(f.paste() for f in keep))
        on_signal(28, lambda: all(f.copy(False, True) for f in keep))
    else:
        on_signal(10, lambda: close_popovers(keep))
        if args.role == "main":
            on_signal(12, lambda: all(f.close_opened() for f in keep))
    return app.run([sys.argv[0]])


if __name__ == "__main__":
    sys.exit(main())
