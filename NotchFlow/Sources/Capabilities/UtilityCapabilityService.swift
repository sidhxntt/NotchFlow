import AVFoundation
import Combine
import CoreLocation
import EventKit
import Foundation

@MainActor
final class UtilityCapabilityService: ObservableObject {
    static let shared = UtilityCapabilityService()
    @Published private(set) var calendarPermission: CapabilityPermission = .unknown
    @Published private(set) var webcamPermission: CapabilityPermission = .unknown
    @Published private(set) var upcomingEvents: [EKEvent] = []
    @Published private(set) var webcamSession: AVCaptureSession?

    /// The current conditions shown under the clock. Nil until the first fetch
    /// lands (or forever, if Location was never granted) — the header simply
    /// omits the line, rather than showing a placeholder that never fills in.
    @Published private(set) var weather: WeatherSnapshot?

    private let eventStore = EKEventStore()

    /// Last reading, so the line is populated the instant the panel opens instead
    /// of after a network round-trip. Weather an hour old is not shown.
    private static let weatherCacheKey = "notchflow.weather.snapshot.v1"
    private var weatherFetchInFlight = false
    private var authorizationWatch: AnyCancellable?
    /// Calendar refresh triggers. The list used to be read once at launch, so a
    /// notch left running over a weekend still showed Friday's events on Sunday.
    private var calendarObservers: [NSObjectProtocol] = []
    /// The write-only → full upgrade is asked once per launch. Asking can itself
    /// post `EKEventStoreChanged`, which refreshes — and would ask again.
    private var didRequestFullCalendarAccess = false

    init() {
        let center = NotificationCenter.default
        for name in [Notification.Name.EKEventStoreChanged, .NSCalendarDayChanged] {
            calendarObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in await self?.refreshCalendar() }
            })
        }
        // The Location prompt is answered asynchronously, and by then the pane's
        // `.task` has long since finished. Without this the weather would only
        // appear the NEXT time you opened Utilities, which reads as the grant not
        // having worked.
        authorizationWatch = WeatherLocationProvider.shared.$authorization
            .removeDuplicates()
            .sink { [weak self] status in
                guard status == .authorized || status == .authorizedAlways else { return }
                Task { @MainActor in await self?.refreshWeather() }
            }
    }

    /// What the Utilities pane runs each time it appears. Calendar and Location
    /// both ask on first use, and on a first open the two system dialogs used to
    /// stack over the notch at once. So the pane asks for one per appearance:
    /// Calendar first, and Location on a later visit once Calendar is answered.
    func refreshForPane() async {
        let defersWeather = Self.defersWeatherPrompt(
            calendarStatus: EKEventStore.authorizationStatus(for: .event),
            fullAccessUpgradeAsked: didRequestFullCalendarAccess,
            locationStatus: WeatherLocationProvider.shared.authorization)
        guard !defersWeather else {
            await refreshCalendar(askIfNeeded: true)
            return
        }
        // Side by side, as before: neither waits on the other's network or
        // dialog when at most one of them can ask.
        async let weatherRefreshed: Void = refreshWeather()
        await refreshCalendar(askIfNeeded: true)
        await weatherRefreshed
    }

    /// Whether this appearance leaves the Location prompt for later, because
    /// `refreshCalendar(askIfNeeded: true)` is about to show the Calendar one.
    /// Mirrors when that call asks: a status not yet decided, or the one-time
    /// write-only → full upgrade.
    nonisolated static func defersWeatherPrompt(calendarStatus: EKAuthorizationStatus,
                                                fullAccessUpgradeAsked: Bool,
                                                locationStatus: CLAuthorizationStatus) -> Bool {
        guard locationStatus == .notDetermined else { return false }
        switch calendarStatus {
        case .notDetermined: return true
        case .writeOnly: return !fullAccessUpgradeAsked
        default: return false
        }
    }

    /// Re-read upcoming events. Only the pane that shows the calendar passes
    /// `askIfNeeded` (UTL-04): launch and the change observers read what access
    /// already allows and never raise the Calendar prompt, so a first launch
    /// asks for nothing until the user opens the place that uses it.
    func refreshCalendar(askIfNeeded: Bool = false) async {
        let status = EKEventStore.authorizationStatus(for: .event)
        if !askIfNeeded, status == .notDetermined || status == .writeOnly {
            upcomingEvents = []
            calendarPermission = .unknown
            return
        }
        switch status {
        case .fullAccess:
            calendarPermission = .authorized
            let now = Date()
            // From the start of today, so a meeting already in progress is still
            // listed; anything that has already ended is dropped below.
            let start = Calendar.current.startOfDay(for: now)
            let end = Calendar.current.date(byAdding: .day, value: 7, to: start)!
            upcomingEvents = eventStore.events(matching: eventStore.predicateForEvents(withStart: start, end: end, calendars: nil))
                .filter { $0.endDate > now }
                .sorted { $0.startDate < $1.startDate }
        case .writeOnly:
            // Write-only access can add events but cannot read them: EventKit
            // hands back redacted placeholders with no title, which is what drew
            // a card of bare "3:00 PM" rows. Ask once to upgrade; until then the
            // card says access is missing instead of showing ghosts.
            upcomingEvents = []
            guard !didRequestFullCalendarAccess else { calendarPermission = .denied; return }
            didRequestFullCalendarAccess = true
            let granted = (try? await eventStore.requestFullAccessToEvents()) ?? false
            calendarPermission = granted ? .authorized : .denied
            if granted { await refreshCalendar() }
        case .notDetermined:
            let granted = (try? await eventStore.requestFullAccessToEvents()) ?? false
            calendarPermission = granted ? .authorized : .denied
            if granted { await refreshCalendar() }
        case .denied, .restricted: calendarPermission = .denied
        @unknown default: calendarPermission = .unavailable
        }
    }

    /// Refresh the conditions if what we have is stale. Called when the
    /// utilities pane appears — not on a timer, because weather nobody is looking
    /// at is a network request nobody asked for.
    func refreshWeather(now: Date = Date()) async {
        if weather == nil { weather = Self.cachedWeather() }
        if let weather, weather.isFresh(at: now, lifetime: 15 * 60) { return }
        guard !weatherFetchInFlight else { return }
        weatherFetchInFlight = true
        defer { weatherFetchInFlight = false }

        // Ask in context, on the pane that actually shows the weather, rather
        // than at launch or buried in Settings. macOS only ever shows this dialog
        // once per app, so there is nothing to spam: after the first answer the
        // provider reports the recorded status and this is a no-op.
        let provider = WeatherLocationProvider.shared
        if provider.authorization == .notDetermined {
            provider.requestAuthorization()
            return  // The prompt is answered asynchronously; the next refresh picks it up.
        }
        guard let coordinate = await provider.currentCoordinate() else { return }
        guard let fetched = await WeatherService.fetch(latitude: coordinate.latitude,
                                                       longitude: coordinate.longitude,
                                                       now: now) else { return }
        weather = fetched
        cache(fetched)
    }

    private static func cachedWeather() -> WeatherSnapshot? {
        guard let data = UserDefaults.standard.data(forKey: weatherCacheKey),
              let snapshot = try? JSONDecoder().decode(WeatherSnapshot.self, from: data),
              snapshot.isFresh(at: Date()) else { return nil }
        return snapshot
    }

    private func cache(_ snapshot: WeatherSnapshot) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        UserDefaults.standard.set(data, forKey: Self.weatherCacheKey)
    }

    /// The meeting worth offering a Join button for: the next event that has a
    /// video link and starts within the window (or started moments ago).
    ///
    /// Computed rather than stored so it cannot go stale — the pane re-reads it
    /// every minute along with the clock, and a meeting that has drifted out of
    /// the window simply stops being returned.
    func imminentMeeting(now: Date = Date()) -> (event: EKEvent, link: MeetingLink)? {
        for event in upcomingEvents {
            guard let start = event.startDate else { continue }
            guard MeetingWindow.isImminent(start: start, now: now) else { continue }
            guard let link = MeetingLink.detect(url: event.url?.absoluteString,
                                                location: event.location,
                                                notes: event.notes) else { continue }
            return (event, link)
        }
        return nil
    }

    /// Why the preview is not showing when the user asked for it — the camera is
    /// held by another app, missing, or stopped with an error (UTL-06). Nil while
    /// the preview runs or was never asked for.
    @Published private(set) var webcamNotice: String?

    /// Bumped by every stop. A start that was still waiting on the permission
    /// prompt when the panel closed must not open the camera afterwards: nothing
    /// would be left on screen to close it, and the camera light would stay on.
    private var webcamGeneration = 0
    private var webcamErrorObserver: NSObjectProtocol?

    func startWebcam() async {
        webcamGeneration += 1
        let generation = webcamGeneration
        webcamNotice = nil
        let granted = await AVCaptureDevice.requestAccess(for: .video)
        // Closed (or restarted) while the prompt was up: stay off.
        guard generation == webcamGeneration else { return }
        guard granted else {
            webcamPermission = .denied
            // Without a line the Open button simply did nothing: macOS does not
            // ask again once access was refused.
            webcamNotice = "Allow camera access in System Settings → Privacy & Security → Camera."
            return
        }
        webcamPermission = .authorized
        guard let device = AVCaptureDevice.default(for: .video) else {
            webcamPermission = .unavailable
            webcamNotice = "No camera is connected."
            return
        }
        let session = AVCaptureSession()
        guard let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else {
            webcamPermission = .unavailable
            webcamNotice = "The camera is in use by another app, or is unavailable."
            return
        }
        session.addInput(input)
        session.startRunning()
        guard generation == webcamGeneration else {
            session.stopRunning()
            return
        }
        guard session.isRunning else {
            session.stopRunning()
            webcamNotice = "The camera is in use by another app, or is unavailable."
            return
        }
        webcamSession = session
        // A camera taken by another app (or unplugged) mid-preview stops the
        // session with a runtime error; drop the dead preview and say why.
        let sessionID = ObjectIdentifier(session)
        webcamErrorObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.webcamSession.map(ObjectIdentifier.init) == sessionID else { return }
                self.stopWebcam()
                self.webcamNotice = "The camera stopped. Another app may be using it."
            }
        }
    }

    /// Always safe to call: it turns a running preview off and cancels one that is
    /// still starting, so the camera light goes off whichever came first.
    func stopWebcam() {
        webcamGeneration += 1
        if let webcamErrorObserver {
            NotificationCenter.default.removeObserver(webcamErrorObserver)
            self.webcamErrorObserver = nil
        }
        webcamSession?.stopRunning()
        webcamSession = nil
        webcamNotice = nil
    }
}
