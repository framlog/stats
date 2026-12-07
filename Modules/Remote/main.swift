//
//  main.swift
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

public enum RemoteMachineOrigin: String, Codable, Equatable {
    case cloud
    case direct
}

public struct RemoteMachine: Codable {
    public let id: String
    public let name: String?
    public let online: Bool
    public let groupID: String?
    public let lastSeenTS: String?
    public let details: RemoteMachineDetails?
    public let modules: RemoteModules?
    public let origin: RemoteMachineOrigin?
    public let directNodeID: String?
    
    public init(
        id: String,
        name: String? = nil,
        online: Bool,
        groupID: String? = nil,
        lastSeenTS: String? = nil,
        details: RemoteMachineDetails? = nil,
        modules: RemoteModules? = nil,
        origin: RemoteMachineOrigin? = nil,
        directNodeID: String? = nil
    ) {
        self.id = id
        self.name = name
        self.online = online
        self.groupID = groupID
        self.lastSeenTS = lastSeenTS
        self.details = details
        self.modules = modules
        self.origin = origin
        self.directNodeID = directNodeID
    }
    
    public var isDirect: Bool {
        self.origin == .direct || self.directNodeID != nil
    }
    
    public var displayName: String {
        if let n = self.name, !n.isEmpty { return n }
        if let model = self.details?.system?.model, !model.isEmpty { return model }
        return self.id
    }
    
    public var state: Bool {
        Store.shared.bool(key: "Remote_machine_\(self.id)", defaultValue: true)
    }
    
    public var uri: URL? {
        if self.isDirect { return nil }
        return URL(string: "\(SystemStats.appHost)/machine/\(self.id)")
    }
    
    public var subtitle: String {
        guard let os = self.details?.system?.os else { return "" }
        if let name = os.name, let version = os.version, !version.isEmpty { return "\(name) \(version)" }
        return os.name ?? ""
    }
    
    internal func rootDiskID(in modules: RemoteModules?) -> String? {
        let platform = self.details?.system?.platform?.lowercased()
        let windows = platform == "windows" || platform == nil
        let hardware = self.details?.hardware?.disk
        let startupID = platform == "macos" && hardware?.count == 1 ? hardware?.first?.id : nil
        return modules?.rootDiskID(windows: windows)
            ?? self.modules?.rootDiskID(windows: windows)
            ?? hardware?.first(where: { $0.name == "/" })?.id
            ?? startupID
    }
    
    internal func diskUsage(in modules: RemoteModules?) -> Double? {
        return modules?.totalDiskUsage ?? self.modules?.totalDiskUsage
    }
}

public struct RemoteModules: Codable {
    public let cpu: [String: RemoteCPUModule]?
    public let gpu: [String: RemoteGPUModule]?
    public let ram: RemoteRAMModule?
    public let disk: [String: RemoteDiskModule]?
    public let network: [String: RemoteNetworkModule]?
    public let sensors: [RemoteSensor]?
    public let system: RemoteSystemMetrics?
    public let processes: [RemoteProcess]?
    
    public init(
        cpu: [String: RemoteCPUModule]? = nil,
        gpu: [String: RemoteGPUModule]? = nil,
        ram: RemoteRAMModule? = nil,
        disk: [String: RemoteDiskModule]? = nil,
        network: [String: RemoteNetworkModule]? = nil,
        sensors: [RemoteSensor]? = nil,
        system: RemoteSystemMetrics? = nil,
        processes: [RemoteProcess]? = nil
    ) {
        self.cpu = cpu
        self.gpu = gpu
        self.ram = ram
        self.disk = disk
        self.network = network
        self.sensors = sensors
        self.system = system
        self.processes = processes
    }
    
    public var primaryCPU: RemoteCPUModule? {
        self.cpu?["0"] ?? self.cpu?.sorted(by: { $0.key < $1.key }).first?.value
    }
    
    public var cpuUsage: Double? {
        guard let cpu = self.cpu else { return nil }
        let values = cpu.values.compactMap { $0.usage }
        guard !values.isEmpty else { return nil }
        return values.reduce(0, +) / Double(values.count)
    }
    
    public var ramUsage: Double? {
        guard let ram = self.ram, ram.total > 0 else { return nil }
        return ram.used / ram.total
    }
    
    public var gpuUsage: Double? {
        self.gpu?.values.compactMap { $0.utilization }.filter { (0...1).contains($0) }.max()
    }
    
    public var loadAverageText: String? {
        guard let cpu = self.primaryCPU, let l1 = cpu.load1, let l5 = cpu.load5, let l15 = cpu.load15 else { return nil }
        return String(format: "%.2f · %.2f · %.2f", l1, l5, l15)
    }
    
    public var primaryTemperature: Double? {
        if let temp = self.primaryCPU?.temperature { return temp }
        return self.sensors?.first(where: { $0.category == "temperature" })?.value
    }
    
    public var totalNetworkSpeed: (rx: Double, tx: Double)? {
        guard let network = self.network, !network.isEmpty else { return nil }
        let active = network.values.filter { $0.up != false }
        let source = active.isEmpty ? Array(network.values) : active
        var rx: Double = 0
        var tx: Double = 0
        var found = false
        for item in source {
            if let r = item.rxBytesPerSec {
                rx += max(0, r)
                found = true
            }
            if let t = item.txBytesPerSec {
                tx += max(0, t)
                found = true
            }
        }
        return found ? (rx, tx) : nil
    }
    
    public var totalDiskUsage: Double? {
        guard let disks = self.disk, !disks.isEmpty else { return nil }
        var totalUsed: Double = 0
        var totalCapacity: Double = 0
        for item in disks.values {
            guard let total = item.total, total > 0, let used = item.effectiveUsed else { continue }
            totalUsed += used
            totalCapacity += total
        }
        guard totalCapacity > 0 else { return nil }
        return totalUsed / totalCapacity
    }
    
    public var totalDiskIO: (read: Double, write: Double)? {
        guard let disk = self.disk, !disk.isEmpty else { return nil }
        var read: Double = 0
        var write: Double = 0
        var found = false
        for item in disk.values {
            if let r = item.readBytesPerSec {
                read += max(0, r)
                found = true
            }
            if let w = item.writeBytesPerSec {
                write += max(0, w)
                found = true
            }
        }
        return found ? (read, write) : nil
    }
    
    public var hasRichDetails: Bool {
        if let cpu = self.primaryCPU,
           cpu.load1 != nil || cpu.frequencyMHz != nil || cpu.user != nil || !(cpu.perCore ?? []).isEmpty {
            return true
        }
        if let ram = self.ram, ram.available != nil || ram.swapTotal != nil || ram.cached != nil {
            return true
        }
        if let gpu = self.gpu, gpu.values.contains(where: { $0.name != nil || $0.memoryTotal != nil || $0.temperature != nil || $0.powerWatts != nil }) {
            return true
        }
        if let disk = self.disk, disk.count > 1 || disk.values.contains(where: { $0.readBytesPerSec != nil || $0.writeBytesPerSec != nil }) {
            return true
        }
        if let network = self.network, !network.isEmpty { return true }
        if let sensors = self.sensors, !sensors.isEmpty { return true }
        if self.system?.uptimeSeconds != nil || self.system?.kernel != nil { return true }
        if let processes = self.processes, !processes.isEmpty { return true }
        return false
    }
    
    fileprivate func rootDiskID(windows: Bool) -> String? {
        guard let disks = self.disk else { return nil }
        func isRoot(_ path: String) -> Bool {
            path == "/" || path == "/dev/root" || (windows && ["c:", "c:\\", "c:/"].contains(path.lowercased()))
        }
        if let id = disks.keys.first(where: isRoot) { return id }
        let mounted = disks.filter { $0.value.mountPaths?.contains(where: isRoot) == true }
        return mounted.count == 1 ? mounted.first?.key : nil
    }
}

public struct RemoteCPUModule: Codable {
    public let usage: Double?
    public let user: Double?
    public let system: Double?
    public let iowait: Double?
    public let idle: Double?
    public let perCore: [Double]?
    public let frequencyMHz: Double?
    public let load1: Double?
    public let load5: Double?
    public let load15: Double?
    public let temperature: Double?
    
    public init(
        usage: Double? = nil,
        user: Double? = nil,
        system: Double? = nil,
        iowait: Double? = nil,
        idle: Double? = nil,
        perCore: [Double]? = nil,
        frequencyMHz: Double? = nil,
        load1: Double? = nil,
        load5: Double? = nil,
        load15: Double? = nil,
        temperature: Double? = nil
    ) {
        self.usage = usage
        self.user = user
        self.system = system
        self.iowait = iowait
        self.idle = idle
        self.perCore = perCore
        self.frequencyMHz = frequencyMHz
        self.load1 = load1
        self.load5 = load5
        self.load15 = load15
        self.temperature = temperature
    }
}

public struct RemoteGPUModule: Codable {
    public let name: String?
    public let utilization: Double?
    public let memoryUsed: Double?
    public let memoryTotal: Double?
    public let temperature: Double?
    public let powerWatts: Double?
    public let powerLimitWatts: Double?
    public let fanPercent: Double?
    
    public init(
        name: String? = nil,
        utilization: Double? = nil,
        memoryUsed: Double? = nil,
        memoryTotal: Double? = nil,
        temperature: Double? = nil,
        powerWatts: Double? = nil,
        powerLimitWatts: Double? = nil,
        fanPercent: Double? = nil
    ) {
        self.name = name
        self.utilization = utilization
        self.memoryUsed = memoryUsed
        self.memoryTotal = memoryTotal
        self.temperature = temperature
        self.powerWatts = powerWatts
        self.powerLimitWatts = powerLimitWatts
        self.fanPercent = fanPercent
    }
}

public struct RemoteRAMModule: Codable {
    public let total: Double
    public let used: Double
    public let free: Double?
    public let available: Double?
    public let cached: Double?
    public let buffers: Double?
    public let swapTotal: Double?
    public let swapUsed: Double?
    public let pressure: Double?
    
    public init(
        total: Double,
        used: Double,
        free: Double? = nil,
        available: Double? = nil,
        cached: Double? = nil,
        buffers: Double? = nil,
        swapTotal: Double? = nil,
        swapUsed: Double? = nil,
        pressure: Double? = nil
    ) {
        self.total = total
        self.used = used
        self.free = free
        self.available = available
        self.cached = cached
        self.buffers = buffers
        self.swapTotal = swapTotal
        self.swapUsed = swapUsed
        self.pressure = pressure
    }
}

public struct RemoteDiskModule: Codable {
    public let name: String?
    public let mountPaths: [String]?
    public let fileSystem: String?
    public let total: Double?
    public let used: Double?
    public let free: Double?
    public let readBytesPerSec: Double?
    public let writeBytesPerSec: Double?
    
    public init(
        name: String? = nil,
        mountPaths: [String]? = nil,
        fileSystem: String? = nil,
        total: Double? = nil,
        used: Double? = nil,
        free: Double? = nil,
        readBytesPerSec: Double? = nil,
        writeBytesPerSec: Double? = nil
    ) {
        self.name = name
        self.mountPaths = mountPaths
        self.fileSystem = fileSystem
        self.total = total
        self.used = used
        self.free = free
        self.readBytesPerSec = readBytesPerSec
        self.writeBytesPerSec = writeBytesPerSec
    }
    
    internal var effectiveUsed: Double? {
        guard let total = self.total, total > 0, let used = self.used ?? self.free.map({ total - $0 }),
              (0...total).contains(used) else { return nil }
        return used
    }
    
    public var usage: Double? {
        guard let total = self.total, total > 0, let used = self.effectiveUsed else { return nil }
        return used / total
    }
    
    public var displayMount: String {
        if let first = self.mountPaths?.first, !first.isEmpty { return first }
        if let name = self.name, !name.isEmpty { return name }
        return "/"
    }
}

public struct RemoteNetworkModule: Codable {
    public let interface: String?
    public let rxBytesPerSec: Double?
    public let txBytesPerSec: Double?
    public let rxTotal: Double?
    public let txTotal: Double?
    public let ipv4: String?
    public let ipv6: String?
    public let up: Bool?
    public let speedMbps: Int?
}

public struct RemoteSensor: Codable {
    public let id: String
    public let name: String
    public let category: String
    public let value: Double
    public let unit: String
}

public struct RemoteSystemMetrics: Codable {
    public let uptimeSeconds: Double?
    public let processesTotal: Int?
    public let processesRunning: Int?
    public let kernel: String?
    public let hostname: String?
}

public struct RemoteProcess: Codable {
    public let pid: Int
    public let name: String
    public let cpu: Double
    public let memoryBytes: Double
    public let state: String?
}

public enum RemoteFormat {
    public static func uptime(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "—" }
        let totalMinutes = Int(seconds) / 60
        let days = totalMinutes / (60 * 24)
        let hours = (totalMinutes % (60 * 24)) / 60
        let minutes = totalMinutes % 60
        if days > 0 { return "\(days)d \(hours)h \(minutes)m" }
        if hours > 0 { return "\(hours)h \(minutes)m" }
        return "\(minutes)m"
    }
    
    public static func memory(_ bytes: Double) -> String {
        guard bytes.isFinite && bytes >= 0 else { return "0 KB" }
        let clamped = Int64(min(bytes, Double(Int64.max)))
        return Units(bytes: clamped).getReadableMemory(style: .memory)
    }
    
    public static func disk(_ bytes: Double) -> String {
        guard bytes.isFinite && bytes >= 0 else { return "0 KB" }
        let clamped = Int64(min(bytes, Double(Int64.max)))
        return DiskSize(clamped).getReadableMemory()
    }
    
    public static func speed(_ bytesPerSec: Double) -> String {
        guard bytesPerSec.isFinite && bytesPerSec >= 0 else { return "0 KB/s" }
        let clamped = Int64(min(bytesPerSec, Double(Int64.max)))
        return Units(bytes: clamped).getReadableSpeed(base: .byte)
    }
    
    public static func frequency(_ mhz: Double) -> String {
        guard mhz.isFinite && mhz > 0 else { return "—" }
        if mhz >= 1000 {
            return String(format: "%.2f GHz", mhz / 1000.0)
        }
        return String(format: "%.0f MHz", mhz)
    }
    
    public static func percent(_ ratio: Double?) -> String {
        guard let ratio, ratio.isFinite, (0...1).contains(ratio) else { return "—" }
        return "\(Int((ratio * 100).rounded()))%"
    }
    
    public static func menuBarSummary(for snapshot: RemoteSnapshot) -> String {
        let machines = snapshot.machines.filter { $0.state }
        let hosts = snapshot.hosts.filter { $0.state }
        if machines.count == 1 && hosts.isEmpty, let machine = machines.first {
            guard machine.online else { return localizedString("Offline") }
            var parts: [String] = []
            if let cpu = machine.modules?.cpuUsage {
                parts.append("C:\(Int((cpu * 100).rounded()))%")
            }
            if let ram = machine.modules?.ramUsage {
                parts.append("M:\(Int((ram * 100).rounded()))%")
            }
            return parts.isEmpty ? machine.displayName : parts.joined(separator: " ")
        }
        let total = machines.count + hosts.count
        guard total > 0 else { return "" }
        let onlineMachines = machines.filter { $0.online }.count
        let onlineHosts = hosts.filter { $0.lastStatus?.lowercased() == "up" }.count
        return "\(onlineMachines + onlineHosts)/\(total)"
    }
}

internal struct RemotePreview: Decodable {
    var cpu: String?
    var ram: String?
}

internal struct RemoteMachineUpdate: Decodable {
    let machineID: String
    let preview: RemotePreview?
    let modules: RemoteModules?
}

public struct RemoteGroup: Codable {
    public let id: String
    public let name: String
    public let parentID: String?
    public let order: Int?
    
    public init(id: String, name: String, parentID: String? = nil, order: Int? = nil) {
        self.id = id
        self.name = name
        self.parentID = parentID
        self.order = order
    }
}

public struct RemoteMachineDetails: Codable {
    public let system: RemoteMachineSystem?
    fileprivate let hardware: Hardware?
    
    public init(system: RemoteMachineSystem? = nil, diskIDs: [(id: String, name: String)]? = nil) {
        self.system = system
        self.hardware = diskIDs.map { Hardware(disk: $0.map { Disk(id: $0.id, name: $0.name) }) }
    }
    
    fileprivate struct Hardware: Codable {
        let disk: [Disk]?
    }
    
    fileprivate struct Disk: Codable {
        let id: String?
        let name: String?
    }
}

public struct RemoteMachineSystem: Codable {
    public let platform: String?
    public let model: String?
    public let os: RemoteMachineOS?
    
    public init(platform: String? = nil, model: String? = nil, os: RemoteMachineOS? = nil) {
        self.platform = platform
        self.model = model
        self.os = os
    }
}

public struct RemoteMachineOS: Codable {
    public let name: String?
    public let version: String?
    
    public init(name: String? = nil, version: String? = nil) {
        self.name = name
        self.version = version
    }
}

public struct RemoteSnapshot: Codable {
    public var machines: [RemoteMachine]
    public var hosts: [RemoteHost]
    public var groups: [RemoteGroup]
    
    public init(machines: [RemoteMachine], hosts: [RemoteHost], groups: [RemoteGroup]) {
        self.machines = machines
        self.hosts = hosts
        self.groups = groups
    }
}

public struct RemoteHost: Codable {
    public let id: String
    public let type: String
    public let name: String?
    public let url: String
    public let group: String?
    private let groupID: String?
    public var displayGroupID: String? { self.groupID ?? self.group }
    public let checkedAt: String?
    private struct Probe: Codable {
        let timestamp: String?
    }
    private let lastProbe: Probe?
    internal var checkTimestamp: String? { self.checkedAt ?? self.lastProbe?.timestamp }
    public let lastStatus: String?
    public let lastLatencyMs: Int64?
    public let history: [RemoteHostBucket]?
    
    public var displayName: String {
        if let n = self.name, !n.isEmpty { return n }
        return self.url
    }
    
    public var state: Bool {
        Store.shared.bool(key: "Remote_host_\(self.id)", defaultValue: true)
    }
    
    public var color: NSColor {
        switch self.lastStatus?.lowercased() {
        case "up": return .systemGreen
        case "down": return .systemRed
        case "degraded": return .systemYellow
        default: return NSColor.tertiaryLabelColor.withAlphaComponent(0.3)
        }
    }
    
    public var uri: URL? {
        URL(string: "\(SystemStats.appHost)/host/\(self.id)")
    }
    
    public var subtitle: String {
        var parts = [self.type.uppercased()]
        if let latency = self.lastLatencyMs, latency > 0 {
            parts.append("\(latency) ms")
        }
        return parts.joined(separator: " · ")
    }
    
    public var status: Bool {
        switch self.lastStatus?.lowercased() {
        case "up": return true
        case "down", "degraded": return false
        default: return false
        }
    }
}

public struct RemoteHostBucket: Codable {
    public let ts: String
    public let status: String
    public let uptime: Double
    public let count: Int
}

public class Remote: Module {
    private let settingsView: Settings
    private let popupView: Popup
    private var dataReader: DataReader?
    
    public init() {
        self.settingsView = Settings(.remote)
        self.popupView = Popup(.remote)
        
        super.init(
            moduleType: .remote,
            popup: self.popupView,
            settings: self.settingsView
        )
        
        self.dataReader = DataReader(.remote) { [weak self] snapshot in
            self?.callback(snapshot)
        }
        
        self.settingsView.toggleCallback = { [weak self] in
            guard let self else { return }
            self.callback(self.dataReader?.value)
        }
        self.popupView.loadCallback = { [weak self] refreshMachines in self?.dataReader?.loadDetails(refreshGroups: true, refreshMachines: refreshMachines) }
        self.popupView.directTargetProvider = { [weak self] machineID in
            self?.dataReader?.directStreamTarget(for: machineID)
        }
        self.settingsView.loadCallback = { [weak self] in self?.dataReader?.loadDetails(refreshGroups: true) }
        
        NotificationCenter.default.addObserver(self, selector: #selector(self.handleRemoteState), name: .remoteState, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(self.handleDirectNodesChanged), name: .remoteDirectNodesChanged, object: nil)
        
        self.setReaders([self.dataReader])
    }
    
    deinit {
        NotificationCenter.default.removeObserver(self, name: .remoteState, object: nil)
        NotificationCenter.default.removeObserver(self, name: .remoteDirectNodesChanged, object: nil)
    }
    
    @objc private func handleRemoteState(_ notification: Notification) {
        guard let auth = notification.userInfo?["auth"] as? Bool else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.popupView.authorizationStatus(auth)
            if auth {
                self.dataReader?.read()
            } else {
                self.dataReader?.signOut()
            }
        }
    }
    
    @objc private func handleDirectNodesChanged() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.dataReader?.reloadDirectNodes()
        }
    }
    
    private func callback(_ snapshot: RemoteSnapshot?) {
        guard let snapshot, self.dataReader != nil else { return }
        self.settingsView.update(snapshot)
        guard self.enabled else { return }
        if self.dataReader?.canRenderSnapshot == true || (snapshot.machines.isEmpty && snapshot.hosts.isEmpty) {
            self.popupView.callback(snapshot)
        }
        
        self.menuBar.widgets.filter{ $0.isActive }.forEach { (w: SWidget) in
            switch w.item {
            case let widget as DotWidget:
                widget.setValue(self.aggregateColor(snapshot))
            case let widget as TextWidget:
                widget.setValue(RemoteFormat.menuBarSummary(for: snapshot))
            default: break
            }
        }
    }
    
    private func aggregateColor(_ snapshot: RemoteSnapshot) -> NSColor {
        var up = 0, down = 0, total = 0
        for m in snapshot.machines where m.state {
            total += 1
            m.online ? (up += 1) : (down += 1)
        }
        for h in snapshot.hosts where h.state {
            total += 1
            switch h.lastStatus?.lowercased() {
            case "up": up += 1
            case "down": down += 1
            default: break
            }
        }
        guard total > 0 else { return .systemGray }
        if up == total { return .systemGreen }
        if down == total { return .systemRed }
        return .systemOrange
    }
}

extension SystemStats {
    internal func fetchMachines() async throws -> [RemoteMachine] {
        try await self.fetchListAsync(path: "/v1/machine")
    }
    internal func fetchHosts(historyWindow: String = "") async throws -> [RemoteHost] {
        let path = historyWindow.isEmpty ? "/v1/host" : "/v1/host?history=\(historyWindow)"
        return try await self.fetchListAsync(path: path)
    }
    internal func fetchGroups() async throws -> [RemoteGroup] {
        try await self.fetchListAsync(path: "/v1/group")
    }
    private func fetchListAsync<T: Decodable>(path: String) async throws -> [T] {
        try JSONDecoder().decode([T].self, from: await self.fetchData(path: path))
    }
    
    private func fetchData(path: String) async throws -> Data {
        guard let url = URL(string: "\(SystemStats.host)\(path)") else { throw URLError(.badURL) }
        let (data, response) = try await self.authorizedData(for: URLRequest(url: url))
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return data
    }
}

public enum RemoteAuthStrategy {
    case systemStats
    case bearer(String?)
}

public class RemoteEventStream: NSObject, URLSessionDataDelegate {
    private let baseURL: URL?
    private let path: String
    private let auth: RemoteAuthStrategy
    private let onEvent: (String, Data) throws -> Void
    private let onRejection: ((Int) -> Void)?
    private let onStateChange: ((Bool) -> Void)?
    
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var authorizationTask: Task<Void, Never>?
    private var connectionGeneration: UInt = 0
    private var rejectedToken: String?
    private var retriedAuthorization = false
    private var buffer = Data()
    private var stopped = false
    private var reconnectAttempts = 0
    private var isConnected = false
    
    private let delegateQueue = OperationQueue.main
    
    internal init(
        baseURL: URL? = nil,
        path: String,
        auth: RemoteAuthStrategy = .systemStats,
        onStateChange: ((Bool) -> Void)? = nil,
        onRejection: ((Int) -> Void)? = nil,
        onEvent: @escaping (String, Data) throws -> Void
    ) {
        self.baseURL = baseURL
        self.path = path
        self.auth = auth
        self.onStateChange = onStateChange
        self.onRejection = onRejection
        self.onEvent = onEvent
        super.init()
    }
    
    public func start() {
        self.stopped = false
        self.retriedAuthorization = false
        self.rejectedToken = nil
        self.openConnection()
    }
    
    public func stop() {
        self.stopped = true
        self.connectionGeneration &+= 1
        self.authorizationTask?.cancel()
        self.authorizationTask = nil
        self.task?.cancel()
        self.task = nil
        self.session?.invalidateAndCancel()
        self.session = nil
        self.buffer.removeAll()
        self.setConnected(false)
    }
    
    private func resolvedURL() -> URL? {
        let base = self.baseURL?.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            ?? SystemStats.host.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return URL(string: "\(base)\(self.path)")
    }
    
    private func setConnected(_ connected: Bool) {
        guard self.isConnected != connected else { return }
        self.isConnected = connected
        self.onStateChange?(connected)
    }
    
    private func openConnection() {
        guard !self.stopped, let url = self.resolvedURL() else { return }
        self.connectionGeneration &+= 1
        let generation = self.connectionGeneration
        self.authorizationTask?.cancel()
        var request = URLRequest(url: url)
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        
        switch self.auth {
        case .bearer(let token):
            if let token, !token.isEmpty {
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
            self.connect(request)
        case .systemStats:
            let rejectedToken = self.rejectedToken
            self.authorizationTask = Task { @MainActor [weak self] in
                do {
                    let authorized = try await SystemStats.shared.authorizedRequest(request, rejectedToken: rejectedToken)
                    guard let self, !self.stopped, self.connectionGeneration == generation, !Task.isCancelled else { return }
                    self.rejectedToken = nil
                    self.connect(authorized)
                } catch {
                    guard let self, !self.stopped, self.connectionGeneration == generation, !Task.isCancelled else { return }
                    if error is RemoteAuthError || error is CancellationError { return }
                    self.setConnected(false)
                    self.scheduleReconnect()
                }
            }
        }
    }
    
    private func connect(_ request: URLRequest) {
        let session: URLSession
        if let existing = self.session {
            session = existing
        } else {
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 65
            config.timeoutIntervalForResource = .infinity
            session = URLSession(configuration: config, delegate: self, delegateQueue: self.delegateQueue)
            self.session = session
        }
        
        self.buffer.removeAll()
        let task = session.dataTask(with: request)
        self.task = task
        task.resume()
    }
    
    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                           completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard !self.stopped, dataTask === self.task else {
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }
        if http.statusCode == 401 {
            completionHandler(.cancel)
            self.task = nil
            self.setConnected(false)
            if case .bearer = self.auth {
                self.stop()
                self.onRejection?(http.statusCode)
                return
            }
            guard !self.retriedAuthorization else {
                self.stop()
                self.onRejection?(http.statusCode)
                return
            }
            self.retriedAuthorization = true
            self.rejectedToken = String((dataTask.originalRequest?.value(forHTTPHeaderField: "Authorization") ?? "").dropFirst(7))
            self.openConnection()
            return
        }
        guard http.statusCode == 200 else {
            completionHandler(.cancel)
            self.setConnected(false)
            if [403, 404, 410].contains(http.statusCode) {
                self.stop()
                self.onRejection?(http.statusCode)
            }
            return
        }
        self.retriedAuthorization = false
        self.reconnectAttempts = 0
        self.setConnected(true)
        completionHandler(.allow)
    }
    
    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !self.stopped, dataTask === self.task else { return }
        self.buffer.append(data)
        while let (frame, nextOffset) = RemoteEventStream.nextFrame(in: self.buffer) {
            self.buffer.removeSubrange(0..<nextOffset)
            do {
                try self.parseFrame(frame)
            } catch {
                self.buffer.removeAll()
                dataTask.cancel()
                return
            }
        }
    }
    
    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !self.stopped, task === self.task else { return }
        self.task = nil
        self.setConnected(false)
        self.scheduleReconnect()
    }
    
    private func scheduleReconnect() {
        let delay = min(pow(2.0, Double(self.reconnectAttempts)), 60.0)
        self.reconnectAttempts += 1
        let generation = self.connectionGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.stopped, self.connectionGeneration == generation else { return }
            self.openConnection()
        }
    }
    
    internal static func nextFrame(in buffer: Data) -> (Data, Int)? {
        let lf = Data("\n\n".utf8)
        let crlf = Data("\r\n\r\n".utf8)
        let lfRange = buffer.range(of: lf)
        let crlfRange = buffer.range(of: crlf)
        
        let range: Range<Data.Index>?
        switch (lfRange, crlfRange) {
        case (let a?, let b?):
            range = a.lowerBound < b.lowerBound ? a : b
        case (let a?, nil):
            range = a
        case (nil, let b?):
            range = b
        case (nil, nil):
            range = nil
        }
        guard let range else { return nil }
        return (buffer.subdata(in: 0..<range.lowerBound), range.upperBound)
    }
    
    internal static func decodeFrame(_ frame: Data) -> (event: String, payload: Data)? {
        guard let text = String(data: frame, encoding: .utf8) else { return nil }
        var event = "message"
        var dataLines: [String] = []
        for rawLine in text.components(separatedBy: "\n") {
            let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
            if line.hasPrefix(":") { continue }
            if line.hasPrefix("event:") {
                event = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("data:") {
                var value = String(line.dropFirst(5))
                if value.hasPrefix(" ") {
                    value = String(value.dropFirst())
                }
                dataLines.append(value)
            }
        }
        guard !dataLines.isEmpty else { return nil }
        return (event, Data(dataLines.joined(separator: "\n").utf8))
    }
    
    private func parseFrame(_ frame: Data) throws {
        guard let decoded = RemoteEventStream.decodeFrame(frame) else { return }
        try self.onEvent(decoded.event, decoded.payload)
        self.reconnectAttempts = 0
    }
}

internal final class RemoteMachineStream: RemoteEventStream {
    private enum FrameKey: String, CodingKey {
        case snapshot
    }
    
    private enum Frame: Decodable {
        case snapshot([RemoteMachineUpdate])
        case update(RemoteMachineUpdate)
        
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: FrameKey.self)
            if let updates = try container.decodeIfPresent([RemoteMachineUpdate].self, forKey: .snapshot) {
                self = .snapshot(updates)
            } else {
                self = .update(try RemoteMachineUpdate(from: decoder))
            }
        }
    }
    
    internal static let maxMachines = 100
    
    internal init(machineIDs: [String], onUpdate: @escaping (RemoteMachineUpdate, Bool) -> Void) {
        let path = "/v1/machine/sse?machineIDs=" + machineIDs.joined(separator: ",") + "&view=fleet"
        super.init(path: path) { _, data in
            try RemoteMachineStream.dispatch(data: data, onUpdate: onUpdate)
        }
    }
    
    internal init(
        baseURL: URL,
        auth: RemoteAuthStrategy,
        machineID: String,
        onUpdate: @escaping (RemoteMachineUpdate, Bool) -> Void
    ) {
        let path = "/v1/machine/sse?machineIDs=\(machineID)&view=fleet"
        super.init(baseURL: baseURL, path: path, auth: auth) { _, data in
            try RemoteMachineStream.dispatch(data: data, onUpdate: onUpdate)
        }
    }
    
    private static func dispatch(data: Data, onUpdate: (RemoteMachineUpdate, Bool) -> Void) throws {
        switch try JSONDecoder().decode(Frame.self, from: data) {
        case .snapshot(let snapshot):
            for update in snapshot {
                onUpdate(update, true)
            }
        case .update(let update):
            if update.preview != nil || update.modules != nil { onUpdate(update, false) }
        }
    }
}
