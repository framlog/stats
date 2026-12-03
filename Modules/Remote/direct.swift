//
//  direct.swift
//  Remote
//
//  Direct / self-hosted Linux agent configuration, Keychain credentials,
//  endpoint probing, and multi-node SSE lifecycle management.
//

import Foundation
import Kit
import Security

public extension Notification.Name {
    static let remoteDirectNodesChanged = Notification.Name("remoteDirectNodesChanged")
}

public struct RemoteNodeConfig: Codable, Equatable, Identifiable {
    public let id: String
    public var name: String
    public var url: String
    public var group: String
    public var enabled: Bool
    
    public init(
        id: String = UUID().uuidString,
        name: String = "",
        url: String,
        group: String = "",
        enabled: Bool = true
    ) {
        self.id = id
        self.name = name
        self.url = url
        self.group = group
        self.enabled = enabled
    }
    
    public var normalizedURL: URL? {
        RemoteNodeEndpoint.normalizeURL(self.url)
    }
    
    public var displayName: String {
        let trimmed = self.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if let host = self.normalizedURL?.host, !host.isEmpty { return host }
        return self.url
    }
    
    public var normalizedGroup: String? {
        let trimmed = self.group.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

public struct RemoteNodeProbeResult: Decodable, Equatable {
    public let status: String
    public let version: String?
    public let machineID: String?
    public let name: String?
    public let platform: String?
    public let os: String?
    public let kernel: String?
}

public enum RemoteNodeProbeError: LocalizedError, Equatable {
    case invalidURL
    case unauthorized
    case badStatus(Int)
    case invalidResponse
    case transport(String)
    
    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            return localizedString("Invalid endpoint URL")
        case .unauthorized:
            return localizedString("Authentication failed (check Bearer token)")
        case .badStatus(let code):
            return "\(localizedString("Server returned HTTP")) \(code)"
        case .invalidResponse:
            return localizedString("Unexpected response from agent")
        case .transport(let message):
            return message
        }
    }
}

public enum RemoteNodeEndpoint {
    public static func normalizeURL(_ raw: String) -> URL? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if !trimmed.contains("://") {
            trimmed = "http://\(trimmed)"
        }
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty else {
            return nil
        }
        return components.url
    }
    
    public static func healthURL(from baseURL: URL) -> URL? {
        let base = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return URL(string: "\(base)/v1/health")
    }
}

// MARK: - Keychain Token Storage

internal enum RemoteNodeKeychain {
    private static let service: String = (Bundle.main.bundleIdentifier ?? "eu.exelban.Stats") + ".remote.nodes"
    
    static func read(_ nodeID: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: self.service,
            kSecAttrAccount as String: nodeID,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
    
    static func write(_ value: String?, for nodeID: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: self.service,
            kSecAttrAccount as String: nodeID
        ]
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            SecItemDelete(query as CFDictionary)
            return
        }
        let data = Data(trimmed.utf8)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(addQuery as CFDictionary, nil)
        }
    }
    
    static func delete(_ nodeID: String) {
        self.write(nil, for: nodeID)
    }
}

// MARK: - Persistent Store & Probing

public final class RemoteNodeStore {
    public static let shared = RemoteNodeStore()
    
    private static let storeKey = "Remote_direct_nodes"
    private let lock = NSLock()
    private var cachedNodes: [RemoteNodeConfig] = []
    private let probeSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 8
        return URLSession(configuration: config)
    }()
    
    public init() {
        self.cachedNodes = self.loadFromStore()
    }
    
    deinit {
        self.probeSession.invalidateAndCancel()
    }
    
    public func nodes() -> [RemoteNodeConfig] {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.cachedNodes
    }
    
    public func node(id: String) -> RemoteNodeConfig? {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.cachedNodes.first(where: { $0.id == id })
    }
    
    public func token(for nodeID: String) -> String? {
        RemoteNodeKeychain.read(nodeID)
    }
    
    public func upsert(_ config: RemoteNodeConfig, token: String? = nil, updateToken: Bool = true) {
        self.lock.lock()
        if let idx = self.cachedNodes.firstIndex(where: { $0.id == config.id }) {
            self.cachedNodes[idx] = config
        } else {
            self.cachedNodes.append(config)
        }
        let snapshot = self.cachedNodes
        self.lock.unlock()
        
        if updateToken {
            RemoteNodeKeychain.write(token, for: config.id)
        }
        self.persist(snapshot)
        NotificationCenter.default.post(name: .remoteDirectNodesChanged, object: nil)
    }
    
    public func setEnabled(_ enabled: Bool, for nodeID: String) {
        self.lock.lock()
        guard let idx = self.cachedNodes.firstIndex(where: { $0.id == nodeID }) else {
            self.lock.unlock()
            return
        }
        self.cachedNodes[idx].enabled = enabled
        let snapshot = self.cachedNodes
        self.lock.unlock()
        
        self.persist(snapshot)
        NotificationCenter.default.post(name: .remoteDirectNodesChanged, object: nil)
    }
    
    public func remove(id: String) {
        self.lock.lock()
        self.cachedNodes.removeAll { $0.id == id }
        let snapshot = self.cachedNodes
        self.lock.unlock()
        
        RemoteNodeKeychain.delete(id)
        self.persist(snapshot)
        NotificationCenter.default.post(name: .remoteDirectNodesChanged, object: nil)
    }
    
    public func probe(rawURL: String, token: String?) async throws -> RemoteNodeProbeResult {
        guard let baseURL = RemoteNodeEndpoint.normalizeURL(rawURL),
              let url = RemoteNodeEndpoint.healthURL(from: baseURL) else {
            throw RemoteNodeProbeError.invalidURL
        }
        
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token = token?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await self.probeSession.data(for: request)
        } catch {
            throw RemoteNodeProbeError.transport(error.localizedDescription)
        }
        
        guard let http = response as? HTTPURLResponse else {
            throw RemoteNodeProbeError.invalidResponse
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw RemoteNodeProbeError.unauthorized
        }
        guard http.statusCode == 200 else {
            throw RemoteNodeProbeError.badStatus(http.statusCode)
        }
        do {
            return try JSONDecoder().decode(RemoteNodeProbeResult.self, from: data)
        } catch {
            throw RemoteNodeProbeError.invalidResponse
        }
    }
    
    private func loadFromStore() -> [RemoteNodeConfig] {
        guard let data = Store.shared.data(key: RemoteNodeStore.storeKey),
              let decoded = try? JSONDecoder().decode([RemoteNodeConfig].self, from: data) else {
            return []
        }
        return decoded
    }
    
    private func persist(_ nodes: [RemoteNodeConfig]) {
        if nodes.isEmpty {
            Store.shared.remove(RemoteNodeStore.storeKey)
            return
        }
        if let encoded = try? JSONEncoder().encode(nodes) {
            Store.shared.set(key: RemoteNodeStore.storeKey, value: encoded)
        }
    }
}

// MARK: - Direct Nodes Fleet Controller

internal struct DirectStreamTarget {
    let baseURL: URL
    let token: String?
    let machineID: String
}

internal final class DirectNodesController {
    private struct OverviewPayload: Decodable {
        let machines: [RemoteMachine]
    }
    
    private final class NodeSession {
        let config: RemoteNodeConfig
        let baseURL: URL
        let token: String?
        var stream: RemoteEventStream?
        var machine: RemoteMachine
        var lastError: String?
        
        init(config: RemoteNodeConfig, baseURL: URL, token: String?) {
            self.config = config
            self.baseURL = baseURL
            self.token = token
            self.machine = DirectNodesController.placeholderMachine(for: config)
        }
    }
    
    internal static let syntheticGroupPrefix = "direct-group:"
    
    private let store: RemoteNodeStore
    private let onUpdate: ([RemoteMachine], [RemoteGroup]) -> Void
    private var sessions: [String: NodeSession] = [:]
    private var active: Bool = false
    
    internal init(
        store: RemoteNodeStore = .shared,
        onUpdate: @escaping ([RemoteMachine], [RemoteGroup]) -> Void
    ) {
        self.store = store
        self.onUpdate = onUpdate
    }
    
    internal var hasConfiguredNodes: Bool {
        self.store.nodes().contains(where: { $0.enabled && $0.normalizedURL != nil })
    }
    
    internal func start() {
        self.active = true
        self.syncSessions()
    }
    
    internal func stop() {
        self.active = false
        for session in self.sessions.values {
            session.stream?.stop()
            session.stream = nil
        }
        self.sessions.removeAll()
    }
    
    internal func reload() {
        if self.active {
            self.syncSessions()
        } else {
            self.emitSnapshot()
        }
    }
    
    internal func streamTarget(for machineID: String) -> DirectStreamTarget? {
        for session in self.sessions.values where session.machine.id == machineID {
            return DirectStreamTarget(baseURL: session.baseURL, token: session.token, machineID: machineID)
        }
        return nil
    }
    
    private func syncSessions() {
        let configured = self.store.nodes().filter { $0.enabled }
        let desiredIDs = Set(configured.map { $0.id })
        
        for (id, session) in self.sessions where !desiredIDs.contains(id) {
            session.stream?.stop()
            self.sessions.removeValue(forKey: id)
        }
        
        for config in configured {
            guard let baseURL = config.normalizedURL else { continue }
            let token = self.store.token(for: config.id)
            if let existing = self.sessions[config.id] {
                if existing.config == config && existing.token == token {
                    continue
                }
                existing.stream?.stop()
                self.sessions.removeValue(forKey: config.id)
            }
            
            let session = NodeSession(config: config, baseURL: baseURL, token: token)
            let stream = RemoteEventStream(
                baseURL: baseURL,
                path: "/v1/overview/sse",
                auth: .bearer(token),
                onStateChange: { [weak self, weak session] connected in
                    guard let self, let session, self.sessions[config.id] === session else { return }
                    if !connected && session.machine.online {
                        session.machine = DirectNodesController.withOnlineState(session.machine, online: false)
                        self.emitSnapshot()
                    }
                },
                onRejection: { [weak self, weak session] status in
                    guard let self, let session, self.sessions[config.id] === session else { return }
                    session.lastError = "HTTP \(status)"
                    session.machine = DirectNodesController.withOnlineState(session.machine, online: false)
                    self.emitSnapshot()
                },
                onEvent: { [weak self, weak session] event, data in
                    guard let self, let session, self.sessions[config.id] === session else { return }
                    try self.handleEvent(event, data: data, for: session)
                }
            )
            session.stream = stream
            self.sessions[config.id] = session
            stream.start()
        }
        
        self.emitSnapshot()
    }
    
    private func handleEvent(_ event: String, data: Data, for session: NodeSession) throws {
        let decoder = JSONDecoder()
        let incoming: RemoteMachine?
        switch event {
        case "snapshot":
            incoming = try decoder.decode(OverviewPayload.self, from: data).machines.first
        case "machine.updated":
            incoming = try decoder.decode(RemoteMachine.self, from: data)
        default:
            return
        }
        guard let machine = incoming else { return }
        session.lastError = nil
        session.machine = DirectNodesController.decorate(machine, with: session.config)
        self.emitSnapshot()
    }
    
    private func emitSnapshot() {
        let machines = self.sessions.values.map { $0.machine }
        let groupNames = Set(self.sessions.values.compactMap { $0.config.normalizedGroup }).sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
        let groups = groupNames.enumerated().map { idx, name in
            RemoteGroup(
                id: DirectNodesController.groupID(for: name),
                name: name,
                parentID: nil,
                order: 10_000 + idx
            )
        }
        self.onUpdate(machines, groups)
    }
    
    internal static func groupID(for groupName: String) -> String {
        "\(self.syntheticGroupPrefix)\(groupName.lowercased())"
    }
    
    internal static func decorate(_ machine: RemoteMachine, with config: RemoteNodeConfig) -> RemoteMachine {
        let customName = config.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = customName.isEmpty ? machine.name : customName
        let resolvedGroupID = config.normalizedGroup.map { self.groupID(for: $0) } ?? machine.groupID
        return RemoteMachine(
            id: machine.id,
            name: resolvedName,
            online: machine.online,
            groupID: resolvedGroupID,
            lastSeenTS: machine.lastSeenTS,
            details: machine.details,
            modules: machine.modules,
            origin: .direct,
            directNodeID: config.id
        )
    }
    
    internal static func placeholderMachine(for config: RemoteNodeConfig) -> RemoteMachine {
        let groupID = config.normalizedGroup.map { self.groupID(for: $0) }
        return RemoteMachine(
            id: "direct-\(config.id)",
            name: config.displayName,
            online: false,
            groupID: groupID,
            lastSeenTS: nil,
            details: RemoteMachineDetails(
                system: RemoteMachineSystem(
                    platform: "linux",
                    model: config.url,
                    os: RemoteMachineOS(name: "Linux", version: nil)
                )
            ),
            modules: nil,
            origin: .direct,
            directNodeID: config.id
        )
    }
    
    private static func withOnlineState(_ machine: RemoteMachine, online: Bool) -> RemoteMachine {
        RemoteMachine(
            id: machine.id,
            name: machine.name,
            online: online,
            groupID: machine.groupID,
            lastSeenTS: machine.lastSeenTS,
            details: machine.details,
            modules: machine.modules,
            origin: machine.origin,
            directNodeID: machine.directNodeID
        )
    }
}
