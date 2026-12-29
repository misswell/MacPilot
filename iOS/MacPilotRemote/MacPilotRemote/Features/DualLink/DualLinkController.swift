import Combine
import Foundation
import MacPilotDualLink
import UIKit

@MainActor
protocol DualLinkTunnel: AnyObject {
    var runningPublisher: AnyPublisher<Bool, Never> { get }
    func start()
    func stop()
}

extension PhoneTunnel: DualLinkTunnel {
    var runningPublisher: AnyPublisher<Bool, Never> { $running.eraseToAnyPublisher() }
}

@MainActor
final class DualLinkController: ObservableObject {
    static let enabledKey = "dualLinkEnabled"
    @Published private(set) var enabled: Bool
    @Published private(set) var isActive = false
    @Published private(set) var tunnel: (any DualLinkTunnel)?
    private let defaults: UserDefaults
    private let makeTunnel: @MainActor () -> any DualLinkTunnel
    private let getIdleTimerDisabled: @MainActor () -> Bool
    private let setIdleTimerDisabled: @MainActor (Bool) -> Void
    private var runningObservation: AnyCancellable?
    private var previousIdleTimerDisabled: Bool?

    init(
        defaults: UserDefaults = .standard,
        makeTunnel: @escaping @MainActor () -> any DualLinkTunnel = { PhoneTunnel() },
        getIdleTimerDisabled: @escaping @MainActor () -> Bool = { UIApplication.shared.isIdleTimerDisabled },
        setIdleTimerDisabled: @escaping @MainActor (Bool) -> Void = { UIApplication.shared.isIdleTimerDisabled = $0 }
    ) {
        self.defaults = defaults
        self.makeTunnel = makeTunnel
        self.getIdleTimerDisabled = getIdleTimerDisabled
        self.setIdleTimerDisabled = setIdleTimerDisabled
        enabled = defaults.bool(forKey: Self.enabledKey)
        if enabled { createTunnel() }
    }

    private func createTunnel() {
        guard tunnel == nil else { return }
        let newTunnel = makeTunnel()
        tunnel = newTunnel
        runningObservation = newTunnel.runningPublisher.sink { [weak self] running in
            self?.runningChanged(running)
        }
    }

    private func runningChanged(_ running: Bool) {
        if running, enabled, isActive {
            guard previousIdleTimerDisabled == nil else { return }
            previousIdleTimerDisabled = getIdleTimerDisabled()
            setIdleTimerDisabled(true)
        } else if let previous = previousIdleTimerDisabled {
            previousIdleTimerDisabled = nil
            setIdleTimerDisabled(previous)
        }
    }

    func setEnabled(_ value: Bool) {
        guard value != enabled else { return }
        enabled = value
        defaults.set(value, forKey: Self.enabledKey)
        if value {
            createTunnel()
        } else {
            tunnel?.stop()
            runningChanged(false)
            runningObservation = nil
            tunnel = nil
        }
    }

    func applicationStateChanged(isActive: Bool) {
        self.isActive = isActive
        if !isActive {
            tunnel?.stop()
            runningChanged(false)
        }
    }

    func start() {
        guard enabled, isActive else { return }
        tunnel?.start()
    }

    func stop() {
        tunnel?.stop()
        runningChanged(false)
    }
}
