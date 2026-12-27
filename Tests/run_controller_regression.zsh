#!/bin/zsh
# Run on macOS with the command line tools. No live reader, models or accounts.
set -euo pipefail
cd "${0:A:h}/.."
temp=$(mktemp -d "${TMPDIR:-/tmp}/shiori-controller.XXXXXX")
trap 'rm -rf "$temp"' EXIT
mkdir -p "$temp/profile"
# Build the fixture in the same Swift file for private member access. Only OS
# boundaries and recognition inputs are substituted. Fail on source drift.
python3 - "$temp/Fixture.swift" <<'PY'
from pathlib import Path
import sys

def replace(text, before, after):
    if text.count(before) != 1:
        raise SystemExit(f"Controller regression fixture no longer matches {before!r}")
    return text.replace(before, after)

def body(text, signature, content):
    if text.count(signature) != 1:
        raise SystemExit(f"Cannot locate a unique {signature!r}")
    start = text.index("{", text.index(signature))
    end = text.index("\n    }", start)
    return text[:start+1] + "\n        " + content + text[end:]

def source(name):
    return (Path("Sources") / (name + ".swift")).read_text()

app = source("App")
# Keep the actual editor callbacks, including post-edit probe invalidation.
# Skip app storage discovery, login, system permissions, hotkeys and menus.
bindings = app[app.index("        overlay.onBubbleAction ="):app.index("        do {\n            let support = try AppStorage.directory()")]
if not bindings or "overlay.onEditingChanged" not in bindings or "AppStorage" in bindings:
    raise SystemExit("Unexpected controller startup layout")
app = body(app, "func applicationDidFinishLaunching(", "buildWindow()\n" + bindings)
app = replace(app, "private let defaults = UserDefaults.standard",
              "private let defaults = UserDefaults(suiteName: ControllerRegression.suite)!")
app = replace(app, "let foreground = NSWorkspace.shared.frontmostApplication?.processIdentifier",
              "let foreground: pid_t? = capture.fixtureInBackground ? nil : source.processID")
app = replace(app, "ReaderCapture.visibleWindowID(processID: source.processID)", "capture.selectedID")
app = replace(app, "source.application?.isTerminated == false",
              "source.processID == ProcessInfo.processInfo.processIdentifier")
app = body(app, "private func ensureCaptureAccess()", "return true")
app = body(app, "private func showReader()", "return")

capture = replace(source("Capture"), "final class ReaderCapture {",
                  "final class ReaderCapture {\n    var fixture: FixturePage?\n    var fixtureTitle: String?\n    var fixtureInBackground = false")
capture = body(capture, "static func isForeground(windowID:",
               "return windowID == 701 && processID == ProcessInfo.processInfo.processIdentifier")
capture = body(capture, "func capture(maxDimension:", """
        guard isReading, let fixture, let selectedID else { throw CancellationError() }
        let target = retainedWindow ?? expectedWindow ?? selectedID
        guard target == selectedID, readingScope?.accepts(windowID: target, documentURL: nil) != false
        else { throw ReadingScopeError.changed }
        if readingScope == nil { readingScope = ReadingScope(windowID: target, documentURL: nil) }
        if let fixtureTitle {
            windowTitle = fixtureTitle
            contextKey = (source?.identity ?? "") + "|" + windowTitle
        }
        return maxDimension == 640 ? fixture.probe : fixture.full""")

ocr = body(source("OCR"), "func recognizeBubble(page:", """
        try runner.checkCancellation()
        return try String(contentsOf: root.appendingPathComponent("bubble.txt"), encoding: .utf8)""")
ocr = body(ocr, "private func start(preparing:",
           'throw AppError.message("Missing fixture. The offline controller must not start a live OCR worker.")')

overlay = body(source("Overlay"), "private func updatePosition()", "return")
overlay = body(overlay, "func present(near bubble:", "return")
test = '#sourceLocation(file: "Tests/ControllerRegression.swift", line: 1)\n' + Path("Tests/ControllerRegression.swift").read_text()
Path(sys.argv[1]).write_text("\n".join([app, capture, ocr, overlay, test]))
PY
sources=(Sources/*.swift)
sources=(${sources:#Sources/(App|Capture|OCR|Overlay|VisionHelperMain|main).swift})
xcrun swiftc -swift-version 5 -Onone -whole-module-optimization -parse-as-library \
    -target arm64-apple-macosx14.0 -framework AppKit -framework ScreenCaptureKit \
    -framework CryptoKit -framework Carbon "$sources[@]" "$temp/Fixture.swift" -o "$temp/controller"
cd "$temp"
./controller "$temp/profile"
