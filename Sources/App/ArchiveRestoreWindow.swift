import AppKit

final class ArchiveRestoreWindow: NSWindowController, NSSearchFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    static let menuTitle = "重新归档…"

    private struct Row {
        let entity: ContentEntity
        let name: String
        let folder: String
    }

    private let rows: [Row]
    private var visible: [Row] = []
    private let search = NSSearchField()
    private let table = NSTableView()
    private let count = NSTextField(labelWithString: "")
    private let confirm = NSButton(title: "重新归档", target: nil, action: nil)
    private let submit: ([ContentEntity]) -> Void

    init(archives: [ContentEntity], archiveRelative: String, submit: @escaping ([ContentEntity]) -> Void) {
        let prefix = archiveRelative + "/"
        rows = archives.map { entity in
            let path = entity.relative.hasPrefix(prefix) ? String(entity.relative.dropFirst(prefix.count)) : entity.relative
            let components = path.split(separator: "/")
            let folder = components.dropLast().joined(separator: "/")
            return Row(entity: entity, name: components.last.map(String.init) ?? path,
                       folder: folder.isEmpty ? "账号根目录" : folder)
        }.sorted { lhs, rhs in
            let order = lhs.name.localizedStandardCompare(rhs.name)
            return order == .orderedSame ? lhs.folder.localizedStandardCompare(rhs.folder) == .orderedAscending : order == .orderedAscending
        }
        self.submit = submit
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 430),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "重新归档"
        super.init(window: window)
        build(window)
        filterRows()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func build(_ window: NSWindow) {
        guard let content = window.contentView else { return }
        search.placeholderString = "搜索文件名"
        search.setAccessibilityLabel("搜索文件名")
        search.delegate = self
        window.initialFirstResponder = search

        let names = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        names.title = "文件名"; names.width = 414
        let folders = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("folder"))
        folders.title = "原归档位置"; folders.width = 176
        table.addTableColumn(names); table.addTableColumn(folders)
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.usesAlternatingRowBackgroundColors = true
        table.dataSource = self; table.delegate = self
        table.setAccessibilityLabel("归档缺失的文件")
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = table

        let heading = NSTextField(labelWithString: "重新归档")
        heading.font = .systemFont(ofSize: 16, weight: .semibold)
        let tip = NSTextField(wrappingLabelWithString: "所选文件仍可在微信本地找到时，将重新归档到账号根目录。")
        tip.textColor = .secondaryLabelColor
        count.textColor = .secondaryLabelColor
        confirm.target = self; confirm.action = #selector(accept)
        confirm.keyEquivalent = "\r"
        let cancel = NSButton(title: "取消", target: self, action: #selector(closeSheet))
        cancel.keyEquivalent = "\u{1b}"
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let footer = NSStackView(views: [count, spacer, cancel, confirm])
        footer.alignment = .centerY; footer.spacing = 8
        footer.distribution = .fill

        let body = NSStackView(views: [heading, tip, search, scroll, footer])
        body.orientation = .vertical; body.alignment = .leading; body.spacing = 12
        body.setCustomSpacing(5, after: heading)
        body.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(body)
        NSLayoutConstraint.activate([
            body.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            body.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            body.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
            body.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -18),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 200)
        ] + [heading, tip, search, scroll, footer].map { $0.widthAnchor.constraint(equalTo: body.widthAnchor) })
    }

    private var selected: [Row] { table.selectedRowIndexes.compactMap { visible.indices.contains($0) ? visible[$0] : nil } }

    private func filterRows() {
        let keep = Set(selected.map { $0.entity.id })
        let query = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        visible = query.isEmpty ? rows : rows.filter { $0.name.localizedCaseInsensitiveContains(query) }
        table.reloadData()
        table.selectRowIndexes(IndexSet(visible.indices.filter { keep.contains(visible[$0].entity.id) }), byExtendingSelection: false)
        updateSelection()
    }

    private func updateSelection() {
        count.stringValue = visible.isEmpty ? "没有匹配的文件" : "显示 \(visible.count) 份，已选 \(selected.count) 份"
        confirm.isEnabled = !selected.isEmpty
    }

    func controlTextDidChange(_ notification: Notification) { filterRows() }
    func tableViewSelectionDidChange(_ notification: Notification) { updateSelection() }
    func numberOfRows(in tableView: NSTableView) -> Int { visible.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let file = visible[row]
        let text = column?.identifier.rawValue == "name" ? file.name : file.folder
        let label = NSTextField(labelWithString: text)
        label.lineBreakMode = .byTruncatingMiddle
        label.toolTip = text
        return label
    }

    @objc private func closeSheet() {
        guard let window, let parent = window.sheetParent else { return }
        parent.endSheet(window)
    }

    @objc private func accept() {
        let entities = selected.map(\.entity)
        guard !entities.isEmpty else { return }
        closeSheet()
        submit(entities)
    }
}

#if DESKTOP_TESTING
extension ArchiveRestoreWindow {
    func exerciseFixture(beforeConfirm: () throws -> Void) throws {
        func searchFor(_ text: String) {
            search.stringValue = text
            controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
        }
        guard visible.count == 55, !confirm.isEnabled else { throw SyncError.message("重新归档初始列表或选择状态不符") }
        let names = Set(visible.map(\.name))
        guard names.contains("会议纪要-01.pdf"), visible.allSatisfy({ $0.folder == "账号根目录" }) else {
            throw SyncError.message("重新归档列表没有分开显示文件名和位置")
        }
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        searchFor("找不到的样本")
        guard visible.isEmpty, selected.isEmpty, !confirm.isEnabled else {
            throw SyncError.message("无匹配时存在看不见的选中文件")
        }
        searchFor(" 会议纪要 ")
        guard visible.map(\.name) == ["会议纪要-01.pdf", "会议纪要-02.pdf"], selected.isEmpty else {
            throw SyncError.message("文件名筛选结果不符")
        }
        table.selectRowIndexes(IndexSet(integersIn: 0..<2), byExtendingSelection: false)
        guard selected.count == 2, confirm.isEnabled else { throw SyncError.message("重新归档多选不可用") }
        searchFor("")
        guard visible.count == 55, selected.count == 2 else { throw SyncError.message("清除搜索后未保留当前选择") }
        try beforeConfirm()
        confirm.performClick(nil)
    }
}
#endif
