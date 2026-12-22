import AppKit

final class ArchiveRuleEditor: NSObject, NSTextFieldDelegate {
    typealias DraftGenerator = (String, [String], Int?, MagpieTopicRoute) async throws -> ArchiveRuleDraft

    private let worker: DesktopWorker
    private let generator: DraftGenerator
    private var sheet: NSWindow?
    private var generation: Task<Void, Never>?
    private var folderChoices: [ArchiveOrganizationFolder] = []
    private var accountID = ""
    private var existingRule: ArchiveOrganizationRule?
    private var route: MagpieTopicRoute?
    private var lockedDestination = false
    private var saving = false
    private var onSaved: (() -> Void)?
    private var request = NSTextField()
    private var keywords = NSTextField()
    private var match = NSPopUpButton()
    private var target = NSPopUpButton()
    private var generate: NSButton!
    private var save: NSButton!
    private var feedback = NSTextField(wrappingLabelWithString: "")

    init(worker: DesktopWorker, generator: DraftGenerator? = nil) {
        self.worker = worker
        let client = MagpieTopics()
        self.generator = generator ?? { try await client.draftRule(request: $0, folders: $1, defaultDestination: $2, route: $3) }
    }

    func open(in parent: NSWindow, accountID: String, folders: [ArchiveOrganizationFolder], route: MagpieTopicRoute?,
              editing: ArchiveOrganizationRule? = nil, destination: ArchiveOrganizationFolder? = nil,
              keyword: String = "", movingCount: Int? = nil, onSaved: @escaping () -> Void) {
        guard sheet == nil, parent.attachedSheet == nil else { return }
        self.accountID = accountID
        self.route = route
        folderChoices = folders.filter { !$0.relative.isEmpty }
        existingRule = editing
        lockedDestination = movingCount != nil
        self.onSaved = onSaved

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 570, height: 326),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        sheet = window
        request = NSTextField()
        request.placeholderString = "例如：晋中数据直达或临汾数据直达，都放到数据直达"
        request.setAccessibilityLabel("用一句话描述规则")
        request.delegate = self
        keywords = NSTextField()
        keywords.delegate = self
        keywords.setAccessibilityLabel("文件名包含")
        keywords.placeholderString = "多个关键词用逗号分隔"
        keywords.stringValue = editing?.keywords.joined(separator: "，") ?? keyword
        match = NSPopUpButton()
        match.setAccessibilityLabel("匹配方式")
        for value in ArchiveRuleMatch.allCases { match.addItem(withTitle: value.title) }
        if editing?.match == .all { match.selectItem(at: 1) }
        target = NSPopUpButton()
        target.setAccessibilityLabel("移到已有文件夹")
        target.addItem(withTitle: "选择文件夹")
        for folder in folderChoices { target.addItem(withTitle: folder.relative) }
        if let selected = editing?.folder ?? destination, let index = folderChoices.firstIndex(of: selected) {
            target.selectItem(at: index + 1)
        }
        target.target = self
        target.action = #selector(updateControls)
        match.target = self
        match.action = #selector(updateControls)
        generate = NSButton(title: "生成草稿", target: self, action: #selector(generateDraft))
        save = NSButton(title: movingCount == nil ? "保存规则" : "移动并保存规则", target: self, action: #selector(saveRule))
        save.keyEquivalent = "\r"
        let cancel = NSButton(title: "返回", target: self, action: #selector(cancelDraft))
        cancel.keyEquivalent = "\u{1b}"
        feedback = NSTextField(wrappingLabelWithString: "")
        feedback.font = .systemFont(ofSize: 11)
        feedback.textColor = .secondaryLabelColor
        feedback.maximumNumberOfLines = 2
        feedback.heightAnchor.constraint(equalToConstant: 31).isActive = true
        if route == nil { feedback.stringValue = "可直接填写关键词，或在「自动整理」选择模型。" }
        if folderChoices.isEmpty { feedback.stringValue = "请先在此账号的归档目录建立目标文件夹。" }

        let title = NSTextField(labelWithString: movingCount.map { "移动 \($0) 份文件并创建规则" } ?? (editing == nil ? "新建规则" : "编辑规则"))
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        let description = NSTextField(labelWithString: "用一句话描述规则")
        let draft = NSTextField(labelWithString: "规则草稿")
        draft.font = .systemFont(ofSize: 13, weight: .semibold)
        let requestRow = row([request, generate])
        let keywordsRow = row([label("文件名包含"), match, keywords])
        let targetRow = row([label("移到已有文件夹"), target, NSView()])
        target.widthAnchor.constraint(lessThanOrEqualToConstant: 380).isActive = true
        let buttons = row([NSView(), cancel, save])
        let body = NSStackView(views: [title, description, requestRow, draft, keywordsRow, targetRow, feedback, buttons])
        body.orientation = .vertical
        body.alignment = .leading
        body.spacing = 10
        body.setCustomSpacing(16, after: title)
        body.setCustomSpacing(17, after: requestRow)
        body.translatesAutoresizingMaskIntoConstraints = false
        let content = window.contentView!
        content.addSubview(body)
        NSLayoutConstraint.activate([
            body.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 22),
            body.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22),
            body.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            body.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -16)
        ] + [requestRow, keywordsRow, targetRow, feedback, buttons].map { $0.widthAnchor.constraint(equalTo: body.widthAnchor) })
        window.setContentSize(NSSize(width: 570, height: max(315, body.fittingSize.height + 36)))
        updateControls()
        parent.beginSheet(window)
        window.makeFirstResponder(route == nil ? keywords : request)
    }

    private func label(_ title: String) -> NSTextField {
        let label = NSTextField(labelWithString: title)
        label.widthAnchor.constraint(equalToConstant: 95).isActive = true
        return label
    }

    private func row(_ views: [NSView]) -> NSStackView {
        let row = NSStackView(views: views)
        row.alignment = .centerY
        row.spacing = 8
        return row
    }

    private var parsedKeywords: [String] {
        ArchiveOrganizationRule.normalize(keywords.stringValue.components(separatedBy: CharacterSet(charactersIn: ",，\n")))
    }

    private var localKeywords: [String]? {
        guard lockedDestination, target.indexOfSelectedItem > 0 else { return nil }
        return ArchiveOrganizationRule.literalAnyKeywords(from: request.stringValue)
    }

    @objc private func updateControls() {
        let ready = !saving && generation == nil
        request.isEnabled = ready
        keywords.isEnabled = ready
        match.isEnabled = ready
        target.isEnabled = ready && !lockedDestination && !folderChoices.isEmpty
        generate.isEnabled = ready && (route != nil || localKeywords != nil) && !folderChoices.isEmpty &&
            !request.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        save.isEnabled = ready && target.indexOfSelectedItem > 0 && ArchiveOrganizationRule.validKeywords(parsedKeywords)
    }

    func controlTextDidChange(_ obj: Notification) { updateControls() }

    @objc private func generateDraft() {
        guard generation == nil, let currentSheet = sheet else { return }
        let prompt = request.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }
        let selected = target.indexOfSelectedItem
        if let localKeywords {
            showDraft(match: .any, words: localKeywords, destination: selected)
            updateControls()
            return
        }
        guard let route else { return }
        let fixed = lockedDestination && folderChoices.indices.contains(selected - 1)
        let folders = fixed ? [folderChoices[selected - 1].relative] : folderChoices.map(\.relative)
        let defaultDestination = fixed ? 1 : (selected > 0 ? selected : nil)
        feedback.stringValue = "正在生成规则草稿…"
        generation = Task { @MainActor [weak self, generator] in
            let result: Result<ArchiveRuleDraft, Error>
            do { result = .success(try await generator(prompt, folders, defaultDestination, route)) }
            catch { result = .failure(error) }
            guard !Task.isCancelled, let self, self.sheet === currentSheet else { return }
            self.generation = nil
            switch result {
            case .success(let draft) where draft.destination > 0 && draft.destination <= folders.count
                && ArchiveOrganizationRule.validKeywords(draft.keywords):
                self.showDraft(match: draft.match, words: draft.keywords, destination: fixed ? selected : draft.destination)
            case .failure(let error as URLError) where error.code == .timedOut:
                self.feedback.stringValue = "等待模型响应超时。可重试，或直接填写关键词。"
            case .failure(MagpieTopicError.notMagpie):
                self.feedback.stringValue = "无法连接本机 Magpie。可直接填写关键词。"
            case .failure(MagpieTopicError.invalidOutput):
                self.feedback.stringValue = "未得到可用的规则草稿。请核对描述，或直接填写关键词。"
            case .failure:
                self.feedback.stringValue = "模型请求未完成。可重试，或直接填写关键词。"
            default:
                self.feedback.stringValue = "暂时无法生成草稿。可改写描述，或直接填写规则。"
            }
            self.updateControls()
        }
        updateControls()
    }

    private func showDraft(match mode: ArchiveRuleMatch, words: [String], destination: Int) {
        keywords.stringValue = words.joined(separator: "，")
        match.selectItem(at: mode == .any ? 0 : 1)
        target.selectItem(at: destination)
        feedback.stringValue = "请核对关键词、匹配方式和目标文件夹。"
    }

    @objc private func saveRule() {
        sheet?.makeFirstResponder(nil)
        let index = target.indexOfSelectedItem - 1
        let words = parsedKeywords
        guard !saving, generation == nil, folderChoices.indices.contains(index),
              ArchiveOrganizationRule.validKeywords(words) else { return }
        let rule = ArchiveOrganizationRule(id: existingRule?.id ?? UUID().uuidString, accountID: accountID,
                                           match: match.indexOfSelectedItem == 1 ? .all : .any,
                                           keywords: words, folder: folderChoices[index], enabled: existingRule?.enabled ?? true)
        saving = true
        updateControls()
        worker.saveOrganizationRule(rule) { [weak self] result in
            guard let self else { return }
            self.saving = false
            switch result {
            case .success:
                let callback = self.onSaved
                self.close()
                callback?()
            case .failure:
                self.feedback.stringValue = "无法保存规则，请核对目标文件夹后重试。"
                self.updateControls()
            }
        }
    }

    @objc private func cancelDraft() {
        guard !saving else { return }
        close()
    }

    private func close() {
        generation?.cancel()
        generation = nil
        if let sheet { sheet.sheetParent?.endSheet(sheet); sheet.orderOut(nil) }
        sheet = nil
        onSaved = nil
    }

    #if DESKTOP_TESTING
    var fixtureSheet: NSWindow? { sheet }
    var fixtureDraftReady: Bool { save?.isEnabled == true }
    var fixtureKeywords: [String] { parsedKeywords }
    func generateFixtureDraft(_ sentence: String) {
        request.stringValue = sentence
        updateControls()
        generate.performClick(nil)
    }
    func saveFixtureDraft() { save.performClick(nil) }
    #endif
}
