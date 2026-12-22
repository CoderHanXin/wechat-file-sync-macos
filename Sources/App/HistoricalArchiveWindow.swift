import AppKit

private struct HistoricalArchiveDuration {
    static func estimate(_ count: Int) -> String {
        // Isolated APFS calibration completed 12, 120 and 600 files at 488, 461 and 395 files/s.
        // Allow the first two-second worker turn and use a slower rate for ordinary disk variability.
        let seconds = 2 + Double(count) / 200
        if seconds <= 10 { return "\(Int(ceil(seconds / 5)) * 5) 秒以内" }
        if seconds < 60 { return "约 \(Int(ceil(seconds / 10)) * 10) 秒" }
        let lower = max(1, Int((Double(count) / 400) / 60))
        let upper = Int(ceil(seconds / 60))
        return "约 \(lower)–\(upper) 分钟"
    }
}

private final class HistoricalProgressBar: NSView {
    private(set) var fraction = 0.0

    init() {
        super.init(frame: .zero)
        heightAnchor.constraint(equalToConstant: 8).isActive = true
        setAccessibilityElement(true)
        setAccessibilityRole(.progressIndicator)
        setAccessibilityLabel("批次归档进度")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(processed: Int, total: Int) {
        fraction = Double(processed) / Double(max(1, total))
        setAccessibilityValue(NSNumber(value: fraction))
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let radius = bounds.height / 2
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        if fraction > 0 {
            var filled = bounds; filled.size.width *= CGFloat(fraction)
            NSColor.controlAccentColor.setFill()
            NSBezierPath(roundedRect: filled, xRadius: min(radius, filled.width / 2), yRadius: radius).fill()
        }
    }
}

private struct HistoricalDetailRow {
    let name: String
    let status: String
    let detail: String

    init(_ entry: HistoricalArchiveEntry) {
        name = entry.relative
        switch entry.status {
        case .eligible: status = "可归档"; detail = "等待整批确认"
        case .alreadyArchived: status = "已归档"; detail = entry.detail ?? "已有归档入口"
        case .requiresRestore: status = "需重新归档"; detail = entry.detail ?? "使用「重新归档」"
        case .excluded: status = "已排除"; detail = entry.detail ?? "命中归档排除规则"
        case .dateNeedsReview: status = "日期待核对"; detail = entry.detail ?? "本机创建日期待核对"
        case .skipped: status = "已跳过"; detail = entry.detail ?? "未通过归档核对"
        }
    }

    init(_ file: HistoricalBatchFile) {
        name = file.relative
        switch file.state {
        case .pending: status = "待处理"
        case .linking: status = "待核对"
        case .archived: status = "已归档"
        case .skipped: status = "已跳过"
        case .failed: status = "失败"
        }
        detail = file.detail ?? ""
    }

    init(_ issue: ScanIssue) {
        name = issue.relative; status = "需核对"; detail = issue.message
    }
}

final class HistoricalArchiveWindow: NSWindowController, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private let worker: DesktopWorker
    private let calendar = Calendar(identifier: .gregorian)
    private let startDate = NSDatePicker(), endDate = NSDatePicker()
    private let keywords = NSTextField()
    private let accountLabel = NSTextField(labelWithString: "")
    private let notice = NSTextField(wrappingLabelWithString: "")
    private let estimateCount = NSTextField(labelWithString: "")
    private let estimateTime = NSTextField(labelWithString: "")
    private let previewCounts = NSTextField(wrappingLabelWithString: "")
    private let batchTitle = NSTextField(labelWithString: "")
    private let processed = NSTextField(labelWithString: "")
    private let batchCounts = NSTextField(wrappingLabelWithString: "")
    private let bar = HistoricalProgressBar()
    private let table = NSTableView()
    private let detailsScroll = NSScrollView()
    private var filters: NSView!
    private var summary: NSView!
    private var progress: NSView!
    private var checkScopeButton: NSButton!
    private var startButton: NSButton!
    private var detailsButton: NSButton!
    private var batchButton: NSButton!
    private var snapshot: ApplicationSnapshot?
    private var accountID: String?
    private var preview: HistoricalArchivePreview?
    private var previewFilter: HistoricalArchiveFilter?
    private var batch: HistoricalBatchProgress?
    private var details: [HistoricalDetailRow] = []
    private var detailsVisible = false
    private var detailsLoading = false
    private var detailsProcessed: Int?
    private var detailFailure: String?
    private var busy = false
    private var problem: String?
    private var unavailable: String?
    private var filterGeneration = 0
    private var detailsHeight: NSLayoutConstraint!

    init(worker: DesktopWorker) {
        self.worker = worker
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 730, height: 315),
            styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "历史补归档"
        window.isReleasedWhenClosed = false
        window.backgroundColor = .windowBackgroundColor
        super.init(window: window)
        setup(window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func open(accountID selected: String?, snapshot: ApplicationSnapshot) {
        let reopening = window?.isVisible != true
        if let latest = snapshot.historicalArchive, latest.state != .completed {
            if reopening || batch?.id != latest.id {
                setBatch(latest)
            }
        } else if reopening || selected != accountID || batch?.state == .completed {
            resetFilters(for: selected)
        }
        update(snapshot, error: nil)
        if reopening { render(); window?.center() }
        window?.makeKeyAndOrderFront(nil)
    }

    func update(_ snapshot: ApplicationSnapshot?, error: String?) {
        if let snapshot { self.snapshot = snapshot }
        unavailable = error
        if let latest = snapshot?.historicalArchive, latest.state != .completed || latest.id == batch?.id {
            if batch?.id == latest.id { batch = latest }
            else { setBatch(latest) }
        }
        if window?.isVisible == true {
            render()
            refreshDetails()
        } else if detailsVisible {
            clearDetails()
        }
    }

    func exclusionRulesChanged() {
        guard batch == nil, preview != nil || busy else { return }
        filterEdited(nil)
        problem = "归档排除设置已更新，请重新检查归档范围。"
        render()
    }

    private func setup(_ window: NSWindow) {
        for (picker, label) in [(startDate, "起始日期"), (endDate, "结束日期")] {
            picker.datePickerStyle = .textFieldAndStepper
            picker.datePickerElements = .yearMonthDay
            picker.calendar = calendar
            picker.locale = Locale(identifier: "zh_CN")
            picker.target = self; picker.action = #selector(filterEdited(_:))
            picker.setAccessibilityLabel(label)
        }
        keywords.placeholderString = "可留空，多个关键词用逗号分隔"
        keywords.setAccessibilityLabel("文件名包含")
        keywords.delegate = self
        let dates = row([startDate, label("至", secondary: true), endDate, NSView()])
        filters = card([field("日期范围", dates), field("文件名包含", keywords),
                        label("起止均含当天，按天筛选使用本机文件创建日期。", secondary: true)])

        estimateCount.font = .monospacedDigitSystemFont(ofSize: 24, weight: .semibold)
        estimateTime.font = .systemFont(ofSize: 22, weight: .semibold)
        let metrics = row([column([label("预计归档", secondary: true), estimateCount], spacing: 4),
                           column([label("预计用时", secondary: true), estimateTime], spacing: 4)])
        metrics.distribution = .fillEqually
        let summaryTitle = label("归档摘要")
        summaryTitle.font = .systemFont(ofSize: 13, weight: .semibold)
        summary = card([summaryTitle, metrics, previewCounts])
        previewCounts.font = .systemFont(ofSize: 12)
        previewCounts.textColor = .secondaryLabelColor

        processed.font = .monospacedDigitSystemFont(ofSize: 22, weight: .semibold)
        batchTitle.font = .systemFont(ofSize: 13, weight: .semibold)
        let statusRow = row([batchTitle, NSView(), processed]); statusRow.alignment = .firstBaseline
        batchCounts.font = .systemFont(ofSize: 12)
        batchCounts.textColor = .secondaryLabelColor
        progress = card([statusRow, bar, batchCounts])

        accountLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        accountLabel.lineBreakMode = .byTruncatingMiddle
        notice.font = .systemFont(ofSize: 12)
        notice.textColor = .secondaryLabelColor
        notice.maximumNumberOfLines = 3
        configureTable()
        let body = column([row([label("微信账号", secondary: true), accountLabel, NSView()]), filters, summary, progress, notice, detailsScroll], spacing: 15)
        body.detachesHiddenViews = true
        for section in body.arrangedSubviews { section.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true }

        checkScopeButton = action("检查归档范围", #selector(checkScope(_:)))
        startButton = action("开始归档", #selector(confirmStart(_:)))
        startButton.bezelColor = .controlAccentColor
        detailsButton = action("查看明细", #selector(toggleDetails(_:)))
        batchButton = action("暂停", #selector(changeBatch(_:)))
        let footer = row([detailsButton, NSView(), checkScopeButton, startButton, batchButton])
        footer.detachesHiddenViews = true
        body.translatesAutoresizingMaskIntoConstraints = false; footer.translatesAutoresizingMaskIntoConstraints = false
        let content = window.contentView!
        content.addSubview(body); content.addSubview(footer)
        NSLayoutConstraint.activate([
            body.topAnchor.constraint(equalTo: content.topAnchor, constant: 22),
            body.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            body.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            footer.leadingAnchor.constraint(equalTo: body.leadingAnchor), footer.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            footer.topAnchor.constraint(greaterThanOrEqualTo: body.bottomAnchor, constant: 14),
            footer.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -18)
        ])
        resetFilters(for: nil)
        render()
    }

    private func row(_ views: [NSView]) -> NSStackView {
        let stack = NSStackView(views: views); stack.orientation = .horizontal; stack.alignment = .centerY; stack.spacing = 10
        return stack
    }

    private func column(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let stack = NSStackView(views: views); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = spacing
        return stack
    }

    private func card(_ views: [NSView]) -> NSView {
        let card = SettingsSurface(.group)
        let stack = column(views, spacing: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        for view in views { view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -14)
        ])
        return card
    }

    private func field(_ title: String, _ input: NSView) -> NSView {
        let title = label(title)
        title.widthAnchor.constraint(equalToConstant: 86).isActive = true
        return row([title, input])
    }

    private func label(_ text: String, secondary: Bool = false) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: secondary ? 12 : 13)
        if secondary { label.textColor = .secondaryLabelColor }
        return label
    }

    private func action(_ title: String, _ selector: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: selector)
        button.bezelStyle = .rounded
        button.setContentHuggingPriority(.required, for: .horizontal)
        return button
    }

    private func configureTable() {
        table.usesAlternatingRowBackgroundColors = true
        table.selectionHighlightStyle = .none
        table.rowHeight = 23
        table.dataSource = self; table.delegate = self
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        for (id, title, width) in [("file", "微信文件", 266.0), ("status", "状态", 79.0), ("detail", "说明", 330.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title; column.width = width
            table.addTableColumn(column)
        }
        detailsScroll.documentView = table
        detailsScroll.borderType = .bezelBorder
        detailsScroll.hasVerticalScroller = true
        detailsScroll.autohidesScrollers = true
        detailsHeight = detailsScroll.heightAnchor.constraint(equalToConstant: 182)
        detailsHeight.isActive = true
    }

    func numberOfRows(in tableView: NSTableView) -> Int { details.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard let id = column?.identifier, details.indices.contains(row) else { return nil }
        let entry = details[row]
        let text = (tableView.makeView(withIdentifier: id, owner: self) as? NSTextField) ?? label("")
        text.identifier = id; text.font = .systemFont(ofSize: 12)
        switch id.rawValue {
        case "file": text.stringValue = entry.name
        case "status": text.stringValue = entry.status
        default: text.stringValue = entry.detail
        }
        text.lineBreakMode = .byTruncatingTail
        text.toolTip = text.stringValue
        return text
    }

    private func resetFilters(for account: String?) {
        accountID = account; batch = nil; preview = nil; previewFilter = nil; problem = nil
        filterGeneration += 1
        clearDetails()
        let today = Date()
        endDate.dateValue = today
        startDate.dateValue = calendar.dateInterval(of: .month, for: today)?.start ?? today
        keywords.stringValue = ""
    }

    private func setBatch(_ value: HistoricalBatchProgress) {
        batch = value; accountID = value.accountID; preview = nil; previewFilter = nil; problem = nil
        clearDetails()
    }

    private func clearDetails() {
        detailsVisible = false; detailsProcessed = nil; detailFailure = nil
        details.removeAll(); table.reloadData()
    }

    private func render() {
        guard let window else { return }
        let account = snapshot?.accounts.first { $0.id == accountID }
        accountLabel.stringValue = account?.name ?? "微信账号不可用"
        accountLabel.toolTip = accountLabel.stringValue
        let editable = !busy && unavailable == nil
        let managed = account?.removed == false
        let inBatch = batch != nil
        filters.isHidden = inBatch
        summary.isHidden = inBatch || preview == nil
        progress.isHidden = !inBatch
        for control in [startDate, endDate, keywords] as [NSControl] { control.isEnabled = editable && !inBatch }
        checkScopeButton.isHidden = inBatch
        checkScopeButton.isEnabled = editable && managed && !checkScopeButton.isHidden
        startButton.isHidden = inBatch || preview == nil
        let counts = preview?.counts ?? [:]
        let eligible = counts[.eligible, default: 0]
        startButton.isEnabled = editable && managed && eligible > 0
        checkScopeButton.keyEquivalent = checkScopeButton.isEnabled && !startButton.isEnabled ? "\r" : ""
        startButton.keyEquivalent = startButton.isEnabled ? "\r" : ""
        let previewLabels: [(HistoricalArchiveStatus, String)] = [(.alreadyArchived, "已归档"), (.excluded, "已排除"),
                                                                  (.requiresRestore, "需重新归档"), (.dateNeedsReview, "日期待核对"), (.skipped, "已跳过")]
        let issues = preview?.issues.count ?? 0
        estimateCount.stringValue = "\(eligible) 份"
        estimateTime.stringValue = eligible == 0 ? "—" : HistoricalArchiveDuration.estimate(eligible)
        let parts = previewLabels.compactMap { status, title in counts[status].map { "\(title) \($0) 份" } }
        previewCounts.stringValue = (parts + (issues > 0 ? ["核对提示 \(issues) 项"] : [])).joined(separator: "  ·  ")
        previewCounts.isHidden = previewCounts.stringValue.isEmpty

        batchButton.isHidden = batch == nil || batch?.state == .completed
        if let batch {
            bar.update(processed: batch.processed, total: batch.total)
            bar.isHidden = batch.state == .completed
            processed.stringValue = "已处理 \(batch.processed) / \(batch.total) 份"
            processed.setAccessibilityLabel("已处理 \(batch.processed) 份，共 \(batch.total) 份")
            batchCounts.stringValue = "已归档 \(batch.archived) 份  ·  跳过 \(batch.skipped) 份  ·  失败 \(batch.failed) 份"
            switch batch.state {
            case .running: batchTitle.stringValue = "正在归档"; batchButton.title = "暂停"; batchButton.bezelColor = nil
            case .paused: batchTitle.stringValue = "已暂停"; batchButton.title = "继续归档"; batchButton.bezelColor = .controlAccentColor
            case .completed: batchTitle.stringValue = "补归档完成"
            }
            batchButton.isEnabled = editable && !batchButton.isHidden && (batch.state == .running || managed)
        }
        let hasDetails = inBatch || preview.map { !$0.entries.isEmpty || !$0.issues.isEmpty } == true
        detailsButton.isHidden = !hasDetails
        detailsButton.isEnabled = hasDetails && unavailable == nil
        detailsButton.title = detailsVisible ? "收起明细" : "查看明细"
        detailsScroll.isHidden = !hasDetails || !detailsVisible

        let message = unavailable ?? problem ?? detailFailure ?? batch?.notice ?? (busy && !inBatch ? "正在处理…" : nil)
            ?? (detailsVisible && detailsLoading && details.isEmpty ? "正在读取明细…" : nil)
            ?? (batch?.state == .paused ? "剩余 \(batch?.remaining ?? 0) 份" : nil)
            ?? (preview != nil && eligible == 0 ? "没有可补归档的文件，可调整日期或关键词。" : nil)
        notice.stringValue = message ?? ""
        notice.isHidden = message == nil
        notice.toolTip = message
        notice.textColor = unavailable != nil || problem != nil || detailFailure != nil ? .systemRed : .secondaryLabelColor
        let base: CGFloat = inBatch ? 245 : (preview == nil ? 260 : 389)
        let screen = (window.screen ?? NSScreen.main)?.visibleFrame
        let available = screen.map { window.contentRect(forFrameRect: $0).height } ?? base + 198
        detailsHeight.constant = max(100, min(182, available - base - 16))
        let contentHeight = base + (detailsScroll.isHidden ? 0 : detailsHeight.constant + 16)
        if let content = window.contentView, abs(content.bounds.height - contentHeight) > 1 {
            window.setContentSize(NSSize(width: 730, height: contentHeight))
            if window.isVisible, let screen {
                var frame = window.frame
                frame.origin.y = max(screen.minY, min(frame.minY, screen.maxY - frame.height))
                window.setFrame(frame, display: true)
            }
        }
    }

    @objc private func filterEdited(_ sender: Any?) {
        guard batch == nil else { return }
        preview = nil; previewFilter = nil; problem = nil
        filterGeneration += 1
        clearDetails(); render()
    }

    func controlTextDidChange(_ notification: Notification) { filterEdited(notification.object) }

    private func currentFilter() -> HistoricalArchiveFilter {
        let separators = CharacterSet(charactersIn: "，,").union(.newlines)
        return HistoricalArchiveFilter(start: startDate.dateValue, end: endDate.dateValue,
            includeKeywords: keywords.stringValue.components(separatedBy: separators))
    }

    @objc private func checkScope(_ sender: Any?) {
        guard !busy, batch == nil, let accountID else { return }
        window?.makeFirstResponder(nil)
        let filter = currentFilter()
        let generation = filterGeneration
        preview = nil; previewFilter = nil; clearDetails()
        perform({ try $0.previewHistoricalArchive(accountID: accountID, filter: filter) }) { [weak self] result in
            guard let self, self.batch == nil, self.accountID == accountID, self.filterGeneration == generation else { return }
            self.preview = result
            self.previewFilter = filter
        }
    }

    @objc private func confirmStart(_ sender: Any?) {
        guard !busy, unavailable == nil, batch == nil, let window else { return }
        window.makeFirstResponder(nil)
        guard let confirmed = preview,
              let count = confirmed.counts[.eligible], count > 0 else { return }
        guard currentFilter() == previewFilter else {
            filterEdited(nil)
            problem = "筛选条件已变化，请重新检查归档范围。"
            render()
            return
        }
        let alert = NSAlert()
        alert.messageText = "开始补归档 \(count) 份文件？"
        alert.informativeText = "预计用时\(HistoricalArchiveDuration.estimate(count))。新文件同步优先，可能延长用时。开始后可以暂停和继续，不能取消。"
        alert.addButton(withTitle: "开始归档")
        alert.addButton(withTitle: "返回归档摘要")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            self.perform({ try $0.startHistoricalArchive(confirmed) }) { _ in }
        }
    }

    @objc private func changeBatch(_ sender: Any?) {
        guard !busy, unavailable == nil, let batch else { return }
        switch batch.state {
        case .running: perform({ try $0.pauseHistoricalArchive(batch.id) }) { _ in }
        case .paused: perform({ try $0.resumeHistoricalArchive(batch.id) }) { _ in }
        case .completed: break
        }
    }

    @objc private func toggleDetails(_ sender: Any?) {
        if detailsVisible { clearDetails() }
        else {
            detailsVisible = true
            if let preview {
                details = preview.entries.sorted { ($0.status == .eligible ? 1 : 0, $0.relative) < ($1.status == .eligible ? 1 : 0, $1.relative) }.map(HistoricalDetailRow.init)
                    + preview.issues.map(HistoricalDetailRow.init)
                table.reloadData()
            }
        }
        render(); refreshDetails()
    }

    private func refreshDetails() {
        guard detailsVisible, let batch, !detailsLoading, detailsProcessed != batch.processed, unavailable == nil else { return }
        detailsLoading = true; detailFailure = nil
        worker.perform({ try $0.store.historicalBatchFiles(batch.id) }) { [weak self] result in
            guard let self else { return }
            self.detailsLoading = false
            guard self.detailsVisible, self.batch?.id == batch.id else { self.refreshDetails(); return }
            switch result {
            case .success(let files):
                let order: [HistoricalFileState: Int] = [.failed: 0, .skipped: 1, .linking: 2, .pending: 3, .archived: 4]
                self.details = files.sorted { (order[$0.state, default: 4], $0.position) < (order[$1.state, default: 4], $1.position) }
                    .map(HistoricalDetailRow.init)
                self.table.reloadData()
            case .failure(let error): self.detailFailure = String(describing: error)
            }
            self.detailsProcessed = batch.processed
            self.render(); self.refreshDetails()
        }
    }

    private func perform<T>(_ work: @escaping (ApplicationSession) throws -> T, done: @escaping (T) -> Void) {
        guard !busy, unavailable == nil else { return }
        busy = true; problem = nil; render()
        worker.perform(work) { [weak self] result in
            guard let self else { return }
            self.busy = false
            switch result {
            case .success(let value): done(value)
            case .failure(let error): self.problem = String(describing: error)
            }
            self.render()
        }
    }
}

#if DESKTOP_TESTING
@available(macOS 14.4, *)
extension HistoricalArchiveWindow {
    func exerciseFixture(source: URL, output: URL, reopen: (HistoricalBatchState?) throws -> Void) throws {
        guard let window else { throw SyncError.message("没有历史补归档窗口") }
        window.appearance = NSAppearance(named: .aqua)
        func wait(_ action: String, _ condition: () -> Bool) throws {
            let deadline = Date().addingTimeInterval(8)
            while !condition() && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
            guard condition() else { throw SyncError.message("历史补归档界面测试超时（\(action)）\(problem.map { " · \($0)" } ?? "")") }
        }
        func confirmation(_ title: String) throws {
            try wait("整批确认") { window.attachedSheet != nil }
            func buttons(in view: NSView) -> [NSButton] {
                (view as? NSButton).map { [$0] } ?? view.subviews.flatMap(buttons)
            }
            let button = window.attachedSheet?.contentView.map(buttons)?.first { $0.title == title }
            guard let button else { throw SyncError.message("整批确认缺少「\(title)」按钮") }
            button.performClick(nil)
        }
        guard let first = calendar.date(from: DateComponents(year: 2026, month: 11, day: 1)),
              let last = calendar.date(from: DateComponents(year: 2026, month: 11, day: 30)) else {
            throw SyncError.message("临时样本日期无效")
        }
        guard batch == nil, summary.isHidden, checkScopeButton.title == "检查归档范围",
              checkScopeButton.isEnabled && !checkScopeButton.isHidden else {
            throw SyncError.message("已有完成记录时，原入口没有打开范围筛选")
        }
        startDate.dateValue = first; endDate.dateValue = last
        keywords.stringValue = "项目,会议"
        try captureFixtureWindow(window, to: output.appendingPathComponent("history-scope.png"))

        startDate.dateValue = last; endDate.dateValue = first
        checkScopeButton.performClick(nil)
        try wait("提示倒序日期") { self.problem != nil && self.preview == nil }
        startDate.dateValue = first; endDate.dateValue = last
        keywords.stringValue = "无匹配关键词"
        filterEdited(nil)
        checkScopeButton.performClick(nil)
        try wait("无匹配文件") { self.preview?.entries.isEmpty == true && !self.startButton.isEnabled }
        guard !checkScopeButton.isHidden, checkScopeButton.isEnabled, !summary.isHidden else {
            throw SyncError.message("零匹配后无法再次检查范围")
        }
        keywords.stringValue = "项目,会议"
        controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: keywords))
        guard !checkScopeButton.isHidden, summary.isHidden else { throw SyncError.message("修改关键词没有恢复范围检查") }
        checkScopeButton.performClick(nil)
        try wait("筛选与用时摘要") { self.preview?.counts[.eligible] == 75 && self.startButton.isEnabled }
        guard preview?.counts[.excluded] == 7, preview?.counts[.alreadyArchived] == 4, preview?.counts[.requiresRestore] == 1,
              !estimateTime.stringValue.isEmpty, detailsScroll.isHidden, !checkScopeButton.isHidden, checkScopeButton.isEnabled,
              !detailsButton.isHidden, startButton.title == "开始归档" else {
            throw SyncError.message("归档摘要和默认折叠状态不符")
        }
        let temporaryFile = source.appendingPathComponent("2026-11/项目资料-002.pdf")
        let outsideScope = source.appendingPathComponent("临时移出范围.pdf")
        try FileManager.default.moveItem(at: temporaryFile, to: outsideScope)
        checkScopeButton.performClick(nil)
        try wait("摘要页重新检查范围") { self.preview?.counts[.eligible] == 74 && self.checkScopeButton.isEnabled }
        try FileManager.default.moveItem(at: outsideScope, to: temporaryFile)
        checkScopeButton.performClick(nil)
        try wait("重新检查纳入返回的文件") { self.preview?.counts[.eligible] == 75 && self.startButton.isEnabled }
        endDate.dateValue = first
        guard let dateAction = endDate.action, endDate.sendAction(dateAction, to: endDate.target),
              !checkScopeButton.isHidden, summary.isHidden, startButton.isHidden else {
            throw SyncError.message("修改日期没有清除旧摘要")
        }
        endDate.dateValue = last
        checkScopeButton.performClick(nil)
        try wait("重新检查日期范围") { self.preview?.counts[.eligible] == 75 && self.startButton.isEnabled }
        keywords.stringValue = "后续改动"
        startButton.performClick(nil)
        guard preview == nil, !checkScopeButton.isHidden, window.attachedSheet == nil else {
            throw SyncError.message("筛选变更后仍可确认旧摘要")
        }
        keywords.stringValue = "项目,会议"
        filterEdited(nil)
        checkScopeButton.performClick(nil)
        try wait("重新检查更新后的范围") { self.preview?.counts[.eligible] == 75 && self.startButton.isEnabled }
        try captureFixtureWindow(window, to: output.appendingPathComponent("history-preview.png"))

        detailsButton.performClick(nil)
        try wait("查看归档明细") { self.table.numberOfRows == 87 && !self.detailsScroll.isHidden }
        guard details.contains(where: { $0.detail == "命中排除词「草稿」" }),
              details.contains(where: { $0.detail == "命中排除后缀「.mp4」" }) else {
            throw SyncError.message("归档明细缺少关键词或后缀排除原因")
        }
        try captureFixtureWindow(window, to: output.appendingPathComponent("history-preview-details.png"))
        detailsButton.performClick(nil)
        startButton.performClick(nil)
        try confirmation("返回归档摘要")
        try wait("未确认不会开始") { window.attachedSheet == nil && self.batch == nil && self.startButton.isEnabled }

        // Only this temporary initial-baseline file is removed, after the scope check and before confirmation.
        try FileManager.default.removeItem(at: source.appendingPathComponent("2026-11/项目资料-001.pdf"))
        startButton.performClick(nil)
        try confirmation("开始归档")
        try wait("进行中与暂停操作") { self.batch?.state == .running && (self.batch?.processed ?? 0) >= 8 && self.batchButton.isEnabled }
        batchButton.performClick(nil)
        try wait("暂停批次") { self.batch?.state == .paused && self.batchButton.title == "继续归档" && self.batchButton.isEnabled }
        let paused = batch?.processed
        guard let paused, abs(bar.fraction - Double(paused) / 75) < 0.001 else { throw SyncError.message("暂停后的进度条与计数不一致") }
        try captureFixtureWindow(window, to: output.appendingPathComponent("history-paused.png"))
        window.performClose(nil)
        try reopen(.paused)
        guard batch?.processed == paused, batch?.state == .paused else { throw SyncError.message("重新打开窗口时暂停进度已变化") }
        batchButton.performClick(nil)
        window.performClose(nil)
        try wait("关闭窗口后继续处理") { self.batch?.state == .running && (self.batch?.processed ?? 0) > paused }
        try reopen(.running)
        guard batch?.state == .running, !progress.isHidden, checkScopeButton.isHidden else {
            throw SyncError.message("运行中的批次重新进入后没有显示进度")
        }
        try wait("完成当前批次") { self.batch?.state == .completed }
        guard batch?.archived == 74, batch?.skipped == 1, batch?.failed == 0,
              batchButton.isHidden, checkScopeButton.isHidden, startButton.isHidden, !detailsButton.isHidden else {
            throw SyncError.message("批次结果计数或完成页操作不符")
        }
        detailsButton.performClick(nil)
        try wait("读取结果明细") { self.table.numberOfRows == 75 && self.details.first?.status == "已跳过" }
        try captureFixtureWindow(window, to: output.appendingPathComponent("history-result.png"))
        try reopen(nil)
        guard batch == nil, !filters.isHidden, checkScopeButton.isEnabled else {
            throw SyncError.message("完成页仍打开时，选择范围应回到筛选")
        }
        window.performClose(nil)
        try reopen(nil)
        guard batch == nil, !filters.isHidden, !checkScopeButton.isHidden, summary.isHidden, progress.isHidden else {
            throw SyncError.message("完成后从原入口进入没有回到范围筛选")
        }
        window.performClose(nil)
    }
}
#endif
