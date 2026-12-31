import AppKit
import ApplicationServices
import CoreLocation
import Carbon.HIToolbox
import Carbon.OpenScripting
import EventKit
import SwiftUI
import UserNotifications

/// The license card always lives in Settings → About, so activation and
/// deactivation use the same shared state whether the product is available or
/// restricted after a trial expires.
struct LicenseManagementView: View {
    @ObservedObject var service: LicenseService
    @ObservedObject private var grace = LicenseBlockGraceStatus.shared

    @State private var licenseKey = ""
    @State private var email = ""
    @State private var isWorking = false
    @State private var errorMessage: String?
    /// The last error asked the user to contact support (an email mismatch,
    /// an unconfirmed activation, a seat limit), so the link sits right under it.
    @State private var errorSuggestsSupport = false
    @State private var confirmingDeactivation = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: statusSymbol)
                    .font(.title2)
                    .foregroundStyle(statusColor)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(statusTitle)
                            .font(.headline)
                        if service.state.shouldRestrictSettingsToAbout {
                            Text(L("license.settings.locked"))
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text(statusBody)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if grace.isActive {
                noticeText(L("license.grace.body", Int64(grace.runningWork), Int64(grace.minutesRemaining)))
            } else if grace.stoppedAtDeadline > 0, !service.state.allowsProductServices {
                noticeText(L("license.grace.stopped", Int64(grace.stoppedAtDeadline)))
            }

            switch service.state {
            case .checking:
                ProgressView(L("license.checking"))
                    .controlSize(.small)
            case .licensed:
                // Which key this Mac holds, read from the Keychain only (no
                // request). The purchase email is checked at activation but
                // not stored, so there is none to show here.
                if let maskedKey = service.maskedLicenseKey {
                    HStack(spacing: 6) {
                        Text(L("license.activeKey"))
                            .foregroundStyle(.secondary)
                        Text(maskedKey)
                            .monospaced()
                            .textSelection(.enabled)
                            .accessibilityLabel(L("license.activeKey.a11y", String(maskedKey.suffix(4))))
                    }
                    .font(.footnote)
                }
                if service.hasActivatedLicense {
                    Button(isWorking ? L("license.deactivating") : L("license.deactivate"),
                           role: .destructive) {
                        confirmingDeactivation = true
                    }
                    .disabled(isWorking)
                    // Deactivating after the trial has run out locks the app on
                    // this Mac at once, so the confirmation says so first.
                    .confirmationDialog(L("license.deactivate.confirm.title"),
                                        isPresented: $confirmingDeactivation) {
                        Button(L("license.deactivate.confirm.action"), role: .destructive) {
                            deactivate()
                        }
                    } message: {
                        Text(service.trialHasEnded
                             ? L("license.deactivate.confirm.locked")
                             : L("license.deactivate.confirm.trial"))
                    }
                }
            case .trial, .blocked:
                if service.canRestoreTrialAfterClockError {
                    clockRecovery
                }
                activationControls
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("License error: \(errorMessage)")
                if errorSuggestsSupport, let support = supportURL {
                    Button(L("license.support"), systemImage: "envelope") {
                        NSWorkspace.shared.open(support)
                    }
                    .buttonStyle(.link)
                    .font(.footnote)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 14)
                .fill(.white.opacity(0.045))
                .overlay {
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(.white.opacity(0.08), lineWidth: 0.5)
                }
        }
    }

    @ViewBuilder
    private var activationControls: some View {
        if case .blocked(reason: .configurationUnavailable) = service.state {
            EmptyView()
        } else if case .blocked(reason: .secureStorageUnavailable) = service.state {
            EmptyView()
        } else {
            HStack {
                if let checkoutURL = service.beginCheckout() {
                    Button(L("license.buy"), systemImage: "cart") {
                        NSWorkspace.shared.open(checkoutURL)
                    }
                    .buttonStyle(.borderedProminent)
                }

                if isWorking {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(L("license.activating"))
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text(L("license.key"))
                    .font(.subheadline)
                    .bold()
                SecureField(L("license.key.placeholder"), text: $licenseKey)
                    .textFieldStyle(.roundedBorder)
                Text(L("license.email"))
                    .font(.subheadline)
                    .bold()
                TextField(L("license.email.placeholder"), text: $email)
                    .textFieldStyle(.roundedBorder)
                    .textContentType(.emailAddress)
                    .onSubmit { activate() }
                Button(isWorking ? L("license.activating") : L("license.activate"),
                       systemImage: "key") {
                    activate()
                }
                .disabled(isWorking || licenseKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                          || email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private func noticeText(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// LIC-08: shown only while the trial is blocked, the clock now reads a
    /// time inside the trial, and the one-time recovery is unused.
    private var clockRecovery: some View {
        VStack(alignment: .leading, spacing: 6) {
            noticeText(L("license.clock.body"))
            Button(L("license.clock.restore"), systemImage: "clock.arrow.circlepath") {
                errorMessage = nil
                service.restoreTrialAfterClockError()
            }
        }
    }

    /// The feedback address from the bundled About content, with a subject so
    /// a license request is easy to spot. Nil when the build carries none.
    private var supportURL: URL? {
        let feedback = AboutContentConfiguration.bundled().feedbackURL
        guard feedback.lowercased().hasPrefix("mailto:") else { return URL(string: feedback) }
        let separator = feedback.contains("?") ? "&" : "?"
        return URL(string: feedback + separator + "subject=NotchFlow%20license")
    }

    private var statusSymbol: String {
        switch service.state {
        case .checking: "clock"
        case .trial: "hourglass"
        case .licensed: "checkmark.seal.fill"
        case .blocked: "lock.fill"
        }
    }

    private var statusColor: Color {
        switch service.state {
        case .licensed: .green
        case .blocked: .orange
        case .checking, .trial: .secondary
        }
    }

    private var statusTitle: String {
        switch service.state {
        case .checking: L("license.title")
        case .trial: L("license.trial")
        case .licensed: L("license.licensed")
        case .blocked(reason: .trialExpired): L("license.blocked.title")
        case .blocked: L("license.title")
        }
    }

    private var statusBody: String {
        switch service.state {
        case .checking: L("license.checking")
        case .trial(let remaining): remaining == 1
            ? L("license.trial.remaining.one")
            : L("license.trial.remaining", Int64(remaining))
        case .licensed: L("license.licensed.body")
        case .blocked(reason: .licenseInvalid): L("license.invalid.body")
        case .blocked(reason: .configurationUnavailable): L("license.configuration.body")
        case .blocked(reason: .secureStorageUnavailable): L("license.storage.body")
        case .blocked: L("license.blocked.body")
        }
    }

    private func activate() {
        guard !isWorking else { return }
        isWorking = true
        errorMessage = nil
        errorSuggestsSupport = false
        Task {
            defer { isWorking = false }
            do {
                try await service.activate(key: licenseKey, email: email)
                licenseKey = ""
            } catch {
                errorMessage = error.localizedDescription
                errorSuggestsSupport = (error as? LicenseServiceError)?.suggestsSupport ?? false
            }
        }
    }

    private func deactivate() {
        guard !isWorking else { return }
        isWorking = true
        errorMessage = nil
        errorSuggestsSupport = false
        Task {
            defer { isWorking = false }
            do {
                try await service.deactivateCurrentMac()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
