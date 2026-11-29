import ContainerAPIClient
import ContainerDockCore
import ContainerResource
import Foundation

enum NerdctlList {
    private struct Row: Decodable {
        let ID, Image, Command, CreatedAt, Status, Ports, Names: String
    }

    static func display(client: ContainerClient, id: String, configuration: ProcessConfiguration,
                        metadata: [String: DockerReadiness.ContainerSummary]) async throws -> Int32 {
        var configuration = configuration
        configuration.terminal = false
        configuration.arguments += ["--no-trunc", "--format", "{{json .}}"]
        let output = Pipe()
        let process = try await client.createProcess(
            containerId: id, processId: UUID().uuidString.lowercased(), configuration: configuration,
            stdio: [nil, output.fileHandleForWriting, FileHandle.standardError]
        )
        try await process.start()
        try output.fileHandleForWriting.close()
        let reader = Task.detached { try output.fileHandleForReading.readToEnd() ?? Data() }
        let status = try await process.wait()
        let data = try await reader.value
        guard status == 0 else { return status }

        var table = [["CONTAINER ID", "IMAGE", "COMMAND", "CREATED", "STATUS", "PORTS", "NAMES"]]
        let decoder = JSONDecoder()
        let dates = ISO8601DateFormatter()
        dates.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let relative = RelativeDateTimeFormatter()
        relative.locale = Locale(identifier: "en_US")
        for line in data.split(separator: 10) {
            let row = try decoder.decode(Row.self, from: Data(line))
            let summary = metadata[row.ID]
            let image = row.Image.isEmpty ? summary?.image ?? "" : row.Image
            let name = row.Names.isEmpty ? summary?.name ?? "" : row.Names
            let now = Date()
            let created = dates.date(from: row.CreatedAt).map { date in
                now.timeIntervalSince(date) < 1 ? "Less than a second ago" : relative.localizedString(for: date, relativeTo: now)
            } ?? row.CreatedAt
            let command: String
            if row.Command.hasPrefix("\""), row.Command.hasSuffix("\""), row.Command.unicodeScalars.count > 22 {
                command = String(row.Command.unicodeScalars.prefix(20)) + "…\""
            } else {
                command = row.Command
            }
            table.append([String(row.ID.prefix(12)), image, command, created, row.Status, row.Ports, name])
        }

        let widths = table[0].indices.map { index in table.map { $0[index].count }.max() ?? 0 }
        for row in table {
            let cells = row.dropLast().enumerated().map { index, cell in
                cell + String(repeating: " ", count: widths[index] - cell.count + 4)
            }
            print(cells.joined() + (row.last ?? ""))
        }
        return status
    }
}
