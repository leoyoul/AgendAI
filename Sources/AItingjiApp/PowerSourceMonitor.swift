import Foundation
import IOKit.ps
import Observation

@MainActor
@Observable
final class PowerSourceMonitor {
    private(set) var isOnBattery: Bool
    @ObservationIgnored private var notificationSource: CFRunLoopSource?

    init() {
        isOnBattery = Self.readBatteryState()
        notificationSource = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            MainActor.assumeIsolated {
                Unmanaged<PowerSourceMonitor>.fromOpaque(context).takeUnretainedValue().refresh()
            }
        }, Unmanaged.passUnretained(self).toOpaque())?.takeRetainedValue()
        if let notificationSource {
            CFRunLoopAddSource(CFRunLoopGetMain(), notificationSource, .commonModes)
        }
    }

    isolated deinit {
        if let notificationSource { CFRunLoopSourceInvalidate(notificationSource) }
    }

    private func refresh() { isOnBattery = Self.readBatteryState() }

    private static func readBatteryState() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return false }
        return type as String == kIOPSBatteryPowerValue
    }

    nonisolated static func requiresConfirmation(onBattery: Bool, warningEnabled: Bool) -> Bool {
        onBattery && warningEnabled
    }
}

enum LocalAIEndpoint {
    static func isLocal(_ address: String) -> Bool {
        guard let url = URL(string: address) else { return false }
        if url.scheme == "mock" { return true }
        guard let scheme = url.scheme, ["http", "https"].contains(scheme),
              let host = url.host()?.lowercased() else { return false }
        return ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)
    }
}

enum PendingLocalAIStage: String, CaseIterable, Identifiable {
    case transcription
    case organization

    var id: Self { self }
    var action: String {
        switch self {
        case .transcription: "转写"
        case .organization: "整理"
        }
    }
}
