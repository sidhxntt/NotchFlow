import Combine
import CryptoKit
import Foundation
import IOKit

public enum LicenseBlockedReason: String, Equatable, Sendable {
    case trialExpired
    case licenseInvalid
    case configurationUnavailable
    case secureStorageUnavailable
    case activationRequired
}

public enum LicenseState: Equatable, Sendable {
    case checking
    case trial(remaining: Int)
    case licensed
    case blocked(reason: LicenseBlockedReason)

    public var allowsProductServices: Bool {
        switch self {
        case .trial, .licensed: true
        case .checking, .blocked: false
        }
    }

    /// Only a resolved denial should take focus and show the restricted Settings
    /// surface. Startup begins in `.checking`; presenting UI for that transient
    /// state caused the old license window to flash on every launch.
    public var shouldPresentRestrictedSettings: Bool {
        if case .blocked = self { return true }
        return false
    }

    /// The trial is the full app, Settings included: a trial user has to be
    /// able to add a key, grant permissions and set the app up to judge it. Only
    /// an expired trial or an invalid license narrows Settings to About, where
    /// the license card and updates live.
    public var shouldRestrictSettingsToAbout: Bool {
        if case .blocked = self { return true }
        return false
    }

    /// The menu uses this to offer a quiet, non-interactive trial reminder
    /// without implying that checking, licensed, or blocked states still have
    /// usable trial time.
    public var trialDaysRemaining: Int? {
        if case .trial(let remaining) = self { return remaining }
        return nil
    }

    /// Async product work may start or commit an effect only while its task is
    /// still live and the entitlement still permits product use. Callers check
    /// this on both sides of suspension points so an expiry cannot race a write.
    public func allowsAsyncProductEffect(isCancelled: Bool) -> Bool {
        !isCancelled && allowsProductServices
    }
}

/// The complete teardown that must run whenever the entitlement stops allowing
/// product use. Keeping the required outcomes together prevents a lifecycle
/// caller from closing the visible panel while accidentally leaving detached
/// work or another entry point alive.
@MainActor
public struct ProductRuntimeSuspension {
    private let cancelModelWork: () -> Void
    private let cancelAgentWork: () -> Void
    private let closeProductWindows: () -> Void
    private let removeProductEntryPoints: () -> Void
    private let presentRestrictedSettings: () -> Void

    public init(
        cancelModelWork: @escaping () -> Void,
        cancelAgentWork: @escaping () -> Void,
        closeProductWindows: @escaping () -> Void,
        removeProductEntryPoints: @escaping () -> Void,
        presentRestrictedSettings: @escaping () -> Void
    ) {
        self.cancelModelWork = cancelModelWork
        self.cancelAgentWork = cancelAgentWork
        self.closeProductWindows = closeProductWindows
        self.removeProductEntryPoints = removeProductEntryPoints
        self.presentRestrictedSettings = presentRestrictedSettings
    }

    public func execute() {
        cancelModelWork()
        cancelAgentWork()
        closeProductWindows()
        removeProductEntryPoints()
        presentRestrictedSettings()
    }
}

/// What happens to work that is already running when the entitlement ends in a
/// live session (the trial runs out, or Dodo refuses the key). Nothing new may
/// start from that moment, but an agent round that is half way through editing
/// a repository, or an answer that is half written, is allowed to finish: killing
/// it would leave the user's files half edited. The grace is bounded, so an
/// expired trial cannot keep a long agent run going indefinitely.
public struct LicenseBlockGrace: Equatable, Sendable {
    /// The longest a running round may continue after the block.
    public static let limit: TimeInterval = 10 * 60

    public enum Step: Equatable, Sendable {
        /// Work is still running and the deadline has not passed.
        case keepWaiting
        /// Every round finished on its own; tear down without stopping anything.
        case finished
        /// The deadline passed; whatever still runs is stopped now.
        case deadlineReached
    }

    public let startedAt: Date
    public var deadline: Date { startedAt.addingTimeInterval(Self.limit) }

    public init(startedAt: Date) {
        self.startedAt = startedAt
    }

    public func step(runningWork: Int, now: Date) -> Step {
        if runningWork <= 0 { return .finished }
        return now >= deadline ? .deadlineReached : .keepWaiting
    }

    /// Whole minutes left, rounded up, for the notice shown while rounds finish.
    public func minutesRemaining(now: Date) -> Int {
        max(0, Int(ceil(deadline.timeIntervalSince(now) / 60)))
    }
}

/// What the license card and the menu show about a `LicenseBlockGrace`. The
/// app delegate drives it; views only read it.
@MainActor
public final class LicenseBlockGraceStatus: ObservableObject {
    public static let shared = LicenseBlockGraceStatus()

    /// Set while running work is allowed to finish after a block.
    @Published public private(set) var grace: LicenseBlockGrace?
    @Published public private(set) var runningWork = 0
    @Published public private(set) var minutesRemaining = 0
    /// How many rounds were still running at the deadline and were stopped.
    /// Kept after the grace ends so the license card can say so.
    @Published public private(set) var stoppedAtDeadline = 0

    public init() {}

    public var isActive: Bool { grace != nil }

    public func begin(_ grace: LicenseBlockGrace, runningWork: Int, now: Date) {
        self.grace = grace
        stoppedAtDeadline = 0
        update(runningWork: runningWork, now: now)
    }

    public func update(runningWork: Int, now: Date) {
        self.runningWork = runningWork
        minutesRemaining = grace?.minutesRemaining(now: now) ?? 0
    }

    public func end(stopped: Int) {
        grace = nil
        runningWork = 0
        minutesRemaining = 0
        stoppedAtDeadline = stopped
    }

    /// The entitlement is back: nothing about the block is worth showing.
    public func clear() {
        end(stopped: 0)
    }
}

public enum LicenseStorageKey: String, CaseIterable, Sendable {
    case trialStart = "license.trial-start"
    case trialLastSeen = "license.trial-last-seen"
    case trialExpired = "license.trial-expired"
    case licenseKey = "license.key"
    case instanceID = "license.instance-id"
    case installID = "license.install-id"
    case validationResult = "license.validation-result"
    case lastValidation = "license.last-validation"
    /// Seats of replaced keys that Dodo has not yet confirmed released.
    case pendingSeatReleases = "license.pending-seat-releases"
    /// An activation request that left this Mac but whose answer never came
    /// back (timeout, dropped connection, unreadable body). Dodo may have
    /// created the instance and counted a seat; see `PendingActivation`.
    case pendingActivation = "license.pending-activation"
    /// Set once the one-time "my clock was wrong" trial recovery has been used.
    case trialClockRecoveryUsed = "license.trial-clock-recovery-used"
}

/// An activation whose outcome this Mac does not know. Written before the
/// request and cleared once Dodo answers, so a lost response leaves a record.
/// Dodo has no public call that lists a key's instances, so the app cannot find
/// and release an orphaned instance by itself. What it can do is keep the
/// instance name deterministic (this install's ID, sent on every attempt) so
/// support can recognise the orphan in the Dodo dashboard, and tell the user so.
struct PendingActivation: Codable, Equatable, Sendable {
    let key: String
    let instanceName: String
}

/// A seat this Mac gave up but could not release at Dodo yet (offline when the
/// key was replaced). Kept until Dodo answers, so it is never left counted
/// against the old key's limit with no local record of it.
struct PendingSeatRelease: Codable, Equatable, Sendable {
    let key: String
    let instanceID: String
}

/// Who a license key belongs to, as the payment provider reports it when the
/// key is activated.
public struct LicenseIdentity: Equatable, Sendable {
    public let productID: String
    public let customerEmail: String

    public init(productID: String, customerEmail: String) {
        self.productID = productID
        self.customerEmail = customerEmail
    }
}

public enum LicenseActivationResult: Equatable, Sendable {
    case success(instanceID: String, identity: LicenseIdentity)
    case rejected(error: String)
    /// Dodo's 422: every activation the key allows is taken. Kept apart from
    /// other refusals because the recovery advice depends on this Mac's history.
    case limitReached
}

public enum LicenseValidationResult: Equatable, Sendable {
    case valid
    case invalid(error: String)
}

public enum LicenseDeactivationResult: Equatable, Sendable {
    case success
    case rejected(error: String)
}

public protocol LicenseClient: Sendable {
    func activate(key: String, instanceName: String) async throws -> LicenseActivationResult
    func validate(key: String, instanceID: String) async throws -> LicenseValidationResult
    func deactivate(key: String, instanceID: String) async throws -> LicenseDeactivationResult
}

/// Thrown, rather than returned as a rejection, when Dodo could not give an
/// answer. Callers keep a previously valid license in that case instead of
/// locking a paying customer out over an outage or a rate limit.
public enum LicenseClientError: LocalizedError {
    case invalidResponse
    case serverUnavailable(Int)

    public var errorDescription: String? {
        switch self {
        case .invalidResponse: "Dodo Payments returned an unreadable response."
        case .serverUnavailable(let status): "Dodo Payments is temporarily unavailable (HTTP \(status))."
        }
    }
}

/// Dodo Payments' public license endpoints. They take no API key by design, so
/// the app ships no merchant credential: activation only needs the customer's
/// own key.
public struct DodoLicenseClient: LicenseClient, Sendable {
    private let session: URLSession
    private let baseURL: URL

    public init(baseURL: URL, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.session = session
    }

    public func activate(key: String, instanceName: String) async throws -> LicenseActivationResult {
        let (status, data) = try await post("licenses/activate", ["license_key": key, "name": instanceName])
        switch status {
        case 200...299:
            guard let response = try? JSONDecoder().decode(Activation.self, from: data) else {
                throw LicenseClientError.invalidResponse
            }
            return .success(
                instanceID: response.id,
                identity: LicenseIdentity(productID: response.product?.productID ?? "",
                                          customerEmail: response.customer.email)
            )
        case 403: return .rejected(error: "This license key is not active.")
        case 404: return .rejected(error: "That license key does not exist.")
        case 422: return .limitReached
        default: return .rejected(error: Self.message(in: data) ?? "The license could not be activated.")
        }
    }

    public func validate(key: String, instanceID: String) async throws -> LicenseValidationResult {
        let (status, data) = try await post(
            "licenses/validate", ["license_key": key, "license_key_instance_id": instanceID])
        guard (200...299).contains(status) else {
            // Only a refusal Dodo itself wrote counts as a verdict on the key. A 4xx
            // with any other body (a proxy's 403 or 407 page, a captive portal) says
            // nothing about the license, so it is thrown like an outage and the
            // caller keeps the last valid result.
            guard let message = Self.message(in: data) else {
                throw LicenseClientError.serverUnavailable(status)
            }
            return .invalid(error: message)
        }
        guard let response = try? JSONDecoder().decode(Validation.self, from: data) else {
            throw LicenseClientError.invalidResponse
        }
        return response.valid ? .valid : .invalid(error: "The license is no longer valid.")
    }

    public func deactivate(key: String, instanceID: String) async throws -> LicenseDeactivationResult {
        let (status, data) = try await post(
            "licenses/deactivate", ["license_key": key, "license_key_instance_id": instanceID])
        // Dodo answers 403 when the instance is gone or not part of this key
        // (removed in the dashboard, or already deactivated) and 404 when the key
        // itself is gone. Either way there is nothing left to release, so the Mac
        // clears its local copy instead of refusing forever. Only a body Dodo
        // wrote counts: a proxy's 403 page must not drop a seat that is still held.
        if status == 403 || status == 404, Self.message(in: data) != nil { return .success }
        guard (200...299).contains(status) else {
            return .rejected(error: Self.message(in: data) ?? "This Mac could not be deactivated.")
        }
        return .success
    }

    /// The HTTP status and body. 5xx and 429 are thrown: they say nothing
    /// about the key itself.
    private func post(_ endpoint: String, _ body: [String: String]) async throws -> (Int, Data) {
        var request = URLRequest(url: baseURL.appending(path: endpoint))
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)

        let (data, rawResponse) = try await session.data(for: request)
        guard let response = rawResponse as? HTTPURLResponse else {
            throw LicenseClientError.invalidResponse
        }
        if response.statusCode >= 500 || response.statusCode == 429 {
            throw LicenseClientError.serverUnavailable(response.statusCode)
        }
        return (response.statusCode, data)
    }

    private static func message(in data: Data) -> String? {
        (try? JSONDecoder().decode(ErrorBody.self, from: data))?.message
    }

    private struct Activation: Decodable {
        let id: String
        let product: Product?
        let customer: Customer

        struct Product: Decodable {
            let productID: String
            enum CodingKeys: String, CodingKey { case productID = "product_id" }
        }
        struct Customer: Decodable { let email: String }
    }

    private struct Validation: Decodable { let valid: Bool }
    private struct ErrorBody: Decodable { let message: String? }
}

public enum LicenseServiceError: LocalizedError, Equatable {
    case missingLicenseKey
    case missingEmail
    case activationRejected(String)
    case deactivationRejected(String)
    case wrongProduct
    /// `expectedHint` is the purchase email with most of it hidden: enough for
    /// the buyer to recognise which address they used (a Hide My Email relay, a
    /// work address) without handing the full address to anyone holding the key.
    case emailMismatch(expectedHint: String)
    case noActivatedLicense
    case secureStorage
    /// The activation request left this Mac but no readable answer came back.
    /// `activationName` is the instance name Dodo would have recorded.
    case activationUnconfirmed(activationName: String)
    /// Dodo's 422. `unconfirmedActivationName` is set when an earlier attempt
    /// from this Mac with the same key was never confirmed and may hold a seat.
    case activationLimitReached(unconfirmedActivationName: String?)

    public var errorDescription: String? {
        switch self {
        case .missingLicenseKey: "Enter your license key."
        case .missingEmail: "Enter the email address used at checkout."
        case .activationRejected(let message): message
        case .deactivationRejected(let message): message
        case .wrongProduct: "That key is not a NotchFlow license."
        case .emailMismatch(let hint):
            "This key was bought with a different email (\(hint)). Enter the address on your Dodo Payments receipt; if you paid with Hide My Email, that is the relay address. If it still does not match, contact support."
        case .noActivatedLicense: "No license is active on this Mac."
        case .secureStorage: "NotchFlow could not securely save the license."
        case .activationUnconfirmed(let name):
            "NotchFlow could not confirm the activation with Dodo Payments, so it may already count this Mac. Try again when you are online. If Dodo then says the key is in use on too many Macs, contact support with this Mac's activation name, \(name), to free that seat."
        case .activationLimitReached(let name?):
            "This license is already in use on as many Macs as it allows. An earlier activation from this Mac was never confirmed and may be holding a seat. Contact support with this Mac's activation name, \(name), to free it."
        case .activationLimitReached(nil):
            "This license is already in use on as many Macs as it allows. Deactivate it on one of them in Settings → About first. If that Mac is gone (sold, erased or replaced), contact support to free its seat."
        }
    }

    /// Whether the message asks the user to contact support, so the license card
    /// can offer the support link right under it.
    public var suggestsSupport: Bool {
        switch self {
        case .emailMismatch, .activationUnconfirmed, .activationLimitReached: true
        default: false
        }
    }

    /// `jane.doe@icloud.com` becomes `j•••@icloud.com`. The domain stays whole:
    /// it is what tells a relay address or a work address apart, and alone it
    /// does not identify the buyer.
    public static func maskedEmail(_ email: String) -> String {
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let at = trimmed.lastIndex(of: "@") else { return "•••" }
        let local = trimmed[..<at]
        let domain = trimmed[trimmed.index(after: at)...]
        guard let first = local.first, !domain.isEmpty else { return "•••" }
        return "\(first)•••@\(domain)"
    }
}

@MainActor
public final class LicenseService: ObservableObject {
    public nonisolated static let trialDuration: TimeInterval = 7 * 24 * 60 * 60

    /// Developer builds must remain usable before the live Dodo Payments
    /// product exists. This is a compile-time boundary: `DEBUG` is absent from
    /// Release builds, so a distributed app cannot receive this entitlement.
    public nonisolated static var hasLocalDevelopmentEntitlement: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    /// The developer's own Macs, licensed without a key. Compiled in only when
    /// `NOTCHFLOW_OWNER_UNLOCK` is set, which `make install-release` does and the
    /// Release workflow never does: a customer binary carries no digest and no
    /// special entitlement, and the owner's installed release is activated with
    /// a real key like any other. Each entry is the SHA-256 of `ownerSalt` plus
    /// the Mac's IOPlatformUUID; the hardware ID itself is not in the source.
    /// Add a Mac with:
    /// `printf 'NotchFlow.owner.v1:%s' "$(ioreg -rd1 -c IOPlatformExpertDevice | awk -F'"' '/IOPlatformUUID/{print toupper($4)}')" | shasum -a 256`
    #if NOTCHFLOW_OWNER_UNLOCK
    public nonisolated static let ownerMachineDigests: Set<String> = [
        "7d7f0dc74b2df3b4213b31865b7cbb42946b97a1b55405e25495f3d03d551945",
    ]
    #else
    public nonisolated static let ownerMachineDigests: Set<String> = []
    #endif
    private nonisolated static let ownerSalt = "NotchFlow.owner.v1:"

    public nonisolated static func ownerDigest(forPlatformUUID uuid: String) -> String {
        SHA256.hash(data: Data((ownerSalt + uuid.uppercased()).utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    public nonisolated static func isOwnerMachine(platformUUID: String?,
                                                  ownerDigests: Set<String> = ownerMachineDigests) -> Bool {
        guard let platformUUID, !platformUUID.isEmpty else { return false }
        return ownerDigests.contains(ownerDigest(forPlatformUUID: platformUUID))
    }

    /// Whether this Mac is one of the developer's. Read once: the hardware ID
    /// can't change while the app runs. Always false without
    /// `NOTCHFLOW_OWNER_UNLOCK`, so shipped builds never even read the ID.
    public nonisolated static let isOwnerMachine: Bool = {
        #if NOTCHFLOW_OWNER_UNLOCK
        return isOwnerMachine(platformUUID: platformUUID())
        #else
        return false
        #endif
    }()

    private nonisolated static func platformUUID() -> String? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        return IORegistryEntryCreateCFProperty(service, "IOPlatformUUID" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String
    }

    public static let shared: LicenseService = {
        do {
            #if NOTCHFLOW_CUSTOMER_SIMULATION
            return CustomerSimulation.service(configuration: try .bundled())
            #else
            return LicenseService(configuration: try .bundled(), schedulesRefresh: true)
            #endif
        } catch {
            return LicenseService(configurationError: error.localizedDescription)
        }
    }()

    @Published public private(set) var state: LicenseState = .checking
    /// Emits an entitlement only after `state` has been assigned. Runtime
    /// services that must re-read `state` (such as approval bridges) observe
    /// this publisher rather than `$state`, whose `@Published` notification
    /// arrives before its backing value changes.
    @Published public private(set) var committedState: LicenseState = .checking

    private let configuration: LicensingConfiguration?
    private let configurationError: String?
    private let store: SecureValueStoring
    private let client: LicenseClient
    private let now: @Sendable () -> Date
    private let makeInstallID: @Sendable () -> UUID
    private let schedulesRefresh: Bool
    private let hasLocalDevelopmentEntitlement: Bool
    private var scheduledTask: Task<Void, Never>?
    /// How many more times a Keychain failure is retried on its own. Bounded, so
    /// a user who denied Keychain access is not prompted every minute forever.
    private var storageRetriesLeft = 5

    public init(
        configuration: LicensingConfiguration,
        store: SecureValueStoring = KeychainStore.shared,
        client: LicenseClient? = nil,
        now: @escaping @Sendable () -> Date = { .now },
        makeInstallID: @escaping @Sendable () -> UUID = { UUID() },
        schedulesRefresh: Bool = false,
        hasLocalDevelopmentEntitlement: Bool = LicenseService.hasLocalDevelopmentEntitlement
            || LicenseService.isOwnerMachine
    ) {
        self.configuration = configuration
        self.configurationError = nil
        self.store = store
        self.client = client ?? DodoLicenseClient(baseURL: configuration.environment.apiBaseURL)
        self.now = now
        self.makeInstallID = makeInstallID
        self.schedulesRefresh = schedulesRefresh
        self.hasLocalDevelopmentEntitlement = hasLocalDevelopmentEntitlement
    }

    private init(configurationError: String) {
        self.configuration = nil
        self.configurationError = configurationError
        self.store = KeychainStore.shared
        self.client = DodoLicenseClient(baseURL: LicensingConfiguration.Environment.live.apiBaseURL)
        self.now = { .now }
        self.makeInstallID = { UUID() }
        self.schedulesRefresh = true
        self.hasLocalDevelopmentEntitlement = Self.hasLocalDevelopmentEntitlement || Self.isOwnerMachine
    }

    deinit { scheduledTask?.cancel() }

    public func resolveInitialState() async {
        guard !hasLocalDevelopmentEntitlement else {
            setState(.licensed)
            return
        }
        guard configuration != nil else {
            setState(.blocked(reason: .configurationUnavailable))
            return
        }
        do {
            _ = try ensureInstallID()
            _ = try ensureTrialStart()
            // A license that validated last time unlocks the app at once. The
            // network check below still runs and can revoke it. Without this the
            // notch stayed hidden until the request returned, up to ten seconds
            // on a bad connection.
            if hasActivatedLicense, (try? storedString(for: .validationResult)) == "valid" {
                setState(.licensed)
            }
            await resolveStoredEntitlement()
            await releasePendingSeats()
        } catch {
            setState(.blocked(reason: .secureStorageUnavailable))
        }
    }

    /// Retry releasing the seats of keys this Mac replaced while offline. A seat
    /// leaves the list once Dodo answers, whatever the answer: a refusal will not
    /// change on retry. A request that never reached Dodo stays for next launch.
    func releasePendingSeats() async {
        let pending = pendingSeatReleases()
        guard !pending.isEmpty else { return }
        var answered: [PendingSeatRelease] = []
        for seat in pending {
            if await release(seat) { answered.append(seat) }
        }
        // Re-read: an activation may have added a seat while these requests ran.
        storePendingSeatReleases(pendingSeatReleases().filter { !answered.contains($0) })
    }

    /// Release a seat now, keeping a record until Dodo answers. The record is
    /// written before the request, so quitting mid-request cannot lose it, and
    /// `releasePendingSeats` retries whatever is left at the next launch.
    private func releaseNowOrLater(_ seat: PendingSeatRelease) async {
        storePendingSeatReleases(pendingSeatReleases() + [seat])
        if await release(seat) {
            storePendingSeatReleases(pendingSeatReleases().filter { $0 != seat })
        }
    }

    /// True when Dodo answered the deactivation, false when it could not be reached.
    private func release(_ seat: PendingSeatRelease) async -> Bool {
        (try? await client.deactivate(key: seat.key, instanceID: seat.instanceID)) != nil
    }

    func pendingSeatReleases() -> [PendingSeatRelease] {
        guard let data = try? store.data(forKey: LicenseStorageKey.pendingSeatReleases.rawValue) else { return [] }
        return (try? JSONDecoder().decode([PendingSeatRelease].self, from: data)) ?? []
    }

    private func storePendingSeatReleases(_ seats: [PendingSeatRelease]) {
        let key = LicenseStorageKey.pendingSeatReleases.rawValue
        if seats.isEmpty {
            try? store.removeValue(forKey: key)
        } else if let data = try? JSONEncoder().encode(seats) {
            try? store.set(data, forKey: key)
        }
    }

    func pendingActivation() -> PendingActivation? {
        guard let data = try? store.data(forKey: LicenseStorageKey.pendingActivation.rawValue) else { return nil }
        return try? JSONDecoder().decode(PendingActivation.self, from: data)
    }

    private func storePendingActivation(_ activation: PendingActivation?) {
        let key = LicenseStorageKey.pendingActivation.rawValue
        if let activation, let data = try? JSONEncoder().encode(activation) {
            try? store.set(data, forKey: key)
        } else {
            try? store.removeValue(forKey: key)
        }
    }

    /// Errors raised before a single byte reached Dodo: no connection, no DNS,
    /// no TLS session, or Dodo's rate limit. Anything else (a timeout, a dropped
    /// connection, a 5xx, an unreadable 2xx body) may have followed an
    /// activation Dodo already recorded.
    nonisolated static func requestCertainlyNeverArrived(_ error: Error) -> Bool {
        if case LicenseClientError.serverUnavailable(429) = error { return true }
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost,
             .dnsLookupFailed, .internationalRoamingOff, .dataNotAllowed,
             .secureConnectionFailed, .serverCertificateUntrusted,
             .serverCertificateHasBadDate, .serverCertificateNotYetValid,
             .serverCertificateHasUnknownRoot, .appTransportSecurityRequiresSecureConnection:
            return true
        default:
            return false
        }
    }

    public func activate(key: String, email: String) async throws {
        guard let configuration else {
            throw LicenseServiceError.activationRejected(
                configurationError ?? "Licensing is not configured.")
        }
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let email = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw LicenseServiceError.missingLicenseKey }
        guard !email.isEmpty else { throw LicenseServiceError.missingEmail }

        let installID: String
        do {
            installID = try ensureInstallID()
            _ = try ensureTrialStart()
        } catch {
            throw LicenseServiceError.secureStorage
        }

        // This Mac may already hold an activation: a retry after a blocked state,
        // or the same key pasted again. Reuse it while it is still valid. A held
        // instance of the same key that Dodo says is no longer valid is released
        // first, because the new activation may need its seat. A held instance of
        // a different key is released only after the new key is activated and
        // stored, so a mistyped or refused key never costs the working license.
        var replacedActivation: (key: String, instanceID: String)?
        if let heldKey = try? storedString(for: .licenseKey),
           let heldInstance = try? storedString(for: .instanceID),
           !heldKey.isEmpty, !heldInstance.isEmpty {
            if heldKey == key {
                // Dodo could not answer: a fresh activation now would take a
                // second seat and overwrite the held instance, which would then
                // never be released. Report the outage; a retry reuses the seat.
                let verdict = try await client.validate(key: heldKey, instanceID: heldInstance)
                if verdict == .valid {
                    try? storeString("valid", for: .validationResult)
                    try? storeDate(now(), for: .lastValidation)
                    setState(.licensed)
                    return
                }
                await releaseNowOrLater(PendingSeatRelease(key: heldKey, instanceID: heldInstance))
            } else {
                replacedActivation = (heldKey, heldInstance)
            }
        }
        // A lost answer must not lose the fact that Dodo may have counted a seat.
        // The record is written before the request; the instance name is this
        // install's ID on every attempt, so a duplicate is recognisable by name.
        let earlierUnconfirmed = pendingActivation()?.key == key
        storePendingActivation(PendingActivation(key: key, instanceName: installID))
        let result: LicenseActivationResult
        do {
            result = try await client.activate(key: key, instanceName: installID)
        } catch {
            if Self.requestCertainlyNeverArrived(error) {
                if !earlierUnconfirmed { storePendingActivation(nil) }
                throw error
            }
            throw LicenseServiceError.activationUnconfirmed(activationName: installID)
        }
        switch result {
        case .rejected(let error):
            if !earlierUnconfirmed { storePendingActivation(nil) }
            throw LicenseServiceError.activationRejected(error)
        case .limitReached:
            // Kept while an earlier unconfirmed attempt may hold the seat, so the
            // advice to quote the activation name survives another retry.
            if !earlierUnconfirmed { storePendingActivation(nil) }
            throw LicenseServiceError.activationLimitReached(
                unconfirmedActivationName: earlierUnconfirmed ? installID : nil)
        case .success(let instanceID, let identity):
            storePendingActivation(nil)
            // The seat Dodo just counted is given back when the activation is
            // reverted. If that request is lost, it is remembered and retried
            // at the next launch rather than left counted with no record.
            let newSeat = PendingSeatRelease(key: key, instanceID: instanceID)
            guard configuration.accepts(identity) else {
                await releaseNowOrLater(newSeat)
                throw LicenseServiceError.wrongProduct
            }
            guard identity.customerEmail.trimmingCharacters(in: .whitespacesAndNewlines)
                .compare(email, options: [.caseInsensitive]) == .orderedSame else {
                await releaseNowOrLater(newSeat)
                throw LicenseServiceError.emailMismatch(
                    expectedHint: LicenseServiceError.maskedEmail(identity.customerEmail))
            }
            do {
                try storeString(instanceID, for: .instanceID)
                try storeString(installID, for: .installID)
                try storeString("valid", for: .validationResult)
                try storeDate(now(), for: .lastValidation)
                try storeString(key, for: .licenseKey)
            } catch {
                await releaseNowOrLater(newSeat)
                throw LicenseServiceError.secureStorage
            }
            setState(.licensed)
            if let replaced = replacedActivation {
                await releaseNowOrLater(PendingSeatRelease(key: replaced.key, instanceID: replaced.instanceID))
            }
        }
    }

    /// Whether this Mac holds an activated license key, as opposed to being
    /// licensed by the developer or owner entitlement, which has nothing to
    /// deactivate.
    public var hasActivatedLicense: Bool {
        guard let key = try? storedString(for: .licenseKey),
              let instance = try? storedString(for: .instanceID) else { return false }
        return !key.isEmpty && !instance.isEmpty
    }

    /// The activated key with all but its last four characters hidden, so
    /// About can show which key this Mac holds without displaying it whole.
    /// Read from local storage only; nil when no key is activated.
    public var maskedLicenseKey: String? {
        guard hasActivatedLicense, let key = try? storedString(for: .licenseKey) else { return nil }
        return Self.maskedLicenseKey(key)
    }

    public nonisolated static func maskedLicenseKey(_ key: String) -> String {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 8 else { return "••••" }
        return "••••" + trimmed.suffix(4)
    }

    public func deactivateCurrentMac() async throws {
        guard configuration != nil else {
            throw LicenseServiceError.deactivationRejected(
                configurationError ?? "Licensing is not configured.")
        }
        guard let key = try? storedString(for: .licenseKey),
              let instanceID = try? storedString(for: .instanceID) else {
            throw LicenseServiceError.noActivatedLicense
        }

        let result = try await client.deactivate(key: key, instanceID: instanceID)
        switch result {
        case .rejected(let error):
            throw LicenseServiceError.deactivationRejected(error)
        case .success:
            do {
                try store.removeValue(forKey: LicenseStorageKey.licenseKey.rawValue)
                try store.removeValue(forKey: LicenseStorageKey.instanceID.rawValue)
                try store.removeValue(forKey: LicenseStorageKey.validationResult.rawValue)
                try store.removeValue(forKey: LicenseStorageKey.lastValidation.rawValue)
            } catch {
                throw LicenseServiceError.secureStorage
            }
            setState(trialState())
        }
    }

    /// Whether the free trial is over, read without changing anything. The
    /// deactivate confirmation uses it: with the trial spent, removing the
    /// license locks the app on this Mac at once, and the user must know that
    /// before they confirm.
    public var trialHasEnded: Bool {
        guard let start = try? storedDate(for: .trialStart) else {
            return (try? storedString(for: .trialExpired)) == "true"
        }
        if (try? storedString(for: .trialExpired)) == "true" { return true }
        let lastSeen = (try? storedDate(for: .trialLastSeen)) ?? start
        return Self.trialState(start: start, now: max(now(), lastSeen)) == .blocked(reason: .trialExpired)
    }

    /// True when the trial ended only because this Mac's clock ran ahead: the
    /// furthest time ever seen is past the trial's end, but the clock now reads
    /// a time inside the trial. A forward jump (a manual date change, a bad
    /// time server) would otherwise end the trial for good, because the furthest
    /// time seen is kept so that winding the clock back cannot buy more days.
    /// The two cases look the same from here, so the recovery is offered once
    /// per Mac and never after a license was activated.
    public var canRestoreTrialAfterClockError: Bool {
        guard state == .blocked(reason: .trialExpired), !hasActivatedLicense,
              (try? storedString(for: .trialClockRecoveryUsed)) != "true",
              let start = try? storedDate(for: .trialStart),
              let lastSeen = try? storedDate(for: .trialLastSeen) else { return false }
        let current = now()
        let trialEnd = start.addingTimeInterval(Self.trialDuration)
        return current >= start && current < trialEnd && lastSeen >= trialEnd
    }

    /// Restore the trial after a clock error (see `canRestoreTrialAfterClockError`).
    /// Returns false when the recovery does not apply or was already used.
    @discardableResult
    public func restoreTrialAfterClockError() -> Bool {
        guard canRestoreTrialAfterClockError else { return false }
        do {
            try storeString("true", for: .trialClockRecoveryUsed)
            try storeDate(now(), for: .trialLastSeen)
            try store.removeValue(forKey: LicenseStorageKey.trialExpired.rawValue)
        } catch {
            return false
        }
        setState(trialState())
        return true
    }

    /// Re-read the trial clock now. Called when the Mac wakes: the expiry timer
    /// is a sleeping task, and a trial that ran out while the lid was shut must
    /// be blocked before the first request after wake, not whenever that task
    /// happens to be scheduled. Only a running trial is re-read, so a wake never
    /// costs a licensed Mac a network request.
    public func reevaluateTrial() {
        guard case .trial = state else { return }
        let current = trialState()
        if current != state { setState(current) }
    }

    public func beginCheckout() -> URL? { configuration?.checkoutURL }

    public func refreshIfPossible() async {
        guard !hasLocalDevelopmentEntitlement else {
            setState(.licensed)
            return
        }
        guard configuration != nil else {
            setState(.blocked(reason: .configurationUnavailable))
            return
        }
        await resolveStoredEntitlement()
    }

    /// Used before AppKit starts the headless Grok MCP path. It never performs a
    /// network request and only trusts a locally stored, previously valid result.
    public nonisolated static func localEntitlementSnapshot(
        configuration: LicensingConfiguration?,
        store: SecureValueStoring = KeychainStore.shared,
        now: Date = .now,
        hasLocalDevelopmentEntitlement: Bool = LicenseService.hasLocalDevelopmentEntitlement
            || LicenseService.isOwnerMachine
    ) -> LicenseState {
        if hasLocalDevelopmentEntitlement { return .licensed }
        guard configuration != nil else { return .blocked(reason: .configurationUnavailable) }
        do {
            let expired = try string(.trialExpired, store: store) == "true"
            let key = try string(.licenseKey, store: store)
            let instance = try string(.instanceID, store: store)
            let validation = try string(.validationResult, store: store)
            if key?.isEmpty == false, instance?.isEmpty == false {
                return validation == "valid"
                    ? .licensed
                    : .blocked(reason: .licenseInvalid)
            }
            if expired { return .blocked(reason: .trialExpired) }
            guard let start = try date(.trialStart, store: store) else {
                return .blocked(reason: .activationRequired)
            }
            let lastSeen = try date(.trialLastSeen, store: store) ?? start
            let effectiveNow = max(now, lastSeen)
            try store.set(
                JSONEncoder().encode(effectiveNow),
                forKey: LicenseStorageKey.trialLastSeen.rawValue
            )
            let state = trialState(start: start, now: effectiveNow)
            if state == .blocked(reason: .trialExpired) {
                try store.set(
                    Data("true".utf8),
                    forKey: LicenseStorageKey.trialExpired.rawValue
                )
            }
            return state
        } catch {
            return .blocked(reason: .secureStorageUnavailable)
        }
    }

    private func resolveStoredEntitlement() async {
        let key: String?
        let instanceID: String?
        let previousValidation: String?
        do {
            key = try storedString(for: .licenseKey)
            instanceID = try storedString(for: .instanceID)
            previousValidation = try storedString(for: .validationResult)
        } catch {
            setState(.blocked(reason: .secureStorageUnavailable))
            return
        }

        guard let key, let instanceID, !key.isEmpty, !instanceID.isEmpty else {
            setState(trialState())
            return
        }

        do {
            let result = try await client.validate(key: key, instanceID: instanceID)
            switch result {
            case .invalid:
                try? storeString("invalid", for: .validationResult)
                try? storeDate(now(), for: .lastValidation)
                setState(.blocked(reason: .licenseInvalid))
            case .valid:
                // Dodo validates the key and this Mac's activation together;
                // the product and email were checked when it was activated.
                try? storeString("valid", for: .validationResult)
                try? storeDate(now(), for: .lastValidation)
                setState(.licensed)
            }
        } catch {
            if previousValidation == "valid" {
                setState(.licensed)
            } else {
                setState(.blocked(reason: .licenseInvalid))
            }
        }
    }

    private func trialState() -> LicenseState {
        do {
            if try storedString(for: .trialExpired) == "true" {
                return .blocked(reason: .trialExpired)
            }
            guard let start = try storedDate(for: .trialStart) else {
                return .blocked(reason: .secureStorageUnavailable)
            }
            let lastSeen = try storedDate(for: .trialLastSeen) ?? start
            let effectiveNow = max(now(), lastSeen)
            try storeDate(effectiveNow, for: .trialLastSeen)
            let result = Self.trialState(start: start, now: effectiveNow)
            if result == .blocked(reason: .trialExpired) {
                try? storeString("true", for: .trialExpired)
            }
            return result
        } catch {
            return .blocked(reason: .secureStorageUnavailable)
        }
    }

    /// Seconds until the trial's whole-day count (`ceil(remaining / 1 day)`)
    /// next drops, given the seconds left in the trial. Never more than
    /// `remaining`, and at least one second so a rounding remainder cannot
    /// spin the refresh.
    nonisolated static func trialDayCountRefreshDelay(remaining: TimeInterval) -> TimeInterval {
        guard remaining > 0 else { return 0 }
        let intoDay = remaining.truncatingRemainder(dividingBy: 86_400)
        let untilDrop = intoDay > 0 ? intoDay : 86_400
        return min(remaining, max(1, untilDrop))
    }

    private nonisolated static func trialState(start: Date, now: Date) -> LicenseState {
        let remaining = trialDuration - max(0, now.timeIntervalSince(start))
        guard remaining > 0 else { return .blocked(reason: .trialExpired) }
        return .trial(remaining: max(1, Int(ceil(remaining / 86_400))))
    }

    private func ensureInstallID() throws -> String {
        if let existing = try storedString(for: .installID), !existing.isEmpty { return existing }
        let value = makeInstallID().uuidString
        try storeString(value, for: .installID)
        return value
    }

    private func ensureTrialStart() throws -> Date {
        if let existing = try storedDate(for: .trialStart) {
            if try storedDate(for: .trialLastSeen) == nil {
                try storeDate(existing, for: .trialLastSeen)
            }
            return existing
        }
        let value = now()
        try storeDate(value, for: .trialStart)
        try storeDate(value, for: .trialLastSeen)
        return value
    }

    private func setState(_ newState: LicenseState) {
        state = newState
        committedState = newState
        scheduledTask?.cancel()
        guard schedulesRefresh else { return }
        let delay: TimeInterval
        switch newState {
        case .trial:
            guard let start = try? storedDate(for: .trialStart) else { return }
            let lastSeen = (try? storedDate(for: .trialLastSeen)) ?? start
            let untilEnd = max(
                0,
                start.addingTimeInterval(Self.trialDuration)
                    .timeIntervalSince(max(now(), lastSeen))
            )
            let untilNextDay = Self.trialDayCountRefreshDelay(remaining: untilEnd)
            if untilNextDay < untilEnd {
                // The days-left count shown in the menu and the license card
                // drops before the trial ends. Re-read the clock then, so a Mac
                // that never sleeps does not keep showing the launch count.
                scheduledTask = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(untilNextDay))
                    guard !Task.isCancelled, let self, case .trial = self.state else { return }
                    self.setState(self.trialState())
                }
                return
            }
            delay = untilEnd
        case .licensed:
            delay = 24 * 60 * 60
        case .blocked(reason: .secureStorageUnavailable):
            // The Keychain can be unavailable for a moment (right after login, or
            // while a system prompt is up). Try again shortly instead of staying
            // blocked until the next launch.
            guard storageRetriesLeft > 0 else { return }
            storageRetriesLeft -= 1
            scheduledTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled else { return }
                await self?.resolveInitialState()
            }
            return
        case .checking, .blocked:
            return
        }
        scheduledTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.refreshIfPossible()
        }
    }

    private func storedString(for key: LicenseStorageKey) throws -> String? {
        try Self.string(key, store: store)
    }

    private nonisolated static func string(
        _ key: LicenseStorageKey,
        store: SecureValueStoring
    ) throws -> String? {
        guard let data = try store.data(forKey: key.rawValue) else { return nil }
        guard let value = String(data: data, encoding: .utf8) else {
            throw LicenseServiceError.secureStorage
        }
        return value
    }

    private func storeString(_ value: String, for key: LicenseStorageKey) throws {
        try store.set(Data(value.utf8), forKey: key.rawValue)
    }

    private func storedDate(for key: LicenseStorageKey) throws -> Date? {
        try Self.date(key, store: store)
    }

    private nonisolated static func date(
        _ key: LicenseStorageKey,
        store: SecureValueStoring
    ) throws -> Date? {
        guard let data = try store.data(forKey: key.rawValue) else { return nil }
        return try JSONDecoder().decode(Date.self, from: data)
    }

    private func storeDate(_ value: Date, for key: LicenseStorageKey) throws {
        try store.set(JSONEncoder().encode(value), forKey: key.rawValue)
    }
}

#if NOTCHFLOW_CUSTOMER_SIMULATION
/// `make install-release-customer`: the Release app as a customer would run it,
/// on the developer's own Mac. Only that target sets this compile flag, so no
/// shipped build contains any of it.
///
/// - The owner unlock is off.
/// - Trial records live under their own Keychain service, so the real ones are
///   never touched and the simulation can be reset by deleting that service.
/// - `defaults write com.notchflow.app simulation.trialDaysElapsed -float 8`
///   moves the license clock forward to test the end of the trial.
/// - Every state it reaches is appended to `license-simulation.log` in
///   NotchFlow's Application Support folder, so a run can be checked without
///   reading the UI.
@MainActor
enum CustomerSimulation {
    private static var stateLog: AnyCancellable?

    static func service(configuration: LicensingConfiguration) -> LicenseService {
        let days = UserDefaults.standard.double(forKey: "simulation.trialDaysElapsed")
        let service = LicenseService(
            configuration: configuration,
            store: KeychainStore(service: "com.notchflow.app.secure.simulation"),
            now: { Date().addingTimeInterval(days * 86_400) },
            schedulesRefresh: true,
            hasLocalDevelopmentEntitlement: false
        )
        stateLog = service.$committedState.sink { state in
            guard let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
                .appendingPathComponent("NotchFlow", isDirectory: true) else { return }
            let url = dir.appendingPathComponent("license-simulation.log")
            let line = "\(Date()) days+\(days) \(state)\n"
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile(); handle.write(Data(line.utf8)); try? handle.close()
            } else {
                try? Data(line.utf8).write(to: url)
            }
        }
        return service
    }
}
#endif
