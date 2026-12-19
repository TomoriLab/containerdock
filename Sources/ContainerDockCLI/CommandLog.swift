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

    func write(_ message: String, level: String = "INFO", context: String? = nil) {
        let seconds = started.duration(to: .now).components.seconds
        let time = String(format: "%04lld", seconds)
        let color = switch level {
        case "WARN": "33"
        case "ERRO": "31"
        default: "36"
        }
        var prefix = "\(level)[\(time)]"
        if usesColor {
            prefix = "\u{1B}[\(color)m\(prefix)\u{1B}[0m"
        }
        let body: String
        if let context {
            let padded = message.count < 44
                ? message + String(repeating: " ", count: 44 - message.count)
                : message
            let field = usesColor ? "\u{1B}[\(color)mcontext\u{1B}[0m=\(context)" : "context=\(context)"
            body = "\(padded) \(field)"
        } else {
            body = message
        }
        FileHandle.standardError.write(Data("\(prefix) \(body)\n".utf8))
    }
}
