import Foundation
import Testing
@testable import ContainerDockCore

private func withDockerConfig(_ operation: (URL, DockerContext) throws -> Void) throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    try operation(directory, DockerContext(environment: ["DOCKER_CONFIG": directory.path]))
}

private func settings(at config: URL) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: Data(contentsOf: config)) as? [String: Any])
}

@Test func dockerContextPreservesSettingsAndRestoresSelection() throws {
    try withDockerConfig { root, contexts in
        let config = root.appendingPathComponent("config.json")
        try Data(#"{"currentContext":"other","credsStore":"osxkeychain","auths":{"registry.example":{}}}"#.utf8).write(to: config)
        let socket = root.appendingPathComponent("engine.sock")
        try contexts.activate(profile: "default", socket: socket)
        try contexts.activate(profile: "default", socket: socket)
        let selected = try settings(at: config)
        #expect(selected["currentContext"] as? String == "containerdock")
        #expect(selected["credsStore"] as? String == "osxkeychain")
        #expect((selected["auths"] as? [String: Any])?["registry.example"] != nil)
        try contexts.deactivate(profile: "default", socket: socket)
        #expect(try settings(at: config)["currentContext"] as? String == "other")
    }
}

@Test func dockerContextStopsIntermediateProfilesAndRespectsManualSwitches() throws {
    try withDockerConfig { root, contexts in
        let config = root.appendingPathComponent("config.json")
        let socket = root.appendingPathComponent("a.sock")
        let another = root.appendingPathComponent("b.sock")
        try contexts.activate(profile: "default", socket: socket)
        try contexts.activate(profile: "b", socket: another)
        try contexts.deactivate(profile: "default", socket: socket)
        #expect(try settings(at: config)["currentContext"] as? String == "containerdock-b")
        try contexts.deactivate(profile: "b", socket: another)
        #expect(try settings(at: config)["currentContext"] == nil)
        try contexts.activate(profile: "default", socket: socket)
        try Data(#"{"currentContext":"desktop-linux","userPreference":true}"#.utf8).write(to: config, options: .atomic)
        try contexts.deactivate(profile: "default", socket: socket)
        #expect(try settings(at: config)["currentContext"] as? String == "desktop-linux")
        #expect(try settings(at: config)["userPreference"] as? Bool == true)
    }
}

@Test func dockerContextHonorsOverridesAndRejectsForeignMetadata() throws {
    try withDockerConfig { root, contexts in
        let socket = root.appendingPathComponent("engine.sock")
        for key in ["DOCKER_CONTEXT", "DOCKER_HOST"] {
            let override = DockerContext(environment: ["DOCKER_CONFIG": root.path, key: "override"])
            #expect(try override.activate(profile: "default", socket: socket)?.contains(key) == true)
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("config.json").path))
        }
        let base = root.appendingPathComponent("contexts/meta")
        let folders = try FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)
        let folder = try #require(folders.first)
        #expect(folder.lastPathComponent == "47fd71e175e25cdb2b7344444d1e9c0be8097a49e8ced09d0ea7d1c54ddcd353")
        let existing = folder.appendingPathComponent("meta.json")
        let data = Data(#"{"Name":"containerdock","Endpoints":{"docker":{"Host":"unix:///other.sock"}}}"#.utf8)
        try data.write(to: existing)
        #expect(throws: DockError.self) { try contexts.activate(profile: "default", socket: socket) }
        #expect(try Data(contentsOf: existing) == data)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("config.json").path))
    }
}

@Test func dockerContextSerializesConcurrentProfiles() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let contexts = DockerContext(environment: ["DOCKER_CONFIG": root.path])
    let config = root.appendingPathComponent("config.json")
    try Data(#"{"currentContext":"before","credsStore":"osxkeychain"}"#.utf8).write(to: config)
    let socket = root.appendingPathComponent("engine.sock")
    for activate in [true, false] {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<8 {
                group.addTask {
                    if activate {
                        try contexts.activate(profile: "p-\(index)", socket: socket)
                    } else {
                        try contexts.deactivate(profile: "p-\(index)", socket: socket)
                    }
                }
            }
            try await group.waitForAll()
        }
    }
    let restored = try settings(at: config)
    #expect(restored["currentContext"] as? String == "before")
    #expect(restored["credsStore"] as? String == "osxkeychain")
}

@Test func selectedProfileFollowsVerifiedContextAndHostOverrides() throws {
    try withDockerConfig { root, contexts in
        let profiles = root.appendingPathComponent("profiles")
        let first = try ProfileStore(name: "default", root: profiles)
        let second = try ProfileStore(name: "two", root: profiles)
        try contexts.activate(profile: "default", socket: first.socket)
        try contexts.activate(profile: "two", socket: second.socket)
        #expect(try contexts.selectedProfile(root: profiles).directory.path == second.directory.path)

        func selected(_ overrides: [String: String]) throws -> ProfileStore {
            let environment = overrides.merging(["DOCKER_CONFIG": root.path]) { _, config in config }
            return try DockerContext(environment: environment).selectedProfile(root: profiles)
        }
        #expect(try selected(["DOCKER_HOST": "unix://" + first.socket.path]).directory.path == first.directory.path)
        #expect(try selected(["DOCKER_CONTEXT": "containerdock-two", "DOCKER_HOST": "tcp://elsewhere"]).directory.path == second.directory.path)
        #expect(throws: DockError.self) { try selected(["DOCKER_HOST": "unix:///unrelated/default/docker.sock"]) }
        #expect(throws: DockError.self) { try selected(["DOCKER_CONTEXT": "desktop-linux"]) }

        try contexts.activate(profile: "foreign", socket: second.socket)
        #expect(throws: DockError.self) { try contexts.selectedProfile(root: profiles) }
    }
}
