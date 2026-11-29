import Darwin
import Foundation

enum CameraCommand {
    case status, connect, disconnect, profiles, profile(String), capture, setting(String, String)
    case preview(output: String, quality: PreviewQuality)

    enum PreviewQuality: String {
        case light, full

        var viewportDecoding: Int { self == .full ? 1 : 0 }
    }

    static let help = """
    Usage: cameractl <command> [arguments] [--json]

      status                      Show the app's current camera and settings state
      connect                     Connect to the camera
      disconnect                  Release the camera and pause automatic reconnect
      profile list                List profile names and IDs
      profile apply <name|id>      Apply a profile, or queue its camera settings
      set <setting> <value>       Set a supported shooting parameter
      preview --output <absolute-path> [--quality light|full]
                                  Save one freshly read Live View frame as JPEG
      capture                     Take one photo and wait for saving to finish
      -h, --help                  Show this help

    Set accepts mode (name or ID), iso, wb, ev, metering, zoom, flash,
    focusrange, and focus (distance in mm). Use status to discover valid values.
    Preview requires active Live View and does not fire the shutter.
    Full (default) keeps every decoded column. Light keeps every other column.
    Both export square-pixel 4:3 JPEGs by scaling vertically without adding detail.
    JPEG compression and the USB viewport read are the same in both modes.
    Commands return JSON. The camera application must be running.
    """

    init(arguments: [String]) throws {
        var args = arguments
        if args.last == "--json" { args.removeLast() }
        switch args.first {
        case "status" where args.count == 1: self = .status
        case "connect" where args.count == 1: self = .connect
        case "disconnect" where args.count == 1: self = .disconnect
        case "profile" where args == ["profile", "list"]: self = .profiles
        case "profile" where args.count == 3 && args[1] == "apply" && !args[2].isEmpty:
            self = .profile(args[2])
        case "set" where args.count == 3 &&
            ["mode", "iso", "wb", "ev", "metering", "zoom", "flash", "focusrange", "focus"].contains(args[1]):
            self = .setting(args[1], args[2])
        case "preview":
            var output: String?
            var quality: PreviewQuality?
            let usage = ControlError("usage", "Use cameractl preview --output <absolute-path> [--quality light|full].")
            var options = args.dropFirst().makeIterator()
            while let option = options.next() {
                guard let value = options.next() else { throw usage }
                switch option {
                case "--output" where output == nil && value.hasPrefix("/") && !value.utf8.contains(0):
                    output = value
                case "--quality" where quality == nil:
                    guard let parsed = PreviewQuality(rawValue: value) else { throw usage }
                    quality = parsed
                default: throw usage
                }
            }
            guard let output = output else { throw usage }
            self = .preview(output: output, quality: quality ?? .full)
        case "capture" where args.count == 1: self = .capture
        default: throw ControlError("usage", "Invalid command. Run cameractl -h.")
        }
    }
}

struct ControlError: LocalizedError {
    let code: String
    let message: String
    init(_ code: String, _ message: String) { self.code = code; self.message = message }
    var errorDescription: String? { message }
}

struct CameraCaptureOutcome {
    let files: [String]
    let cardFormats: [String]
    let warning: String?
}

enum CameraControlWire {
    static let version = 1
    static let directory = "/tmp/local-camera-control-\(getuid())"
    static let frameLimit = 65_536

    struct Request: Codable {
        var protocolVersion = CameraControlWire.version
        var arguments: [String]
    }

    static func response(result: [String: Any] = [:], error: ControlError? = nil) -> Data {
        var object: [String: Any] = ["protocolVersion": version, "ok": error == nil]
        if !result.isEmpty { object["result"] = result }
        if let error = error { object["error"] = ["code": error.code, "message": error.message] }
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]))
            ?? Data("{\"protocolVersion\":1,\"ok\":false,\"error\":{\"code\":\"encoding\",\"message\":\"Cannot encode response.\"}}".utf8)
    }

    static func validateDirectory(_ directory: String, create: Bool) throws {
        if create && mkdir(directory, 0o700) != 0 && errno != EEXIST { throw systemError("create control directory") }
        var info = stat()
        guard lstat(directory, &info) == 0 else {
            throw ControlError("app_unavailable", "Open the camera application and try again.")
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            throw ControlError("unsafe_endpoint", "The camera control directory must be private and owned by this user.")
        }
    }

    static func withAddress<T>(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) throws -> T {
        var address = sockaddr_un()
        let bytes = Array(path.utf8CString)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count <= capacity else { throw ControlError("socket_path", "Camera control socket path is too long.") }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes.map { UInt8(bitPattern: $0) }) }
        let length = socklen_t(address.sun_len)
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, length) }
        }
    }

    static func configure(_ fd: Int32, readTimeout: Int) {
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
        var timeout = timeval(tv_sec: readTimeout, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        timeout.tv_sec = 5
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    static func verifyPeer(_ fd: Int32) throws {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else {
            throw ControlError("unsafe_endpoint", "The camera control connection belongs to another user.")
        }
    }

    static func write(_ data: Data, to fd: Int32) throws {
        var line = data
        line.append(10)
        try line.withUnsafeBytes { bytes in
            var count = 0
            while count < bytes.count {
                let length = send(fd, bytes.baseAddress!.advanced(by: count), bytes.count - count, 0)
                if length < 0 && errno == EINTR { continue }
                guard length > 0 else { throw systemError("send request or response") }
                count += length
            }
        }
    }

    static func read(from fd: Int32) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count < frameLimit {
            let length = recv(fd, &buffer, buffer.count, 0)
            if length < 0 && errno == EINTR { continue }
            guard length > 0 else {
                if length == 0 { throw ControlError("transport", "The camera application closed the connection before replying.") }
                throw systemError("read request or response")
            }
            let chunk = buffer.prefix(length)
            if let newline = chunk.firstIndex(of: 10) {
                guard data.count + newline <= frameLimit else { break }
                data.append(contentsOf: chunk.prefix(upTo: newline))
                return data
            }
            data.append(contentsOf: chunk)
        }
        throw ControlError("frame_too_large", "Camera control message exceeds the size limit.")
    }

    static func exchange(_ request: Request, directory: String = directory) throws -> Data {
        try validateDirectory(directory, create: false)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw systemError("open socket") }
        defer { close(fd) }
        configure(fd, readTimeout: 240)
        let connected = try withAddress(directory + "/control.sock") { connect(fd, $0, $1) }
        guard connected == 0 else {
            throw ControlError("app_unavailable", "Open the camera application and try again.")
        }
        try verifyPeer(fd)
        do {
            try write(try JSONEncoder().encode(request), to: fd)
            return try read(from: fd)
        } catch {
            throw ControlError("transport", error.localizedDescription + " The outcome may be unknown. Check the application before repeating a command.")
        }
    }

    static func systemError(_ operation: String) -> ControlError {
        let description = String(cString: strerror(errno))
        return ControlError("transport", "Cannot \(operation): \(description).")
    }
}
