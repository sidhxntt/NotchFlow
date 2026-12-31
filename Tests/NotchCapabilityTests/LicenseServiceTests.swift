import Foundation
import XCTest
import Combine
@testable import NotchCapabilities

@MainActor
final class LicenseServiceTests: XCTestCase {
    private let configuration = LicensingConfiguration(
        checkoutURL: URL(string: "https://notch.example.com/buy")!,
        productID: "pdt_notchflow",
        environment: .test
    )
    private let installID = UUID(uuidString: "A9D46187-9EF9-4A72-9B35-F199A4D39BE0")!
    private let instanceID = "47596ad9-a811-4ebf-ac8a-03fc7b6d2a17"
    private let licenseKey = "38b1460a-5104-4067-a91d-77b872934d51"

    func testTrialAllowsExactlySevenTwentyFourHourPeriods() async {
        let start = Date(timeIntervalSince1970: 2_000_000_000)
        let clock = MutableClock(start)
        let store = MemorySecureStore()
        let service = makeService(store: store, client: StubLicenseClient(), clock: clock)

        await service.resolveInitialState()
        XCTAssertEqual(service.state, .trial(remaining: 7))

        clock.now = start.addingTimeInterval((7 * 86_400) - 1)
        await service.refreshIfPossible()
        XCTAssertEqual(service.state, .trial(remaining: 1))

        clock.now = start.addingTimeInterval(7 * 86_400)
        await service.refreshIfPossible()
        XCTAssertEqual(service.state, .blocked(reason: .trialExpired))
    }

    func testDevelopmentBuildHasALocalEntitlementWhileReleaseKeepsItsTrial() async {
        let store = MemorySecureStore()
        let service = makeService(
            store: store,
            client: StubLicenseClient(),
            hasLocalDevelopmentEntitlement: LicenseService.hasLocalDevelopmentEntitlement
        )

        await service.resolveInitialState()

        #if DEBUG
        XCTAssertEqual(service.state, .licensed)
        #else
        XCTAssertEqual(service.state, .trial(remaining: 7))
        #endif
    }

    func testOwnerMachineIsRecognisedOnlyByItsHashedPlatformID() {
        let ownerID = "00000000-0000-4000-8000-000000000001"
        let digests: Set<String> = [LicenseService.ownerDigest(forPlatformUUID: ownerID)]

        XCTAssertTrue(LicenseService.isOwnerMachine(platformUUID: ownerID, ownerDigests: digests))
        XCTAssertTrue(LicenseService.isOwnerMachine(platformUUID: ownerID.lowercased(), ownerDigests: digests))
        XCTAssertFalse(LicenseService.isOwnerMachine(platformUUID: "00000000-0000-4000-8000-000000000002",
                                                     ownerDigests: digests))
        XCTAssertFalse(LicenseService.isOwnerMachine(platformUUID: nil, ownerDigests: digests))
        XCTAssertFalse(LicenseService.isOwnerMachine(platformUUID: ownerID, ownerDigests: []))
    }

    func testCommittedStatePublishesAfterTheAuthoritativeStateIsStored() async {
        let service = makeService(
            store: MemorySecureStore(),
            client: StubLicenseClient(),
            hasLocalDevelopmentEntitlement: true
        )
        let committed = expectation(description: "committed entitlement")
        var observation: AnyCancellable?
        observation = service.$committedState
            .dropFirst()
            .sink { state in
                XCTAssertEqual(service.state, state)
                committed.fulfill()
            }

        await service.resolveInitialState()
        await fulfillment(of: [committed], timeout: 1)
        withExtendedLifetime(observation) {}
    }

    func testDevelopmentEntitlementSurvivesARefresh() async {
        let store = MemorySecureStore()
        let installID = installID
        let service = LicenseService(
            configuration: configuration,
            store: store,
            client: StubLicenseClient(),
            makeInstallID: { installID }
        )

        await service.resolveInitialState()
        await service.refreshIfPossible()

        #if DEBUG
        XCTAssertEqual(service.state, .licensed)
        #else
        XCTAssertEqual(service.state, .trial(remaining: 7))
        #endif
    }

    func testExpiredTrialStartsBlockedAndCannotBeReopenedByClockRollback() async throws {
        let start = Date(timeIntervalSince1970: 2_000_000_000)
        let clock = MutableClock(start.addingTimeInterval(8 * 86_400))
        let store = MemorySecureStore(values: [
            LicenseStorageKey.trialStart.rawValue: try JSONEncoder().encode(start)
        ])
        let service = makeService(store: store, client: StubLicenseClient(), clock: clock)

        await service.resolveInitialState()
        XCTAssertEqual(service.state, .blocked(reason: .trialExpired))

        clock.now = start
        await service.refreshIfPossible()
        XCTAssertEqual(service.state, .blocked(reason: .trialExpired))
    }

    func testClockRollbackDuringTrialCannotRestoreSpentDays() async {
        let start = Date(timeIntervalSince1970: 2_000_000_000)
        let clock = MutableClock(start)
        let store = MemorySecureStore()
        let service = makeService(store: store, client: StubLicenseClient(), clock: clock)
        await service.resolveInitialState()

        clock.now = start.addingTimeInterval((6 * 86_400) + 1)
        await service.refreshIfPossible()
        XCTAssertEqual(service.state, .trial(remaining: 1))

        clock.now = start
        await service.refreshIfPossible()
        XCTAssertEqual(service.state, .trial(remaining: 1))
    }

    func testValidPerpetualActivationLicensesThisMac() async throws {
        let store = MemorySecureStore()
        let client = StubLicenseClient()
        client.activation = .success(
            instanceID: instanceID,
            identity: expectedIdentity(email: "owner@example.com")
        )
        let service = makeService(store: store, client: client)
        await service.resolveInitialState()

        try await service.activate(key: "  \(licenseKey)  ", email: " OWNER@example.com ")

        XCTAssertEqual(service.state, .licensed)
        XCTAssertEqual(store.string(for: .licenseKey), licenseKey)
        XCTAssertEqual(store.string(for: .instanceID), instanceID)
        XCTAssertEqual(store.string(for: .installID), installID.uuidString)
        XCTAssertEqual(store.string(for: .validationResult), "valid")
        XCTAssertEqual(service.maskedLicenseKey, "••••4d51")
    }

    func testMaskedLicenseKeyShowsOnlyTheLastFourCharacters() async {
        XCTAssertEqual(LicenseService.maskedLicenseKey(" ABCD-EFGH-IJKL "), "••••IJKL")
        XCTAssertEqual(LicenseService.maskedLicenseKey("short"), "••••")
        let service = makeService(store: MemorySecureStore(), client: StubLicenseClient())
        await service.resolveInitialState()
        XCTAssertNil(service.maskedLicenseKey)
    }

    func testActivationRejectsLicenseForAnotherProduct() async {
        let store = MemorySecureStore()
        let client = StubLicenseClient()
        client.activation = .success(
            instanceID: instanceID,
            identity: .init(productID: "pdt_someone_else", customerEmail: "owner@example.com")
        )
        let service = makeService(store: store, client: client)
        await service.resolveInitialState()

        await XCTAssertThrowsErrorAsync {
            try await service.activate(key: self.licenseKey, email: "owner@example.com")
        }

        XCTAssertEqual(service.state, .trial(remaining: 7))
        XCTAssertNil(store.string(for: .licenseKey))
        XCTAssertEqual(client.deactivationRequests.count, 1,
                       "A rejected activation must free the activation slot it consumed.")
    }

    // MARK: LIC-04: a lost activation answer

    func testALostActivationAnswerIsRecordedAndNamesThisMacsActivation() async {
        let store = MemorySecureStore()
        let client = StubLicenseClient()
        client.activationError = URLError(.timedOut)
        let service = makeService(store: store, client: client)
        await service.resolveInitialState()

        do {
            try await service.activate(key: licenseKey, email: "owner@example.com")
            XCTFail("A lost answer must not look like success")
        } catch let error as LicenseServiceError {
            XCTAssertEqual(error, .activationUnconfirmed(activationName: installID.uuidString))
            XCTAssertTrue(error.suggestsSupport)
        } catch {
            XCTFail("Unexpected error \(error)")
        }
        XCTAssertEqual(service.pendingActivation()?.key, licenseKey)
        XCTAssertEqual(service.pendingActivation()?.instanceName, installID.uuidString)
        XCTAssertEqual(service.state, .trial(remaining: 7))
    }

    func testARetryAfterALostAnswerUsesTheSameInstanceNameAndClearsTheRecord() async throws {
        let store = MemorySecureStore()
        let client = StubLicenseClient()
        client.activationError = URLError(.networkConnectionLost)
        let service = makeService(store: store, client: client)
        await service.resolveInitialState()
        try? await service.activate(key: licenseKey, email: "owner@example.com")

        client.activationError = nil
        client.activation = .success(instanceID: instanceID, identity: expectedIdentity())
        try await service.activate(key: licenseKey, email: "owner@example.com")

        XCTAssertEqual(service.state, .licensed)
        XCTAssertEqual(client.activationNames, [installID.uuidString, installID.uuidString],
                       "Every attempt carries this install's name, so a duplicate seat is recognisable.")
        XCTAssertNil(service.pendingActivation())
    }

    func testTheSeatLimitAfterALostAnswerPointsToSupportWithTheActivationName() async {
        let store = MemorySecureStore()
        let client = StubLicenseClient()
        client.activationError = URLError(.timedOut)
        let service = makeService(store: store, client: client)
        await service.resolveInitialState()
        try? await service.activate(key: licenseKey, email: "owner@example.com")

        client.activationError = nil
        client.activation = .limitReached
        do {
            try await service.activate(key: licenseKey, email: "owner@example.com")
            XCTFail("422 must refuse")
        } catch let error as LicenseServiceError {
            XCTAssertEqual(error, .activationLimitReached(unconfirmedActivationName: installID.uuidString))
            XCTAssertTrue(error.localizedDescription.contains(installID.uuidString))
        } catch {
            XCTFail("Unexpected error \(error)")
        }
        XCTAssertNotNil(service.pendingActivation(), "The hint must survive another retry.")
    }

    func testAnOfflineAttemptThatNeverReachedDodoLeavesNoRecord() async {
        let store = MemorySecureStore()
        let client = StubLicenseClient()
        client.activationError = URLError(.notConnectedToInternet)
        let service = makeService(store: store, client: client)
        await service.resolveInitialState()

        do {
            try await service.activate(key: licenseKey, email: "owner@example.com")
            XCTFail("Offline must fail")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .notConnectedToInternet)
        } catch {
            XCTFail("Unexpected error \(error)")
        }
        XCTAssertNil(service.pendingActivation())
    }

    func testAPlainSeatLimitSaysWhatToDoWhenTheOtherMacIsGone() async {
        let client = StubLicenseClient()
        client.activation = .limitReached
        let service = makeService(store: MemorySecureStore(), client: client)
        await service.resolveInitialState()

        do {
            try await service.activate(key: licenseKey, email: "owner@example.com")
            XCTFail("422 must refuse")
        } catch let error as LicenseServiceError {
            XCTAssertEqual(error, .activationLimitReached(unconfirmedActivationName: nil))
            XCTAssertTrue(error.localizedDescription.contains("contact support"))
        } catch {
            XCTFail("Unexpected error \(error)")
        }
        XCTAssertNil(service.pendingActivation())
    }

    // MARK: LIC-06: email mismatch

    func testAnEmailMismatchNamesAMaskedExpectedAddressAndFreesTheSeat() async {
        let client = StubLicenseClient()
        client.activation = .success(instanceID: instanceID,
                                     identity: expectedIdentity(email: "jane.doe@privaterelay.appleid.com"))
        let service = makeService(store: MemorySecureStore(), client: client)
        await service.resolveInitialState()

        do {
            try await service.activate(key: licenseKey, email: "jane@gmail.com")
            XCTFail("A different email must refuse")
        } catch let error as LicenseServiceError {
            XCTAssertEqual(error, .emailMismatch(expectedHint: "j•••@privaterelay.appleid.com"))
            XCTAssertFalse(error.localizedDescription.contains("jane.doe"),
                           "The full purchase address is never shown to whoever holds the key.")
            XCTAssertTrue(error.suggestsSupport)
        } catch {
            XCTFail("Unexpected error \(error)")
        }
        XCTAssertEqual(client.deactivationRequests.count, 1)
    }

    func testMaskedEmailKeepsTheFirstLetterAndTheDomain() {
        XCTAssertEqual(LicenseServiceError.maskedEmail("Owner@Example.com"), "O•••@Example.com")
        XCTAssertEqual(LicenseServiceError.maskedEmail("no-at-sign"), "•••")
        XCTAssertEqual(LicenseServiceError.maskedEmail("@example.com"), "•••")
    }

    // MARK: LIC-08: a clock that ran ahead

    func testATrialEndedByAClockThatRanAheadCanBeRestoredOnce() async throws {
        let start = Date(timeIntervalSince1970: 2_000_000_000)
        let clock = MutableClock(start)
        let store = MemorySecureStore()
        let service = makeService(store: store, client: StubLicenseClient(), clock: clock)
        await service.resolveInitialState()

        clock.now = start.addingTimeInterval(400 * 86_400)   // set a year ahead by mistake
        await service.refreshIfPossible()
        XCTAssertEqual(service.state, .blocked(reason: .trialExpired))

        clock.now = start.addingTimeInterval(2 * 86_400)     // corrected: day three
        await service.refreshIfPossible()
        XCTAssertEqual(service.state, .blocked(reason: .trialExpired),
                       "Correcting the clock alone does not reopen the trial.")
        XCTAssertTrue(service.canRestoreTrialAfterClockError)

        XCTAssertTrue(service.restoreTrialAfterClockError())
        XCTAssertEqual(service.state, .trial(remaining: 5))

        clock.now = start.addingTimeInterval(400 * 86_400)
        await service.refreshIfPossible()
        clock.now = start.addingTimeInterval(3 * 86_400)
        await service.refreshIfPossible()
        XCTAssertFalse(service.canRestoreTrialAfterClockError, "The recovery is offered once per Mac.")
        XCTAssertFalse(service.restoreTrialAfterClockError())
        XCTAssertEqual(service.state, .blocked(reason: .trialExpired))
    }

    func testATrialThatReallyRanOutOffersNoClockRecovery() async {
        let start = Date(timeIntervalSince1970: 2_000_000_000)
        let clock = MutableClock(start)
        let service = makeService(store: MemorySecureStore(), client: StubLicenseClient(), clock: clock)
        await service.resolveInitialState()

        clock.now = start.addingTimeInterval(8 * 86_400)
        await service.refreshIfPossible()

        XCTAssertEqual(service.state, .blocked(reason: .trialExpired))
        XCTAssertFalse(service.canRestoreTrialAfterClockError,
                       "The clock still reads past the trial's end, so there is no clock error to fix.")
    }

    // MARK: LIC-12 and LIC-17

    func testTrialHasEndedIsReadWithoutChangingState() async throws {
        let oldTrial = Date(timeIntervalSince1970: 1_000_000_000)
        let store = try activatedStore(trialStart: oldTrial)
        let client = StubLicenseClient()
        client.validation = .valid
        let service = makeService(store: store, client: client)
        await service.resolveInitialState()

        XCTAssertTrue(service.trialHasEnded)
        XCTAssertEqual(service.state, .licensed)
        XCTAssertNil(store.string(for: .trialExpired), "Reading must not write the expiry flag.")

        let fresh = makeService(store: MemorySecureStore(), client: StubLicenseClient())
        await fresh.resolveInitialState()
        XCTAssertFalse(fresh.trialHasEnded)
    }

    func testReevaluatingAfterWakeBlocksATrialThatRanOutDuringSleep() async {
        let start = Date(timeIntervalSince1970: 2_000_000_000)
        let clock = MutableClock(start.addingTimeInterval(6 * 86_400 + 23 * 3_600))
        let store = MemorySecureStore(values: [
            LicenseStorageKey.trialStart.rawValue: try! JSONEncoder().encode(start)
        ])
        let service = makeService(store: store, client: StubLicenseClient(), clock: clock)
        await service.resolveInitialState()
        XCTAssertEqual(service.state, .trial(remaining: 1))

        clock.now = start.addingTimeInterval(7 * 86_400 + 60)   // the lid opens past the end
        service.reevaluateTrial()

        XCTAssertEqual(service.state, .blocked(reason: .trialExpired))
    }

    func testReevaluatingNeverTouchesALicensedMac() async throws {
        let store = try activatedStore(trialStart: Date(timeIntervalSince1970: 1_000_000_000))
        let client = StubLicenseClient()
        client.validation = .valid
        let service = makeService(store: store, client: client)
        await service.resolveInitialState()

        service.reevaluateTrial()

        XCTAssertEqual(service.state, .licensed)
    }

    // MARK: LIC-02: grace for running work

    func testRunningWorkGetsTenMinutesAfterABlockAndNoMore() {
        let start = Date(timeIntervalSince1970: 2_000_000_000)
        let grace = LicenseBlockGrace(startedAt: start)

        XCTAssertEqual(grace.step(runningWork: 2, now: start), .keepWaiting)
        XCTAssertEqual(grace.minutesRemaining(now: start), 10)
        XCTAssertEqual(grace.step(runningWork: 1, now: start.addingTimeInterval(599)), .keepWaiting)
        XCTAssertEqual(grace.minutesRemaining(now: start.addingTimeInterval(599)), 1)
        XCTAssertEqual(grace.step(runningWork: 1, now: start.addingTimeInterval(600)), .deadlineReached)
        XCTAssertEqual(grace.step(runningWork: 0, now: start.addingTimeInterval(30)), .finished)
        XCTAssertEqual(grace.step(runningWork: 0, now: start.addingTimeInterval(900)), .finished,
                       "Work that ended on its own is never reported as stopped.")
    }

    func testInvalidStoredLicenseIsBlockedAfterAuthoritativeValidation() async throws {
        let store = try activatedStore(trialStart: Date(timeIntervalSince1970: 1_000_000_000))
        let client = StubLicenseClient()
        client.validation = .invalid(error: "The license key has been disabled.")
        let service = makeService(store: store, client: client)

        await service.resolveInitialState()

        XCTAssertEqual(service.state, .blocked(reason: .licenseInvalid))
        XCTAssertEqual(store.string(for: .validationResult), "invalid")
    }

    func testOfflineValidationRetainsPreviouslyActivatedPerpetualLicense() async throws {
        let store = try activatedStore()
        let client = StubLicenseClient()
        client.validationError = URLError(.notConnectedToInternet)
        let service = makeService(store: store, client: client)

        await service.resolveInitialState()

        XCTAssertEqual(service.state, .licensed)
        XCTAssertEqual(store.string(for: .validationResult), "valid")
    }

    func testReactivatingAnAlreadyActivatedMacReusesItsSeat() async throws {
        let store = try activatedStore()
        let client = StubLicenseClient()
        client.validation = .valid
        client.activation = .success(instanceID: "lki_second", identity: expectedIdentity())
        let service = makeService(store: store, client: client)
        await service.resolveInitialState()

        try await service.activate(key: licenseKey, email: "owner@example.com")

        XCTAssertEqual(service.state, .licensed)
        XCTAssertEqual(store.string(for: .instanceID), instanceID,
                       "A Mac that already holds a valid activation must not take a second seat.")
        XCTAssertTrue(client.deactivationRequests.isEmpty)
    }

    func testReenteringTheHeldKeyWhileDodoIsUnreachableNeverTakesASecondSeat() async throws {
        let store = try activatedStore()
        let client = StubLicenseClient()
        client.validationError = URLError(.timedOut)
        client.activation = .success(instanceID: "lki_second", identity: expectedIdentity())
        let service = makeService(store: store, client: client)
        await service.resolveInitialState()

        await XCTAssertThrowsErrorAsync {
            try await service.activate(key: self.licenseKey, email: "owner@example.com")
        }

        XCTAssertTrue(client.activationNames.isEmpty,
                      "An unanswered validation must not fall through to a fresh activation.")
        XCTAssertEqual(store.string(for: .instanceID), instanceID)
    }

    func testARevertedActivationWhoseReleaseIsLostIsRetriedOnTheNextLaunch() async {
        let store = MemorySecureStore()
        let client = StubLicenseClient()
        client.activation = .success(
            instanceID: "lki_new",
            identity: .init(productID: "pdt_someone_else", customerEmail: "owner@example.com")
        )
        client.deactivationError = URLError(.networkConnectionLost)
        let service = makeService(store: store, client: client)
        await service.resolveInitialState()

        await XCTAssertThrowsErrorAsync {
            try await service.activate(key: self.licenseKey, email: "owner@example.com")
        }
        XCTAssertEqual(service.pendingSeatReleases(),
                       [PendingSeatRelease(key: licenseKey, instanceID: "lki_new")])

        client.deactivationError = nil
        client.deactivation = .success
        let relaunched = makeService(store: store, client: client)
        await relaunched.resolveInitialState()
        XCTAssertTrue(relaunched.pendingSeatReleases().isEmpty)
    }

    func testAnEmailMismatchWhoseReleaseIsLostIsRemembered() async {
        let client = StubLicenseClient()
        client.activation = .success(instanceID: "lki_new", identity: expectedIdentity(email: "a@example.com"))
        client.deactivationError = URLError(.timedOut)
        let service = makeService(store: MemorySecureStore(), client: client)
        await service.resolveInitialState()

        await XCTAssertThrowsErrorAsync {
            try await service.activate(key: self.licenseKey, email: "b@example.com")
        }
        XCTAssertEqual(service.pendingSeatReleases(),
                       [PendingSeatRelease(key: licenseKey, instanceID: "lki_new")])
    }

    func testTrialDayCountRefreshesWhenTheShownDayCountDrops() {
        let day: TimeInterval = 86_400
        XCTAssertEqual(LicenseService.trialDayCountRefreshDelay(remaining: 3.5 * day), 0.5 * day)
        XCTAssertEqual(LicenseService.trialDayCountRefreshDelay(remaining: 3 * day), day)
        XCTAssertEqual(LicenseService.trialDayCountRefreshDelay(remaining: 7 * day), day)
        XCTAssertEqual(LicenseService.trialDayCountRefreshDelay(remaining: 0.25 * day), 0.25 * day,
                       "On the last day the refresh is the end of the trial.")
        XCTAssertEqual(LicenseService.trialDayCountRefreshDelay(remaining: 3 * day + 0.001), 1,
                       "A rounding remainder must not schedule a near-zero refresh.")
        XCTAssertEqual(LicenseService.trialDayCountRefreshDelay(remaining: 0), 0)
        XCTAssertEqual(LicenseService.trialDayCountRefreshDelay(remaining: 0.5), 0.5)
    }

    func testARefusedDifferentKeyKeepsTheHeldSeat() async throws {
        let store = try activatedStore()
        let client = StubLicenseClient()
        client.validation = .valid
        client.activation = .rejected(error: "That license key does not exist.")
        let service = makeService(store: store, client: client)
        await service.resolveInitialState()

        do {
            try await service.activate(key: "MISTYPED-KEY", email: "owner@example.com")
            XCTFail("A refused key must throw")
        } catch {}

        XCTAssertTrue(client.deactivationRequests.isEmpty,
                      "A mistyped key must never release the working license's seat.")
        XCTAssertEqual(store.string(for: .instanceID), instanceID)
        XCTAssertEqual(service.state, .licensed)
    }

    func testActivatingADifferentKeyReleasesTheHeldSeatAfterwards() async throws {
        let store = try activatedStore()
        let client = StubLicenseClient()
        client.validation = .valid
        client.deactivation = .success
        client.activation = .success(instanceID: "lki_second", identity: expectedIdentity())
        let service = makeService(store: store, client: client)
        await service.resolveInitialState()

        try await service.activate(key: "ANOTHER-KEY", email: "owner@example.com")

        XCTAssertEqual(client.deactivationRequests.first,
                       .init(key: licenseKey, instanceID: instanceID))
        XCTAssertEqual(store.string(for: .instanceID), "lki_second")
    }

    func testAnOldSeatThatCouldNotBeReleasedIsRetriedOnTheNextLaunch() async throws {
        let store = try activatedStore()
        let client = StubLicenseClient()
        client.validation = .valid
        client.activation = .success(instanceID: "lki_second", identity: expectedIdentity())
        client.deactivationError = URLError(.notConnectedToInternet)
        let service = makeService(store: store, client: client)
        await service.resolveInitialState()

        try await service.activate(key: "ANOTHER-KEY", email: "owner@example.com")
        XCTAssertEqual(service.pendingSeatReleases(),
                       [PendingSeatRelease(key: licenseKey, instanceID: instanceID)],
                       "An old seat Dodo never heard about must be remembered, not orphaned.")

        // Still offline at the next launch: the seat stays pending.
        let stillOffline = makeService(store: store, client: client)
        await stillOffline.resolveInitialState()
        XCTAssertEqual(stillOffline.pendingSeatReleases().count, 1)

        // Online again: Dodo answers and the record is dropped.
        client.deactivationError = nil
        client.deactivation = .success
        client.deactivationRequests = []
        let relaunched = makeService(store: store, client: client)
        await relaunched.resolveInitialState()
        XCTAssertEqual(client.deactivationRequests, [.init(key: licenseKey, instanceID: instanceID)])
        XCTAssertTrue(relaunched.pendingSeatReleases().isEmpty)
        XCTAssertEqual(store.string(for: .instanceID), "lki_second")
    }

    func testAReleasedOldSeatLeavesNothingPending() async throws {
        let store = try activatedStore()
        let client = StubLicenseClient()
        client.validation = .valid
        client.deactivation = .success
        client.activation = .success(instanceID: "lki_second", identity: expectedIdentity())
        let service = makeService(store: store, client: client)
        await service.resolveInitialState()

        try await service.activate(key: "ANOTHER-KEY", email: "owner@example.com")

        XCTAssertTrue(service.pendingSeatReleases().isEmpty)
    }

    func testDeactivatingCurrentMacClearsLicenseAndReturnsExpiredTrialToBlocked() async throws {
        let oldTrial = Date(timeIntervalSince1970: 1_000_000_000)
        let store = try activatedStore(trialStart: oldTrial)
        let client = StubLicenseClient()
        client.validationError = URLError(.notConnectedToInternet)
        client.deactivation = .success
        let service = makeService(store: store, client: client)
        await service.resolveInitialState()
        XCTAssertEqual(service.state, .licensed)

        try await service.deactivateCurrentMac()

        XCTAssertEqual(service.state, .blocked(reason: .trialExpired))
        XCTAssertNil(store.string(for: .licenseKey))
        XCTAssertNil(store.string(for: .instanceID))
        XCTAssertEqual(client.deactivationRequests.first?.instanceID, instanceID)
    }

    func testLocalStartupGateNeverStartsCapabilitiesWhileCheckingOrBlocked() {
        XCTAssertFalse(LicenseState.checking.allowsProductServices)
        XCTAssertFalse(LicenseState.blocked(reason: .trialExpired).allowsProductServices)
        XCTAssertTrue(LicenseState.trial(remaining: 1).allowsProductServices)
        XCTAssertTrue(LicenseState.licensed.allowsProductServices)
    }

    func testOnlyABlockedLicenseStateRequestsRestrictedSettings() {
        XCTAssertFalse(LicenseState.checking.shouldPresentRestrictedSettings)
        XCTAssertFalse(LicenseState.trial(remaining: 1).shouldPresentRestrictedSettings)
        XCTAssertFalse(LicenseState.licensed.shouldPresentRestrictedSettings)
        XCTAssertTrue(LicenseState.blocked(reason: .trialExpired).shouldPresentRestrictedSettings)
    }

    func testOnlyABlockedStateRestrictsSettingsToAbout() {
        XCTAssertFalse(LicenseState.checking.shouldRestrictSettingsToAbout)
        XCTAssertFalse(LicenseState.trial(remaining: 1).shouldRestrictSettingsToAbout)
        XCTAssertFalse(LicenseState.licensed.shouldRestrictSettingsToAbout)
        XCTAssertTrue(LicenseState.blocked(reason: .trialExpired).shouldRestrictSettingsToAbout)
    }

    func testOnlyAnActiveTrialExposesItsRemainingDaysToTheMenu() {
        XCTAssertEqual(LicenseState.trial(remaining: 7).trialDaysRemaining, 7)
        XCTAssertNil(LicenseState.checking.trialDaysRemaining)
        XCTAssertNil(LicenseState.licensed.trialDaysRemaining)
        XCTAssertNil(LicenseState.blocked(reason: .trialExpired).trialDaysRemaining)
    }

    func testAsyncProductEffectsRequireLiveEntitlementAndUncancelledTask() {
        XCTAssertTrue(LicenseState.trial(remaining: 1)
            .allowsAsyncProductEffect(isCancelled: false))
        XCTAssertTrue(LicenseState.licensed
            .allowsAsyncProductEffect(isCancelled: false))
        XCTAssertFalse(LicenseState.licensed
            .allowsAsyncProductEffect(isCancelled: true))
        XCTAssertFalse(LicenseState.checking
            .allowsAsyncProductEffect(isCancelled: false))
        XCTAssertFalse(LicenseState.blocked(reason: .trialExpired)
            .allowsAsyncProductEffect(isCancelled: false))
    }

    func testBlockedRuntimeSuspensionExecutesEveryRequiredOutcome() {
        var outcomes: [String] = []
        let suspension = ProductRuntimeSuspension(
            cancelModelWork: { outcomes.append("model") },
            cancelAgentWork: { outcomes.append("agent") },
            closeProductWindows: { outcomes.append("windows") },
            removeProductEntryPoints: { outcomes.append("entry-points") },
            presentRestrictedSettings: { outcomes.append("restricted-settings") }
        )

        suspension.execute()

        XCTAssertEqual(outcomes, [
            "model", "agent", "windows", "entry-points", "restricted-settings"
        ], "Restricted Settings must be presented last so the window teardown cannot close it.")
    }

    func testHeadlessSnapshotPersistsExpiryBeforeRefusingProductService() throws {
        let start = Date(timeIntervalSince1970: 2_000_000_000)
        let store = MemorySecureStore(values: [
            LicenseStorageKey.trialStart.rawValue: try JSONEncoder().encode(start)
        ])

        let state = LicenseService.localEntitlementSnapshot(
            configuration: configuration,
            store: store,
            now: start.addingTimeInterval(7 * 86_400),
            hasLocalDevelopmentEntitlement: false
        )

        XCTAssertEqual(state, .blocked(reason: .trialExpired))
        XCTAssertEqual(store.string(for: .trialExpired), "true",
                       "Clock rollback must not reopen an expired headless entitlement.")
    }

    func testLegacySecretIsDeletedOnlyAfterSuccessfulKeychainWrite() throws {
        let legacy = MemoryLegacyStore(values: ["api_key.openrouter": "sk-old"])
        let secure = MemorySecureStore()

        let migrated = try SecureValueMigration.value(
            forKey: "api_key.openrouter", legacy: legacy, secure: secure)

        XCTAssertEqual(migrated, "sk-old")
        XCTAssertEqual(secure.rawString(forKey: "api_key.openrouter"), "sk-old")
        XCTAssertNil(legacy.string(forKey: "api_key.openrouter"))
    }

    func testFailedKeychainWriteLeavesLegacySecretIntact() {
        let legacy = MemoryLegacyStore(values: ["aux_key.exa": "exa-old"])
        let secure = MemorySecureStore()
        secure.writeError = TestError.writeFailed

        XCTAssertThrowsError(try SecureValueMigration.value(
            forKey: "aux_key.exa", legacy: legacy, secure: secure))
        XCTAssertEqual(legacy.string(forKey: "aux_key.exa"), "exa-old")
    }

    func testLicensingConfigurationRejectsMissingIdentityAndNonHTTPSCheckout() throws {
        let valid = Data("""
        {"licensing":{"checkoutURL":"https://notch.example.com/buy","productID":"pdt_notchflow","environment":"test"}}
        """.utf8)
        XCTAssertEqual(try LicensingConfiguration.load(from: valid), configuration)

        XCTAssertThrowsError(try LicensingConfiguration.load(from: Data("""
        {"licensing":{"checkoutURL":"http://notch.example.com/buy","productID":"pdt_notchflow","environment":"test"}}
        """.utf8)))
        XCTAssertThrowsError(try LicensingConfiguration.load(from: Data("""
        {"licensing":{"checkoutURL":"https://notch.example.com/buy","productID":"1333817","environment":"test"}}
        """.utf8)))
        XCTAssertThrowsError(try LicensingConfiguration.load(from: Data("""
        {"licensing":{"checkoutURL":"https://notch.example.com/buy","productID":"pdt_notchflow","environment":"staging"}}
        """.utf8)))
        XCTAssertEqual(LicensingConfiguration.Environment.live.apiBaseURL.host, "live.dodopayments.com")
        XCTAssertEqual(LicensingConfiguration.Environment.test.apiBaseURL.host, "test.dodopayments.com")
    }

    private func makeService(
        store: MemorySecureStore,
        client: StubLicenseClient,
        clock: MutableClock = MutableClock(Date(timeIntervalSince1970: 2_000_000_000)),
        hasLocalDevelopmentEntitlement: Bool = false
    ) -> LicenseService {
        let installID = installID
        return LicenseService(
            configuration: configuration,
            store: store,
            client: client,
            now: { clock.now },
            makeInstallID: { installID },
            hasLocalDevelopmentEntitlement: hasLocalDevelopmentEntitlement
        )
    }

    private func activatedStore(trialStart: Date = Date(timeIntervalSince1970: 1_999_999_000)) throws -> MemorySecureStore {
        MemorySecureStore(values: [
            LicenseStorageKey.trialStart.rawValue: try JSONEncoder().encode(trialStart),
            LicenseStorageKey.licenseKey.rawValue: Data(licenseKey.utf8),
            LicenseStorageKey.instanceID.rawValue: Data(instanceID.utf8),
            LicenseStorageKey.installID.rawValue: Data(installID.uuidString.utf8),
            LicenseStorageKey.validationResult.rawValue: Data("valid".utf8)
        ])
    }

    private func expectedIdentity(email: String = "owner@example.com") -> LicenseIdentity {
        LicenseIdentity(productID: "pdt_notchflow", customerEmail: email)
    }
}

private final class MutableClock: @unchecked Sendable {
    var now: Date
    init(_ now: Date) { self.now = now }
}

private enum TestError: Error { case writeFailed }

private final class MemorySecureStore: SecureValueStoring, @unchecked Sendable {
    private var values: [String: Data]
    var writeError: Error?

    init(values: [String: Data] = [:]) { self.values = values }

    func data(forKey key: String) throws -> Data? { values[key] }

    func set(_ data: Data, forKey key: String) throws {
        if let writeError { throw writeError }
        values[key] = data
    }

    func removeValue(forKey key: String) throws { values.removeValue(forKey: key) }

    func rawString(forKey key: String) -> String? {
        values[key].map { String(decoding: $0, as: UTF8.self) }
    }

    func string(for key: LicenseStorageKey) -> String? { rawString(forKey: key.rawValue) }
}

private final class MemoryLegacyStore: LegacyValueStoring {
    private var values: [String: String]
    init(values: [String: String]) { self.values = values }
    func string(forKey key: String) -> String? { values[key] }
    func removeValue(forKey key: String) { values.removeValue(forKey: key) }
}

private final class StubLicenseClient: LicenseClient, @unchecked Sendable {
    struct DeactivationRequest: Equatable { let key: String; let instanceID: String }

    var activation: LicenseActivationResult = .rejected(error: "Not configured")
    var validation: LicenseValidationResult = .invalid(error: "Not configured")
    var deactivation: LicenseDeactivationResult = .rejected(error: "Not configured")
    var validationError: Error?
    var deactivationError: Error?
    var deactivationRequests: [DeactivationRequest] = []
    var activationError: Error?
    var activationNames: [String] = []

    func activate(key: String, instanceName: String) async throws -> LicenseActivationResult {
        activationNames.append(instanceName)
        if let activationError { throw activationError }
        return activation
    }

    func validate(key: String, instanceID: String) async throws -> LicenseValidationResult {
        if let validationError { throw validationError }
        return validation
    }

    func deactivate(key: String, instanceID: String) async throws -> LicenseDeactivationResult {
        deactivationRequests.append(.init(key: key, instanceID: instanceID))
        if let deactivationError { throw deactivationError }
        return deactivation
    }
}

@MainActor
private func XCTAssertThrowsErrorAsync(
    _ expression: @MainActor () async throws -> Void,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        try await expression()
        XCTFail("Expected expression to throw", file: file, line: line)
    } catch { }
}
