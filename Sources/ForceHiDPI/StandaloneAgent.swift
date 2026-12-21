import Foundation

/// Only the standalone tool needs a LaunchAgent. Never adopt the ambiguous
/// com.force-hidpi job, which can belong to the original application.
enum StandaloneAgent {
    static let label = "com.amar.forcehidpi-multi.agent"

    static func owns(_ url: URL, label: String = label) -> Bool {
        guard url.lastPathComponent == label + ".plist",
              (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == false,
              let data = try? Data(contentsOf: url),
              let job = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              job["Label"] as? String == label,
              let args = job["ProgramArguments"] as? [String], let path = args.first,
              path.hasPrefix("/"), job["Program"] == nil else { return false }
        return URL(fileURLWithPath: path).lastPathComponent == "force-hidpi-multi" ||
            path == Bundle.main.executableURL?.resolvingSymlinksInPath().path
    }

    // bootout can terminate this process. Disable next login before sending it.
    static func disable(_ url: URL, label: String = label, completion: @escaping (Bool) -> Void) throws {
        guard owns(url, label: label) else { throw CocoaError(.fileWriteNoPermission) }
        try FileManager.default.removeItem(at: url)
        let job = "gui/\(getuid())/\(label)"
        DispatchQueue.global(qos: .utility).async {
            func run(_ operation: String) -> Int32? {
                let task = Process()
                task.executableURL = URL(fileURLWithPath: "/bin/launchctl")
                task.arguments = [operation, job]
                task.standardOutput = FileHandle.nullDevice
                task.standardError = FileHandle.nullDevice
                do { try task.run() } catch { return nil }
                task.waitUntilExit()
                return task.terminationReason == .exit ? task.terminationStatus : nil
            }
            let result = run("bootout")
            // EIO alone is ambiguous. Check the exact service after a failure.
            let unloaded = result == 0 || result == ESRCH || run("print") == ESRCH
            DispatchQueue.main.async { completion(unloaded) }
        }
    }
}
