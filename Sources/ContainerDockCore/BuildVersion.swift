public enum BuildVersion {
    public static let current = "0.1.1"

    public static func formatShort(version: String = current) -> String {
        "containerdock version \(version)"
    }

    public static func formatDetailed(
        version: String = current,
        runtime: String? = nil,
        arch: String? = nil,
        dockerVersion: String? = nil
    ) -> String {
        var lines = [formatShort(version: version)]
        if let runtime, let arch {
            lines.append("")
            lines.append("runtime: \(runtime)")
            lines.append("arch: \(arch)")
            if let dockerVersion, !dockerVersion.isEmpty {
                lines.append(dockerVersion)
            }
        }
        return lines.joined(separator: "\n")
    }
}
