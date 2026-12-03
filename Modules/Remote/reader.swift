//
//  reader.swift
//  Remote
//
//  Created by Serhiy Mytrovtsiy on 20/05/2026.
//  Using Swift 6.0.
//  Running on macOS 26.5.
//
//  Copyright © 2020 Serhiy Mytrovtsiy. All rights reserved.
//

import Kit

public final class DataReader: Reader<RemoteSnapshot> {
    private struct Overview: Decodable {
        let machines: [RemoteMachine]
        let hosts: [RemoteHost]
    }
    
    private struct Removed: Decodable {
        let id: String
    }
    
    private var stream: RemoteEventStream?
    private var legacyTask: Task<Void, Never>?
    private var detailsTask: Task<Void, Never>?
    internal private(set) var detailsLoaded: Bool = false
    private var groups: [RemoteGroup]?
    private var lastGroupRequest: Date = .distantPast
    private var machineDetails: [String: RemoteMachine]?
    
    private var cloudSnapshot = RemoteSnapshot(machines: [], hosts: [], groups: [])
    private var directMachines: [RemoteMachine] = []
    private var directGroups: [RemoteGroup] = []
    private var directController: DirectNodesController?
    
    internal var canRenderSnapshot: Bool {
        self.detailsLoaded || !self.directMachines.isEmpty || (self.directController?.hasConfiguredNodes ?? false)
    }
    
    public override func setup() {
        self.value = nil
        self.directController = DirectNodesController { [weak self] machines, groups in
            guard let self else { return }
            self.directMachines = machines
            self.directGroups = groups
            self.publishMerged()
        }
    }
    
    public override func start() {
        self.active = true
        self.read()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.active else { return }
            self.directController?.start()
        }
    }
    
    public override func read() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.active else { return }
            self.directController?.reload()
            guard self.stream == nil, SystemStats.shared.auth.hasCredentials() else { return }
            let stream = RemoteEventStream(path: "/v1/overview/sse", onRejection: { [weak self] status in
                guard let self else { return }
                if status == 404 {
                    self.startLegacyReader()
                } else {
                    self.detailsTask?.cancel()
                    self.detailsTask = nil
                    self.machineDetails = nil
                    self.groups = nil
                    self.detailsLoaded = false
                    self.cloudSnapshot = RemoteSnapshot(machines: [], hosts: [], groups: [])
                    self.publishMerged()
                }
            }, onEvent: { [weak self] event, data in
                try self?.receive(event, data: data)
            })
            self.stream = stream
            stream.start()
        }
    }
    
    internal func reloadDirectNodes() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.active {
                self.directController?.start()
            } else {
                self.directController?.reload()
            }
        }
    }
    
    internal func directStreamTarget(for machineID: String) -> DirectStreamTarget? {
        self.directController?.streamTarget(for: machineID)
    }
    
    private func receive(_ event: String, data: Data) throws {
        guard self.active, SystemStats.shared.isAuthorized else { return }
        let decoder = JSONDecoder()
        if event == "snapshot" {
            let overview = try decoder.decode(Overview.self, from: data)
            let ids = Set(overview.machines.map { $0.id })
            self.machineDetails = self.machineDetails?.filter { ids.contains($0.key) }
            self.loadDetails(refreshMachines: ids.contains { self.machineDetails?[$0] == nil })
            self.cloudSnapshot = RemoteSnapshot(
                machines: overview.machines.map(self.withDetails),
                hosts: overview.hosts,
                groups: self.groups ?? []
            )
            self.publishMerged()
            return
        }
        
        var snapshot = self.cloudSnapshot
        switch event {
        case "machine.updated":
            let machine = try decoder.decode(RemoteMachine.self, from: data)
            if self.machineDetails?[machine.id] == nil { self.loadDetails(refreshMachines: true) }
            snapshot.machines.removeAll { $0.id == machine.id }
            snapshot.machines.append(self.withDetails(machine))
        case "host.updated":
            let host = try decoder.decode(RemoteHost.self, from: data)
            snapshot.hosts.removeAll { $0.id == host.id }
            snapshot.hosts.append(host)
        case "machine.removed":
            let id = try decoder.decode(Removed.self, from: data).id
            self.machineDetails?.removeValue(forKey: id)
            snapshot.machines.removeAll { $0.id == id }
        case "host.removed":
            let id = try decoder.decode(Removed.self, from: data).id
            snapshot.hosts.removeAll { $0.id == id }
        default: return
        }
        self.cloudSnapshot = snapshot
        self.publishMerged()
    }
    
    internal static func merge(
        cloud: RemoteSnapshot,
        directMachines: [RemoteMachine],
        directGroups: [RemoteGroup]
    ) -> RemoteSnapshot {
        let directIDs = Set(directMachines.map { $0.id })
        let machines = cloud.machines.filter { !directIDs.contains($0.id) } + directMachines
        
        var seenGroupIDs = Set(cloud.groups.map { $0.id })
        var groups = cloud.groups
        for group in directGroups where !seenGroupIDs.contains(group.id) {
            seenGroupIDs.insert(group.id)
            groups.append(group)
        }
        return RemoteSnapshot(machines: machines, hosts: cloud.hosts, groups: groups)
    }
    
    private func publishMerged() {
        let merged = DataReader.merge(
            cloud: self.cloudSnapshot,
            directMachines: self.directMachines,
            directGroups: self.directGroups
        )
        self.value = merged
        self.callbackHandler(merged)
    }
    
    private func withDetails(_ machine: RemoteMachine) -> RemoteMachine {
        guard let details = self.machineDetails?[machine.id] else { return machine }
        return RemoteMachine(
            id: machine.id,
            name: machine.name,
            online: machine.online,
            groupID: machine.groupID,
            lastSeenTS: details.lastSeenTS,
            details: details.details,
            modules: details.modules,
            origin: machine.origin,
            directNodeID: machine.directNodeID
        )
    }
    
    internal func loadDetails(refreshGroups: Bool = false, refreshMachines: Bool = false) {
        guard SystemStats.shared.isAuthorized, self.detailsTask == nil else { return }
        let loadGroups = self.groups == nil || (refreshGroups && Date().timeIntervalSince(self.lastGroupRequest) >= 3600)
        let loadMachines = !self.active || self.machineDetails == nil || refreshMachines || loadGroups
        guard loadGroups || loadMachines else { return }
        if loadGroups { self.lastGroupRequest = Date() }
        self.detailsTask = Task { @MainActor in
            async let groups = loadGroups ? try? SystemStats.shared.fetchGroups() : nil
            async let machines = loadMachines ? try? SystemStats.shared.fetchMachines() : nil
            let hosts = self.active ? nil : try? await SystemStats.shared.fetchHosts()
            let (g, m) = await (groups, machines)
            guard !Task.isCancelled, SystemStats.shared.isAuthorized else { return }
            self.detailsTask = nil
            self.detailsLoaded = true
            if let g { self.groups = g }
            if let m { self.machineDetails = Dictionary(m.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }) }
            if self.active {
                self.cloudSnapshot.groups = self.groups ?? []
                self.cloudSnapshot.machines = self.cloudSnapshot.machines.map(self.withDetails)
                self.publishMerged()
            } else if let m, let hosts {
                self.cloudSnapshot = RemoteSnapshot(machines: m, hosts: hosts, groups: self.groups ?? [])
                self.publishMerged()
            }
        }
    }
    
    private func startLegacyReader() {
        self.legacyTask = Task { @MainActor in
            while !Task.isCancelled && self.active {
                do {
                    async let machines = SystemStats.shared.fetchMachines()
                    async let hosts = SystemStats.shared.fetchHosts()
                    let (m, h) = try await (machines, hosts)
                    guard !Task.isCancelled, SystemStats.shared.isAuthorized else { return }
                    self.loadDetails()
                    self.cloudSnapshot = RemoteSnapshot(machines: m, hosts: h, groups: self.groups ?? [])
                    self.publishMerged()
                } catch {
                    if Task.isCancelled { return }
                }
                try? await Task.sleep(nanoseconds: 60_000_000_000)
            }
        }
    }
    
    public override func pause() {
        super.pause()
        DispatchQueue.main.async {
            self.disconnectCloud()
            self.directController?.stop()
        }
    }
    
    public override func stop() {
        super.stop()
        DispatchQueue.main.async {
            self.disconnectCloud()
            self.directController?.stop()
        }
    }
    
    public override func terminate() {
        self.stop()
    }
    
    internal func signOut() {
        self.disconnectCloud()
        self.detailsLoaded = false
        self.groups = nil
        self.machineDetails = nil
        self.cloudSnapshot = RemoteSnapshot(machines: [], hosts: [], groups: [])
        self.publishMerged()
    }
    
    private func disconnectCloud() {
        self.stream?.stop()
        self.stream = nil
        self.legacyTask?.cancel()
        self.legacyTask = nil
        self.detailsTask?.cancel()
        self.detailsTask = nil
    }
}
