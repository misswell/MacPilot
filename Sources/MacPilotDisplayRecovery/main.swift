import AppKit
import Foundation
import MacPilotDisplayControlCore

/// XPC callbacks run independently of the command-line entry thread. Keep the
/// result and error/late-reply race behind one lock, not a captured local var.
private final class DisplayRestoreCLIResult: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var completed = false
    private var response: DisplayControlResponse?

    func finish(_ response: DisplayControlResponse?) {
        lock.lock()
        guard !completed else { lock.unlock(); return }
        completed = true
        self.response = response
        lock.unlock()
        semaphore.signal()
    }

    func wait(until deadline: DispatchTime) -> DisplayControlResponse? {
        guard semaphore.wait(timeout: deadline) == .success else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return response
    }
}

private func restoreFromCommandLine() -> Bool {
    let connection = NSXPCConnection(machServiceName: DisplayRecoveryService.serviceName, options: [])
    connection.remoteObjectInterface = NSXPCInterface(with: DisplayRecoveryXPC.self)
    connection.resume()
    defer { connection.invalidate() }
    let deadline = DispatchTime.now() + 30
    var command = DisplayControlCommand.restore
    while DispatchTime.now() < deadline {
        let result = DisplayRestoreCLIResult()
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in result.finish(nil) }) as? DisplayRecoveryXPC,
              let data = try? JSONEncoder.displayControlEncoder.encode(DisplayControlRequest(command: command))
        else { return false }
        proxy.execute(data) { payload in
            result.finish(try? JSONDecoder.displayControlDecoder.decode(DisplayControlResponse.self, from: payload))
        }
        guard let response = result.wait(until: deadline) else { return false }
        if response.isRestorationComplete { return true }
        // Let the helper verify the restored layout on its next tick. Never
        // replay the release against a control session that started later.
        guard [.recovering, .recoveryRequired, .managing].contains(response.state) else { return false }
        command = .status
        Thread.sleep(forTimeInterval: 0.25)
    }
    return false
}

if CommandLine.arguments.dropFirst().contains("--restore") {
    exit(restoreFromCommandLine() ? 0 : 1)
}

DisplayRecoveryAgent.shared.run()
