import Foundation
import AppKit
import ServiceManagement
#if DESKTOP_TESTING
import ScreenCaptureKit
#endif

/// Keeps SQLite and scanning off the main thread, on the same serial queue as settings writes.
final class DesktopWorker {
    private let queue = DispatchQueue(label: "wechat-file-sync.session", qos: .utility)
    private var session: ApplicationSession?
    private var topics: DesktopTopics?
    private var timer: DispatchSourceTimer?
    private var lastPublished: ApplicationSnapshot?
    private var historicalTurnQueued = false
    private var nextHistoricalPublication = Date.distantPast
    #if DESKTOP_TESTING
    var historicalFixtureTurnDelay: TimeInterval = 0
    #endif
    var update: ((ApplicationSnapshot?, String?) -> Void)?
    private let makeSession: () throws -> ApplicationSession
    private let scanInterval: TimeInterval

    init(makeSession: (() throws -> ApplicationSession)? = nil, scanInterval: TimeInterval = 2) {
        self.makeSession = makeSession ?? {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("WeChatFileSync", isDirectory: true)
            let session = try ApplicationSession(database: support.appendingPathComponent("state.sqlite"),
                rootAuthorization: { root in try rootBookmarkScope(root.bookmark) },
                sourceAuthorization: { account in
                    let lease = try sourceScope(account)
                    return lease
                })
            if try !session.store.archiveOnly, try !session.store.accounts.accounts().isEmpty {
                let confirmed = DispatchQueue.main.sync {
                    NSApp.activate(ignoringOtherApps: true)
                    let prompt = NSAlert()
                    prompt.messageText = "升级到 0.8.0 归档模式？"
                    prompt.informativeText = "先备份同步记录。以后只在归档目录建立硬链接，保留原有文件和权限。双方均不存在的记录经核对满 7 天后清理。回到 0.7.1 前需回退数据库。"
                    prompt.addButton(withTitle: "备份并升级")
                    prompt.addButton(withTitle: "暂不升级")
                    return prompt.runModal() == .alertFirstButtonReturn
                }
                guard confirmed else { throw SyncError.message("已取消升级，同步未启动") }
            }
            try session.store.enableArchive()
            return session
        }
        self.scanInterval = scanInterval
    }

    func start() {
        queue.async {
            do {
                self.session = try self.makeSession()
                if let session = self.session {
                    let directory = session.store.accounts.url.deletingLastPathComponent()
                    self.topics = DesktopTopics(queue: self.queue, database: directory.appendingPathComponent("topic-suggestions.sqlite"),
                                                session: session)
                    session.didCreateArchive = { [weak worker = self] archive in
                        worker?.topics?.schedule(archive)
                    }
                }
                let timer = DispatchSource.makeTimerSource(queue: self.queue)
                timer.schedule(deadline: .now(), repeating: self.scanInterval)
                timer.setEventHandler { [weak runtime = self] in
                    guard let runtime else { return }
                    runtime.tick()
                }
                self.timer = timer; timer.resume()
                self.publish()
            } catch { self.publish(error: String(describing: error)) }
        }
    }

    func wake() { queue.async { self.session?.wake(); self.tick() } }

    private func tick() {
        guard let session else { return }
        #if !DESKTOP_TESTING
        guard session.due else { return }
        #endif
        do {
            try session.scan()
            if session.historicalContinuationReady {
                let now = Date()
                if now >= nextHistoricalPublication {
                    publish(skipUnchanged: true)
                    nextHistoricalPublication = now.addingTimeInterval(0.2)
                }
                if !historicalTurnQueued {
                    historicalTurnQueued = true
                    #if DESKTOP_TESTING
                    let delay = historicalFixtureTurnDelay
                    #else
                    let delay: TimeInterval = 0
                    #endif
                    queue.asyncAfter(deadline: .now() + delay) {
                        self.historicalTurnQueued = false
                        self.tick()
                    }
                }
            } else {
                nextHistoricalPublication = .distantPast
                publish(skipUnchanged: true)
            }
        } catch where isDatabaseBusy(error) { publish() }
        catch { publish(error: String(describing: error)) }
    }

    private func publish(error: String? = nil, skipUnchanged: Bool = false) {
        let snapshot: ApplicationSnapshot?
        let message: String?
        do { snapshot = try session?.snapshot(); message = error }
        catch where isDatabaseBusy(error) {
            snapshot = nil; message = ApplicationSession.databaseBusyMessage
            session?.waitForDatabase()
        }
        catch {
            let failure = "状态读取失败，已停止同步：\(error)"
            snapshot = nil; message = failure
            session?.stopScanning(failure)
        }
        if skipUnchanged, message == nil, let snapshot, lastPublished == snapshot { return }
        lastPublished = message == nil ? snapshot : nil
        DispatchQueue.main.async { self.update?(snapshot, message) }
    }

    func perform<T>(_ action: @escaping (ApplicationSession) throws -> T, completion: @escaping (Result<T, Error>) -> Void) {
        queue.async {
            let result: Result<T, Error>
            do {
                guard let session = self.session else { throw SyncError.message("状态库未打开，请退出后重试；可能有另一个实例正在运行") }
                result = .success(try action(session))
            } catch {
                if isDatabaseBusy(error) { self.session?.waitForDatabase() }
                result = .failure(error)
            }
            self.publish()
            DispatchQueue.main.async { completion(result) }
        }
    }

    func stop(_ done: @escaping () -> Void) {
        queue.async {
            self.topics = nil
            self.timer?.cancel(); self.timer = nil; self.session = nil
            DispatchQueue.main.async(execute: done)
        }
    }

    func topicSnapshot(completion: @escaping (Result<DesktopTopicSnapshot, Error>) -> Void) {
        performTopic({ topics, session in
            let accounts = try session.store.accounts.accounts().filter { !$0.removed }
            return topics.snapshot(accounts: accounts)
        }, completion: completion)
    }

    func setTopicRoute(_ route: MagpieTopicRoute?, automaticallyOrganize: Bool,
                       completion: @escaping (Result<Void, Error>) -> Void) {
        performTopic({ topics, _ in try topics.configure(route, automaticallyOrganize: automaticallyOrganize) }, completion: completion)
    }

    func organizationScope(accountID: String, includeSuggestions: Bool = true, completion: @escaping (Result<DesktopOrganizationScope, Error>) -> Void) {
        performTopic({ topics, _ in
            try topics.preview(accountID: accountID, includeSuggestions: includeSuggestions)
        }, completion: completion)
    }

    func organizationFolders(accountID: String, completion: @escaping (Result<[ArchiveOrganizationFolder], Error>) -> Void) {
        performTopic({ _, session in
            try session.withArchiveOrganizer(accountID: accountID) { try $0.folders() }
        }, completion: completion)
    }

    func createOrganizationFolder(accountID: String, parent: ArchiveOrganizationFolder, name: String,
                                  completion: @escaping (Result<ArchiveOrganizationFolder, Error>) -> Void) {
        performTopic({ _, session in
            try session.withArchiveOrganizer(accountID: accountID) { try $0.createFolder(named: name, in: parent) }
        }, completion: completion)
    }

    func saveOrganizationSuggestions(accountID: String, suggestions: [(ArchiveOrganizationFile, ArchiveTopicSuggestion)]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            performTopic({ topics, _ in try topics.saveManual(accountID: accountID, suggestions: suggestions) }) {
                continuation.resume(with: $0)
            }
        }
    }

    func applyOrganization(accountID: String, moves: [ArchiveOrganizationMove],
                           completion: @escaping (Result<ArchiveOrganizationResult, Error>) -> Void) {
        performTopic({ topics, _ in try topics.apply(accountID: accountID, moves: moves) }, completion: completion)
    }

    func organizationRules(accountID: String, includeFolders: Bool = false,
                           completion: @escaping (Result<DesktopOrganizationRules, Error>) -> Void) {
        performTopic({ topics, _ in try topics.rules(accountID: accountID, includeFolders: includeFolders) }, completion: completion)
    }

    func saveOrganizationRule(_ rule: ArchiveOrganizationRule, validateFolder: Bool = true,
                              completion: @escaping (Result<Void, Error>) -> Void) {
        performTopic({ topics, _ in try topics.saveRule(rule, validateFolder: validateFolder) }, completion: completion)
    }

    func removeOrganizationRule(_ rule: ArchiveOrganizationRule, completion: @escaping (Result<Void, Error>) -> Void) {
        performTopic({ topics, _ in try topics.removeRule(id: rule.id, accountID: rule.accountID) }, completion: completion)
    }

    private func performTopic<T>(_ action: @escaping (DesktopTopics, ApplicationSession) throws -> T,
                                 completion: @escaping (Result<T, Error>) -> Void) {
        queue.async {
            let result = Result {
                guard let topics = self.topics, let session = self.session else { throw SyncError.message("请等待同步服务启动。") }
                return try action(topics, session)
            }
            DispatchQueue.main.async { completion(result) }
        }
    }
}

fileprivate final class DesktopController: NSObject, NSApplicationDelegate, NSWindowDelegate, NSPopoverDelegate {
    fileprivate static let defaultSettingsSize = NSSize(width: 960, height: 620)
    private static let minimumSettingsSize = NSSize(width: 880, height: 600)

    private enum SettingsPage: Int, CaseIterable {
        case accounts, organization, general

        var title: String {
            switch self {
            case .accounts: "账号与文件"
            case .organization: "文件整理"
            case .general: "通用"
            }
        }

        var symbol: String {
            switch self {
            case .accounts: "person.crop.circle"
            case .organization: "folder"
            case .general: "gearshape.fill"
            }
        }
    }

    private let worker: DesktopWorker
    private let topicSettings: TopicSettings
    private let ruleEditor: ArchiveRuleEditor
    private let organizationMode = NSSegmentedControl(labels: ["自动整理", "手动整理"], trackingMode: .selectOne, target: nil, action: nil)
    private var automaticOrganization: NSStackView!
    private var rulesView: ArchiveRulesView!
    private let makeBookmark: (URL) throws -> Data
    private let resolveBookmark: (Data) throws -> DirectoryLease
    private var statusItem: NSStatusItem!
    private let menuStatus = NSMenuItem(title: "等待检查", action: nil, keyEquivalent: "")
    private let menuProblem = NSMenuItem(title: "查看同步问题", action: #selector(showSyncProblem(_:)), keyEquivalent: "")
    fileprivate var window: NSWindow!
    private let status = NSTextField(labelWithString: "等待检查")
    private let statusDot = NSImageView()
    private var accountStatus: NSStackView!
    private let rootLabel = NSTextField(wrappingLabelWithString: "尚未选择文件夹")
    private let rootFeedback = NSTextField(wrappingLabelWithString: "")
    private var rootSelectionError: String?
    private let accountPicker = NSPopUpButton()
    private let accountInfo = NSTextField(wrappingLabelWithString: "添加账号后，只同步之后收到的新文件。")
    fileprivate let syncSwitch = NSSwitch()
    private let more = NSPopUpButton(frame: .zero, pullsDown: true)
    private var managedAccountGroup: NSView!
    private var setupGroup: NSView!
    private var syncSection: NSView!
    private var historicalArchiveButton: NSButton!
    private var folderSection: NSView!
    private var storageSection: NSView!
    private var allowWeChat: NSButton!
    private var reauthorizeWeChat: NSButton!
    private var addAccountButton: NSButton!
    private let addPopover = NSPopover()
    private let addList = NSStackView()
    private let addScroll = NSScrollView()
    private let addHint = NSTextField(wrappingLabelWithString: "")
    private let addFeedback = NSTextField(wrappingLabelWithString: "")
    private var addBody: NSStackView!
    private var addScrollHeight: NSLayoutConstraint!
    private var allowAddAccess: NSButton!
    private var returningFromAddAuthorization = false
    private var addEscapeMonitor: Any?
    private let setupHint = NSTextField(wrappingLabelWithString: "")
    private let setupFeedback = NSTextField(wrappingLabelWithString: "")
    private let draftPath = NSTextField(labelWithString: "")
    private var draftDestination: NSView!
    private var chooseDraftDestination: NSButton!
    private var startSync: NSButton!
    private var cancelSetup: NSButton!
    private let candidateList = NSStackView()
    private var candidateButtons: [NSButton] = []
    private var visibleCandidates: [DiscoveredAccount] = []
    private var candidateButtonsAddDirectly = false
    private var addingAccount = false
    private var parentGrant: DirectoryLease?
    private var discoveredAccounts: [DiscoveredAccount] = []
    private var draftAccount: DiscoveredAccount?
    private var draftRoot: DirectoryLease?
    private var setupError: String?
    private var accountPage: NSStackView!
    private var organizationPage: NSStackView!
    private var generalPage: NSStackView!
    private var navigation: [SettingsPage: NSButton] = [:]
    private var selectedPage = SettingsPage.accounts
    private let pageTitle = NSTextField(labelWithString: "账号与文件")
    private var pageScroll: NSScrollView!
    private let login = NSSwitch()
    private let loginStatus = NSTextField(labelWithString: "")
    private var actionButtons: [NSButton] = []
    private var snapshot: ApplicationSnapshot?
    private var historicalWindow: HistoricalArchiveWindow?
    private var organizationWindow: ManualOrganizationWindow?
    private var archiveRestoreWindow: ArchiveRestoreWindow?
    private var busy = false
    private var selectedID: String?
    private var terminating = false
    private var receivedInitialState = false
    private var hasShownSettings = false
    private var stateUnavailable = true
    private var stateError: String?
    #if DESKTOP_TESTING
    fileprivate var manualPreviewOnly = false
    #endif

    fileprivate init(worker: DesktopWorker = DesktopWorker(), makeBookmark: @escaping (URL) throws -> Data = newBookmark,
                     resolveBookmark: @escaping (Data) throws -> DirectoryLease = bookmarkScope,
                     readTopicModels: TopicSettings.ReadModels? = nil,
                     draftGenerator: ArchiveRuleEditor.DraftGenerator? = nil) {
        self.worker = worker
        topicSettings = TopicSettings(worker: worker, readModels: readTopicModels)
        ruleEditor = ArchiveRuleEditor(worker: worker, generator: draftGenerator)
        self.makeBookmark = makeBookmark
        self.resolveBookmark = resolveBookmark
        super.init()
    }

    deinit {
        if let addEscapeMonitor { NSEvent.removeMonitor(addEscapeMonitor) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DESKTOP_TESTING
        if manualPreviewOnly { return }
        #endif
        NSApp.setActivationPolicy(.accessory)
        makeMenu(); makeWindow()
        worker.update = { [weak self] value, error in
            guard let self, !self.terminating else { return }
            self.render(value, error: error)
            if !self.receivedInitialState {
                self.receivedInitialState = true
                if value?.root == nil || value?.accounts.isEmpty == true || error != nil { self.showSettings(nil) }
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector:#selector(wokeUp(_:)), name:NSWorkspace.didWakeNotification, object:nil)
        worker.start()
    }

    @objc private func wokeUp(_ note: Notification) { worker.wake() }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showSettings(nil); return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func windowWillClose(_ notification: Notification) {
        if addPopover.isShown { addPopover.close() }
        topicSettings.cancelLoading()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        #if DESKTOP_TESTING
        if manualPreviewOnly {
            NSApp.stop(nil)
            if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) { NSApp.postEvent(event, atStart: true) }
            return .terminateCancel // Return to the fixture so its temporary directory is removed.
        }
        #endif
        guard !terminating else { return .terminateLater }
        terminating = true; updateSyncStatus()
        worker.stop { NSApp.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }

    fileprivate func makeMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let icon = Bundle.main.url(forResource: "MenuBarIcon", withExtension: "pdf").flatMap { NSImage(contentsOf: $0) }
            ?? NSImage(systemSymbolName: "tray.and.arrow.down", accessibilityDescription: nil)
        icon?.isTemplate = true
        icon?.accessibilityDescription = "微信文件同步"
        statusItem.button?.image = icon
        let menu = NSMenu()
        menu.autoenablesItems = false
        menuStatus.isEnabled = false; menu.addItem(menuStatus)
        menuProblem.target = self; menuProblem.isHidden = true; menu.addItem(menuProblem)
        menu.addItem(.separator())
        menu.addItem(withTitle: "设置", action: #selector(showSettings(_:)), keyEquivalent: ",").target = self
        menu.addItem(withTitle: "手动整理…", action: #selector(showManualOrganization(_:)), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出", action: #selector(quit(_:)), keyEquivalent: "q").target = self
        statusItem.menu = menu
        let main = NSMenu(), app = NSMenu(), item = NSMenuItem()
        item.submenu = app; main.addItem(item)
        app.addItem(withTitle: "设置", action: #selector(showSettings(_:)), keyEquivalent: ",").target = self
        app.addItem(withTitle: "退出微信文件同步", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let edit = NSMenu(), editItem = NSMenuItem(title: "编辑", action: nil, keyEquivalent: "")
        for (name, action, key) in [("剪切", #selector(NSText.cut(_:)), "x"), ("复制", #selector(NSText.copy(_:)), "c"), ("粘贴", #selector(NSText.paste(_:)), "v"), ("全选", #selector(NSText.selectAll(_:)), "a")] {
            edit.addItem(withTitle: name, action: action, keyEquivalent: key)
        }
        editItem.submenu = edit; main.addItem(editItem); NSApp.mainMenu = main
    }

    @objc private func showManualOrganization(_ sender: Any?) {
        organizationMode.selectedSegment = 1
        showPage(.organization)
        showSettings(nil)
    }

    @objc private func changeOrganizationMode(_ sender: Any?) {
        let manual = organizationMode.selectedSegment == 1
        automaticOrganization.isHidden = manual
        organizationWindow?.view.isHidden = !manual
        pageScroll.contentView.scroll(to: .zero)
        refreshTopicSettings()
    }

    private func button(_ title: String, _ action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .roundRect; button.controlSize = .small; button.font = .systemFont(ofSize: 12)
        button.setContentHuggingPriority(.required, for: .horizontal)
        switch action {
        case #selector(pauseAccount(_:)): button.toolTip = "暂停期间的新文件会在重新开启后补同步。"
        case #selector(removeAccount(_:)): button.toolTip = "停止同步和文件位置更新，保留文件，不删除微信账号。"
        case #selector(authorizeRoot(_:)): button.toolTip = "选择保存文件的位置；已有账号时只能重新选择原文件夹以恢复访问。"
        case #selector(addAccount(_:)): button.toolTip = "查看还可以添加哪些微信账号。"
        default: break
        }
        actionButtons.append(button); return button
    }

    private func row(_ views: NSView...) -> NSStackView {
        let row = NSStackView(views: views); row.orientation = .horizontal; row.spacing = 8; row.alignment = .centerY; row.distribution = .fill; return row
    }

    private func column(_ views: [NSView], spacing: CGFloat = 12) -> NSStackView {
        let stack = NSStackView(views: views); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = spacing
        return stack
    }

    private func spacer() -> NSView {
        let view = NSView(); view.setContentHuggingPriority(.defaultLow, for: .horizontal); return view
    }

    private func group(_ rows: [NSView]) -> NSView {
        let box = SettingsSurface(.group)
        let stack = column([], spacing: 0); stack.translatesAutoresizingMaskIntoConstraints = false
        for (index, view) in rows.enumerated() {
            if index > 0 {
                let separator = NSBox(); separator.boxType = .separator
                separator.heightAnchor.constraint(equalToConstant: 1).isActive = true
                stack.addArrangedSubview(separator)
                separator.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
            let inset = NSView(); view.translatesAutoresizingMaskIntoConstraints = false; inset.addSubview(view)
            stack.addArrangedSubview(inset)
            NSLayoutConstraint.activate([inset.widthAnchor.constraint(equalTo: stack.widthAnchor),
                view.leadingAnchor.constraint(equalTo: inset.leadingAnchor), view.trailingAnchor.constraint(equalTo: inset.trailingAnchor),
                view.topAnchor.constraint(equalTo: inset.topAnchor, constant: 13), view.bottomAnchor.constraint(equalTo: inset.bottomAnchor, constant: -13),
                inset.heightAnchor.constraint(greaterThanOrEqualToConstant: 52)])
        }
        box.addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: box.topAnchor), stack.bottomAnchor.constraint(equalTo: box.bottomAnchor)])
        return box
    }

    private func section(_ title: String, _ content: NSView, note: String? = nil, trailing: NSView? = nil) -> NSStackView {
        let heading = NSTextField(labelWithString: title); heading.font = .systemFont(ofSize: 12, weight: .semibold)
        heading.textColor = .secondaryLabelColor
        let header: NSView = trailing.map { row(heading, spacer(), $0) } ?? heading
        let stack = column([header, content], spacing: 10)
        if trailing != nil { header.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        content.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        if let note {
            let label = NSTextField(wrappingLabelWithString: note); label.font = .systemFont(ofSize: 11)
            label.textColor = .secondaryLabelColor; stack.addArrangedSubview(label)
            label.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return stack
    }

    private func settingRow(_ title: String, detail: String? = nil, control: NSView) -> NSStackView {
        let label = NSTextField(labelWithString: title); label.font = .systemFont(ofSize: 13)
        var labels: [NSView] = [label]
        if let detail {
            let hint = NSTextField(wrappingLabelWithString: detail); hint.font = .systemFont(ofSize: 11)
            hint.textColor = .secondaryLabelColor; labels.append(hint)
        }
        let text = column(labels, spacing: 3)
        if let toggle = control as? NSSwitch { toggle.controlSize = .small; toggle.setAccessibilityLabel(title) }
        control.setContentHuggingPriority(.required, for: .horizontal)
        control.setContentCompressionResistancePriority(.required, for: .horizontal)
        return row(text, spacer(), control)
    }

    private func makeAddPopover() {
        let width: CGFloat = 360
        let board = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 100))
        let title = NSTextField(labelWithString: "添加微信账号")
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        for hint in [addHint, addFeedback] {
            hint.font = .systemFont(ofSize: 12)
            hint.textColor = .secondaryLabelColor
            hint.preferredMaxLayoutWidth = width - 32
        }
        allowAddAccess = button("允许访问微信文件夹…", #selector(allowWeChatAccess(_:)))
        addList.orientation = .vertical; addList.alignment = .leading; addList.spacing = 8
        addList.translatesAutoresizingMaskIntoConstraints = false
        let document = SettingsDocument()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(addList)
        addScroll.documentView = document
        addScroll.drawsBackground = false; addScroll.hasVerticalScroller = true; addScroll.autohidesScrollers = true
        addScroll.borderType = .noBorder
        addScrollHeight = addScroll.heightAnchor.constraint(equalToConstant: 0)
        addBody = column([title, addHint, addFeedback, allowAddAccess, addScroll], spacing: 10)
        addBody.translatesAutoresizingMaskIntoConstraints = false
        board.addSubview(addBody)
        NSLayoutConstraint.activate([addBody.leadingAnchor.constraint(equalTo: board.leadingAnchor, constant: 16),
            addBody.trailingAnchor.constraint(equalTo: board.trailingAnchor, constant: -16),
            addBody.topAnchor.constraint(equalTo: board.topAnchor, constant: 16),
            addScroll.widthAnchor.constraint(equalTo: addBody.widthAnchor), addScrollHeight,
            addHint.widthAnchor.constraint(equalTo: addBody.widthAnchor),
            addFeedback.widthAnchor.constraint(equalTo: addBody.widthAnchor),
            document.widthAnchor.constraint(equalTo: addScroll.contentView.widthAnchor),
            addList.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            addList.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -4),
            addList.topAnchor.constraint(equalTo: document.topAnchor),
            addList.bottomAnchor.constraint(equalTo: document.bottomAnchor)])
        let content = NSViewController(); content.view = board
        addPopover.contentViewController = content
        addPopover.contentSize = board.frame.size
        addPopover.behavior = .transient; addPopover.delegate = self
        addPopover.animates = false
    }

    fileprivate func makeWindow() {
        window = NSWindow(contentRect: NSRect(origin: .zero, size: Self.defaultSettingsSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.minSize = Self.minimumSettingsSize
        window.title = "微信文件同步 · 设置"; window.titleVisibility = .hidden; window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false; window.delegate = self; window.center()
        window.backgroundColor = .textBackgroundColor
        status.font = .systemFont(ofSize: 11); status.textColor = .secondaryLabelColor
        statusDot.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)
        statusDot.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 7, weight: .regular)
        statusDot.setAccessibilityElement(false)
        accountStatus = row(statusDot, status); accountStatus.spacing = 6
        for label in [rootLabel, accountInfo, draftPath] {
            label.isSelectable = true; label.font = .systemFont(ofSize: 11); label.textColor = .secondaryLabelColor
            label.maximumNumberOfLines = 1; label.lineBreakMode = .byTruncatingMiddle
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        accountPicker.target = self; accountPicker.action = #selector(selectAccount(_:))
        accountPicker.controlSize = .small; accountPicker.font = .systemFont(ofSize: 12)
        accountPicker.widthAnchor.constraint(equalToConstant: 260).isActive = true
        syncSwitch.target = self; syncSwitch.action = #selector(pauseAccount(_:))
        syncSwitch.toolTip = "暂停期间的新文件会在重新开启后补同步。"
        login.target = self; login.action = #selector(toggleLogin(_:))
        loginStatus.font = .systemFont(ofSize: 11); loginStatus.textColor = .secondaryLabelColor
        more.bezelStyle = .roundRect; more.controlSize = .small; more.font = .systemFont(ofSize: 12)
        more.addItem(withTitle: "更多操作")
        for (title, action) in [(ArchiveRestoreWindow.menuTitle, #selector(restoreArchive(_:))), ("恢复管理此账号…", #selector(authorizeAccount(_:))), ("停止管理此账号…", #selector(removeAccount(_:)))] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: ""); item.target = self; more.menu?.addItem(item)
        }
        more.menu?.autoenablesItems = false
        addAccountButton = button("添加账号", #selector(addAccount(_:)))
        makeAddPopover()
        reauthorizeWeChat = button("重新允许访问…", #selector(authorizeAccount(_:)))
        managedAccountGroup = group([settingRow("当前账号", control: accountPicker),
            row(addAccountButton, reauthorizeWeChat, more, spacer())])
        allowWeChat = button("允许访问微信文件夹…", #selector(allowWeChatAccess(_:)))
        chooseDraftDestination = button("选择保存位置…", #selector(chooseSetupRoot(_:)))
        startSync = button("开始同步", #selector(startFirstSync(_:)))
        startSync.bezelStyle = .rounded
        cancelSetup = button("取消设置", #selector(cancelAccountSetup(_:)))
        candidateList.orientation = .vertical
        candidateList.alignment = .leading
        candidateList.spacing = 8
        setupHint.font = .systemFont(ofSize: 11)
        setupHint.textColor = .secondaryLabelColor
        let draftLocation = column([NSTextField(labelWithString: "文件保存位置"), draftPath], spacing: 4)
        draftPath.widthAnchor.constraint(equalTo: draftLocation.widthAnchor).isActive = true
        draftDestination = row(draftLocation, spacer(), chooseDraftDestination)
        let setupBody = column([setupHint, allowWeChat, candidateList, draftDestination,
            row(startSync, cancelSetup, spacer())], spacing: 12)
        for view in [setupHint, candidateList, draftDestination!] as [NSView] {
            view.widthAnchor.constraint(equalTo: setupBody.widthAnchor).isActive = true
        }
        setupGroup = group([setupBody])
        setupFeedback.font = .systemFont(ofSize: 12)
        setupFeedback.textColor = .secondaryLabelColor
        setupFeedback.maximumNumberOfLines = 2
        let accountGroups = column([managedAccountGroup, setupGroup, setupFeedback], spacing: 12)
        managedAccountGroup.widthAnchor.constraint(equalTo: accountGroups.widthAnchor).isActive = true
        setupGroup.widthAnchor.constraint(equalTo: accountGroups.widthAnchor).isActive = true
        setupFeedback.widthAnchor.constraint(equalTo: accountGroups.widthAnchor).isActive = true
        historicalArchiveButton = button("选择范围…", #selector(openHistoricalArchive(_:)))
        let syncGroup = group([
            settingRow("同步新文件", detail: "仅同步月份目录下的微信文件和无来源标记的文件，跳过子目录。", control: syncSwitch),
            settingRow("历史补归档", control: historicalArchiveButton)
        ])
        let folderTitle = NSTextField(labelWithString: "账号文件夹"); folderTitle.font = .systemFont(ofSize: 13)
        let folderContent = column([folderTitle, accountInfo], spacing: 5)
        accountInfo.widthAnchor.constraint(equalTo: folderContent.widthAnchor).isActive = true
        let folderGroup = group([folderContent, row(button("在 Finder 中打开", #selector(openAccountFolder(_:))), spacer())])
        syncSection = section("文件同步", syncGroup)
        folderSection = section("文件位置", folderGroup, note: "归档与微信共享内容和权限。同卷改名或移动不影响微信打开，删除一侧不影响另一侧。独立编辑请另存一份。")
        accountPage = column([section("微信账号", accountGroups, trailing: accountStatus), syncSection, folderSection], spacing: 28)
        let rootTitle = NSTextField(labelWithString: "文件保存位置"); rootTitle.font = .systemFont(ofSize: 13)
        rootFeedback.font = .systemFont(ofSize: 12)
        rootFeedback.textColor = .secondaryLabelColor
        rootFeedback.isHidden = true
        let rootContent = column([rootTitle, rootLabel, rootFeedback], spacing: 5)
        for label in [rootLabel, rootFeedback] {
            label.widthAnchor.constraint(equalTo: rootContent.widthAnchor).isActive = true
        }
        let rootGroup = group([rootContent,
            row(button("选择保存文件夹…", #selector(authorizeRoot(_:))), button("在 Finder 中打开", #selector(openRoot(_:))), spacer()),
            settingRow("归档排除",
                       control: button("编辑…", #selector(editArchiveExclusions(_:))))])
        let loginText = column([NSTextField(labelWithString: "登录时启动"), loginStatus], spacing: 3)
        login.controlSize = .small; login.setAccessibilityLabel("登录时启动")
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "开发版"
        let versionLabel = NSTextField(labelWithString: version); versionLabel.font = .systemFont(ofSize: 12); versionLabel.textColor = .secondaryLabelColor
        storageSection = section("存储", rootGroup, note: "不同账号分别保存。微信文件夹和保存位置需要位于同一磁盘卷。")
        generalPage = column([storageSection,
            section("启动", group([row(loginText, spacer(), login)])),
            section("关于", group([settingRow("微信文件同步", detail: "为微信新文件创建归档硬链接。", control: versionLabel)]))], spacing: 28)
        let modelControls = row(topicSettings.model, topicSettings.refresh, topicSettings.disconnect)
        let modelRow = settingRow("Codex 模型", control: modelControls)
        let modelGroup = column([modelRow, topicSettings.feedback], spacing: 6)
        for view in modelGroup.arrangedSubviews { view.widthAnchor.constraint(equalTo: modelGroup.widthAnchor).isActive = true }
        rulesView = ArchiveRulesView(worker: worker, editor: ruleEditor)
        organizationMode.target = self
        organizationMode.action = #selector(changeOrganizationMode(_:))
        organizationMode.selectedSegment = 0
        let modeRow = row(organizationMode, spacer())
        organizationWindow = ManualOrganizationWindow(worker: worker, ruleEditor: ruleEditor)
        let manualPage = organizationWindow!.view
        manualPage.isHidden = true
        automaticOrganization = column([
            section("整理规则", rulesView, note: "新归档只在命中一条已启用规则时移动。"),
            section("规则草稿模型", group([modelGroup]), note: "生成草稿时，规则描述和候选文件夹名称通过 Magpie 发送给所选模型。")
        ], spacing: 22)
        for view in automaticOrganization.arrangedSubviews {
            view.widthAnchor.constraint(equalTo: automaticOrganization.widthAnchor).isActive = true
        }
        organizationPage = column([modeRow, automaticOrganization, manualPage], spacing: 18)
        let side = SettingsSurface(.sidebar)
        let sideStack = column([], spacing: 6); sideStack.translatesAutoresizingMaskIntoConstraints = false
        for page in SettingsPage.allCases {
            let button = SettingsNavigationButton(title: page.title, symbol: page.symbol, target: self, action: #selector(changePage(_:)))
            button.tag = page.rawValue; button.heightAnchor.constraint(equalToConstant: 38).isActive = true
            navigation[page] = button; sideStack.addArrangedSubview(button)
            button.widthAnchor.constraint(equalTo: sideStack.widthAnchor).isActive = true
        }
        side.addSubview(sideStack)
        let body = SettingsSurface(.content)
        pageTitle.font = .systemFont(ofSize: 14, weight: .semibold); pageTitle.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(pageTitle)
        let headerLine = NSBox(); headerLine.boxType = .separator; headerLine.translatesAutoresizingMaskIntoConstraints = false; body.addSubview(headerLine)
        pageScroll = NSScrollView(); pageScroll.drawsBackground = false; pageScroll.hasVerticalScroller = true
        pageScroll.autohidesScrollers = true; pageScroll.borderType = .noBorder
        pageScroll.translatesAutoresizingMaskIntoConstraints = false; body.addSubview(pageScroll)
        let document = SettingsDocument(); document.translatesAutoresizingMaskIntoConstraints = false
        pageScroll.documentView = document
        for page in SettingsPage.allCases.map(pageView) {
            page.translatesAutoresizingMaskIntoConstraints = false; document.addSubview(page)
            NSLayoutConstraint.activate([page.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 32),
                page.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -32),
                page.topAnchor.constraint(equalTo: document.topAnchor, constant: 28)])
            for view in page.arrangedSubviews { view.widthAnchor.constraint(equalTo: page.widthAnchor).isActive = true }
        }
        // Only the selected page sets the scrollable height.
        accountPage.identifier = NSUserInterfaceItemIdentifier("accountPage")
        organizationPage.identifier = NSUserInterfaceItemIdentifier("organizationPage")
        generalPage.identifier = NSUserInterfaceItemIdentifier("generalPage")
        let outer = row(side, body); outer.spacing = 0; outer.alignment = .height
        outer.translatesAutoresizingMaskIntoConstraints = false; window.contentView!.addSubview(outer)
        NSLayoutConstraint.activate([outer.leadingAnchor.constraint(equalTo: window.contentView!.leadingAnchor),
            outer.trailingAnchor.constraint(equalTo: window.contentView!.trailingAnchor), outer.topAnchor.constraint(equalTo: window.contentView!.topAnchor),
            outer.bottomAnchor.constraint(equalTo: window.contentView!.bottomAnchor),
            window.contentView!.widthAnchor.constraint(greaterThanOrEqualToConstant: Self.minimumSettingsSize.width),
            window.contentView!.heightAnchor.constraint(greaterThanOrEqualToConstant: Self.minimumSettingsSize.height), side.widthAnchor.constraint(equalToConstant: 200),
            body.widthAnchor.constraint(equalTo: window.contentView!.widthAnchor, constant: -200),
            sideStack.leadingAnchor.constraint(equalTo: side.leadingAnchor, constant: 10), sideStack.trailingAnchor.constraint(equalTo: side.trailingAnchor, constant: -10),
            sideStack.topAnchor.constraint(equalTo: side.topAnchor, constant: 58),
            pageTitle.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 32), pageTitle.topAnchor.constraint(equalTo: body.topAnchor, constant: 18),
            headerLine.leadingAnchor.constraint(equalTo: body.leadingAnchor), headerLine.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            headerLine.topAnchor.constraint(equalTo: body.topAnchor, constant: 53), headerLine.heightAnchor.constraint(equalToConstant: 1),
            pageScroll.topAnchor.constraint(equalTo: headerLine.bottomAnchor), pageScroll.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            pageScroll.trailingAnchor.constraint(equalTo: body.trailingAnchor), pageScroll.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            document.widthAnchor.constraint(equalTo: pageScroll.contentView.widthAnchor)])
        let manualHeight = manualPage.heightAnchor.constraint(equalTo: pageScroll.contentView.heightAnchor, constant: -100)
        manualHeight.priority = .defaultHigh
        manualHeight.isActive = true
        showPage(.accounts); refreshLogin()
    }

    private var pageHeight: NSLayoutConstraint?
    private func pageView(_ page: SettingsPage) -> NSStackView {
        switch page {
        case .accounts: accountPage
        case .organization: organizationPage
        case .general: generalPage
        }
    }

    private func showPage(_ selection: SettingsPage) {
        if selection != .accounts && addPopover.isShown { addPopover.close() }
        selectedPage = selection
        pageTitle.stringValue = selection.title
        pageHeight?.isActive = false
        let page = pageView(selection)
        pageHeight = page.bottomAnchor.constraint(equalTo: page.superview!.bottomAnchor, constant: -24)
        pageHeight?.isActive = true
        for tab in SettingsPage.allCases { pageView(tab).isHidden = tab != selection }
        for (tab, button) in navigation { button.state = tab == selection ? .on : .off }
        pageScroll.contentView.scroll(to: .zero)
        if selection == .organization { changeOrganizationMode(nil) }
    }

    private func refreshTopicSettings() {
        #if DESKTOP_TESTING
        guard !manualPreviewOnly else { return }
        #endif
        guard selectedPage == .organization && window.isVisible else { return }
        if organizationMode.selectedSegment == 1 {
            organizationWindow?.open(accountID: selectedID)
        } else {
            topicSettings.load()
            rulesView.load(preferredAccount: selectedID)
        }
    }

    @objc private func changePage(_ sender: NSButton) {
        if let page = SettingsPage(rawValue: sender.tag) { showPage(page) }
    }

    fileprivate var account: Account? { snapshot?.accounts.first { $0.id == selectedID } }

    fileprivate func render(_ value: ApplicationSnapshot?, error: String?) {
        if let value { snapshot = value; stateUnavailable = false; stateError = error }
        else if let error { stateUnavailable = true; stateError = error }
        updateSyncStatus()
        rootLabel.stringValue = snapshot?.root?.path ?? "请选择用于保存微信文件的文件夹"
        rootLabel.toolTip = snapshot?.root.map { "\($0.path)\n程序只在这个文件夹内查找改名或移动后的文件。" }
        let rootIssue = rootSelectionError ?? (savingLocationUnavailable ? "无法访问保存位置，请重新选择原文件夹。" : nil)
        rootFeedback.stringValue = rootIssue ?? ""
        rootFeedback.toolTip = rootSelectionError ?? (savingLocationUnavailable ? snapshot?.message : nil)
        rootFeedback.isHidden = rootIssue == nil
        let previous = selectedID
        let accounts = snapshot?.accounts ?? []
        let titles = accounts.map { account in
            let name = WeChatDirectories.displayName(source: account.sourceURL)
            if account.removed { return name + "（已停止管理）" }
            if !stateUnavailable && snapshot?.accountIssues[account.id] != nil { return name + "（需要处理）" }
            return name
        }
        let menuChanged = accountPicker.itemArray.count != accounts.count || zip(accountPicker.itemArray, accounts).contains {
            $0.0.representedObject as? String != $0.1.id
        }
        // Periodic status updates must not replace a menu while the user is selecting an account.
        if menuChanged {
            accountPicker.removeAllItems()
            for (account, title) in zip(accounts, titles) {
                accountPicker.addItem(withTitle: title)
                accountPicker.lastItem?.representedObject = account.id
            }
            if let previous, let index = accounts.firstIndex(where: { $0.id == previous }) { accountPicker.selectItem(at: index) }
        } else {
            for (item, title) in zip(accountPicker.itemArray, titles) where item.title != title { item.title = title }
        }
        selectedID = accountPicker.selectedItem?.representedObject as? String
        updateAccount()
        for button in actionButtons {
            button.isEnabled = !busy && snapshot != nil && !stateUnavailable && !terminating
            let action = button.action
            if action == #selector(openAccountFolder(_:)) { button.isEnabled = button.isEnabled && account != nil && account?.removed == false }
            if action == #selector(openRoot(_:)) { button.isEnabled = button.isEnabled && !savingLocationUnavailable && snapshot?.root != nil }
            if action == #selector(authorizeRoot(_:)) {
                button.title = snapshot?.root == nil ? "选择保存文件夹…" : snapshot?.canChooseRoot == true ? "更改保存位置…" : "重新选择保存文件夹…"
            }
        }
        let editable = !busy && !stateUnavailable && !terminating && snapshot != nil
        accountPicker.isEnabled = editable && !accounts.isEmpty
        syncSwitch.isEnabled = editable && account != nil && account?.removed == false
        let hasUnfinishedBatch = snapshot?.historicalArchive.map { $0.state != .completed } == true
        historicalArchiveButton.title = hasUnfinishedBatch ? "查看进度…" : "选择范围…"
        historicalArchiveButton.isEnabled = editable && snapshot?.root != nil && (account?.removed == false || hasUnfinishedBatch)
        more.isEnabled = editable && account != nil
        for item in more.menu?.items.dropFirst() ?? [] {
            item.isEnabled = editable && account != nil
            if item.action == #selector(authorizeAccount(_:)) {
                item.isHidden = account?.removed != true
            } else {
                item.isEnabled = item.isEnabled && account?.removed == false
                if item.action == #selector(restoreArchive(_:)) { item.isEnabled = item.isEnabled && !(snapshot?.restorableArchives[account?.id ?? ""] ?? []).isEmpty }
            }
        }
        login.isEnabled = !busy && !stateUnavailable && !terminating
        renderAccountSetup(accounts: accounts, editable: editable)
        historicalWindow?.update(snapshot, error: stateUnavailable ? stateError ?? "状态暂不可用" : nil)
    }

    private var savingLocationUnavailable: Bool {
        !stateUnavailable && snapshot?.syncStatus == .savingLocationUnavailable
    }

    private func updateSyncStatus() {
        let syncStatus = snapshot?.syncStatus ?? .waiting
        var color = NSColor.tertiaryLabelColor
        var hasProblem = false
        if terminating { status.stringValue = "正在结束当前操作…" }
        else if busy { status.stringValue = "正在处理…" }
        else if stateError == ApplicationSession.databaseBusyMessage { status.stringValue = "正在重试" }
        else if stateError != nil && !savingLocationUnavailable {
            status.stringValue = "需要处理"; hasProblem = true
        } else {
            switch syncStatus {
            case .waiting:
                let configured = snapshot?.root != nil && snapshot?.accounts.contains { !$0.removed } == true
                status.stringValue = snapshot == nil || configured ? "等待检查" : "等待设置"
            case .idle: status.stringValue = "等待新文件"; color = .systemGreen
            case .processing: status.stringValue = "正在处理新文件"
            case .paused: status.stringValue = "新文件同步已暂停"
            case .retrying: status.stringValue = "正在重试"
            case .needsAttention:
                let count = snapshot?.accountIssues.count ?? 0
                status.stringValue = count == 0 ? "需要处理" : "\(count) 个账号需要处理"
                hasProblem = true
            case .savingLocationUnavailable:
                status.stringValue = "无法访问保存位置"; hasProblem = true
            }
        }
        if hasProblem { color = .systemOrange }
        statusDot.contentTintColor = color
        status.toolTip = stateError ?? snapshot?.message
        if menuStatus.title != status.stringValue { menuStatus.title = status.stringValue }
        menuProblem.isHidden = !hasProblem
        statusItem.button?.toolTip = status.toolTip ?? status.stringValue
    }

    private func renderAccountSetup(accounts: [Account], editable: Bool) {
        let firstSetup = accounts.isEmpty
        managedAccountGroup.isHidden = firstSetup
        syncSection.isHidden = firstSetup
        folderSection.isHidden = firstSetup
        storageSection.isHidden = snapshot?.root == nil
        setupGroup.isHidden = !firstSetup
        reauthorizeWeChat.isHidden = stateUnavailable || (account.map { snapshot?.unavailableSources.contains($0.id) != true || $0.removed } ?? true)
        let accountIssue = account.flatMap { snapshot?.accountIssues[$0.id] }
        let generalIssue: String?
        if case .retrying? = snapshot?.syncStatus {
            generalIssue = snapshot?.message
        } else if case .needsAttention? = snapshot?.syncStatus, snapshot?.accountIssues.isEmpty == true {
            generalIssue = snapshot?.message
        } else { generalIssue = nil }
        let accountDetail = reauthorizeWeChat.isHidden ? accountIssue : "无法访问此账号的微信文件夹。"
        let detail = (!addingAccount ? setupError : nil) ?? (savingLocationUnavailable ? nil : stateError ?? accountDetail ?? generalIssue)
        setupFeedback.stringValue = detail ?? ""
        setupFeedback.toolTip = detail == accountDetail ? accountIssue ?? detail : detail
        setupFeedback.isHidden = detail == nil

        allowWeChat.isHidden = parentGrant != nil || busy
        setupHint.stringValue = parentGrant == nil ? "允许访问微信文件夹后，即可选择要同步的账号。" : "选择要同步的账号。已有文件留在原处。"
        let available = discoveredAccounts.filter { candidate in
            !accounts.contains { $0.source == candidate.source.path || $0.sourceIdentity == candidate.identity }
        }
        if parentGrant != nil && available.isEmpty { setupHint.stringValue = "没有可添加的微信账号。" }
        if busy && parentGrant == nil { setupHint.stringValue = "正在查找微信账号…" }
        let addDirectly = !firstSetup
        if visibleCandidates != available || candidateButtonsAddDirectly != addDirectly {
            visibleCandidates = available
            candidateButtonsAddDirectly = addDirectly
            for view in candidateList.arrangedSubviews + addList.arrangedSubviews { view.removeFromSuperview() }
            let list = addDirectly ? addList : candidateList
            candidateButtons = available.map { candidate in
                let button = NSButton(title: firstSetup ? "选择" : "添加", target: self, action: #selector(chooseCandidate(_:)))
                button.bezelStyle = .roundRect
                button.controlSize = .small
                let name = NSTextField(labelWithString: candidate.name)
                name.lineBreakMode = .byTruncatingMiddle
                name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                name.toolTip = candidate.name
                let candidateRow = row(name, spacer(), button)
                list.addArrangedSubview(candidateRow)
                candidateRow.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
                return button
            }
        }
        for (button, candidate) in zip(candidateButtons, available) {
            let selected = candidate == draftAccount && firstSetup
            button.title = firstSetup ? (selected ? "已选择" : "选择") : "添加"
            button.setAccessibilityLabel("\(button.title) \(candidate.name)")
            button.isEnabled = editable && !selected
        }
        candidateList.isHidden = available.isEmpty || !firstSetup
        let destination = (draftRoot?.url ?? snapshot?.root?.url)?.path
        draftPath.stringValue = destination ?? "尚未选择文件夹"
        draftPath.toolTip = destination
        chooseDraftDestination.title = destination == nil ? "选择保存位置…" : "更改保存位置…"
        chooseDraftDestination.isEnabled = editable && (snapshot?.canChooseRoot == true || snapshot?.root == nil)
        draftDestination.isHidden = !firstSetup || draftAccount == nil
        startSync.isHidden = !firstSetup || draftAccount == nil
        startSync.isEnabled = editable && draftAccount != nil && destination != nil
        cancelSetup.isHidden = parentGrant == nil
        if addingAccount { renderAddPopover(hasCandidates: !available.isEmpty) }
    }

    private func renderAddPopover(hasCandidates: Bool) {
        let loading = busy && parentGrant == nil
        addHint.stringValue = loading ? "正在查找微信账号…" :
            parentGrant == nil ? "允许访问微信文件夹后，可查看可添加的账号。" : "没有可添加的微信账号。"
        addHint.isHidden = hasCandidates
        addFeedback.stringValue = setupError ?? ""
        addFeedback.isHidden = setupError == nil
        allowAddAccess.isHidden = parentGrant != nil || loading
        addScroll.isHidden = !hasCandidates
        addScrollHeight.constant = min(addList.fittingSize.height, 200)
        let size = NSSize(width: 360, height: 32 + addBody.fittingSize.height)
        if addPopover.contentSize != size { addPopover.contentSize = size }
    }

    private func updateAccount() {
        if let account {
            accountInfo.stringValue = (snapshot?.root?.url.appendingPathComponent(account.archiveRelative).path ?? account.archiveRelative)
            accountInfo.toolTip = "可在整个保存位置内查找改名或移动后的文件。\n微信文件夹：\(account.source)"
            accountPicker.toolTip = account.source
            syncSwitch.state = account.intakeEnabled && !account.removed ? .on : .off
        } else {
            accountInfo.stringValue = "先添加微信账号，再选择文件保存位置。"
            accountInfo.toolTip = nil; accountPicker.toolTip = nil; syncSwitch.state = .off
        }
    }

    private func perform<T>(_ action: @escaping (ApplicationSession) throws -> T, then: ((T) -> Void)? = nil,
                            onError: ((String) -> Void)? = nil) {
        guard !busy, !terminating, !stateUnavailable else { return }
        busy = true; render(nil, error: nil)
        worker.perform(action) { [weak self] result in
            guard let self else { return }
            self.busy = false
            guard !self.terminating else { return }
            self.render(nil, error: nil)
            switch result {
            case .success(let value): if !self.stateUnavailable { then?(value) }
            case .failure(let error):
                if let onError { onError(String(describing: error)) }
                else { _ = self.alert("操作未完成", String(describing: error)) }
            }
        }
    }

    private func alert(_ title: String, _ message: String, confirm: String? = nil) -> Bool {
        let alert = NSAlert(); alert.messageText = title; alert.informativeText = message
        alert.addButton(withTitle: confirm ?? "好")
        if confirm != nil { alert.addButton(withTitle: "取消") }
        return alert.runModal() == .alertFirstButtonReturn
    }

    @objc fileprivate func showSettings(_ sender: Any?) {
        window.makeKeyAndOrderFront(nil)
        if !hasShownSettings {
            window.setContentSize(Self.defaultSettingsSize)
            window.center(); hasShownSettings = true
        }
        NSApp.activate(ignoringOtherApps: true); refreshLogin()
        refreshTopicSettings()
    }
    @objc private func quit(_ sender: Any?) { NSApp.terminate(nil) }
    @objc private func selectAccount(_ sender: Any?) {
        let selected = accountPicker.selectedItem?.representedObject as? String
        if selectedID != selected { setupError = nil }
        selectedID = selected
        render(nil, error: nil)
    }

    @objc private func showSyncProblem(_ sender: Any?) {
        guard !menuProblem.isHidden else { return }
        if addPopover.isShown { addPopover.close() }
        if savingLocationUnavailable {
            showPage(.general)
        } else {
            setupError = nil
            if !stateUnavailable && stateError == nil, let snapshot, snapshot.accountIssues[selectedID ?? ""] == nil,
               let item = accountPicker.itemArray.first(where: { item in
                   guard let id = item.representedObject as? String else { return false }
                   return snapshot.accountIssues[id] != nil
               }) {
                accountPicker.select(item)
            }
            selectAccount(nil)
            showPage(.accounts)
        }
        showSettings(nil)
    }

    @objc private func openRoot(_ sender: Any?) {
        guard !stateUnavailable, let root = snapshot?.root else { return }
        do {
            let lease = try securityScope(root)
            defer { withExtendedLifetime(lease) {} }
            NSWorkspace.shared.open(lease.url)
        } catch { _ = alert("无法打开目录", String(describing: error)) }
    }

    private func showDirectorySheet(suggested: @autoclosure () throws -> URL, title: String, message: String,
                                    onDismiss: (() -> Void)? = nil,
                                    onError: ((String) -> Void)? = nil, onSelection: @escaping (URL) throws -> Void) {
        guard !busy, !terminating, !stateUnavailable, window.attachedSheet == nil else { return }
        let reportError = onError ?? { [weak self] in self?.showSetupError($0) }
        do {
            let panel = directoryPanel(try suggested(), title: title, message: message)
            panel.beginSheetModal(for: window) { [weak self] response in
                guard let self, !self.terminating else { return }
                onDismiss?()
                guard response == .OK, let url = panel.url else { return }
                do { try onSelection(url) }
                catch { reportError(String(describing: error)) }
            }
        } catch {
            onDismiss?()
            reportError(String(describing: error))
        }
    }

    private func selectedDirectory(_ url: URL) throws -> DirectoryLease {
        guard url.startAccessingSecurityScopedResource() else { throw SyncError.message("未获得文件夹访问许可") }
        return DirectoryLease(url: url) { url.stopAccessingSecurityScopedResource() }
    }

    private func selectedWeChatDirectory(_ url: URL) throws -> DirectoryLease {
        guard url.lastPathComponent == "xwechat_files" else { throw SyncError.message("请选择 xwechat_files 文件夹。") }
        return try selectedDirectory(url)
    }

    private func showSetupError(_ message: String) {
        setupError = message
        render(nil, error: nil)
    }

    @objc private func authorizeRoot(_ sender: Any?) {
        guard let existing = snapshot?.root else { return }
        let canChoose = snapshot?.canChooseRoot == true
        let showError: (String) -> Void = { [weak self] message in
            self?.rootSelectionError = message
            self?.render(nil, error: nil)
        }
        showDirectorySheet(suggested: existing.url, title: "文件保存位置",
                           message: canChoose ? "请选择用于保存微信新文件的文件夹。" : "请选择原来的保存文件夹，恢复访问权限。",
                           onError: showError) { [weak self] url in
            guard let self else { return }
            let lease = try self.selectedDirectory(url)
            let bookmark = try self.makeBookmark(url)
            self.rootSelectionError = nil
            self.perform({ session in
                defer { withExtendedLifetime(lease) {} }
                try session.change { try AccountManager(repository: $0.accounts).configureRoot(url, bookmark: bookmark) }
            }, onError: showError)
        }
    }

    @objc private func openAccountFolder(_ sender: Any?) {
        guard !stateUnavailable, let account, let root = snapshot?.root else { return }
        do {
            let lease = try securityScope(root)
            defer { withExtendedLifetime(lease) {} }
            let folder = try checkedFile(root.url, relative: account.archiveRelative)
            guard try readFileInfo(folder.path)?.identity == account.archiveIdentity else {
                throw SyncError.message("账号初始文件夹已移动或不存在，请在通用中打开文件保存位置查找。")
            }
            NSWorkspace.shared.open(folder)
        } catch { _ = alert("无法打开账号文件夹", String(describing: error)) }
    }

    @objc private func allowWeChatAccess(_ sender: Any?) {
        requestWeChatAccess(suggested: try expectedWeChatRoot())
    }

    private func requestWeChatAccess(suggested: @autoclosure () throws -> URL) {
        guard !busy, !terminating, !stateUnavailable, window.attachedSheet == nil else { return }
        if addPopover.isShown {
            returningFromAddAuthorization = true
            addPopover.close()
        }
        showDirectorySheet(suggested: try suggested(), title: "允许访问微信文件夹",
                           message: "请选择 xwechat_files 文件夹。",
                           onDismiss: { [weak self] in self?.returnToAddPopover() }) { [weak self] url in
            guard let self else { return }
            guard self.snapshot?.accounts.isEmpty == true || self.addingAccount else { return }
            self.discoverAccounts(using: try self.selectedWeChatDirectory(url))
        }
    }

    @objc private func addAccount(_ sender: Any?) {
        guard !busy, !terminating, !stateUnavailable else { return }
        if addPopover.isShown { addPopover.close(); return }
        addingAccount = true
        discoverAccounts(using: nil)
        showAddPopover()
    }

    private func showAddPopover() {
        addPopover.show(relativeTo: addAccountButton.bounds, of: addAccountButton, preferredEdge: .maxY)
        // The settings window can still have keyboard focus after a sheet is dismissed.
        if addEscapeMonitor == nil {
            addEscapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.addPopover.isShown, event.keyCode == 53 else { return event }
                let popoverWindow = self.addPopover.contentViewController?.view.window
                guard event.window === self.window || event.window === popoverWindow else { return event }
                self.addPopover.close()
                return nil
            }
        }
    }

    private func returnToAddPopover() {
        guard returningFromAddAuthorization else { return }
        returningFromAddAuthorization = false
        if window.isVisible && !accountPage.isHidden { showAddPopover() }
        else { cancelAccountSetup(nil) }
    }

    func popoverWillClose(_ notification: Notification) {
        if let addEscapeMonitor { NSEvent.removeMonitor(addEscapeMonitor); self.addEscapeMonitor = nil }
        if !returningFromAddAuthorization { cancelAccountSetup(nil) }
    }

    private func discoverAccounts(using explicitGrant: DirectoryLease?) {
        setupError = nil
        let resolveBookmark = self.resolveBookmark
        let fromPopover = addingAccount
        perform({ session -> (DirectoryLease?, [DiscoveredAccount]) in
            if let explicitGrant {
                return (explicitGrant, try WeChatDirectories.discover(in: explicitGrant.url))
            }
            // The stored bookmark is only usable once the directory is actually readable.
            for account in try session.store.accounts.accounts() where !account.removed {
                if let bookmark = account.sourceBookmark, let grant = try? resolveBookmark(bookmark),
                   grant.url.lastPathComponent == "xwechat_files",
                   let candidates = try? WeChatDirectories.discover(in: grant.url) {
                    return (grant, candidates)
                }
            }
            return (nil, [])
        }, then: { [weak self] grant, candidates in
            guard let self, !fromPopover || self.addingAccount else { return }
            self.parentGrant = grant
            self.discoveredAccounts = candidates
            self.render(nil, error: nil)
        }, onError: { [weak self] error in
            guard let self, !fromPopover || self.addingAccount else { return }
            self.showSetupError(error)
        })
    }

    @objc private func chooseCandidate(_ sender: NSButton) {
        guard !busy, !terminating, !stateUnavailable,
              let index = candidateButtons.firstIndex(where: { $0 === sender }) else { return }
        let choice = visibleCandidates[index]
        if snapshot?.accounts.isEmpty == true {
            draftAccount = choice
            setupError = nil
            render(nil, error: nil)
        } else {
            finishAdding(choice)
        }
    }

    @objc private func chooseSetupRoot(_ sender: Any?) {
        guard draftAccount != nil else { return }
        showDirectorySheet(suggested: try draftRoot?.url ?? snapshot?.root?.url ?? defaultManagedRoot(),
                           title: "文件保存位置", message: "请选择用于保存微信新文件的文件夹。") { [weak self] url in
            guard let self else { return }
            self.setDraftRoot(try self.selectedDirectory(url))
        }
    }

    private func setDraftRoot(_ lease: DirectoryLease) {
        draftRoot = lease
        setupError = nil
        render(nil, error: nil)
    }

    @objc private func startFirstSync(_ sender: Any?) {
        guard let draftAccount, draftRoot != nil || snapshot?.root != nil else { return }
        finishAdding(draftAccount)
    }

    @objc private func cancelAccountSetup(_ sender: Any?) {
        addingAccount = false
        parentGrant = nil
        discoveredAccounts = []
        draftAccount = nil
        draftRoot = nil
        setupError = nil
        render(nil, error: nil)
    }

    private func finishAdding(_ choice: DiscoveredAccount) {
        guard let parent = parentGrant else { return }
        setupError = nil
        let selectedRoot = draftRoot
        let makeBookmark = self.makeBookmark
        perform({ session -> String in
            defer { withExtendedLifetime((parent, selectedRoot)) {} }
            let sourceBookmark = try makeBookmark(parent.url)
            let destinationBookmark = try selectedRoot.map { try makeBookmark($0.url) }
            var addedID = ""
            try session.change { store in
                let source = try WeChatDirectories.authorizedSource(grant: parent.url, expected: choice.source, identity: choice.identity)
                let manager = AccountManager(repository: store.accounts)
                if let selectedRoot {
                    _ = try initialState(source: source, managedRoot: canonicalDirectory(selectedRoot.url))
                    try manager.configureRoot(selectedRoot.url, bookmark: destinationBookmark)
                }
                let root = try session.savedRootAccess()
                defer { withExtendedLifetime(root) {} }
                addedID = try manager.add(source: source, name: choice.name, bookmark: sourceBookmark).id
            }
            return addedID
        }, then: { [weak self] id in
            guard let self else { return }
            if let index = self.accountPicker.itemArray.firstIndex(where: { $0.representedObject as? String == id }) {
                self.accountPicker.selectItem(at: index)
            }
            if self.addPopover.isShown { self.addPopover.close() }
            else { self.cancelAccountSetup(nil) }
        }, onError: { [weak self] in self?.showSetupError($0) })
    }

    @objc private func pauseAccount(_ sender: Any?) {
        guard let account, !account.removed else { return }
        let paused = syncSwitch.state != .on
        perform { session in try session.change { try AccountManager(repository: $0.accounts).setPaused(account.id, paused: paused) } }
    }

    @objc private func authorizeAccount(_ sender: Any?) {
        guard let account else { return }
        let parent = account.sourceURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        showDirectorySheet(suggested: parent, title: "重新授权微信文件夹",
                           message: "请选择原来的 xwechat_files 文件夹。") { [weak self] url in
            guard let self else { return }
            let source = try self.selectedWeChatDirectory(url)
            let bookmark = try self.makeBookmark(url)
            if account.removed && !self.alert("恢复管理此账号？", "将沿用原记录与文件夹，不重新建立历史基线。", confirm: "恢复管理") { return }
            self.setupError = nil
            self.perform({ session in
                defer { withExtendedLifetime(source) {} }
                try session.change { store in
                    let root = try session.savedRootAccess()
                    defer { withExtendedLifetime(root) {} }
                    let current = try store.accounts.configurationAccount(account.id)
                    let sourceURL = try WeChatDirectories.authorizedSource(grant: source.url, expected: current.sourceURL, identity: current.sourceIdentity)
                    try AccountManager(repository: store.accounts).reauthorize(account.id, source: sourceURL, bookmark: bookmark, restoring: account.removed)
                }
            }, onError: { [weak self] in self?.showSetupError($0) })
        }
    }

    @objc private func removeAccount(_ sender: Any?) {
        guard !busy, !terminating, !stateUnavailable, window.attachedSheet == nil, let account, !account.removed else { return }
        let confirmation = NSAlert()
        confirmation.messageText = "停止管理“\(WeChatDirectories.displayName(source: account.sourceURL))”？"
        confirmation.informativeText = "停止同步和更新链接，保留已同步的文件。"
        let stop = confirmation.addButton(withTitle: "停止管理")
        stop.hasDestructiveAction = true
        stop.keyEquivalent = ""
        confirmation.addButton(withTitle: "取消").keyEquivalent = "\u{1B}"
        confirmation.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.perform { session in try session.change { try $0.accounts.remove(account.id) } }
        }
    }

    @objc private func openHistoricalArchive(_ sender: Any?) {
        guard !stateUnavailable, !terminating, let snapshot else { return }
        if historicalWindow == nil { historicalWindow = HistoricalArchiveWindow(worker: worker) }
        historicalWindow?.open(accountID: account?.id, snapshot: snapshot)
    }

    @objc private func restoreArchive(_ sender: Any?) {
        guard !busy, !terminating, !stateUnavailable, window.attachedSheet == nil,
              let account, !account.removed else { return }
        perform({ try $0.archiveRestoreCandidates(accountID: account.id) }, then: { [weak self] choices in
            guard let self, self.account?.id == account.id, self.window.isVisible, self.window.attachedSheet == nil else { return }
            self.showArchiveRestore(choices, account: account)
        })
    }

    private func showArchiveRestore(_ choices: [ContentEntity], account: Account) {
        guard !choices.isEmpty else {
            let alert = NSAlert()
            alert.messageText = "没有需要重新归档的文件"
            alert.addButton(withTitle: "好")
            alert.beginSheetModal(for: window)
            return
        }
        let picker = ArchiveRestoreWindow(archives: choices, archiveRelative: account.archiveRelative) { [weak self] selected in
            self?.rearchive(selected, accountID: account.id)
        }
        guard let sheet = picker.window else { return }
        archiveRestoreWindow = picker
        window.beginSheet(sheet) { [weak self] _ in self?.archiveRestoreWindow = nil }
    }

    private func rearchive(_ selected: [ContentEntity], accountID: String) {
        perform({ try $0.restoreArchives(selected, accountID: accountID) },
                then: { [weak self] result in self?.showRearchiveResult(result) })
    }

    private func showRearchiveResult(_ result: ArchiveWorker.RestoreResult) {
        let alert = NSAlert()
        alert.messageText = "重新归档结果"
        var summary = "归档可用 \(result.available) 份，未成功 \(result.issues.count) 份。"
        if result.notAttempted > 0 { summary += "未处理 \(result.notAttempted) 份。" }
        alert.informativeText = summary
        if !result.issues.isEmpty {
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 430, height: 118))
            scroll.borderType = .bezelBorder
            scroll.hasVerticalScroller = true
            let text = NSTextView(frame: scroll.contentView.bounds)
            text.isEditable = false
            text.isVerticallyResizable = true
            text.autoresizingMask = .width
            text.textContainer?.widthTracksTextView = true
            text.textContainerInset = NSSize(width: 6, height: 4)
            text.string = result.issues.joined(separator: "\n")
            scroll.documentView = text
            alert.accessoryView = scroll
        }
        alert.addButton(withTitle: "好")
        alert.beginSheetModal(for: window)
    }

    private func refreshLogin() {
        #if DESKTOP_TESTING
        login.state = .off; loginStatus.stringValue = "界面测试：未操作登录项"
        return
        #else
        let status = SMAppService.mainApp.status
        login.state = status == .enabled || status == .requiresApproval ? .on : .off
        switch status {
        case .enabled: loginStatus.stringValue = "下次登录时自动启动"
        case .requiresApproval: loginStatus.stringValue = "还需在系统设置的“登录项”中允许"
        case .notRegistered: loginStatus.stringValue = "未启用"
        case .notFound: loginStatus.stringValue = "系统未找到登录项"
        @unknown default: loginStatus.stringValue = "无法读取登录项状态"
        }
        #endif
    }

    @objc private func editArchiveExclusions(_ sender: Any?) {
        perform({ try $0.store.archiveExclusions() }, then: { [weak self] rules in
            self?.showArchiveExclusionEditor(rules)
        })
    }

    private func showArchiveExclusionEditor(_ rules: ArchiveExclusions, message: String? = nil) {
        guard window.isVisible, window.attachedSheet == nil else { return }
        func editor(_ title: String, values: [String], identifier: String) -> (NSStackView, NSTextView) {
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 213, height: 112))
            scroll.borderType = .bezelBorder
            scroll.hasVerticalScroller = true
            let input = NSTextView(frame: scroll.contentView.bounds)
            input.identifier = NSUserInterfaceItemIdentifier(identifier)
            input.setAccessibilityLabel(title)
            input.isRichText = false
            input.isAutomaticQuoteSubstitutionEnabled = false
            input.isAutomaticDashSubstitutionEnabled = false
            input.isAutomaticTextReplacementEnabled = false
            input.font = .systemFont(ofSize: NSFont.systemFontSize)
            input.textContainerInset = NSSize(width: 6, height: 4)
            input.isVerticallyResizable = true
            input.autoresizingMask = .width
            input.textContainer?.widthTracksTextView = true
            input.string = values.joined(separator: "\n")
            scroll.documentView = input
            scroll.widthAnchor.constraint(equalToConstant: 213).isActive = true
            scroll.heightAnchor.constraint(equalToConstant: 112).isActive = true
            let label = NSTextField(labelWithString: title)
            label.font = .systemFont(ofSize: 13, weight: .medium)
            return (column([label, scroll], spacing: 6), input)
        }
        let (keywords, keywordInput) = editor("文件名包含", values: rules.keywords.values, identifier: "archiveKeywords")
        let (suffixes, suffixInput) = editor("文件后缀为", values: rules.fileExtensions, identifier: "archiveExtensions")
        let editors = row(keywords, suffixes)
        editors.spacing = 14
        editors.frame.size = editors.fittingSize

        let alert = NSAlert()
        alert.messageText = "归档排除"
        alert.informativeText = message ?? "每行填写一项。适用于新文件自动归档和历史补归档。"
        alert.accessoryView = editors
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = keywordInput
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            let edited = ArchiveExclusions(keywords: keywordInput.string.components(separatedBy: .newlines),
                fileExtensions: suffixInput.string.components(separatedBy: .newlines))
            self?.perform({ try $0.setArchiveExclusions(edited) }, then: { [weak self] in
                if edited != rules { self?.historicalWindow?.exclusionRulesChanged() }
            }, onError: { [weak self] detail in
                self?.showArchiveExclusionEditor(edited, message: detail)
            })
        }
    }

    @objc private func toggleLogin(_ sender: Any?) {
        do {
            if login.state == .on { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch { _ = alert("登录启动未更新", String(describing: error)) }
        refreshLogin()
    }
}

func runDesktop() {
    let app = NSApplication.shared
    let controller = DesktopController()
    app.delegate = controller
    withExtendedLifetime(controller) { app.run() }
}

#if DESKTOP_TESTING
@available(macOS 14.4, *)
func captureFixtureWindow(_ window: NSWindow, to output: URL) throws {
    window.contentView!.layoutSubtreeIfNeeded(); window.display()
    RunLoop.current.run(until: Date().addingTimeInterval(0.2))
    var result: Result<CGImage, Error>?
    let windowID = CGWindowID(window.windowNumber)
    Task { @MainActor in
        do {
            // Capture only an AppKit window owned by this isolated fixture process.
            let content = try await SCShareableContent.currentProcess
            guard let own = content.windows.first(where: { $0.windowID == windowID }) else {
                throw SyncError.message("系统未提供当前临时窗口的截图范围")
            }
            let filter = SCContentFilter(desktopIndependentWindow: own)
            let config = SCStreamConfiguration()
            config.width = Int(own.frame.width * window.backingScaleFactor)
            config.height = Int(own.frame.height * window.backingScaleFactor)
            config.showsCursor = false; config.ignoreShadowsSingleWindow = true
            result = .success(try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config))
        } catch { result = .failure(error) }
    }
    let deadline = Date().addingTimeInterval(10)
    while result == nil && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    guard let result else { throw SyncError.message("临时窗口截图超时") }
    let bitmap = NSBitmapImageRep(cgImage: try result.get())
    guard let png = bitmap.representation(using: .png, properties: [:]) else { throw SyncError.message("无法编码窗口截图") }
    try png.write(to: output)
    print("已截取当前临时窗口：\(output.path)")
}

@available(macOS 14.4, *)
func desktopHistoricalArchiveTest(output: URL) throws {
    try DesktopController.reviewHistoricalArchive(output: output)
}

/// Compiled only by test-desktop.sh; no real app support, bookmarks, login item or source access.
func desktopPreviewTest(output: URL, manual: Bool = false, autoClose: Bool = false, captureRequested: Bool = false) throws {
    let temporary = try canonicalDirectory(FileManager.default.temporaryDirectory).appendingPathComponent("wechat-ui-tests-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: temporary) }
    let root = temporary.appendingPathComponent("自定义资料")
    let source = temporary.appendingPathComponent("xwechat_files/sample_account_2070/msg/file")
    for url in [root, source] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    let session = try ApplicationSession(database: temporary.appendingPathComponent("state.sqlite"),
        rootAuthorization: { DirectoryLease(url: $0.url) }, sourceAuthorization: { DirectoryLease(url: $0.sourceURL) })
    try session.store.enableArchive()
    let manager = AccountManager(repository: session.store.accounts)
    try manager.configureRoot(root, bookmark: nil)
    let account = try manager.add(source: source, name: "sample_account_2070", bookmark: nil)
    try session.scan()
    let controller = DesktopController()
    NSApp.setActivationPolicy(.accessory)
    controller.makeMenu(); controller.makeWindow(); controller.render(try session.snapshot(), error: nil)
    if manual {
        controller.prepareManualPreview()
        NSApp.delegate = controller
        controller.showSettings(nil)
        if autoClose { DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { NSApp.terminate(nil) } }
        NSApp.run()
        NSApp.delegate = nil
        controller.window.close()
        print("手动预览已退出；临时样本正在清理，未启动真实同步。")
        return
    }
    controller.showSettings(nil)
    NSApp.activate(ignoringOtherApps: true)
    RunLoop.current.run(until: Date().addingTimeInterval(0.3))
    controller.window.contentView!.layoutSubtreeIfNeeded()
    controller.window.display()
    controller.window.contentView!.display()
    guard controller.account?.id == account.id, controller.syncSwitch.state == .on,
          !controller.applicationShouldTerminateAfterLastWindowClosed(NSApp) else { throw SyncError.message("设置窗口状态或生命周期不符") }
    let content = controller.window.contentView!
    let expected = DesktopController.defaultSettingsSize
    guard abs(content.bounds.width - expected.width) < 1, abs(content.bounds.height - expected.height) < 1 else {
        throw SyncError.message("首次显示没有保持默认窗口尺寸")
    }
    try controller.reviewAccountSelection()
    controller.reviewMenuStatus()
    try controller.reviewSettingsLayout()
    try content.dataWithPDF(inside: content.bounds).write(to: output.deletingPathExtension().appendingPathExtension("pdf"))
    try controller.writeGeneralPreview(output.deletingPathExtension().appendingPathExtension("general.pdf"))
    // Native layer-backed controls aren't represented by NSView.cacheDisplay on newer macOS.
    // Capture only this fixture window when existing screen capture permission permits it.
    if captureRequested {
        if #available(macOS 14.4, *) {
            try controller.captureOwnWindow(output)
            try controller.captureGeneralSettings(output.deletingPathExtension().appendingPathExtension("general.png"))
        } else { throw SyncError.message("无屏幕录制许可的窗口截图需要 macOS 14.4 或更高版本") }
    } else if CGPreflightScreenCaptureAccess() {
        let capture = Process(); capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        capture.arguments = ["-x", "-l", String(controller.window.windowNumber), output.path]
        try capture.run(); capture.waitUntilExit()
        if capture.terminationStatus != 0 {
            print("可选窗口截图失败，已保留 PDF；继续执行布局与生命周期检查。")
        }
    } else {
        print("未请求屏幕录制权限：已保存 PDF 文字布局；原生控件外观留待人工验收")
    }
    controller.window.performClose(nil)
    guard !controller.window.isVisible else { throw SyncError.message("设置窗口未关闭") }
    try controller.reviewSettingsShortcut()
    controller.reviewReadFailureState(try session.snapshot())
    controller.window.close()
    let exclusionsShot = captureRequested ? output.deletingPathExtension().appendingPathExtension("exclusions.png") : nil
    let organizationSettingsShot = captureRequested ? output.deletingPathExtension().appendingPathExtension("organization-settings.png") : nil
    try DesktopController.reviewInlineSetup(temporary: temporary, exclusionsScreenshot: exclusionsShot,
                                            organizationScreenshot: organizationSettingsShot)
    try desktopWorkerReviewTest(temporary: temporary)
    let organizationShot = captureRequested ? output.deletingPathExtension().appendingPathExtension("organization.png") : nil
    try desktopOrganizationTest(temporary: temporary, screenshot: nil)
    try DesktopController.reviewArchiveRules(temporary: temporary, manualScreenshot: organizationShot,
                                             automaticScreenshot: organizationSettingsShot)
    let restoreShot = captureRequested ? output.deletingPathExtension().appendingPathExtension("rearchive.png") : nil
    try DesktopController.reviewArchiveRestore(temporary: temporary, screenshot: restoreShot)
    print("临时样本设置界面、自定义目录、账号状态和关闭／重开检查通过")
}

func desktopOrganizationPreview(autoClose: Bool = false) throws {
    NSApp.setActivationPolicy(.regular)
    let temporary = try canonicalDirectory(FileManager.default.temporaryDirectory)
        .appendingPathComponent("wechat-organization-preview-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: temporary) }
    try DesktopController.reviewArchiveRules(temporary: temporary, manualScreenshot: nil, automaticScreenshot: nil,
                                             interactive: true, autoClose: autoClose)
}

private func desktopOrganizationTest(temporary: URL, screenshot: URL?) throws {
    let sessionFolder = temporary.appendingPathComponent("organization-state")
    let root = temporary.appendingPathComponent("organization-root")
    let source = temporary.appendingPathComponent("xwechat_files/示例账号/msg/file")
    let month = source.appendingPathComponent("2026-12")
    for folder in [root, month] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    let database = sessionFolder.appendingPathComponent("state.sqlite")
    func makeSession() throws -> ApplicationSession {
        try ApplicationSession(database: database, rootAuthorization: { DirectoryLease(url: $0.url) },
                               sourceAuthorization: { DirectoryLease(url: $0.sourceURL) }, settleSeconds: 0)
    }
    let manualName = "个人信息保护-培训小结.pptx"
    let suggestedTheme = "传统村落保护"
    let suggestedName = suggestedTheme + "-调查表.docx"
    let theme = "可信数据空间"
    let autoName = theme + "-接入规范.pdf"
    let unknownName = "会议纪要.docx"
    let nested = "Finder 自建/资料"
    let account: Account
    do {
        let seed = try makeSession()
        try seed.store.enableArchive()
        let manager = AccountManager(repository: seed.store.accounts)
        try manager.configureRoot(root, bookmark: nil)
        account = try manager.add(source: source, name: "示例账号", bookmark: nil)
        for name in [manualName, suggestedName] { try Data("synthetic".utf8).write(to: month.appendingPathComponent(name)) }
        try seed.scan()
        try seed.scan()
    }
    let archive = root.appendingPathComponent(account.archiveRelative)
    try FileManager.default.createDirectory(at: archive.appendingPathComponent(nested), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: archive.appendingPathComponent("另一个目录/资料"), withIntermediateDirectories: true)

    let classifier: DesktopTopics.Classifier = { filename, _ in
        if filename == autoName { return theme }
        if filename == suggestedName { return suggestedTheme }
        return nil
    }
    let worker = DesktopWorker(makeSession: makeSession, scanInterval: 0.15)
    var healthy = false
    worker.update = { value, _ in healthy = value?.syncStatus == .idle }
    worker.start()
    defer {
        var stopped = false
        worker.stop { stopped = true }
        let until = Date().addingTimeInterval(5)
        while !stopped && Date() < until { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    }
    func wait(_ step: String, _ check: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(5)
        while !check(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        guard check() else { throw SyncError.message("主题归类临时样本超时（\(step)）") }
    }
    try wait("启动") { healthy }
    let fixtureRoute = MagpieTopicRoute(model: "codex/fixture", accountPin: "codex/fixture")
    var configured = false
    worker.setTopicRoute(fixtureRoute, automaticallyOrganize: true) {
        if case .success = $0 { configured = true }
    }
    try wait("保存合成模型") { configured }
    let autoFolder = archive.appendingPathComponent(theme)
    try FileManager.default.createDirectory(at: autoFolder, withIntermediateDirectories: false)
    let autoIdentity = try readFileInfo(autoFolder.path)!.identity
    let autoRule = ArchiveOrganizationRule(id: UUID().uuidString, accountID: account.id, match: .any,
                                               keywords: [autoName], folder: .init(relative: theme, identity: autoIdentity), enabled: true)
    var ruleSaved = false
    worker.saveOrganizationRule(autoRule) { if case .success = $0 { ruleSaved = true } }
    try wait("保存新文件规则") { ruleSaved }
    for name in [autoName, unknownName] { try Data("synthetic".utf8).write(to: month.appendingPathComponent(name)) }
    worker.wake()
    let autoTarget = archive.appendingPathComponent(theme).appendingPathComponent(autoName)
    try wait("按规则移动新归档") {
        fileInfo(autoTarget.path) != nil && fileInfo(archive.appendingPathComponent(unknownName).path) != nil
    }
    guard try readFileInfo(autoTarget.path)?.identity == readFileInfo(month.appendingPathComponent(autoName).path)?.identity,
          fileInfo(archive.appendingPathComponent(manualName).path) != nil,
          fileInfo(archive.appendingPathComponent(suggestedName).path) != nil else {
        throw SyncError.message("自动归类影响了归档身份或旧文件范围")
    }
    print("隔离后台自动整理：命中规则后移入已有目录，保留微信原件和未匹配归档")
    let manual = ManualOrganizationWindow(worker: worker, classifier: classifier, batchClassifier: { names, route in
        var suggestions: [Int: ArchiveTopicSuggestion] = [:]
        for (index, name) in names.enumerated() {
            let topic = try await classifier(name, route)
            suggestions[index + 1] = topic.map(ArchiveTopicSuggestion.topic) ?? .unknown
        }
        return suggestions
    })
    try manual.reviewScopeAndMove(fileName: manualName, destination: nested, suggestedName: suggestedName,
                                  topic: suggestedTheme, screenshot: screenshot)
    let manualTarget = archive.appendingPathComponent(nested).appendingPathComponent(manualName)
    let suggestedTarget = archive.appendingPathComponent(suggestedTheme).appendingPathComponent(suggestedName)
    guard try readFileInfo(manualTarget.path)?.identity == readFileInfo(month.appendingPathComponent(manualName).path)?.identity,
          try readFileInfo(suggestedTarget.path)?.identity == readFileInfo(month.appendingPathComponent(suggestedName).path)?.identity else {
        throw SyncError.message("手动整理未保留原归档硬链接")
    }

    var disabledAutomatic = false
    worker.setTopicRoute(fixtureRoute, automaticallyOrganize: false) {
        if case .success = $0 { disabledAutomatic = true }
    }
    try wait("关闭合成样本的自动归类") { disabledAutomatic }
    let names = (1...160).map { String(format: "可信数据空间-批量样本-%03d.pdf", $0) }
    for name in names { try Data().write(to: month.appendingPathComponent(name)) }
    worker.wake()
    try wait("为批量识别准备 160 份临时归档") { names.allSatisfy { fileInfo(archive.appendingPathComponent($0).path) != nil } }
    let probe = ManualTopicBatchFixture()
    let gate = AsyncStream<Void>.makeStream()
    defer { gate.continuation.finish() }
    let missing = names[0], invalid = names[1], empty = names[2]
    let batchWindow = ManualOrganizationWindow(worker: worker, classifier: { name, _ in
        await probe.retry(name)
        if name == invalid { throw MagpieTopicError.invalidOutput }
        return "可信数据空间"
    }, batchClassifier: { files, _ in
        let index = await probe.batch(of: files.count)
        if index == 2 { for await _ in gate.stream { break } }
        return Dictionary(uniqueKeysWithValues: files.enumerated().compactMap { offset, name in
            if name == missing { return nil }
            let suggestion: ArchiveTopicSuggestion = name == invalid ? .unavailable : name == empty ? .unknown : .topic("可信数据空间")
            return (offset + 1, suggestion)
        })
    })
    let topicDB = try SQLiteConnection(url: sessionFolder.appendingPathComponent("topic-suggestions.sqlite"), readOnly: true)
    func cachedBatchCount() throws -> Int32 {
        try topicDB.scalar("SELECT count(*) FROM suggestions WHERE filename LIKE '%-批量样本-%'")
    }
    try batchWindow.reviewBatchGeneration(accountID: account.id, sampleCount: names.count) {
        guard try cachedBatchCount() == 48 else { throw SyncError.message("第一批建议在启动下一批前未保存") }
        gate.continuation.yield(())
    }
    var calls: ([Int], [String])?
    Task { @MainActor in calls = await probe.calls() }
    try wait("读取临时模型调用顺序") { calls != nil }
    guard calls?.0 == [50, 50, 50, 10], calls?.1 == [missing, invalid], try cachedBatchCount() == 159 else {
        throw SyncError.message("批次数量、补跑范围或最终缓存不符")
    }
    print("隔离手动主题识别：160 份按 50／50／50／10 发送，每批先保存再继续，仅单独补跑缺失和无效的条目")
}

private actor ManualTopicBatchFixture {
    private var batches: [Int] = []
    private var retries: [String] = []

    func batch(of size: Int) -> Int {
        batches.append(size)
        return batches.count
    }
    func retry(_ name: String) { retries.append(name) }
    func calls() -> ([Int], [String]) { (batches, retries) }
}
fileprivate extension DesktopController {
    @available(macOS 14.4, *)
    static func reviewHistoricalArchive(output: URL) throws {
        let fm = FileManager.default
        let base = try canonicalDirectory(fm.temporaryDirectory).appendingPathComponent("wechat-history-window-" + UUID().uuidString)
        let source = base.appendingPathComponent("xwechat_files/sample_history/msg/file")
        let month = source.appendingPathComponent("2026-11")
        let root = base.appendingPathComponent("归档")
        let database = base.appendingPathComponent("state.sqlite")
        defer { try? fm.removeItem(at: base) }
        for folder in [month, root, output] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        for number in 1...75 {
            let title = number > 70 ? "会议纪要" : "项目资料"
            let file = month.appendingPathComponent(String(format: "%@-%03d.pdf", title, number))
            try Data("fixture".utf8).write(to: file)
        }
        for number in 1...6 { try Data().write(to: month.appendingPathComponent("项目-草稿-\(number).txt")) }
        try Data().write(to: month.appendingPathComponent("项目-会议录像.MP4"))
        for number in 1...4 { try Data().write(to: month.appendingPathComponent("项目-已归档样本-\(number).pdf")) }
        let missingName = "项目-待恢复样本.pdf"
        try Data().write(to: month.appendingPathComponent(missingName))
        try Data().write(to: month.appendingPathComponent("其他-随手记.txt"))
        func isolatedSession() throws -> ApplicationSession {
            try ApplicationSession(database: database, rootAuthorization: { DirectoryLease(url: $0.url) },
                sourceAuthorization: { DirectoryLease(url: $0.sourceURL) }, settleSeconds: 0)
        }
        do {
            let seed = try isolatedSession()
            try seed.store.enableArchive()
            let manager = AccountManager(repository: seed.store.accounts)
            try manager.configureRoot(root, bookmark: nil)
            let account = try manager.add(source: source, name: "示例工作账号", bookmark: nil)
            try seed.setArchiveExclusions(ArchiveExclusions(keywords: ["草稿"], fileExtensions: ["mp4"]))
            let calendar = Calendar(identifier: .gregorian)
            guard let start = calendar.date(from: DateComponents(year: 2026, month: 11, day: 1)),
                  let end = calendar.date(from: DateComponents(year: 2026, month: 11, day: 30)) else {
                throw SyncError.message("临时历史日期无效")
            }
            let preview = try seed.previewHistoricalArchive(accountID: account.id,
                filter: HistoricalArchiveFilter(start: start, end: end, includeKeywords: ["已归档样本", "待恢复样本"]))
            _ = try seed.startHistoricalArchive(preview)
            for _ in 0..<25 {
                try seed.scan()
                if try seed.store.historicalBatchProgress()?.state == .completed { break }
            }
            guard try seed.store.historicalBatchProgress()?.archived == 5 else { throw SyncError.message("临时已有归档准备失败") }
            try fm.removeItem(at: root.appendingPathComponent(account.archiveRelative).appendingPathComponent(missingName))
        }
        let worker = DesktopWorker(makeSession: isolatedSession, scanInterval: 0.05)
        worker.historicalFixtureTurnDelay = 0.03
        let controller = DesktopController(worker: worker)
        defer {
            controller.historicalWindow?.window?.close(); controller.window?.close()
            var stopped = false
            worker.stop { stopped = true }
            let deadline = Date().addingTimeInterval(3)
            while !stopped && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        }
        controller.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        let deadline = Date().addingTimeInterval(8)
        while controller.snapshot?.accounts.isEmpty != false && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        controller.showSettings(nil)
        NSApp.activate(ignoringOtherApps: true)
        controller.window.appearance = NSAppearance(named: .aqua)
        guard controller.more.menu?.items.contains(where: { $0.action == #selector(openHistoricalArchive(_:)) }) == false else {
            throw SyncError.message("更多操作仍有历史补归档入口")
        }
        controller.window.contentView!.layoutSubtreeIfNeeded()
        let button = controller.historicalArchiveButton!
        let archiveY = button.convert(button.bounds, to: controller.syncSection).midY
        let syncY = controller.syncSwitch.convert(controller.syncSwitch.bounds, to: controller.syncSection).midY
        let belowSync = controller.syncSection.isFlipped ? archiveY > syncY : archiveY < syncY
        guard button.isDescendant(of: controller.syncSection), belowSync else {
            throw SyncError.message("历史补归档入口应位于文件同步区的同步新文件下方")
        }
        func openFromSyncSection(_ state: HistoricalBatchState?) throws {
            let expected = state == nil ? "选择范围…" : "查看进度…"
            guard button.isEnabled, button.title == expected else {
                throw SyncError.message("历史补归档入口应显示「\(expected)」")
            }
            if controller.historicalWindow == nil || state == .paused {
                controller.window.makeKeyAndOrderFront(nil)
                let filename = state == .paused ? "history-entry-progress.png" : "history-entry-range.png"
                try captureFixtureWindow(controller.window, to: output.appendingPathComponent(filename))
            }
            button.performClick(nil)
            guard controller.historicalWindow?.window?.isVisible == true else {
                throw SyncError.message("不能从文件同步区打开历史补归档")
            }
        }
        try openFromSyncSection(nil)
        guard let history = controller.historicalWindow else { throw SyncError.message("未创建临时历史补归档窗口") }
        try history.exerciseFixture(source: source, output: output, reopen: openFromSyncSection)
        print("隔离历史补归档界面：文件同步区入口、按钮随批次切换、检查归档范围、摘要、明细、确认、暂停和续做均通过")
    }

    static func reviewArchiveRestore(temporary: URL, screenshot: URL?) throws {
        let base = temporary.appendingPathComponent("rearchive-fixture")
        let source = base.appendingPathComponent("xwechat_files/sample_restore/msg/file")
        let month = source.appendingPathComponent("2026-11")
        let root = base.appendingPathComponent("归档")
        let database = base.appendingPathComponent("state.sqlite")
        let fm = FileManager.default
        for folder in [month, root] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        let selectedNames = ["会议纪要-01.pdf", "会议纪要-02.pdf"]
        let remainingNames = (1...53).map { String(format: "示例资料-%02d.docx", $0) }
        let movedName = "已移动的归档.pdf"
        let names = selectedNames + remainingNames + [movedName]
        let relocated = base.appendingPathComponent(movedName)
        func isolatedSession() throws -> ApplicationSession {
            try ApplicationSession(database: database, rootAuthorization: { DirectoryLease(url: $0.url) },
                sourceAuthorization: { DirectoryLease(url: $0.sourceURL) }, settleSeconds: 0)
        }
        let account: Account
        do {
            let seed = try isolatedSession()
            try seed.store.enableArchive()
            let manager = AccountManager(repository: seed.store.accounts)
            try manager.configureRoot(root, bookmark: nil)
            account = try manager.add(source: source, name: "示例账号", bookmark: nil)
            for name in names { try Data(name.utf8).write(to: month.appendingPathComponent(name)) }
            for _ in 0..<3 { try seed.scan() }
            guard try seed.snapshot().restorableArchives[account.id]?.isEmpty != false else {
                throw SyncError.message("重新归档样本初始状态不符")
            }
            let archive = root.appendingPathComponent(account.archiveRelative)
            for name in selectedNames + remainingNames { try fm.removeItem(at: archive.appendingPathComponent(name)) }
            try fm.moveItem(at: archive.appendingPathComponent(movedName), to: relocated)
        }
        let worker = DesktopWorker(makeSession: isolatedSession, scanInterval: 0.05)
        let controller = DesktopController(worker: worker)
        defer {
            if let sheet = controller.window?.attachedSheet { controller.window.endSheet(sheet) }
            controller.window?.close()
            var stopped = false
            worker.stop { stopped = true }
            let deadline = Date().addingTimeInterval(3)
            while !stopped && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        }
        controller.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        let deadline = Date().addingTimeInterval(8)
        while controller.snapshot?.restorableArchives[account.id]?.count != 56 && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        guard controller.snapshot?.restorableArchives[account.id]?.count == 56 else {
            throw SyncError.message("未模拟出移动期间的暂时缺失状态")
        }
        let newLocation = root.appendingPathComponent(account.archiveRelative).appendingPathComponent("已改名.pdf")
        try fm.moveItem(at: relocated, to: newLocation)
        controller.showSettings(nil)
        guard let menuItem = controller.more.menu?.item(withTitle: ArchiveRestoreWindow.menuTitle), menuItem.isEnabled,
              let action = menuItem.action, NSApp.sendAction(action, to: menuItem.target, from: menuItem) else {
            throw SyncError.message("无法从更多操作打开重新归档窗口")
        }
        let openedBy = Date().addingTimeInterval(8)
        while controller.archiveRestoreWindow == nil && Date() < openedBy {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        guard controller.snapshot?.restorableArchives[account.id]?.count == 55,
              let picker = controller.archiveRestoreWindow, let sheet = picker.window, sheet.sheetParent === controller.window else {
            throw SyncError.message("重新归档窗口未能排除已经移动或改名的文件")
        }
        try picker.exerciseFixture {
            if let screenshot, #available(macOS 14.4, *) { try captureFixtureWindow(sheet, to: screenshot) }
        }
        let finishBy = Date().addingTimeInterval(8)
        while controller.snapshot?.restorableArchives[account.id]?.count != 53 && Date() < finishBy {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        let archive = root.appendingPathComponent(account.archiveRelative)
        guard controller.snapshot?.restorableArchives[account.id]?.count == 53,
              try readFileInfo(newLocation.path)?.identity == readFileInfo(month.appendingPathComponent(movedName).path)?.identity,
              !fm.fileExists(atPath: archive.appendingPathComponent(movedName).path),
              try selectedNames.allSatisfy({ name in
                  let original = try readFileInfo(month.appendingPathComponent(name).path)
                  return try original != nil && original == readFileInfo(archive.appendingPathComponent(name).path)
              }),
              remainingNames.allSatisfy({ !fm.fileExists(atPath: archive.appendingPathComponent($0).path) }) else {
            throw SyncError.message("重新归档没有仅处理选中的两份样本")
        }
        print("隔离重新归档界面：已移动并改名的归档未列入；55 份缺失归档只补回选中的 2 份")
    }

    func reviewSettingsShortcut() throws {
        guard let item = statusItem.menu?.item(withTitle: "设置"), item.keyEquivalent == ",",
              item.keyEquivalentModifierMask == .command,
              let shortcut = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil,
                characters: ",", charactersIgnoringModifiers: ",", isARepeat: false, keyCode: 43),
              NSApp.mainMenu?.performKeyEquivalent(with: shortcut) == true, window.isVisible else {
            throw SyncError.message("设置菜单没有显示快捷键，或无法用 Command–逗号重新打开设置")
        }
    }

    static func reviewInlineSetup(temporary: URL, exclusionsScreenshot: URL?, organizationScreenshot: URL?) throws {
        let base = temporary.appendingPathComponent("inline-setup")
        let parent = base.appendingPathComponent("xwechat_files")
        let root = base.appendingPathComponent("保存目录")
        let first = parent.appendingPathComponent("first_account/msg/file")
        let second = parent.appendingPathComponent("second_account/msg/file")
        let expired = base.appendingPathComponent("fake-expired")
        let expiredParent = base.appendingPathComponent("fake-parent-expired")
        let database = base.appendingPathComponent("state.sqlite")
        for url in [root, first, second] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        let history = first.appendingPathComponent("history.txt")
        try Data("existing".utf8).write(to: history)
        let worker = DesktopWorker(makeSession: {
            let session = try ApplicationSession(database: database, rootAuthorization: { DirectoryLease(url: $0.url) },
                sourceAuthorization: { account in
                    if account.source == first.path && FileManager.default.fileExists(atPath: expired.path) {
                        throw SyncError.message("临时授权已失效")
                    }
                    return DirectoryLease(url: account.sourceURL)
                })
            try session.store.enableArchive()
            return session
        }, scanInterval: 0.2)
        let fakeBookmark = Data("test-parent-grant".utf8)
        let fixtureRoute = MagpieTopicRoute(model: "codex/gpt-5.6-luna", accountPin: "codex/fixture-subscription")
        let controller = DesktopController(worker: worker, makeBookmark: { url in
            guard url == parent || url == root else { throw SyncError.message("测试书签只能用于临时样本") }
            return fakeBookmark
        }, resolveBookmark: { data in
            guard data == fakeBookmark, !FileManager.default.fileExists(atPath: expiredParent.path) else {
                throw SyncError.message("临时父目录授权不可用")
            }
            return DirectoryLease(url: parent)
        }, readTopicModels: { [MagpieTopicOption(route: fixtureRoute, accountLabel: "示例订阅")] })
        defer { controller.window?.close(); worker.stop {} }
        func wait(_ message: String, _ condition: () -> Bool) throws {
            let deadline = Date().addingTimeInterval(5)
            while !condition() && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
            guard condition() else { throw SyncError.message(message + (controller.setupError.map { "：\($0)" } ?? "")) }
        }
        func cancelSheet() throws {
            try wait("点击后未打开目录选择窗口") { controller.window.attachedSheet is NSOpenPanel }
            let panel = controller.window.attachedSheet as! NSOpenPanel
            panel.cancel(nil)
            try wait("目录选择窗口没有关闭") { controller.window.attachedSheet == nil }
            precondition(controller.setupError == nil && NSApp.modalWindow == nil, "取消不应弹出提示")
        }

        controller.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        try wait("空配置启动未打开设置") { controller.window.isVisible && controller.allowWeChat.isEnabled }
        precondition(controller.window.attachedSheet == nil && !controller.setupGroup.isHidden)
        precondition(!controller.allowWeChat.isHidden && controller.draftDestination.isHidden)
        controller.requestWeChatAccess(suggested: parent)
        try cancelSheet()
        precondition(controller.parentGrant == nil && !controller.allowWeChat.isHidden)

        controller.discoverAccounts(using: DirectoryLease(url: root))
        try wait("选错文件夹后未显示页内提示") { !controller.setupFeedback.isHidden && !controller.busy }
        precondition(controller.parentGrant == nil && !controller.allowWeChat.isHidden && NSApp.modalWindow == nil)

        controller.discoverAccounts(using: DirectoryLease(url: parent))
        try wait("没有在设置页列出两个账号") { controller.candidateButtons.count == 2 && !controller.busy }
        precondition(controller.allowWeChat.isHidden && controller.snapshot?.accounts.isEmpty == true)
        let firstButton = controller.candidateButtons[0]
        firstButton.performClick(nil)
        precondition(controller.draftAccount?.source.path == first.path && !controller.draftDestination.isHidden && !controller.startSync.isEnabled,
                     "选择账号后应显示保存位置，但还不能开始同步")
        controller.setDraftRoot(DirectoryLease(url: root))
        controller.chooseDraftDestination.performClick(nil)
        try cancelSheet()
        precondition(controller.draftRoot?.url == root && controller.startSync.isEnabled && controller.snapshot?.root == nil)
        controller.window.setContentSize(minimumSettingsSize)
        controller.window.contentView!.layoutSubtreeIfNeeded()
        let visible = controller.pageScroll.contentView.bounds
        let startFrame = controller.startSync.convert(controller.startSync.bounds, to: controller.pageScroll.contentView)
        precondition(visible.contains(startFrame), "两个候选账号时应能在最小窗口中看到开始同步按钮")
        controller.window.performClose(nil)
        controller.showSettings(nil)
        precondition(controller.draftAccount?.source.path == first.path && controller.draftRoot?.url.path == root.path)
        controller.startSync.performClick(nil)
        try wait("开始同步未保存首个账号") { controller.snapshot?.accounts.count == 1 && !controller.busy }
        precondition(controller.snapshot?.root?.url.path == root.path && controller.setupGroup.isHidden)
        let historyInfo = try readFileInfo(history.path)
        precondition(historyInfo?.regular == true)
        try wait("首个账号状态没有显示在微信账号栏") { controller.status.stringValue == "等待新文件" }
        controller.window.contentView!.layoutSubtreeIfNeeded()
        let settingsHeight = controller.pageScroll.documentView!.frame.height
        let viewportHeight = controller.pageScroll.contentView.bounds.height

        try Data().write(to: expiredParent)
        controller.addAccountButton.performClick(nil)
        try wait("旧授权不可用时未显示浮层授权入口") {
            controller.addPopover.isShown && !controller.allowAddAccess.isHidden && !controller.busy
        }
        precondition(controller.candidateButtons.isEmpty && controller.window.attachedSheet == nil)
        controller.requestWeChatAccess(suggested: parent)
        try cancelSheet()
        try wait("取消授权后没有回到浮层") { controller.addPopover.isShown }
        precondition(controller.snapshot?.accounts.count == 1 && !controller.allowAddAccess.isHidden)
        guard let popoverWindow = controller.addPopover.contentViewController?.view.window,
              let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: popoverWindow.windowNumber,
                context: nil, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53) else {
            throw SyncError.message("无法检查浮层 Esc 操作")
        }
        NSApp.sendEvent(escape)
        try wait("按 Esc 后浮层没有关闭") {
            !controller.addPopover.isShown && !controller.addingAccount
        }
        try FileManager.default.removeItem(at: expiredParent)

        for index in 0..<10 {
            let source = parent.appendingPathComponent("test_extra_\(index)/msg/file")
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        }
        controller.addAccountButton.performClick(nil)
        try wait("添加时未复用已有授权") { controller.addPopover.isShown && controller.candidateButtons.count == 11 && !controller.busy }
        precondition(controller.window.attachedSheet == nil && controller.allowAddAccess.isHidden)
        controller.addPopover.contentViewController!.view.layoutSubtreeIfNeeded()
        controller.window.contentView!.layoutSubtreeIfNeeded()
        precondition(controller.addScroll.documentView!.frame.height > controller.addScroll.contentView.bounds.height,
                     "长列表应在浮层内滚动")
        precondition(abs(controller.pageScroll.documentView!.frame.height - settingsHeight) < 1 &&
                     settingsHeight <= viewportHeight + 1 && !controller.addAccountButton.isHidden,
                     "打开浮层后设置页不应长高或出现滚动条")
        precondition(controller.visibleCandidates.first?.source.path == second.path && controller.candidateButtons[0].title == "添加")
        controller.chooseCandidate(firstButton)
        precondition(!controller.busy && controller.snapshot?.accounts.count == 1, "旧候选按钮不能误添加当前列表中的其他账号")
        controller.candidateButtons[0].performClick(nil)
        try wait("浮层添加未保存第二个账号或没有关闭") {
            controller.snapshot?.accounts.count == 2 && !controller.busy && !controller.addPopover.isShown
        }
        precondition(controller.account?.source == second.path && controller.snapshot?.root?.url.path == root.path)
        precondition(controller.setupGroup.isHidden && controller.reauthorizeWeChat.isHidden)
        try wait("添加第二个账号后未恢复等待新文件") { controller.status.stringValue == "等待新文件" }

        try controller.reviewFileOrganization(route: fixtureRoute, screenshot: organizationScreenshot)
        controller.showPage(.general)
        guard let editRules = controller.actionButtons.first(where: { $0.action == #selector(editArchiveExclusions(_:)) }) else {
            throw SyncError.message("通用设置缺少归档排除入口")
        }
        func editExclusions(keywords: String, suffixes: String, action: String, capture: Bool = false) throws {
            editRules.performClick(nil)
            try wait("归档排除窗口没有打开") { controller.window.attachedSheet != nil }
            func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
            guard let sheet = controller.window.attachedSheet, let content = sheet.contentView else {
                throw SyncError.message("归档排除窗口缺少内容")
            }
            let views = descendants(content)
            let editors = views.compactMap { $0 as? NSTextView }
            guard let keywordInput = editors.first(where: { $0.identifier?.rawValue == "archiveKeywords" }),
                  let suffixInput = editors.first(where: { $0.identifier?.rawValue == "archiveExtensions" }),
                  let button = views.compactMap({ $0 as? NSButton }).first(where: { $0.title == action }) else {
                throw SyncError.message("归档排除窗口缺少输入框或操作按钮")
            }
            keywordInput.string = keywords
            suffixInput.string = suffixes
            if capture, let exclusionsScreenshot, #available(macOS 14.4, *) {
                try captureFixtureWindow(controller.window, to: exclusionsScreenshot)
            }
            button.performClick(nil)
            try wait("归档排除窗口没有关闭") { controller.window.attachedSheet == nil && !controller.busy }
        }
        let reader = try ContentRepository(url: database, readOnly: true)
        let savedRules = ArchiveExclusions(keywords: ["草稿", "临时"], fileExtensions: ["zip", "mp4"])
        try editExclusions(keywords: "草稿\n临时", suffixes: "zip\nmp4", action: "保存", capture: true)
        try wait("归档排除设置没有保存到临时数据库") { (try? reader.archiveExclusions()) == savedRules }
        try editExclusions(keywords: "不保存", suffixes: "pdf", action: "取消")
        guard try reader.archiveExclusions() == savedRules else {
            throw SyncError.message("取消编辑改变了归档排除设置")
        }
        controller.showPage(.accounts)

        try Data().write(to: expired)
        try wait("授权失效没有反映在状态中") { controller.snapshot?.unavailableSources.count == 1 }
        precondition(controller.reauthorizeWeChat.isHidden, "另一个账号的授权错误不应影响当前账号")
        precondition(controller.status.stringValue == "1 个账号需要处理" && controller.setupFeedback.isHidden)
        let firstID = controller.snapshot!.accounts.first { $0.source == first.path }!.id
        let firstItem = controller.accountPicker.itemArray.first { $0.representedObject as? String == firstID }!
        precondition(firstItem.title.hasSuffix("（需要处理）") && !controller.menuProblem.isHidden)
        controller.showPage(.general)
        precondition(NSApp.sendAction(controller.menuProblem.action!, to: controller.menuProblem.target, from: controller.menuProblem))
        precondition(controller.account?.id == firstID && !controller.accountPage.isHidden)
        precondition(!controller.reauthorizeWeChat.isHidden)
        precondition(!controller.setupFeedback.isHidden && controller.setupFeedback.stringValue == "无法访问此账号的微信文件夹。")
        precondition(controller.setupFeedback.toolTip == "临时授权已失效")
        controller.reauthorizeWeChat.performClick(nil)
        try cancelSheet()
        precondition(!controller.reauthorizeWeChat.isHidden && controller.account?.id == firstID)
        try FileManager.default.removeItem(at: expired)
        try wait("访问恢复后仍显示重新授权") { controller.reauthorizeWeChat.isHidden }
        precondition(controller.menuProblem.isHidden && !firstItem.title.hasSuffix("（需要处理）"))

        let savedFile = root.appendingPathComponent(controller.account!.archiveRelative).appendingPathComponent("saved.txt")
        try Data("keep".utf8).write(to: savedFile)
        func stopConfirmationButton(_ title: String) throws -> NSButton {
            try wait("停止管理没有打开确认窗口") { controller.window.attachedSheet != nil }
            let sheet = controller.window.attachedSheet!
            sheet.contentView?.layoutSubtreeIfNeeded()
            func visibleViews(_ view: NSView) -> [NSView] {
                guard !view.isHidden else { return [] }
                return [view] + view.subviews.flatMap(visibleViews)
            }
            let views = sheet.contentView.map(visibleViews) ?? []
            let visibleIcons = views.compactMap { $0 as? NSImageView }.filter {
                $0.image != nil && $0.alphaValue > 0 && $0.frame.width >= 24
            }
            print("停止管理确认的可见大图标数量：\(visibleIcons.count)")
            guard let button = views.compactMap({ $0 as? NSButton }).first(where: { $0.title == title }) else {
                throw SyncError.message("停止管理确认缺少按钮：\(title)")
            }
            return button
        }
        controller.removeAccount(nil)
        try stopConfirmationButton("取消").performClick(nil)
        try wait("取消停止管理后确认窗口没有关闭") { controller.window.attachedSheet == nil }
        precondition(controller.account?.id == firstID && controller.account?.removed == false)
        controller.removeAccount(nil)
        try stopConfirmationButton("停止管理").performClick(nil)
        try wait("确认停止管理后账号状态没有更新") { controller.account?.removed == true && !controller.busy }
        let savedContent = try String(contentsOf: savedFile, encoding: .utf8)
        precondition(savedContent == "keep" && controller.snapshot?.accounts.filter { !$0.removed }.count == 1)

        var stopped = false
        worker.stop { stopped = true }
        try wait("临时会话没有结束") { stopped }
        print("临时设置：首次启动、授权取消、浮层添加、内部滚动及账号状态均通过")
    }

    func reviewAccountSelection() throws {
        let good = snapshot!, first = good.accounts[0]
        let second = Account(id: "preview-second", rootID: first.rootID, name: "second_preview",
            source: first.sourceURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("second_preview/msg/file").path,
            sourceIdentity: first.sourceIdentity, sourceBookmark: nil, archiveRelative: "微信文件/second_preview", archiveIdentity: first.archiveIdentity,
            intakeEnabled: false, removedAt: nil, createdAt: first.createdAt + 1)
        let two = ApplicationSnapshot(root: good.root, canChooseRoot: false, accounts: [first, second], readOnly: [first.id: true, second.id: false], recoverable: [:], message: "刷新状态")
        render(two, error: nil)
        accountPicker.selectItem(at: 1) // Selection may arrive just before its target/action callback.
        render(two, error: nil)
        precondition(account?.id == second.id && syncSwitch.state == .off, "状态刷新不能把账号切换重置为旧账号")
        selectAccount(nil)
        render(two, error: nil)
        precondition(account?.id == second.id)
        render(good, error: nil)
    }

    static func reviewArchiveRules(temporary: URL, manualScreenshot: URL?, automaticScreenshot: URL?,
                                   interactive: Bool = false, autoClose: Bool = false) throws {
        let trial = temporary.appendingPathComponent("archive-rule-review")
        let source = trial.appendingPathComponent("xwechat_files/示例账号/msg/file")
        let month = source.appendingPathComponent("2026-12")
        let root = trial.appendingPathComponent("归档目录")
        let database = trial.appendingPathComponent("state.sqlite")
        for folder in [root, month] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let old = "晋中数据直达-旧材料.pdf"
        let picked = "采购合同-盖章版.pdf"
        let localDraftFile = "法人库-补充说明.docx"
        let folderSample = "专题资料-会议安排.pdf"
        let archive: URL
        let accountID: String
        func makeSession() throws -> ApplicationSession {
            try ApplicationSession(database: database, rootAuthorization: { DirectoryLease(url: $0.url) },
                                   sourceAuthorization: { DirectoryLease(url: $0.sourceURL) }, settleSeconds: 0)
        }
        func write(_ filename: String) throws {
            try Data("isolated sample".utf8).write(to: month.appendingPathComponent(filename))
        }
        do {
            let setup = try makeSession()
            try setup.store.enableArchive()
            let manager = AccountManager(repository: setup.store.accounts)
            try manager.configureRoot(root, bookmark: nil)
            let account = try manager.add(source: source, name: "示例账号", bookmark: nil)
            accountID = account.id
            archive = root.appendingPathComponent(account.archiveRelative)
            for name in ["数据直达", "合同", "法人库"] {
                try FileManager.default.createDirectory(at: archive.appendingPathComponent(name), withIntermediateDirectories: false)
            }
            for name in [old, picked, localDraftFile, folderSample, "会议纪要.docx", "公证服务-接口说明.pdf"] { try write(name) }
            try setup.scan(); try setup.scan()
        }
        let route = MagpieTopicRoute(model: "codex/gpt-5.6-luna", accountPin: "codex/fixture-subscription")
        let worker = DesktopWorker(makeSession: makeSession, scanInterval: 0.15)
        let controller = DesktopController(worker: worker,
            readTopicModels: { [MagpieTopicOption(route: route, accountLabel: "示例订阅")] },
            draftGenerator: { sentence, folders, defaultID, selectedRoute in
                guard selectedRoute == route else { throw SyncError.message("使用了错误的合成模型") }
                if sentence.contains("晋中数据直达"), sentence.contains("临汾数据直达"),
                   let dest = folders.firstIndex(of: "数据直达") {
                    return try MagpieTopics.parseRuleDraft(
                        #"{"match":"any","keywords":["晋中数据直达","临汾数据直达"],"destination":\#(dest + 1)}"#,
                        folderCount: folders.count)
                }
                if sentence.contains("采购"), sentence.contains("盖章"), let defaultID,
                   folders[defaultID - 1] == "合同" {
                    return try MagpieTopics.parseRuleDraft(
                        #"{"match":"all","keywords":["采购","盖章"],"destination":\#(defaultID)}"#,
                        folderCount: folders.count)
                }
                throw SyncError.message("合成草稿的请求或目录不符")
            })
        defer { controller.window?.close(); worker.stop {} }
        func wait(_ message: String, _ condition: () -> Bool) throws {
            let until = Date().addingTimeInterval(6)
            while !condition(), Date() < until { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
            guard condition() else { throw SyncError.message("隔离规则验收：\(message)") }
        }
        controller.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        controller.showSettings(nil)
        try wait("合成账号加载") { controller.snapshot?.accounts.count == 1 }
        controller.showPage(.organization)
        try wait("自动整理可新建规则") { controller.rulesView.fixtureCanCreate && controller.topicSettings.refresh.isEnabled }
        controller.topicSettings.refresh.performClick(nil)
        try wait("读取合成模型") { controller.topicSettings.model.numberOfItems == 2 && controller.topicSettings.model.isEnabled }
        controller.topicSettings.model.selectItem(at: 1)
        controller.topicSettings.model.sendAction(controller.topicSettings.model.action, to: controller.topicSettings.model.target)
        try wait("保存合成模型") { controller.topicSettings.disconnect.isEnabled }
        if interactive {
            controller.showManualOrganization(nil)
            controller.window.title = "微信文件同步 · 示例文件"
            let preview = controller.window!
            let observer = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
                                 object: preview, queue: nil) { _ in
                NSApp.stop(nil)
                if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
                                                  timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
                    NSApp.postEvent(event, atStart: true)
                }
            }
            defer { NotificationCenter.default.removeObserver(observer) }
            print("已打开「文件整理 · 示例文件」。关闭窗口可返回终端。")
            fflush(stdout)
            if autoClose { DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { preview.performClose(nil) } }
            NSApp.run()
            return
        }
        controller.rulesView.createFixtureRule()
        try wait("设置页打开规则草稿") { controller.ruleEditor.fixtureSheet != nil }
        controller.ruleEditor.generateFixtureDraft("文件名包含晋中数据直达或临汾数据直达，移到数据直达")
        try wait("生成任一关键词草稿") { controller.ruleEditor.fixtureDraftReady }
        if let automaticScreenshot, #available(macOS 14.4, *) {
            try captureFixtureWindow(controller.window, to: automaticScreenshot.deletingPathExtension().appendingPathExtension("draft.png"))
        }
        controller.ruleEditor.saveFixtureDraft()
        try wait("自动整理页显示保存的规则") { controller.rulesView.fixtureRules.count == 1 }
        let first = controller.rulesView.fixtureRules[0]
        guard first.match == .any, first.keywords == ["晋中数据直达", "临汾数据直达"], first.folder.relative == "数据直达",
              fileInfo(archive.appendingPathComponent(old).path) != nil else { throw SyncError.message("规则草稿或历史归档范围不符") }

        controller.showPage(.general)
        let menuItem = controller.statusItem.menu!.item(withTitle: "手动整理…")!
        _ = NSApp.sendAction(menuItem.action!, to: menuItem.target, from: menuItem)
        guard let manual = controller.organizationWindow, manual.view.window === controller.window,
              controller.organizationMode.selectedSegment == 1 else { throw SyncError.message("菜单没有打开内嵌手动整理") }
        try wait("手动页加载文件列表") { manual.fixtureFiles.contains { $0.name == picked } }
        try manual.reviewTrashConfirmation(fileName: picked)
        guard fileInfo(archive.appendingPathComponent(picked).path) != nil else {
            throw SyncError.message("取消废纸篓操作后，样本归档应留在原位")
        }
        print("隔离手动整理窗口：废纸篓入口只在选中文件后启用，取消后保留文件和选择")
        if let manualScreenshot, #available(macOS 14.4, *) {
            try manual.fixtureSelectFile(picked)
            try captureFixtureWindow(controller.window, to: manualScreenshot)
        }
        let finderFolder = "业务资料"
        let newFolder = "专题资料"
        let folderTarget = archive.appendingPathComponent("\(finderFolder)/\(newFolder)")
        try FileManager.default.createDirectory(at: archive.appendingPathComponent(finderFolder), withIntermediateDirectories: false)
        try manual.reviewNewFolder(fileName: folderSample, parent: finderFolder, name: newFolder,
                                   screenshot: manualScreenshot?.deletingPathExtension().appendingPathExtension("new-folder.png")) {
            guard fileInfo(folderTarget.path)?.directory == true,
                  fileInfo(archive.appendingPathComponent(folderSample).path) != nil,
                  fileInfo(folderTarget.appendingPathComponent(folderSample).path) == nil else {
                throw SyncError.message("新建文件夹应等待用户确认后才移动归档入口")
            }
        }
        try wait("确认移动后检查文件列表") { !manual.fixtureFiles.contains { $0.name == folderSample } }
        guard let original = try readFileInfo(month.appendingPathComponent(folderSample).path),
              try readFileInfo(folderTarget.appendingPathComponent(folderSample).path)?.identity == original.identity else {
            throw SyncError.message("新建文件夹后移动应保留样本原件及归档身份")
        }
        try manual.fixtureMoveAndCreateRule(fileName: picked, folder: "合同")
        try wait("手动移动打开共用草稿") { controller.ruleEditor.fixtureSheet != nil }
        controller.ruleEditor.generateFixtureDraft("文件名同时包含采购和盖章，移到刚才选的文件夹")
        try wait("生成全部关键词草稿") { controller.ruleEditor.fixtureDraftReady }
        if let manualScreenshot, #available(macOS 14.4, *) {
            try captureFixtureWindow(controller.window, to: manualScreenshot.deletingPathExtension().appendingPathExtension("draft.png"))
        }
        controller.ruleEditor.saveFixtureDraft()
        let manualTarget = archive.appendingPathComponent("合同").appendingPathComponent(picked)
        try wait("确认后完成手动移动") { fileInfo(manualTarget.path) != nil }
        controller.organizationMode.selectedSegment = 0
        controller.changeOrganizationMode(nil)
        try wait("规则页显示两个入口创建的规则") { controller.rulesView.fixtureRules.count == 2 }
        guard controller.rulesView.fixtureRules.contains(where: { $0.match == .all && $0.keywords == ["采购", "盖章"] }) else {
            throw SyncError.message("手动入口未保存全部匹配条件")
        }
        if let automaticScreenshot, #available(macOS 14.4, *) {
            try captureFixtureWindow(controller.window, to: automaticScreenshot)
        }
        controller.topicSettings.disconnect.performClick(nil)
        try wait("断开合成模型") { controller.topicSettings.disconnect.isHidden && controller.topicSettings.refresh.isEnabled }
        controller.showManualOrganization(nil)
        try wait("手动页已加载且没有配置模型") {
            manual.fixtureTopicRoute == nil && manual.fixtureFiles.contains { $0.name == localDraftFile }
        }
        try manual.fixtureMoveAndCreateRule(fileName: localDraftFile, folder: "法人库")
        try wait("打开离线规则草稿") { controller.ruleEditor.fixtureSheet != nil }
        controller.ruleEditor.generateFixtureDraft("包含法人库、法人综合库")
        guard controller.ruleEditor.fixtureDraftReady,
              controller.ruleEditor.fixtureKeywords == ["法人库", "法人综合库"] else {
            throw SyncError.message("两项关键词应在无模型时生成草稿，并沿用已选目标")
        }
        controller.ruleEditor.saveFixtureDraft()
        try wait("确认后移到已选的法人库文件夹") {
            fileInfo(archive.appendingPathComponent("法人库").appendingPathComponent(localDraftFile).path) != nil
        }

        let cases: [(String, String)] = [
            ("晋中数据直达-方案.pdf", "数据直达"), ("临汾数据直达-规范.pdf", "数据直达"),
            ("临汾数据直达-晋中数据直达-汇报.pdf", "数据直达"),
            ("采购盖章-合同.pdf", "合同"), ("临汾数据直达-采购盖章.pdf", ""),
            ("采购未审-计划.pdf", ""), ("无匹配.txt", "")
        ]
        for (name, _) in cases { try write(name) }
        worker.wake()
        try wait("新文件唯一命中、重复关键词与多规则冲突") {
            cases.allSatisfy { name, folder in fileInfo(archive.appendingPathComponent(folder).appendingPathComponent(name).path) != nil }
        }
        for (name, folder) in cases + [(picked, "合同"), (localDraftFile, "法人库"), (old, "")] {
            guard try readFileInfo(archive.appendingPathComponent(folder).appendingPathComponent(name).path)?.identity
                == readFileInfo(month.appendingPathComponent(name).path)?.identity else {
                throw SyncError.message("归档入口和样本原件的身份不一致")
            }
        }

        let saved = try TopicSuggestionStore(url: trial.appendingPathComponent("topic-suggestions.sqlite"))
        let savedRules = try saved.organizationRules(accountID: accountID)
        guard savedRules.count == 3,
              savedRules.contains(where: { $0.match == .any && $0.folder.relative == "法人库"
                                          && $0.keywords == ["法人库", "法人综合库"] }),
              try saved.organizationRules(accountID: "unrelated").isEmpty, saved.route == nil else {
            throw SyncError.message("规则未独立于模型持久化，或跨账号可见")
        }
        let target = archive.appendingPathComponent("数据直达")
        try FileManager.default.moveItem(at: target, to: archive.appendingPathComponent("改名后的目标"))
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let changedDestination = "临汾数据直达-目标变化.pdf"
        try write(changedDestination)
        worker.wake()
        try wait("同名替换目标后保留原位") { fileInfo(archive.appendingPathComponent(changedDestination).path) != nil }
        guard fileInfo(target.appendingPathComponent(changedDestination).path) == nil else {
            throw SyncError.message("规则向身份不符的同名目录移动了文件")
        }
        print("隔离规则验收通过：双入口草稿、离线关键词列表、确认持久化、单/多命中、既有归档和目标身份")
    }

    func reviewFileOrganization(route: MagpieTopicRoute, screenshot: URL?) throws {
        func wait(_ message: String, _ condition: () -> Bool) throws {
            let deadline = Date().addingTimeInterval(5)
            while !condition() && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
            guard condition() else { throw SyncError.message(message) }
        }
        guard let tab = navigation[.organization],
              let menuItem = statusItem.menu?.item(withTitle: "手动整理…"), let menuAction = menuItem.action else {
            throw SyncError.message("缺少文件整理侧栏或手动整理入口")
        }
        tab.performClick(nil)
        try wait("自动整理页没有打开") { !self.automaticOrganization.isHidden && self.rulesView.fixtureCanCreate && self.topicSettings.refresh.isEnabled }
        topicSettings.refresh.performClick(nil)
        try wait("未读到合成模型") { self.topicSettings.model.isEnabled && self.topicSettings.model.numberOfItems == 2 }
        topicSettings.model.selectItem(at: 1)
        topicSettings.model.sendAction(topicSettings.model.action, to: topicSettings.model.target)
        try wait("未保存合成模型") { self.topicSettings.disconnect.isEnabled }
        organizationMode.selectedSegment = 1
        changeOrganizationMode(nil)
        guard let manual = organizationWindow else { throw SyncError.message("手动整理页缺失") }
        try wait("设置窗口未加载手动整理") { manual.view.window === self.window && !manual.view.isHidden && manual.fixtureTopicRoute == route }
        showPage(.general)
        guard NSApp.sendAction(menuAction, to: menuItem.target, from: menuItem),
              selectedPage == .organization, organizationMode.selectedSegment == 1,
              manual.view.window === window else { throw SyncError.message("菜单栏没有直达设置窗口内的手动整理页") }
        organizationMode.selectedSegment = 0
        changeOrganizationMode(nil)
        try wait("自动整理页没有恢复") { !self.automaticOrganization.isHidden && self.topicSettings.disconnect.isEnabled }
        if let screenshot, #available(macOS 14.4, *) { try captureFixtureWindow(window, to: screenshot) }
        topicSettings.disconnect.performClick(nil)
        try wait("未断开合成模型") { self.topicSettings.disconnect.isHidden && self.topicSettings.refresh.isEnabled }
        print("隔离界面：设置页和菜单栏都在同一窗口打开手动整理")
    }

    func reviewMenuStatus() {
        let good = snapshot!
        let menu = statusItem.menu!
        let openRootButton = actionButtons.first { $0.action == #selector(openRoot(_:)) }!
        precondition(!menu.items.contains { $0.action == #selector(openRoot(_:)) })
        precondition(statusItem.button?.image?.isTemplate == true)
        if Bundle.main.url(forResource: "MenuBarIcon", withExtension: "pdf") != nil {
            precondition(statusItem.button?.image?.size == NSSize(width: 19, height: 19))
        }
        precondition(menu.items.first === menuStatus && !menuStatus.isEnabled)
        let unconfigured = ApplicationSnapshot(root: nil, canChooseRoot: true, accounts: [], readOnly: [:], recoverable: [:], message: "请添加微信账号")
        render(unconfigured, error: nil)
        precondition(menuStatus.title == "等待设置" && !accountStatus.isHidden && menuProblem.isHidden && !openRootButton.isEnabled)
        var sample = good
        for (state, title) in [(ApplicationSyncStatus.waiting, "等待检查"), (.idle, "等待新文件"),
                               (.processing, "正在处理新文件"), (.paused, "新文件同步已暂停"), (.retrying, "正在重试")] {
            sample.syncStatus = state
            render(sample, error: nil)
            precondition(menuStatus.title == title && status.stringValue == title && menuProblem.isHidden)
        }
        render(nil, error: ApplicationSession.databaseBusyMessage)
        precondition(menuStatus.title == "正在重试" && menuProblem.isHidden && !openRootButton.isEnabled)
        sample.syncStatus = .savingLocationUnavailable
        render(sample, error: "保存位置授权失效")
        precondition(menuStatus.title == "无法访问保存位置" && !menuProblem.isHidden && !openRootButton.isEnabled)
        precondition(NSApp.sendAction(menuProblem.action!, to: menuProblem.target, from: menuProblem))
        precondition(!generalPage.isHidden && !rootFeedback.isHidden)
        render(good, error: nil)
        precondition(menuProblem.isHidden && rootFeedback.isHidden && openRootButton.isEnabled)
        showPage(.accounts)
    }

    @available(macOS 14.4, *)
    func captureOwnWindow(_ output: URL) throws {
        try captureFixtureWindow(window, to: output)
    }

    @available(macOS 14.4, *)
    func captureGeneralSettings(_ output: URL) throws {
        showPage(.general); window.contentView!.layoutSubtreeIfNeeded()
        try captureOwnWindow(output)
        showPage(.accounts)
    }

    func writeGeneralPreview(_ output: URL) throws {
        showPage(.general); window.contentView!.layoutSubtreeIfNeeded()
        let content = window.contentView!
        try content.dataWithPDF(inside: content.bounds).write(to: output)
        window.appearance = NSAppearance(named: .darkAqua)
        content.layoutSubtreeIfNeeded()
        try content.dataWithPDF(inside: content.bounds).write(to: output.deletingPathExtension().appendingPathExtension("dark.pdf"))
        window.appearance = nil
        showPage(.accounts); content.layoutSubtreeIfNeeded()
    }

    func reviewSettingsLayout() throws {
        // Both appearances and page sizes use the same geometry and semantic controls.
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            for size in [Self.defaultSettingsSize, Self.minimumSettingsSize] {
                window.setContentSize(size)
                for selection in SettingsPage.allCases {
                    showPage(selection); window.contentView!.layoutSubtreeIfNeeded()
                    let page = pageView(selection)
                    guard page.frame.minY >= 0, page.frame.maxY <= page.superview!.bounds.height + 1,
                          page.arrangedSubviews.filter({ !$0.isHidden }).allSatisfy({ $0.frame.minY >= -1 && $0.frame.maxY <= page.bounds.height + 1 }) else {
                        throw SyncError.message("设置页面超出窗口范围：\(selection.title)")
                    }
                    func check(_ view: NSView) throws {
                        if view.isHidden { return }
                        if let stack = view as? NSStackView, stack.orientation == .horizontal {
                            for child in stack.arrangedSubviews where !child.isHidden {
                                guard child.frame.minX >= -2, child.frame.maxX <= stack.bounds.width + 2 else {
                                    throw SyncError.message("设置行超出窗口范围")
                                }
                                if let button = child as? NSButton, !(button is NSPopUpButton) {
                                    guard button.frame.width + 1 >= button.fittingSize.width else {
                                        throw SyncError.message("按钮文字被压缩：\(button.title)")
                                    }
                                }
                            }
                        }
                        for child in view.subviews { try check(child) }
                    }
                    try check(page)
                    let body = pageScroll.superview!
                    let bodyFrame = body.convert(body.bounds, to: window.contentView!)
                    guard abs(bodyFrame.minX - 200) < 1, abs(bodyFrame.maxX - window.contentView!.bounds.width) < 1,
                          abs(page.bounds.width - (body.bounds.width - 64)) < 2 else {
                        throw SyncError.message("设置内容没有填满右侧区域")
                    }
                    let visible = page.convert(page.bounds, to: pageScroll.contentView)
                    guard abs(visible.minY - 28) <= 2, visible.maxY <= pageScroll.contentView.bounds.height + 1,
                          pageScroll.documentView!.bounds.height <= pageScroll.contentView.bounds.height + 1 else {
                        throw SyncError.message("设置初始内容未完整显示或未从顶部开始")
                    }
                    precondition(navigation.allSatisfy { page, button in button.state == (page == selection ? .on : .off) })
                    precondition(pageTitle.stringValue == selection.title)
                }
            }
        }
        window.appearance = nil
        window.setContentSize(Self.defaultSettingsSize); showPage(.accounts)
        window.contentView!.layoutSubtreeIfNeeded()
        precondition(accountPicker.titleOfSelectedItem == "sample_account_2070")
        precondition(syncSwitch.state == .on && syncSwitch.isEnabled)
        precondition(actionButtons.allSatisfy { !$0.title.contains("备注") && !$0.title.contains("暂停") })
        precondition(more.menu?.items.contains { $0.action == #selector(removeAccount(_:)) } == true)
        let good = snapshot!
        var removed = good.accounts[0]; removed.removedAt = 1
        render(ApplicationSnapshot(root: good.root, canChooseRoot: false, accounts: [removed], readOnly: good.readOnly, recoverable: good.recoverable, message: "停止管理"), error: nil)
        precondition(accountInfo.stringValue == good.root!.url.appendingPathComponent(removed.archiveRelative).path)
        precondition(!syncSwitch.isEnabled && more.isEnabled)
        precondition(more.menu?.items.first { $0.action == #selector(authorizeAccount(_:)) }?.title == "恢复管理此账号…")
        precondition(more.menu?.items.first { $0.action == #selector(removeAccount(_:)) }?.isEnabled == false)
        render(good, error: nil)
        render(ApplicationSnapshot(root: nil, canChooseRoot: true, accounts: [], readOnly: [:], recoverable: [:], message: "先添加微信账号"), error: nil)
        precondition(!allowWeChat.isHidden && allowWeChat.isEnabled && managedAccountGroup.isHidden)
        precondition(!syncSwitch.isEnabled && !more.isEnabled)
        render(good, error: nil)
    }

    func prepareManualPreview() {
        manualPreviewOnly = true
        window.title = "微信文件同步 · 临时样本预览"
        status.stringValue = "临时预览 · 操作不会写入配置"
        statusItem.button?.toolTip = "临时样本界面预览"
        // Preserve normal control appearance while removing every action that can reach real configuration.
        let topicControls: [NSControl] = [organizationMode, topicSettings.model, topicSettings.refresh, topicSettings.disconnect]
        for control in actionButtons.map({ $0 as NSControl }) + [syncSwitch, login, more] + topicControls {
            control.target = nil; control.action = nil
        }
        for item in more.menu?.items.dropFirst() ?? [] { item.isEnabled = false; item.target = nil; item.action = nil }
        accountPicker.target = nil; accountPicker.action = nil
        statusItem.menu?.autoenablesItems = false
        for item in statusItem.menu?.items ?? [] where item.action == #selector(showManualOrganization(_:)) {
            item.isEnabled = false; item.target = nil; item.action = nil
        }
        precondition(actionButtons.allSatisfy { $0.target == nil && $0.action == nil })
        precondition([syncSwitch, login].allSatisfy { $0.target == nil && $0.action == nil })
        precondition(accountPicker.target == nil && accountPicker.action == nil)
        precondition(more.menu?.items.dropFirst().allSatisfy { $0.target == nil && $0.action == nil } == true)
    }

    func reviewReadFailureState(_ good: ApplicationSnapshot) {
        render(nil, error: "状态读取失败：临时注入")
        precondition(status.stringValue == "需要处理" && setupFeedback.stringValue.contains("状态读取失败") && !syncSwitch.isEnabled)
        precondition(actionButtons.allSatisfy { !$0.isEnabled })
        render(nil, error: nil)
        precondition(status.stringValue == "需要处理" && setupFeedback.stringValue.contains("状态读取失败"),
                     "本地刷新不能将读库错误变回旧的正常状态")
        render(good, error: nil)
        precondition(syncSwitch.isEnabled && status.stringValue != "需要处理")
    }
}

private func desktopWorkerReviewTest(temporary: URL) throws {
    let root = temporary.appendingPathComponent("worker-root")
    let source = temporary.appendingPathComponent("worker-source")
    for url in [root, source] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    let month = source.appendingPathComponent("2026-11")
    try FileManager.default.createDirectory(at: month, withIntermediateDirectories: false)
    for number in 0..<12 { try Data("history".utf8).write(to: month.appendingPathComponent("history-\(number).txt")) }
    let database = temporary.appendingPathComponent("worker-state/state.sqlite")
    let worker = DesktopWorker(makeSession: {
        let session = try ApplicationSession(database: database, rootAuthorization: { DirectoryLease(url: $0.url) }, sourceAuthorization: { DirectoryLease(url: $0.sourceURL) })
        try session.store.enableArchive()
        let manager = AccountManager(repository: session.store.accounts)
        try manager.configureRoot(root, bookmark: nil)
        _ = try manager.add(source: source, name: "queue-fixture", bookmark: nil)
        _ = try session.store.accounts.scalar("PRAGMA busy_timeout = 0")
        return session
    }, scanInterval: 0.2)
    var healthy = false, databaseBusy = false, readFailed = false, corruptCompleted = false
    var lastMessage: String?
    var history: HistoricalBatchProgress?
    worker.update = { value, error in
        lastMessage = error ?? value?.message
        healthy = value?.syncStatus == .idle && error == nil
        history = value?.historicalArchive
        if value == nil && error == ApplicationSession.databaseBusyMessage { databaseBusy = true }
        if value == nil && error?.contains("状态读取失败") == true { readFailed = true }
    }
    func wait(_ step: String, _ condition: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if condition() { return }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        throw SyncError.message("串行会话测试超时（\(step)）：\(lastMessage ?? "无状态")")
    }
    worker.start()
    try wait("启动并完成首次扫描") { healthy }
    var batch: String?
    worker.perform({ session in
        guard let account = try session.store.accounts.accounts().first else { throw SyncError.message("缺少临时账号") }
        let dates = ISO8601DateFormatter()
        guard let start = dates.date(from: "2026-11-01T00:00:00Z"), let end = dates.date(from: "2026-11-30T00:00:00Z") else {
            throw SyncError.message("临时批次日期无效")
        }
        let preview = try session.previewHistoricalArchive(accountID: account.id,
            filter: HistoricalArchiveFilter(start: start, end: end, timeZone: .gmt))
        let id = try session.startHistoricalArchive(preview)
        try session.pauseHistoricalArchive(id)
        return id
    }) { result in batch = try? result.get() }
    try wait("批次开始后暂停") { batch != nil && history?.state == .paused && history?.processed == 0 }
    guard let batch else { throw SyncError.message("临时批次未保存") }
    worker.perform({ try $0.resumeHistoricalArchive(batch) }) { _ in }
    try wait("无窗口时继续处理批次") { history?.state == .completed && history?.archived == 12 }

    let blocker = try SQLiteConnection(url: database)
    try blocker.execute("BEGIN EXCLUSIVE TRANSACTION")
    do {
        defer { try? blocker.execute("ROLLBACK") }
        try wait("运行时识别数据库占用") { databaseBusy }
    }
    try wait("从运行时占用恢复") { healthy }

    worker.perform({ session in try session.store.accounts.execute("ALTER TABLE entities RENAME TO broken_entities") }) { _ in corruptCompleted = true }
    try wait("处理读库故障") { corruptCompleted }
    guard readFailed else { throw SyncError.message("读库错误被隐藏为旧的正常状态") }
    let started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
    var actionCompleted = false, stopped = false
    worker.perform({ session in
        try session.store.accounts.execute("ALTER TABLE broken_entities RENAME TO entities")
        started.signal()
        guard release.wait(timeout: .now() + 5) == .success else { throw SyncError.message("测试释放超时") }
        return true
    }) { result in if case .success = result { actionCompleted = true } }
    try wait("退出前的动作开始") { started.wait(timeout: .now()) == .success }
    worker.stop { stopped = true }
    precondition(!stopped)
    release.signal()
    try wait("退出完成") { stopped }
    guard actionCompleted else { throw SyncError.message("退出没有等待已排队动作") }
    let fresh = try ApplicationSession(database: database, rootAuthorization: { DirectoryLease(url: $0.url) }, sourceAuthorization: { DirectoryLease(url: $0.sourceURL) })
    withExtendedLifetime(fresh) {}
    print("临时串行会话：运行时数据库占用可恢复，读库故障及退出写锁检查通过")
}

#endif
