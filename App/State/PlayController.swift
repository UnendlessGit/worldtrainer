import AppKit
import CoreVideo
import Foundation
import Observation
import WTCore
import WTMedia
import WTRuntime

/// Playing inside a world: which one, from where, and the session while it runs.
@MainActor @Observable
final class PlayController {
    @ObservationIgnored let settings: AppSettings
    @ObservationIgnored private let worlds: WorldStore
    @ObservationIgnored private let library: LibraryStore
    @ObservationIgnored private let training: TrainingController
    @ObservationIgnored private let downloads: DownloadCenter

    // MARK: What to play

    var selectedWorldID: UUID? { didSet { if selectedWorldID != oldValue { worldChanged() } } }
    /// Where play begins.
    var start: StartMoment?
    /// Moments from the world's recordings to choose from.
    private(set) var suggestions: [StartMoment] = []
    private(set) var saved: [SavedMoment] = []

    // MARK: The session

    private(set) var phase = PlayPhase.idle
    private(set) var stats = PlayStats()
    /// The world being played (kept while the list or the selection changes).
    private(set) var playing: WorldEntry?
    private(set) var isCaptured = false
    /// The buttons and numbers over the picture are showing.
    var overlayShown = true
    private(set) var aspect = 1.6
    private(set) var recordingSince: Date?
    private(set) var recordingKind: PlayRecordingKind?
    private(set) var savingRecording = false
    private(set) var lastRecording: URL?
    /// A short message over the picture ("Moment saved").
    private(set) var notice: Notice?
    var errorMessage: String?
    struct Notice: Equatable { let id = UUID(); let text: String; let symbol: String }

    // MARK: Compare

    /// This session plays a recording's own keys next to what really happened.
    private(set) var comparing = false
    private(set) var comparison = PlaySession.Comparison()
    /// Whether the compared recording was used for training (nil = the world may never have met it).
    private(set) var comparesTrained = false
    /// The real pictures while comparing.
    @ObservationIgnored let realFrames = FrameSink()

    // MARK: Its own window

    /// This session plays in a window of its own.
    private(set) var inWindow = false
    @ObservationIgnored private var gameWindow: GameWindow?

    @ObservationIgnored let frames = FrameSink()
    @ObservationIgnored private(set) var session: PlaySession?
    /// The last session until its graphics memory is free again; two worlds at once wouldn't fit well.
    @ObservationIgnored private var closing: PlaySession?
    /// `session` was started (a cancelled one may never be).
    @ObservationIgnored private var running = false
    /// Keeps macOS from slowing the app down while a world runs.
    @ObservationIgnored private var activity: NSObjectProtocol?
    @ObservationIgnored private var recordWhenPlaying = false
    @ObservationIgnored private var pausedTraining = false
    /// Play is on screen (set by the app model).
    @ObservationIgnored var isSeen: () -> Bool = { true }

    init(settings: AppSettings, worlds: WorldStore, library: LibraryStore, training: TrainingController, downloads: DownloadCenter) {
        self.settings = settings; self.worlds = worlds; self.library = library; self.training = training; self.downloads = downloads
    }

    var isActive: Bool { phase.isActive }
    /// A world is open, or still closing.
    var holdsGraphics: Bool { isActive || closing != nil }
    var isPlaying: Bool { phase == .playing }
    var isPaused: Bool { phase == .paused }
    var isRecording: Bool { recordingSince != nil }
    var world: WorldEntry? { worlds.entry(selectedWorldID) }
    var options: PlayOptions { get { settings.stored.play } set { settings.stored.play = newValue; session?.setOptions(newValue) } }

    var footerLine: String? {
        guard isActive, let w = playing else { return nil }
        switch phase {
        case .loading: return "Opening \(w.name)"
        case .playing where comparing: return "Comparing \(w.name)"
        case .paused: return "\(w.name) paused"
        default: return "Playing \(w.name)"
        }
    }

    // MARK: Choosing

    /// Picks the first trained world when nothing is chosen yet.
    func settle() {
        if world == nil { selectedWorldID = (worlds.worlds.first(where: \.isTrained) ?? worlds.worlds.first)?.id }
        reloadMoments()
        if suggestions.isEmpty { shuffle() }
    }

    private func worldChanged() {
        guard !isActive else { return }
        suggestions = []; saved = []; start = nil; errorMessage = nil
        reloadMoments()
        shuffle()
    }

    func reloadMoments() {
        let m = world?.package.moments() ?? []
        if m != saved { saved = m }
        if case .saved(let u)? = start, !FileManager.default.fileExists(atPath: u.path) { start = suggestions.first }
    }

    /// New random moments from the world's recordings (real play only, never left-out parts).
    func shuffle() {
        guard let w = world else { suggestions = []; heldOut = []; learned = []; return }
        let recs = library.recordings(for: w.definition).filter { $0.meta.duration > 3 }
        let id = w.id
        // What training really used; worlds trained before that was written down go by today's settings.
        if let seen = w.package.seen() { heldOut = Set(recs.filter { seen.heldOut.contains($0.meta.id) }.map(\.url)); learned = Set(recs.filter { seen.learned.contains($0.meta.id) }.map(\.url)) }
        else { let d = training.data(for: w.definition); heldOut = Set(d.heldOut.map(\.url)); learned = Set(d.train.map(\.url)) }
        guard !recs.isEmpty else { suggestions = []; return }
        // Longer recordings come up more often: every second of footage is as likely as any other.
        func pick(_ n: Int, _ recs: [LibraryRecording]) -> [(LibraryRecording, Double)] {
            let total = recs.reduce(0) { $0 + $1.meta.duration }
            guard total > 0 else { return [] }
            return (0 ..< n).compactMap { _ in
                var t = Double.random(in: 0 ..< total)
                for r in recs { if t < r.meta.duration { return (r, min(max(Self.earliest, t), max(Self.earliest, r.meta.duration - 2))) }; t -= r.meta.duration }
                return nil
            }
        }
        // A third of them from recordings the world never learned from, first: the fair place to compare.
        // They leave some footage after them, so there is something to compare with.
        let fair = pick(4, recs.filter { heldOut.contains($0.url) }).map { r, t in (r, min(t, max(Self.earliest, r.meta.duration - 12))) }
        let chosen = fair + pick(12 - fair.count, recs)
        Task {
            let moments = await Task.detached(priority: .userInitiated) {
                chosen.map { r, t -> StartMoment in
                    let out = RecordingIO.readAnnotations(r.url).excluded
                    var at = t
                    if let x = out.first(where: { $0.contains(at) }) { at = x.end + 0.2 < r.meta.duration - 2 ? x.end + 0.2 : max(Self.earliest, x.start - 2) }
                    return .recording(r.url, seconds: (at * 10).rounded() / 10)
                }
            }.value
            guard id == selectedWorldID else { return }
            // A moment picked by hand (from the Library) stays first.
            var keep: [StartMoment] = []
            if let s = start, case .recording(let u, _) = s, library.byURL[u] != nil, !suggestions.contains(s) { keep = [s] }
            // The same moment twice would be one tile short.
            var seen = Set<StartMoment>()
            suggestions = Array((keep + moments).filter { seen.insert($0).inserted }.prefix(12))
            if start == nil { start = suggestions.first }
        }
    }

    /// Recordings the chosen world was only tested on, and those it learned from. Others it has never met.
    private(set) var heldOut: Set<URL> = []
    private(set) var learned: Set<URL> = []
    /// A world sees this much of a recording before it takes over, so it can't start any earlier.
    nonisolated static let earliest = PlaySession.leastSeen

    /// The recording the chosen start is in.
    var startedRecording: LibraryRecording? { if case .recording(let u, _)? = start { library.byURL[u] } else { nil } }

    /// Library › Play from here.
    func choose(recording: URL, at seconds: Double, in world: WorldEntry) {
        guard !isActive else { return }
        selectedWorldID = world.id
        let m = StartMoment.recording(recording, seconds: (max(Self.earliest, seconds) * 10).rounded() / 10)
        start = m
        suggestions.removeAll { $0 == m }
        suggestions.insert(m, at: 0)
        if suggestions.count == 1 { shuffle() }
    }

    func delete(_ m: SavedMoment) {
        guard let w = world else { return }
        let u = w.package.momentFolder(m)
        if start == .saved(u) { start = suggestions.first }
        try? FileManager.default.trashItem(at: u, resultingItemURL: nil)
        reloadMoments()
    }

    func rename(_ m: SavedMoment, to name: String) {
        guard let w = world else { return }
        var n = m; n.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.name.isEmpty else { return }
        try? RecordingIO.encoder.encode(n).write(to: w.package.momentFolder(m).appendingPathComponent("moment.json"), options: .atomic)
        reloadMoments()
    }

    // MARK: Playing

    /// Why the chosen world can't be played (nil = it can).
    var blocked: String? {
        guard let w = world else { return "Choose a world" }
        guard w.isTrained else { return "This world hasn't been trained yet." }
        let missing = downloads.missing(for: w.definition.engine)
        if !missing.isEmpty { return "Needs a download first" }
        if start == nil { return "Choose where to start." }
        return nil
    }

    func toggle() { if isActive { Task { await stop() } } else { play() } }

    /// Why the chosen moment can't be compared (nil = it can).
    var compareBlocked: String? {
        if let b = blocked { return b }
        guard case .recording(_, let t)? = start, let r = startedRecording else { return "Comparing needs a moment from a recording." }
        return r.meta.duration - t < 2 ? "The recording ends right after this moment. Pick an earlier one." : nil
    }

    func compare() { if compareBlocked == nil { play(comparing: true) } }

    func play(recording: Bool = false, comparing: Bool = false) {
        guard !isActive, blocked == nil, let w = world, let s = start else { return }
        if case .recording(let u, _) = s, !FileManager.default.fileExists(atPath: u.path) {
            errorMessage = "That recording is no longer in the Library. Choose another place to start."
            start = nil; suggestions = []; shuffle()
            return
        }
        errorMessage = nil; notice = nil; lastRecording = nil
        self.comparing = comparing
        comparison = PlaySession.Comparison()
        if comparing, case .recording(let u, _) = s { comparesTrained = learned.contains(u) }
        inWindow = settings.stored.playsInWindow && !comparing
        stats = PlayStats()
        aspect = w.definition.facts?.aspect ?? 1.6
        playing = w
        recordWhenPlaying = recording
        if training.isActive, training.phase != .paused, settings.stored.pausesTrainingWhilePlaying { training.pause(); pausedTraining = true }
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "Playing inside a world")
        frames.clear()
        realFrames.clear()
        showStill(s, w)
        phase = .loading("Opening the world")
        if inWindow { openWindow(w) }
        let ses = PlaySession(.init(world: w.url, start: s, options: options, pretrainedRoot: settings.paths.pretrainedRoot, compares: comparing))
        session = ses
        ses.onFrame = { [frames] pb in frames.show(pb) }
        if comparing {
            ses.onReal = { [realFrames] pb in realFrames.show(pb) }
            ses.onComparison = { [weak self, weak ses] c in MainActor.assumeIsolated { if let self, let ses, ses === self.session { self.comparison = c } } }
        }
        ses.onPhase = { [weak self, weak ses] p in MainActor.assumeIsolated { if let self, let ses, ses === self.session { self.sessionPhase(p) } } }
        ses.onStats = { [weak self, weak ses] s in MainActor.assumeIsolated { if let self, let ses, ses === self.session { self.stats = s; self.shape(ses.aspect) } } }
        ses.onRecordingTrouble = { [weak self, weak ses] m in MainActor.assumeIsolated {
            guard let self, let ses, ses === self.session, self.isRecording else { return }
            Task { await self.stopRecording(); self.errorMessage = m + (self.lastRecording == nil ? "" : " What was recorded until then is saved.") }
        } }
        ses.onRecordingEnded = { [weak self] r in MainActor.assumeIsolated { self?.recordingEnded(r) } }
        Task {
            await waitUntilClosed()
            if session === ses { running = true; frames.open(); realFrames.open(); ses.start() }
        }
    }

    /// The moment's own picture, shown until the world draws its first one.
    private func showStill(_ s: StartMoment, _ w: WorldEntry) {
        Task {
            let img: CGImage? = switch s {
            case .recording(let u, let t): await StartPictures.image(recording: u, seconds: t, maxWidth: 1280)
            case .saved(let u): await Task.detached { NSImage(contentsOf: u.appendingPathComponent("image.jpg"))?.cgImage(forProposedRect: nil, context: nil, hints: nil) }.value
            }
            if case .loading = phase, !frames.hasFrames { frames.show(img); if comparing { realFrames.show(img) } }
        }
    }

    private func sessionPhase(_ p: PlayPhase) {
        switch p {
        case .playing:
            phase = .playing
            if let a = session?.aspect { shape(a) }
            // You went elsewhere while it was opening: it waits for you, and recording waits with it.
            if !inWindow, !isSeen() { return pause() }
            if recordWhenPlaying { recordWhenPlaying = false; startRecording() }
        case .failed(let m):
            let saved = lastRecording != nil
            finish(); closing = nil
            errorMessage = m + (saved ? " What you recorded until then is saved." : "")
        case .idle: finish(); closing = nil
        default: phase = p
            if p == .paused { letGo() }
        }
    }

    func togglePause() { if isPaused { resume() } else { pause() } }
    func pause() { guard isPlaying else { return }; letGo(); session?.pause(); phase = .paused }
    func resume() { guard isPaused else { return }; session?.resume(); phase = .playing }
    func restart() { guard isPlaying || isPaused else { return }; session?.input.releaseAll(); session?.restart(); say("Back to the start", "arrow.counterclockwise"); if isPaused { resume() } }
    func rewind() { guard isPlaying || isPaused else { return }; session?.rewind(seconds: 5); say("Back 5 seconds", "gobackward.5") }

    /// Waits until the last world has let go of the graphics chip. The app mustn't quit under it.
    func waitUntilClosed(timeout: Double = 15) async {
        let end = Date().addingTimeInterval(timeout)
        while closing != nil, Date() < end { try? await Task.sleep(for: .milliseconds(30)) }
    }

    func stop() async {
        guard isActive else { return }
        letGo()
        if isRecording { await stopRecording() }
        session?.stop()
        finish()
    }

    /// Ends right now without waiting (the app is quitting and nothing is being recorded).
    func stopNow() { letGo(); session?.stop(); finish() }

    private func finish() {
        letGo()
        recordingSince = nil; recordingKind = nil; recordWhenPlaying = false
        frames.close(); realFrames.close()
        gameWindow?.close(); gameWindow = nil
        if let s = session, running {
            closing = s
            s.onPhase = { [weak self, weak s] p in MainActor.assumeIsolated { if !p.isActive, self?.closing === s { self?.closing = nil } } }
        }
        session = nil; running = false
        if let a = activity { ProcessInfo.processInfo.endActivity(a); activity = nil }
        phase = .idle
        playing = nil
        inWindow = false; comparing = false
        if pausedTraining { pausedTraining = false; training.resume() }
        reloadMoments()
    }

    // MARK: Input

    func capture(centre: CGPoint?) {
        guard isPlaying, !MouseCapture.shared.isOn else { return }
        MouseCapture.shared.capture(at: centre) { [weak self] in self?.isCaptured = false; self?.session?.input.releaseAll() }
        isCaptured = true
    }

    /// Frees the mouse and lets go of every key.
    func letGo() {
        MouseCapture.shared.release()
        session?.input.releaseAll()
    }

    /// Esc: the first press frees the mouse, the next one pauses, and one more goes on. While the world
    /// is still opening, it cancels.
    func escape() {
        if isCaptured { letGo() } else if isPlaying { pause() } else if isPaused { resume() } else if isActive { Task { await stop() } }
    }

    /// While comparing, the recording's keys and mouse drive the world, so yours have nothing to do.
    var usesMouse: Bool { !comparing && playing?.definition.facts?.usesMouse ?? true }

    // MARK: Its own window

    private func openWindow(_ w: WorldEntry) {
        let g = GameWindow(player: self, title: w.name, aspect: aspect, width: settings.stored.gameWindowWidth)
        g.onClose = { [weak self] in Task { await self?.stop() } }
        g.onResize = { [weak self] width in self?.settings.stored.gameWindowWidth = width }
        gameWindow = g
        g.show()
    }

    private func shape(_ a: Double) {
        guard a > 0, a != aspect else { return }
        aspect = a
        gameWindow?.setAspect(a)
    }

    /// Brings the world's window to the front, ready for AgentTrainer (or you) to play in.
    func showWindow() { gameWindow?.show() }

    // MARK: Moments, recording

    func say(_ text: String, _ symbol: String) {
        let n = Notice(text: text, symbol: symbol)
        notice = n
        Task { try? await Task.sleep(for: .seconds(2.5)); if notice == n { notice = nil } }
    }

    func saveMoment() {
        guard isPlaying || isPaused, let s = session else { return }
        let name = Date().formatted(.dateTime.month(.abbreviated).day().hour().minute())
        Task {
            do { _ = try await s.saveMoment(name: name); say("Moment saved", "bookmark.fill"); reloadMoments() }
            catch { say("Couldn't save this moment: \(error.localizedDescription)", "exclamationmark.triangle.fill") }
        }
    }

    func toggleRecording() {
        if isRecording { Task { await stopRecording() } } else if isPlaying || isPaused { startRecording() }
    }

    private func startRecording() {
        guard let s = session, let w = playing, !isRecording, !savingRecording else { return }
        let kind = settings.stored.recordKind, folder = settings.folder(for: kind)
        let name = "\(w.name) \(Self.stamp.string(from: Date()))".replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: ".")
        do {
            // Made only now, the first time something is recorded. The Library itself is never made here.
            if kind == .recording, settings.stored.recordingFolder == nil, !FileManager.default.fileExists(atPath: library.root.path) {
                throw RecordError.noLibrary
            }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try s.startRecording(kind, to: folder, name: name)
            recordingSince = Date(); recordingKind = kind; lastRecording = nil
            say(kind == .video ? "Recording a video" : "Recording for AgentTrainer", "record.circle")
        } catch { say("Couldn't start recording: \(error.localizedDescription)", "exclamationmark.triangle.fill") }
    }

    func stopRecording() async {
        guard let s = session, isRecording else { return }
        let kind = recordingKind
        recordingSince = nil; recordingKind = nil; savingRecording = true
        do {
            lastRecording = try await s.stopRecording()
            say("Recording saved", "checkmark.circle.fill")
            if kind == .recording { library.refreshInBackground() }
        } catch {
            say("The recording couldn't be saved", "exclamationmark.triangle.fill")
            errorMessage = "The recording couldn't be saved: \(error.localizedDescription)"
        }
        savingRecording = false
    }

    /// The session ended by itself and finished its recording on the way out.
    private func recordingEnded(_ r: Result<URL, Error>) {
        let kind = recordingKind
        recordingSince = nil; recordingKind = nil
        if case .success(let u) = r { lastRecording = u; if kind == .recording { library.refreshInBackground() } }
    }

    private static let stamp: DateFormatter = { let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH.mm.ss"; return f }()
    enum RecordError: LocalizedError {
        case noLibrary
        var errorDescription: String? { "AgentTrainer's Library isn't there. Choose another folder, or record a video." }
    }

    func nextQuality() {
        let all = PlayQuality.allCases, i = all.firstIndex(of: options.quality) ?? 0
        options.quality = all[(i + 1) % all.count]
        say("Picture: \(options.quality.title)", "sparkles.tv")
    }

    func perform(_ c: PlayCommand) {
        switch c {
        case .startStop: toggle()
        case .pause: togglePause()
        case .restart: restart()
        case .rewind: rewind()
        case .saveMoment: saveMoment()
        case .record: toggleRecording()
        case .quality: nextQuality()
        case .keys: settings.stored.showsKeys.toggle()
        }
    }

    /// Snapshot-only: the playing screen without a world.
    func previewForSnapshot(_ w: WorldEntry, phase p: PlayPhase, image: CGImage?, recording: Bool, held: Set<Int>) {
        selectedWorldID = w.id
        playing = w; phase = p; aspect = w.definition.facts?.aspect ?? 1.6
        stats.fps = 15.6; stats.chunkMilliseconds = 256; stats.delayMilliseconds = 312; stats.playedSeconds = 84; stats.speed = 0.98
        frames.show(image)
        recordingSince = recording ? Date().addingTimeInterval(-42) : nil
        recordingKind = recording ? .video : nil
        snapshotHeld = held
    }
    /// Snapshot-only: comparing, with made-up results.
    func previewForSnapshot(comparing c: PlaySession.Comparison, real: CGImage?, trained: Bool) {
        comparing = true; comparison = c; comparesTrained = trained
        realFrames.show(real)
    }

    /// Snapshot-only: the world in its own window.
    func previewWindowForSnapshot(_ w: WorldEntry) -> NSWindow? { inWindow = true; openWindow(w); return gameWindow?.window }

    @ObservationIgnored private var snapshotHeld: Set<Int>?
    /// What lights up on the on-screen keys: the recording's keys while comparing, else what is held.
    var heldButtons: Set<Int> { comparing ? comparison.held : snapshotHeld ?? session?.input.heldButtons ?? [] }
}
