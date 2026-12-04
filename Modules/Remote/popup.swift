//
//  popup.swift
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

internal enum RemoteItem {
    case machine(RemoteMachine)
    case host(RemoteHost)
    
    var id: String {
        switch self {
        case .machine(let m): return "machine-\(m.id)"
        case .host(let h): return "host-\(h.id)"
        }
    }
    
    var name: String {
        switch self {
        case .machine(let m): return m.displayName
        case .host(let h): return h.displayName
        }
    }
    
    var url: URL? {
        switch self {
        case .machine(let m): return m.uri
        case .host(let h): return h.uri
        }
    }
    
    var status: Bool {
        switch self {
        case .machine(let m): return m.online
        case .host(let h): return h.lastStatus?.lowercased() == "up"
        }
    }
}

internal class Popup: PopupWrapper {
    internal var loadCallback: ((_ refreshMachines: Bool) -> Void)?
    internal var directTargetProvider: ((String) -> DirectStreamTarget?)?
    
    private var checkedAt: [String: String] = [:]
    private var metrics: [String: RemoteMachineUpdate] = [:]
    private var hostHistory: [String: GridChartData] = [:]
    private var loginPrompt: EmptyView? = nil
    
    private var groups: NSStackView = {
        let view = NSStackView()
        view.spacing = Constants.Popup.spacing * 2
        view.orientation = .vertical
        view.alignment = .leading
        view.translatesAutoresizingMaskIntoConstraints = false
        return view
    }()
    
    private var authorized: Bool = SystemStats.shared.isAuthorized
    private var snapshot: RemoteSnapshot?
    private var visible: Bool = false
    private var cloudStreams: [[String]: RemoteMachineStream] = [:]
    private var directStreams: [String: RemoteMachineStream] = [:]
    private var currentCloudMachineIDs: [String] = []
    private var currentDirectMachineIDs: [String] = []
    
    private var hasVisibleContent: Bool {
        if self.authorized { return true }
        if let snapshot = self.snapshot, !snapshot.machines.isEmpty || !snapshot.hosts.isEmpty {
            return true
        }
        return RemoteNodeStore.shared.nodes().contains(where: { $0.enabled })
    }
    
    public init(_ module: ModuleType) {
        super.init(module, frame: NSRect(x: 0, y: 0, width: Constants.Popup.width, height: 0))
        
        self.orientation = .vertical
        self.alignment = .leading
        self.distribution = .fill
        self.spacing = 0
        self.setClippingResistancePriority(.defaultLow, for: .vertical)
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    private func recalculateHeight() {
        self.layoutSubtreeIfNeeded()
        let h = self.fittingSize.height
        if h > 0 && (self.frame.size.height != h || self.frame.size.width != Constants.Popup.width) {
            self.setFrameSize(NSSize(width: Constants.Popup.width, height: h))
            self.sizeCallback?(self.frame.size)
        }
    }
    
    public override func loadContent() {
        self.loginPrompt = EmptyView(height: 70, msg: localizedString("Sign in to System Stats or add a Direct Linux node in Settings"))
        self.updatePromptVisibility()
        if let snapshot = self.snapshot {
            self.render(snapshot)
        }
    }
    
    public override func unloadContent() {
        self.loginPrompt = nil
        self.groups.subviews.forEach { $0.removeFromSuperview() }
    }
    
    public func authorizationStatus(_ status: Bool) {
        self.authorized = status
        if !status {
            self.stopCloudStreams()
            self.currentCloudMachineIDs = []
        }
        self.updatePromptVisibility()
        if status && self.visible {
            self.loadCallback?(false)
        }
        self.syncStreams()
        self.recalculateHeight()
    }
    
    private func updatePromptVisibility() {
        guard self.contentLoaded else { return }
        if !self.hasVisibleContent {
            if let loginPrompt = self.loginPrompt, loginPrompt.superview == nil {
                self.addSection(loginPrompt)
            }
            self.groups.removeFromSuperview()
        } else {
            self.loginPrompt?.removeFromSuperview()
            if self.groups.superview == nil {
                self.addSection(self.groups)
            }
        }
    }
    
    public override func appear() {
        super.appear()
        guard !self.visible else { return }
        self.visible = true
        self.loadCallback?(false)
        self.syncStreams()
    }
    
    public override func disappear() {
        super.disappear()
        self.visible = false
        self.stopAllStreams()
    }
    
    private func syncStreams() {
        guard self.visible else { return }
        
        // 1. System Stats cloud fleet SSE streams.
        if self.authorized {
            let ids = self.currentCloudMachineIDs
            let limit = RemoteMachineStream.maxMachines
            let batches = stride(from: 0, to: ids.count, by: limit).map { start in
                Array(ids[start..<min(start + limit, ids.count)])
            }
            for (batch, stream) in self.cloudStreams where !batches.contains(batch) {
                stream.stop()
                self.cloudStreams.removeValue(forKey: batch)
            }
            for batch in batches where self.cloudStreams[batch] == nil {
                let stream = RemoteMachineStream(machineIDs: batch) { [weak self] update, snapshot in
                    self?.apply(update, snapshot: snapshot)
                }
                self.cloudStreams[batch] = stream
                stream.start()
            }
        } else {
            self.stopCloudStreams()
        }
        
        // 2. Direct Linux agent live SSE streams (only active while popup is open).
        let desiredDirect = Set(self.currentDirectMachineIDs)
        for (id, stream) in self.directStreams where !desiredDirect.contains(id) {
            stream.stop()
            self.directStreams.removeValue(forKey: id)
        }
        for id in self.currentDirectMachineIDs where self.directStreams[id] == nil {
            guard let target = self.directTargetProvider?(id) else { continue }
            let stream = RemoteMachineStream(
                baseURL: target.baseURL,
                auth: .bearer(target.token),
                machineID: target.machineID
            ) { [weak self] update, snapshot in
                self?.apply(update, snapshot: snapshot)
            }
            self.directStreams[id] = stream
            stream.start()
        }
    }
    
    private func stopCloudStreams() {
        self.cloudStreams.values.forEach { $0.stop() }
        self.cloudStreams.removeAll()
    }
    
    private func stopAllStreams() {
        self.stopCloudStreams()
        self.directStreams.values.forEach { $0.stop() }
        self.directStreams.removeAll()
    }
    
    private func apply(_ update: RemoteMachineUpdate, snapshot: Bool) {
        let previous = snapshot ? nil : self.metrics[update.machineID]
        if let disks = update.modules?.disk, !disks.isEmpty, disks.keys != previous?.modules?.disk?.keys,
           let machine = self.snapshot?.machines.first(where: { $0.id == update.machineID }),
           !machine.isDirect,
           disks.keys != machine.modules?.disk?.keys || machine.rootDiskID(in: update.modules) == nil {
            self.loadCallback?(true)
        }
        let preview = RemotePreview(cpu: update.preview?.cpu ?? previous?.preview?.cpu, ram: update.preview?.ram ?? previous?.preview?.ram)
        let merged = RemoteMachineUpdate(machineID: update.machineID, preview: preview, modules: update.modules ?? previous?.modules)
        self.metrics[update.machineID] = merged
        for group in self.groups.arrangedSubviews.compactMap({ $0 as? GroupView }) {
            if let row = group.machineRow(update.machineID) {
                row.updateMetrics(merged)
                break
            }
        }
    }
    
    internal func callback(_ snapshot: RemoteSnapshot) {
        self.snapshot = snapshot
        let machineIDs = Set(snapshot.machines.map { $0.id })
        self.metrics = self.metrics.filter { machineIDs.contains($0.key) }
        let ids = Set(snapshot.hosts.map { $0.id })
        self.hostHistory = self.hostHistory.filter { ids.contains($0.key) }
        self.checkedAt = self.checkedAt.filter { ids.contains($0.key) }
        snapshot.hosts.forEach { host in
            let history = self.hostHistory[host.id] ?? GridChartData(capacity: 24)
            self.hostHistory[host.id] = history
            guard let ts = host.checkTimestamp, self.checkedAt[host.id] != ts else { return }
            self.checkedAt[host.id] = ts
            history.append(host.lastStatus?.lowercased() == "up")
        }
        guard self.contentLoaded else { return }
        self.updatePromptVisibility()
        self.render(snapshot)
    }
    
    private func render(_ snapshot: RemoteSnapshot) {
        let enabledMachines = snapshot.machines.filter { $0.state }
        let enabledHosts = snapshot.hosts.filter { $0.state }
        let singleMachine = enabledMachines.count == 1 && enabledHosts.isEmpty
        
        let groupById = Dictionary(snapshot.groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let sortedMachines = enabledMachines.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        let sortedHosts = enabledHosts.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        
        var machinesByGroup: [String: [RemoteMachine]] = [:]
        var ungroupedMachines: [RemoteMachine] = []
        for m in sortedMachines {
            if let gid = m.groupID, !gid.isEmpty, groupById[gid] != nil {
                machinesByGroup[gid, default: []].append(m)
            } else {
                ungroupedMachines.append(m)
            }
        }
        var hostsByGroup: [String: [RemoteHost]] = [:]
        var ungroupedHosts: [RemoteHost] = []
        for h in sortedHosts {
            if let gid = h.displayGroupID, !gid.isEmpty, groupById[gid] != nil {
                hostsByGroup[gid, default: []].append(h)
            } else {
                ungroupedHosts.append(h)
            }
        }
        
        var groups: [(id: String, title: String?, machines: [RemoteMachine], hosts: [RemoteHost])] = []
        if !ungroupedMachines.isEmpty || !ungroupedHosts.isEmpty {
            groups.append((id: "", title: nil, machines: ungroupedMachines, hosts: ungroupedHosts))
        }
        for group in snapshot.groups {
            let machines = machinesByGroup[group.id] ?? []
            let hosts = hostsByGroup[group.id] ?? []
            if !machines.isEmpty || !hosts.isEmpty {
                groups.append((id: group.id, title: group.name, machines: machines, hosts: hosts))
            }
        }
        
        let sectorIDs = Set(groups.map { $0.id })
        self.groups.subviews.compactMap { $0 as? GroupView }.filter { !sectorIDs.contains($0.id) }.forEach { $0.removeFromSuperview() }
        
        groups.forEach { sector in
            if let view = self.groups.subviews.compactMap({ $0 as? GroupView }).first(where: { $0.id == sector.id }) {
                view.update(
                    title: sector.title,
                    machines: sector.machines,
                    hosts: sector.hosts,
                    history: self.hostHistory,
                    metrics: self.metrics,
                    autoExpandSingle: singleMachine
                )
            } else {
                let startExpanded = singleMachine || sector.id.hasPrefix(DirectNodesController.syntheticGroupPrefix)
                let view = GroupView(id: sector.id, title: sector.title, initiallyExpanded: startExpanded)
                view.sizeCallback = { [weak self] in self?.recalculateHeight() }
                view.update(
                    title: sector.title,
                    machines: sector.machines,
                    hosts: sector.hosts,
                    history: self.hostHistory,
                    metrics: self.metrics,
                    autoExpandSingle: singleMachine
                )
                self.groups.addArrangedSubview(view)
                view.widthAnchor.constraint(equalTo: self.groups.widthAnchor).isActive = true
            }
        }
        
        groups.enumerated().forEach { (index, sector) in
            if let view = self.groups.arrangedSubviews.compactMap({ $0 as? GroupView }).first(where: { $0.id == sector.id }) {
                if self.groups.arrangedSubviews.indices.contains(index), self.groups.arrangedSubviews[index] === view {
                    return
                }
                self.groups.removeArrangedSubview(view)
                self.groups.insertArrangedSubview(view, at: index)
            }
        }
        
        self.currentCloudMachineIDs = enabledMachines.filter { !$0.isDirect }.map { $0.id }.sorted()
        self.currentDirectMachineIDs = enabledMachines.filter { $0.isDirect }.map { $0.id }.sorted()
        self.syncStreams()
        
        self.recalculateHeight()
    }
}

private class GroupView: NSStackView {
    public let id: String
    public var sizeCallback: (() -> Void)?
    
    private var titleLabel: NSTextField?
    private var header: NSStackView?
    private let statusDot = DotView(color: .tertiaryLabelColor)
    private let chevron = NSImageView()
    private var collapsed: Bool
    
    private let body: NSStackView = {
        let v = NSStackView()
        v.orientation = .vertical
        v.alignment = .leading
        v.distribution = .fill
        v.spacing = 0
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }()
    
    public init(id: String, title: String?, initiallyExpanded: Bool = false) {
        self.id = id
        self.collapsed = !initiallyExpanded
        super.init(frame: .zero)
        
        self.orientation = .vertical
        self.alignment = .leading
        self.distribution = .fill
        self.spacing = 0
        self.translatesAutoresizingMaskIntoConstraints = false
        
        self.wantsLayer = true
        self.layer?.cornerRadius = Constants.Popup.radius
        
        if let title, !title.isEmpty {
            self.body.edgeInsets = NSEdgeInsets(top: 0, left: 2, bottom: 4, right: 2)
            
            let header = NSStackView()
            header.orientation = .horizontal
            header.alignment = .centerY
            header.spacing = 4
            header.edgeInsets = NSEdgeInsets(top: 12, left: Constants.Popup.margins, bottom: 12, right: Constants.Popup.margins)
            header.translatesAutoresizingMaskIntoConstraints = false
            header.setHuggingPriority(NSLayoutConstraint.Priority(500), for: .vertical)
            
            let label = makePopupLabel(
                title,
                font: .systemFont(ofSize: 11, weight: .semibold),
                color: .secondaryLabelColor,
                alignment: .left
            )
            self.titleLabel = label
            
            self.chevron.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
            self.chevron.contentTintColor = .secondaryLabelColor
            self.updateChevron()
            
            header.addArrangedSubview(self.statusDot)
            header.addArrangedSubview(label)
            header.addArrangedSubview(NSView())
            header.addArrangedSubview(self.chevron)
            self.addArrangedSubview(header)
            self.header = header
            
            header.widthAnchor.constraint(equalTo: self.widthAnchor).isActive = true
            
            let click = NSClickGestureRecognizer(target: self, action: #selector(self.toggleCollapse))
            header.addGestureRecognizer(click)
            
            self.body.isHidden = self.collapsed
        } else {
            self.collapsed = false
        }
        
        self.addArrangedSubview(self.body)
        self.body.widthAnchor.constraint(equalTo: self.widthAnchor).isActive = true
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    override func updateLayer() {
        self.layer?.backgroundColor = (
            self.isDarkMode
                ? NSColor(red: 17/255, green: 17/255, blue: 17/255, alpha: 0.25)
                : NSColor(red: 245/255, green: 245/255, blue: 245/255, alpha: 1)
        ).cgColor
    }
    
    @objc private func toggleCollapse() {
        self.collapsed.toggle()
        self.body.isHidden = self.collapsed
        self.updateChevron()
        self.sizeCallback?()
    }
    
    private func updateChevron() {
        let name = self.collapsed ? "chevron.forward" : "chevron.down"
        self.chevron.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
    }
    
    public func update(
        title: String?,
        machines: [RemoteMachine],
        hosts: [RemoteHost],
        history: [String: GridChartData],
        metrics: [String: RemoteMachineUpdate],
        autoExpandSingle: Bool
    ) {
        if let titleLabel, let title { titleLabel.stringValue = title }
        self.statusDot.setColor(self.aggregateColor(machines: machines, hosts: hosts))
        
        let items: [RemoteItem] = machines.map { .machine($0) } + hosts.map { .host($0) }
        let ids = Set(items.map { $0.id })
        
        self.body.subviews.compactMap { $0 as? RemoteItemView }.filter { !ids.contains($0.id) }.forEach { $0.removeFromSuperview() }
        
        items.enumerated().forEach { (index, item) in
            let view: RemoteItemView
            if let existing = self.body.subviews.compactMap({ $0 as? RemoteItemView }).first(where: { $0.id == item.id }) {
                view = existing
            } else {
                if case .host(let host) = item {
                    view = RemoteItemView(item, history: history[host.id], autoExpand: false)
                } else {
                    view = RemoteItemView(item, autoExpand: autoExpandSingle)
                }
                view.sizeCallback = { [weak self] in self?.sizeCallback?() }
                self.body.addArrangedSubview(view)
                let horizontalInset = self.body.edgeInsets.left + self.body.edgeInsets.right
                view.widthAnchor.constraint(equalTo: self.body.widthAnchor, constant: -horizontalInset).isActive = true
            }
            view.update(item, metrics: metrics)
            if !(self.body.arrangedSubviews.indices.contains(index) && self.body.arrangedSubviews[index] === view) {
                self.body.removeArrangedSubview(view)
                self.body.insertArrangedSubview(view, at: index)
            }
            view.setLast(index == items.count - 1)
        }
    }
    
    fileprivate func machineRow(_ id: String) -> RemoteItemView? {
        self.body.arrangedSubviews.compactMap { $0 as? RemoteItemView }.first { $0.id == "machine-" + id }
    }
    
    private func aggregateColor(machines: [RemoteMachine], hosts: [RemoteHost]) -> NSColor {
        var up = 0, total = 0
        for m in machines {
            total += 1
            if m.online { up += 1 }
        }
        for h in hosts {
            total += 1
            if h.lastStatus?.lowercased() == "up" { up += 1 }
        }
        if total == 0 { return .tertiaryLabelColor }
        if up == total { return .systemGreen }
        if up == 0 { return .systemRed }
        return .systemYellow
    }
}

private class RemoteItemView: NSStackView {
    private var item: RemoteItem
    public var id: String { self.item.id }
    public var sizeCallback: (() -> Void)?
    
    private let dot = DotView(color: .tertiaryLabelColor)
    private let labelField: NSTextField = makePopupLabel(font: .systemFont(ofSize: 11.5, weight: .medium), color: .labelColor)
    private let subtitleField: NSTextField = makePopupLabel(font: .systemFont(ofSize: 10, weight: .regular), color: .tertiaryLabelColor)
    private let chevron = NSImageView()
    
    private lazy var cpu = RemoteUsageView(symbol: "cpu", title: localizedString("CPU"))
    private lazy var ram = RemoteUsageView(symbol: "memorychip", title: localizedString("RAM"), zones: (0.8, 0.95))
    private lazy var gpu = RemoteUsageView(symbol: "tv", title: localizedString("GPU"))
    private lazy var disk = RemoteUsageView(symbol: "internaldrive", title: localizedString("Disk"))
    private lazy var summaryStrip: NSTextField = {
        let field = makePopupLabel(
            font: .monospacedDigitSystemFont(ofSize: 10, weight: .regular),
            color: .secondaryLabelColor
        )
        field.isHidden = true
        return field
    }()
    private lazy var detailsView: RemoteMachineDetailsView = {
        let view = RemoteMachineDetailsView()
        view.isHidden = true
        return view
    }()
    
    private let grid: GridChartView
    private let separator = RemoteSeparator()
    
    private var expanded: Bool = false
    private var hasDetails: Bool = false
    private var lastModules: RemoteModules?
    
    public init(_ item: RemoteItem, history: GridChartData? = nil, autoExpand: Bool = false) {
        self.grid = GridChartView(grid: (24, 1), history: history)
        self.item = item
        
        if case .machine(let machine) = item {
            let key = "Remote_machine_expanded_\(machine.id)"
            self.expanded = Store.shared.bool(key: key, defaultValue: autoExpand && machine.isDirect)
        }
        
        super.init(frame: NSRect(x: 0, y: 0, width: Constants.Popup.width, height: 0))
        self.translatesAutoresizingMaskIntoConstraints = false
        self.setContentHuggingPriority(.required, for: .vertical)
        
        self.orientation = .vertical
        self.alignment = .leading
        self.distribution = .fill
        self.spacing = 0
        self.edgeInsets = NSEdgeInsets(
            top: Constants.Popup.margins,
            left: Constants.Popup.margins,
            bottom: Constants.Popup.margins,
            right: Constants.Popup.margins
        )
        
        let header: NSStackView = {
            let view = NSStackView()
            view.orientation = .horizontal
            view.alignment = .centerY
            view.spacing = 4
            
            self.dot.setColor(item.status ? .systemGreen : .systemRed)
            self.labelField.stringValue = item.name
            self.subtitleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            
            self.chevron.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
            self.chevron.contentTintColor = .secondaryLabelColor
            self.chevron.isHidden = true
            self.updateChevron()
            
            view.addArrangedSubview(self.dot)
            view.addArrangedSubview(self.labelField)
            view.addArrangedSubview(self.subtitleField)
            view.addArrangedSubview(NSView())
            view.addArrangedSubview(self.chevron)
            
            if let url = item.url {
                view.addArrangedSubview(LinkButton(url, size: 10))
            }
            
            let click = NSClickGestureRecognizer(target: self, action: #selector(self.toggleExpanded))
            view.addGestureRecognizer(click)
            
            return view
        }()
        
        let horizontalInset = Constants.Popup.margins * 2
        self.addArrangedSubview(header)
        header.widthAnchor.constraint(equalTo: self.widthAnchor, constant: -horizontalInset).isActive = true
        
        switch item {
        case .machine:
            let stats = self.machineStats()
            self.addArrangedSubview(stats)
            self.addArrangedSubview(self.summaryStrip)
            self.addArrangedSubview(self.detailsView)
            stats.widthAnchor.constraint(equalTo: self.widthAnchor, constant: -horizontalInset).isActive = true
            self.summaryStrip.widthAnchor.constraint(equalTo: self.widthAnchor, constant: -horizontalInset).isActive = true
            self.detailsView.widthAnchor.constraint(equalTo: self.widthAnchor, constant: -horizontalInset).isActive = true
        case .host:
            let stats = self.hostStats()
            self.addArrangedSubview(stats)
            stats.widthAnchor.constraint(equalTo: self.widthAnchor, constant: -horizontalInset).isActive = true
        }
        
        self.addArrangedSubview(self.separator)
        self.separator.widthAnchor.constraint(equalTo: self.widthAnchor, constant: -horizontalInset).isActive = true
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    private func machineStats() -> NSView {
        let view = NSGridView(views: [[self.cpu, self.ram], [self.gpu, self.disk]])
        view.columnSpacing = Constants.Popup.margins
        view.rowSpacing = 4
        view.row(at: 0).topPadding = Constants.Popup.margins
        view.row(at: 1).bottomPadding = 6
        view.xPlacement = .fill
        view.yPlacement = .center
        self.cpu.widthAnchor.constraint(equalTo: self.ram.widthAnchor).isActive = true
        return view
    }
    
    private func hostStats() -> NSView {
        let view = NSStackView()
        view.spacing = Constants.Popup.margins
        view.orientation = .horizontal
        view.alignment = .centerY
        view.distribution = .fillEqually
        view.translatesAutoresizingMaskIntoConstraints = false
        view.edgeInsets = NSEdgeInsets(top: 6, left: 0, bottom: 8, right: 0)
        
        self.grid.heightAnchor.constraint(equalToConstant: 9).isActive = true
        view.addArrangedSubview(self.grid)
        return view
    }
    
    @objc private func toggleExpanded() {
        guard self.hasDetails, case .machine(let machine) = self.item else { return }
        self.expanded.toggle()
        Store.shared.set(key: "Remote_machine_expanded_\(machine.id)", value: self.expanded)
        self.updateDetailsVisibility()
        if self.expanded, let modules = self.lastModules {
            self.detailsView.update(modules: modules)
        }
        self.sizeCallback?()
    }
    
    private func updateChevron() {
        let name = self.expanded ? "chevron.down" : "chevron.forward"
        self.chevron.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
    }
    
    private func updateDetailsVisibility() {
        self.chevron.isHidden = !self.hasDetails
        self.updateChevron()
        let shouldShow = self.hasDetails && self.expanded
        if self.detailsView.isHidden == shouldShow {
            self.detailsView.isHidden = !shouldShow
        }
    }
    
    public func update(_ item: RemoteItem, metrics: [String: RemoteMachineUpdate]) {
        self.item = item
        self.grid.historyUpdated()
        self.labelField.stringValue = item.name
        
        switch item {
        case .machine(let machine):
            self.dot.setColor(machine.online ? .systemGreen : .systemRed)
            self.subtitleField.stringValue = machine.subtitle
            self.subtitleField.isHidden = machine.subtitle.isEmpty
            self.updateMetrics(metrics[machine.id])
        case .host(let host):
            self.dot.setColor(host.color)
            self.subtitleField.stringValue = host.subtitle
            self.subtitleField.isHidden = host.subtitle.isEmpty
        }
    }
    
    fileprivate func updateMetrics(_ update: RemoteMachineUpdate?) {
        guard case .machine(let machine) = self.item else { return }
        let modules = update?.modules ?? machine.modules
        self.lastModules = modules
        
        self.cpu.update(modules?.cpuUsage, preview: update?.preview?.cpu)
        self.ram.update(modules?.ramUsage, preview: update?.preview?.ram)
        let gpu = modules?.gpuUsage
        self.gpu.isHidden = gpu == nil
        self.gpu.update(gpu)
        self.disk.update(machine.diskUsage(in: modules))
        
        let previousHasDetails = self.hasDetails
        self.hasDetails = modules?.hasRichDetails ?? false
        self.updateSummaryStrip(modules)
        self.updateDetailsVisibility()
        
        var heightChanged = previousHasDetails != self.hasDetails
        if self.hasDetails && self.expanded, let modules {
            if self.detailsView.update(modules: modules) {
                heightChanged = true
            }
        }
        if heightChanged {
            self.sizeCallback?()
        }
    }
    
    private func updateSummaryStrip(_ modules: RemoteModules?) {
        guard let modules, modules.hasRichDetails else {
            if !self.summaryStrip.isHidden {
                self.summaryStrip.isHidden = true
            }
            return
        }
        var parts: [String] = []
        if let load1 = modules.primaryCPU?.load1 {
            parts.append(String(format: "Load %.2f", load1))
        }
        if let temp = modules.primaryTemperature {
            parts.append(temperature(temp))
        }
        if let net = modules.totalNetworkSpeed {
            parts.append("↓\(RemoteFormat.speed(net.rx)) ↑\(RemoteFormat.speed(net.tx))")
        }
        let text = parts.joined(separator: "  ·  ")
        if self.summaryStrip.stringValue != text {
            self.summaryStrip.stringValue = text
        }
        let hidden = parts.isEmpty
        if self.summaryStrip.isHidden != hidden {
            self.summaryStrip.isHidden = hidden
        }
    }
    
    public func setLast(_ isLast: Bool) {
        self.separator.isHidden = isLast
        self.edgeInsets = NSEdgeInsets(
            top: Constants.Popup.margins,
            left: Constants.Popup.margins,
            bottom: isLast ? Constants.Popup.margins : 0,
            right: Constants.Popup.margins
        )
    }
}

// MARK: - Expandable Rich Linux / Remote Telemetry Drawer

private class RemoteMachineDetailsView: NSStackView {
    private let systemSection = DetailsSection(title: localizedString("System"))
    private let cpuSection = DetailsSection(title: localizedString("CPU"))
    private let memorySection = DetailsSection(title: localizedString("Memory"))
    private let gpuSection = DetailsSection(title: localizedString("GPU"))
    private let diskSection = DetailsSection(title: localizedString("Disk"))
    private let networkSection = DetailsSection(title: localizedString("Network"))
    private let sensorsSection = DetailsSection(title: localizedString("Sensors"))
    private let processesSection = DetailsSection(title: localizedString("Top processes"))
    
    private var coreChart: ColumnChartView?
    private var coreChartCount: Int = 0
    private var lastStructureSignature: String = ""
    
    public init() {
        super.init(frame: .zero)
        
        self.orientation = .vertical
        self.alignment = .leading
        self.distribution = .fill
        self.spacing = 6
        self.translatesAutoresizingMaskIntoConstraints = false
        self.edgeInsets = NSEdgeInsets(top: 6, left: 0, bottom: 2, right: 0)
        
        for section in [
            self.systemSection,
            self.cpuSection,
            self.memorySection,
            self.gpuSection,
            self.diskSection,
            self.networkSection,
            self.sensorsSection,
            self.processesSection
        ] {
            section.isHidden = true
            self.addArrangedSubview(section)
            section.widthAnchor.constraint(equalTo: self.widthAnchor).isActive = true
        }
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    @discardableResult
    public func update(modules: RemoteModules) -> Bool {
        var signatureParts: [String] = []
        
        // 1. System
        var sysRows: [(String, String)] = []
        if let kernel = modules.system?.kernel, !kernel.isEmpty {
            sysRows.append((localizedString("Kernel"), kernel))
        }
        if let uptime = modules.system?.uptimeSeconds {
            sysRows.append((localizedString("Uptime"), RemoteFormat.uptime(uptime)))
        }
        if let load = modules.loadAverageText {
            sysRows.append((localizedString("Load average"), load))
        }
        if let total = modules.system?.processesTotal {
            let running = modules.system?.processesRunning ?? 0
            sysRows.append((localizedString("Processes"), "\(running) / \(total)"))
        }
        self.systemSection.updateRows(sysRows)
        signatureParts.append("sys:\(sysRows.count)")
        
        // 2. CPU
        var cpuRows: [(String, String)] = []
        if let cpu = modules.primaryCPU {
            if let user = cpu.user, let sys = cpu.system {
                var detail = "U \(RemoteFormat.percent(user)) · S \(RemoteFormat.percent(sys))"
                if let io = cpu.iowait, io >= 0.005 {
                    detail += " · IO \(RemoteFormat.percent(io))"
                }
                cpuRows.append((localizedString("Breakdown"), detail))
            }
            if let freq = cpu.frequencyMHz {
                cpuRows.append((localizedString("Frequency"), RemoteFormat.frequency(freq)))
            }
            if let temp = cpu.temperature {
                cpuRows.append((localizedString("Temperature"), temperature(temp, fractionDigits: 1)))
            }
            let perCore = cpu.perCore ?? []
            if !perCore.isEmpty {
                self.updateCoreChart(perCore)
            } else {
                self.cpuSection.setAccessory(nil)
            }
            signatureParts.append("cpu:\(cpuRows.count):\(!perCore.isEmpty ? 1 : 0)")
        } else {
            self.cpuSection.setAccessory(nil)
            signatureParts.append("cpu:0:0")
        }
        self.cpuSection.updateRows(cpuRows)
        
        // 3. Memory
        var memRows: [(String, String)] = []
        if let ram = modules.ram, ram.total > 0 {
            memRows.append((localizedString("Used"), "\(RemoteFormat.memory(ram.used)) / \(RemoteFormat.memory(ram.total))"))
            if let avail = ram.available {
                memRows.append((localizedString("Available"), RemoteFormat.memory(avail)))
            }
            if let cached = ram.cached, cached > 0 {
                memRows.append((localizedString("Cached"), RemoteFormat.memory(cached)))
            }
            if let swapTotal = ram.swapTotal, swapTotal > 0 {
                let swapUsed = ram.swapUsed ?? 0
                memRows.append((localizedString("Swap"), "\(RemoteFormat.memory(swapUsed)) / \(RemoteFormat.memory(swapTotal))"))
            }
            if let pressure = ram.pressure, pressure > 0 {
                memRows.append((localizedString("Pressure"), RemoteFormat.percent(pressure)))
            }
        }
        self.memorySection.updateRows(memRows)
        signatureParts.append("mem:\(memRows.count)")
        
        // 4. GPU(s)
        var gpuRows: [(String, String)] = []
        if let gpus = modules.gpu, !gpus.isEmpty {
            for key in gpus.keys.sorted() {
                guard let gpu = gpus[key] else { continue }
                let label = gpu.name ?? key
                var parts: [String] = []
                if let u = gpu.utilization { parts.append(RemoteFormat.percent(u)) }
                if let used = gpu.memoryUsed, let total = gpu.memoryTotal, total > 0 {
                    parts.append("\(RemoteFormat.memory(used))/\(RemoteFormat.memory(total))")
                }
                if let temp = gpu.temperature { parts.append(temperature(temp)) }
                if let power = gpu.powerWatts, power > 0 {
                    parts.append(String(format: "%.0fW", power))
                }
                gpuRows.append((label, parts.isEmpty ? "—" : parts.joined(separator: " · ")))
            }
        }
        self.gpuSection.updateRows(gpuRows)
        signatureParts.append("gpu:\(gpuRows.count)")
        
        // 5. Disks
        var diskRows: [(String, String)] = []
        if let disks = modules.disk, !disks.isEmpty {
            let sorted = disks.keys.sorted { lhs, rhs in
                if lhs == "/" { return true }
                if rhs == "/" { return false }
                return lhs < rhs
            }
            for key in sorted.prefix(6) {
                guard let d = disks[key] else { continue }
                var val = RemoteFormat.percent(d.usage)
                if let used = d.used, let total = d.total, total > 0 {
                    val = "\(RemoteFormat.disk(used)) / \(RemoteFormat.disk(total))"
                }
                diskRows.append((d.displayMount, val))
            }
            if let io = modules.totalDiskIO {
                diskRows.append((localizedString("I/O"), "R \(RemoteFormat.speed(io.read)) · W \(RemoteFormat.speed(io.write))"))
            }
        }
        self.diskSection.updateRows(diskRows)
        signatureParts.append("disk:\(diskRows.count)")
        
        // 6. Network
        var netRows: [(String, String)] = []
        if let nets = modules.network, !nets.isEmpty {
            for key in nets.keys.sorted().prefix(4) {
                guard let n = nets[key] else { continue }
                let ifaceName = n.interface ?? key
                let title = n.ipv4.map { "\(ifaceName) (\($0))" } ?? ifaceName
                let rx = RemoteFormat.speed(n.rxBytesPerSec ?? 0)
                let tx = RemoteFormat.speed(n.txBytesPerSec ?? 0)
                netRows.append((title, "↓\(rx) ↑\(tx)"))
            }
        }
        self.networkSection.updateRows(netRows)
        signatureParts.append("net:\(netRows.count)")
        
        // 7. Sensors
        var sensorRows: [(String, String)] = []
        if let sensors = modules.sensors, !sensors.isEmpty {
            for s in sensors.prefix(8) {
                let formatted: String
                switch s.category {
                case "temperature":
                    formatted = temperature(s.value, fractionDigits: 1)
                case "fan":
                    formatted = "\(Int(s.value.rounded())) RPM"
                case "power":
                    formatted = String(format: "%.1f W", s.value)
                default:
                    formatted = String(format: "%.1f %@", s.value, s.unit)
                }
                sensorRows.append((s.name, formatted))
            }
        }
        self.sensorsSection.updateRows(sensorRows)
        signatureParts.append("sen:\(sensorRows.count)")
        
        // 8. Top Processes
        var procRows: [(String, String)] = []
        if let procs = modules.processes, !procs.isEmpty {
            for proc in procs.prefix(5) {
                let cpuStr = String(format: "%.1f%%", proc.cpu)
                let memStr = RemoteFormat.memory(proc.memoryBytes)
                procRows.append((proc.name, "\(cpuStr) · \(memStr)"))
            }
        }
        self.processesSection.updateRows(procRows)
        signatureParts.append("proc:\(procRows.count)")
        
        let signature = signatureParts.joined(separator: "|")
        let changed = signature != self.lastStructureSignature
        self.lastStructureSignature = signature
        return changed
    }
    
    private func updateCoreChart(_ perCore: [Double]) {
        let count = min(perCore.count, 64)
        guard count > 0 else { return }
        if self.coreChart == nil || self.coreChartCount != count {
            let chart = ColumnChartView(frame: NSRect(x: 0, y: 0, width: Constants.Popup.width - 20, height: 22), num: count, animation: false)
            chart.translatesAutoresizingMaskIntoConstraints = false
            chart.heightAnchor.constraint(equalToConstant: 22).isActive = true
            self.coreChart = chart
            self.coreChartCount = count
            self.cpuSection.setAccessory(chart)
        }
        let values = perCore.prefix(count).map { ratio in
            let clamped = min(1.0, max(0.0, ratio))
            return ColorValue(clamped, color: clamped.usageColor(zones: (0.6, 0.8)))
        }
        self.coreChart?.setValues(values)
    }
}

private class DetailsSection: NSStackView {
    private let headerLabel: NSTextField
    private let rowsStack: NSStackView = {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.distribution = .fill
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        return stack
    }()
    private var accessory: NSView?
    private var rowViews: [DetailsKeyValueRow] = []
    
    public init(title: String) {
        self.headerLabel = makePopupLabel(
            title,
            font: .systemFont(ofSize: 10, weight: .semibold),
            color: .tertiaryLabelColor
        )
        super.init(frame: .zero)
        
        self.orientation = .vertical
        self.distribution = .fill
        self.alignment = .leading
        self.spacing = 3
        self.translatesAutoresizingMaskIntoConstraints = false
        
        self.addArrangedSubview(self.headerLabel)
        self.addArrangedSubview(self.rowsStack)
        self.rowsStack.widthAnchor.constraint(equalTo: self.widthAnchor).isActive = true
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    public func setAccessory(_ view: NSView?) {
        if self.accessory === view { return }
        if let existing = self.accessory {
            self.removeArrangedSubview(existing)
            existing.removeFromSuperview()
        }
        self.accessory = view
        if let view {
            self.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: self.widthAnchor).isActive = true
        }
        self.isHidden = self.rowViews.isEmpty && self.accessory == nil
    }
    
    public func updateRows(_ rows: [(String, String)]) {
        if rows.count != self.rowViews.count {
            for view in self.rowViews {
                self.rowsStack.removeArrangedSubview(view)
                view.removeFromSuperview()
            }
            self.rowViews = rows.map { pair in
                let row = DetailsKeyValueRow(key: pair.0, value: pair.1)
                self.rowsStack.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: self.rowsStack.widthAnchor).isActive = true
                return row
            }
        } else {
            for (idx, pair) in rows.enumerated() {
                self.rowViews[idx].update(key: pair.0, value: pair.1)
            }
        }
        self.isHidden = self.rowViews.isEmpty && self.accessory == nil
    }
}

private class DetailsKeyValueRow: NSStackView {
    private let keyField: NSTextField
    private let valueField: NSTextField
    
    public init(key: String, value: String) {
        self.keyField = makePopupLabel(
            key,
            font: .systemFont(ofSize: 10, weight: .regular),
            color: .secondaryLabelColor
        )
        self.valueField = makePopupLabel(
            value,
            font: .monospacedDigitSystemFont(ofSize: 10, weight: .regular),
            color: .labelColor,
            alignment: .trailing
        )
        super.init(frame: .zero)
        
        self.orientation = .horizontal
        self.alignment = .centerY
        self.distribution = .fill
        self.spacing = 4
        self.translatesAutoresizingMaskIntoConstraints = false
        
        self.keyField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        self.valueField.setContentHuggingPriority(.required, for: .horizontal)
        self.valueField.setContentCompressionResistancePriority(.required, for: .horizontal)
        
        self.addArrangedSubview(self.keyField)
        self.addArrangedSubview(NSView())
        self.addArrangedSubview(self.valueField)
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    public func update(key: String, value: String) {
        if self.keyField.stringValue != key {
            self.keyField.stringValue = key
        }
        if self.valueField.stringValue != value {
            self.valueField.stringValue = value
        }
    }
}

private class RemoteUsageView: NSStackView {
    private let zones: colorZones
    private let label: NSTextField = makePopupLabel(
        font: .monospacedDigitSystemFont(ofSize: 10, weight: .regular),
        color: .secondaryLabelColor
    )
    private let bar = BarChartView(horizontal: true)
    
    public init(symbol: String, title: String, zones: colorZones = (0.6, 0.8)) {
        self.zones = zones
        super.init(frame: .zero)
        
        self.orientation = .horizontal
        self.distribution = .fill
        self.alignment = .centerY
        self.spacing = 0
        
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10, weight: .regular)
        icon.contentTintColor = .secondaryLabelColor
        self.toolTip = title
        
        self.label.setContentHuggingPriority(.required, for: .horizontal)
        
        let height = self.bar.heightAnchor.constraint(equalToConstant: 4)
        height.priority = .defaultHigh
        height.isActive = true
        self.bar.widthAnchor.constraint(greaterThanOrEqualToConstant: 28).isActive = true
        
        self.addArrangedSubview(icon)
        self.addArrangedSubview(self.label)
        self.addArrangedSubview(self.bar)
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    public func update(_ usage: Double?, preview: String? = nil) {
        let value = preview.flatMap { Double($0.dropLast()) }.map { $0 / 100 } ?? usage
        if let value, (0...1).contains(value) {
            let color = value.usageColor(zones: self.zones)
            self.label.stringValue = "\(Int((value * 100).rounded()))%"
            self.label.textColor = value > self.zones.red ? color : .secondaryLabelColor
            self.bar.setValue(ColorValue(value, color: color))
        } else {
            self.label.stringValue = "—"
            self.label.textColor = .secondaryLabelColor
            self.bar.setValue(ColorValue(0))
        }
    }
}

private class RemoteSeparator: NSView {
    public init() {
        super.init(frame: .zero)
        
        self.wantsLayer = true
        self.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.05).cgColor
        
        let height = self.heightAnchor.constraint(equalToConstant: 1)
        height.priority = .defaultHigh
        height.isActive = true
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    public override func updateLayer() {
        self.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.05).cgColor
    }
}

private func makePopupLabel(
    _ text: String = "",
    font: NSFont,
    color: NSColor = .labelColor,
    alignment: NSTextAlignment = .natural
) -> NSTextField {
    let field = NSTextField(labelWithString: text)
    field.font = font
    field.textColor = color
    field.alignment = alignment
    field.maximumNumberOfLines = 1
    field.lineBreakMode = .byTruncatingTail
    field.cell?.truncatesLastVisibleLine = true
    return field
}
