import Converters
import FileSecurity
import Foundation
import Observability
import ServiceBridge

let identifier = Bundle.main.bundleIdentifier ?? ""
let appIdentifier = String(identifier.prefix(max(0, identifier.count - ".conversion".count)))
let storage = PrivateStorage()
let sink = SystemLogSink(subsystem: identifier)
let log = EventLog(sinks: [sink])

// Kept until the process ends, so another copy of the service does not remove files in use.
var claim: PrivateStorage.Claim?
do {
    let new = try storage.claim()
    claim = new
    if new.removed > 0 { log.emit(.staleFilesRemoved, .intake, fields: LogFields(recordCount: new.removed)) }
} catch {
    log.emit(.staleFilesFailed, .intake)
}

let limits = Limits()
let memoryTimer = MemoryGuard.start(maximumBytes: limits.serviceMemoryBytes) { exit(1) }
let requests = RequestHandler(storage: storage, limits: limits)
let host = ServiceHost(
    requirement: PeerRequirement.forPeer(identifier: appIdentifier) ?? "never",
    localSinks: [sink], onExit: { exit(0) }
) { try await requests.perform($0, $1, $2) }
let listener = NSXPCListener.service()
listener.delegate = host
listener.resume()
