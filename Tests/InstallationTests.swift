import AppKit

@main
struct InstallationTests {
    @MainActor static func main() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        func check(_ condition: @autoclosure () -> Bool, _ name: String) throws {
            guard condition() else { throw AppError.message("FAIL: " + name) }
            print("PASS: " + name)
        }
        let chooser = NSPopUpButton()
        let books = (1...5).map { WorkProfile(id: "work:\($0)", title: "漫画") }
            + [WorkProfile(id: "work:new", title: "新建作品…")]
        for book in books {
            WorkSettingsPanel.populate(chooser, profiles: books, selectedID: book.id)
            try check(chooser.selectedItem?.representedObject as? String == book.id &&
                      chooser.numberOfItems == books.count + 3, "select by ID " + book.id)
        }
        let titles = chooser.itemTitles
        try check(Set(titles).count == titles.count, "distinguishable duplicate titles and commands")
        WorkSettingsPanel.populate(chooser, profiles: books.reversed(), selectedID: books[0].id)
        try check(chooser.titleOfSelectedItem == "漫画（1）", "stable numbering across profile reloads")
        try check(chooser.lastItem?.representedObject as? String == "rename", "rename action preserved")
        let numbered = books + [
            WorkProfile(id: "work:numbered", title: "漫画（1）"),
            WorkProfile(id: "work:numbered2", title: "漫画（2）"),
            WorkProfile(id: "work:command1", title: "新建作品…（1）"),
            WorkProfile(id: "work:command2", title: "重命名…"),
            WorkProfile(id: "work:command3", title: "重命名…（1）")
        ]
        WorkSettingsPanel.populate(chooser, profiles: numbered, selectedID: books[0].id)
        let numberedTitles = chooser.itemTitles
        try check(Set(numberedTitles).count == numbered.count + 3 && chooser.titleOfSelectedItem == "漫画（3）",
                  "generated suffixes avoid literal work and command titles")
        WorkSettingsPanel.populate(chooser, profiles: numbered.reversed(), selectedID: "work:numbered")
        try check(chooser.itemTitles == numberedTitles && chooser.titleOfSelectedItem == "漫画（1）",
                  "literal numbered titles keep their original names")

        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("shiori-install-" + UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let id = UUID().uuidString
        let folder = root.appendingPathComponent("Updates").appendingPathComponent(id)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let receipt = folder.appendingPathComponent("launch.pid")
        let base = URL(string: "https://github.com/pujx233/Shiori/releases/download/v2.0.0/")!
        func release(_ names: [String]) -> AppRelease {
            AppRelease(tag_name: "v2.0.0", draft: false, prerelease: false, html_url: base,
                       assets: names.map { AppRelease.Asset(name: $0, browser_download_url: base.appendingPathComponent($0)) })
        }
        let legacy = "Shiori-2.0.0-macOS-arm64.zip", verified = "Shiori-2.0.0-macOS-arm64-v2.zip"
        try check(release([legacy]).archive == nil && release([legacy, verified]).archive?.name == verified,
                  "the updater only accepts the receipt-aware archive")

        // An unsupported update must fail before asking the current app to exit.
        let sample = root.appendingPathComponent("Sample.app")
        let info = sample.appendingPathComponent("Contents/Info.plist")
        try files.createDirectory(at: info.deletingLastPathComponent(), withIntermediateDirectories: true)
        let metadata = ["CFBundleIdentifier": "local.sai.Shiori", "CFBundleExecutable": "Shiori",
                        "CFBundleShortVersionString": "2.0.0", "LSMinimumSystemVersion": "15.2.1"]
        try PropertyListEncoder().encode(metadata).write(to: info)
        for (patch, reason) in [(0, "macOS 15.2.1"), (1, "MacOS/Shiori")] {
            do {
                try AppUpdater.validatePackage(sample, version: "2.0.0", currentApp: sample, runner: CommandRunner(),
                                               system: OperatingSystemVersion(majorVersion: 15, minorVersion: 2, patchVersion: patch))
                throw AppError.message("FAIL: invalid update accepted")
            } catch {
                try check(error.localizedDescription.contains(reason), "update preflight rejected " + reason)
            }
        }
        if let path = ProcessInfo.processInfo.environment["SHIORI_TEST_APP"] {
            let source = URL(fileURLWithPath: path)
            let staged = root.appendingPathComponent("Shiori.app")
            try files.copyItem(at: source, to: staged)
            let version = Bundle(url: staged)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
            try AppUpdater.validatePackage(staged, version: version, currentApp: source, runner: CommandRunner())
            print("PASS: signed bundle copy and helpers accepted without launching the app")
            let reader = staged.appendingPathComponent("Contents/Helpers/ShioriReader")
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: reader.path)
            do {
                try AppUpdater.validatePackage(staged, version: version, currentApp: source, runner: CommandRunner())
                throw AppError.message("FAIL: unusable update accepted")
            } catch {
                try check(error.localizedDescription.contains("Helpers/ShioriReader"), "non-executable OCR helper blocks update")
            }
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: reader.path)
            try Data([0]).write(to: staged.appendingPathComponent("Contents/Resources/ocr_worker.py"), options: .atomic)
            do {
                try AppUpdater.validatePackage(staged, version: version, currentApp: source, runner: CommandRunner())
                throw AppError.message("FAIL: damaged update accepted")
            } catch {
                try check(error.localizedDescription.contains("签名校验失败"), "a damaged signed resource blocks update")
            }
        }
        for arguments in [["app"], ["app", "--shiori-update"], ["app", "--shiori-update", "../" + id]] {
            AppUpdater.confirmLaunch(arguments: arguments, support: root)
        }
        try check(!files.fileExists(atPath: receipt.path), "ordinary launches cannot acknowledge an update")
        AppUpdater.confirmLaunch(arguments: ["app", "--shiori-update", id], support: root)
        let pid = try String(contentsOf: receipt, encoding: .utf8)
        try check(pid == String(ProcessInfo.processInfo.processIdentifier), "receipt identifies the launched process")

        func stage(_ helper: Process?) throws -> URL {
            let download = try AppUpdater.Download(support: root)
            try Data().write(to: download.folder.appendingPathComponent("update.zip"))
            if let helper { try download.handOff(to: helper) }
            return download.folder
        }
        let abandoned = try stage(nil)
        try check(!files.fileExists(atPath: abandoned.path), "discarded update cleans its own download")
        let missing = Process()
        missing.executableURL = root.appendingPathComponent("missing-helper")
        var failed = false
        do { _ = try stage(missing) } catch { failed = true }
        let remaining = try files.contentsOfDirectory(atPath: folder.deletingLastPathComponent().path)
        try check(failed && remaining == [id] && files.fileExists(atPath: receipt.path),
                  "failed helper launch cleans only this transaction")
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        let handedOff = try stage(helper)
        helper.waitUntilExit()
        try check(files.fileExists(atPath: handedOff.appendingPathComponent("update.zip").path),
                  "confirmed helper launch transfers download ownership")

        for relative in LocalOCR.componentPaths + ["venv/bin/python"] {
            let file = root.appendingPathComponent(relative)
            try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: file)
            if relative == "venv/bin/python" {
                try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
            }
        }
        try check(OCRInstallation.isReady(at: root), "existing installation stays available")
        let marker = root.appendingPathComponent(".reader-verification-failed")
        try Data().write(to: marker)
        try check(!OCRInstallation.isReady(at: root), "an incomplete inference check needs repair")
        let ocr = try LocalOCR(support: root, resources: root, engineRoot: root)
        do {
            try ocr.prepare(prepareVision: false)
            throw AppError.message("FAIL: worker used an unverified installation")
        } catch let error as AppError {
            try check(error.needsUserAction && error.localizedDescription.contains("修复"), "worker also rejects an interrupted install")
        }
        try files.removeItem(at: marker)
        try check(OCRInstallation.isReady(at: root), "successful repair enables OCR")
        let weight = root.appendingPathComponent("models/big-lama.pt")
        try Data().write(to: weight)
        try check(!OCRInstallation.isReady(at: root), "an empty model cannot be ready")
        try files.removeItem(at: weight)
        try files.createDirectory(at: weight, withIntermediateDirectories: false)
        try check(!OCRInstallation.isReady(at: root), "a model directory is not a model file")
    }
}
