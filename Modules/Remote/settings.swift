//
//  settings.swift
//  Remote
//
//  Created by Serhiy Mytrovtsiy on 20/05/2026.
//  Using Swift 6.0.
//  Running on macOS 26.5.
//
//  Copyright © 2020 Serhiy Mytrovtsiy. All rights reserved.
//

import Cocoa
import Kit

internal class Settings: NSStackView, Settings_v {
    private let title: String
    
    public var toggleCallback: (() -> Void) = {}
    public var loadCallback: (() -> Void)?
    
    private var tabView: NSTabView?
    private var segmentedControl: NSSegmentedControl?
    
    private let machinesList: RemoteList = RemoteList()
    private let directNodesView: DirectNodesSettingsView = DirectNodesSettingsView()
    private let hostsContainer: NSStackView = NSStackView()
    private let hostsList: RemoteList = RemoteList()
    private let heroView: HeroView = HeroView()
    
    private var snapshot: RemoteSnapshot?
    
    public init(_ module: ModuleType) {
        self.title = module.stringValue
        
        super.init(frame: .zero)
        
        self.orientation = .vertical
        self.spacing = Constants.Settings.margin
        
        self.machinesList.toggleCallback = { [weak self] in self?.toggleCallback() }
        self.hostsList.toggleCallback = { [weak self] in self?.toggleCallback() }
        
        self.hostsContainer.orientation = .vertical
        self.hostsContainer.spacing = Constants.Settings.margin
        self.hostsContainer.addArrangedSubview(self.heroView)
        self.hostsContainer.addArrangedSubview(self.hostsList)
        self.heroView.widthAnchor.constraint(equalTo: self.hostsContainer.widthAnchor).isActive = true
        self.hostsList.widthAnchor.constraint(equalTo: self.hostsContainer.widthAnchor).isActive = true
        
        let settingsView = self.settings()
        self.addArrangedSubview(settingsView)
        settingsView.widthAnchor.constraint(equalTo: self.widthAnchor).isActive = true
        self.segmentedControl?.widthAnchor.constraint(equalTo: self.widthAnchor).isActive = true
        self.tabView?.widthAnchor.constraint(equalTo: self.widthAnchor).isActive = true
        
        self.renderAuthState(SystemStats.shared.isAuthorized)
        if !SystemStats.shared.isAuthorized && RemoteNodeStore.shared.nodes().isEmpty {
            self.selectTab(index: 1)
        }
        
        NotificationCenter.default.addObserver(self, selector: #selector(self.windowVisibilityChanged), name: .openWindow, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(self.handleRemoteState), name: .remoteState, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(self.handleDirectNodesChanged), name: .remoteDirectNodesChanged, object: nil)
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    deinit {
        NotificationCenter.default.removeObserver(self)
    }
    
    @objc private func windowVisibilityChanged(_ notification: Notification) {
        guard notification.userInfo?["state"] as? Bool == true, notification.userInfo?["module"] as? String == self.title else { return }
        self.loadCallback?()
        self.directNodesView.reload(snapshot: self.snapshot)
    }
    
    @objc private func handleRemoteState(_ notification: Notification) {
        guard let auth = notification.userInfo?["auth"] as? Bool else { return }
        DispatchQueue.main.async { [weak self] in
            self?.renderAuthState(auth)
            if auth, self?.window?.isVisible == true { self?.loadCallback?() }
        }
    }
    
    @objc private func handleDirectNodesChanged() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.directNodesView.reload(snapshot: self.snapshot)
        }
    }
    
    private func renderAuthState(_ authorized: Bool) {
        self.heroView.isHidden = authorized
        self.hostsList.isHidden = !authorized
    }
    
    private func selectTab(index: Int) {
        self.segmentedControl?.selectedSegment = index
        self.tabView?.selectTabViewItem(at: index)
    }
    
    public func load(widgets: [widget_t]) {
        if let snapshot = self.snapshot { self.render(snapshot) }
        self.directNodesView.reload(snapshot: self.snapshot)
    }
    
    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if self.window != nil { self.load(widgets: []) }
    }
    
    internal func update(_ snapshot: RemoteSnapshot) {
        self.snapshot = snapshot
        if self.window != nil {
            self.render(snapshot)
            self.directNodesView.reload(snapshot: snapshot)
        }
    }
    
    private func render(_ snapshot: RemoteSnapshot) {
        let sortedMachines = snapshot.machines.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        let sortedHosts = snapshot.hosts.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        let groups = snapshot.groups
        let groupById = Dictionary(groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let orderedGroups = self.depthFirstGroups(groups: groups, groupById: groupById)
        
        self.machinesList.update(machines: sortedMachines, orderedGroups: orderedGroups, groupById: groupById)
        self.hostsList.update(hosts: sortedHosts, orderedGroups: orderedGroups, groupById: groupById)
    }
    
    private func depthFirstGroups(groups: [RemoteGroup], groupById: [String: RemoteGroup]) -> [RemoteGroup] {
        var childrenByParent: [String: [RemoteGroup]] = [:]
        var roots: [RemoteGroup] = []
        for g in groups {
            if let pid = g.parentID, !pid.isEmpty, groupById[pid] != nil {
                childrenByParent[pid, default: []].append(g)
            } else {
                roots.append(g)
            }
        }
        for k in childrenByParent.keys {
            childrenByParent[k]?.sort { ($0.order ?? 0) < ($1.order ?? 0) }
        }
        roots.sort { ($0.order ?? 0) < ($1.order ?? 0) }
        
        var ordered: [RemoteGroup] = []
        var visited: Set<String> = []
        func walk(_ g: RemoteGroup) {
            if visited.contains(g.id) { return }
            visited.insert(g.id)
            ordered.append(g)
            for c in childrenByParent[g.id] ?? [] { walk(c) }
        }
        for r in roots { walk(r) }
        return ordered
    }
    
    private func settings() -> NSStackView {
        let view = NSStackView()
        
        view.orientation = .vertical
        view.spacing = Constants.Settings.margin
        view.translatesAutoresizingMaskIntoConstraints = false
        
        let segmentedControl = NSSegmentedControl(
            labels: [localizedString("Machines"), localizedString("Direct"), localizedString("Hosts")],
            trackingMode: .selectOne,
            target: self,
            action: #selector(self.switchTabs)
        )
        segmentedControl.segmentDistribution = .fillEqually
        segmentedControl.selectSegment(withTag: 0)
        self.segmentedControl = segmentedControl
        
        let tabView = NSTabView()
        tabView.translatesAutoresizingMaskIntoConstraints = false
        tabView.tabViewType = .noTabsNoBorder
        tabView.tabViewBorderType = .none
        tabView.drawsBackground = false
        self.tabView = tabView
        
        let machinesTab = NSTabViewItem()
        machinesTab.label = localizedString("Machines")
        machinesTab.view = self.machinesList
        tabView.addTabViewItem(machinesTab)
        
        let directTab = NSTabViewItem()
        directTab.label = localizedString("Direct")
        directTab.view = self.directNodesView
        tabView.addTabViewItem(directTab)
        
        let hostsTab = NSTabViewItem()
        hostsTab.label = localizedString("Hosts")
        hostsTab.view = self.hostsContainer
        tabView.addTabViewItem(hostsTab)
        
        view.addArrangedSubview(segmentedControl)
        view.addArrangedSubview(tabView)
        
        return view
    }
    
    @objc func switchTabs(sender: NSSegmentedControl) {
        self.tabView?.selectTabViewItem(at: sender.selectedSegment)
    }
}

// MARK: - Direct Linux Nodes Management

private class DirectNodesSettingsView: ScrollableStackView {
    private let listContainer: NSStackView = {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .width
        stack.spacing = Constants.Settings.margin
        return stack
    }()
    
    private let nameField = NSTextField()
    private let urlField = NSTextField()
    private let tokenField = NSSecureTextField()
    private let groupField = NSTextField()
    private let statusLabel: NSTextField = {
        let field = NSTextField(labelWithString: "")
        field.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        field.textColor = .secondaryLabelColor
        field.maximumNumberOfLines = 1
        field.lineBreakMode = .byTruncatingTail
        return field
    }()
    private let saveButton = NSButton()
    private let cancelButton = NSButton()
    private let testButton = NSButton()
    
    private var editingNodeID: String?
    private var probeTask: Task<Void, Never>?
    
    public init() {
        super.init(frame: .zero)
        
        self.autoresizingMask = [.width, .height]
        self.stackView.orientation = .vertical
        self.stackView.alignment = .width
        self.stackView.spacing = Constants.Settings.margin
        
        self.stackView.addArrangedSubview(self.listContainer)
        self.stackView.addArrangedSubview(self.buildFormSection())
        self.stackView.addArrangedSubview(self.buildHintSection())
        
        self.reload(snapshot: nil)
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    deinit {
        self.probeTask?.cancel()
    }
    
    private func buildFormSection() -> PreferencesSection {
        self.configureField(self.nameField, placeholder: "Linux Dev Box")
        self.configureField(self.urlField, placeholder: "http://192.168.1.50:9108")
        self.configureField(self.tokenField, placeholder: localizedString("Optional Bearer token"))
        self.configureField(self.groupField, placeholder: "Linux")
        
        self.testButton.title = localizedString("Test")
        self.testButton.bezelStyle = .rounded
        self.testButton.target = self
        self.testButton.action = #selector(self.testConnection)
        
        self.cancelButton.title = localizedString("Cancel")
        self.cancelButton.bezelStyle = .rounded
        self.cancelButton.target = self
        self.cancelButton.action = #selector(self.cancelEdit)
        self.cancelButton.isHidden = true
        
        self.saveButton.title = localizedString("Add node")
        self.saveButton.bezelStyle = .rounded
        self.saveButton.target = self
        self.saveButton.action = #selector(self.saveNode)
        
        let actionRow = NSStackView(views: [self.statusLabel, NSView(), self.testButton, self.cancelButton, self.saveButton])
        actionRow.orientation = .horizontal
        actionRow.alignment = .centerY
        actionRow.spacing = 6
        
        return PreferencesSection(title: localizedString("Add Linux / Direct node"), [
            PreferencesRow(localizedString("Name"), component: self.nameField),
            PreferencesRow(localizedString("Endpoint URL"), component: self.urlField),
            PreferencesRow(localizedString("Bearer token"), component: self.tokenField),
            PreferencesRow(localizedString("Group"), component: self.groupField),
            actionRow
        ])
    }
    
    private func buildHintSection() -> PreferencesSection {
        let hint = NSTextField(
            wrappingLabelWithString: localizedString("Run LinuxAgent/install.sh on your Linux machine, or forward port 9108 over SSH (-L 9108:127.0.0.1:9108).")
        )
        hint.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        hint.textColor = .secondaryLabelColor
        return PreferencesSection(title: localizedString("Linux Agent"), [hint])
    }
    
    private func configureField(_ field: NSTextField, placeholder: String) {
        field.placeholderString = placeholder
        field.font = NSFont.systemFont(ofSize: 12)
        field.usesSingleLineMode = true
        field.widthAnchor.constraint(equalToConstant: 240).isActive = true
    }
    
    public func reload(snapshot: RemoteSnapshot?) {
        for subview in self.listContainer.arrangedSubviews {
            self.listContainer.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }
        
        let nodes = RemoteNodeStore.shared.nodes()
        guard !nodes.isEmpty else {
            self.listContainer.addArrangedSubview(
                PreferencesSection(title: localizedString("Direct nodes"), subtitle: localizedString("No direct nodes configured"))
            )
            return
        }
        
        let onlineByNodeID: [String: Bool] = Dictionary(
            (snapshot?.machines ?? []).compactMap { machine -> (String, Bool)? in
                guard let nodeID = machine.directNodeID else { return nil }
                return (nodeID, machine.online)
            },
            uniquingKeysWith: { _, latest in latest }
        )
        
        let section = PreferencesSection(title: localizedString("Direct nodes"))
        for node in nodes {
            section.add(self.nodeRow(node, online: onlineByNodeID[node.id]))
        }
        self.listContainer.addArrangedSubview(section)
    }
    
    private func nodeRow(_ node: RemoteNodeConfig, online: Bool?) -> NSView {
        let dotColor: NSColor
        if !node.enabled {
            dotColor = .tertiaryLabelColor
        } else if online == true {
            dotColor = .systemGreen
        } else {
            dotColor = .systemRed
        }
        let dot = DotView(color: dotColor)
        
        let titleField = NSTextField(labelWithString: node.displayName)
        titleField.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        
        var subtitleParts = [node.url]
        if let group = node.normalizedGroup {
            subtitleParts.append(group)
        }
        let subtitleField = NSTextField(labelWithString: subtitleParts.joined(separator: " · "))
        subtitleField.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        subtitleField.textColor = .secondaryLabelColor
        
        let textStack = NSStackView(views: [titleField, subtitleField])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1
        
        let editBtn = NSButton()
        editBtn.bezelStyle = .inline
        editBtn.isBordered = false
        editBtn.image = NSImage(systemSymbolName: "pencil", accessibilityDescription: localizedString("Edit"))
        editBtn.contentTintColor = .secondaryLabelColor
        editBtn.identifier = NSUserInterfaceItemIdentifier(node.id)
        editBtn.target = self
        editBtn.action = #selector(self.editNode(_:))
        
        let deleteBtn = NSButton()
        deleteBtn.bezelStyle = .inline
        deleteBtn.isBordered = false
        deleteBtn.image = NSImage(systemSymbolName: "trash", accessibilityDescription: localizedString("Delete"))
        deleteBtn.contentTintColor = .systemRed
        deleteBtn.identifier = NSUserInterfaceItemIdentifier(node.id)
        deleteBtn.target = self
        deleteBtn.action = #selector(self.deleteNode(_:))
        
        let toggle = self.switchView(action: #selector(self.toggleNode(_:)), state: node.enabled)
        toggle.identifier = NSUserInterfaceItemIdentifier(node.id)
        
        let row = NSStackView(views: [dot, textStack, NSView(), editBtn, deleteBtn, toggle])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fill
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: Constants.Settings.margin / 2, left: 0, bottom: (Constants.Settings.margin / 2) - 1, right: 0)
        return row
    }
    
    @objc private func toggleNode(_ sender: NSControl) {
        guard let nodeID = sender.identifier?.rawValue else { return }
        RemoteNodeStore.shared.setEnabled(controlState(sender), for: nodeID)
    }
    
    @objc private func editNode(_ sender: NSButton) {
        guard let nodeID = sender.identifier?.rawValue,
              let node = RemoteNodeStore.shared.node(id: nodeID) else { return }
        self.editingNodeID = nodeID
        self.nameField.stringValue = node.name
        self.urlField.stringValue = node.url
        self.tokenField.stringValue = RemoteNodeStore.shared.token(for: nodeID) ?? ""
        self.groupField.stringValue = node.group
        self.saveButton.title = localizedString("Save")
        self.cancelButton.isHidden = false
        self.setStatus("", color: .secondaryLabelColor)
    }
    
    @objc private func cancelEdit() {
        self.resetForm()
    }
    
    @objc private func deleteNode(_ sender: NSButton) {
        guard let nodeID = sender.identifier?.rawValue else { return }
        if self.editingNodeID == nodeID {
            self.resetForm()
        }
        RemoteNodeStore.shared.remove(id: nodeID)
    }
    
    @objc private func testConnection() {
        let rawURL = self.urlField.stringValue
        let token = self.tokenField.stringValue
        self.probeTask?.cancel()
        self.testButton.isEnabled = false
        self.setStatus(localizedString("Testing..."), color: .secondaryLabelColor)
        
        self.probeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.testButton.isEnabled = true }
            do {
                let result = try await RemoteNodeStore.shared.probe(rawURL: rawURL, token: token)
                guard !Task.isCancelled else { return }
                if self.nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   let detectedName = result.name, !detectedName.isEmpty {
                    self.nameField.stringValue = detectedName
                }
                let osDesc = [result.os, result.kernel].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                self.setStatus(osDesc.isEmpty ? localizedString("Connected") : "\(localizedString("Connected")): \(osDesc)", color: .systemGreen)
            } catch {
                guard !Task.isCancelled else { return }
                self.setStatus(error.localizedDescription, color: .systemRed)
            }
        }
    }
    
    @objc private func saveNode() {
        let rawURL = self.urlField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let normalized = RemoteNodeEndpoint.normalizeURL(rawURL) else {
            self.setStatus(localizedString("Invalid endpoint URL"), color: .systemRed)
            return
        }
        let existing = self.editingNodeID.flatMap { RemoteNodeStore.shared.node(id: $0) }
        let config = RemoteNodeConfig(
            id: existing?.id ?? UUID().uuidString,
            name: self.nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
            url: normalized.absoluteString,
            group: self.groupField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
            enabled: existing?.enabled ?? true
        )
        let token = self.tokenField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        RemoteNodeStore.shared.upsert(config, token: token.isEmpty ? nil : token)
        self.resetForm()
        self.setStatus(localizedString("Saved"), color: .systemGreen)
    }
    
    private func resetForm() {
        self.editingNodeID = nil
        self.nameField.stringValue = ""
        self.urlField.stringValue = ""
        self.tokenField.stringValue = ""
        self.groupField.stringValue = ""
        self.saveButton.title = localizedString("Add node")
        self.cancelButton.isHidden = true
    }
    
    private func setStatus(_ text: String, color: NSColor) {
        self.statusLabel.stringValue = text
        self.statusLabel.textColor = color
    }
}

private class HeroView: NSView {
    private let view: NSStackView = NSStackView()
    
    public init() {
        super.init(frame: .zero)
        
        self.translatesAutoresizingMaskIntoConstraints = false
        
        self.view.orientation = .vertical
        self.view.alignment = .centerX
        self.view.spacing = 14
        self.view.edgeInsets = NSEdgeInsets(top: 32, left: 32, bottom: 32, right: 32)
        self.view.translatesAutoresizingMaskIntoConstraints = false
        
        let title = NSTextField(labelWithString: "System Stats")
        title.font = NSFont.systemFont(ofSize: 22, weight: .semibold)
        title.alignment = .center
        
        let subtitleText = localizedString("Monitor and control your Macs from anywhere. Sign in to your System Stats account to see all your devices and hosts in one place.")
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let subtitle = NSTextField(wrappingLabelWithString: subtitleText)
        subtitle.attributedStringValue = NSAttributedString(string: subtitleText, attributes: [
            .font: NSFont.systemFont(ofSize: 13),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: paragraph
        ])
        subtitle.alignment = .center
        subtitle.maximumNumberOfLines = 0
        subtitle.preferredMaxLayoutWidth = 420
        subtitle.widthAnchor.constraint(lessThanOrEqualToConstant: 460).isActive = true
        
        let bullets = NSStackView()
        bullets.orientation = .vertical
        bullets.alignment = .leading
        bullets.spacing = 8
        let bulletItems: [String] = [
            localizedString("Live CPU, RAM, disk and network metrics"),
            localizedString("Get notified when a device goes offline or hits a threshold"),
            localizedString("Monitor HTTP, ICMP and custom endpoints")
        ]
        for line in bulletItems {
            bullets.addArrangedSubview(self.bulletRow(line))
        }
        
        let loginButton = NSButton(title: localizedString("Sign in"), target: self, action: #selector(self.loginAction))
        loginButton.bezelStyle = .rounded
        loginButton.keyEquivalent = "\r"
        loginButton.controlSize = .large
        
        self.view.addArrangedSubview(title)
        self.view.addArrangedSubview(subtitle)
        self.view.addArrangedSubview(bullets)
        self.view.addArrangedSubview(loginButton)
        
        self.addSubview(self.view)
        
        NSLayoutConstraint.activate([
            self.view.centerXAnchor.constraint(equalTo: self.centerXAnchor),
            self.view.centerYAnchor.constraint(equalTo: self.centerYAnchor),
            self.view.topAnchor.constraint(greaterThanOrEqualTo: self.topAnchor),
            self.view.bottomAnchor.constraint(lessThanOrEqualTo: self.bottomAnchor),
            self.view.leadingAnchor.constraint(greaterThanOrEqualTo: self.leadingAnchor),
            self.view.trailingAnchor.constraint(lessThanOrEqualTo: self.trailingAnchor)
        ])
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    private func bulletRow(_ text: String) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .firstBaseline
        row.spacing = 8
        
        let check = NSImageView()
        check.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)
        check.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        check.contentTintColor = .systemGreen
        
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 12)
        label.textColor = .labelColor
        
        row.addArrangedSubview(check)
        row.addArrangedSubview(label)
        
        return row
    }
    
    @objc private func loginAction() {
        SystemStats.shared.login()
    }
}

internal class RemoteList: ScrollableStackView {
    public var toggleCallback: (() -> Void) = {}
    
    private var sections: [PreferencesSection] = []
    
    public init() {
        super.init(frame: .zero)
        
        self.autoresizingMask = [.width, .height]
        
        self.stackView.orientation = .vertical
        self.stackView.alignment = .width
        self.stackView.spacing = Constants.Settings.margin
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    fileprivate func reset() {
        for s in self.sections {
            self.stackView.removeArrangedSubview(s)
            s.removeFromSuperview()
        }
        self.sections.removeAll()
    }
    
    fileprivate func append(_ section: PreferencesSection) {
        self.stackView.addArrangedSubview(section)
        self.sections.append(section)
    }
    
    fileprivate func groupPath(for group: RemoteGroup, in groupById: [String: RemoteGroup]) -> String {
        var parts: [String] = [group.name]
        var current = group
        var seen: Set<String> = [group.id]
        while let pid = current.parentID, !pid.isEmpty, let parent = groupById[pid], !seen.contains(parent.id) {
            parts.insert(parent.name, at: 0)
            seen.insert(parent.id)
            current = parent
        }
        return parts.joined(separator: " › ")
    }
    
    // swiftlint:disable:next function_parameter_count
    fileprivate func row(id: String, storeKey: String, status: Bool?, name: String, url: URL?, subtitle: String) -> NSView {
        let toggle = self.switchView(action: #selector(self.toggle), state: Store.shared.bool(key: storeKey, defaultValue: true))
        toggle.identifier = NSUserInterfaceItemIdentifier(storeKey)
        
        let dot = DotView(color: self.dotColor(status))
        
        let titleField = TextView()
        titleField.stringValue = name
        titleField.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        
        let titleRow = NSStackView()
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 4
        titleRow.addArrangedSubview(titleField)
        
        if let url {
            titleRow.addArrangedSubview(LinkButton(url))
        }
        
        let textStack = NSStackView()
        textStack.orientation = .vertical
        textStack.spacing = 0
        textStack.alignment = .leading
        textStack.addArrangedSubview(titleRow)
        
        if !subtitle.isEmpty {
            let subtitleField = TextView()
            subtitleField.font = NSFont.systemFont(ofSize: 12, weight: .regular)
            subtitleField.textColor = .secondaryLabelColor
            subtitleField.stringValue = subtitle
            textStack.addArrangedSubview(subtitleField)
            textStack.addArrangedSubview(NSView())
        }
        
        let row = NSStackView(views: [dot, textStack, NSView(), toggle])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fill
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: Constants.Settings.margin / 2, left: 0, bottom: (Constants.Settings.margin / 2) - 1, right: 0)
        row.identifier = NSUserInterfaceItemIdentifier(id)
        
        return row
    }
    
    private func dotColor(_ status: Bool?) -> NSColor {
        switch status {
        case .some(true): return .systemGreen
        case .some(false): return .systemRed
        case .none: return .clear
        }
    }
    
    @objc private func toggle(_ sender: NSControl) {
        guard let key = sender.identifier?.rawValue else { return }
        Store.shared.set(key: key, value: controlState(sender))
        self.toggleCallback()
    }
    
    public func update(machines: [RemoteMachine], orderedGroups: [RemoteGroup], groupById: [String: RemoteGroup]) {
        self.reset()
        
        guard !machines.isEmpty else {
            self.append(PreferencesSection(title: localizedString("Machines"), subtitle: localizedString("No machines yet")))
            return
        }
        
        var byGroup: [String: [RemoteMachine]] = [:]
        var ungrouped: [RemoteMachine] = []
        for m in machines {
            if let gid = m.groupID, !gid.isEmpty, groupById[gid] != nil {
                byGroup[gid, default: []].append(m)
            } else {
                ungrouped.append(m)
            }
        }
        
        if !ungrouped.isEmpty {
            let section = PreferencesSection()
            for m in ungrouped {
                section.add(self.row(
                    id: "machine_\(m.id)",
                    storeKey: "\(ModuleType.remote.stringValue)_machine_\(m.id)",
                    status: m.online,
                    name: m.displayName,
                    url: m.uri,
                    subtitle: m.subtitle
                ))
            }
            self.append(section)
        }
        
        for group in orderedGroups {
            let inGroup = byGroup[group.id] ?? []
            if inGroup.isEmpty { continue }
            let section = PreferencesSection(title: self.groupPath(for: group, in: groupById))
            for m in inGroup {
                section.add(self.row(
                    id: "machine_\(m.id)",
                    storeKey: "\(ModuleType.remote.stringValue)_machine_\(m.id)",
                    status: m.online,
                    name: m.displayName,
                    url: m.uri,
                    subtitle: m.subtitle
                ))
            }
            self.append(section)
        }
    }
    
    public func update(hosts: [RemoteHost], orderedGroups: [RemoteGroup], groupById: [String: RemoteGroup]) {
        self.reset()
        
        guard !hosts.isEmpty else {
            self.append(PreferencesSection(title: localizedString("Hosts"), subtitle: localizedString("No hosts yet")))
            return
        }
        
        var byGroup: [String: [RemoteHost]] = [:]
        var ungrouped: [RemoteHost] = []
        for host in hosts {
            if let gid = host.displayGroupID, !gid.isEmpty, groupById[gid] != nil {
                byGroup[gid, default: []].append(host)
            } else {
                ungrouped.append(host)
            }
        }
        
        if !ungrouped.isEmpty {
            let section = PreferencesSection()
            for host in ungrouped {
                section.add(self.row(
                    id: "host_\(host.id)",
                    storeKey: "\(ModuleType.remote.stringValue)_host_\(host.id)",
                    status: host.status,
                    name: host.displayName,
                    url: host.uri,
                    subtitle: host.subtitle
                ))
            }
            self.append(section)
        }
        
        for group in orderedGroups {
            guard let inGroup = byGroup[group.id], !inGroup.isEmpty else { continue }
            let section = PreferencesSection(title: self.groupPath(for: group, in: groupById))
            for host in inGroup {
                section.add(self.row(
                    id: "host_\(host.id)",
                    storeKey: "\(ModuleType.remote.stringValue)_host_\(host.id)",
                    status: host.status,
                    name: host.displayName,
                    url: host.uri,
                    subtitle: host.subtitle
                ))
            }
            self.append(section)
        }
    }
}
