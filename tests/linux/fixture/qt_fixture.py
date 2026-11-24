"""The Qt 6 fixture of the Linux selftests (US-092).

Run with `python3 -I` inside a test session (tools/linux-session). It opens
"Qt neo-compute", a line edit above a plain text edit, and writes to the
file NC_FIXTURE_LOG names one timestamped JSON line per change of either:
{"t", "mono_ns", "event": "text", "control": "line" or "plain", "value"}.

  qt_fixture.py [--line]

The plain text edit has the keyboard focus, the line edit with --line.
Exits with code 77 when PySide6 is not installed.
"""

import json
import os
import sys
import time

try:
    from PySide6.QtWidgets import QApplication, QLineEdit, QPlainTextEdit, QVBoxLayout, QWidget
except ImportError:
    print("PySide6 requis : installe python3-pyside6.", file=sys.stderr)
    sys.exit(77)


def main():
    path = os.environ.get("NC_FIXTURE_LOG")
    if not path:
        print("NC_FIXTURE_LOG manquant.", file=sys.stderr)
        return 2
    out = open(path, "a", buffering=1, encoding="utf-8")

    def write(control, value):
        line = {"t": time.time(), "mono_ns": time.monotonic_ns(), "event": "text", "control": control, "value": value}
        out.write(json.dumps(line, ensure_ascii=False) + "\n")

    app = QApplication(sys.argv[:1])
    window = QWidget()
    window.setWindowTitle("Qt neo-compute")
    layout = QVBoxLayout(window)
    line = QLineEdit()
    plain = QPlainTextEdit()
    layout.addWidget(line)
    layout.addWidget(plain)
    line.textChanged.connect(lambda text: write("line", text))
    plain.textChanged.connect(lambda: write("plain", plain.toPlainText()))
    window.resize(600, 400)
    window.show()
    (line if "--line" in sys.argv[1:] else plain).setFocus()
    return app.exec()


if __name__ == "__main__":
    sys.exit(main())
