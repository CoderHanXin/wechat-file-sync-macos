import AppKit

final class ManualOrganizationWindow: NSWindowController, NSWindowDelegate, NSSearchFieldDelegate,
                                      NSTableViewDataSource, NSTableViewDelegate {
    typealias BatchClassifier = @Sendable ([String], MagpieTopicRoute) async throws -> [Int: ArchiveTopicSuggestion]

    private struct SuggestionSaveError: Error {}
    private static let newFolderResponse = NSApplication.ModalResponse(rawValue: 2_001)

    private enum TopicFilter: Equatable {
        case all, noTopic, topic(String)

        var title: String {
            switch self {
            case .all: "全部文件"
            case .noTopic: "无主题"
            case .topic(let name): name == "全部文件" || name == "无主题" ? "主题：\(name)" : name
            }
        }
    }

    private let worker: DesktopWorker
    private let ruleEditor: ArchiveRuleEditor?
    let view = NSView()
    private let classify: DesktopTopics.Classifier
    private let classifyBatch: BatchClassifier
    private let accountPicker = NSPopUpButton()
    private let search = NSSearchField()
    private let include = NSButton(checkboxWithTitle: "包含子文件夹", target: nil, action: nil)
    private let themePicker = NSPopUpButton()
    private let table = NSTableView()
    private let summary = NSTextField(wrappingLabelWithString: "")
    private let status = NSTextField(wrappingLabelWithString: "")
    private let details = NSButton(title: "查看整理问题…", target: nil, action: nil)
    private var inspect: NSButton!
    private var generate: NSButton!
    private var apply: NSButton!
    private var assign: NSButton!
    private var trash: NSButton!
    private var scope: ArchiveOrganizationScope?
    private var suggestions: [String: ArchiveTopicSuggestion] = [:]
    private var visibleFiles: [ArchiveOrganizationFile] = []
    private var topicFilters: [TopicFilter] = [.all, .noTopic]
    private var route: MagpieTopicRoute?
    private var generationTask: Task<Void, Never>?
    private var checking = false
    private var organizing = false
    private var loadingAccounts = false
    private var issues: [String] = []
    private var requestedAccount: String?
    private weak var movePicker: NSPopUpButton?
    private weak var moveRuleOption: NSButton?
    private weak var moveConfirmation: NSButton?

    init(worker: DesktopWorker, ruleEditor: ArchiveRuleEditor? = nil,
         classifier: DesktopTopics.Classifier? = nil, batchClassifier: BatchClassifier? = nil) {
        self.worker = worker
        self.ruleEditor = ruleEditor
        let client = MagpieTopics()
        classify = classifier ?? { try await client.suggest(filename: $0, route: $1) }
        classifyBatch = batchClassifier ?? { try await client.suggestBatch(filenames: $0, route: $1) }
        let standalone: NSWindow?
        if ruleEditor == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 495),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            window.title = "手动整理"
            window.minSize = NSSize(width: 765, height: 385)
            window.isReleasedWhenClosed = false
            standalone = window
        } else { standalone = nil }
        super.init(window: standalone)
        standalone?.contentView = view
        standalone?.delegate = self
        buildView()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func open(accountID: String?) {
        if ruleEditor != nil {
            if selectedAccount == nil { requestedAccount = accountID }
            loadSettings()
            return
        }
        if window?.isVisible != true {
            if !busy {
                requestedAccount = accountID
                include.state = .off
                search.stringValue = ""
                invalidateScope()
            }
            window?.center()
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        loadSettings()
    }

    func windowWillClose(_ notification: Notification) {
        generationTask?.cancel()
    }

    func loadSettings() {
        guard !loadingAccounts else { return }
        loadingAccounts = true
        renderControls()
        worker.topicSnapshot { [weak self] result in
            guard let self else { return }
            self.loadingAccounts = false
            switch result {
            case .success(let snapshot):
                if self.route != snapshot.settings?.route { self.generationTask?.cancel() }
                self.route = snapshot.settings?.route
                let previous = self.selectedAccount
                let requested = self.requestedAccount ?? previous
                self.requestedAccount = nil
                if self.accountPicker.itemArray.compactMap({ $0.representedObject as? String }) != snapshot.accounts.map(\.id) {
                    self.accountPicker.removeAllItems()
                    for account in snapshot.accounts {
                        let item = NSMenuItem(title: WeChatDirectories.displayName(source: account.sourceURL), action: nil, keyEquivalent: "")
                        item.representedObject = account.id
                        self.accountPicker.menu?.addItem(item)
                    }
                }
                if let match = self.accountPicker.itemArray.first(where: { $0.representedObject as? String == requested }) {
                    self.accountPicker.select(match)
                } else if self.accountPicker.numberOfItems > 0 {
                    self.accountPicker.selectItem(at: 0)
                }
                if previous != self.selectedAccount {
                    self.generationTask?.cancel()
                    self.invalidateScope()
                }
                if self.selectedAccount == nil {
                    self.status.stringValue = "请先添加要整理的微信账号。"
                } else if self.scope == nil {
                    self.loadScope(afterAction: nil)
                }
            case .failure:
                self.status.stringValue = "暂时无法读取微信账号，请稍后重试。"
            }
            self.renderControls()
        }
    }

    private var busy: Bool { checking || organizing || generationTask != nil }
    private var selectedAccount: String? { accountPicker.selectedItem?.representedObject as? String }
    private var selectedFiles: [ArchiveOrganizationFile] {
        table.selectedRowIndexes.compactMap { visibleFiles.indices.contains($0) ? visibleFiles[$0] : nil }
    }
    private var filteredFiles: [ArchiveOrganizationFile] {
        scope?.filteredFiles(includeSubfolders: include.state == .on, keyword: search.stringValue) ?? []
    }
    private var actionFiles: [ArchiveOrganizationFile] {
        let selected = selectedFiles
        return selected.isEmpty ? visibleFiles : selected
    }

    private func buildView() {
        func button(_ title: String, _ action: Selector) -> NSButton {
            NSButton(title: title, target: self, action: action)
        }
        func row(_ views: [NSView]) -> NSStackView {
            let row = NSStackView(views: views)
            row.spacing = 8
            row.alignment = .centerY
            return row
        }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let bottomSpacer = NSView()
        bottomSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        inspect = button("刷新", #selector(checkScope))
        generate = button("识别文件主题", #selector(generateSuggestions))
        apply = button("按建议移动", #selector(applySuggestions))
        assign = button("移到指定文件夹…", #selector(chooseDestination))
        trash = button("移到废纸篓…", #selector(confirmTrash))
        details.target = self
        details.action = #selector(showIssues)
        accountPicker.setAccessibilityLabel("微信账号")
        accountPicker.target = self
        accountPicker.action = #selector(accountChanged)
        accountPicker.widthAnchor.constraint(lessThanOrEqualToConstant: 175).isActive = true
        include.target = self
        include.action = #selector(filtersChanged)
        search.placeholderString = "筛选文件名"
        search.setAccessibilityLabel("筛选文件名")
        search.delegate = self
        search.target = self
        search.action = #selector(filtersChanged)
        search.widthAnchor.constraint(greaterThanOrEqualToConstant: 125).isActive = true
        themePicker.setAccessibilityLabel("按建议主题筛选")
        themePicker.widthAnchor.constraint(lessThanOrEqualToConstant: 210).isActive = true
        themePicker.target = self
        themePicker.action = #selector(changeTheme)
        let heading = row([NSTextField(labelWithString: "微信账号"), accountPicker, search, include, inspect])
        let top = row([spacer, summary])
        let tools = row(ruleEditor == nil ? [generate, themePicker, bottomSpacer, assign, apply] : [trash, bottomSpacer, assign])
        let feedback = row([status, details])
        status.setContentHuggingPriority(.defaultLow, for: .horizontal)
        status.textColor = .secondaryLabelColor
        status.maximumNumberOfLines = 2

        for (id, title, width) in [("file", "文件名", 330.0), ("folder", "当前位置", 225.0), ("topic", "建议目标文件夹", 235.0)] {
            if id == "topic" && ruleEditor != nil { continue }
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title
            column.width = width
            column.minWidth = 105
            table.addTableColumn(column)
        }
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.rowHeight = 24
        table.dataSource = self
        table.delegate = self
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = table
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 150).isActive = true

        let body = NSStackView(views: [heading, top, scroll, tools, feedback])
        body.orientation = .vertical
        body.spacing = 10
        body.alignment = .leading
        body.translatesAutoresizingMaskIntoConstraints = false
        let content = view
        content.addSubview(body)
        let horizontal: CGFloat = ruleEditor == nil ? 20 : 0
        let vertical: CGFloat = ruleEditor == nil ? 18 : 0
        NSLayoutConstraint.activate([
            body.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: horizontal),
            body.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -horizontal),
            body.topAnchor.constraint(equalTo: content.topAnchor, constant: vertical),
            body.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -vertical)
        ] + [heading, top, scroll, tools, feedback].map { $0.widthAnchor.constraint(equalTo: body.widthAnchor) })
        invalidateScope()
    }

    func controlTextDidChange(_ obj: Notification) { filtersChanged() }

    @objc private func accountChanged() {
        invalidateScope()
        loadScope(afterAction: nil)
    }

    @objc private func filtersChanged() { reloadThemes() }

    private func invalidateScope() {
        scope = nil
        suggestions = [:]
        issues = []
        status.stringValue = ""
        reloadThemes()
    }

    @objc private func checkScope() { loadScope(afterAction: nil) }

    private func loadScope(afterAction: String?) {
        guard !busy, let account = selectedAccount else { return }
        checking = true
        status.stringValue = "正在读取归档文件…"
        renderControls()
        worker.organizationScope(accountID: account, includeSuggestions: ruleEditor == nil) { [weak self] result in
            guard let self else { return }
            self.checking = false
            guard self.selectedAccount == account else {
                self.loadScope(afterAction: nil)
                self.renderControls()
                return
            }
            switch result {
            case .success(let value):
                self.scope = value.scope
                self.suggestions = value.cached
                self.route = value.route
                self.status.stringValue = afterAction ?? ""
                if afterAction != nil { self.table.deselectAll(nil) }
                else { self.issues = [] }
            case .failure(let error):
                self.status.stringValue = (afterAction.map { $0 + " " } ?? "") + String(describing: error)
            }
            self.reloadThemes()
        }
    }

    @objc private func generateSuggestions() {
        guard !busy, let account = selectedAccount, let route, scope != nil else { return }
        let targets = actionFiles
        var seen = Set<String>()
        let jobs = targets.filter { file in
            let suggestion = suggestions[file.name]
            return (suggestion == nil || suggestion == .unavailable) && seen.insert(file.name).inserted
        }
        guard !jobs.isEmpty else {
            status.stringValue = "所选范围已有主题建议。"
            return
        }
        status.stringValue = "正在识别主题 0/\(jobs.count)…"
        generationTask = Task { @MainActor [weak self] in
            await self?.recognizeTopics(jobs, accountID: account, route: route)
        }
        renderControls()
    }

    private func recognizeTopics(_ jobs: [ArchiveOrganizationFile], accountID: String, route: MagpieTopicRoute) async {
        var retry: [ArchiveOrganizationFile] = []
        var message = "主题识别完成。"
        defer {
            generationTask = nil
            if selectedAccount == accountID { status.stringValue = Task.isCancelled ? "已停止识别主题。" : message }
            reloadThemes()
        }
        do {
            for start in stride(from: 0, to: jobs.count, by: MagpieTopics.manualBatchLimit) {
                try Task.checkCancellation()
                let end = min(start + MagpieTopics.manualBatchLimit, jobs.count)
                let batch = jobs[start..<end]
                let matches: [Int: ArchiveTopicSuggestion]
                do { matches = try await classifyBatch(batch.map(\.name), route) }
                catch MagpieTopicError.invalidOutput { matches = [:] }

                var verified: [(ArchiveOrganizationFile, ArchiveTopicSuggestion)] = []
                for (offset, file) in batch.enumerated() {
                    if let suggestion = matches[offset + 1], suggestion != .unavailable {
                        verified.append((file, suggestion))
                    } else {
                        retry.append(file)
                    }
                }
                try await preserveSuggestions(verified, accountID: accountID)
                if selectedAccount == accountID { status.stringValue = "正在识别主题 \(end)/\(jobs.count)…" }
                reloadThemes()
            }

            var unavailable = 0
            for (offset, file) in retry.enumerated() {
                try Task.checkCancellation()
                if selectedAccount == accountID { status.stringValue = "正在补跑主题识别 \(offset)/\(retry.count)…" }
                let suggestion: ArchiveTopicSuggestion
                do {
                    let topic = try await classify(file.name, route)
                    suggestion = topic.map(ArchiveTopicSuggestion.topic) ?? .unknown
                } catch MagpieTopicError.invalidOutput {
                    suggestion = .unavailable
                    unavailable += 1
                }
                try await preserveSuggestions([(file, suggestion)], accountID: accountID)
                reloadThemes()
            }
            if unavailable > 0 { message = "主题识别完成，\(unavailable) 份未能生成建议。" }
        } catch is SuggestionSaveError {
            message = "建议可在当前窗口使用，暂时无法保存，已停止继续识别。"
        } catch {
            message = "Magpie 暂不可用，已保留本次得到的建议。"
        }
    }

    private func preserveSuggestions(_ results: [(ArchiveOrganizationFile, ArchiveTopicSuggestion)], accountID: String) async throws {
        if selectedAccount == accountID {
            for (file, suggestion) in results { suggestions[file.name] = suggestion }
        }
        let verified = results.filter { $0.1 != .unavailable }
        guard !verified.isEmpty else { return }
        do { try await worker.saveOrganizationSuggestions(accountID: accountID, suggestions: verified) }
        catch { throw SuggestionSaveError() }
    }

    @objc private func changeTheme() {
        updateVisibleFiles(filteredFiles)
        renderControls()
    }

    private var selectedTopicFilter: TopicFilter {
        let index = themePicker.indexOfSelectedItem
        return topicFilters.indices.contains(index) ? topicFilters[index] : .all
    }

    private func reloadThemes() {
        let previous = selectedTopicFilter
        let files = filteredFiles
        let themes = Set(files.compactMap { file -> String? in
            guard case .topic(let topic) = suggestions[file.name] else { return nil }
            return topic
        }).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        topicFilters = [.all, .noTopic] + themes.map(TopicFilter.topic)
        themePicker.removeAllItems()
        for filter in topicFilters { themePicker.addItem(withTitle: filter.title) }
        themePicker.selectItem(at: topicFilters.firstIndex(of: previous) ?? 0)
        updateVisibleFiles(files)
        renderControls()
    }

    private func updateVisibleFiles(_ files: [ArchiveOrganizationFile]) {
        let selection = Set(selectedFiles.map(\.entityID))
        switch selectedTopicFilter {
        case .all:
            visibleFiles = files
        case .noTopic:
            visibleFiles = files.filter { file in
                if case .topic = suggestions[file.name] { return false }
                return true
            }
        case .topic(let name):
            visibleFiles = files.filter { suggestions[$0.name] == .topic(name) }
        }
        table.reloadData()
        let remaining = IndexSet(visibleFiles.indices.filter { selection.contains(visibleFiles[$0].entityID) })
        table.selectRowIndexes(remaining, byExtendingSelection: false)
    }

    private func renderControls() {
        let canChange = !busy && !loadingAccounts
        accountPicker.isEnabled = canChange && accountPicker.numberOfItems > 0
        include.isEnabled = canChange && scope != nil
        search.isEnabled = canChange && scope != nil
        inspect.isEnabled = canChange && selectedAccount != nil
        generate.isEnabled = canChange && route != nil && !actionFiles.isEmpty
        generate.toolTip = route == nil ? "请先在「设置 → 文件整理」选择 Codex 模型。" : nil
        themePicker.isEnabled = canChange && scope != nil
        assign.isEnabled = canChange && !selectedFiles.isEmpty
        trash.isEnabled = assign.isEnabled
        apply.isEnabled = canChange && actionFiles.contains { file in
            if case .topic = suggestions[file.name] { return true }
            return false
        }
        details.isHidden = issues.isEmpty
        summary.stringValue = scope == nil ? "" : "显示 \(visibleFiles.count) 份，已选 \(selectedFiles.count) 份"
    }

    @objc private func applySuggestions() {
        let moves = actionFiles.compactMap { file -> ArchiveOrganizationMove? in
            guard case .topic(let topic) = suggestions[file.name] else { return nil }
            return ArchiveOrganizationMove(file: file, target: .topic(topic))
        }
        guard !moves.isEmpty, let window else { return }
        let alert = moveAlert(fileCount: moves.count)
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertFirstButtonReturn { self?.performMoves(moves) }
        }
    }

    @objc private func chooseDestination() {
        let files = selectedFiles
        guard !busy, !files.isEmpty, let window = view.window, window.attachedSheet == nil,
              let account = selectedAccount else { return }
        checking = true
        renderControls()
        worker.organizationFolders(accountID: account) { [weak self, weak window] result in
            guard let self else { return }
            self.checking = false
            self.renderControls()
            guard let window, self.canShowMoveSheet(in: window, account: account) else { return }
            switch result {
            case .success(let folders):
                self.showMoveSheet(in: window, account: account, files: files, folders: folders, selected: files[0].folder)
            case .failure(let error):
                self.status.stringValue = "暂时无法读取目标文件夹。\(error)"
            }
        }
    }

    private func canShowMoveSheet(in window: NSWindow, account: String) -> Bool {
        view.window === window && window.isVisible && window.attachedSheet == nil && selectedAccount == account
    }

    private func showMoveSheet(in window: NSWindow, account: String, files: [ArchiveOrganizationFile],
                               folders: [ArchiveOrganizationFolder], selected: String, createRule: Bool = false) {
        let alert = moveAlert(fileCount: files.count)
        let label = NSTextField(labelWithString: "选择文件夹")
        let picker = NSPopUpButton()
        picker.setAccessibilityLabel(label.stringValue)
        picker.widthAnchor.constraint(equalToConstant: 260).isActive = true
        for folder in folders {
            let item = NSMenuItem(title: folder.name, action: nil, keyEquivalent: "")
            item.indentationLevel = min(15, folder.indentation * 4)
            item.representedObject = folder.relative
            picker.menu?.addItem(item)
        }
        if let current = folders.firstIndex(where: { $0.relative == selected }) { picker.selectItem(at: current) }
        let newFolder = NSButton(title: "新建文件夹…", target: self, action: #selector(chooseNewFolder(_:)))
        let row = NSStackView(views: [label, picker, newFolder])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.frame.size = row.fittingSize
        let addRule = NSButton(checkboxWithTitle: "同时创建规则", target: nil, action: nil)
        if ruleEditor != nil {
            addRule.state = createRule ? .on : .off
            movePicker = picker
            moveRuleOption = addRule
            moveConfirmation = alert.buttons.first
            picker.target = self
            picker.action = #selector(updateMoveRuleOption)
            addRule.target = self
            addRule.action = #selector(updateMoveRuleOption)
            updateMoveRuleOption()
            let controls = NSStackView(views: [row, addRule])
            controls.orientation = .vertical
            controls.alignment = .leading
            controls.spacing = 10
            controls.frame.size = controls.fittingSize
            alert.accessoryView = controls
        } else {
            alert.accessoryView = row
        }
        alert.beginSheetModal(for: window) { [weak self, weak window] response in
            let index = picker.indexOfSelectedItem
            guard let self, let window, folders.indices.contains(index),
                  self.selectedAccount == account else { return }
            let destination = folders[index]
            if response == Self.newFolderResponse {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.canShowMoveSheet(in: window, account: account) else { return }
                    self.showNewFolderSheet(in: window, account: account, files: files, folders: folders,
                                            parent: destination, createRule: addRule.state == .on)
                }
                return
            }
            guard response == .alertFirstButtonReturn else { return }
            let moves = files.map { ArchiveOrganizationMove(file: $0, target: .existing(destination)) }
            if let editor = self.ruleEditor, addRule.state == .on {
                guard !destination.relative.isEmpty else {
                    self.status.stringValue = "创建规则时，请选择已有的子文件夹。"
                    return
                }
                let keyword = self.search.stringValue
                let route = self.route
                DispatchQueue.main.async { [weak self] in
                    editor.open(in: window, accountID: account, folders: folders, route: route, destination: destination,
                                keyword: keyword, movingCount: files.count) {
                        if self?.selectedAccount == account { self?.performMoves(moves) }
                    }
                }
            } else {
                self.performMoves(moves)
            }
        }
    }

    @objc private func chooseNewFolder(_ sender: NSButton) {
        guard let sheet = sender.window else { return }
        sheet.sheetParent?.endSheet(sheet, returnCode: Self.newFolderResponse)
    }

    private func showNewFolderSheet(in window: NSWindow, account: String, files: [ArchiveOrganizationFile],
                                    folders: [ArchiveOrganizationFolder], parent: ArchiveOrganizationFolder,
                                    createRule: Bool, input: String = "", error: String? = nil) {
        let alert = NSAlert()
        alert.messageText = "新建文件夹"
        let location = parent.relative.isEmpty ? ArchiveOrganizationFolder.rootName : parent.relative
        alert.informativeText = error.map { "位置：\(location)\n\($0)" } ?? "位置：\(location)"
        alert.addButton(withTitle: "创建")
        alert.addButton(withTitle: "返回").keyEquivalent = "\u{1b}"
        let name = NSTextField(string: input)
        name.placeholderString = "文件夹名称"
        name.setAccessibilityLabel("文件夹名称")
        name.frame = NSRect(x: 0, y: 0, width: 280, height: name.fittingSize.height)
        alert.accessoryView = name
        alert.window.initialFirstResponder = name
        alert.beginSheetModal(for: window) { [weak self, weak window] response in
            DispatchQueue.main.async {
                guard let self, let window, self.canShowMoveSheet(in: window, account: account) else { return }
                guard response == .alertFirstButtonReturn else {
                    self.showMoveSheet(in: window, account: account, files: files, folders: folders,
                                       selected: parent.relative, createRule: createRule)
                    return
                }
                let input = name.stringValue
                self.checking = true
                self.renderControls()
                self.worker.createOrganizationFolder(accountID: account, parent: parent, name: input) { [weak self, weak window] result in
                    guard let self else { return }
                    self.checking = false
                    self.renderControls()
                    guard let window, self.canShowMoveSheet(in: window, account: account) else { return }
                    switch result {
                    case .success(let folder):
                        let updated = (folders.filter { $0.relative != folder.relative } + [folder])
                            .sorted(by: ArchiveOrganizationFolder.precedes)
                        self.showMoveSheet(in: window, account: account, files: files, folders: updated,
                                           selected: folder.relative, createRule: createRule)
                    case .failure(let error):
                        self.showNewFolderSheet(in: window, account: account, files: files, folders: folders,
                                                parent: parent, createRule: createRule, input: input, error: "\(error)")
                    }
                }
            }
        }
    }

    @objc private func updateMoveRuleOption() {
        let validFolder = (movePicker?.indexOfSelectedItem ?? -1) > 0
        moveRuleOption?.isEnabled = validFolder
        if !validFolder { moveRuleOption?.state = .off }
        moveConfirmation?.title = moveRuleOption?.state == .on ? "下一步" : "移动"
    }

    private func moveAlert(fileCount: Int) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "移动 \(fileCount) 份文件"
        alert.addButton(withTitle: "移动")
        alert.addButton(withTitle: "返回")
        return alert
    }

    @objc private func confirmTrash() {
        let files = selectedFiles
        guard !busy, !files.isEmpty, let account = selectedAccount,
              let window = view.window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "将 \(files.count) 份归档文件移到废纸篓？"
        alert.informativeText = "微信里仍存在的原件会保留。"
        let confirm = alert.addButton(withTitle: "移到废纸篓")
        confirm.hasDestructiveAction = true
        confirm.keyEquivalent = ""
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn, self.selectedAccount == account else { return }
            self.performMoves(files.map { ArchiveOrganizationMove(file: $0, target: .trash) }, toTrash: true)
        }
    }

    private func performMoves(_ moves: [ArchiveOrganizationMove], toTrash: Bool = false) {
        guard !busy, !moves.isEmpty, let account = selectedAccount else { return }
        organizing = true
        issues = []
        status.stringValue = toTrash ? "正在移到废纸篓…" : "正在整理 \(moves.count) 份归档文件…"
        renderControls()
        worker.applyOrganization(accountID: account, moves: moves) { [weak self] result in
            guard let self else { return }
            self.organizing = false
            switch result {
            case .success(let moved):
                self.issues = moved.issues
                var report = toTrash
                    ? "已移到废纸篓 \(moved.moved) 份，需核对 \(moved.issues.count) 份。"
                    : "已移动 \(moved.moved) 份，已在目标位置 \(moved.alreadyThere) 份，需核对 \(moved.issues.count) 份。"
                if moved.notAttempted > 0 { report += " 还有 \(moved.notAttempted) 份待处理。" }
                self.loadScope(afterAction: report)
            case .failure(let error):
                self.status.stringValue = (toTrash ? "暂时无法移到废纸篓。" : "暂时无法整理。") + String(describing: error)
                self.renderControls()
            }
        }
    }

    @objc private func showIssues() {
        guard let window = view.window, !issues.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = "需核对 \(issues.count) 份归档"
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 460, height: 180))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let text = NSTextView(frame: scroll.bounds)
        text.isEditable = false
        text.string = issues.joined(separator: "\n")
        text.isVerticallyResizable = true
        text.textContainer?.widthTracksTextView = true
        scroll.documentView = text
        alert.accessoryView = scroll
        alert.addButton(withTitle: "关闭")
        alert.beginSheetModal(for: window)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { visibleFiles.count }

    func tableViewSelectionDidChange(_ notification: Notification) { renderControls() }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard visibleFiles.indices.contains(row) else { return nil }
        let file = visibleFiles[row]
        let value: String
        switch tableColumn?.identifier.rawValue {
        case "file": value = file.name
        case "folder": value = file.folder.isEmpty ? ArchiveOrganizationFolder.rootName : file.folder
        default: value = suggestions[file.name]?.title ?? ""
        }
        let label = NSTextField(labelWithString: value)
        label.lineBreakMode = .byTruncatingTail
        label.toolTip = value
        return label
    }
}

#if DESKTOP_TESTING
extension ManualOrganizationWindow {
    var fixtureTopicRoute: MagpieTopicRoute? { route }
    var fixtureFiles: [ArchiveOrganizationFile] { visibleFiles }
    func fixtureSelectFile(_ fileName: String) throws {
        table.selectRowIndexes(IndexSet(integer: try checkedRow(fileName)), byExtendingSelection: false)
    }

    func reviewTrashConfirmation(fileName: String) throws {
        table.deselectAll(nil)
        guard !trash.isEnabled else { throw SyncError.message("未选择归档时不应启用废纸篓入口") }
        try fixtureSelectFile(fileName)
        guard trash.isEnabled else { throw SyncError.message("已选归档却无法打开废纸篓确认") }
        trash.performClick(nil)
        var cancel: NSButton?
        try waitForFixture("打开废纸篓确认弹框") {
            guard let content = self.view.window?.attachedSheet?.contentView else { return false }
            cancel = self.fixtureControl(in: content) { $0.title == "取消" }
            let label: NSTextField? = self.fixtureControl(in: content) { $0.stringValue == "将 1 份归档文件移到废纸篓？" }
            let confirm: NSButton? = self.fixtureControl(in: content) { $0.title == "移到废纸篓" }
            return cancel != nil && label != nil && confirm?.hasDestructiveAction == true
        }
        cancel?.performClick(nil)
        try waitForFixture("取消废纸篓操作") { self.view.window?.attachedSheet == nil }
        guard selectedFiles.map(\.name) == [fileName] else { throw SyncError.message("取消后应保留原选择") }
    }

    func reviewNewFolder(fileName: String, parent: String, name: String, screenshot: URL?,
                         verifyBeforeMove: () throws -> Void) throws {
        try fixtureSelectFile(fileName)
        assign.performClick(nil)
        func picker() -> NSPopUpButton? {
            guard let content = view.window?.attachedSheet?.contentView else { return nil }
            return fixtureControl(in: content) { (_: NSPopUpButton) in true }
        }
        try waitForFixture("打开移动弹框并刷新目录") { picker() != nil }
        guard let destination = picker(), let item = destination.itemArray.first(where: { $0.representedObject as? String == parent }),
              let content = view.window?.attachedSheet?.contentView,
              let create: NSButton = fixtureControl(in: content, matching: { $0.title == "新建文件夹…" }) else {
            throw SyncError.message("未刷新 Finder 新建的目录，或未显示新建文件夹入口")
        }
        destination.select(item)
        create.performClick(nil)
        var field: NSTextField?
        try waitForFixture("打开新建文件夹弹框") {
            guard let content = self.view.window?.attachedSheet?.contentView else { return false }
            field = self.fixtureControl(in: content) { $0.placeholderString == "文件夹名称" }
            return field != nil
        }
        guard let content = view.window?.attachedSheet?.contentView,
              let confirm: NSButton = fixtureControl(in: content, matching: { $0.title == "创建" }) else {
            throw SyncError.message("未显示创建按钮")
        }
        field?.stringValue = name
        if let screenshot, let window = view.window, #available(macOS 14.4, *) {
            try captureFixtureWindow(window, to: screenshot)
        }
        confirm.performClick(nil)
        let selected = parent.isEmpty ? name : parent + "/" + name
        try waitForFixture("建好后选中目标并返回移动弹框") { picker()?.selectedItem?.representedObject as? String == selected }
        try verifyBeforeMove()
        guard selectedFiles.map(\.name) == [fileName], let content = view.window?.attachedSheet?.contentView,
              let move: NSButton = fixtureControl(in: content, matching: { $0.title == "移动" }) else {
            throw SyncError.message("新建文件夹后未保留文件选择及移动确认")
        }
        move.performClick(nil)
    }

    func fixtureMoveAndCreateRule(fileName: String, folder: String) throws {
        try fixtureSelectFile(fileName)
        assign.performClick(nil)
        try waitForFixture("打开内嵌手动整理的移动弹框") { self.view.window?.attachedSheet?.contentView != nil }
        guard let controls = view.window?.attachedSheet?.contentView,
              let picker: NSPopUpButton = fixtureControl(in: controls, matching: { (_: NSPopUpButton) in true }),
              let item = picker.itemArray.first(where: { $0.representedObject as? String == folder }),
              let check: NSButton = fixtureControl(in: controls, matching: { $0.title == "同时创建规则" }),
              let confirm: NSButton = fixtureControl(in: controls, matching: { $0.title == "移动" }) else {
            throw SyncError.message("移动弹框未提供创建规则入口")
        }
        picker.select(item)
        updateMoveRuleOption()
        check.performClick(nil)
        guard confirm.title == "下一步" else { throw SyncError.message("选择同时创建规则后应显示下一步") }
        confirm.performClick(nil)
    }


    func openFixture(accountID: String?) throws {
        open(accountID: accountID)
        try waitForFixture("打开后载入顶层文件") { self.scope != nil && self.inspect.isEnabled }
    }

    func reviewBatchGeneration(accountID: String, sampleCount: Int, checkFirstBatch: () throws -> Void) throws {
        defer { window?.close() }
        try openFixture(accountID: accountID)
        search.stringValue = "批量样本"
        filtersChanged()
        guard visibleFiles.count == sampleCount, generate.isEnabled else { throw SyncError.message("批量样本范围不符") }
        generate.performClick(nil)
        try waitForFixture("完成第一批后更新进度") {
            self.status.stringValue == "正在识别主题 50/\(sampleCount)…" && self.generationTask != nil
        }
        try checkFirstBatch()
        try waitForFixture("批量识别和补跑结束") {
            self.generationTask == nil && self.status.stringValue == "主题识别完成，1 份未能生成建议。"
        }
    }

    private func waitForFixture(_ step: String, _ condition: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        guard condition() else { throw SyncError.message("手动整理临时窗口检查超时（\(step)）") }
    }

    func reviewScopeAndMove(fileName: String, destination: String, suggestedName: String, topic: String,
                            screenshot: URL? = nil) throws {
        defer { window?.close() }
        try openFixture(accountID: nil)
        guard let file = visibleFiles.first(where: { $0.name == fileName }),
              let folders = scope?.folders,
              let targetIndex = folders.firstIndex(where: { $0.relative == destination }),
              file.folder.isEmpty else { throw SyncError.message("缺少手动整理样本或目标文件夹") }
        table.selectRowIndexes(IndexSet(integer: try checkedRow(fileName)), byExtendingSelection: false)
        assign.performClick(nil)
        var folderPicker: NSPopUpButton?
        try waitForFixture("打开文件夹选择") {
            if let view = self.window?.attachedSheet?.contentView {
                folderPicker = self.fixtureControl(in: view) { (_: NSPopUpButton) in true }
            }
            return folderPicker != nil
        }
        guard let folderPicker, let item = folderPicker.item(at: targetIndex),
              item.indentationLevel == 4, item.title == (destination as NSString).lastPathComponent,
              folderPicker.itemArray.filter({ $0.title == item.title }).count == 2,
              targetIndex > 0, folders[targetIndex - 1].relative == (destination as NSString).deletingLastPathComponent
        else { throw SyncError.message("同名子文件夹应只显示自身名称，并缩进排列在各自的父文件夹下") }
        guard folderPicker.item(at: 0)?.title == "账号根目录",
              let destinationRow = folderPicker.superview as? NSStackView, destinationRow.orientation == .horizontal,
              let label = destinationRow.arrangedSubviews.first as? NSTextField, label.stringValue == "选择文件夹" else {
            throw SyncError.message("选择文件夹的标签、下拉框或根目录名称不符")
        }
        folderPicker.selectItem(at: targetIndex)
        try confirmFixtureMove()
        try waitForFixture("完成并刷新范围") { self.status.stringValue.contains("已移动 1 份") && !self.visibleFiles.contains { $0.name == fileName } }
        let selected = try checkedRow(suggestedName)
        table.selectRowIndexes(IndexSet(integer: selected), byExtendingSelection: false)
        include.performClick(nil)
        guard !checking, visibleFiles.contains(where: { $0.name == fileName && $0.folder == destination }),
              selectedFiles.map(\.name) == [suggestedName] else {
            throw SyncError.message("勾选子文件夹后应立即更新并保留仍可见的选择")
        }
        search.stringValue = "调查"
        filtersChanged()
        guard visibleFiles.map(\.name) == [suggestedName] else { throw SyncError.message("文件名筛选未即时更新") }
        search.stringValue = ""
        filtersChanged()
        let row = try checkedRow(suggestedName)
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        generate.performClick(nil)
        try waitForFixture("生成所选文件建议") { self.suggestions[suggestedName] == .topic(topic) && self.generationTask == nil }
        if let screenshot, let window, #available(macOS 14.4, *) { try captureFixtureWindow(window, to: screenshot) }
        themePicker.selectItem(withTitle: "无主题")
        changeTheme()
        guard visibleFiles.contains(where: { $0.name == fileName }), visibleFiles.contains(where: { $0.name == "会议纪要.docx" }),
              !visibleFiles.contains(where: { $0.name == suggestedName }), !apply.isEnabled
        else { throw SyncError.message("无主题筛选应保留缺少建议的文件") }
        themePicker.selectItem(withTitle: topic)
        changeTheme()
        guard visibleFiles.map(\.name) == [suggestedName] else { throw SyncError.message("主题分组范围不符") }
        apply.performClick(nil)
        try confirmFixtureMove()
        try waitForFixture("应用整组建议") { self.visibleFiles.contains { $0.name == suggestedName && $0.folder == topic } }
        print("隔离手动整理窗口：无主题筛选、分层文件夹选择、即时筛选及按建议移动均通过")
    }

    private func confirmFixtureMove() throws {
        var confirm: NSButton?
        try waitForFixture("出现移动按钮") {
            if let view = self.window?.attachedSheet?.contentView {
                confirm = self.fixtureControl(in: view) { (button: NSButton) in button.title == "移动" }
            }
            return confirm != nil
        }
        guard let view = window?.attachedSheet?.contentView,
              fixtureControl(in: view, matching: { (label: NSTextField) in label.stringValue == "移动 1 份文件" }) != nil
        else { throw SyncError.message("移动弹框标题不符") }
        confirm?.performClick(nil)
    }

    private func checkedRow(_ filename: String) throws -> Int {
        guard let row = visibleFiles.firstIndex(where: { $0.name == filename }) else {
            throw SyncError.message("缺少待生成建议的样本")
        }
        return row
    }

    private func fixtureControl<T: NSView>(in view: NSView, matching match: (T) -> Bool) -> T? {
        if let control = view as? T, match(control) { return control }
        for subview in view.subviews {
            if let control = fixtureControl(in: subview, matching: match) { return control }
        }
        return nil
    }
}
#endif
