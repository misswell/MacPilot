import CoreBluetooth
import Foundation
import MacPilotRemoteProtocol
import MacPilotRemoteTransport
import Network

/// Publishes `_macpilot._tcp` over Bonjour and accepts the iPhone connections.
///
/// The listener prefers the fixed port 43847 and falls back to a dynamic port,
/// always advertising the real value through Bonjour so the iPhone never needs
/// an IP address or a port.
///
/// A BLE central runs alongside it as a second, network-independent link.
@MainActor
final class RemoteControlServer: ObservableObject, RemoteConnectionHost, ManagedFeature {
    let identifier = "remoteControl"
    enum Status: Equatable {
        case stopped
        case starting
        case running(port: UInt16)
        case failed(String)

        var isRunning: Bool {
            if case .running = self { return true }
            return false
        }

        var port: UInt16? {
            if case let .running(port) = self { return port }
            return nil
        }
    }

    @Published private(set) var status: Status = .stopped
    @Published private(set) var connectedDeviceNames: [String] = []
    @Published private(set) var lastError: String?
    @Published private(set) var bonjourStatus: RemoteBonjourStatus = .stopped
    /// The account whose Local Network privacy decision applies. It can differ
    /// from the account running MacPilot after a fast user switch.
    @Published private(set) var localNetworkConsoleUser: String?
    var onLocalNetworkPermissionDenied: (@MainActor () -> Void)?
    var onLocalNetworkAvailable: (@MainActor () -> Void)?

    let deviceStore: RemoteDeviceStore
    let pairingManager: RemotePairingManager
    let screenControl: MacScreenControlService
    /// The trackpad's injection pipeline. One coordinator serves every
    /// connection; sessions are armed per connection.
    let inputCoordinator: RemoteInputCoordinator
    /// Dock groups, when the app wires them in. Advertised as a capability and
    /// handed to every connection's router.
    let dockGroups: (any RemoteDockGroupsHosting)?
    /// Native Sidecar, when the app wires it in and this machine supports it.
    /// Shared by every connection, so one phone's session is visible to another.
    let sidecar: (any RemoteSidecarHosting)?

    /// Raised when a pairing code becomes visible so the app can show it.
    var onPairingCodePresented: (@MainActor (String, String) -> Void)?

    /// Raised after the server starts or stops so the app can re-evaluate the
    /// shared screen-state observation (the remote unlock path needs it).
    var onRunningStateChanged: (@MainActor () -> Void)?
    var isBLEIdentityLearningEnabled: (@MainActor (String, String) -> Bool)?
    var onAuthenticatedBLEIdentity: (@MainActor (String, String, UUID) -> Void)?

    private var listener: NWListener?
    private var connections: [UUID: RemoteConnection] = [:]
    private var blePeripheralIDs: [UUID: UUID] = [:]
    private(set) var isUsingDynamicPort = false
    /// Whether the lazy BLE central was ever started, so `stop()` never
    /// instantiates a CoreBluetooth central just to shut it down.
    private var bleCentralStarted = false
    private let logHandler: (String) -> Void
    private let bonjourPublisher: RemoteBonjourPublisher

    /// Second link, for when there is no usable network between the two
    /// machines. Deliberately independent of the Bonjour listener: it starts
    /// even when the listener fails, and it needs no port.
    ///
    /// The Mac is the central here — the phone advertises and this side connects
    /// — because that is the only BLE direction these two devices establish
    /// reliably. The phone stays silent unless it has lost the network, so this
    /// never connects speculatively.
    private lazy var bleCentral: RemoteBLECentral = {
        let central = RemoteBLECentral()
        central.onLog = { [weak self] message in self?.log(message) }
        central.onChannel = { [weak self] channel, peripheralID in
            self?.accept(channel: channel, peripheralID: peripheralID)
        }
        // A token read over GATT proves this phone published the claim the
        // authenticated client registered. It carries the same weight as the
        // old L2CAP proof for alias learning, without opening a channel.
        central.onIdentityClaim = { [weak self] peripheralID, clientID, fingerprint in
            self?.onAuthenticatedBLEIdentity?(clientID, fingerprint, peripheralID)
        }
        return central
    }()

    init(
        deviceStore: RemoteDeviceStore,
        screenControl: MacScreenControlService,
        pairingManager: RemotePairingManager? = nil,
        dockGroups: (any RemoteDockGroupsHosting)? = nil,
        sidecar: (any RemoteSidecarHosting)? = nil,
        bonjourPublisher: RemoteBonjourPublisher = RemoteBonjourPublisher(),
        log: @escaping (String) -> Void = { remoteControlLog($0) }
    ) {
        self.deviceStore = deviceStore
        self.screenControl = screenControl
        self.dockGroups = dockGroups
        self.sidecar = sidecar
        self.logHandler = log
        self.bonjourPublisher = bonjourPublisher
        self.inputCoordinator = RemoteInputCoordinator(log: log)
        self.pairingManager = pairingManager ?? RemotePairingManager(log: log)
        self.pairingManager.onCodePresented = { [weak self] code, name in
            self?.onPairingCodePresented?(code, name)
        }
        bonjourPublisher.onStatusChanged = { [weak self] status in
            guard let self else { return }
            self.bonjourStatus = status
            self.log("Bonjour registration status=\(status)")
            if status == .permissionDenied {
                self.localNetworkConsoleUser = LocalNetworkSessionDiagnosis.consoleUserName()
                let processUser = LocalNetworkSessionDiagnosis.processUserName()
                let consoleUser = self.localNetworkConsoleUser ?? "none"
                let mismatch = LocalNetworkSessionDiagnosis.otherConsoleUser(
                    consoleUser: self.localNetworkConsoleUser,
                    processUser: processUser
                ) != nil
                self.log("Local network policy consoleUser=\(consoleUser) processUser=\(processUser) consoleMismatch=\(mismatch)")
                self.onLocalNetworkPermissionDenied?()
            } else {
                self.localNetworkConsoleUser = nil
                if status == .available { self.onLocalNetworkAvailable?() }
            }
        }
    }

    private func log(_ message: @autoclosure () -> String) {
        let text = message()
        logHandler(text)
    }

    var isRunning: Bool { listener != nil || bleCentralStarted }

    // MARK: - Lifecycle

    func start() {
        guard listener == nil else { return }
        status = .starting
        lastError = nil
        _ = deviceStore.ensureDeviceIdentity()

        // Keepalive only catches a peer whose device vanished — the other end's
        // kernel answers probes even when its app is frozen. The application
        // heartbeat in `RemoteConnection` covers that case.
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 30
        tcpOptions.keepaliveCount = 3
        tcpOptions.keepaliveInterval = 5

        let parameters = NWParameters(tls: nil, tcp: tcpOptions)
        parameters.includePeerToPeer = true
        parameters.allowLocalEndpointReuse = true

        do {
            let port = NWEndpoint.Port(rawValue: RemoteProtocolVersion.preferredPort)
            let listener = try makeListener(parameters: parameters, port: port)
            configure(listener, dynamic: false)
            listener.start(queue: RemoteConnection.queue)
        } catch {
            log("listener creation failed error=\(error.localizedDescription); retrying on a dynamic port")
            startWithDynamicPort(parameters: parameters)
        }

        bleCentral.start()
        bleCentralStarted = true
        onRunningStateChanged?()
    }

    func stop() {
        bonjourPublisher.stop()
        listener?.stateUpdateHandler = nil
        listener?.cancel()
        listener = nil
        if bleCentralStarted {
            bleCentral.stop()
            bleCentralStarted = false
        }
        for connection in connections.values {
            connection.close()
        }
        connections.removeAll()
        blePeripheralIDs.removeAll()
        connectedDeviceNames = []
        pairingManager.closeWindow()
        status = .stopped
        log("server stopped")
        onRunningStateChanged?()
    }

    /// Restarts the listener, e.g. after the advertised name changed.
    func restart() {
        stop()
        if deviceStore.settings.isEnabled { start() }
    }

    private func startWithDynamicPort(parameters: NWParameters) {
        do {
            let listener = try makeListener(parameters: parameters, port: nil)
            configure(listener, dynamic: true)
            listener.start(queue: RemoteConnection.queue)
        } catch {
            status = .failed(error.localizedDescription)
            lastError = error.localizedDescription
            log("listener failed error=\(error.localizedDescription)")
        }
    }

    private func makeListener(parameters: NWParameters, port: NWEndpoint.Port?) throws -> NWListener {
        let listener: NWListener
        if let port {
            listener = try NWListener(using: parameters, on: port)
        } else {
            listener = try NWListener(using: parameters)
        }
        // Register separately: NWListener's ready state only confirms the socket,
        // and its internal advertiser can silently fail with PolicyDenied.
        return listener
    }

    func owns(_ candidate: NWListener) -> Bool { listener === candidate }

    func configure(_ listener: NWListener, dynamic: Bool) {
        self.listener = listener
        isUsingDynamicPort = dynamic
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            Task { @MainActor [weak listener] in
                guard let self, let listener, self.owns(listener) else { return }
                self.handleListenerState(state)
            }
        }
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            Task { @MainActor [weak listener] in
                guard let self, let listener, self.owns(listener) else {
                    connection.cancel()
                    return
                }
                self.accept(connection)
            }
        }
    }

    // Internal so tests exercise the real listener -> advertiser -> UI path
    // without opening sockets, starting Bluetooth, or controlling the screen.
    func handleListenerState(_ state: NWListener.State) {
        switch state {
        case .ready:
            let port = listener?.port?.rawValue ?? 0
            status = .running(port: port)
            let info = RemoteServiceInfo(
                deviceID: deviceStore.deviceID,
                name: deviceStore.deviceName,
                version: AppVersionInfo.current().version.description,
                capabilities: Set(advertisedCapabilities + [.remoteDesktop])
            )
            bonjourPublisher.start(name: Self.bonjourName(from: info.name), port: port, txtRecord: info.txtRecord())
            log("server listening port=\(port) name=\(deviceStore.deviceName); awaiting Bonjour registration")
        case .failed(let error):
            if case let .posix(code) = error, code == .EADDRINUSE, !isUsingDynamicPort {
                log("preferred port in use; falling back to a dynamic port")
                listener?.stateUpdateHandler = nil
                listener?.cancel()
                listener = nil
                let tcpOptions = NWProtocolTCP.Options()
                tcpOptions.noDelay = true
                let parameters = NWParameters(tls: nil, tcp: tcpOptions)
                parameters.includePeerToPeer = true
                parameters.allowLocalEndpointReuse = true
                startWithDynamicPort(parameters: parameters)
                return
            }
            status = .failed(error.localizedDescription)
            bonjourPublisher.stop()
            lastError = error.localizedDescription
            log("listener failed error=\(error.localizedDescription)")
        case .cancelled:
            if status.isRunning { status = .stopped }
        default:
            break
        }
    }

    /// Unauthenticated peers may open connections until the pairing window
    /// closes, so the count is capped rather than growing with whatever the
    /// local network sends.
    private let maximumConcurrentConnections = 8

    private func accept(_ connection: NWConnection) {
        guard connections.count < maximumConcurrentConnections else {
            log("refusing connection; \(connections.count) already active")
            connection.cancel()
            return
        }
        let remote = RemoteConnection(connection: connection, host: self)
        connections[remote.id] = remote
        remote.start()
        log("incoming connection accepted active=\(connections.count)")
    }

    /// A BLE client arrives as an already open L2CAP channel. Everything above
    /// the transport is the same code the TCP clients run.
    private func accept(channel: CBL2CAPChannel, peripheralID: UUID) {
        guard connections.count < maximumConcurrentConnections else {
            log("refusing BLE connection; \(connections.count) already active")
            channel.inputStream.close()
            channel.outputStream.close()
            return
        }
        let transport = L2CAPStreamTransport(channel: channel)
        let traceID = UUID().uuidString.prefix(8)
        transport.onDiagnostic = { [weak self] message in self?.log("BLE [\(traceID)] \(message)") }
        let remote = RemoteConnection(transport: transport, host: self)
        connections[remote.id] = remote
        blePeripheralIDs[remote.id] = peripheralID
        remote.start()
        log("incoming BLE connection accepted active=\(connections.count)")
    }

    // MARK: - Bonjour name

    /// Bonjour service names are limited to 63 bytes; trim long Mac names.
    private static func bonjourName(from raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = trimmed.isEmpty ? "MacPilot" : trimmed
        guard name.utf8.count > 63 else { return name }
        var result = ""
        for character in name {
            if (result + String(character)).utf8.count > 60 { break }
            result.append(character)
        }
        return result.isEmpty ? "MacPilot" : result
    }

    // MARK: - RemoteConnectionHost

    var dockGroupsHosting: (any RemoteDockGroupsHosting)? { dockGroups }

    var sidecarHosting: (any RemoteSidecarHosting)? { sidecar }

    func supportsBLEIdentityLearning(clientID: String) -> Bool {
        guard let fingerprint = deviceStore.pairedIdentityFingerprints[clientID] else { return false }
        return isBLEIdentityLearningEnabled?(clientID, fingerprint) ?? false
    }

    func remoteConnection(
        _ connection: RemoteConnection,
        didClaimBLEIdentity claim: RemoteBLEIdentityClaim,
        clientID: String,
        keyFingerprint: String
    ) -> Bool {
        guard bleCentralStarted,
              supportsBLEIdentityLearning(clientID: clientID),
              deviceStore.pairedIdentityFingerprints[clientID] == keyFingerprint else {
            log("BLE identity claim refused reason=notBound")
            return false
        }
        bleCentral.expectIdentityClaim(
            token: claim.token,
            validity: claim.validity,
            clientID: clientID,
            keyFingerprint: keyFingerprint
        )
        return true
    }

    func remoteConnection(
        _ connection: RemoteConnection,
        didAuthenticate clientID: String,
        name: String,
        address: String?
    ) {
        deviceStore.markConnected(clientID: clientID, address: address)
        if let peripheralID = blePeripheralIDs[connection.id],
           let fingerprint = connection.authenticatedPairingKeyFingerprint,
           deviceStore.pairedIdentityFingerprints[clientID] == fingerprint {
            onAuthenticatedBLEIdentity?(clientID, fingerprint, peripheralID)
        }
        // The phone opens its bounded identity probe immediately after this
        // network authentication. Align the Mac's discovery attempt with it
        // instead of waiting out a backoff earned while nobody advertised.
        if bleCentralStarted, supportsBLEIdentityLearning(clientID: clientID) {
            bleCentral.armForIdentityProbe()
        }
        refreshConnectedNames()
    }

    func remoteConnectionDidClose(_ connection: RemoteConnection) {
        connections.removeValue(forKey: connection.id)
        blePeripheralIDs.removeValue(forKey: connection.id)
        pairingManager.cancel(connectionID: connection.id)
        refreshConnectedNames()
        log("connection closed active=\(connections.count)")
    }

    func remoteLog(_ message: String) {
        log(message)
    }

    private func refreshConnectedNames() {
        connectedDeviceNames = connections.values
            .filter(\.isAuthenticated)
            .compactMap(\.authenticatedClientName)
    }
}
