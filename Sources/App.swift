import AppKit
import CoreGraphics

// A burst of deltas can finish before AppKit draws even one frame. Keep
// the latest complete snapshot per job, with at most one pending UI update.
final class PendingPagePreview: @unchecked Sendable {
    typealias Snapshot = (PageTranslation, PageTimings, OCRReview)
    private let lock = NSLock()
    private var latest: Snapshot?
    func offer(_ value: Snapshot) -> Bool {
        lock.withLock {
            let enqueue = latest == nil
            latest = value
            return enqueue
        }
    }
    func take() -> Snapshot? {
        lock.withLock {
            defer { latest = nil }
            return latest
        }
    }
}

enum PageAction {
    case read, retryMissing, retranslate, rerecognize

    static func manual(for entry: PageResult?) -> Self {
        guard let entry else { return .retranslate }
        if entry.review == .unavailable { return .rerecognize }
        if entry.translation.untranslatedCount > 0 { return .retryMissing }
        return (entry.translation.ocrSkippedCount ?? 0) > 0 ? .rerecognize : .retranslate
    }

    var forceTranslation: Bool { self == .retranslate || self == .rerecognize }

    // A retry belongs to the revision the reader sees, even if an older
    // complete translation of the same pixels is still in the two-page cache.
    func resolve(for key: PageKey, shown: PageResult?, previous: PageResult?) -> (cached: PageResult?, confirmed: PageResult?) {
        let partial = shown.flatMap { entry in
            entry.pageDigest == key.digest && entry.options.readingScope == key.options.readingScope
                && entry.state == .interrupted && entry.recognition != nil ? entry : nil
        }
        switch self {
        case .read: return partial.map { (nil, $0) } ?? (previous, previous)
        case .retryMissing: return (nil, partial)
        case .retranslate, .rerecognize: return (nil, partial ?? previous)
        }
    }
}

@MainActor
final class AppController: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate, NSMenuItemValidation {
    private var window: NSWindow!
    private let popover = NSPopover()
    private var applications: [CaptureSource] = []
    private var sourceActions: NSMenu!
    private var modelBox: NSPopUpButton!
    private var effortBox: NSPopUpButton!
    private var sourceBox: NSPopUpButton!
    private var providerBox: NSPopUpButton!
    private var modelRow: NSView!
    private var effortRow: NSView!
    private var readingEnabled = false {
        didSet { if readingEnabled != oldValue, timer != nil { scheduleCapturePolling() } }
    }
    private var modelDisclosureButton: NSButton!
    private var modelOptionsExpanded = false
    private var workProfiles: WorkProfileStore?
    private var activeWorkID = ""
    private var activeDocument: String?
    private var activeGuidance = ""
    private var activeTerms: [WorkTerm] = []
    private var workPanel: WorkSettingsPanel?
    private var servicePanel: ServicesPanel?
    private var hotkeys: ReaderHotkeys?
    private var correctionHistory = CorrectionHistory()
    private var lastReaderProbe: CapturedPage?
    private var overlayButton: NSButton!
    private var translateButton: NSButton!
    private var statusLabel: NSTextField!
    private var detailLabel: NSTextField!
    private var spinner: NSProgressIndicator!
    private var statusDot: NSImageView!
    private var statusItem: NSStatusItem!
    private var client: CodexClient?
    private var google: GoogleTranslationClient?
    private var recentPages = RecentPages<PageKey, PageResult>()
    private var corrections: CorrectionStore?
    private var ocr: LocalOCR?
    private var requestDigest: String?
    private var pageFailure: (digest: String, message: String)?
    private let translationGroup = DispatchGroup()
    private let capture = ReaderCapture()
    private let overlay = MangaOverlay()
    private var models: [ModelInfo] = []
    private var trackingSelectionMenus = Set<ObjectIdentifier>()
    private var pendingModelCatalog: [ModelInfo]?
    private var pendingApplicationRefresh = false
    private var timer: Timer?
    private var modelTimer: Timer?
    private var timerStatus: Timer?
    private var tracker = PageTracker()
    private var probeTracker = PageTracker()
    private var lastProbeDigest: String?
    private var lastPoll = 0.0
    private var lastPageChange = 0.0
    private var lastBackgroundCheck = 0.0
    private var awaitingActivationUntil = 0.0
    private var changeBegan: Date?
    private var settlingProbe: Task<Void, Never>?
    private var confirmationAttempts = 0
    private var probeCaptures = 0
    private var fullCaptures = 0
    private var latestPage: CapturedPage?
    private var shownEntry: PageResult?
    private var runner: CommandRunner?
    private var nextPage: (runner: CommandRunner, release: () -> Void)?
    private var requestID: UUID?
    private var requestConfirmed: PageResult?
    // A shortcut can arrive during the periodic screenshot. Remember only
    // this exact revision and discard the intent if the page has turned.
    private var pendingEdit: (epoch: Int, entry: String)?
    private var captureBusy = false {
        didSet {
            guard !captureBusy, let intent = pendingEdit else { return }
            pendingEdit = nil
            guard intent.epoch == operationEpoch, shownEntry?.id == intent.entry,
                  !probeTracker.isSettling, !tracker.isSettling else { return }
            editBubble()
        }
    }
    private var startTime: Date?
    private var refreshingModels = false
    private var modelError: String?
    private var statusText = "选择软件"
    private var statusIsError = false
    private var operationEpoch = 0
    private var isCorrectingBubble = false
    private var correctionRunner: CommandRunner?
    private var correctionID: UUID?
    private var correctionCandidates: (digest: String, dialogues: [Dialogue])?
    private let defaults = UserDefaults.standard

    private func migratePreviousSettings() {
        guard Bundle.main.bundleIdentifier == "local.sai.Shiori" else { return }
        if !defaults.bool(forKey: "didMigrateSettings") {
            let previous = defaults.persistentDomain(forName: "local.sai.KedaTranslate") ?? [:]
            let current = defaults.persistentDomain(forName: "local.sai.Shiori") ?? [:]
            defaults.setPersistentDomain(previous.merging(current) { _, currentValue in currentValue }, forName: "local.sai.Shiori")
            defaults.set(true, forKey: "didMigrateSettings")
        }
        if let previous = defaults.persistentDomain(forName: "local.sai.KedaTranslate"), !previous.isEmpty {
            defaults.removePersistentDomain(forName: "local.sai.KedaTranslate")
        }
        CodexSpeed.migrate(defaults)
        defaults.removeObject(forKey: "didMigrateKedaSettings")
        defaults.removeObject(forKey: "NSWindow Frame KedaTranslateMain")
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        migratePreviousSettings()
        buildMenu(); buildWindow(); buildStatusMenu()
        overlay.onBubbleAction = { [weak self] id, action in self?.correctBubble(id: id, action: action) }
        overlay.onEditingChanged = { [weak self] editing in
            guard let self else { return }
            self.isCorrectingBubble = editing
            if editing {
                self.settlingProbe?.cancel(); self.settlingProbe = nil
                self.setStatus("点选气泡或拖框翻译 · Esc 退出")
            } else {
                self.correctionRunner?.cancel(); self.correctionRunner = nil; self.correctionID = nil
                self.resetProbeTracking()
                // Revalidate the underlying reader before showing any edited
                // snapshot: the user may have scrolled while the editor was open.
                self.overlay.hide()
                if self.shownEntry != nil {
                    self.setStatus("正在检查新页面…")
                    if NSApp.isActive { self.showReader() }
                }
            }
        }
        do {
            let support = try AppStorage.directory()
            workProfiles = try WorkProfileStore(directory: support)
            corrections = try CorrectionStore(root: support)
            google = GoogleTranslationClient()
            ocr = try LocalOCR(support: support, resources: Bundle.main.resourceURL!)
            if let ocr {
                DispatchQueue.global(qos: .utility).async { try? ocr.prepare() }
            }
            do {
                let workspace = support.appendingPathComponent("Jobs")
                let resources = Bundle.main.resourceURL!
                client = try CodexClient(resources: resources, workspace: workspace)
            } catch { modelError = error.localizedDescription }
            if let data = defaults.data(forKey: "modelCatalog"),
               let saved = try? JSONDecoder().decode([ModelInfo].self, from: data), !saved.isEmpty {
                applyModels(saved)
            }
            if models.isEmpty, options.provider == .codex { refreshModels() }
            let refresh = Timer(fire: Date(timeIntervalSinceNow: models.isEmpty ? 24 * 60 * 60 : 5),
                                interval: 24 * 60 * 60, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.options.provider == .codex else { return }
                    // Listing models shares the translation connection. Keep
                    // a scheduled refresh off the first page's critical path.
                    if !self.models.isEmpty && (self.readingEnabled || self.runner != nil) {
                        self.modelTimer?.fireDate = Date(timeIntervalSinceNow: 60)
                    } else { self.refreshModels() }
                }
            }
            modelTimer = refresh; RunLoop.main.add(refresh, forMode: .common)
        } catch { setStatus(error.localizedDescription, error: true) }
        scheduleCapturePolling()
        hotkeys = ReaderHotkeys()
        hotkeys?.onAction = { [weak self] action in
            switch action {
            case .edit: self?.editBubble()
            case .undo: self?.undoCorrection()
            case .redo: self?.redoCorrection()
            }
        }
        updateProviderUI(); showSettings(); refreshSources()
        if !OCRInstallation.isReady { setStatus("先安装本地识字组件"); showServices() }
        if workProfiles != nil, corrections != nil, ocr != nil { AppUpdater.confirmLaunch() }
    }

    func renderPanel(to destination: URL, dark: Bool = false, provider: TranslationProvider? = nil) throws {
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
        NSApplication.shared.appearance = appearance
        migratePreviousSettings()
        buildWindow(); refreshApplications()
        if let provider { providerBox.selectItem(at: provider == .google ? 0 : 1) }
        if let data = defaults.data(forKey: "modelCatalog"),
           let saved = try? JSONDecoder().decode([ModelInfo].self, from: data), !saved.isEmpty { applyModels(saved) }
        updateProviderUI(); setStatus("就绪")
        let view = popover.contentViewController!.view
        view.appearance = appearance
        view.setFrameSize(popover.contentSize); view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw AppError.message("Cannot render panel") }
        appearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: bitmap) }
        try bitmap.representation(using: .png, properties: [:])!.write(to: destination)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationWillTerminate(_ notification: Notification) {
        stopWork(); timer?.invalidate(); modelTimer?.invalidate(); overlay.stop(); hotkeys = nil
        servicePanel?.cancelServices()
        _ = translationGroup.wait(timeout: .now() + 4)
        client?.shutdown()
        google?.shutdown()
        ocr?.shutdown()
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings(); return true
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool { sender.orderOut(nil); return false }

    private func buildMenu() {
        let menu = NSMenu()
        let appItem = NSMenuItem(); menu.addItem(appItem)
        let appMenu = NSMenu(); appItem.submenu = appMenu
        appMenu.addItem(withTitle: "阅读面板", action: #selector(showSettings), keyEquivalent: "").target = self
        appMenu.addItem(withTitle: "退出 Shiori", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let editItem = NSMenuItem(); editItem.title = "编辑"; menu.addItem(editItem)
        let edit = NSMenu(title: "编辑"); editItem.submenu = edit
        edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(.separator())
        let undoBubble = edit.addItem(withTitle: "撤销修正", action: #selector(undoCorrection), keyEquivalent: "z")
        undoBubble.target = self; undoBubble.keyEquivalentModifierMask = [.control, .option]
        let redoBubble = edit.addItem(withTitle: "重做修正", action: #selector(redoCorrection), keyEquivalent: "z")
        redoBubble.target = self; redoBubble.keyEquivalentModifierMask = [.control, .option, .shift]
        let readingItem = NSMenuItem(); readingItem.title = "阅读"; menu.addItem(readingItem)
        let reading = NSMenu(title: "阅读"); readingItem.submenu = reading
        reading.addItem(withTitle: "重新翻译", action: #selector(retranslate), keyEquivalent: "").target = self
        reading.addItem(withTitle: "重新识字", action: #selector(rerecognize), keyEquivalent: "").target = self
        let correct = reading.addItem(withTitle: "编辑气泡或框选翻译…", action: #selector(editBubble), keyEquivalent: "e")
        correct.target = self; correct.keyEquivalentModifierMask = [.control, .option]
        reading.addItem(.separator())
        reading.addItem(withTitle: "复制译文", action: #selector(copyTranslation), keyEquivalent: "").target = self
        reading.addItem(withTitle: "返回阅读", action: #selector(showReader), keyEquivalent: "").target = self
        NSApp.mainMenu = menu
    }

    private func buildStatusMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = ""
        statusItem.button?.toolTip = "Shiori"
        statusItem.button?.image = ShioriIcon.menuImage()
        statusItem.button?.setAccessibilityLabel("Shiori")
        statusItem.button?.imagePosition = .imageLeading
        statusItem.button?.target = self; statusItem.button?.action = #selector(statusItemClicked)
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        sourceActions = NSMenu(); sourceActions.delegate = self
        rebuildSourceActions(sourceActions)
        (sourceBox as? PanelPopUpButton)?.contextActions = sourceActions
    }
    private func rebuildSourceActions(_ menu: NSMenu) {
        menu.removeAllItems()
        switch PageAction.manual(for: shownEntry) {
        case .retryMissing:
            menu.addItem(withTitle: "补译本页", action: #selector(translateCurrent), keyEquivalent: "").target = self
        case .rerecognize:
            menu.addItem(withTitle: "重新识字", action: #selector(rerecognize), keyEquivalent: "").target = self
        default:
            menu.addItem(withTitle: "重新翻译", action: #selector(retranslate), keyEquivalent: "").target = self
        }
        menu.addItem(withTitle: "编辑气泡或框选翻译…", action: #selector(editBubble), keyEquivalent: "").target = self
        menu.addItem(withTitle: "复制本页译文", action: #selector(copyTranslation), keyEquivalent: "").target = self
        menu.addItem(withTitle: "作品设置…", action: #selector(showWorkSettings), keyEquivalent: "").target = self
        if options.provider == .codex {
            menu.addItem(.separator())
            let fast = menu.addItem(withTitle: "快速模式（Fast）", action: #selector(toggleFast), keyEquivalent: "")
            fast.target = self
            fast.state = options.fast ? .on : .off
            let early = menu.addItem(withTitle: "分批翻译", action: #selector(toggleEarlyTranslation), keyEquivalent: "")
            early.target = self
            early.state = earlyTranslation ? .on : .off
            early.toolTip = "密集页先翻译开头的气泡，通常会多用一次请求。"
            let reveal = menu.addItem(withTitle: "逐个显示气泡", action: #selector(toggleBubbleReveal), keyEquivalent: "")
            reveal.target = self
            reveal.state = revealBubbles ? .on : .off
            reveal.toolTip = "同时收到多句译文时，按阅读顺序快速显示，不增加请求次数。"
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "设置…", action: #selector(showServices), keyEquivalent: "").target = self
        menu.addItem(withTitle: "退出 Shiori", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
    }

    private func label(_ text: String, color: NSColor = .secondaryLabelColor) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = .systemFont(ofSize: 12); field.textColor = color
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }
    private func row(_ views: [NSView]) -> NSStackView {
        let stack = NSStackView(views: views); stack.orientation = .horizontal
        stack.alignment = .centerY; stack.spacing = 8
        return stack
    }

    private func buildWindow() {
        let controller = NSViewController()
        let panelSize = NSSize(width: 260, height: 202)
        let background = PanelCanvas(frame: NSRect(origin: .zero, size: panelSize))
        controller.view = background
        let root = NSStackView(); root.orientation = .vertical; root.alignment = .leading; root.spacing = 8
        root.translatesAutoresizingMaskIntoConstraints = false; background.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 12),
            root.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -12),
            root.topAnchor.constraint(equalTo: background.topAnchor, constant: 12),
            root.bottomAnchor.constraint(equalTo: background.bottomAnchor, constant: -12)
        ])
        func add(_ view: NSView) {
            root.addArrangedSubview(view); view.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        }
        sourceBox = PanelPopUpButton(showsIcon: true); sourceBox.addItem(withTitle: "选择软件")
        sourceBox.target = self; sourceBox.action = #selector(sourceChanged); sourceBox.menu?.delegate = self
        sourceBox.setAccessibilityLabel("软件")
        providerBox = PanelPopUpButton(); providerBox.addItems(withTitles: ["Google", "Codex"])
        providerBox.item(at: 0)?.representedObject = "google"
        providerBox.item(at: 1)?.representedObject = "codex"
        providerBox.selectItem(at: defaults.string(forKey: "translationProvider") == "google" ? 0 : 1)
        providerBox.target = self; providerBox.action = #selector(providerChanged); providerBox.menu?.delegate = self
        providerBox.setAccessibilityLabel("翻译服务")
        modelBox = PanelPopUpButton()
        modelBox.addItem(withTitle: defaults.string(forKey: "selectedModel") ?? "gpt-6.1-sol")
        modelBox.target = self; modelBox.action = #selector(optionsChanged); modelBox.isEnabled = false
        modelBox.menu?.delegate = self; modelBox.setAccessibilityLabel("翻译模型")
        effortBox = PanelPopUpButton(); effortBox.addItems(withTitles: ["low", "medium", "high", "xhigh", "max"])
        effortBox.selectItem(withTitle: defaults.string(forKey: "effort") ?? "low")
        effortBox.target = self; effortBox.action = #selector(optionsChanged); effortBox.setAccessibilityLabel("推理")
        effortBox.menu?.delegate = self
        let fields = NSStackView()
        fields.orientation = .vertical; fields.alignment = .leading; fields.spacing = 0
        fields.detachesHiddenViews = true
        for (caption, control) in [("软件", sourceBox!), ("翻译", providerBox!), ("模型", modelBox!), ("推理", effortBox!)] {
            let name = label(caption); name.font = .systemFont(ofSize: 11)
            name.widthAnchor.constraint(equalToConstant: 24).isActive = true
            let field = row([name, control]); field.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 0)
            fields.addArrangedSubview(field)
            control.heightAnchor.constraint(equalToConstant: 28).isActive = true
            control.widthAnchor.constraint(equalTo: field.widthAnchor, constant: -42).isActive = true
            field.heightAnchor.constraint(equalToConstant: 34).isActive = true
            field.widthAnchor.constraint(equalTo: fields.widthAnchor).isActive = true
            if control === modelBox { modelRow = field }
            if control === effortBox { effortRow = field }
        }
        let fieldGroup = PanelGroup(rows: fields)
        fieldGroup.addSubview(fields); fields.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            fields.leadingAnchor.constraint(equalTo: fieldGroup.leadingAnchor),
            fields.trailingAnchor.constraint(equalTo: fieldGroup.trailingAnchor, constant: -4),
            fields.topAnchor.constraint(equalTo: fieldGroup.topAnchor, constant: 3),
            fields.bottomAnchor.constraint(equalTo: fieldGroup.bottomAnchor, constant: -3)
        ])
        add(fieldGroup)
        overlayButton = NSButton(checkboxWithTitle: "显示译文", target: self, action: #selector(toggleOverlay))
        overlayButton.toolTip = "按住 ⌥ 查看原图；按住 ⌃⇧ 查看指向处译文；⌃⌥E 编辑气泡或框选翻译，⌃⌥Z 撤销。"
        for toggle in [overlayButton!] {
            toggle.font = .systemFont(ofSize: 11); toggle.controlSize = .small
            toggle.heightAnchor.constraint(equalToConstant: 24).isActive = true
        }
        overlayButton.state = defaults.object(forKey: "showOverlay") as? Bool == false ? .off : .on
        modelDisclosureButton = NSButton(title: "模型 ▸", target: self, action: #selector(toggleModelOptions))
        modelDisclosureButton.isBordered = false; modelDisclosureButton.font = .systemFont(ofSize: 11)
        modelDisclosureButton.toolTip = "模型与推理"
        modelDisclosureButton.widthAnchor.constraint(equalToConstant: 54).isActive = true
        modelDisclosureButton.heightAnchor.constraint(equalToConstant: 24).isActive = true
        let spacer = NSView(); spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let toggles = row([overlayButton, spacer, modelDisclosureButton]); toggles.spacing = 6
        toggles.heightAnchor.constraint(equalToConstant: 24).isActive = true; add(toggles)
        let action = PanelActionButton(frame: .zero)
        action.title = "开始阅读"; action.target = self; action.action = #selector(startReading)
        action.active = false; translateButton = action
        translateButton.keyEquivalent = "\r"
        translateButton.heightAnchor.constraint(equalToConstant: 34).isActive = true; add(translateButton)
        spinner = NSProgressIndicator(); spinner.style = .spinning; spinner.controlSize = .mini
        spinner.isDisplayedWhenStopped = false; spinner.isHidden = true
        spinner.widthAnchor.constraint(equalToConstant: 10).isActive = true
        statusDot = NSImageView(image: NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)!)
        statusDot.setAccessibilityElement(false)
        statusDot.contentTintColor = PanelPalette.accent; statusDot.widthAnchor.constraint(equalToConstant: 5).isActive = true
        statusDot.heightAnchor.constraint(equalToConstant: 5).isActive = true
        statusLabel = label("选择软件"); statusLabel.maximumNumberOfLines = 1; statusLabel.font = .systemFont(ofSize: 10.5)
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        detailLabel = label(""); detailLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        detailLabel.maximumNumberOfLines = 1
        detailLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        let statusRow = row([statusDot, spinner, statusLabel, detailLabel]); statusRow.spacing = 5
        statusRow.heightAnchor.constraint(equalToConstant: 22).isActive = true; add(statusRow)
        popover.contentViewController = controller; popover.contentSize = panelSize; popover.behavior = .transient
    }
    @objc private func statusItemClicked() {
        if let event = NSApp.currentEvent,
           event.type == .rightMouseUp || event.modifierFlags.contains(.control),
           let button = statusItem.button {
            popover.performClose(nil)
            sourceActions.appearance = NSApp.effectiveAppearance
            statusItem.menu = sourceActions
            button.performClick(nil)
        } else {
            togglePanel()
        }
    }
    @objc private func togglePanel() { if popover.isShown { popover.performClose(nil) } else { showSettings() } }
    @objc private func showSettings() {
        refreshApplications()
        guard let button = statusItem?.button else { return }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        window = popover.contentViewController?.view.window
        NSApp.activate(ignoringOtherApps: true); window?.makeKey()
    }
    @objc private func showReader() {
        guard let reader = capture.source?.application else { return }
        popover.performClose(nil)
        if NSApp.isActive {
            NSApp.yieldActivation(to: reader)
            reader.activate(from: .current, options: [])
        } else {
            reader.activate(options: [])
        }
    }
    @objc private func startReading() {
        if runner != nil || readingEnabled { stopClicked(); return }
        guard capture.source != nil else { setStatus("请先选择软件", error: true); return }
        guard translationAvailable else { setStatus("请先加载可用模型", error: true); return }
        readingEnabled = true; toggleAuto()
    }
    private var options: TranslationOptions {
        let provider = TranslationProvider(rawValue: providerBox?.selectedItem?.representedObject as? String ?? "codex") ?? .codex
        var selected = TranslationOptions(model: provider == .google ? "google-translate" : modelBox.titleOfSelectedItem ?? "",
                                  effort: provider == .google ? "none" : effortBox.titleOfSelectedItem ?? "low",
                                  context: activeWorkID.isEmpty ? capture.contextKey : activeWorkID, provider: provider)
        selected.guidance = activeGuidance; selected.terms = activeTerms
        selected.fast = provider == .codex && defaults.bool(forKey: CodexSpeed.key)
        return selected
    }
    @objc private func toggleFast() {
        guard options.provider == .codex else { return }
        defaults.set(!options.fast, forKey: CodexSpeed.key)
        discardNextPage()
        if readingEnabled { prepareCodex() }
    }
    private var translationAvailable: Bool {
        options.provider == .google ? google != nil : client != nil && models.contains(where: { $0.slug == options.model })
    }
    private func updateProviderUI() {
        let codex = options.provider == .codex
        modelRow.isHidden = !codex || !modelOptionsExpanded; effortRow.isHidden = !codex || !modelOptionsExpanded
        modelDisclosureButton.title = modelOptionsExpanded ? "模型 ▾" : "模型 ▸"
        modelDisclosureButton.isHidden = !codex
        popover.contentSize = NSSize(width: 260, height: codex && modelOptionsExpanded ? 270 : 202)
        popover.contentViewController?.view.layoutSubtreeIfNeeded()
        updateStatus()
    }
    @objc private func toggleModelOptions() { modelOptionsExpanded.toggle(); updateProviderUI() }
    // Reserve one empty, single-use CLI thread while the reader is looking
    // at the current page. No capture, dialogue or model turn is involved.
    private func prepareCodex() {
        guard nextPage == nil, runner == nil, options.provider == .codex,
              translationAvailable, let client else { return }
        let pending = CommandRunner()
        nextPage = (pending, client.preparePage(options: options, runner: pending))
        DispatchQueue.main.asyncAfter(deadline: .now() + 45) { [weak self, weak pending] in
            guard let self, let pending, self.nextPage?.runner === pending else { return }
            self.discardNextPage()
        }
    }

    private func discardNextPage() {
        nextPage?.runner.cancel()
        nextPage?.release()
        nextPage = nil
    }

    @objc private func providerChanged() {
        discardNextPage()
        defaults.set(options.provider.rawValue, forKey: "translationProvider")
        operationEpoch += 1; cancelTranslation(); resetTracking(); shownEntry = nil; overlay.hide()
        detailLabel.stringValue = ""
        updateProviderUI()
        if options.provider == .codex {
            prepareCodex()
            if models.isEmpty { refreshModels() }
        }
        setStatus(readingEnabled ? "等待翻译…" : "就绪")
    }
    private func setStatus(_ text: String, error: Bool = false) {
        statusText = text; statusIsError = error; updateStatus()
    }
    private func updateStatus() {
        var text = statusText, error = statusIsError
        if !error, runner == nil, options.provider == .codex {
            if let modelError { text = modelError; error = true }
            else if refreshingModels, models.isEmpty { text = "正在加载模型…" }
        }
        statusLabel.stringValue = text; statusLabel.textColor = error ? .systemRed : .secondaryLabelColor
        statusDot?.contentTintColor = error ? .systemOrange : runner != nil ? PanelActionButton.accent : .tertiaryLabelColor
        statusDot?.isHidden = runner != nil
        statusLabel.toolTip = text
        let active = runner != nil || readingEnabled
        let title = runner != nil ? "停止翻译" : active ? "暂停翻译" : "开始阅读"
        translateButton.title = title
        (translateButton as? PanelActionButton)?.active = active
        translateButton.setAccessibilityLabel(title)
    }

    @objc private func refreshModels() {
        guard let client, !refreshingModels else { return }
        refreshingModels = true; modelError = nil; updateStatus()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try client.models() }
            DispatchQueue.main.async {
                guard let self else { return }
                self.refreshingModels = false
                switch result {
                case .success(let models):
                    let firstCatalog = self.models.isEmpty
                    self.applyModels(models)
                    if firstCatalog, self.capture.source != nil { self.prepareCodex() }
                    if !models.isEmpty, let data = try? JSONEncoder().encode(models) {
                        self.defaults.set(data, forKey: "modelCatalog")
                    }
                case .failure(let error):
                    // An unavailable catalog refresh must not disable a saved model.
                    self.modelBox.toolTip = error.localizedDescription
                    if self.models.isEmpty || (error as? AppError)?.needsUserAction == true {
                        self.modelError = error.localizedDescription
                    }
                }
                self.updateStatus()
            }
        }
    }
    private func applyModels(_ catalog: [ModelInfo]) {
        guard trackingSelectionMenus.isEmpty else { pendingModelCatalog = catalog; return }
        let old = options
        models = catalog
        let previousModel = modelBox.titleOfSelectedItem ?? defaults.string(forKey: "selectedModel") ?? ""
        modelBox.removeAllItems(); modelBox.addItems(withTitles: catalog.map(\.slug))
        modelBox.selectItem(withTitle: previousModel)
        if modelBox.indexOfSelectedItem < 0, !catalog.isEmpty { modelBox.selectItem(at: 0) }
        modelBox.isEnabled = !catalog.isEmpty; modelBox.toolTip = nil
        modelError = catalog.isEmpty ? "账号没有可用模型" : nil
        updateEfforts()
        if old != options { optionsChanged() }
    }
    private func updateEfforts() {
        let selected = effortBox.titleOfSelectedItem ?? "low"
        let supported = models.first(where: { $0.slug == modelBox.titleOfSelectedItem })?.supported_reasoning_levels?.map(\.effort)
             ?? ["low", "medium", "high"]
        let levels = supported.isEmpty ? ["low"] : supported
        guard effortBox.itemTitles != levels else { return }
        effortBox.removeAllItems(); effortBox.addItems(withTitles: levels)
        effortBox.selectItem(withTitle: selected)
        if effortBox.indexOfSelectedItem < 0 { effortBox.selectItem(at: 0) }
    }
    @objc private func optionsChanged() {
        discardNextPage()
        operationEpoch += 1; updateEfforts()
        defaults.set(modelBox.titleOfSelectedItem, forKey: "selectedModel"); defaults.set(effortBox.titleOfSelectedItem, forKey: "effort")
        cancelTranslation(); resetTracking(); overlay.hide()
        detailLabel.stringValue = ""
        shownEntry = nil
        setStatus(readingEnabled ? "等待翻译…" : "就绪")
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(undoCorrection) { return capture.isReading && runner == nil && correctionRunner == nil && correctionHistory.canUndo && correctionHistory.page == latestPage?.digest }
        if item.action == #selector(redoCorrection) { return capture.isReading && runner == nil && correctionRunner == nil && correctionHistory.canRedo && correctionHistory.page == latestPage?.digest }
        if item.action == #selector(showWorkSettings) { return workProfiles?.profiles.isEmpty == false }
        if item.action == #selector(editBubble) {
            return capture.isReading && runner == nil && correctionRunner == nil && shownEntry != nil && latestPage != nil
        }
        if item.action == #selector(translateCurrent) || item.action == #selector(retranslate) || item.action == #selector(rerecognize) {
            return runner == nil && !captureBusy && !isCorrectingBubble && capture.source != nil && translationAvailable
        }
        if item.action == #selector(stopClicked) { return runner != nil || readingEnabled }
        if item.action == #selector(copyTranslation) { return shownEntry?.translation.dialogues.contains(where: \.hasTranslationText) == true }
        if item.action == #selector(showReader) { return capture.source != nil }
        return true
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === sourceActions {
            menu.appearance = NSApp.effectiveAppearance
            rebuildSourceActions(menu)
        } else if menu === sourceBox.menu {
            // Update before AppKit computes menu geometry or starts tracking.
            refreshApplications()
        }
    }
    func menuWillOpen(_ menu: NSMenu) {
        if [sourceBox, providerBox, modelBox, effortBox].compactMap({ $0 }).contains(where: { $0.menu === menu }) {
            trackingSelectionMenus.insert(ObjectIdentifier(menu))
        }
    }
    func menuDidClose(_ menu: NSMenu) {
        if menu === sourceActions {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.statusItem.menu === menu else { return }
                self.statusItem.menu = nil
            }
            return
        }
        guard trackingSelectionMenus.remove(ObjectIdentifier(menu)) != nil else { return }
        // Menu tracking and the selected item's action must both finish before
        // an asynchronous catalog or application refresh can replace items.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.trackingSelectionMenus.isEmpty else { return }
            if let catalog = self.pendingModelCatalog {
                self.pendingModelCatalog = nil
                self.applyModels(catalog)
            }
            if self.pendingApplicationRefresh {
                self.pendingApplicationRefresh = false
                self.refreshApplications()
            }
        }
    }
    private func refreshApplications() {
        guard trackingSelectionMenus.isEmpty else { pendingApplicationRefresh = true; return }
        let running = CaptureSource.running()
        let legacy = defaults.string(forKey: "captureSource") == "chrome" ? "com.google.Chrome" : "com.xiaogd.kedamanga"
        let preferred = defaults.string(forKey: "captureApplication") ?? legacy
        let selected = running.first { $0.processID == capture.source?.processID } ?? running.first { $0.identity == preferred }
        let items = sourceBox.itemArray.dropFirst()
        let unchanged = items.count == running.count && zip(items, running).allSatisfy { item, app in
            item.representedObject as? pid_t == app.processID && item.title == app.title
        }
        applications = running
        if selected?.processID != capture.source?.processID {
            stopWork(); capture.source = selected; latestPage = nil; shownEntry = nil; overlay.hide()
        }
        if !unchanged {
            sourceBox.removeAllItems(); sourceBox.addItem(withTitle: "选择软件"); sourceBox.item(at: 0)?.isEnabled = false
            for app in applications {
                // Distinct processes can have the same display name. Adding the
                // menu item directly preserves each process and its stable ID.
                let item = NSMenuItem(title: app.title, action: nil, keyEquivalent: "")
                item.representedObject = app.processID
                if let icon = app.application?.icon?.copy() as? NSImage { icon.size = NSSize(width: 16, height: 16); item.image = icon }
                sourceBox.menu?.addItem(item)
            }
        }
        let index = selected.flatMap { source in sourceBox.itemArray.firstIndex { $0.representedObject as? pid_t == source.processID } } ?? 0
        if sourceBox.indexOfSelectedItem != index { sourceBox.selectItem(at: index) }
    }
    @objc private func refreshSources() { refreshApplications(); connectReader() }
    @objc private func connectReader() {
        stopWork(); let epoch = operationEpoch
        guard capture.source != nil else { setStatus("选择软件"); return }
        // Source selection invalidates pending work. Reserve the first page
        // only after that reset, in parallel with discovering the window.
        prepareCodex()
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.capture.refresh()
                guard self.operationEpoch == epoch else { return }
                self.setStatus("就绪")
            } catch { if self.operationEpoch == epoch { self.setStatus(error.localizedDescription, error: true) } }
        }
    }
    @objc private func sourceChanged() {
        guard let pid = sourceBox.selectedItem?.representedObject as? pid_t,
              let app = applications.first(where: { $0.processID == pid }) else { return }
        stopWork(); overlay.hide(); latestPage = nil; shownEntry = nil; capture.source = app
        defaults.set(app.identity, forKey: "captureApplication")
        connectReader()
    }
    private var revealBubbles: Bool { defaults.object(forKey: "progressiveBubbles") as? Bool ?? true }
    @objc private func toggleBubbleReveal() {
        defaults.set(!revealBubbles, forKey: "progressiveBubbles")
        if !revealBubbles { overlay.finishReveal() }
    }

    private var earlyTranslation: Bool { defaults.bool(forKey: "earlyTranslation") }
    @objc private func toggleEarlyTranslation() { defaults.set(!earlyTranslation, forKey: "earlyTranslation") }
    @objc private func translateCurrent() { captureAndTranslate(.retryMissing) }
    @objc private func retranslate() { captureAndTranslate(.retranslate) }
    @objc private func rerecognize() { captureAndTranslate(.rerecognize) }
    private func captureAndTranslate(_ action: PageAction) {
        guard !captureBusy, runner == nil, ensureCaptureAccess() else { return }
        window?.makeFirstResponder(nil)
        if action != .retryMissing || !capture.isReading { capture.beginReading() }
        captureBusy = true
        let epoch = operationEpoch, began = Date(); setStatus("正在读取页面…")
        Task { [weak self] in
            guard let self else { return }
            defer { self.captureBusy = false }
            do {
                let captured = try await self.capture.capture()
                guard self.operationEpoch == epoch else { return }
                self.resetProbeTracking()
                self.fullCaptures += 1
                let page = self.tracker.matchingCapture(captured)
                if self.latestPage?.digest != page.digest { self.overlay.hide() }
                if action == .retryMissing, self.shownEntry?.pageDigest != page.digest {
                    throw AppError.message("页面已改变，请回到要补译的那一页。")
                }
                // Manual capture bypasses automatic settling. Pair it with
                // fresh evidence from the same window before reusing it.
                let probe = try await self.capture.capture(maxDimension: 640, expectedWindow: self.capture.selectedID)
                self.probeCaptures += 1
                guard self.operationEpoch == epoch else { return }
                guard captured.matchesProbe(probe) else {
                    self.overlay.hide()
                    throw AppError.message("页面正在变化，请稍后重试。")
                }
                self.prepareWork(for: page, force: action.forceTranslation)
                self.adoptManualPage(page, probe: probe)
                self.updateOverlay()
                self.submit(page, action: action, captureBegan: began); self.showReader()
            } catch {
                guard self.operationEpoch == epoch else { return }
                if !self.readingEnabled { self.capture.endReading(); self.overlay.hide() }
                self.setStatus(error.localizedDescription, error: true)
            }
        }
    }
    private func adoptManualPage(_ page: CapturedPage, probe: CapturedPage) {
        resetProbeTracking()
        if latestPage?.digest != page.digest {
            shownEntry = nil; correctionCandidates = nil; overlay.hide()
        }
        tracker.adoptFullPage(page); latestPage = page
        probeTracker.adopt(probe); lastProbeDigest = probe.digest; lastReaderProbe = probe
    }

    @objc private func toggleAuto() {
        if readingEnabled {
            guard capture.source != nil, translationAvailable else {
                stopWork(); setStatus(capture.source == nil ? "请先选择软件" : "请先加载可用模型", error: true); return
            }
            guard ensureCaptureAccess() else { stopWork(); return }
            window?.makeFirstResponder(nil); capture.beginReading(); resetTracking(); setStatus("自动翻译已开启")
            prepareCodex()
            // Activation is asynchronous. Retry on the next timer tick if
            // the menu bar still has focus when the first poll runs.
            awaitingActivationUntil = ProcessInfo.processInfo.systemUptime + 0.4
            showReader(); Task { await poll() }
        } else { stopWork(); setStatus("已暂停") }
    }
    @objc private func toggleOverlay() {
        defaults.set(overlayButton.state == .on, forKey: "showOverlay")
        if let entry = shownEntry, runner == nil {
            show(entry, cached: true)
            prepareOverlayIfNeeded(entry)
        } else { updateOverlay() }
    }

    private func scheduleCapturePolling() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: readingEnabled ? 0.08 : 0.7, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.capture.isReading, !self.captureBusy, self.settlingProbe == nil else { return }
                if self.readingEnabled {
                    // Only query elapsed time. No event taps, key codes or mouse positions.
                    let now = ProcessInfo.processInfo.systemUptime
                    let elapsed = now - self.lastPoll
                    // Stay responsive during fast reading and scripted page
                    // advances. Back off once the user settles on a page.
                    let cadence = now - self.lastPageChange < 3 ? 0.23 : 0.60
                    if now >= self.awaitingActivationUntil, elapsed < cadence && !([CGEventType.keyDown, .leftMouseUp, .scrollWheel].contains {
                        if $0 == .scrollWheel && elapsed < 0.15 { return false }
                        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) < elapsed
                    }) { return }
                }
                await self.poll()
            }
        }
    }

    private func poll() async {
        guard capture.isReading else { return }
        lastPoll = ProcessInfo.processInfo.systemUptime
        defer {
            if defaults.bool(forKey: "diagnostics") {
                let state: [String: Any] = ["auto": readingEnabled, "busy": captureBusy,
                    "running": runner != nil, "source": capture.source?.identity ?? "", "applications": applications.map(\.title), "status": statusLabel.stringValue, "target": capture.selectedID ?? 0,
                    "foreground": NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "", "overlay": overlay.diagnosticState,
                    "page": latestPage?.digest ?? "", "request": requestDigest ?? "", "settling": tracker.isSettling,
                    "viewport": latestPage.map { NSStringFromRect($0.contentRect) } ?? "",
                    "timings": shownEntry?.diagnosticTimings ?? [:],
                    "ocrReview": shownEntry?.review.rawValue ?? "",
                    "captures": ["probe": probeCaptures, "full": fullCaptures]]
                if let data = try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]) {
                    try? data.write(to: URL(fileURLWithPath: "/private/tmp/Shiori-diagnostics.json"), options: .atomic)
                }
            }
        }
        if isCorrectingBubble { await validateCorrectionPage(); return }
        guard correctionRunner == nil, !captureBusy,
              readingEnabled || runner != nil || shownEntry != nil else { return }
        guard let source = capture.source else { return }
        guard source.application?.isTerminated == false else { stopWork(); overlay.hide(); refreshApplications(); setStatus("阅读软件已关闭"); return }
        let foreground = NSWorkspace.shared.frontmostApplication?.processIdentifier
        guard foreground == source.processID else {
            // Time spent outside the reader is not part of the next capture.
            changeBegan = nil
            // Opening our own panel must not interrupt a translation already
            // requested. Other applications suspend reading without taking screenshots.
            if foreground != ProcessInfo.processInfo.processIdentifier {
                suspendTranslation()
                if readingEnabled { setStatus("保留译文 · 等待继续阅读") }
            }
            await validateRetainedPage()
            return
        }
        awaitingActivationUntil = 0; lastBackgroundCheck = 0
        guard let visibleWindow = ReaderCapture.visibleWindowID(processID: source.processID) else {
            suspendReading("等待阅读窗口…")
            return
        }
        if let scope = capture.readingScope, scope.windowID != visibleWindow {
            changeBegan = nil
            suspendTranslation()
            if readingEnabled { setStatus("保留译文 · 等待继续阅读") }
            await validateRetainedPage(); return
        }
        if visibleWindow != capture.selectedID {
            cancelTranslation(); resetTracking(); latestPage = nil; shownEntry = nil; overlay.hide()
        }
        captureBusy = true; let epoch = operationEpoch
        defer { captureBusy = false }
        do {
            let sampleBegan = Date()
            let sample = try await capture.capture(maxDimension: 640, expectedWindow: visibleWindow)
            probeCaptures += 1
            guard operationEpoch == epoch else { return }
            guard let probe = probeTracker.observe(sample) else {
                if changeBegan == nil { changeBegan = sampleBegan }
                overlay.hide()
                if runner == nil, readingEnabled { setStatus("正在检查新页面…") }
                // Confirm a page turn promptly, without increasing the idle
                // screenshot rate or continuously chasing an animation.
                if confirmationAttempts < 3 {
                    confirmationAttempts += 1
                    settlingProbe?.cancel()
                    settlingProbe = Task { @MainActor [weak self] in
                        do { try await Task.sleep(nanoseconds: 55_000_000) }
                        catch { return }
                        guard let self, self.operationEpoch == epoch else { return }
                        self.settlingProbe = nil
                        await self.poll()
                    }
                }
                return
            }
            settlingProbe?.cancel(); settlingProbe = nil; confirmationAttempts = 0
            let began = changeBegan ?? sampleBegan
            changeBegan = nil
            if lastProbeDigest == probe.digest && (workProfiles == nil || activeDocument == capture.contextKey) {
                updateOverlay()
                if runner == nil, ["正在检查新页面…", "等待阅读窗口…", "等待原阅读窗口…", "等待原阅读页面…", "保留译文 · 等待继续阅读"].contains(statusText), let entry = shownEntry { show(entry, cached: true) }
                if readingEnabled, runner == nil, tracker.needsSubmission, let page = tracker.current {
                    submit(page)
                }
                return
            }
            let captured = try await capture.capture(expectedWindow: visibleWindow)
            fullCaptures += 1
            guard operationEpoch == epoch else { return }
            guard captured.matchesProbe(probe) else { probeTracker.reset(); overlay.hide(); return }
            lastProbeDigest = probe.digest
            let page: CapturedPage
            if let current = tracker.current, captured.hasSameContent(as: current) { page = current }
            else { page = tracker.matchingCapture(captured); tracker.adoptFullPage(page) }
            let previous = latestPage
            if runner != nil, requestDigest != page.digest { cancelTranslation() }
            if previous?.digest != page.digest {
                lastPageChange = ProcessInfo.processInfo.systemUptime
                shownEntry = nil; overlay.hide(); detailLabel.stringValue = ""
                if readingEnabled { setStatus("正在检查新页面…") }
            }
            prepareWork(for: page)
            latestPage = page; lastReaderProbe = sample
            updateOverlay()
            if runner == nil, ["等待阅读窗口…", "正在检查新页面…"].contains(statusText), let entry = shownEntry { show(entry, cached: true) }
            if runner == nil, let failure = pageFailure, failure.digest == page.digest, !tracker.needsSubmission {
                setStatus(failure.message, error: true)
            }
            guard readingEnabled, runner == nil, tracker.needsSubmission else { return }
            cancelTranslation(); submit(page, captureBegan: began)
        } catch is ReadingScopeError { suspendReading("等待原阅读页面…") }
        catch is CancellationError { overlay.hide() }
        catch {
            if operationEpoch == epoch {
                overlay.hide()
                if (error as? AppError)?.needsUserAction == true { stopWork() }
                setStatus(error.localizedDescription, error: true)
            }
        }
    }
    private func suspendReading(_ message: String) {
        changeBegan = nil
        settlingProbe?.cancel(); settlingProbe = nil; confirmationAttempts = 0
        overlay.hide()
        suspendTranslation()
        if readingEnabled { setStatus(message) }
    }
    private func validateRetainedPage() async {
        guard !captureBusy, overlay.isRetained, let target = capture.selectedID,
              let page = latestPage, shownEntry?.pageDigest == page.digest else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let scroll = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .scrollWheel)
        guard now - lastBackgroundCheck >= (scroll < 0.5 ? 0.16 : 1.6) else { return }
        lastBackgroundCheck = now
        guard ReaderCapture.isOnScreen(windowID: target) else { return }
        captureBusy = true; let epoch = operationEpoch
        defer { captureBusy = false }
        do {
            let regions = shownEntry?.translation.dialogues.compactMap(\.bounds) ?? []
            if let reference = lastReaderProbe {
                let current = try await capture.capture(maxDimension: 640, retainedWindow: target)
                probeCaptures += 1
                guard operationEpoch == epoch else { return }
                let unchanged = regions.isEmpty ? current.hasSameContent(as: reference)
                    : current.hasSameTextRegions(as: reference, regions: regions)
                if !unchanged { overlay.hide() } else { updateOverlay() }
            } else {
                let current = try await capture.capture(retainedWindow: target)
                fullCaptures += 1
                guard operationEpoch == epoch else { return }
                if !current.hasSameContent(as: page) { overlay.hide() } else { updateOverlay() }
            }
        } catch {
            if operationEpoch == epoch { overlay.hide() }
        }
    }

    private func prepareWork(for page: CapturedPage, force: Bool = false) {
        correctionHistory.select(page.digest)
        if force || latestPage?.digest != page.digest || activeWorkID.isEmpty || activeDocument != capture.contextKey {
            do {
                if let profile = try workProfiles?.resolve(context: capture.contextKey,
                                                           title: capture.windowTitle.isEmpty ? "未命名作品" : capture.windowTitle) {
                    if activeWorkID != profile.id {
                        // The same pixels in another work need its own translation
                        // and glossary, even if the tracker reused the capture.
                        if runner != nil { cancelTranslation() }
                        tracker.release(page.digest)
                        pageFailure = nil; detailLabel.stringValue = ""
                        shownEntry = nil; correctionCandidates = nil; overlay.hide()
                        correctionHistory = CorrectionHistory()
                        correctionHistory.select(page.digest)
                    }
                    activeDocument = capture.contextKey
                    activeWorkID = profile.id; activeGuidance = profile.style; activeTerms = profile.terms
                }
            } catch {
                activeDocument = nil; activeWorkID = ""; activeGuidance = ""; activeTerms = []
                shownEntry = nil; correctionCandidates = nil; overlay.hide()
                correctionHistory = CorrectionHistory()
                setStatus("作品设置未保存：" + error.localizedDescription, error: true)
            }
        }
    }

    @objc private func showWorkSettings() {
        guard let store = workProfiles,
              let profile = store.profile(id: activeWorkID) ?? store.profiles.first else { return }
        if let workPanel, workPanel.window?.isVisible == true {
            popover.performClose(nil); workPanel.showWindow(nil); NSApp.activate(ignoringOtherApps: true); return
        }
        let context = activeWorkID.isEmpty ? nil : capture.contextKey
        let controller = WorkSettingsPanel(profile: profile, profiles: store.profiles, showsStyle: options.provider == .codex)
        controller.onSave = { [weak self] value in
            try store.save(value, context: context)
            guard let self else { return }
            if context == self.capture.contextKey || self.activeWorkID == value.id {
                self.discardNextPage()
                self.operationEpoch += 1
                self.cancelTranslation(); self.resetTracking()
                self.shownEntry = nil; self.correctionCandidates = nil; self.overlay.hide()
                self.activeDocument = self.capture.contextKey
                self.activeWorkID = value.id; self.activeTerms = value.terms; self.activeGuidance = value.style
            }
            self.setStatus("作品设置已保存，后续翻译生效")
        }
        workPanel = controller; popover.performClose(nil)
        controller.showWindow(nil); NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func showServices() {
        if let servicePanel, servicePanel.window?.isVisible == true {
            popover.performClose(nil); servicePanel.showWindow(nil); NSApp.activate(ignoringOtherApps: true); return
        }
        let controller = ServicesPanel(resources: Bundle.main.resourceURL!)
        controller.onPauseReading = { [weak self] in self?.stopWork() }
        controller.beforeOperation = { [group = translationGroup] in
            guard group.wait(timeout: .now() + 5) == .success else {
                throw AppError.message("正在收尾上一页，请稍后重试。")
            }
        }
        controller.onPermissions = { [weak self] browser in
            if browser { self?.openAccessibility() } else { self?.openPermissions() }
        }
        controller.onIdle = { [weak self] in
            guard let self else { return }
            self.ocr?.shutdown()
            let support = try AppStorage.directory()
            self.ocr = try LocalOCR(support: support, resources: Bundle.main.resourceURL!)
            self.recentPages = RecentPages()
            self.shownEntry = nil; self.correctionCandidates = nil; self.overlay.hide()
            self.setStatus("本地组件已就绪")
        }
        servicePanel = controller; popover.performClose(nil)
        controller.showWindow(nil); NSApp.activate(ignoringOtherApps: true)
    }
    private func updateOverlay() {
        guard capture.isReading, !tracker.isSettling, !probeTracker.isSettling, overlayButton.state == .on,
              let entry = shownEntry, entry.options == options, entry.textOnly != true,
              let page = latestPage, page.digest == entry.pageDigest,
              let target = capture.selectedID, let source = capture.source else { overlay.hide(); return }
        overlay.show(entry, page: page, windowID: target, processID: source.processID, topInset: capture.topInset,
                     progressive: entry.options.provider == .codex && entry.state == .translating && revealBubbles)
        if correctionCandidates?.digest == page.digest {
            overlay.setCorrectionCandidates(correctionCandidates?.dialogues ?? [])
        }
    }

    private func prepareOverlayIfNeeded(_ entry: PageResult) {
        guard capture.isReading, entry.state == .complete, overlayButton.state == .on, entry.textOnly == true, entry.options == options,
              let page = latestPage, page.digest == entry.pageDigest else { return }
        submit(page)
    }

    private func submit(_ page: CapturedPage, action: PageAction = .read, editOnReady: Bool = false,
                        captureBegan: Date? = nil) {
        guard capture.isReading, runner == nil else { return }
        guard let ocr else { setStatus("翻译组件尚未就绪", error: true); return }
        guard translationAvailable else {
            stopWork(); setStatus("请先加载可用模型", error: true); return
        }
        let client = client, google = google, selected = options
        let makePatches = overlayButton.state == .on
        if selected.provider == .codex {
            defaults.set(selected.model, forKey: "selectedModel"); defaults.set(selected.effort, forKey: "effort")
        }
        let key = PageKey(digest: page.digest, options: selected)
        correctionHistory.select(key)
        let (cached, confirmed) = action.resolve(for: key, shown: shownEntry, previous: recentPages.lookup(key))
        if action == .retryMissing, confirmed == nil {
            setStatus("页面或翻译设置已改变，请重新翻译。", error: true)
            return
        }
        pageFailure = nil
        tracker.markSubmitted(page.digest)
        let allowOpening = selected.provider == .codex && earlyTranslation && action == .read && confirmed == nil
        let detectionScope = capture.detectionScope, titleInset = capture.topInset
        if let cached {
            if let recognized = cached.recognition { setCorrectionCandidates(recognized, digest: page.digest) }
            show(cached, cached: true)
            if !makePatches || cached.textOnly != true {
                if editOnReady { beginBubbleCorrection(for: page) }
                return
            }
        }
        let manual = corrections?.corrections(for: page, options: selected,
            legacyContext: (capture.source?.identity ?? "") + "|" + capture.windowTitle) ?? []
        let wantsPreparation = selected.provider == .codex && action == .read && confirmed == nil
        let reserved = wantsPreparation ? nextPage : nil
        if reserved != nil { nextPage = nil }
        let taskID = UUID(), jobRunner = reserved?.runner ?? CommandRunner(), began = captureBegan ?? Date()
        let drawing = makePatches ? PageDrawing(began: began) : nil
        let pendingPreview = PendingPagePreview()
        let captureTime = Date().timeIntervalSince(began)
        requestID = taskID; runner = jobRunner; requestDigest = page.digest; startTime = began
        requestConfirmed = confirmed
        spinner.isHidden = false; spinner.startAnimation(nil); detailLabel.stringValue = ""
        setStatus("本地识字…")
        timerStatus = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let start = self.startTime else { return }
                self.detailLabel.stringValue = "\(Int(Date().timeIntervalSince(start))) 秒"
            }
        }
        let report: (String) -> Void = { [weak self] text in
            DispatchQueue.main.async {
                guard let self, self.requestID == taskID else { return }
                self.setStatus(text)
            }
        }
        let group = translationGroup
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            defer { group.leave() }
            let cleanup = reserved?.release ?? (wantsPreparation
                ? client?.preparePage(options: selected, runner: jobRunner) : nil)
            let cleanupOpening = allowOpening ? client?.prepareOpening(runner: jobRunner) : nil
            defer { cleanup?(); cleanupOpening?() }
            let result = Result {
                try TranslationPipeline.run(runner: jobRunner, began: began, captureTime: captureTime, corrections: manual, renderPatches: makePatches,
                    recognize: { textReady in
                        if action == .retryMissing, let recognized = confirmed?.recognition,
                           !makePatches || recognized.textOnly != true {
                            return recognized
                        }
                        return try ocr.recognize(page: page, runner: jobRunner, force: action == .rerecognize,
                            makePatches: makePatches, earlyTranslation: allowOpening, detectionScope: detectionScope,
                            progress: report, onTextReady: { raw in
                                let visible = raw.excludingReaderTitle(in: page.contentRect.size, topInset: titleInset)
                                if visible.pendingRegions == nil || !visible.blocks.isEmpty { textReady(visible) }
                            }).excludingReaderTitle(in: page.contentRect.size, topInset: titleInset)
                    }, translate: { recognized, context, preview in
                        let seed = action.forceTranslation ? nil : confirmed?.retrySeed(for: key, matching: context)
                        if action == .retryMissing, seed == nil {
                            throw AppError.message("识字结果已改变，请重新翻译。")
                        }
                        if selected.provider == .google, let google {
                            return try google.translate(ocr: recognized, options: selected, runner: jobRunner,
                                force: action.forceTranslation, seed: seed, progress: report, preview: preview).0
                        }
                        guard let client else { throw AppError.configuration("请先安装并登录 Codex。") }
                        return try client.translate(ocr: recognized, options: selected, runner: jobRunner,
                            seed: seed, pageContext: context, pageDigest: page.digest, progress: report, preview: preview).0
                    }, preview: { partial, timings, review in
                        guard pendingPreview.offer((partial, timings, review)) else { return }
                        DispatchQueue.main.async {
                            guard let (partial, timings, review) = pendingPreview.take(),
                                  let self, self.requestID == taskID, self.options == selected,
                                  self.latestPage?.digest == page.digest else { return }
                            self.shownEntry = PageResult(options: selected, pageDigest: page.digest, translation: partial,
                                elapsed: Date().timeIntervalSince(began), timings: timings, textOnly: !makePatches,
                                review: review, state: .translating, drawing: drawing)
                            self.updateOverlay()
                            let total = partial.dialogues.count + partial.untranslatedCount
                            let progress = "已译 \(partial.translatedCount)/\(total)"
                            self.setStatus(review == .complete ? progress : "补检未完成 · " + progress)
                        }
                    })
            }
            DispatchQueue.main.async {
                guard let self, self.requestID == taskID else { return }
                self.finishBusyState()
                guard self.options == selected, self.latestPage?.digest == page.digest else {
                    self.setStatus("等待翻译当前页…")
                    return
                }
                switch result {
                case .success(let processed):
                    let translation = processed.translation
                    let recognized = processed.recognition
                    let state: PageProcessingState = translation.untranslatedCount == 0 && translation.pauseReason == nil
                        ? .complete : .interrupted
                    var entry = PageResult(options: selected, pageDigest: page.digest, translation: translation,
                        elapsed: Date().timeIntervalSince(began), timings: processed.timings, textOnly: recognized.textOnly,
                        review: recognized.review, state: state, recognition: recognized)
                    if entry.isReusable {
                        self.recentPages.store(entry, for: key)
                        if selected.provider == .codex { client?.remember(page: translation, options: selected, pageDigest: page.digest) }
                    }
                    self.correctionHistory.select(key, newRevision: true)
                    self.setCorrectionCandidates(recognized, digest: page.digest)
                    entry.drawing = drawing
                    if translation.pauseReason != nil { self.pauseAutomaticTranslation() }
                    self.show(entry, cached: false)
                    if self.readingEnabled, jobRunner.codexRequests > 0 { self.prepareCodex() }
                    if editOnReady, self.overlayButton.state == .on {
                        self.beginBubbleCorrection(for: page)
                    } else {
                        self.prepareOverlayIfNeeded(entry)
                    }
                case .failure(let error):
                    self.shownEntry = confirmed
                    if error is CancellationError {
                        self.tracker.release(page.digest); self.pageFailure = nil
                        self.overlay.hide(); self.setStatus(self.readingEnabled ? "正在检查新页面…" : "已停止")
                        return
                    }
                    if let recognized = confirmed?.recognition ?? ocr.recentRecognition(for: page) {
                        self.setCorrectionCandidates(recognized, digest: page.digest)
                    }
                    self.updateOverlay()
                    let message = error.localizedDescription
                    self.pageFailure = (page.digest, message)
                    if (error as? AppError)?.needsUserAction == true {
                        if confirmed != nil { self.pauseAutomaticTranslation() }
                        else { self.stopWork() }
                    }
                    self.setStatus(message, error: true)
                    self.statusLabel.toolTip = message + "\n右键 Shiori 图标可重试此页。"
                }
            }
        }
    }

    private func show(_ result: PageResult, cached: Bool) {
        var entry = result
        if cached {
            entry.timings = nil
            entry.drawing = nil
        }
        shownEntry = entry; modelError = nil; updateOverlay()
        if let failure = pageFailure, failure.digest == entry.pageDigest {
            setStatus(failure.message, error: true); return
        }
        if tracker.isSettling { setStatus("正在检查新页面…"); return }
        let translated = entry.translation.translatedCount
        let total = entry.translation.dialogues.count + entry.translation.skippedCount
        let rendered = overlay.renderedCount
        let partial = overlayButton.state == .on
            ? "已译 \(translated)/\(total) · 可显示 \(rendered)"
            : "已翻译 \(translated)/\(total) 处"
        let status: String
        if let reason = entry.translation.pauseReason {
            status = reason
        } else if entry.review == .unavailable {
            status = "补检未完成 · 已译 \(translated) 处"
        } else if entry.state == .interrupted {
            status = "本页未完成 · 已译 \(translated) 处"
        } else if entry.state == .translating {
            status = partial
        } else if total == 0 {
            status = "未检测到日文 · ⌃⌥E 框选翻译"
        } else if entry.translation.pendingCount > 0 {
            status = "已译 \(translated) · \(entry.translation.pendingCount) 处待确认"
        } else {
            status = overlayButton.state == .on && rendered < translated ? partial : "翻译完成"
        }
        setStatus(status, error: entry.review == .unavailable || entry.state == .interrupted)
        let unrecognized = entry.translation.ocrSkippedCount ?? 0
        var details = ["检测到 \(total) 处候选文字：已译 \(translated) 处，未译 \(entry.translation.untranslatedCount) 处，未识字 \(unrecognized) 处。"]
        if entry.review == .unavailable { details.append("系统文字补检未完成。") }
        switch PageAction.manual(for: entry) {
        case .retryMissing: details.append("可右键 Shiori 图标补译本页。")
        case .rerecognize: details.append("可右键 Shiori 图标重新识字。")
        default: break
        }
        if entry.translation.unclearCount > 0 {
            details.append("\(entry.translation.unclearCount) 处待确认，其中 \(entry.translation.preservedCount) 处保留原图。")
        }
        if overlayButton.state == .on, rendered < translated {
            let reasons = overlay.omittedSummary
            let explanation = reasons.isEmpty ? "" : "（\(reasons)）"
            details.append("\(translated-rendered) 处译文未显示\(explanation)。")
            details.append("按住 ⌃⇧，将指针移到原文上查看译文。也可右键点按 Shiori 图标，选择「复制本页译文」。")
        }
        if !entry.translation.notes.isEmpty { details.append(entry.translation.notes) }
        if let timings = entry.timings {
            details.append(String(format: "读取 %.2f 秒，识字 %.2f 秒，翻译 %.2f 秒。", timings.capture ?? 0, timings.ocr, timings.codex))
            if !cached, let first = entry.drawing?.firstDraw {
                details.append(String(format: "首次绘制译文用时 %.2f 秒。", first))
            } else if !cached, entry.textOnly == true, let first = timings.firstResult {
                details.append(String(format: "首条译文就绪用时 %.2f 秒。", first))
            }
        }
        statusLabel.toolTip = details.joined(separator: "\n")
        detailLabel.stringValue = cached ? "" : String(format: "%.1f 秒", entry.elapsed)
    }
    private func validateCorrectionPage() async {
        guard !captureBusy, let page = latestPage, let source = capture.source, let target = capture.selectedID,
              ReaderCapture.isForeground(windowID: target, processID: source.processID) else { return }
        let ticket = overlay.suspendedCorrectionID
        captureBusy = true
        defer { captureBusy = false }
        let epoch = operationEpoch
        do {
            // ScreenCaptureKit reads only the reader window, so the editor and
            // selection outlines cannot be mistaken for a new manga page.
            let current = try await capture.capture()
            guard isCorrectingBubble, operationEpoch == epoch, ticket == overlay.suspendedCorrectionID,
                  ReaderCapture.isForeground(windowID: target, processID: source.processID) else { return }
            let selected = overlay.selectedBubbleID
            let translated = shownEntry?.translation.dialogues ?? []
            var body = translated.filter {
                $0.location == selected || ($0.textStyle == nil && ($0.bounds?.y ?? 0) >= 100)
            }.compactMap(\.bounds)
            if let selected, correctionCandidates?.digest == page.digest,
               !translated.contains(where: { $0.location == selected && $0.bounds != nil }),
               let bounds = correctionCandidates?.dialogues.first(where: { $0.location == selected })?.bounds {
                body.append(bounds)
            }
            if let region = overlay.selectionDraft?.bounds { body.append(region) }
            // Reader controls can animate on pointer movement. Compare the
            // original bubble pixels instead, including the selected bubble.
            let unchanged = body.isEmpty ? current.hasSameContent(as: page)
                : current.hasSameTextRegions(as: page, regions: body)
            if unchanged {
                overlay.resumeCorrection(afterValidating: ticket)
            } else {
                overlay.endCorrection()
                overlay.hide()
                setStatus("正在检查新页面…")
            }
        } catch {
            guard isCorrectingBubble, operationEpoch == epoch, ticket == overlay.suspendedCorrectionID,
                  ReaderCapture.isForeground(windowID: target, processID: source.processID) else { return }
            overlay.endCorrection(); overlay.hide()
            setStatus(error is ReadingScopeError ? "等待原阅读页面…" : "等待阅读窗口…")
        }
    }

    private func setCorrectionCandidates(_ recognized: OCRPage, digest: String) {
        correctionCandidates = (digest, recognized.correctionBlocks.map {
            var value = Dialogue.recognized($0, text: "")
            value.preserveOriginal = true
            return value
        })
    }

    @objc private func editBubble() {
        if overlay.suspendedCorrectionID != nil { showReader(); return }
        guard capture.isReading, runner == nil, correctionRunner == nil, let page = latestPage,
              let entry = shownEntry, entry.pageDigest == page.digest, entry.options == options else { return }
        if captureBusy {
            if !isCorrectingBubble { pendingEdit = (operationEpoch, entry.id) }
            return
        }
        popover.performClose(nil)
        overlayButton.state = .on; defaults.set(true, forKey: "showOverlay")
        showReader()
        if entry.textOnly == true { submit(page, editOnReady: true) }
        else { beginBubbleCorrection(for: page) }
    }

    private func beginBubbleCorrection(for page: CapturedPage) {
        if correctionCandidates?.digest != page.digest, let recognized = ocr?.recentRecognition(for: page) {
            setCorrectionCandidates(recognized, digest: page.digest)
        }
        updateOverlay()
        if !overlay.beginCorrection() { setStatus("请回到阅读窗口后再框选") }
    }

    private func saveCorrection(_ dialogue: Dialogue, page: CapturedPage, selected: TranslationOptions) throws {
        guard let current = shownEntry, current.pageDigest == page.digest, current.options == selected,
              let corrections else { throw AppError.message("页面已改变，请重新选择气泡。") }
        let order = correctionCandidates?.digest == page.digest
            ? correctionCandidates!.dialogues.map(\.location) : current.translation.dialogues.map(\.location)
        let saved = corrections.corrections(for: page, options: selected,
            legacyContext: (capture.source?.identity ?? "") + "|" + capture.windowTitle)
        var edited = BubbleCorrection.mergingSelection(dialogue, with: saved)
        edited.correctionEngine = LocalOCR.engineVersion
        let removing = edited.isSelection && edited.userRestoredOriginal == true
        let manual = saved.filter { $0.location != edited.location } + (removing ? [] : [edited])
        try corrections.save(manual, for: page, options: selected)
        let wasSkipped = current.recognition?.skippedBlocks?.contains { $0.id == edited.location } == true
        let updated: PageTranslation
        var recognition = current.recognition
        if removing {
            let old = current.translation
            updated = PageTranslation(summary: old.summary, dialogues: old.dialogues.filter { $0.location != edited.location },
                notes: old.notes, skippedCount: old.skippedCount, ocrSkippedCount: old.ocrSkippedCount)
            recognition?.blocks.removeAll { $0.id == edited.location }
        } else {
            updated = BubbleCorrection.replacing(edited, in: current.translation, order: order, wasSkipped: wasSkipped)
            recognition = recognition.map { TranslationPipeline.applyingCorrections($0, corrections: [edited]) }
        }
        let entry = PageResult(options: selected, pageDigest: page.digest, translation: updated,
            elapsed: current.elapsed, timings: current.timings, textOnly: current.textOnly,
            review: current.review, state: updated.untranslatedCount == 0 ? .complete : .interrupted, recognition: recognition)
        // The work glossary is edited separately in Work Settings. Committing
        // or undoing a local bubble must not replace a work-wide term.
        correctionHistory.select(PageKey(digest: page.digest, options: selected))
        correctionHistory.record(CorrectionSnapshot(translation: current.translation, recognition: current.recognition,
            textOnly: current.textOnly, review: current.review, state: current.state, manual: saved), page: page.digest)
        updateRecentAfterCorrection(entry, page: page)
    }

    private func updateRecentAfterCorrection(_ entry: PageResult, page: CapturedPage) {
        if let recognition = entry.recognition { setCorrectionCandidates(recognition, digest: page.digest) }
        let key = PageKey(digest: page.digest, options: entry.options)
        recentPages.invalidateCorrections(for: key)
        if entry.options.provider == .codex && entry.isReusable {
            client?.remember(page: entry.translation, options: entry.options, pageDigest: page.digest)
        } else {
            client?.forget(pageDigest: page.digest, options: entry.options)
        }
        if entry.isReusable {
            recentPages.store(entry, for: key)
            if pageFailure?.digest == page.digest { pageFailure = nil }
        }
        show(entry, cached: true)
    }

    private func correctBubble(id: String, action: BubbleEditAction) {
        guard isCorrectingBubble, correctionRunner == nil, let page = latestPage,
              let entry = shownEntry, entry.pageDigest == page.digest,
              let original = entry.translation.dialogues.first(where: { $0.location == id })
                ?? (correctionCandidates?.digest == page.digest
                    ? correctionCandidates?.dialogues.first(where: { $0.location == id }) : nil)
                ?? (overlay.selectionDraft?.location == id ? overlay.selectionDraft : nil) else {
            overlay.finishBubbleAction(id: id, dialogue: nil, error: "页面已改变，请重新选择气泡。")
            return
        }
        let selected = options
        do {
            switch action {
            case .save(let source, let translation):
                let value = try BubbleCorrection.edited(original, source: source, translation: translation)
                try saveCorrection(value, page: page, selected: selected)
                overlay.finishBubbleAction(id: id, dialogue: value)
                return
            case .restoreOriginal:
                if overlay.selectionDraft?.location == id || entry.recognition?.skippedBlocks?.contains(where: { $0.id == id }) == true {
                    // This candidate already shows the original pixels. Discard
                    // any draft without reporting an empty region as repaired.
                    overlay.finishBubbleAction(id: id, dialogue: nil)
                    return
                }
                let value = BubbleCorrection.restored(original)
                try saveCorrection(value, page: page, selected: selected)
                overlay.finishBubbleAction(id: id, dialogue: value)
                return
            case .recognize, .translate: break
            }
            let draft = overlay.draft
            let canTranslate = translationAvailable
            let ocr = ocr
            if case .translate = action, !canTranslate { throw AppError.message("翻译服务尚未就绪。") }
            let taskID = UUID(), jobRunner = CommandRunner()
            correctionID = taskID; correctionRunner = jobRunner
            let client = client, google = google, group = translationGroup
            let context = OCRPage(blocks: entry.translation.dialogues.compactMap { try? BubbleCorrection.block(from: $0) },
                                  skippedCount: 0, elapsed: 0)
            if case .recognize = action { setStatus("正在识别气泡…") }
            else { setStatus("正在翻译气泡…") }
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                defer { group.leave() }
                let result = Result { () throws -> Dialogue? in
                    try jobRunner.checkCancellation()
                    var block: OCRBlock
                    switch action {
                    case .recognize:
                        guard let ocr else { throw AppError.message("本地识字尚未就绪。") }
                        let region = try BubbleCorrection.crop(original, from: page)
                        let text = try ocr.recognizeBubble(page: region, runner: jobRunner)
                        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                            throw AppError.message("没有识别到文字，可以直接修改原文。")
                        }
                        let keepDraft = BubbleCorrection.keepDraft(draft, for: original, recognizedSource: text)
                        let reuseTranslation = keepDraft || BubbleCorrection.canReuseTranslation(original, recognizedSource: text)
                        DispatchQueue.main.async {
                            guard let self, self.correctionID == taskID, self.isCorrectingBubble,
                                  self.latestPage?.digest == page.digest, self.options == selected else { return }
                            self.overlay.showRecognizedSource(id: id, text: text, translating: !reuseTranslation && canTranslate)
                            if !reuseTranslation && canTranslate { self.setStatus("正在翻译气泡…") }
                        }
                        if keepDraft { return nil }
                        if reuseTranslation { return original }
                        guard canTranslate else { throw AppError.message("已识字，翻译服务尚未就绪。") }
                        block = try BubbleCorrection.block(from: original, source: text)
                    case .translate(let source): block = try BubbleCorrection.block(from: original, source: source)
                    default: throw CancellationError()
                    }
                    let single = OCRPage(blocks: [block], skippedCount: 0, elapsed: 0)
                    let result: PageTranslation
                    if selected.provider == .google, let google {
                        result = try google.translate(ocr: single, options: selected, runner: jobRunner,
                                                      force: true, cacheResult: false).0
                    } else if let client {
                        result = try client.translate(ocr: single, options: selected, runner: jobRunner,
                                                      pageContext: context, pageDigest: page.digest).0
                    } else { throw AppError.message("翻译服务尚未就绪。") }
                    try jobRunner.checkCancellation()
                    guard let value = result.dialogues.first(where: { $0.location == id }) else {
                        throw AppError.message("这个气泡未返回译文，请重试或手动填写。")
                    }
                    return value
                }
                DispatchQueue.main.async {
                    guard let self, self.correctionID == taskID else { return }
                    self.correctionRunner = nil; self.correctionID = nil
                    guard self.isCorrectingBubble, self.latestPage?.digest == page.digest, self.options == selected else { return }
                    do {
                        let value = try result.get()
                        // OCR and translation update only the editor. Its Done
                        // action commits the pair through the same path as typing.
                        self.setStatus("请确认气泡修正")
                        self.overlay.finishBubbleAction(id: id, dialogue: value)
                    } catch {
                        self.overlay.finishBubbleAction(id: id, dialogue: nil, error: error.localizedDescription)
                        self.setStatus(error.localizedDescription, error: !(error is CancellationError))
                    }
                }
            }
        } catch {
            overlay.finishBubbleAction(id: id, dialogue: nil, error: error.localizedDescription)
        }
    }

    private func finishBusyState() {
        runner = nil; requestID = nil; requestDigest = nil; requestConfirmed = nil; startTime = nil
        timerStatus?.invalidate(); timerStatus = nil; spinner.stopAnimation(nil); spinner.isHidden = true
        updateStatus()
    }
    @objc private func undoCorrection() { restoreCorrection(redo: false) }
    @objc private func redoCorrection() { restoreCorrection(redo: true) }
    private func restoreCorrection(redo: Bool) {
        guard capture.isReading, runner == nil, correctionRunner == nil, !captureBusy, let page = latestPage,
              let entry = shownEntry, entry.pageDigest == page.digest,
              correctionHistory.key == PageKey(digest: page.digest, options: options),
              entry.options.readingScope == options.readingScope,
              redo ? correctionHistory.canRedo : correctionHistory.canUndo else { return }
        overlay.endCorrection(); showReader()
        captureBusy = true; let epoch = operationEpoch
        Task { [weak self] in
            guard let self else { return }
            defer { self.captureBusy = false }
            do {
                let current = try await self.capture.capture()
                guard self.operationEpoch == epoch, current.hasSameContent(as: page) else {
                    throw AppError.message("页面已改变，请回到要修正的那一页。")
                }
                guard let corrections = self.corrections else { return }
                let manual = corrections.corrections(for: page, options: entry.options)
                let snapshot = CorrectionSnapshot(translation: entry.translation,
                    recognition: entry.recognition, textOnly: entry.textOnly,
                    review: entry.review, state: entry.state, manual: manual)
                var history = self.correctionHistory
                guard let restored = redo ? history.redo(current: snapshot, page: page.digest)
                    : history.undo(current: snapshot, page: page.digest) else { return }
                try corrections.save(restored.manual, for: page, options: entry.options)
                let saved = PageResult(options: entry.options, pageDigest: page.digest, translation: restored.translation,
                    elapsed: entry.elapsed, timings: entry.timings, textOnly: restored.textOnly,
                    review: restored.review, state: restored.state, recognition: restored.recognition)
                self.correctionHistory = history
                self.updateRecentAfterCorrection(saved, page: page)
                self.setStatus(redo ? "已重做气泡修正" : "已撤销气泡修正")
                self.prepareOverlayIfNeeded(saved)
            } catch { self.setStatus(error.localizedDescription, error: true) }
        }
    }
    private func suspendTranslation() {
        guard let digest = requestDigest else { return }
        // The preview can replace the only confirmed partial revision. Restore
        // it on suspension, leaving the overlay hidden until the next probe.
        let confirmed = requestConfirmed
        tracker.release(digest)
        cancelTranslation()
        guard let confirmed, confirmed.pageDigest == latestPage?.digest,
              confirmed.options.readingScope == options.readingScope else { return }
        shownEntry = confirmed
        if !readingEnabled { setStatus("保留译文 · 等待继续阅读") }
    }
    private func cancelTranslation() {
        runner?.cancel()
        if shownEntry?.state == .translating { shownEntry = nil; overlay.hide() }
        finishBusyState()
    }
    private func resetTracking() {
        correctionHistory = CorrectionHistory()
        tracker.reset(); resetProbeTracking()
    }
    private func resetProbeTracking() {
        lastReaderProbe = nil; changeBegan = nil
        settlingProbe?.cancel(); settlingProbe = nil; confirmationAttempts = 0
        probeTracker.reset(); lastProbeDigest = nil
    }
    // Leave single-page tracking in place so confirmed lines remain visible
    // on this page only. A manual retry can reuse them after service recovery.
    private func pauseAutomaticTranslation() {
        discardNextPage()
        readingEnabled = false
    }
    private func stopWork() {
        discardNextPage()
        overlay.endCorrection()
        correctionRunner?.cancel(); correctionRunner = nil; correctionID = nil
        operationEpoch += 1; readingEnabled = false
        capture.endReading()
        resetTracking(); cancelTranslation(); overlay.hide()
        detailLabel?.stringValue = ""
    }
    @objc private func stopClicked() { stopWork(); setStatus("已暂停") }
    @objc private func copyTranslation() {
        guard let text = shownEntry?.translation.copyText, !text.isEmpty else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
        setStatus("译文已复制")
    }
    private func ensureCaptureAccess() -> Bool {
        guard CGPreflightScreenCaptureAccess() else {
            setStatus("需要屏幕录制权限", error: true)
            openPermissions(); return false
        }
        guard BrowserContent.isBrowser(capture.source?.identity), !BrowserContent.hasAccess else { return true }
        BrowserContent.requestAccess(); setStatus("需要辅助功能权限", error: true); return false
    }
    @objc private func openAccessibility() {
        BrowserContent.requestAccess()
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
    @objc private func openPermissions() {
        CGRequestScreenCaptureAccess()
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }
}

private enum PanelPalette {
    static let canvas = NSColor.windowBackgroundColor
    static let surface = NSColor.controlBackgroundColor
    static let accent = NSColor.controlAccentColor
    static var line: NSColor { NSColor.labelColor.withAlphaComponent(0.10) }
}

private final class PanelCanvas: NSView {
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        PanelPalette.canvas.setFill(); bounds.fill()
        PanelPalette.line.setFill()
        NSRect(x: 12, y: bounds.height-38, width: bounds.width-24, height: 0.5).fill()
    }
}

private final class PanelGroup: NSView {
    private weak var rows: NSStackView?
    init(rows: NSStackView) { self.rows = rows; super.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    override var isFlipped: Bool { true }
    override func layout() { super.layout(); needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 9, yRadius: 9)
        PanelPalette.surface.setFill(); path.fill()
        PanelPalette.line.setStroke(); path.lineWidth = 0.5; path.stroke()
        let visibleRows = rows?.arrangedSubviews.filter { !$0.isHidden } ?? []
        PanelPalette.line.setFill()
        for row in visibleRows.dropLast() {
            let rect = row.convert(row.bounds, to: self)
            NSRect(x: 10, y: rect.maxY, width: bounds.width-20, height: 0.5).fill()
        }
    }
}

// A pull-down anchors the menu below its field. The display item lives outside
// the menu, so every menu row is a real option and indexes have no placeholder.
private final class PanelSelectionCell: NSPopUpButtonCell {
    private var synchronizing = false
    private func refreshSelection() {
        guard !synchronizing else { return }
        synchronizing = true; defer { synchronizing = false }
        usesItemFromMenu = false
        let display = NSMenuItem(title: selectedItem?.title ?? "", action: nil, keyEquivalent: "")
        display.image = selectedItem?.image
        menuItem = display
        for item in itemArray {
            item.isHidden = false
            item.state = item === selectedItem ? .on : .off
        }
        controlView?.needsDisplay = true
    }
    override func select(_ item: NSMenuItem?) { super.select(item); refreshSelection() }
    override func selectItem(at index: Int) { super.selectItem(at: index); refreshSelection() }
    override func selectItem(withTitle title: String) { super.selectItem(withTitle: title); refreshSelection() }
    override func synchronizeTitleAndSelectedItem() { super.synchronizeTitleAndSelectedItem(); refreshSelection() }
}

private final class PanelPopUpButton: NSPopUpButton {
    var contextActions: NSMenu?
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }
    init(showsIcon: Bool = false) {
        super.init(frame: .zero, pullsDown: true)
        let selection = PanelSelectionCell(textCell: "", pullsDown: true)
        selection.usesItemFromMenu = false; selection.preferredEdge = .maxY
        cell = selection
        isBordered = false; controlSize = .small; font = .systemFont(ofSize: 12)
        autoenablesItems = false
        imagePosition = showsIcon ? .imageLeading : .noImage
        alignment = .left
        setAccessibilityRole(.popUpButton)
        cell?.lineBreakMode = .byTruncatingTail
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    override func menu(for event: NSEvent) -> NSMenu? {
        if event.type == .rightMouseDown || event.modifierFlags.contains(.control), let contextActions {
            return contextActions
        }
        return super.menu(for: event)
    }
    override func rightMouseDown(with event: NSEvent) {
        guard let contextActions else { super.rightMouseDown(with: event); return }
        contextActions.update()
        NSMenu.popUpContextMenu(contextActions, with: event, for: self)
    }
    override func accessibilityValue() -> Any? { titleOfSelectedItem }
    override func layout() {
        super.layout()
        menu?.minimumWidth = bounds.width
    }
}

private final class PanelActionButton: NSButton {
    static var accent: NSColor { PanelPalette.accent }
    var active = false { didSet { updateAppearance() } }
    override var title: String { didSet { updateAppearance() } }
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }
    override init(frame: NSRect) {
        super.init(frame: frame)
        bezelStyle = .rounded; controlSize = .large
        font = .systemFont(ofSize: 12, weight: .medium)
        imagePosition = .noImage
        updateAppearance()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    private func updateAppearance() {
        bezelColor = active ? nil : .controlAccentColor
        let foreground: NSColor = active ? .labelColor : .white
        contentTintColor = foreground
        attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: foreground
        ])
        needsDisplay = true
    }
}
