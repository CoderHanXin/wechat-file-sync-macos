import AppKit

final class TopicSettings: NSObject {
    typealias ReadModels = () async throws -> [MagpieTopicOption]

    let model = NSPopUpButton()
    let refresh = NSButton(title: "读取模型", target: nil, action: nil)
    let disconnect = NSButton(title: "断开连接", target: nil, action: nil)
    let feedback = NSTextField(wrappingLabelWithString: "")

    private let worker: DesktopWorker
    private let readModels: ReadModels
    private var options: [MagpieTopicOption] = []
    private var settings: ArchiveTopicSettings?
    private var busy = false
    private var loading: Task<Void, Never>?

    init(worker: DesktopWorker, readModels: ReadModels? = nil) {
        self.worker = worker
        let client = MagpieTopics()
        self.readModels = readModels ?? { try await client.options() }
        super.init()

        model.setAccessibilityLabel("Codex 模型与订阅账号")
        model.widthAnchor.constraint(equalToConstant: 260).isActive = true
        model.cell?.lineBreakMode = .byTruncatingMiddle
        model.target = self
        model.action = #selector(changeModel)
        refresh.target = self
        refresh.action = #selector(loadModels)
        disconnect.target = self
        disconnect.action = #selector(disconnectModel)
        feedback.font = .systemFont(ofSize: 11)
        feedback.textColor = .secondaryLabelColor
        showFeedback(nil)
        render()
    }

    func load() {
        guard !busy else { return }
        busy = true
        render()
        worker.topicSnapshot { [weak self] result in
            guard let self else { return }
            self.busy = false
            switch result {
            case .success(let snapshot):
                self.settings = snapshot.settings
                self.showFeedback(snapshot.feedback)
            case .failure:
                self.showFeedback("暂时无法读取主题归类设置。")
            }
            self.render()
        }
    }

    func cancelLoading() {
        guard let loading else { return }
        loading.cancel()
        self.loading = nil
        busy = false
        showFeedback(nil)
        render()
    }

    private func showFeedback(_ message: String?) {
        feedback.stringValue = message ?? ""
        feedback.isHidden = feedback.stringValue.isEmpty
    }

    private func render() {
        var choices = options
        if let route = settings?.route, !choices.contains(where: { $0.route == route }) {
            choices.insert(MagpieTopicOption(route: route, accountLabel: "当前订阅"), at: 0)
        }
        model.removeAllItems()
        if settings == nil { model.addItem(withTitle: choices.isEmpty ? "未连接 Magpie" : "请选择 Codex 模型") }
        for choice in choices {
            let name = choice.route.model.dropFirst("codex/".count)
            let item = NSMenuItem(title: "\(name) · \(choice.accountLabel)", action: nil, keyEquivalent: "")
            item.representedObject = choice.route
            model.menu?.addItem(item)
        }
        if let route = settings?.route,
           let selected = model.itemArray.first(where: { ($0.representedObject as? MagpieTopicRoute) == route }) {
            model.select(selected)
        } else {
            model.selectItem(at: 0)
        }
        model.isEnabled = !busy && !choices.isEmpty
        refresh.isEnabled = !busy
        disconnect.isEnabled = !busy && settings != nil
        disconnect.isHidden = settings == nil
    }

    @objc private func loadModels() {
        guard !busy else { return }
        busy = true
        showFeedback("正在读取本机 Magpie…")
        render()
        loading = Task { @MainActor [weak self, readModels] in
            let choices = try? await readModels()
            guard !Task.isCancelled, let self else { return }
            self.loading = nil
            self.busy = false
            self.options = choices ?? []
            if let choices {
                self.showFeedback(choices.isEmpty ? "请在 Magpie 中启用 ChatGPT 订阅及至少一个模型。" : nil)
            } else {
                self.showFeedback("无法读取 Magpie，请确认它在本机运行。")
            }
            self.render()
        }
    }

    @objc private func changeModel() {
        guard let route = model.selectedItem?.representedObject as? MagpieTopicRoute else { return }
        persist(ArchiveTopicSettings(route: route, automaticallyOrganize: settings?.automaticallyOrganize == true))
    }

    @objc private func disconnectModel() {
        persist(nil)
    }

    private func persist(_ updated: ArchiveTopicSettings?) {
        guard !busy, settings != updated else { return }
        busy = true
        render()
        worker.setTopicRoute(updated?.route, automaticallyOrganize: updated?.automaticallyOrganize == true) { [weak self] result in
            guard let self else { return }
            self.busy = false
            switch result {
            case .success:
                self.settings = updated
                self.showFeedback(nil)
            case .failure:
                self.showFeedback("无法保存主题归类设置。")
            }
            self.render()
        }
    }
}
