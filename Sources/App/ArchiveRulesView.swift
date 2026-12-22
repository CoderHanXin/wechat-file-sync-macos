import AppKit

final class ArchiveRulesView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private let worker: DesktopWorker
    private let editor: ArchiveRuleEditor
    private let accountPicker = NSPopUpButton()
    private let table = NSTableView()
    private let feedback = NSTextField(wrappingLabelWithString: "")
    private var create: NSButton!
    private var edit: NSButton!
    private var toggle: NSButton!
    private var remove: NSButton!
    private var rules: [ArchiveOrganizationRule] = []
    private var accountID: String? { accountPicker.selectedItem?.representedObject as? String }
    private var selected: ArchiveOrganizationRule? { rules.indices.contains(table.selectedRow) ? rules[table.selectedRow] : nil }
    private var busy = false

    init(worker: DesktopWorker, editor: ArchiveRuleEditor) {
        self.worker = worker
        self.editor = editor
        super.init(frame: .zero)
        func button(_ title: String, _ action: Selector) -> NSButton {
            NSButton(title: title, target: self, action: action)
        }
        create = button("新建规则…", #selector(newRule))
        edit = button("编辑…", #selector(editRule))
        toggle = button("停用", #selector(toggleRule))
        remove = button("删除…", #selector(removeRule))
        accountPicker.setAccessibilityLabel("微信账号")
        accountPicker.target = self
        accountPicker.action = #selector(accountChanged)
        accountPicker.widthAnchor.constraint(lessThanOrEqualToConstant: 240).isActive = true
        let heading = makeRow([NSTextField(labelWithString: "微信账号"), accountPicker, NSView(), create])
        for (key,title,width) in [("filter","文件名条件",330.0),("target","目标文件夹",220.0),("status","状态",64.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(key))
            column.title = title
            column.width = width
            column.minWidth = key == "status" ? 60 : 120
            table.addTableColumn(column)
        }
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = false
        table.rowHeight = 26
        table.delegate = self; table.dataSource = self
        table.target = self; table.doubleAction = #selector(editRule)
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.heightAnchor.constraint(equalToConstant: 190).isActive = true
        let footer = makeRow([feedback, NSView(), edit, toggle, remove])
        feedback.maximumNumberOfLines = 2
        feedback.font = .systemFont(ofSize: 11)
        feedback.textColor = .secondaryLabelColor
        feedback.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let body = NSStackView(views: [heading, scroll, footer])
        body.orientation = .vertical
        body.alignment = .leading
        body.spacing = 9
        body.translatesAutoresizingMaskIntoConstraints = false
        addSubview(body)
        NSLayoutConstraint.activate([body.leadingAnchor.constraint(equalTo: leadingAnchor), body.trailingAnchor.constraint(equalTo: trailingAnchor),
                                     body.topAnchor.constraint(equalTo: topAnchor), body.bottomAnchor.constraint(equalTo: bottomAnchor)]
                                     + [heading,scroll,footer].map { $0.widthAnchor.constraint(equalTo: body.widthAnchor) })
        render()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func makeRow(_ views: [NSView]) -> NSStackView {
        let row = NSStackView(views: views)
        row.alignment = .centerY
        row.spacing = 8
        return row
    }

    func load(preferredAccount: String?) {
        guard !busy else { return }
        busy = true
        render()
        worker.topicSnapshot { [weak self] result in
            guard let self else { return }
            self.busy = false
            switch result {
            case .success(let snapshot):
                let preferred = self.accountID ?? preferredAccount
                self.accountPicker.removeAllItems()
                for account in snapshot.accounts {
                    let item = NSMenuItem(title: WeChatDirectories.displayName(source: account.sourceURL), action: nil, keyEquivalent: "")
                    item.representedObject = account.id
                    self.accountPicker.menu?.addItem(item)
                }
                if let selection = self.accountPicker.itemArray.first(where: { ($0.representedObject as? String) == preferred }) {
                    self.accountPicker.select(selection)
                }
                self.reload()
            case .failure:
                self.feedback.stringValue = "暂时无法读取规则。"
                self.render()
            }
        }
    }

    @objc private func accountChanged() {
        rules = []
        table.reloadData()
        reload()
    }

    private func reload() {
        guard let accountID else {
            rules = []
            feedback.stringValue = "请先添加微信账号。"
            table.reloadData()
            render()
            return
        }
        busy = true; render()
        let selectedID = selected?.id
        worker.organizationRules(accountID: accountID) { [weak self] result in
            guard let self else { return }
            self.busy = false
            switch result {
            case .success(let data):
                self.rules = data.rules
                self.feedback.stringValue = data.rules.isEmpty ? "还没有自动整理规则。" : ""
                self.table.reloadData()
                if let index = self.rules.firstIndex(where: { $0.id == selectedID }) {
                    self.table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
                }
            case .failure:
                self.rules = []
                self.table.reloadData()
                self.feedback.stringValue = "暂时无法读取规则。"
            }
            self.render()
        }
    }

    private func render() {
        accountPicker.isEnabled = !busy && accountPicker.numberOfItems > 0
        create.isEnabled = !busy && accountID != nil
        for button in [edit, toggle, remove] { button?.isEnabled = !busy && selected != nil }
        toggle.title = selected?.enabled == false ? "启用" : "停用"
    }

    @objc private func newRule() { openEditor(rule: nil) }
    @objc private func editRule() {
        if let selected { openEditor(rule: selected) }
    }

    private func openEditor(rule: ArchiveOrganizationRule?) {
        guard !busy, let accountID, let window, window.attachedSheet == nil else { return }
        busy = true; render()
        worker.organizationRules(accountID: accountID, includeFolders: true) { [weak self, weak window] result in
            guard let self else { return }
            self.busy = false
            self.render()
            guard let window, window.isVisible else { return }
            switch result {
            case .success(let data):
                self.editor.open(in: window, accountID: accountID, folders: data.folders, route: data.route, editing: rule) {
                    self.reload()
                }
            case .failure:
                self.feedback.stringValue = "无法读取此账号的目标文件夹。"
            }
        }
    }

    @objc private func toggleRule() {
        guard !busy, var rule = selected else { return }
        rule.enabled.toggle()
        let enabled = rule.enabled
        busy = true; render()
        worker.saveOrganizationRule(rule, validateFolder: enabled) { [weak self] result in
            self?.finish(result)
        }
    }

    @objc private func removeRule() {
        guard !busy, let selected, let window, window.attachedSheet == nil else { return }
        let confirm = NSAlert()
        confirm.messageText = "删除这条规则？"
        confirm.informativeText = "文件名包含「\(selected.keywords.joined(separator: "、"))」"
        confirm.addButton(withTitle: "删除")
        confirm.addButton(withTitle: "返回")
        confirm.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            self.busy = true; self.render()
            self.worker.removeOrganizationRule(selected) { [weak self] result in self?.finish(result) }
        }
    }

    private func finish(_ result: Result<Void, Error>) {
        busy = false
        switch result {
        case .success: reload()
        case .failure:
            feedback.stringValue = "无法更新规则，请核对目标文件夹。"
            render()
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rules.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard rules.indices.contains(row) else { return nil }
        let rule = rules[row]
        let text: String
        switch column?.identifier.rawValue {
        case "target": text = rule.folder.relative
        case "status": text = rule.enabled ? "已启用" : "已停用"
        default:
            let separator = rule.match == .any ? " 或 " : " 且 "
            text = rule.keywords.joined(separator: separator)
        }
        let label = NSTextField(labelWithString: text)
        label.lineBreakMode = .byTruncatingTail
        label.toolTip = text
        if !rule.enabled { label.textColor = .secondaryLabelColor }
        return label
    }

    func tableViewSelectionDidChange(_ notification: Notification) { render() }

    #if DESKTOP_TESTING
    var fixtureCanCreate: Bool { create.isEnabled }
    var fixtureRules: [ArchiveOrganizationRule] { rules }
    func createFixtureRule() { create.performClick(nil) }
    #endif
}
