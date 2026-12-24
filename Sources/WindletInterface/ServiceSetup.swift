import Foundation
import ServiceManagement
import WindletCore
import WindletXPC

/// Whether macOS runs the fan service, and the ways a person can change that.
///
/// Nothing here happens by itself. Every method is called from a button.
@MainActor
protocol ServiceSetup: AnyObject {
    var state: ServiceSetupState { get }
    func register() throws
    func unregister() async throws
    func openSystemSettings()
}

enum ServiceSetupState: Hashable, Sendable {
    /// This build has no fan service it could set up.
    case notOffered
    case notRegistered
    /// Registered, but an administrator has to allow it in System Settings.
    case awaitingApproval
    case enabled
}

/// For the simulation and for builds that cannot control fans.
@MainActor
final class NoServiceSetup: ServiceSetup {
    struct NotOffered: Error {}

    let state = ServiceSetupState.notOffered
    func register() throws { throw NotOffered() }
    func unregister() async throws { throw NotOffered() }
    func openSystemSettings() {}
}

/// The real thing. macOS asks for an administrator; Windlet never sees a password.
@MainActor
final class SystemServiceSetup: ServiceSetup {
    private let service: SMAppService

    /// Nil unless this app is signed by a developer team and was built to control fans.
    init?() {
        guard BuildProfile.current != .development,
              let identity = CodeIdentity.current(), identity.team != nil,
              let names = ServiceIdentifiers(program: .app, signedAs: identity.identifier)
        else { return nil }
        service = SMAppService.daemon(plistName: names.propertyList)
    }

    var state: ServiceSetupState {
        switch service.status {
        case .enabled: .enabled
        case .requiresApproval: .awaitingApproval
        case .notRegistered, .notFound: .notRegistered
        @unknown default: .notRegistered
        }
    }

    func register() throws {
        do {
            try service.register()
        } catch {
            // Registering reports an error while approval is missing, which is the expected outcome.
            if service.status != .requiresApproval { throw error }
        }
    }

    func unregister() async throws { try await service.unregister() }
    func openSystemSettings() { SMAppService.openSystemSettingsLoginItems() }
}

/// Opening the app at login. It opens like any other time: with macOS in charge of the fans.
@MainActor
protocol LoginItem: AnyObject {
    /// Nil when this copy cannot be opened at login, for instance outside an app bundle.
    var isEnabled: Bool? { get }
    func setEnabled(_ isEnabled: Bool) throws
}

@MainActor
final class NoLoginItem: LoginItem {
    let isEnabled: Bool? = nil
    func setEnabled(_ isEnabled: Bool) throws {}
}

@MainActor
final class SystemLoginItem: LoginItem {
    var isEnabled: Bool? {
        Bundle.main.bundleURL.pathExtension == "app" ? SMAppService.mainApp.status == .enabled : nil
    }

    func setEnabled(_ isEnabled: Bool) throws {
        if isEnabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
    }
}
