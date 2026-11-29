import Darwin
import Foundation

struct CommandLog {
    private let started = ContinuousClock.now
    private let usesColor: Bool

    init() {
        let environment = ProcessInfo.processInfo.environment
        usesColor = isatty(STDERR_FILENO) == 1
            && environment["TERM"] != "dumb"
            && (environment["NO_COLOR"] ?? "").isEmpty
    }

    func write(_ message: String, level: String = "INFO") {
        let seconds = started.duration(to: .now).components.seconds
        let time = String(format: "%04lld", seconds)
        var prefix = "\(level)[\(time)]"
        if usesColor {
            let color = switch level {
            case "WARN": "33"
            case "ERRO": "31"
            default: "36"
            }
            prefix = "\u{1B}[\(color)m\(prefix)\u{1B}[0m"
        }
        FileHandle.standardError.write(Data("\(prefix) \(message)\n".utf8))
    }
}
