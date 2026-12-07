//
//  Remote.swift
//  Tests
//
//  Unit tests for Remote direct Linux node support, protocol compatibility,
//  SSE framing, multi-source merging, and telemetry formatting.
//

import XCTest

@testable import Remote

class RemoteTests: XCTestCase {
    func testNormalizeEndpointURL() {
        XCTAssertEqual(RemoteNodeEndpoint.normalizeURL("192.168.1.50:9108")?.absoluteString, "http://192.168.1.50:9108")
        XCTAssertEqual(RemoteNodeEndpoint.normalizeURL("  https://devbox.ts.net:9108/  ")?.absoluteString, "https://devbox.ts.net:9108")
        XCTAssertEqual(RemoteNodeEndpoint.normalizeURL("http://127.0.0.1:9108///")?.absoluteString, "http://127.0.0.1:9108")
        XCTAssertNil(RemoteNodeEndpoint.normalizeURL(""))
        XCTAssertNil(RemoteNodeEndpoint.normalizeURL("   "))
        XCTAssertNil(RemoteNodeEndpoint.normalizeURL("ftp://devbox:9108"))
    }
    
    func testCloudPayloadBackwardCompatibility() throws {
        let json = """
        {
          "id": "mac-1",
          "name": "Mac Studio",
          "online": true,
          "groupID": "grp-1",
          "details": {
            "system": {
              "platform": "macOS",
              "model": "Mac Studio",
              "os": { "name": "macOS", "version": "15.3" }
            }
          },
          "modules": {
            "cpu": { "0": { "usage": 0.35 } },
            "ram": { "total": 68719476736, "used": 34359738368 },
            "disk": { "/": { "mountPaths": ["/"], "total": 1000, "used": 400 } }
          }
        }
        """
        let machine = try JSONDecoder().decode(RemoteMachine.self, from: Data(json.utf8))
        XCTAssertEqual(machine.id, "mac-1")
        XCTAssertFalse(machine.isDirect)
        XCTAssertNotNil(machine.uri)
        XCTAssertEqual(machine.modules?.cpuUsage, 0.35)
        XCTAssertEqual(machine.modules?.ramUsage, 0.5)
        XCTAssertEqual(machine.diskUsage(in: machine.modules), 0.4)
        XCTAssertEqual(machine.modules?.hasRichDetails, false)
    }
    
    func testRichLinuxAgentPayloadDecoding() throws {
        let json = """
        {
          "machineID": "linux-dev-1",
          "preview": { "cpu": "25%", "ram": "50%" },
          "modules": {
            "cpu": {
              "0": {
                "usage": 0.25,
                "user": 0.20,
                "system": 0.05,
                "iowait": 0.01,
                "idle": 0.74,
                "perCore": [0.1, 0.4],
                "frequencyMHz": 3800.0,
                "load1": 1.25,
                "load5": 0.90,
                "load15": 0.75,
                "temperature": 55.5
              }
            },
            "gpu": {
              "nvidia-0": {
                "name": "NVIDIA GeForce RTX 5070 Ti",
                "utilization": 0.62,
                "memoryUsed": 4294967296,
                "memoryTotal": 17179869184,
                "temperature": 61.0,
                "powerWatts": 185.0,
                "powerLimitWatts": 300.0,
                "fanPercent": 45.0
              }
            },
            "ram": {
              "total": 68719476736,
              "used": 34359738368,
              "available": 34359738368,
              "cached": 10737418240,
              "swapTotal": 8589934592,
              "swapUsed": 1073741824,
              "pressure": 0.02
            },
            "disk": {
              "/": {
                "name": "/dev/nvme0n1p2",
                "mountPaths": ["/"],
                "fileSystem": "ext4",
                "total": 1000000000000,
                "used": 450000000000,
                "free": 550000000000,
                "readBytesPerSec": 1048576.0,
                "writeBytesPerSec": 524288.0
              }
            },
            "network": {
              "enp9s0": {
                "interface": "enp9s0",
                "rxBytesPerSec": 2500000.0,
                "txBytesPerSec": 500000.0,
                "ipv4": "192.168.1.50",
                "up": true,
                "speedMbps": 2500
              }
            },
            "sensors": [
              { "id": "hwmon4:temp1", "name": "CPU Tctl", "category": "temperature", "value": 55.5, "unit": "C" }
            ],
            "system": {
              "uptimeSeconds": 90060.0,
              "processesTotal": 412,
              "processesRunning": 2,
              "kernel": "6.8.0-generic",
              "hostname": "devbox"
            },
            "processes": [
              { "pid": 1234, "name": "rustc", "cpu": 180.5, "memoryBytes": 2147483648, "state": "R" }
            ]
          }
        }
        """
        let update = try JSONDecoder().decode(RemoteMachineUpdate.self, from: Data(json.utf8))
        XCTAssertEqual(update.machineID, "linux-dev-1")
        XCTAssertEqual(update.modules?.hasRichDetails, true)
        XCTAssertEqual(update.modules?.cpuUsage, 0.25)
        XCTAssertEqual(update.modules?.gpuUsage, 0.62)
        XCTAssertEqual(update.modules?.ramUsage, 0.5)
        XCTAssertEqual(update.modules?.primaryTemperature, 55.5)
        XCTAssertEqual(update.modules?.loadAverageText, "1.25 · 0.90 · 0.75")
        XCTAssertEqual(update.modules?.totalNetworkSpeed?.rx, 2500000.0)
        XCTAssertEqual(update.modules?.totalNetworkSpeed?.tx, 500000.0)
        XCTAssertEqual(update.modules?.totalDiskIO?.read, 1048576.0)
        XCTAssertEqual(update.modules?.totalDiskIO?.write, 524288.0)
        XCTAssertEqual(update.modules?.processes?.first?.name, "rustc")
    }
    
    func testSSEFramingLFAndCRLFAndComments() throws {
        let raw = Data(": keepalive\n\nevent: snapshot\r\ndata: {\"ok\":true}\r\n\r\n".utf8)
        let first = try XCTUnwrap(RemoteEventStream.nextFrame(in: raw))
        XCTAssertNil(RemoteEventStream.decodeFrame(first.0))
        
        let remaining = raw.subdata(in: first.1..<raw.count)
        let second = try XCTUnwrap(RemoteEventStream.nextFrame(in: remaining))
        let decoded = try XCTUnwrap(RemoteEventStream.decodeFrame(second.0))
        XCTAssertEqual(decoded.event, "snapshot")
        XCTAssertEqual(String(data: decoded.payload, encoding: .utf8), "{\"ok\":true}")
    }
    
    func testMergeCloudAndDirectSnapshots() {
        let cloudMachine = RemoteMachine(id: "shared-id", name: "Cloud Copy", online: false)
        let cloudOnly = RemoteMachine(id: "mac-1", name: "MacBook", online: true)
        let directOverride = RemoteMachine(id: "shared-id", name: "Linux Direct", online: true, origin: .direct, directNodeID: "node-1")
        let cloudGroup = RemoteGroup(id: "g1", name: "Office")
        let directGroup = RemoteGroup(id: "direct-group:linux", name: "Linux")
        
        let merged = DataReader.merge(
            cloud: RemoteSnapshot(machines: [cloudMachine, cloudOnly], hosts: [], groups: [cloudGroup]),
            directMachines: [directOverride],
            directGroups: [directGroup, cloudGroup]
        )
        
        XCTAssertEqual(merged.machines.count, 2)
        XCTAssertEqual(merged.machines.first(where: { $0.id == "shared-id" })?.name, "Linux Direct")
        XCTAssertTrue(merged.machines.first(where: { $0.id == "shared-id" })?.isDirect ?? false)
        XCTAssertNil(merged.machines.first(where: { $0.id == "shared-id" })?.uri)
        XCTAssertEqual(merged.groups.count, 2)
    }
    
    func testDirectDecorationAndFormatting() {
        let config = RemoteNodeConfig(id: "node-42", name: "Workstation", url: "http://10.0.0.5:9108", group: "Dev")
        let raw = RemoteMachine(id: "linux-uuid", name: "ubuntu", online: true)
        let decorated = DirectNodesController.decorate(raw, with: config)
        
        XCTAssertEqual(decorated.displayName, "Workstation")
        XCTAssertEqual(decorated.groupID, "direct-group:dev")
        XCTAssertTrue(decorated.isDirect)
        XCTAssertEqual(decorated.directNodeID, "node-42")
        XCTAssertNil(decorated.uri)
        
        XCTAssertEqual(RemoteFormat.uptime(90060), "1d 1h 1m")
        XCTAssertEqual(RemoteFormat.uptime(3660), "1h 1m")
        XCTAssertEqual(RemoteFormat.uptime(120), "2m")
        XCTAssertEqual(RemoteFormat.frequency(3850), "3.85 GHz")
        XCTAssertEqual(RemoteFormat.frequency(800), "800 MHz")
        XCTAssertEqual(RemoteFormat.percent(0.426), "43%")
        XCTAssertEqual(RemoteFormat.percent(nil), "—")
    }
    
    func testTotalDiskUsageAggregation() {
        let modules = RemoteModules(
            disk: [
                "/": RemoteDiskModule(mountPaths: ["/"], total: 60, used: 30),
                "/home": RemoteDiskModule(mountPaths: ["/home"], total: 1000, free: 600),
                "/invalid": RemoteDiskModule(mountPaths: ["/invalid"], total: 0, used: 10),
                "/corrupt": RemoteDiskModule(mountPaths: ["/corrupt"], total: 100, used: 150)
            ]
        )
        let machine = RemoteMachine(id: "linux-1", name: "dev", online: true, modules: modules, origin: .direct)
        
        let expected = (30.0 + 400.0) / (60.0 + 1000.0)
        XCTAssertEqual(modules.totalDiskUsage ?? -1, expected, accuracy: 0.0001)
        XCTAssertEqual(machine.diskUsage(in: modules) ?? -1, expected, accuracy: 0.0001)
        // Partial SSE update without disk payload falls back to machine snapshot modules.
        XCTAssertEqual(machine.diskUsage(in: RemoteModules()) ?? -1, expected, accuracy: 0.0001)
    }
}
