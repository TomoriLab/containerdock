import Foundation

public struct RuntimePackageVersion: Equatable, Sendable {
    public let package: String
    public let version: String

    public init(package: String, version: String) {
        self.package = package
        self.version = version
    }
}

public struct RuntimeUpdateResult: Equatable, Sendable {
    public let updated: Bool
    public let upgradedPackages: [String]
    public let previousVersion: String
    public let currentVersion: String

    public init(
        updated: Bool,
        upgradedPackages: [String],
        previousVersion: String,
        currentVersion: String
    ) {
        self.updated = updated
        self.upgradedPackages = upgradedPackages
        self.previousVersion = previousVersion
        self.currentVersion = currentVersion
    }
}

public enum RuntimeUpdatePlan {
    public static let packages = [
        "docker.io",
        "containerd",
        "runc",
        "rootlesskit",
        "slirp4netns",
        "fuse-overlayfs",
    ]

    public static func parseInstalledVersions(_ output: String) -> [RuntimePackageVersion] {
        var versionsByName: [String: String] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let columns = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard columns.count == 2 else { continue }
            let name = String(columns[0]).trimmingCharacters(in: .whitespaces)
            let version = String(columns[1]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !version.isEmpty else { continue }
            versionsByName[name] = version
        }
        return packages.compactMap { name in
            versionsByName[name].map { RuntimePackageVersion(package: name, version: $0) }
        }
    }

    public static func parseUpgradablePackages(_ simulationOutput: String, among candidates: [String]) -> [String] {
        let allowed = Set(candidates)
        var upgradable = Set<String>()
        for line in simulationOutput.split(whereSeparator: \.isNewline) {
            guard line.hasPrefix("Inst ") else { continue }
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count >= 2 else { continue }
            let name = String(fields[1])
            if allowed.contains(name) {
                upgradable.insert(name)
            }
        }
        return candidates.filter { upgradable.contains($0) }
    }

    public static func formatVersionReport(previous: String, current: String) -> String {
        "\nPrevious\n\(previous)\n\nCurrent\n\(current)"
    }
}
