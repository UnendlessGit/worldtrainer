import AppKit
import Foundation
import IOKit
import Observation
import WTCore

/// Receives engine events on the XPC connection.
final class EngineEventReceiver: NSObject, EngineClientProtocol {
    let handler: (TrainingEvent) -> Void
    init(_ handler: @escaping (TrainingEvent) -> Void) { self.handler = handler }
    func receive(_ event: Data) { if let e = TrainingEvent.decode(event) { handler(e) } }
}

/// Starts and follows training in the XPC engine, and shows any world's past training from its log.
@MainActor @Observable
final class TrainingController {
    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let worlds: WorldStore
    @ObservationIgnored private let library: LibraryStore
    @ObservationIgnored private let downloads: DownloadCenter
    @ObservationIgnored private var connection: NSXPCConnection?

    private(set) var jobWorldID: UUID?
    private(set) var phase: TrainingPhase?
    /// Where the run is among the four stages (checks, saves and pauses don't change it).
    private(set) var stage: TrainingPhase?
    private(set) var message = ""
    private(set) var preparation: PreparationProgress?
    private(set) var logs: [String] = []
    /// The running job's newest step (also while another world is shown).
    private(set) var live: WorldProgress?
    /// Seconds per step over the last steps, for the time left.
    @ObservationIgnored private var recentPace: [Double] = []
    /// Bumped when a new preview clip is ready.
    private(set) var previewRevision = 0
    var errorMessage: String?

    /// The world whose history is loaded (the one shown in Training).
    private(set) var shownWorldID: UUID?
    private(set) var history = TrainingHistory()
    /// Worlds another process (the command line, or a copy of the app) is training now.
    private(set) var elsewhere = Set<UUID>()
    func isTrainedElsewhere(_ id: UUID) -> Bool { elsewhere.contains(id) }

    private(set) var gpuUtilization: Double?
    private(set) var thermal = ProcessInfo.processInfo.thermalState
    @ObservationIgnored private let reader = TrainingLogReader()
    @ObservationIgnored private var monitor: Timer?
    /// Called when a job ends (nil = it went fine or was stopped).
    @ObservationIgnored private var onEnd: [() -> Void] = []
    /// Held while a job runs. Without it macOS App Naps this app when its window is hidden or
    /// covered, and the XPC engine loses priority with it (measured in AgentTrainer: 2× slower).
    @ObservationIgnored private var activity: NSObjectProtocol?

    init(settings: AppSettings, worlds: WorldStore, library: LibraryStore, downloads: DownloadCenter) {
        self.settings = settings; self.worlds = worlds; self.library = library; self.downloads = downloads
        monitor = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    // MARK: State

    var isActive: Bool { phase?.isActive == true }
    func isTraining(_ id: UUID?) -> Bool { isActive && id != nil && jobWorldID == id }

    var footerLine: String? {
        guard isActive else { return nil }
        if phase == .paused { return "Training paused" }
        if stage == .preparing {
            return "Preparing recordings" + (preparedShare.map { " \(Int($0 * 100))%" } ?? "")
        }
        guard let p = live else { return phase?.title }
        return "Training \(Int(min(1, max(0, p.fraction)) * 100))%" + (secondsLeft.map { " · \($0.roughDuration) left" } ?? "")
    }

    /// How much of the recordings is prepared. (The engine counts in its own pieces, not recordings.)
    var preparedShare: Double? { preparation.flatMap { $0.total > 0 ? min(1, Double($0.done) / Double($0.total)) : nil } }

    var secondsLeft: Double? {
        guard isActive, phase != .paused, stage != .preparing, let p = live, !recentPace.isEmpty else { return nil }
        let now = recentPace.reduce(0, +) / Double(recentPace.count)
        return worlds.entry(jobWorldID).map { Self.secondsLeft(p, now: now, $0.definition, history: shownWorldID == jobWorldID ? history : nil) }
    }

    /// Time left with each stage at its own pace: a long-play step takes about five times an ordinary one.
    static func secondsLeft(_ p: WorldProgress, now: Double, _ d: WorldDefinition, history h: TrainingHistory?) -> Double {
        RunPlan(total: p.totalSteps - p.runStart, training: d.training).seconds(after: p.step - p.runStart, d) { $0 == p.stage ? now : h?.secondsPerStep(in: $0) }
    }

    private func tick() {
        // Only publish changes, so an idle window doesn't redraw every second.
        let t = ProcessInfo.processInfo.thermalState
        if t != thermal { thermal = t }
        ticks += 1
        if ticks % 2 == 0 { lookElsewhere() }
        guard watching else { return }
        let g = GPUMonitor.utilization()
        if g != gpuUtilization { gpuUtilization = g }
        if ticks % 2 == 0, let id = shownWorldID, !isTraining(id) { Task { await follow() } }
    }
    @ObservationIgnored private var ticks = 0

    /// Whatever trains a world holds its lock, however quiet it is.
    private func lookElsewhere() {
        guard !LaunchMode.isSnapshot else { return }
        let now = Set(worlds.worlds.filter { isElsewhere($0) }.map(\.id))
        if now != elsewhere { elsewhere = now }
    }
    private func isElsewhere(_ e: WorldEntry) -> Bool { !((isActive || engineBusy) && jobWorldID == e.id) && TrainingLock.isHeld(e.package) }
    /// A world is open in Play (set by the app model).
    @ObservationIgnored var playIsOpen: () -> Bool = { false }
    /// The Training tab is on screen.
    @ObservationIgnored var watching = false

    // MARK: History

    /// Shows a world's past training (from its log; live events go on top).
    func show(_ e: WorldEntry) {
        guard shownWorldID != e.id else { return }
        shownWorldID = e.id
        history = TrainingHistory()
        if !isActive { phase = nil; stage = nil; message = ""; preparation = nil; logs = []; errorMessage = nil }
        Task { await follow(fromStart: true) }
    }

    func reload() { Task { await follow(fromStart: true) } }

    /// Picks up new lines of the shown world's log, e.g. while the command line trains it.
    private func follow(fromStart: Bool = false) async {
        guard let id = shownWorldID, let e = worlds.entry(id) else { return }
        let u = await reader.read(e.package.logURL, fromStart: fromStart)
        guard id == shownWorldID else { return }
        if u.restarted { history = TrainingHistory() }
        if !u.lines.isEmpty { history.add(u.lines) }
        if !u.lines.isEmpty, elsewhere.contains(id) { previewRevision += 1 }
    }

    // MARK: Engine

    /// From a job's start until the engine has cleaned up after it.
    @ObservationIgnored private var engineBusy = false
    @ObservationIgnored private var runID: UUID?
    /// Self-tests put a pretend engine here.
    @ObservationIgnored var engineForTests: EngineServiceProtocol?

    private func engine() -> EngineServiceProtocol? {
        if let engineForTests { return engineForTests }
        if connection == nil {
            let c = NSXPCConnection(serviceName: EngineXPC.serviceName)
            c.remoteObjectInterface = NSXPCInterface(with: EngineServiceProtocol.self)
            c.exportedInterface = NSXPCInterface(with: EngineClientProtocol.self)
            c.exportedObject = EngineEventReceiver { [weak self] e in DispatchQueue.main.async { MainActor.assumeIsolated { self?.handle(e) } } }
            c.setCodeSigningRequirement(EngineXPC.serviceRequirement)
            c.invalidationHandler = { [weak self, weak c] in DispatchQueue.main.async { MainActor.assumeIsolated { self?.engineLost(c) } } }
            c.interruptionHandler = { [weak self, weak c] in DispatchQueue.main.async { MainActor.assumeIsolated { self?.engineLost(c) } } }
            c.resume()
            connection = c
        }
        return connection?.remoteObjectProxyWithErrorHandler { [weak self] e in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.engineFailed(e) } }
        } as? EngineServiceProtocol
    }

    private func engineFailed(_ e: Error) {
        // It was there and went away: the same news as `engineLost`, whichever arrives first.
        if (e as NSError).domain == NSCocoaErrorDomain, (e as NSError).code == NSXPCConnectionInterrupted { return engineLost(nil) }
        engineBusy = false
        guard isActive else { return }
        end(.failed, "The training engine couldn't be reached: \(e.localizedDescription) Try again; if it keeps happening, reinstall WorldTrainer.")
    }

    func engineLost(_ c: NSXPCConnection?) {
        guard c == nil || c === connection else { return }
        connection?.invalidationHandler = nil
        connection?.invalidate()
        connection = nil
        engineBusy = false
        guard isActive else { return }
        let saved = worlds.entry(jobWorldID)?.isTrained == true
        end(.failed, "The training engine stopped unexpectedly, most likely because memory ran out. "
            + (saved ? "The last checkpoint is safe: press Continue to go on from it." : "Nothing was saved yet, so training starts over.")
            + " Closing other big apps, or a lower memory limit in Settings › Performance, helps.")
    }

    private func end(_ p: TrainingPhase, _ error: String? = nil) {
        phase = p
        pausing = false; underneath = nil
        if let error { errorMessage = error }
        message = ""
        worlds.refresh()
        syncActivity()
        tellDock(ended: p)
        let waiting = onEnd; onEnd = []
        waiting.forEach { $0() }
    }

    /// Training takes hours, so the Dock icon says how far it is, and asks for a look when it is over.
    private func tellDock(ended: TrainingPhase? = nil) {
        guard let app = NSApp, !LaunchMode.isSnapshot else { return }
        switch ended {
        case nil: app.dockTile.badgeLabel = live.map { "\(Int($0.fraction * 100))%" }
        case .finished where !app.isActive: app.dockTile.badgeLabel = "Done"; app.requestUserAttention(.informationalRequest)
        case .failed where !app.isActive: app.dockTile.badgeLabel = "!"; app.requestUserAttention(.informationalRequest)
        default: app.dockTile.badgeLabel = nil
        }
    }
    /// You came back to the app: "Done" has been seen.
    func seen() { if !isActive { NSApp?.dockTile.badgeLabel = nil } }

    private func syncActivity() {
        let running = isActive && phase != .paused
        if running, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "Training a world")
        } else if !running, let a = activity {
            ProcessInfo.processInfo.endActivity(a)
            activity = nil
        }
    }

    // MARK: Starting

    /// What a world would train on now.
    struct TrainingSet { var train: [LibraryRecording]; var heldOut: [LibraryRecording]; var noInputs: Int
        var seconds: Double { train.reduce(0) { $0 + $1.meta.duration } }
    }

    func data(for d: WorldDefinition) -> TrainingSet {
        let all = library.recordings(for: d)
        let usable = all.filter { !$0.hasNoInputs }
        let s = Self.split(usable, id: { $0.meta.id }, share: d.training.validationShare)
        return TrainingSet(train: s.train, heldOut: s.heldOut, noInputs: all.count - usable.count)
    }

    /// Which recordings are held out. Decided by each recording's id alone, so adding more recordings
    /// (or training again) never moves one from one side to the other. With three or more, at least
    /// one is always held out.
    nonisolated static func split<T>(_ items: [T], id: (T) -> UUID, share: Double) -> (train: [T], heldOut: [T]) { HeldOut.split(items, id: id, share: share) }

    /// What a run of this world would do now.
    func plan(_ d: WorldDefinition) -> RunPlan {
        RunPlan(steps: d.training.steps > 0 ? d.training.steps : WorldTraining.automaticSteps(seconds: data(for: d).seconds, clipSeconds: d.clipSeconds, engine: d.engine), training: d.training)
    }

    /// How long that takes, in words: "about 4 hours" (nil = there is nothing to learn from yet).
    func duration(_ d: WorldDefinition) -> String? {
        // This world's own pace, if it was trained here before.
        let known = shownWorldID == d.id ? history : nil
        guard !data(for: d).train.isEmpty else { return nil }
        let measured = known?.secondsPerStep() != nil || SystemInfo.chipName.contains("M3 Max")
        return plan(d).seconds(d, measured: { known?.secondsPerStep(in: $0) }).aboutDuration + (measured ? "" : " on an M3 Max")
    }

    /// What pressing Continue does, for the shown world: finish the run that was stopped, or add another one.
    func next(_ e: WorldEntry) -> String? {
        guard e.isTrained, shownWorldID == e.id, let p = history.last else { return nil }
        // The trainer goes on with a stopped run as long as it has its plan and the settings are the same.
        if p.step < p.totalSteps, FileManager.default.fileExists(atPath: e.package.url.appendingPathComponent("run.json").path) {
            let left = Self.secondsLeft(p, now: history.secondsPerStep(in: p.stage) ?? RunPlan.pace(p.stage, e.definition), e.definition, history: history)
            return "Goes on where it stopped: \((p.totalSteps - p.step).formatted()) steps to go, \(left.aboutDuration). With other training settings it starts a new run from here."
        }
        return "Adds another run of \(plan(e.definition).total.formatted()) steps" + (duration(e.definition).map { ", \($0)" } ?? "")
    }

    /// Why this world can't start training now (nil = it can).
    func blocked(_ e: WorldEntry) -> String? {
        if isActive { return jobWorldID == e.id ? "This world is training." : "Another world is training. Stop it first." }
        if playIsOpen() { return "A world is open in Play, and training needs its graphics memory. Stop playing first." }
        if elsewhere.contains(e.id) { return "Another process is training this world right now. Wait until it finishes." }
        return nil
    }

    func start(_ e: WorldEntry, resumeFrom: String? = nil) {
        lookElsewhere()
        guard blocked(e) == nil else { errorMessage = blocked(e); return }
        let d = e.definition
        let missing = downloads.missing(for: d.engine)
        guard missing.isEmpty else {
            errorMessage = "\(missing.map(\.title).joined(separator: " and ")) \(missing.count == 1 ? "isn't" : "aren't") downloaded yet. Download \(missing.count == 1 ? "it" : "them") below, then start."
            return
        }
        let data = data(for: d)
        guard !data.train.isEmpty else {
            errorMessage = d.folders.isEmpty ? "Choose the folders to learn from in Worlds › \(e.name) › Data."
                : data.noInputs > 0 ? "The chosen recordings are videos without keyboard and mouse, so there is nothing to learn the controls from. Choose other folders in Worlds › \(e.name) › Data."
                : "The folders chosen for this world have no recordings yet. Record some gameplay in AgentTrainer, or choose other folders in Worlds › \(e.name) › Data."
            return
        }
        let p = settings.paths
        var req = WorldTrainingRequest(world: e.url, trainRecordings: data.train.map(\.url), heldOutRecordings: data.heldOut.map(\.url),
                                       cacheRoot: p.cacheRoot, pretrainedRoot: p.pretrainedRoot, resumeFrom: resumeFrom, memoryLimitGB: settings.stored.trainingMemoryGB)
        // A new world that starts from another one (only while it has no checkpoints of its own).
        if let s = d.startFrom, !e.isTrained {
            guard let other = worlds.entry(s.worldID), let c = s.checkpoint ?? other.playCheckpoint?.name, FileManager.default.fileExists(atPath: other.package.weights(c).path) else {
                errorMessage = "The world this one starts from is gone or has no checkpoint. Choose another starting point in Worlds › \(e.name) › General."
                return
            }
            req.startWeights = other.package.weights(c)
        }
        guard let body = try? JSONEncoder().encode(req) else { errorMessage = "Couldn't prepare the training job."; return }
        errorMessage = nil
        logs = []; preparation = nil; live = nil; recentPace = []; stopping = false
        phase = .preparing; stage = .preparing; message = "Starting"
        jobWorldID = e.id
        if shownWorldID != e.id { show(e) }
        syncActivity()
        let run = UUID()
        runID = run
        Task {
            // The last job may still be putting its things away.
            for _ in 0 ..< 600 where engineBusy { try? await Task.sleep(for: .milliseconds(50)) }
            guard runID == run, isActive else { return }
            if stopping { return end(.stopped) }
            submit(body)
        }
    }

    private func submit(_ body: Data) {
        engineBusy = true
        engine()?.submit(body) { [weak self] err in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if let err { self.engineBusy = false; self.end(.failed, err); return }
                    // Keeps the engine at this app's priority until the job ends; without an open
                    // request macOS slows it to about half speed after a few minutes. The answer
                    // comes once the engine is free for the next job.
                    self.engine()?.holdPriority { [weak self] in
                        DispatchQueue.main.async { MainActor.assumeIsolated { self?.engineBusy = false } }
                    }
                }
            }
        }
    }

    /// Asked to pause; the engine hasn't answered yet.
    private(set) var pausing = false
    /// What the engine was doing when it was paused. It says nothing while it waits, so being paused is
    /// remembered here, and what it reports about the step it was still finishing doesn't end the pause.
    @ObservationIgnored private var underneath: TrainingPhase?
    var canPause: Bool { isActive && phase != .paused }

    func pause() {
        guard canPause, !pausing, !stopping else { return }
        pausing = true; message = "Pausing after this step…"
        engine()?.control("pause") { [weak self] ok in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard let self, self.isActive, self.pausing else { return }
                self.pausing = false; self.message = ""
                if ok { self.underneath = self.phase; self.phase = .paused; self.syncActivity() }
            } }
        }
    }

    func resume() {
        guard isActive else { return }
        pausing = false; message = "Going on…"
        engine()?.control("resume") { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard let self, self.phase == .paused else { return }
                self.phase = self.underneath ?? self.stage ?? .training; self.underneath = nil; self.message = ""
                self.syncActivity()
            } }
        }
    }

    /// Asked to stop: whatever ends the job now isn't a failure.
    @ObservationIgnored private var stopping = false
    func stop() { guard isActive else { return }; stopping = true; engine()?.control("stop") { _ in }; message = "Stopping and saving…" }

    /// Stops and waits until the engine has saved (or `timeout` passes). For quitting.
    func stopAndWait(timeout: Double) async {
        guard isActive else { return }
        stop()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            var done = false
            let finish = { if !done { done = true; c.resume() } }
            onEnd.append(finish)
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { finish() }
        }
    }

    func handle(_ e: TrainingEvent) {
        // Late words from a job that was already ended here (a lost engine) change nothing.
        guard jobWorldID != nil, isActive else { return }
        let shown = jobWorldID == shownWorldID
        switch e {
        case .phase(let p, let m):
            message = m
            if !p.isActive { pausing = false }
            if [.preparing, .training, .selfPlay, .picture].contains(p) { stage = p }
            if !p.isActive { end(p); message = m }
            else if phase == .paused, p != .paused { underneath = p; message = "" }
            else { phase = p; syncActivity() }
        case .preparation(let p): preparation = p
        case .facts(let f): if let id = jobWorldID { worlds.update(id) { $0.facts = f } }
        case .progress(let p):
            if live?.stage != p.stage { recentPace = [] }
            if p.secondsPerStep.isFinite, p.secondsPerStep > 0 { recentPace.append(p.secondsPerStep); if recentPace.count > 20 { recentPace.removeFirst() } }
            live = p
            tellDock()
            if shown { history.add(p) }
        case .validation(let v): if shown { history.add(v) }
        case .checkpoint: worlds.refresh()
        case .preview: previewRevision += 1
        case .log(let s): logs.append(s); if logs.count > 200 { logs.removeFirst(logs.count - 200) }
        case .failed(let m): if stopping { end(.stopped) } else { end(.failed, m) }
        }
    }

    /// Snapshot-only: shows a run in progress without an engine.
    func previewForSnapshot(_ e: WorldEntry, phase p: TrainingPhase, stage s: TrainingPhase, preparation prep: PreparationProgress?, logs l: [String]) {
        show(e)
        jobWorldID = e.id; phase = p; stage = s; preparation = prep; logs = l; message = ""
        Task {
            try? await Task.sleep(for: .milliseconds(500))
            live = history.last; recentPace = history.secondsPerStep(in: history.lastStage).map { [$0] } ?? []
        }
    }
}

enum GPUMonitor {
    /// "Device Utilization %" from the GPU's IOAccelerator performance statistics.
    static func utilization() -> Double? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer { IOObjectRelease(service); service = IOIteratorNext(iterator) }
            var props: Unmanaged<CFMutableDictionary>?
            if IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
               let d = props?.takeRetainedValue() as? [String: Any], let perf = d["PerformanceStatistics"] as? [String: Any],
               let u = perf["Device Utilization %"] as? Int {
                return Double(u)
            }
        }
        return nil
    }
}
