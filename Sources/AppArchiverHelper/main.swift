import AppArchiverCore
import Foundation

// App Archiver's privileged helper. launchd starts it as root when App Archiver connects, and it
// quits after a minute without connections.

signal(SIGPIPE, SIG_IGN)

final class Listener: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var connections = 0
    private var lastActivity = Date()

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: HelperProtocol.self)
        connection.exportedObject = HelperService(callerUID: connection.effectiveUserIdentifier)
        lock.withLock { connections += 1; lastActivity = Date() }
        connection.invalidationHandler = { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.connections -= 1; self.lastActivity = Date() }
        }
        connection.resume()
        return true
    }

    var isIdle: Bool {
        lock.withLock { connections <= 0 && Date().timeIntervalSince(lastActivity) > 60 }
    }
}

guard let team = HelperInfo.currentTeamIdentifier() else {
    // Without a developer signature there's no way to tell App Archiver from any other program.
    FileHandle.standardError.write("App Archiver's helper isn't signed with a developer team, so it won't accept connections.\n".data(using: .utf8)!)
    exit(1)
}

let delegate = Listener()
let listener = NSXPCListener(machServiceName: HelperInfo.machServiceName)
listener.setConnectionCodeSigningRequirement(HelperInfo.callerRequirement(team: team))
listener.delegate = delegate
listener.resume()

Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { _ in
    if delegate.isIdle { exit(0) }
}
RunLoop.main.run()
