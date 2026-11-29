import Darwin
import Foundation

@main struct CameraCLI {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.isEmpty || args.first == "-h" || args.first == "--help" {
            print(CameraCommand.help)
            return
        }
        let exitCode: Int32
        do {
            _ = try CameraCommand(arguments: args)
            let response = try CameraControlWire.exchange(.init(arguments: args))
            let object = try JSONSerialization.jsonObject(with: response) as? [String: Any]
            guard object?["protocolVersion"] as? Int == CameraControlWire.version, let ok = object?["ok"] as? Bool else {
                throw ControlError("protocol", "Invalid or incompatible control response. Check the app before retrying.")
            }
            output(response)
            exitCode = ok ? 0 : 1
        } catch {
            let failure = (error as? ControlError) ?? ControlError("protocol", error.localizedDescription)
            output(CameraControlWire.response(error: failure))
            exitCode = failure.code == "usage" ? 2 : 3
        }
        exit(exitCode)
    }

    static func output(_ data: Data) {
        FileHandle.standardOutput.write(data + Data([10]))
    }
}
