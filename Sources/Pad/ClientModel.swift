import AVFoundation
import SwiftUI
import Network
import UIKit
import os

struct DiscoveredHost: Identifiable {
    let id: String
    let name: String
    let endpoint: NWEndpoint
}

/// One way of reaching a Mac with a credential ready to use.
struct ConnectTarget {
    let endpoint: NWEndpoint
    /// What the user sees: the Mac's name or address.
    let label: String
    /// The address typed or remembered, if any (Bonjour-only targets have none until connected).
    let address: String?
    let serviceName: String?
    let key: PairingKey
    /// Only for nearby (Bonjour) Macs: try a USB/Ethernet route first.
    var cableFirst = false
    /// This iPad's own key for that Mac, if it has been issued one (build 37). Preferred over the password key.
    var device: PairingCredential? = nil
    var savedHostID: UUID? = nil
}

/// Asks several addresses at once whether SkyDesk answers there: a plain TCP connection to its port, closed at
/// once. Nothing is sent, so no password or key is involved. Main thread only.
final class AddressProbe {
    private var connections: [NWConnection] = []
    private var race = AddressRace(count: 0)
    private var generation = 0
    private var completion: ((Int?) -> Void)?
    func start(_ endpoints: [NWEndpoint], timeout: TimeInterval = 2.5, completion: @escaping (Int?) -> Void) {
        cancel()
        let generation = self.generation
        self.completion = completion
        race = AddressRace(count: endpoints.count)
        for (index, endpoint) in endpoints.enumerated() {
            let tcp = NWProtocolTCP.Options(); tcp.connectionTimeout = Int(timeout.rounded(.up))
            let connection = NWConnection(to: endpoint, using: NWParameters(tls: nil, tcp: tcp))
            connection.stateUpdateHandler = { [weak self] state in
                guard let self, self.generation == generation else { return }
                switch state {
                case .ready: self.report(self.race.answered(index))
                case .waiting: self.report(self.race.waiting(index))
                case .failed: self.report(self.race.failed(index))
                default: break
                }
            }
            connections.append(connection)
            connection.start(queue: .main)
        }
        scheduleFinish(after: timeout)
    }
    private func scheduleFinish(after delay: TimeInterval) {
        let generation = self.generation
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.generation == generation else { return }
            self.finish(self.race.best)
        }
    }
    private func report(_ step: AddressRace.Step) {
        switch step {
        case .wait: break
        case .waitBriefly: scheduleFinish(after: 0.35)
        case .choose(let choice): finish(choice)
        }
    }
    private func finish(_ choice: Int?) {
        guard let completion else { return }
        cancel()
        completion(choice)
    }
    func cancel() {
        generation += 1
        completion = nil
        connections.forEach { $0.stateUpdateHandler = nil; $0.cancel() }
        connections = []
    }
}

@MainActor
final class ClientModel: ObservableObject {
    @Published var hosts: [DiscoveredHost] = []
    @Published private(set) var recents = RecentHostList.load(from: .standard)
    @Published var manualHost = ""
    /// A nearby Mac chosen in the list that still needs a password.
    @Published var selectedHost = ""
    @Published var pairingText = ""
    @Published var status = ""
    @Published var connecting = false
    /// Set while an automatic connection runs (launch or return from background): shows the "Connecting" screen.
    @Published var autoConnectLabel: String?
    @Published var passwordNeeded = false
    /// The Mac refused this iPad's own key. The name of that Mac, while "pair again" is on offer.
    @Published var pairAgainOffer: String?
    private var pairAgainTarget: ConnectTarget?
    @Published var info: StreamInfo?
    /// Twice-a-second statistics live in their own object: publishing them from here re-rendered the whole toolbar,
    /// and an open More menu re-laid out under the pointer ("jumps around", 2026-11-13).
    let stats = StreamStatsModel()
    @Published var showTimingDetails = false
    @Published var textFocus = RemoteTextFocus.none
    @Published var keyboardWanted = false
    @Published var automaticKeyboard = UserDefaults.standard.object(forKey: "automaticKeyboard") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(automaticKeyboard, forKey: "automaticKeyboard")
            if !automaticKeyboard { keyboardWanted = false }
        }
    }
    @Published var sharpenText = UserDefaults.standard.object(forKey: "sharpenText") as? Bool ?? true {
        didSet { UserDefaults.standard.set(sharpenText, forKey: "sharpenText") }
    }
    /// Draw each frame as soon as it arrives when it can still make the next screen refresh (build 35).
    /// Off by default since build 38: on the real iPad (build 36, timer confirmed at 120 Hz) 94 of 123 frames drawn
    /// this way still missed the refresh they were aimed at, even with 7.5 ms to spare, and the display delay did
    /// not improve. iPadOS evidently wants a frame almost a whole refresh ahead. Kept as a switch for experiments.
    @Published var presentOnArrival = UserDefaults.standard.object(forKey: "presentOnArrival") as? Bool ?? false {
        didSet { UserDefaults.standard.set(presentOnArrival, forKey: "presentOnArrival") }
    }
    /// Receive video as UDP datagrams when the Mac offers it (build 38): a lost packet is asked for again at once
    /// instead of holding up everything behind it. TCP is used until UDP is up and whenever it stops working.
    /// Applies from the next connection.
    @Published var datagramVideo = UserDefaults.standard.object(forKey: "datagramVideo") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(datagramVideo, forKey: "datagramVideo")
            if oldValue != datagramVideo, info != nil { notice = "Applies the next time you connect." }
        }
    }
    /// "udp" while video is arriving as datagrams in this session, otherwise "tcp" (for the log and statistics).
    private var videoPath = "tcp"
    private var videoOrder: VideoDatagramReceiver?
    /// Ask the Mac for full colour detail (HEVC 4:4:4, build 36). Off by default: it uses more bitrate. Applies
    /// from the next connection.
    @Published var sharperColour = UserDefaults.standard.bool(forKey: "sharperColour") {
        didSet {
            UserDefaults.standard.set(sharperColour, forKey: "sharperColour")
            guard oldValue != sharperColour else { return }
            if sharperColour {
                UserDefaults.standard.set(false, forKey: Self.colourFailedKey)
                if !Self.canDecodeFullColour { notice = "This iPad's video decoder doesn't support 4:4:4, so the picture stays as it is." }
                else if info != nil { notice = "Sharper colour starts the next time you connect." }
            } else if info != nil { notice = "Applies the next time you connect." }
        }
    }
    private static let colourFailedKey = "sharperColourFailed"
    private static let canDecodeFullColour: Bool = {
        #if targetEnvironment(simulator)
        return false
        #else
        return HEVCDecoder.canDecode444()
        #endif
    }()
    /// A 4:4:4 session that has not shown a frame yet. If it ends that way, 4:4:4 is switched off so the next
    /// connection works again.
    private var fullColourUnproven = false
    @Published var preferCable = UserDefaults.standard.bool(forKey: "preferCable") {
        didSet { UserDefaults.standard.set(preferCable, forKey: "preferCable") }
    }
    /// The iPad draws the pointer itself (no network delay). On by default (user request, build 17); switchable live
    /// when the Mac supports StreamFeature.liveCursorToggle, otherwise from the next connection.
    @Published var localPointer = UserDefaults.standard.object(forKey: "localPointer") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(localPointer, forKey: "localPointer")
            guard oldValue != localPointer, let info else { return }
            // While the pointer is captured the Mac draws it; the new choice applies when it is released.
            if pointerCaptured { return }
            if (info.features ?? 0) & StreamFeature.liveCursorToggle != 0 {
                control?.send(.setLocalCursor(localPointer)); localCursorActive = localPointer
            } else { notice = "The pointer setting applies the next time you connect." }
        }
    }
    /// Size of the iPad-drawn pointer relative to the Mac's (a Mac-sized pointer looked tiny on the iPad).
    /// 1 = the Mac's own pointer size ("Medium", the default; user 2026-11-13). New key, so the earlier 2× default is dropped.
    @Published var pointerScale = UserDefaults.standard.object(forKey: "pointerSize") as? Double ?? 1 {
        didSet { UserDefaults.standard.set(pointerScale, forKey: "pointerSize") }
    }
    /// Make the iPad the Mac's only screen as soon as a session starts (user request 2026-11-13), as if the user had
    /// pressed "iPad only". The Mac's own keyboard or trackpad still brings its screen back, as before.
    @Published var startIPadOnly = UserDefaults.standard.object(forKey: "startIPadOnly") as? Bool ?? true {
        didSet { UserDefaults.standard.set(startIPadOnly, forKey: "startIPadOnly") }
    }
    /// What the current session actually does (negotiated at connect, then switched live).
    @Published var localCursorActive = false
    /// The pointer is captured for a game: the mouse or trackpad sends how far it moved, not where the pointer is
    /// (PointerCapture.swift). Off again whenever the session ends or SkyDesk leaves the screen.
    @Published private(set) var pointerCaptured = false
    var canCapturePointer: Bool { info?.inputEnabled == true && (info?.features ?? 0) & StreamFeature.relativeMouse != 0 }
    /// How far the Mac's pointer moves for a given movement of the captured mouse.
    @Published var capturedPointerSpeed = UserDefaults.standard.object(forKey: "capturedPointerSpeed") as? Double ?? 1 {
        didSet { UserDefaults.standard.set(capturedPointerSpeed, forKey: "capturedPointerSpeed") }
    }
    /// Capture by itself when the Mac reports that an app has taken the mouse, and release when it gives it back
    /// (build 48). The toolbar button and Control-Option-G still do it by hand.
    ///
    /// Off unless switched on (build 63, a new key so an earlier "on" is not carried over): it captured in
    /// ordinary use three times on 2026-11-17 ("it keeps entering game mode ... even when my mouse isn't
    /// captured"), each time with the Mac's pointer readings frozen for a moment, which a stalled Mac also does.
    @Published var autoCapturePointer = UserDefaults.standard.object(forKey: "autoCapturePointer63") as? Bool ?? false {
        didSet { UserDefaults.standard.set(autoCapturePointer, forKey: "autoCapturePointer63"); updatePointerCapture(announce: false) }
    }
    private var captureByHand = false
    /// The Mac's word on whether an app there holds the mouse (StreamFeature.pointerHeldSignal).
    private var macHoldsPointer = false
    /// The user released a capture the Mac asked for; it stays released until the app gives the mouse back.
    private var autoCaptureDeclined = false
    /// The toolbar button and Control-Option-G.
    func toggleGameMouse() {
        if pointerCaptured {
            captureByHand = false
            if macHoldsPointer { autoCaptureDeclined = true }
        } else {
            guard canCapturePointer else {
                notice = info?.inputEnabled == true ? "Update SkyDesk Host on the Mac to capture the mouse for games."
                                                    : "Remote input is off on the Mac, so the mouse can't be captured."
                return
            }
            captureByHand = true; autoCaptureDeclined = false
        }
        updatePointerCapture(announce: true)
    }
    private func notePointerHeld(_ held: Bool) {
        macHoldsPointer = held
        if !held { autoCaptureDeclined = false }
        updatePointerCapture(announce: held)
    }
    private func updatePointerCapture(announce: Bool) {
        let automatic = autoCapturePointer && macHoldsPointer && !autoCaptureDeclined
        let wanted = canCapturePointer && !inBackground && (captureByHand || automatic)
        guard wanted != pointerCaptured else { return }
        pointerCaptured = wanted
        // The iPad no longer knows where the Mac's pointer is, so the Mac draws it into the picture meanwhile
        // (and a game that hides it hides it there too). The user's own choice comes back on release.
        if localPointer, let info, (info.features ?? 0) & StreamFeature.liveCursorToggle != 0 {
            control?.send(.setLocalCursor(!wanted)); localCursorActive = !wanted
        }
        guard announce else { return }
        if wanted { notice = (captureByHand ? "Mouse captured for games." : "The Mac app took the mouse, so it is captured.") + " Control-Option-G or the toolbar releases it." }
        else if !macHoldsPointer || autoCaptureDeclined { notice = "Mouse released." }
    }
    @Published var syncClipboard = UserDefaults.standard.object(forKey: "syncClipboard") as? Bool ?? true {
        didSet { UserDefaults.standard.set(syncClipboard, forKey: "syncClipboard") }
    }
    /// Play the Mac's sound here (build 34). Switchable during a session when the Mac offers sound.
    @Published var playMacSound = UserDefaults.standard.object(forKey: "playMacSound") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(playMacSound, forKey: "playMacSound")
            guard oldValue != playMacSound, info != nil else { return }
            if playMacSound {
                if soundOffered, let target = activeTarget {
                    openAudio(endpoint: target.endpoint, credential: activeCredential ?? .password(target.key), session: token)
                }
                else { notice = "This Mac isn't sending sound. Update SkyDesk on the Mac, or switch sound on in its Display & quality settings." }
            } else { closeAudio() }
        }
    }
    /// The Mac agreed to send sound in this session.
    var soundOffered: Bool { (info?.features ?? 0) & StreamFeature.audio != 0 }
    private var audioChannel: SecureChannel?
    private var micChannel: SecureChannel?
    private var micCapture: MicCapture?
    /// Send this iPad's microphone to the Mac (build 50). Never remembered: it is off whenever SkyDesk starts and
    /// whenever a session ends, so the microphone is only ever live because it was switched on in this session.
    @Published var sendMicrophone = false {
        didSet {
            guard oldValue != sendMicrophone else { return }
            if !sendMicrophone { closeMicrophone(); return }
            guard let info, (info.features ?? 0) & StreamFeature.microphone != 0 else {
                notice = "The Mac isn't set up to take a microphone. In SkyDesk Host: Display & quality › Let the iPad send its microphone; it needs a loopback sound device such as BlackHole."
                DispatchQueue.main.async { [weak self] in self?.sendMicrophone = false }
                return
            }
            startMicrophoneIfWanted()
            notice = "Microphone on. In the Mac app that should hear you, choose “\(info.microphoneName ?? "the loopback device")” as the microphone."
        }
    }
    var microphoneAvailable: Bool { (info?.features ?? 0) & StreamFeature.microphone != 0 }
    /// Set by the stream view: a few words about its drawing for the diagnostic log.
    var drawNote: (() -> String)?
    /// GPU seconds spent on drawing the stream so far (build 60).
    var drawGPUSeconds: (() -> Double?)?
    private var gpu = CPUMeter()
    private var audioPlayer: AudioPlayer?
    /// The iPad's volume as iPadOS reports it (build 62, user report 2026-11-16: "I turn it down and it turns
    /// itself back up", also with SkyDesk not in front). Every change is logged with SkyDesk's state at the time.
    private var volumeWatch: NSKeyValueObservation?
    private var volumeLog: [String] = []
    private func watchVolume() {
        guard volumeWatch == nil else { return }
        let session = AVAudioSession.sharedInstance()
        noteVolume(session.outputVolume, why: "start")
        volumeWatch = session.observe(\.outputVolume, options: [.new]) { [weak self] _, change in
            guard let value = change.newValue else { return }
            DispatchQueue.main.async { self?.noteVolume(value, why: "change") }
        }
    }
    private func noteVolume(_ value: Float, why: String) {
        let app: String
        switch UIApplication.shared.applicationState {
        case .active: app = "front"
        case .inactive: app = "inactive"
        default: app = "background"
        }
        let line = String(format: "volume %@ %.2f app=%@ sound=%@ ", why, value, app, audioPlayer == nil ? "off" : "on") + PadAudioSession.state
        // Sent now when connected; kept (the last 20) and sent on the next connection otherwise.
        if let control, (info?.features ?? 0) & StreamFeature.clientStatsLog != 0 { control.send(.clientStats(line)) }
        else { volumeLog.append(Self.clock() + " " + line); if volumeLog.count > 20 { volumeLog.removeFirst() } }
    }
    private static func clock() -> String {
        let formatter = DateFormatter(); formatter.dateFormat = "HH:mm:ss"; return formatter.string(from: Date())
    }
    /// Newest first.
    @Published var transfers: [FileTransferEngine.Progress] = []
    @Published var filesReady = false
    /// A newer iPad build the Mac can install over Wi-Fi.
    @Published var updateBuild: Int?
    enum UpdateState: Equatable { case idle, preparing, needsCertificate, certificateArrived, installing, failed(String) }
    @Published var updateState = UpdateState.idle
    static let ownBuild = Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? 0
    private var clipboard: ClipboardSync?
    private var files: SecureChannel?
    private var fileEngine: FileTransferEngine?
    /// Files shared to SkyDesk before a Mac was connected; sent as soon as the file channel opens.
    private(set) var staging = FileStaging()
    static let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    private static let outbox = FileManager.default.temporaryDirectory.appendingPathComponent("Outbox", isDirectory: true)
    @Published var showStats = UserDefaults.standard.object(forKey: "showStats") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showStats, forKey: "showStats") }
    }
    /// The bitrate and delay figures in the bottom-right corner (build 55: can be hidden from More).
    @Published var showSmallStats = UserDefaults.standard.object(forKey: "showSmallStats") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showSmallStats, forKey: "showSmallStats") }
    }
    /// "Double-tap the bar to put it back" is shown once, in the first session after a new install (not after an
    /// update: an install that has run before has `lastRunBuild` set).
    @Published var showRecenterTip = UserDefaults.standard.bool(forKey: ClientModel.recenterTipKey)
    static let recenterTipKey = "recenterTipPending"
    func recenterTipSeen() {
        showRecenterTip = false
        UserDefaults.standard.set(false, forKey: Self.recenterTipKey)
    }
    @Published var macDisplayBlanked = false
    @Published var changingMacDisplay = false
    @Published var networkSymbol = "network"
    @Published var networkDescription = "Network"
    @Published var lastTapRect: CGRect?
    @Published var remoteCursor: RemoteCursor?
    @Published var notice: String?
    @Published var mailbox = FrameMailbox()
    private var browser: NWBrowser?
    private var pathMonitor: NWPathMonitor?
    private var control: SecureChannel?
    private var video: SecureChannel?
    private var token = UUID()
    private var heartbeat: Timer?
    private var pinger: DispatchSourceTimer?
    private var connectedAt = Date()
    private var usingCable = false
    /// The session runs through a VPN tunnel (WireGuard and the like), so the toolbar shows that instead of Wi-Fi.
    private var usingVPN = false
    private var statsTick = 0
    // Usage (build 58): how long SkyDesk has been on screen since it was opened, the session's length, the
    // battery used in it and this app's processor use. Only read on the main thread.
    private static let opened = CACurrentMediaTime()
    private var onScreenBefore = 0.0
    private var onScreenSince: Double? = ClientModel.opened
    private var sessionStarted: Double?
    private var drain = BatteryDrain()
    private var cpu = CPUMeter()
    private var onScreen: Double { onScreenBefore + (onScreenSince.map { CACurrentMediaTime() - $0 } ?? 0) }
    private var awaitingTextFocus = false
    private var activeTarget: ConnectTarget?
    /// Where to reconnect when the app returns to the foreground.
    private var resumeTarget: ConnectTarget?
    private var autoDeadline: Date?
    private var autoDeadlineWork: DispatchWorkItem?
    private var inBackground = false
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var videoQueue: DispatchQueue?
    private var videoGate: VideoGate?
    private var decoder: HEVCDecoder?
    private var launched = false
    private var probe: AddressProbe?

    init() {
        // Read the install's history first: on a new install this marks the one-time tip as due.
        _ = Self.launchedNewBuild
        showRecenterTip = UserDefaults.standard.bool(forKey: Self.recenterTipKey)
        if recents.entries.isEmpty { manualHost = UserDefaults.standard.string(forKey: "lastManualHost") ?? "" }
    }

    // MARK: Launch and discovery

    /// First appearance: start discovery, then try the most recent Mac straight away.
    func launch() {
        browse()
        guard !launched else { return }
        launched = true
        connectToMostRecent()
    }
    /// Tries the newest remembered Mac that has a saved password; does nothing on a first launch.
    private func connectToMostRecent(using targets: [ConnectTarget]? = nil) {
        guard info == nil, !connecting, probe == nil else { return }
        let candidates = targets ?? automaticTargets
        guard let newest = candidates.first else { return }
        guard candidates.count > 1 else { start(newest, automatic: true); return }
        // Several remembered addresses (home Wi-Fi, a VPN address…): ask them all, use the newest that answers.
        autoConnectLabel = newest.label
        status = "Looking for \(newest.label)…"
        if autoDeadline == nil { armAutoDeadline(label: newest.label) }
        let probe = AddressProbe(); self.probe = probe
        probe.start(candidates.map(\.endpoint)) { [weak self] answered in
            guard let self, self.probe === probe else { return }
            self.probe = nil
            guard self.info == nil, !self.connecting else { return }
            let target = candidates[answered ?? 0]
            self.start(target, automatic: true, retryHost: target.savedHostID)
        }
    }
    /// Remembered Macs with a saved password, newest first.
    private var automaticTargets: [ConnectTarget] {
        recents.entries.compactMap { target(for: $0, allowLast: false) }
    }
    /// After a lost link or a return to the app: the address that just worked may be the wrong one now
    /// (left home, joined the VPN), so with several remembered addresses they are all asked again.
    private func reconnect(to target: ConnectTarget) {
        let candidates = automaticTargets
        if candidates.count > 1 {
            connectToMostRecent(using: candidates)
        } else {
            start(target, automatic: true)
        }
    }
    func browse() {
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjour(type: DeskNetwork.serviceType, domain: nil), using: .tcp)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor in
                guard let self else { return }
                self.hosts = results.compactMap { result in
                    if case .service(let name, let type, let domain, _) = result.endpoint {
                        return DiscoveredHost(id: "\(name).\(type).\(domain)", name: name, endpoint: result.endpoint)
                    }
                    return nil
                }.sorted { $0.name < $1.name }
            }
        }
        browser.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state { Task { @MainActor in self?.status = "Can't search for Macs (\(error.localizedDescription)). Type the address instead." } }
        }
        self.browser = browser; browser.start(queue: .main)
    }

    // MARK: Credentials and targets

    private func credential(for recent: RecentHost) -> PairingKey? {
        (try? PairingStore.load(account: recent.keychainAccount)) ?? nil
    }
    private var lastCredential: PairingKey? { (try? PairingStore.load(account: RecentHostList.lastCredentialAccount)) ?? nil }
    func hasCredential(_ recent: RecentHost) -> Bool { credential(for: recent) != nil || lastCredential != nil }

    private func target(for recent: RecentHost, allowLast: Bool = true) -> ConnectTarget? {
        guard let key = credential(for: recent) ?? (allowLast ? lastCredential : nil), let endpoint = Self.endpoint(recent.address) else { return nil }
        return ConnectTarget(endpoint: endpoint, label: recent.name, address: recent.address, serviceName: recent.serviceName, key: key,
                             device: recent.hostID.flatMap(Self.deviceCredential(host:)), savedHostID: recent.hostID)
    }
    /// This iPad's identifier in every Mac's list of paired iPads.
    static let deviceID: UUID = {
        if let text = UserDefaults.standard.string(forKey: "deviceID"), let id = UUID(uuidString: text) { return id }
        let id = UUID(); UserDefaults.standard.set(id.uuidString, forKey: "deviceID"); return id
    }()
    private static func deviceCredential(host: UUID) -> PairingCredential? {
        guard let key = (try? PairingStore.load(account: RecentHost.deviceKeyAccount(host: host))) ?? nil else { return nil }
        return .device(deviceID, key: key)
    }
    /// What the current session's connections authenticate with.
    private var activeCredential: PairingCredential?
    /// The session had to fall back to the password although this iPad holds a key for that Mac: ask for a new one.
    private var deviceKeyRefused = false
    static func endpoint(_ text: String) -> NWEndpoint? {
        var host = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { return nil }
        var port = DeskNetwork.port
        // "10.0.0.5:48772" or "My-Mac.local:48772"; bare IPv6 addresses contain several colons and are left alone.
        if host.filter({ $0 == ":" }).count == 1, let colon = host.lastIndex(of: ":"), let value = UInt16(host[host.index(after: colon)...]) {
            port = value; host = String(host[..<colon])
        }
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return nil }
        return .hostPort(host: NWEndpoint.Host(host), port: nwPort)
    }

    /// One tap on a remembered Mac.
    func connect(recent: RecentHost) {
        guard !connecting, info == nil else { return }
        if var target = target(for: recent) {
            // Prefer the Bonjour name when the Mac is visible nearby: it survives DHCP address changes.
            if let name = recent.serviceName, let nearby = hosts.first(where: { $0.name == name }) {
                target = ConnectTarget(endpoint: nearby.endpoint, label: recent.name, address: recent.address, serviceName: name, key: target.key,
                                       device: target.device)
            }
            start(target, automatic: false)
        } else {
            manualHost = recent.address; selectedHost = ""; askForPassword(recent.name)
        }
    }
    /// One tap on a nearby Mac.
    func connect(discovered host: DiscoveredHost) {
        guard !connecting, info == nil else { return }
        let known = recents.entry(serviceName: host.name)
        let saved = known.flatMap(credential(for:)) ?? lastCredential
        if let saved {
            var target = ConnectTarget(endpoint: host.endpoint, label: host.name, address: nil, serviceName: host.name, key: saved)
            target.device = known?.hostID.flatMap(Self.deviceCredential(host:))
            target.cableFirst = preferCable
            start(target, automatic: false)
        } else {
            selectedHost = host.id; manualHost = ""; askForPassword(host.name)
        }
    }
    private func askForPassword(_ name: String) {
        passwordNeeded = true
        status = "Enter the password shown in SkyDesk on \(name)."
    }
    /// The "Add a Mac" form: address (or a selected nearby Mac) plus the password.
    func connectFromForm() {
        guard !connecting, info == nil else { return }
        let address = manualHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let nearby = address.isEmpty ? hosts.first(where: { $0.id == selectedHost }) : nil
        let endpoint: NWEndpoint
        if let nearby { endpoint = nearby.endpoint }
        else if let typed = Self.endpoint(address) { endpoint = typed }
        else { status = "Type your Mac's address (shown in SkyDesk on the Mac)."; return }
        let label = nearby?.name ?? address
        let typed = pairingText
        if typed.isEmpty {
            guard let saved = lastCredential else { askForPassword(label); return }
            start(ConnectTarget(endpoint: endpoint, label: label, address: nearby == nil ? address : nil,
                                serviceName: nearby?.name, key: saved, cableFirst: nearby != nil && preferCable), automatic: false)
            return
        }
        do { try PairingPassword.validate(typed) } catch { status = error.localizedDescription; passwordNeeded = true; return }
        connecting = true; status = "Checking password…"; notice = nil
        let attempt = UUID(); token = attempt
        Task {
            let derived = await Task.detached(priority: .userInitiated) { try? PairingPassword.deriveKey(typed) }.value
            guard token == attempt else { return }
            connecting = false
            guard let derived else {
                staging.cancel()
                staging = FileStaging()
                status = "That password can't be used."
                return
            }
            start(ConnectTarget(endpoint: endpoint, label: label, address: nearby == nil ? address : nil,
                                serviceName: nearby?.name, key: derived, cableFirst: nearby != nil && preferCable), automatic: false)
        }
    }
    func forget(_ recent: RecentHost) {
        var list = recents
        if let removed = list.remove(id: recent.id) {
            PairingStore.delete(account: removed.keychainAccount)
            // The iPad's own key for that Mac goes with its last remembered address.
            if let host = removed.hostID, !list.entries.contains(where: { $0.hostID == host }) {
                PairingStore.delete(account: RecentHost.deviceKeyAccount(host: host))
            }
        }
        recents = list; list.save(to: .standard)
    }
    /// The user chose to pair again after the Mac refused this iPad's key: connect with the saved password key
    /// (the Mac then issues a new key). Without a saved password the form asks for it.
    func pairAgain() {
        guard let target = pairAgainTarget, !connecting, info == nil else { return }
        pairAgainOffer = nil; pairAgainTarget = nil
        open(target, cableFirst: false, passwordOnly: true)
    }
    /// Leaves the "Connecting" screen for the full connection screen.
    func cancelConnecting() {
        resumeTarget = nil
        endSession(reason: "Connection cancelled.")
    }

    // MARK: Session

    private func start(_ target: ConnectTarget, automatic: Bool, retryHost: UUID? = nil) {
        guard info == nil else { return }
        pairAgainOffer = nil; pairAgainTarget = nil
        probe?.cancel(); probe = nil
        if connecting { endSession(reason: nil) }
        if automatic {
            autoConnectLabel = target.label
            if autoDeadline == nil { armAutoDeadline(label: target.label) }
        }
        open(target, cableFirst: target.cableFirst, retryHost: retryHost)
    }
    /// True on the first launch of a new build (the Mac is usually restarting into its own update right then).
    private static let launchedNewBuild: Bool = {
        let last = UserDefaults.standard.integer(forKey: "lastRunBuild")
        UserDefaults.standard.set(ClientModel.ownBuild, forKey: "lastRunBuild")
        if last == 0 { UserDefaults.standard.set(true, forKey: recenterTipKey) }
        return last != 0 && last != ClientModel.ownBuild
    }()
    private var justUpdated = ClientModel.launchedNewBuild
    private func armAutoDeadline(label: String) {
        let seconds = AutoConnect.deadline(justUpdated: justUpdated)
        justUpdated = false
        let deadline = Date().addingTimeInterval(seconds)
        autoDeadline = deadline
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.autoDeadline == deadline, self.info == nil else { return }
                self.endSession(reason: "Couldn't reach \(label) within \(Int(seconds)) seconds. Is SkyDesk open on your Mac?")
            }
        }
        autoDeadlineWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }
    private func clearAutoDeadline() {
        autoDeadlineWork?.cancel(); autoDeadlineWork = nil; autoDeadline = nil; autoConnectLabel = nil
    }

    private func retry(_ target: ConnectTarget, host: UUID?, deadline: Date) {
        guard probe == nil, Date() < deadline else { return }
        guard let host else { open(target, cableFirst: false); return }
        let routes = recents.addresses(for: host).compactMap { self.target(for: $0, allowLast: false) }
        guard let timeout = AutoConnect.retryProbeTimeout(count: routes.count, remaining: deadline.timeIntervalSinceNow) else {
            if Date() < deadline { open(target, cableFirst: false, retryHost: host) }
            return
        }
        let probe = AddressProbe()
        self.probe = probe
        probe.start(routes.map(\.endpoint), timeout: timeout) { [weak self, weak probe] answer in
            guard let self, let probe, self.probe === probe else { return }
            self.probe = nil
            guard self.autoDeadline == deadline, Date() < deadline, !self.connecting, self.info == nil else { return }
            self.open(answer.map { routes[$0] } ?? target, cableFirst: false, retryHost: host)
        }
    }

    /// A USB cable between the iPad and the Mac is a sub-millisecond link, so it is tried before Wi-Fi when enabled.
    private func open(_ target: ConnectTarget, cableFirst: Bool, passwordOnly: Bool = false, retryHost: UUID? = nil) {
        YUVMetalRenderer.prepare()
        // This iPad's own key when it has one; the password key otherwise, or when the Mac refused the own key.
        let credential = (passwordOnly ? nil : target.device) ?? .password(target.key)
        let usingDeviceKey = credential.identity != PairingPassword.pskIdentity
        activeCredential = credential
        deviceKeyRefused = passwordOnly && target.device != nil
        let endpoint = target.endpoint
        let cableAttempt = cableFirst && target.serviceName != nil
        let parameters = { cableAttempt ? DeskNetwork.wiredParameters(credential: credential) : DeskNetwork.parameters(credentials: [credential]) }
        let session = UUID(); token = session
        activeTarget = target
        // Time the app spent suspended is not a hang: restart the watchdog's clock for the new session
        // (it reported "29211 s" after a night asleep, 2026-11-13 08:40).
        Breadcrumb.heartbeat()
        let display = Self.currentDisplay()
        let deviceName = UIDevice.current.name
        connecting = true; passwordNeeded = false; status = "Connecting to \(target.label)…"; notice = nil
        UIDevice.current.isBatteryMonitoringEnabled = true
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                guard let self, self.token == session else { return }
                if self.usingCable || self.usingVPN { return }
                let wifi = path.usesInterfaceType(.wifi)
                self.networkSymbol = path.status == .satisfied ? (wifi ? "wifi" : "network") : "wifi.slash"
                self.networkDescription = path.status == .satisfied ? (wifi ? "Wi-Fi connected" : "Network connected") : "Network unavailable"
            }
        }
        pathMonitor = monitor; monitor.start(queue: DispatchQueue(label: "skydesk.network-status"))
        let mailbox = FrameMailbox(); self.mailbox = mailbox
        // Off the main thread: frame acknowledgements and RTT pings must not wait behind UI and rendering work.
        let controlQueue = DispatchQueue(label: "skydesk.control", qos: .userInteractive)
        let control = SecureChannel(connection: NWConnection(to: endpoint, using: parameters()), queue: controlQueue,
                                    maxPendingBytes: 256 * 1024, failWhenWaiting: cableAttempt)
        let videoQueue = DispatchQueue(label: "skydesk.decode", qos: .userInteractive)
        let video = SecureChannel(connection: NWConnection(to: endpoint, using: parameters()), queue: videoQueue, failWhenWaiting: cableAttempt)
        self.control = control; self.video = video
        #if targetEnvironment(simulator)
        let decoder = HEVCDecoder(requireHardware: false)
        #else
        let decoder = HEVCDecoder()
        #endif
        let gate = VideoGate()
        self.videoQueue = videoQueue; self.videoGate = gate; self.decoder = decoder
        // Every frame passes through here in sequence order, whether it came whole over TCP or in pieces over UDP.
        let order = VideoDatagramReceiver(queue: videoQueue)
        videoOrder = order; videoPath = "tcp"
        var features = StreamFeature.idleGapFlags | StreamFeature.pauseVideo | StreamFeature.liveCursorToggle
            | StreamFeature.clipboardSync | StreamFeature.fileTransfer | StreamFeature.scrollMomentum | StreamFeature.remoteUpdate
            | StreamFeature.gestures | StreamFeature.audio | StreamFeature.deviceKeys | StreamFeature.updateSignals
            | StreamFeature.relativeMouse | StreamFeature.pointerHeldSignal | StreamFeature.microphone
        if localPointer { features |= StreamFeature.localCursor }
        if datagramVideo { features |= StreamFeature.datagramVideo }
        if sharperColour, Self.canDecodeFullColour, !UserDefaults.standard.bool(forKey: Self.colourFailedKey) { features |= StreamFeature.chroma444 }
        // Either transport completing TLS pins subsequent retries to this route.
        let authenticated = OSAllocatedUnfairLock(initialState: false)
        control.onReady = { [weak control] in
            authenticated.withLock { $0 = true }
            control?.send(.hello(Hello(session: session, role: .control, display: display, features: features, appBuild: Self.ownBuild,
                                       device: Self.deviceID, deviceName: deviceName)))
        }
        video.onReady = { [weak video] in
            authenticated.withLock { $0 = true }
            video?.send(.hello(Hello(session: session, role: .video)))
        }
        let statistics = mailbox.statistics
        control.onPacket = { [weak self, weak control] packet in
            let message: Result<ControlMessage, Error> = Result { try packet.controlMessage() }
            if case .success(.pong(let sent)) = message {
                // Timed on the transport queue so main-thread load is not reported as network delay.
                if !statistics.recordPong(sentAt: sent) { control?.close(reason: "Invalid heartbeat.") }
                return
            }
            DispatchQueue.main.async {
            guard let self, self.token == session else { return }
            Breadcrumb.mark("control:message"); defer { Breadcrumb.mark("control:end") }
            do {
                switch try message.get() {
                case .welcome(let info):
                    try info.validate()
                    self.info = info; self.connecting = false; self.status = "Connected"
                    self.sessionStarted = CACurrentMediaTime(); self.drain.reset(); self.cpu.reset(); self.gpu.reset()
                    if (info.features ?? 0) & StreamFeature.clientStatsLog != 0 {
                        self.control?.send(.clientStats(BatteryMonitor.diagnosis()))
                        for line in self.volumeLog { self.control?.send(.clientStats("earlier, at " + line)) }
                        self.volumeLog = []
                    }
                    self.watchVolume()
                    self.clearAutoDeadline()
                    if let path = control?.connection.currentPath {
                        switch LinkKind.of(interfaces: path.availableInterfaces.map(\.name), wifi: path.usesInterfaceType(.wifi),
                                           cellular: path.usesInterfaceType(.cellular)) {
                        case .vpn:
                            self.usingVPN = true
                            self.networkSymbol = "lock.shield"; self.networkDescription = "VPN connected"
                        case .cable:
                            self.usingCable = true
                            self.networkSymbol = "cable.connector"; self.networkDescription = "Cable connected"
                        case .wireless: break
                        }
                    }
                    self.remember(target, info: info, path: control?.connection.currentPath)
                    let agreed = info.features ?? 0
                    self.fullColourUnproven = agreed & StreamFeature.chroma444 != 0
                    self.localCursorActive = agreed & StreamFeature.localCursor != 0
                    if agreed & StreamFeature.clipboardSync != 0 {
                        // Baseline = the clipboard as it was when the user left SkyDesk, so something copied in
                        // another app meanwhile is still sent once after reconnecting.
                        let now = UIPasteboard.general.changeCount
                        self.clipboard = ClipboardSync(changeCount: self.pasteboardCountWhenLeft ?? now)
                        self.pasteboardCountWhenLeft = nil
                        self.checkClipboard()
                    }
                    if agreed & StreamFeature.fileTransfer != 0 { self.openFiles(endpoint: endpoint, credential: credential, session: session) }
                    else if !self.staging.waiting.isEmpty { self.rejectFiles(self.staging.drain()) }
                    if agreed & StreamFeature.audio != 0, self.playMacSound { self.openAudio(endpoint: endpoint, credential: credential, session: session) }
                    self.micEndpoint = (endpoint, credential, session)
                    self.startMicrophoneIfWanted()
                    // The Mac agreed to video over UDP: open the flow to the address this session is already using.
                    if agreed & StreamFeature.datagramVideo != 0, let remote = control?.connection.currentPath?.remoteEndpoint,
                       case .hostPort(let host, _) = remote, let port = NWEndpoint.Port(rawValue: DeskNetwork.datagramPort) {
                        let flow = NWConnection(host: host, port: port, using: DeskNetwork.datagramParameters(credentials: [credential]))
                        videoQueue.async { [weak order] in order?.attach(flow, session: session) }
                    }
                    // No key of this iPad's own for that Mac yet (or the Mac no longer accepts it): ask for one.
                    if agreed & StreamFeature.deviceKeys != 0, let host = info.hostID,
                       self.deviceKeyRefused || Self.deviceCredential(host: host) == nil {
                        control?.send(.deviceKeyRequest(DeviceKeyRequest(device: Self.deviceID, name: deviceName)))
                    }
                    UIApplication.shared.isIdleTimerDisabled = true
                    if AutoPadOnly.shouldStart(setting: self.startIPadOnly, supported: info.displayBlankingSupported == true) {
                        // A moment for the new iPad desktop to settle before it becomes the only display.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                            guard let self, self.token == session, self.info != nil, !self.macDisplayBlanked, !self.changingMacDisplay else { return }
                            self.toggleMacDisplay()
                        }
                    }
                    if self.inBackground { self.enterBackground() }
                case .clipboard(let text):
                    if var sync = self.clipboard {
                        // Automatic: copied on the Mac, ready to paste here. Silent, and never sent back.
                        guard text.utf8.count <= ClipboardSync.maxBytes else { throw DeskError.invalid("Clipboard text is too large.") }
                        if self.syncClipboard, sync.incoming(text) { self.writePasteboard(text) }
                        self.clipboard = sync
                    } else {
                        guard text.utf8.count <= 8192 else { throw DeskError.invalid("Clipboard exceeds 8 KiB.") }
                        UIPasteboard.general.string = text; self.notice = "Mac clipboard copied to iPad."
                    }
                case .textFocus(let focus):
                    guard focus.isValid else { throw DeskError.invalid("Invalid text-field position.") }
                    let changedField = focus.id != self.textFocus.id
                    self.textFocus = focus
                    if focus.rect == nil { self.keyboardWanted = false }
                    else if self.automaticKeyboard && (changedField || self.awaitingTextFocus) { self.keyboardWanted = true }
                    self.awaitingTextFocus = false
                case .cursor(let cursor):
                    guard cursor.isValid else { throw DeskError.invalid("Invalid pointer image.") }
                    self.remoteCursor = cursor
                case .deviceKey(let grant):
                    guard grant.isValid, grant.device == Self.deviceID, let host = self.info?.hostID, grant.host == host else {
                        throw DeskError.invalid("Unexpected key from the Mac.")
                    }
                    // Used from the next connection on; the password key stays saved as a fallback.
                    try PairingStore.save(PairingKey(data: grant.key), account: RecentHost.deviceKeyAccount(host: host))
                case .macDisplayBlanked(let blanked):
                    self.macDisplayBlanked = blanked; self.changingMacDisplay = false
                case .updateAvailable(let build):
                    if build > Self.ownBuild { self.updateBuild = build }
                case .updateReady(let manifest):
                    self.verifyAndInstall(manifest)
                case .updateDownload(let finished):
                    self.noteUpdateDownload(finished: finished)
                case .pointerHeld(let held):
                    self.notePointerHeld(held)
                case .failure(let reason):
                    self.changingMacDisplay = false
                    if self.updateState == .preparing { self.updateState = .failed(reason) }
                    if self.info == nil { self.clearAutoDeadline(); self.status = reason }
                    self.notice = reason
                default: throw DeskError.invalid("Unexpected host message.")
                }
            } catch { self.endSession(reason: error.localizedDescription) }
            }
        }
        video.onPacket = { [weak video, weak order] packet in
            guard packet.kind == .video, packet.payload.count >= 8 else { video?.close(reason: "Expected a video frame."); return }
            order?.insertReliable(frame: packet.payload.integer(at: 0, as: UInt64.self), bytes: packet.payload)
        }
        order.onReady = { [weak self] in
            DispatchQueue.main.async { guard let self, self.token == session else { return }; self.videoPath = "udp" }
        }
        order.onStopped = { [weak self, weak control] reason in
            // UDP did not come up, or stopped: the Mac sends everything outstanding over TCP and carries on there.
            control?.send(.datagramVideoStopped)
            control?.send(.clientStats("video over UDP stopped: " + String((reason ?? "closed").prefix(200))))
            DispatchQueue.main.async { guard let self, self.token == session else { return }; self.videoPath = "tcp" }
        }
        order.onFrame = { [weak video, weak control] _, payload in
            do {
                let received = monotonicNanos()
                let frame = try VideoFrame(data: payload, forDecode: true)
                // Hidden in the background (no decoding allowed), or waiting for the keyframe after resuming.
                guard let ticket = gate.admit(keyframe: frame.keyframe) else {
                    control?.send(.frameAck(frame.sequence))
                    return
                }
                try decoder.decode(frame) { result in
                    gate.complete(ticket, result) { image in
                        let macMS = frame.encodeTime >= frame.captureTime ? Double(frame.encodeTime - frame.captureTime) / 1_000_000 : nil
                        mailbox.put(DecodedImage(pixels: image, sequence: frame.sequence, receivedAt: received, afterIdle: frame.afterIdle, macMS: macMS,
                                                 captureTime: frame.captureTime),
                                    bytes: payload.count, decodeMS: Double(monotonicNanos() - received) / 1_000_000)
                    } close: { error in
                        video?.close(reason: error.localizedDescription)
                    } ack: {
                        control?.send(.frameAck(frame.sequence))
                    }
                }
            } catch { video?.close(reason: error.localizedDescription) }
        }
        let closed: (String?) -> Void = { [weak self] reason in
            Task { @MainActor in
                guard let self, self.token == session else { return }
                let neverConnected = self.info == nil
                let fallBack = cableAttempt && neverConnected
                let wrongPassword = reason == PairingPassword.mismatchMessage
                // The Mac refused this iPad's own key. Build 40 then tried the saved password key by itself. It no
                // longer does: the password key is the only one that can be guessed from a captured handshake, and
                // someone posing as the Mac could refuse the iPad's key precisely to be offered it. So the iPad
                // stops and says what happened, and the saved password is used only if the user chooses to.
                if usingDeviceKey, neverConnected, wrongPassword {
                    self.resumeTarget = nil
                    self.endSession(reason: "\(target.label) didn't accept this iPad's key. If the iPad was removed on the Mac, or SkyDesk was reinstalled there, pair again.")
                    self.pairAgainTarget = target; self.pairAgainOffer = target.label
                    return
                }
                // An automatic attempt keeps trying until its deadline: Wi-Fi is often still waking up.
                let retryDeadline = self.autoDeadline.flatMap { deadline in
                    neverConnected && !wrongPassword && Date() < deadline.addingTimeInterval(-0.8) ? deadline : nil
                }
                self.endSession(reason: reason ?? "Your Mac ended the session.", keepDeadline: fallBack || retryDeadline != nil)
                if fallBack { self.open(target, cableFirst: false); return }
                if let deadline = retryDeadline {
                    let retryToken = self.token
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                        guard let self, self.token == retryToken, self.autoDeadline == deadline, !self.connecting, self.info == nil else { return }
                        let pinned = authenticated.withLock { $0 } || reason == DeskNetwork.weakExchangeMessage
                        self.retry(target, host: pinned ? nil : retryHost, deadline: deadline)
                    }
                    return
                }
                if wrongPassword { self.clearAutoDeadline(); self.passwordNeeded = true; self.manualHost = target.address ?? self.manualHost }
            }
        }
        control.onClose = closed; video.onClose = closed
        connectedAt = Date()
        control.start(); video.start()
        let pinger = DispatchSource.makeTimerSource(queue: controlQueue)
        let period = DispatchTimeInterval.milliseconds(1_000 / StreamStatistics.pingsPerSecond)
        pinger.schedule(deadline: .now() + period, repeating: period, leeway: .milliseconds(2))
        var beats = 0
        pinger.setEventHandler { [weak control] in
            control?.send(.ping(monotonicNanos()))
            beats += 1
            if beats % 10 == 0 {
                DispatchQueue.main.async { Breadcrumb.heartbeat() }
                if let stall = Breadcrumb.stalled() {
                    control?.send(.clientStats(String(format: "MAIN THREAD STALLED %.1f s at %@", stall.seconds, stall.stage)))
                }
            }
        }
        self.pinger = pinger; pinger.resume()
        heartbeat = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }
    private func remember(_ target: ConnectTarget, info: StreamInfo, path: NWPath?) {
        var address = target.address
        if let remote = path?.remoteEndpoint, case .hostPort(let host, _) = remote {
            switch host {
            case .ipv4(let ip): address = "\(ip)".components(separatedBy: "%").first
            case .ipv6(let ip): address = "\(ip)"
            case .name(let name, _): address = address ?? name
            @unknown default: break
            }
        }
        guard let address, !address.isEmpty else { return }
        var list = recents
        let (entry, removed) = list.record(address: address, name: info.hostName ?? target.label,
                                          serviceName: target.serviceName, at: Date(), hostID: info.hostID)
        removed.forEach { PairingStore.delete(account: $0.keychainAccount) }
        recents = list; list.save(to: .standard)
        UserDefaults.standard.set(address, forKey: "lastManualHost")
        do {
            try PairingStore.save(target.key, account: entry.keychainAccount)
            try PairingStore.save(target.key, account: RecentHostList.lastCredentialAccount)
        } catch { notice = "Connected, but the password could not be saved: \(error.localizedDescription)" }
        pairingText = ""; manualHost = ""; selectedHost = ""
    }
    /// User pressed Disconnect: no automatic reconnection afterwards.
    func disconnect(reason: String = "Disconnected") {
        resumeTarget = nil
        endSession(reason: reason)
    }
    private func endSession(reason: String?, keepDeadline: Bool = false) {
        staging.cancel()
        staging = FileStaging()
        manualPaste = nil
        token = UUID()
        if fullColourUnproven {
            // The session ended before a single 4:4:4 frame reached the screen: don't walk into that again.
            fullColourUnproven = false
            UserDefaults.standard.set(true, forKey: Self.colourFailedKey)
            sharperColour = false
            notice = "Sharper colour (4:4:4) didn't work on this connection, so it has been switched off."
        }
        if !keepDeadline { probe?.cancel(); probe = nil }
        if !keepDeadline, autoDeadline != nil { clearAutoDeadline() }
        heartbeat?.invalidate(); heartbeat = nil
        pinger?.cancel(); pinger = nil
        if let order = videoOrder, let queue = videoQueue { queue.async { order.onStopped = nil; order.detach() } }
        videoOrder = nil; videoPath = "tcp"
        control?.close(); video?.close(); control = nil; video = nil
        videoQueue = nil; videoGate = nil; decoder = nil; activeTarget = nil; activeCredential = nil
        clipboard = nil; localCursorActive = false; pointerCaptured = false
        captureByHand = false; macHoldsPointer = false; autoCaptureDeclined = false
        fileEngine?.close(reason: "Disconnected from the Mac."); fileEngine = nil
        files?.close(); files = nil; filesReady = false
        closeAudio()
        closeMicrophone(); micEndpoint = nil
        if sendMicrophone { sendMicrophone = false }
        info = nil; connecting = false; sessionStarted = nil
        if let reason { status = reason }
        textFocus = .none; keyboardWanted = false; awaitingTextFocus = false; lastTapRect = nil; remoteCursor = nil
        macDisplayBlanked = false; changingMacDisplay = false; usingCable = false; usingVPN = false
        pathMonitor?.cancel(); pathMonitor = nil
        UIDevice.current.isBatteryMonitoringEnabled = false
        UIApplication.shared.isIdleTimerDisabled = false
        mailbox = FrameMailbox()
        endBackgroundTask()
    }

    // MARK: Background and foreground

    /// iPadOS keeps an app running for about 30 s after it leaves the screen when it asks for a background task.
    /// During that time the link stays up with video paused; after it, the session ends and resumes on return.
    func enterBackground() {
        manualPaste = nil
        inBackground = true
        if let since = onScreenSince { onScreenBefore += CACurrentMediaTime() - since; onScreenSince = nil }
        pasteboardCountWhenLeft = UIPasteboard.general.changeCount
        // iPadOS gives the pointer back when the app leaves the screen; a game must not keep a stale capture.
        captureByHand = false; updatePointerCapture(announce: false)
        releaseInput()
        // Mid-update, hold nothing: iPadOS installs only once SkyDesk has really stopped, and the background task
        // that keeps a session alive for ~30 s delayed that until the user had already come back (2026-11-13).
        if updateState == .installing, updateDownload == .waitingForPrompt {
            // Apple's prompt was never answered, so nothing is installing: an ordinary trip to the Home Screen.
            stayOpenForUpdate()
            updateState = .idle
        }
        if updateState == .installing {
            closeForUpdateWork?.cancel(); closeForUpdateWork = nil; closingForUpdate = nil
            downloadWaitWork?.cancel(); downloadWaitWork = nil
            if info != nil || connecting { disconnect(reason: "Updating SkyDesk…") }
            return
        }
        let canPause = (info?.features ?? 0) & StreamFeature.pauseVideo != 0
        switch SessionLifecycle.onBackground(connected: info != nil, connecting: connecting, hostCanPause: canPause) {
        case .pauseAndHold:
            resumeTarget = activeTarget
            if let gate = videoGate { videoQueue?.async { gate.pause() } }
            audioPlayer?.setSuspended(true)
            micCapture?.setSuspended(true)
            control?.send(.pauseVideo(true))
            beginBackgroundTask()
        case .disconnectAndResumeLater:
            resumeTarget = activeTarget ?? resumeTarget
            endSession(reason: "Paused while SkyDesk was in the background.")
        case .nothing: break
        }
    }
    func enterForeground() {
        guard inBackground else { return }
        inBackground = false
        onScreenSince = CACurrentMediaTime()
        updatePointerCapture(announce: false)
        Breadcrumb.heartbeat()
        endBackgroundTask()
        let age = mailbox.statistics.lastPongAge().map { Double($0) / 1_000_000_000 }
        closeForUpdateWork?.cancel(); closeForUpdateWork = nil; closingForUpdate = nil
        switch SessionLifecycle.onForeground(connected: info != nil, lastReplyAge: age, resumeWanted: resumeTarget != nil,
                                             connecting: connecting) {
        case .resumeVideo:
            resumeTarget = nil
            if let gate = videoGate, let decoder {
                // Ordered on the video queue before any frame sent after the resume request.
                videoQueue?.async { gate.resume { decoder.reset() } }
            }
            audioPlayer?.setSuspended(false)
            micCapture?.setSuspended(false)
            control?.send(.pauseVideo(false))
            checkClipboard()
        case .reconnect:
            let target = activeTarget ?? resumeTarget
            resumeTarget = nil
            endSession(reason: nil)
            if let target { reconnect(to: target) }
        case .connectToMostRecent:
            // Not while the user is part-way through the connection form (e.g. back from copying a password).
            if pairingText.isEmpty, !passwordNeeded, selectedHost.isEmpty { connectToMostRecent() }
        case .nothing: break
        }
    }

    /// Seconds left before SkyDesk steps aside for the update (nil = not counting down).
    @Published var closingForUpdate: Int?
    private var closeForUpdateWork: DispatchWorkItem?
    /// iPadOS only replaces an app once it is no longer on screen, so after starting the install SkyDesk
    /// disconnects cleanly (the Mac then updates itself) and goes to the Home Screen. With a countdown only when
    /// nothing else said the install had begun (older Macs); once the download has started there is nothing to
    /// wait for (build 65, user request 2026-11-17: no "closing in 3 2 1" when it already waited for the button).
    private func scheduleCloseForUpdate(seconds: Int = 0) {
        guard seconds > 0 else { closeForUpdateNow(); return }
        closingForUpdate = seconds
        let work = DispatchWorkItem { [weak self] in
            guard let self, let left = self.closingForUpdate else { return }
            if left > 1 { self.scheduleCloseForUpdate(seconds: left - 1); return }
            self.closeForUpdateNow()
        }
        closeForUpdateWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }
    private func closeForUpdateNow() {
        closeForUpdateWork?.cancel(); closeForUpdateWork = nil
        closingForUpdate = nil
        releaseInput()
        disconnect(reason: "Updating SkyDesk…")
        // Not an exit: the same as pressing Home. iPadOS then installs and the app reopens fresh.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            UIControl().sendAction(Selector(("suspend")), to: UIApplication.shared, for: nil)
        }
    }
    func stayOpenForUpdate() {
        closeForUpdateWork?.cancel(); closeForUpdateWork = nil; closingForUpdate = nil
        downloadWaitWork?.cancel(); downloadWaitWork = nil
        updateDownload = .unknown
    }
    /// Where iPadOS is with the update, as the Mac reports it (StreamFeature.updateSignals).
    enum UpdateDownload: Equatable { case unknown, waitingForPrompt, downloading }
    @Published var updateDownload = UpdateDownload.unknown
    private var downloadWaitWork: DispatchWorkItem?
    /// The Mac saw iPadOS ask for the app (`finished` false) or handed over its last byte (true). SkyDesk steps
    /// aside once the download is in, or ten seconds after it started if the end is never reported.
    private func noteUpdateDownload(finished: Bool) {
        guard updateState == .installing, updateDownload != .unknown, closingForUpdate == nil else { return }
        downloadWaitWork?.cancel(); downloadWaitWork = nil
        if finished { scheduleCloseForUpdate(); return }
        updateDownload = .downloading
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.updateState == .installing, self.updateDownload == .downloading, self.closingForUpdate == nil else { return }
            self.scheduleCloseForUpdate()
        }
        downloadWaitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: work)
    }
    private func beginBackgroundTask() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "SkyDesk session") { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Out of background time: end cleanly so the Mac restores itself now, and reconnect on return.
                self.endSession(reason: "Paused while SkyDesk was in the background.")
            }
        }
    }
    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask); backgroundTask = .invalid
    }

    // MARK: Input and controls

    func input(_ event: InputEvent) {
        Breadcrumb.mark("input:\(event.kind.rawValue)"); defer { Breadcrumb.mark("input:end") }
        if info?.inputEnabled == true {
            if event.kind == .up, event.relative != true {
                awaitingTextFocus = true
                lastTapRect = CGRect(x: event.x, y: event.y, width: 0, height: min(0.025, 1 - event.y))
            }
            control?.send(.input(event))
        }
    }
    /// The Mac glides on by itself (smoothly, whatever the Wi-Fi does); older Macs just stop, as before.
    func scrollMomentum(_ velocity: CGPoint) {
        guard info?.inputEnabled == true, (info?.features ?? 0) & StreamFeature.scrollMomentum != 0 else { return }
        control?.send(.scrollMomentum(Double(velocity.x), Double(velocity.y)))
    }
    /// Pinch and rotate. Older Macs don't know the message (and would end the session), so it is only sent when agreed.
    func gesture(_ event: GestureEvent) {
        guard info?.inputEnabled == true, (info?.features ?? 0) & StreamFeature.gestures != 0, event.isValid else { return }
        control?.send(.gesture(event))
    }
    /// Three fingers on the screen, as on a Mac trackpad: up = Mission Control, down = the app's windows,
    /// left and right = the next and previous desktop. Sent as the Mac's standard Control-arrow shortcuts.
    func desktopSwipe(_ direction: DesktopSwipe) {
        guard info?.inputEnabled == true else { return }
        switch direction {
        case .up: shortcut(key: 82, modifiers: 2)
        case .down: shortcut(key: 81, modifiers: 2)
        case .left: shortcut(key: 79, modifiers: 2)
        case .right: shortcut(key: 80, modifiers: 2)
        }
    }
    enum DesktopSwipe { case up, down, left, right }
    func sendText(_ text: String) {
        guard info?.inputEnabled == true, info?.textInputEnabled == true,
              !text.isEmpty, text.utf8.count <= 8192 else { return }
        control?.send(.text(text))
    }
    func deleteText() {
        input(InputEvent(kind: .key, keyCode: 42, isDown: true))
        input(InputEvent(kind: .key, keyCode: 42, isDown: false))
    }
    func toggleKeyboard() {
        guard info?.textInputEnabled == true else { notice = "Update SkyDesk Host to use the iPad keyboard."; return }
        keyboardWanted.toggle()
    }
    func toggleMacDisplay() {
        guard info?.displayBlankingSupported == true, !changingMacDisplay else { return }
        changingMacDisplay = true
        control?.send(.setMacDisplayBlanked(!macDisplayBlanked))
    }
    private static func currentDisplay() -> ClientDisplay {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        let screen = scene?.screen ?? UIScreen.main
        let window = scene?.windows.first { $0.isKeyWindow }
        let bounds = window?.bounds ?? screen.bounds
        let scale = screen.nativeScale
        return ClientDisplay(width: max(640, min(4096, Int((bounds.width * scale / 2).rounded()) * 2)),
                             height: max(640, min(4096, Int((bounds.height * scale / 2).rounded()) * 2)),
                             maximumFPS: min(120, max(30, screen.maximumFramesPerSecond)))
    }
    func releaseInput() { control?.send(.releaseInput) }
    /// Brings the Mac's Dock onto this desktop: a short series of pointer moves pushing against the bottom edge,
    /// which the host turns into the downward push macOS looks for.
    func showDock() {
        guard info?.inputEnabled == true else { return }
        for step in 0..<12 {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(step) * 0.03) { [weak self] in
                self?.input(InputEvent(kind: .move, x: 0.5, y: 1))
            }
        }
    }
    func shortcut(key: Int, modifiers: UInt = 0) {
        let modifierKeys: [(UInt, Int)] = [(1, 225), (2, 224), (4, 226), (8, 227)]
        var held: UInt = 0
        for (flag, usage) in modifierKeys where modifiers & flag != 0 {
            held |= flag
            input(InputEvent(kind: .key, keyCode: usage, isDown: true, modifiers: held))
        }
        input(InputEvent(kind: .key, keyCode: key, isDown: true, modifiers: modifiers))
        input(InputEvent(kind: .key, keyCode: key, isDown: false, modifiers: modifiers))
        for (flag, usage) in modifierKeys.reversed() where modifiers & flag != 0 {
            held &= ~flag
            input(InputEvent(kind: .key, keyCode: usage, isDown: false, modifiers: held))
        }
        releaseInput()
    }
    // Only the main actor owns a pending request. Dropping it also skips queued reads.
    private final class ManualPaste: Sendable {}
    private var manualPaste: ManualPaste?

    func sendClipboard() {
        guard manualPaste == nil, !inBackground, info != nil, control != nil else { return }
        let request = ManualPaste()
        manualPaste = request
        let session = token
        // Snapshot the non-prompting counter at the tap, before waiting behind automatic sync.
        let count = UIPasteboard.general.changeCount
        pasteboardQueue.async { [weak self, weak request] in
            guard let request else { return }
            let board = UIPasteboard.general
            let text = board.changeCount == count ? board.string : nil
            let changed = board.changeCount != count
            let oversized = (text?.utf8.count ?? 0) > 8192
            DispatchQueue.main.async { [weak self] in
                guard let self, self.manualPaste === request else { return }
                self.manualPaste = nil
                guard self.token == session, !self.inBackground, self.info != nil, let control = self.control else { return }
                if changed || UIPasteboard.general.changeCount != count {
                    self.notice = "Clipboard changed. Tap Send again."
                } else if oversized {
                    self.notice = "Clipboard text exceeds the 8 KiB limit."
                } else if let text, !text.isEmpty {
                    control.send(.clipboard(text))
                    self.notice = "Clipboard sent to Mac."
                } else {
                    self.notice = "No readable text on the iPad clipboard."
                }
            }
        }
    }
    func getClipboard() { control?.send(.clipboardRequest) }
    var clipboardSyncing: Bool { clipboard != nil }
    var queuedFileCount: Int { staging.waiting.count }

    // MARK: Wireless updates

    @Published var certificateName = "SkyDesk Updates.mobileconfig"
    func installUpdate() {
        guard updateBuild != nil, (info?.features ?? 0) & StreamFeature.remoteUpdate != 0 else { return }
        stayOpenForUpdate()
        updateState = .preparing
        control?.send(.updateRequest)
    }
    func requestUpdateCertificate() {
        updateState = .needsCertificate
        control?.send(.updateCertificateRequest)
    }
    /// Opens the Files app at SkyDesk's folder, where the certificate profile was saved.
    func openFilesFolder() {
        if let url = URL(string: "shareddocuments://" + Self.documents.path) { UIApplication.shared.open(url) }
    }
    /// Checks the Mac's HTTPS certificate is trusted before handing the install to iPadOS: an untrusted server
    /// makes iPadOS fail with a vague "Unable to install" message.
    private func verifyAndInstall(_ manifest: String) {
        guard let manifestURL = URL(string: manifest),
              let ping = URL(string: manifest.replacingOccurrences(of: "manifest.plist", with: "ping")),
              let install = UpdateManifest.installURL(manifest: manifestURL) else { updateState = .failed("The Mac sent a bad update link."); return }
        var request = URLRequest(url: ping); request.timeoutInterval = 6
        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self else { return }
                if (response as? HTTPURLResponse)?.statusCode == 200 {
                    self.updateState = .installing
                    UIApplication.shared.open(install)
                    if (self.info?.features ?? 0) & StreamFeature.updateSignals != 0 {
                        // Stay open until the Mac sees iPadOS fetch the app: that only happens once Install is tapped.
                        self.stayOpenForUpdate()
                        self.updateDownload = .waitingForPrompt
                    } else {
                        self.scheduleCloseForUpdate(seconds: 3)
                    }
                } else if let error = error as? URLError, [.serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
                          .serverCertificateNotYetValid, .serverCertificateHasBadDate, .secureConnectionFailed].contains(error.code) {
                    self.updateState = .needsCertificate
                } else {
                    self.updateState = .failed(error?.localizedDescription ?? "The Mac's update server didn't answer.")
                }
            }
        }.resume()
    }
    /// Reads the pasteboard only after its change counter moved and only if it holds text, so iPadOS shows its
    /// paste notice (or "Allow Paste?" prompt) once per new copy at most, never on a timer.
    ///
    /// Runs only when SkyDesk comes back on screen (and right after connecting), never on a timer: anything copied
    /// while SkyDesk is in front was copied on the Mac, which sends it itself, and polling read every Universal
    /// Clipboard update from the Mac too, so iPadOS showed "Paste from …MacBook Pro" over and over (2026-11-13).
    ///
    /// Automatic sync polling runs on `pasteboardQueue`, never the main thread: reading text another app copied can
    /// wait on iPadOS's "Allow Paste?" prompt, and doing that on main froze SkyDesk for up to 10.5 s
    /// (build 17, 2026-11-13 00:08, MAIN THREAD STALLED at tick:start). One check at a time.
    func checkClipboard() {
        guard clipboard != nil, syncClipboard, !inBackground, info != nil, !pasteboardBusy else { return }
        pasteboardBusy = true
        let session = token
        pasteboardQueue.async { [weak self] in
            let pasteboard = UIPasteboard.general
            let count = pasteboard.changeCount
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.token == session, var sync = self.clipboard, sync.localChanged(changeCount: count) else {
                    self.pasteboardBusy = false; return
                }
                self.clipboard = sync
                self.pasteboardQueue.async {
                    let text = pasteboard.hasStrings ? pasteboard.string : nil
                    DispatchQueue.main.async {
                        self.pasteboardBusy = false
                        guard self.token == session, var sync = self.clipboard else { return }
                        if let text = sync.outgoing(text) { self.control?.send(.clipboard(text)) }
                        self.clipboard = sync
                    }
                }
            }
        }
    }
    private let pasteboardQueue = DispatchQueue(label: "skydesk.pasteboard", qos: .utility)
    /// The iPad clipboard's change counter when SkyDesk last left the screen (reading the counter never prompts).
    private var pasteboardCountWhenLeft: Int?
    private var pasteboardBusy = false
    /// Text copied on the Mac, written off the main thread; the new change counter is recorded so it isn't sent back.
    private func writePasteboard(_ text: String) {
        let session = token
        pasteboardQueue.async { [weak self] in
            UIPasteboard.general.string = text
            let count = UIPasteboard.general.changeCount
            DispatchQueue.main.async {
                guard let self, self.token == session, var sync = self.clipboard else { return }
                sync.wroteRemote(changeCount: count); self.clipboard = sync
            }
        }
    }

    // MARK: Sound

    /// A fourth connection that only carries the Mac's sound, so it never waits behind video or files.
    private func openAudio(endpoint: NWEndpoint, credential: PairingCredential, session: UUID) {
        guard audioChannel == nil else { return }
        let queue = DispatchQueue(label: "skydesk.audio.net", qos: .userInteractive)
        let channel = SecureChannel(connection: NWConnection(to: endpoint, using: DeskNetwork.parameters(credentials: [credential])), queue: queue,
                                    maxPendingBytes: 64 * 1_024)
        let player = AudioPlayer()
        player.onPlaying = { [weak channel] in channel?.send(.audioPlaying($0)) }
        player.onFailure = { [weak self, weak channel] reason in
            DispatchQueue.main.async {
                guard let self, let channel, self.audioChannel === channel else { return }
                self.notice = reason
                channel.close()
            }
        }
        channel.onReady = { [weak channel] in channel?.send(.hello(Hello(session: session, role: .audio))) }
        channel.onPacket = { [weak channel] packet in
            do {
                if packet.kind == .audio { player.receive(try AudioPacket(packet: packet)); return }
                guard case .audioFormat(let format) = try packet.controlMessage(), format.isValid else { throw DeskError.invalid("Unexpected sound message.") }
                player.configure(format)
            } catch { channel?.close(reason: error.localizedDescription) }
        }
        channel.onClose = { [weak self, weak channel] _ in
            player.stop()
            DispatchQueue.main.async {
                guard let self, let channel, self.audioChannel === channel else { return }
                self.audioChannel = nil; self.audioPlayer = nil
            }
        }
        audioChannel = channel; audioPlayer = player
        if inBackground { player.setSuspended(true) }
        channel.start()
    }
    private func closeAudio() {
        audioPlayer?.stop(); audioPlayer = nil
        audioChannel?.close(); audioChannel = nil
    }

    // MARK: Microphone

    private var micEndpoint: (endpoint: NWEndpoint, credential: PairingCredential, session: UUID)?
    private func startMicrophoneIfWanted() {
        guard sendMicrophone, micChannel == nil, microphoneAvailable, let target = micEndpoint else { return }
        let queue = DispatchQueue(label: "skydesk.mic.net", qos: .userInteractive)
        let channel = SecureChannel(connection: NWConnection(to: target.endpoint, using: DeskNetwork.parameters(credentials: [target.credential])), queue: queue,
                                    maxPendingBytes: 64 * 1_024)
        let capture = MicCapture(channel: channel)
        capture.onFailure = { [weak self, weak channel] reason in
            DispatchQueue.main.async {
                guard let self, let channel, self.micChannel === channel else { return }
                self.notice = reason; self.sendMicrophone = false
            }
        }
        let session = target.session
        channel.onReady = { [weak channel] in
            channel?.send(.hello(Hello(session: session, role: .microphone)))
            capture.start()
        }
        channel.onClose = { [weak self, weak channel] _ in
            capture.stop()
            DispatchQueue.main.async {
                guard let self, let channel, self.micChannel === channel else { return }
                self.micChannel = nil; self.micCapture = nil
                if self.sendMicrophone, self.info != nil { self.sendMicrophone = false; self.notice = "The microphone connection to the Mac ended." }
            }
        }
        micChannel = channel; micCapture = capture
        if inBackground { capture.setSuspended(true) }
        channel.start()
    }
    private func closeMicrophone() {
        let channel = micChannel
        micChannel = nil
        micCapture?.stop(); micCapture = nil
        channel?.close()
    }

    // MARK: Files

    private func openFiles(endpoint: NWEndpoint, credential: PairingCredential, session: UUID) {
        let queue = DispatchQueue(label: "skydesk.files", qos: .utility)
        let channel = SecureChannel(connection: NWConnection(to: endpoint, using: DeskNetwork.parameters(credentials: [credential])), queue: queue)
        let engine = FileTransferEngine(directory: Self.documents, queue: DispatchQueue(label: "skydesk.files.engine", qos: .utility))
        engine.sendMessage = { [weak channel] in channel?.send($0) }
        engine.sendPacket = { [weak channel] packet, done in
            guard let channel else { done(false); return }
            channel.send(packet, completion: done)
        }
        let outbox = Self.outbox
        engine.onCloseFailures = { [weak self] failures, names in
            FileStaging.discard(names: names, in: outbox)
            DispatchQueue.main.async {
                guard let self else { return }
                self.transfers = failures.applying(to: self.transfers)
            }
        }
        engine.onProgress = { [weak self] progress in
            DispatchQueue.main.async { self?.record(progress) }
        }
        channel.onReady = { [weak self, weak channel] in
            channel?.send(.hello(Hello(session: session, role: .files)))
            DispatchQueue.main.async {
                guard let self, self.token == session else { return }
                self.filesReady = true
                let waiting = self.staging.drain()
                waiting.forEach { self.fileEngine?.send(fileAt: $0) }
            }
        }
        channel.onPacket = { packet in engine.handle(packet) }
        channel.onClose = { [weak self] reason in
            engine.close(reason: reason ?? "File connection closed.")
            DispatchQueue.main.async {
                guard let self, self.token == session else { return }
                self.staging.cancel()
                self.filesReady = false; self.files = nil; self.fileEngine = nil
            }
        }
        files = channel; fileEngine = engine
        channel.start()
    }
    private func record(_ progress: FileTransferEngine.Progress) {
        if let index = transfers.firstIndex(where: { $0.id == progress.id }) { transfers[index] = progress }
        else { transfers.insert(progress, at: 0); if transfers.count > 20 { transfers.removeLast() } }
        if case .saved(let name) = progress.state, !progress.outgoing {
            if name.hasSuffix(".mobileconfig") { updateState = .certificateArrived; certificateName = name }
            else { notice = "Received \(name). It's in the Files app under On My iPad › SkyDesk." }
        }
        if progress.outgoing, progress.state != .active { FileStaging.discard([Self.outbox.appendingPathComponent(progress.name, isDirectory: false)]) }
    }
    private func rejectFiles(_ files: [URL]) {
        FileStaging.discard(files)
        notice = "This Mac needs the SkyDesk update (or has file transfers turned off) to receive files."
    }

    func sendFiles(_ urls: [URL], from source: FileStaging? = nil, temporaryDirectories: [URL] = []) {
        guard source == nil || source === staging, staging.active else {
            FileStaging.discard(temporaryDirectories)
            notice = "File connection ended. Reconnect and try again."
            return
        }
        staging.stage(urls, in: Self.outbox, temporaryDirectories: temporaryDirectories) { [weak self] staged, failure in
            guard let self else { FileStaging.discard(staged); return }
            if let failure { self.notice = failure }
            guard !staged.isEmpty else { return }
            if self.filesReady, let engine = self.fileEngine {
                staged.forEach { engine.send(fileAt: $0) }
            } else if self.info != nil, self.fileEngine == nil {
                self.rejectFiles(staged)
            } else {
                self.staging.enqueue(staged)
                if self.info == nil, failure == nil {
                    self.notice = "Connect to your Mac and \(staged.count == 1 ? "the file" : "the files") will be sent automatically."
                }
            }
        }
    }
    private func tick() {
        Breadcrumb.mark("tick:start")
        defer { Breadcrumb.mark("tick:end") }
        let silence = mailbox.statistics.lastPongAge().map { Double($0) / 1_000_000_000 } ?? Date().timeIntervalSince(connectedAt)
        if silence > (connecting ? 12 : 5) {
            // Lost while visible: try once more automatically rather than dropping straight to the menu.
            let target = activeTarget
            let wasStreaming = info != nil
            endSession(reason: "Lost the connection to your Mac.")
            if wasStreaming, !inBackground, let target { reconnect(to: target) }
            return
        }
        guard !inBackground else { return }
        let values = mailbox.statistics.snapshot()
        if fullColourUnproven, values.fps > 0 { fullColourUnproven = false }
        Breadcrumb.mark("tick:text")
        stats.update(headline: StatisticsText.headline(values), network: StatisticsText.network(values),
                     display: StatisticsText.total(values), details: StatisticsText.pipeline(values),
                     corner: StatisticsText.corner(values, build: Self.ownBuild))
        let now = CACurrentMediaTime()
        let battery = BatteryMonitor.shared
        drain.sample(percent: battery.percent, charging: battery.charging, now: now)
        cpu.sample(wall: now, cpu: ProcessCPU.seconds())
        if let busy = drawGPUSeconds?() ?? nil { gpu.sample(wall: now, cpu: busy) }
        let session = sessionStarted.map { now - $0 }
        stats.setPower(UsageText.summary(battery: battery.percent, drain: drain, session: session, cpu: cpu, gpu: gpu))
        statsTick += 1
        if statsTick % 2 == 0, (info?.features ?? 0) & StreamFeature.clientStatsLog != 0 {
            let note = drawNote?() ?? ""
            control?.send(.clientStats(StatisticsText.logLine(values, link: usingCable ? "cable" : usingVPN ? "vpn" : networkSymbol)
                                       + " video=" + videoPath + (videoOrder.map { " rebuilt=\($0.rebuilt)" } ?? "") + (note.isEmpty ? "" : " " + note)
                                       + (audioPlayer.map { " " + $0.statisticsText() } ?? "")
                                       + " bat=" + (battery.percent.map(String.init) ?? "-") + "/" + battery.source + (battery.charging ? "+" : "")
                                       + " " + UsageText.logFields(open: onScreen, session: session, drain: drain, cpu: cpu, gpu: gpu,
                                                                   thermal: ProcessInfo.processInfo.thermalState.rawValue,
                                                                   lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)))
        }
        #if targetEnvironment(simulator)
        stats.metrics = "SIMULATOR (GPU completion only) · " + stats.metrics
        #endif
    }
}

@MainActor
final class StreamStatsModel: ObservableObject {
    @Published var metrics = "Waiting for frames"
    @Published var networkTiming = ""
    @Published var displayTiming = ""
    @Published var timingDetails = ""
    @Published var corner = ""
    /// Battery, drain and processor use (build 58).
    @Published var power = ""
    func setPower(_ value: String) { if power != value { power = value } }
    func update(headline: String, network: String, display: String, details: String, corner: String) {
        if self.corner != corner { self.corner = corner }
        if metrics != headline { metrics = headline }
        if networkTiming != network { networkTiming = network }
        if displayTiming != display { displayTiming = display }
        if timingDetails != details { timingDetails = details }
    }
}

#if targetEnvironment(simulator)
import CoreVideo

/// Simulator-only self-check (SKYDESK_DEMO=1): shows the streaming screen with generated frames, so the drawing
/// path, toolbar and readouts can be looked at without a Mac session. Not compiled into the iPad app.
extension ClientModel {
    func startDemo() {
        let mailbox = FrameMailbox(); self.mailbox = mailbox
        // SKYDESK_DEMO=input shows the controls that need remote input (nothing is connected, so nothing is sent).
        let withInput = ProcessInfo.processInfo.environment["SKYDESK_DEMO"] == "input"
        info = StreamInfo(width: 1376, height: 1032, fps: 120, bitrate: 25_000_000, displayName: "Demo", inputEnabled: withInput,
                          features: withInput ? StreamFeature.relativeMouse | StreamFeature.liveCursorToggle : nil)
        let queue = DispatchQueue(label: "skydesk.demo")
        let timer = DispatchSource.makeTimerSource(queue: queue)
        var sequence: UInt64 = 0
        timer.schedule(deadline: .now() + 0.2, repeating: .milliseconds(16))
        timer.setEventHandler {
            sequence += 1
            var buffer: CVPixelBuffer?
            let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true]
            guard CVPixelBufferCreate(nil, 1376, 1032, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attributes as CFDictionary, &buffer) == kCVReturnSuccess,
                  let pixels = buffer else { return }
            CVPixelBufferLockBaseAddress(pixels, [])
            for plane in 0..<2 {
                let base = CVPixelBufferGetBaseAddressOfPlane(pixels, plane)!.assumingMemoryBound(to: UInt8.self)
                let stride = CVPixelBufferGetBytesPerRowOfPlane(pixels, plane), rows = CVPixelBufferGetHeightOfPlane(pixels, plane)
                for row in 0..<rows {
                    // Moving diagonal bands in luma, a slow colour drift in chroma.
                    if plane == 0 { for x in 0..<stride { base[row * stride + x] = UInt8(60 + ((x + row + Int(sequence) * 4) / 64 % 2) * 140) } }
                    else { memset(base + row * stride, Int32(110 + (Int(sequence) / 4 + row / 8) % 40), stride) }
                }
            }
            CVPixelBufferUnlockBaseAddress(pixels, [])
            let now = monotonicNanos()
            _ = mailbox.statistics.recordPong(sentAt: now - 6_000_000, now: now)
            mailbox.put(DecodedImage(pixels: pixels, sequence: sequence, receivedAt: now, macMS: 9), bytes: 26_000, decodeMS: 2)
        }
        timer.resume()
        demoTimer = timer
        demoStats = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let values = mailbox.statistics.snapshot()
                self.stats.update(headline: StatisticsText.headline(values), network: StatisticsText.network(values),
                                  display: StatisticsText.total(values), details: StatisticsText.pipeline(values),
                                  corner: StatisticsText.corner(values, build: Self.ownBuild))
            }
        }
    }
}
nonisolated(unsafe) private var demoTimer: DispatchSourceTimer?
nonisolated(unsafe) private var demoStats: Timer?
#endif
