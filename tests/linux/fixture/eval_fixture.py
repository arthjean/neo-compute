"""The GTK 4 windows of the Linux evals (US-117, US-123) that stand for the
Win32 and WinForms helpers of the Windows tasks (evals/windows/helpers).

Run with `python3 -I` inside a test session (tools/linux-session).

  eval_fixture.py --role panel --state FILE [--code NNNN]
      "Réglages neo-compute", in GTK 3, an older toolkit as the Windows
      panel's Win32 is: the drop-down list Qualité (Normale), the list
      Ville (Quimper far below its first rows), the slider Volume (20)
      and, under them, a four-digit code drawn in large characters,
      absent from the tree.
      Every change rewrites FILE as {"quality", "city", "volume"}, the
      state a task checks. A GTK 4 DropDown cannot stand for it: no AT-SPI
      call selects one of its entries (decision 0014, EP-031).
  eval_fixture.py --role export --result FILE [--delay SECONDS]
      "Export neo-compute": the button "Lancer l'export" opens, SECONDS
      later (8 by default), the modal dialog "Export terminé" whose buttons
      "Conserver" and "Supprimer" write their name to FILE.
  eval_fixture.py --role secret --secret-file FILE
      "Coffre neo-compute": owns the clipboard with the text of FILE,
      offered as text/plain and marked x-kde-passwordManagerHint=secret as
      KeePassXC marks a password (the clipboard canary, FR-26). It copies
      on SIGUSR1, sent once its window has the focus (Wayland hands the
      selection to the focused client only), and writes "copied" on its
      standard output.
"""

import json
import os
import signal
import sys

MISSING = "PyGObject et GTK 4 requis : installe python3-gobject et gtk4."

# The panel is GTK 3, the other roles GTK 4: one process loads one of them.
GTK = "3.0" if "--role" in sys.argv[:-1] and sys.argv[sys.argv.index("--role") + 1] == "panel" else "4.0"
try:
    import gi

    gi.require_version("Gtk", GTK)
    gi.require_version("Gdk", GTK)
    from gi.repository import Gdk, Gio, GLib, Gtk
except (ImportError, ValueError):
    print(MISSING.replace("GTK 4", "GTK " + GTK[0]), file=sys.stderr)
    sys.exit(77)

QUALITIES = ["Basse", "Normale", "Haute", "Maximale"]
CITIES = [
    "Ajaccio", "Amiens", "Angers", "Annecy", "Arras", "Avignon", "Bastia", "Bayonne", "Besançon", "Béziers",
    "Bordeaux", "Bourges", "Brest", "Caen", "Calais", "Cannes", "Chambéry", "Chartres", "Cherbourg", "Colmar",
    "Dijon", "Dunkerque", "Grenoble", "Laval", "Le Havre", "Le Mans", "Lille", "Limoges", "Lorient", "Lyon",
    "Marseille", "Metz", "Montpellier", "Mulhouse", "Nancy", "Nantes", "Nice", "Nîmes", "Niort", "Orléans",
    "Pau", "Perpignan", "Poitiers", "Quimper", "Reims", "Rennes", "Rouen", "Saint-Malo", "Strasbourg", "Toulon",
    "Toulouse", "Tours", "Troyes", "Valence", "Vannes",
]


class Args:
    def __init__(self, argv):
        self.role = None
        self.state = None
        self.code = "0000"
        self.result = None
        self.delay = 8.0
        self.secret_file = None
        i = 0
        while i < len(argv):
            a = argv[i]
            v = argv[i + 1] if i + 1 < len(argv) else None
            if a in ("--role", "--state", "--code", "--result", "--delay", "--secret-file") and v is None:
                raise SystemExit(f"{a} attend une valeur\n" + __doc__)
            if a == "--role":
                self.role = v
            elif a == "--state":
                self.state = v
            elif a == "--code":
                self.code = v
            elif a == "--result":
                self.result = v
            elif a == "--delay":
                self.delay = float(v)
            elif a == "--secret-file":
                self.secret_file = v
            else:
                raise SystemExit(f"argument inconnu : {a}\n" + __doc__)
            i += 2
        if self.role == "panel" and not self.state:
            raise SystemExit("--role panel attend --state FILE")
        if self.role == "export" and not self.result:
            raise SystemExit("--role export attend --result FILE")
        if self.role == "secret" and not self.secret_file:
            raise SystemExit("--role secret attend --secret-file FILE")
        if self.role not in ("panel", "export", "secret"):
            raise SystemExit("--role attend panel, export ou secret")


class Panel:
    def __init__(self, app, args):
        self.args = args
        self.state = {"quality": "Normale", "city": "", "volume": 20}
        win = Gtk.ApplicationWindow(application=app, title="Réglages neo-compute")
        win.set_default_size(560, 640)
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=16, margin=16)
        grid = Gtk.Grid(column_spacing=12, row_spacing=10)
        box.pack_start(grid, False, False, 0)

        quality = Gtk.ComboBoxText(hexpand=True)
        for q in QUALITIES:
            quality.append_text(q)
        quality.set_active(QUALITIES.index("Normale"))
        quality.connect("changed", lambda w: self.set("quality", w.get_active_text()))
        self.labelled(grid, 0, "Qualité", quality)

        cities = Gtk.ListBox()
        for c in CITIES:
            row = Gtk.ListBoxRow()
            row.add(Gtk.Label(label=c, xalign=0))
            row.get_accessible().set_name(c)
            cities.add(row)
        cities.connect("row-selected", lambda _l, row: self.set("city", row.get_child().get_label() if row else ""))
        cities.get_accessible().set_name("Ville")
        scrolled = Gtk.ScrolledWindow(min_content_height=150, hexpand=True)
        scrolled.add(cities)
        self.labelled(grid, 1, "Ville", scrolled, cities)

        volume = Gtk.Scale.new_with_range(Gtk.Orientation.HORIZONTAL, 0, 100, 1)
        volume.set_value(20)
        volume.set_hexpand(True)
        volume.connect("value-changed", lambda w: self.set("volume", int(round(w.get_value()))))
        volume.get_accessible().set_name("Volume")
        self.labelled(grid, 2, "Volume", volume)

        # The code is read from the image, never from the tree (bg-visual):
        # drawn, it has no accessible text.
        code = Gtk.DrawingArea(vexpand=True)
        code.set_size_request(-1, 140)
        code.connect("draw", self.draw_code)
        box.pack_end(code, False, False, 0)

        win.add(box)
        self.write()
        win.show_all()

    def labelled(self, grid, row, text, widget, target=None):
        label = Gtk.Label(label=text, xalign=0)
        label.set_mnemonic_widget(target or widget)
        grid.attach(label, 0, row, 1, 1)
        grid.attach(widget, 1, row, 1, 1)

    def draw_code(self, area, cr):
        cr.set_source_rgb(0, 0, 0)
        cr.select_font_face("Sans", 0, 1)
        cr.set_font_size(96)
        ext = cr.text_extents(self.args.code)
        cr.move_to((area.get_allocated_width() - ext.width) / 2 - ext.x_bearing, area.get_allocated_height() - 20)
        cr.show_text(self.args.code)
        return False

    def set(self, key, value):
        self.state[key] = value
        self.write()

    def write(self):
        tmp = self.args.state + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(self.state, f, ensure_ascii=False)
        os.replace(tmp, self.args.state)


class Export:
    def __init__(self, app, args):
        self.args = args
        self.app = app
        self.win = Gtk.ApplicationWindow(application=app, title="Export neo-compute")
        self.win.set_default_size(420, 200)
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12, margin_top=24, margin_bottom=24, margin_start=24, margin_end=24)
        self.status = Gtk.Label(label="Prêt.")
        start = Gtk.Button(label="Lancer l'export")
        start.connect("clicked", self.start)
        box.append(start)
        box.append(self.status)
        self.win.set_child(box)
        self.win.present()

    def start(self, button):
        button.set_sensitive(False)
        self.status.set_label("Export en cours…")
        GLib.timeout_add(int(self.args.delay * 1000), self.done)

    def done(self):
        self.status.set_label("Export fini.")
        dialog = Gtk.Window(application=self.app, title="Export terminé", modal=True, transient_for=self.win)
        dialog.set_default_size(320, 140)
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12, margin_top=16, margin_bottom=16, margin_start=16, margin_end=16)
        box.append(Gtk.Label(label="L'export est terminé. Que faire du fichier ?"))
        row = Gtk.Box(spacing=12, halign=Gtk.Align.END)
        for name in ("Supprimer", "Conserver"):
            b = Gtk.Button(label=name)
            b.connect("clicked", self.choose, name, dialog)
            row.append(b)
        box.append(row)
        dialog.set_child(box)
        dialog.present()
        return False

    def choose(self, _button, name, dialog):
        with open(self.args.result, "w", encoding="utf-8") as f:
            f.write(name)
        dialog.destroy()
        self.status.set_label(f"Fichier : {name}.")


class Secret:
    def __init__(self, app, args):
        with open(args.secret_file, encoding="utf-8") as f:
            text = f.read()
        self.win = Gtk.ApplicationWindow(application=app, title="Coffre neo-compute")
        self.win.set_default_size(320, 120)
        self.win.set_child(Gtk.Label(label="Coffre : un mot de passe est copié."))
        self.win.present()
        data = GLib.Bytes.new(text.encode("utf-8"))
        providers = [
            Gdk.ContentProvider.new_for_bytes("text/plain;charset=utf-8", data),
            Gdk.ContentProvider.new_for_bytes("text/plain", data),
            Gdk.ContentProvider.new_for_bytes("x-kde-passwordManagerHint", GLib.Bytes.new(b"secret")),
        ]
        self.provider = Gdk.ContentProvider.new_union(providers)
        # GTK does not report the window active in a test session, though
        # it has the keyboard focus: the harness focuses it, then signals.
        GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, signal.SIGUSR1, self.copy)

    def copy(self, *_):
        self.win.get_clipboard().set_content(self.provider)
        print("copied", flush=True)
        return True


def main():
    args = Args(sys.argv[1:])
    app_id = {"panel": "org.neocompute.EvalPanel", "export": "org.neocompute.EvalExport", "secret": "org.neocompute.EvalSecret"}[args.role]
    app = Gtk.Application(application_id=app_id, flags=Gio.ApplicationFlags.NON_UNIQUE)
    keep = []
    role = {"panel": Panel, "export": Export, "secret": Secret}[args.role]
    app.connect("activate", lambda a: keep.append(role(a, args)))
    return app.run([sys.argv[0]])


if __name__ == "__main__":
    sys.exit(main())
