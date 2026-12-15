import AppKit
import CoreImage
import CoreVideo
import Foundation
import WTCore

/// Headless checks: `--selftest-app` runs them all and exits with 0 when everything holds.
enum SelfTest {
    @MainActor private static var failures = 0
    @MainActor private static func check(_ ok: Bool, _ what: String) {
        print((ok ? "ok    " : "FAIL  ") + what)
        if !ok { failures += 1 }
    }

    @MainActor static func runIfRequested(app: AppModel) async {
        if let name = LaunchMode.value("--selftest-play") { await play(app, world: name) }
        if let name = LaunchMode.value("--selftest-window") { await window(app, world: name) }
        if let name = LaunchMode.value("--selftest-compare") { await compare(app, world: name) }
        if let name = LaunchMode.value("--selftest-train") { await train(app, world: name) }
        guard LaunchMode.has("--selftest-app") else { return }
        _ = await wait(10) { NSApp.windows.contains { $0.isVisible && $0.styleMask.contains(.titled) } }
        try? await Task.sleep(for: .seconds(0.5))
        let focus = NSApp.windows.first { $0.isVisible && $0.styleMask.contains(.titled) }?.firstResponder
        check(!(focus is NSTextView), "no text field takes the keyboard at launch (\(focus.map { String(describing: type(of: $0)) } ?? "none"))")
        await windowSizes(app)
        split()
        history()
        await logReader()
        settings()
        await worlds()
        await library(app)
        await trainingFlow(app)
        mouse()
        print(failures == 0 ? "all passed" : "\(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }

    /// Tabs changing while the window is small and being resized: SwiftUI once resized the window in the
    /// middle of such a layout, and AppKit threw.
    @MainActor private static func windowSizes(_ app: AppModel) async {
        guard let w = NSApp.windows.first(where: { $0.isVisible && $0.styleMask.contains(.titled) }) else { check(false, "the window is open"); return }
        let before = w.frame, tab = app.tab
        check(w.minSize.width >= 1100 && w.minSize.height >= 720, "the window keeps its smallest size (\(Int(w.minSize.width)) × \(Int(w.minSize.height)))")
        for i in 0 ..< 60 {
            app.tab = AppTab.allCases[i % AppTab.allCases.count]
            let small = i % 3 != 0
            w.setFrame(NSRect(x: before.minX, y: before.minY, width: small ? w.minSize.width : 1400, height: small ? w.minSize.height : 900), display: true, animate: i % 5 == 0)
            try? await Task.sleep(for: .milliseconds(i % 4 == 0 ? 60 : 8))
        }
        check(w.frame.width >= 1100, "resizing and changing tabs together is safe")
        app.tab = tab
        w.setFrame(before, display: true)
    }

    /// `--selftest-play <world name> --worlds-root <scratch> --out <scratch>`: plays a world for real in the
    /// app's window, with keys and mouse sent through AppKit, and records it both ways.
    @MainActor private static func play(_ app: AppModel, world name: String) async {
        let out = URL(fileURLWithPath: LaunchMode.value("--out") ?? NSTemporaryDirectory(), isDirectory: true)
        func wait(_ s: Double, _ ok: @MainActor () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(s)
            while Date() < end { if ok() { return true }; try? await Task.sleep(for: .milliseconds(30)) }
            return ok()
        }
        _ = await wait(20) { app.library.loaded && NSApp.windows.contains { $0.isVisible && $0.styleMask.contains(.titled) } }
        guard let w = app.worlds.worlds.first(where: { $0.name == name }), let window = NSApp.windows.first(where: { $0.isVisible && $0.styleMask.contains(.titled) }) else {
            print("no such world, or no window: \(app.worlds.worlds.map(\.name)), \(NSApp.windows.map { "\(type(of: $0)) \($0.isVisible)" })"); exit(1)
        }
        let p = app.player
        app.settings.stored.videoFolder = out.appendingPathComponent("Videos").path
        app.settings.stored.recordingFolder = out.appendingPathComponent("Recordings").path
        app.settings.stored.recordKind = .video
        if LaunchMode.value("--smooth") != nil { app.settings.stored.play.smoothMotion = true }
        NSApp.activate(); window.makeKeyAndOrderFront(nil)
        p.selectedWorldID = w.id
        app.tab = .play
        check(await wait(10) { p.start != nil }, "start moments are offered (\(p.suggestions.count))")
        check(p.blocked == nil, "ready to play (\(p.blocked ?? "nothing missing"))")
        let t0 = Date()
        p.play(recording: true)
        check(await wait(240) { p.isPlaying || p.errorMessage != nil } && p.isPlaying, String(format: "plays after %.1f s %@", Date().timeIntervalSince(t0), p.errorMessage ?? ""))
        guard p.isPlaying, let input = p.session?.input else { exit(1) }
        check(await wait(20) { p.frames.shown > 8 }, "pictures arrive")
        check(await wait(5) { p.isRecording }, "recording started by itself")
        let view = window.firstResponder as? GameNSView
        check(view != nil, "the game view has the keyboard (\(window.firstResponder.map { String(describing: type(of: $0)) } ?? "nothing"))")
        func key(_ code: UInt16, _ down: Bool, _ flags: NSEvent.ModifierFlags = [], repeats: Bool = false) {
            if let e = NSEvent.keyEvent(with: down ? .keyDown : .keyUp, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                        characters: "w", charactersIgnoringModifiers: "w", isARepeat: repeats, keyCode: code) { NSApp.postEvent(e, atStart: false) }
        }
        func mouse(_ type: NSEvent.EventType) {
            if let e = NSEvent.mouseEvent(with: type, location: NSPoint(x: window.frame.width / 2, y: window.frame.height / 2), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) { NSApp.postEvent(e, atStart: false) }
        }
        key(0x0D, true); key(0x0D, true, repeats: true)
        check(await wait(2) { input.heldButtons == [87] }, "W goes down in the world")
        try? await Task.sleep(for: .seconds(2))
        key(0x0D, false)
        check(await wait(2) { input.heldButtons.isEmpty }, "and up again")
        if !window.isKeyWindow { print("note  the window isn't in front, so AppKit would swallow the clicks: skipped") }
        if p.usesMouse, window.isKeyWindow {
            mouse(.leftMouseDown); mouse(.leftMouseUp)
            check(await wait(2) { p.isCaptured } && input.heldButtons.isEmpty, "a click on the picture takes the mouse, without clicking in the world")
            mouse(.leftMouseDown)
            check(await wait(2) { input.heldButtons == [1] }, "the next click reaches the world")
            mouse(.leftMouseUp)
            check(await wait(2) { input.heldButtons.isEmpty }, "and lets go")
            key(0x0D, true)
            _ = await wait(1) { input.heldButtons == [87] }
            key(0x35, true)
            check(await wait(2) { !p.isCaptured && p.isPlaying && input.heldButtons.isEmpty }, "Esc frees the mouse and lets go of the keys")
        }
        key(0x0D, false)
        let rate = p.stats
        key(0x35, true)
        check(await wait(2) { p.isPaused }, "Esc pauses")
        let n = p.frames.shown
        try? await Task.sleep(for: .seconds(1.2))
        check(p.frames.shown - n <= 8, "no new pictures while paused (\(p.frames.shown - n))")
        key(0x31, true); key(0x31, false)
        check(await wait(2) { p.isPlaying }, "Space goes on")
        let before = p.saved.count
        p.saveMoment()
        check(await wait(20) { p.saved.count == before + 1 }, "a moment is saved, with its picture")
        let t1 = Date(), shown = p.frames.shown
        p.rewind()
        check(await wait(60) { p.frames.shown > shown + 8 } && p.isPlaying, String(format: "goes back 5 seconds and plays on (%.1f s)", Date().timeIntervalSince(t1)))
        if let pb = p.frames.last { savePNG(pb, out.appendingPathComponent("last-picture.png")) }
        await p.stopRecording()
        check(p.lastRecording?.pathExtension == "mp4" && size(p.lastRecording) > 10_000, "video saved: \(p.lastRecording?.lastPathComponent ?? "none"), \(size(p.lastRecording)) bytes")
        app.settings.stored.recordKind = .recording
        p.toggleRecording()
        check(await wait(2) { p.isRecording }, "records again, for AgentTrainer")
        let from = p.frames.shown
        key(0x02, true); _ = await wait(30) { p.frames.shown > from + 24 }; key(0x02, false); _ = await wait(30) { p.frames.shown > from + 32 }
        await p.stop()
        await p.waitUntilClosed()
        check(!p.holdsGraphics, "the world let go of the graphics chip")
        check(!p.isActive && !MouseCapture.shared.isOn, "stopped")
        let r = LibraryFileSystem(root: app.settings.recordingFolder).recordings(in: app.settings.recordingFolder, recursive: true).first
        check(r != nil && r!.meta.duration >= 0.9 && r!.meta.eventCount >= 1, "stopping finishes the recording: \(r.map { String(format: "%.1f s, %d frames, %d events", $0.meta.duration, $0.meta.frameCount, $0.meta.eventCount) } ?? "none")")
        // Quitting in the middle of play, as ⌘Q does: the process must end by itself, without a crash.
        p.play()
        check(await wait(240) { p.isPlaying } , "plays again")
        _ = await wait(20) { p.frames.shown > 4 }
        print(failures == 0 ? "all passed, quitting while playing" : "\(failures) failed"); fflush(stdout)
        if LaunchMode.has("--quit") {
            // From the run loop, like the menu does (a main-queue block would hold up the waiting).
            NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0)
            return
        }
        // Never exit under a running world: the graphics code crashes when it is torn down mid-picture.
        await p.stop()
        await p.waitUntilClosed(timeout: 60)
        print(String(format: "pace: %.1f pictures/s, %.0f ms per chunk, %.0f ms key delay, speed %.2f", rate.fps, rate.chunkMilliseconds, rate.delayMilliseconds, rate.speed))
        print(failures == 0 ? "all passed" : "\(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }

    @MainActor private static func wait(_ s: Double, _ ok: @MainActor () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(s)
        while Date() < end { if ok() { return true }; try? await Task.sleep(for: .milliseconds(30)) }
        return ok()
    }

    @MainActor private static func ready(_ app: AppModel, _ name: String) async -> WorldEntry {
        _ = await wait(20) { app.library.loaded && NSApp.windows.contains { $0.isVisible && $0.styleMask.contains(.titled) } }
        guard let w = app.worlds.worlds.first(where: { $0.name == name }) else { print("no such world"); exit(1) }
        app.player.selectedWorldID = w.id
        app.tab = .play
        _ = await wait(10) { app.player.start != nil }
        return w
    }

    @MainActor private static func end() -> Never {
        print(failures == 0 ? "all passed" : "\(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }

    /// `--selftest-window <world> --worlds-root <scratch>`: the world in its own window, played by events
    /// that carry another app's mark, as AgentTrainer posts them, and by a person's.
    @MainActor private static func window(_ app: AppModel, world name: String) async {
        _ = await ready(app, name)
        let p = app.player
        app.settings.stored.playsInWindow = true; app.settings.stored.gameWindowWidth = 1148
        p.play()
        check(p.inWindow, "opens a window of its own")
        check(await wait(240) { p.isPlaying || p.errorMessage != nil } && p.isPlaying, "plays \(p.errorMessage ?? "")")
        guard p.isPlaying, let input = p.session?.input, let g = NSApp.windows.first(where: { $0.title == name && $0.isVisible }) else { exit(1) }
        let picture = NSSize(width: g.frame.width, height: g.frame.height - GameWindow.barHeight)
        check(abs(picture.width - 1148) < 1.5 && abs(picture.width / picture.height - p.aspect) < 0.01, "\(Int(picture.width)) × \(Int(picture.height)) points of picture, shape \(String(format: "%.3f", p.aspect)), under a 28-point bar")
        let small = g.delegate?.windowWillResize?(g, to: NSSize(width: 700, height: g.frame.height)) ?? .zero
        check(abs(700 / (small.height - GameWindow.barHeight) - p.aspect) < 0.01, "resizing keeps the shape")
        app.tab = .library
        try? await Task.sleep(for: .seconds(0.5))
        check(p.isPlaying, "goes on while another tab is open")
        p.showWindow()
        if !(await wait(3) { g.isKeyWindow }) { print("note  the window can't come to the front now, so it only pretends to be there"); GameWindow.pretendsToBeInFront = true }
        let middle = NSPoint(x: g.frame.width / 2, y: g.frame.height / 2)
        // posted: the mark AgentTrainer's events carry. `dx`: what a camera move reports.
        func send(_ e: NSEvent?, posted: Bool, dx: Double = 0) {
            guard let c = e?.cgEvent?.copy() else { return }
            // Real keys and clicks name no process; AgentTrainer's carry its mark.
            if posted { c.setIntegerValueField(.eventSourceUserData, value: 0x4147_5452) } else { c.setIntegerValueField(.eventSourceUnixProcessID, value: 0) }
            if dx != 0 { c.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx)); c.setDoubleValueField(.mouseEventDeltaX, value: dx) }
            if let n = NSEvent(cgEvent: c) { NSApp.postEvent(n, atStart: false) }
        }
        func key(_ code: UInt16, _ down: Bool, posted: Bool) {
            send(NSEvent.keyEvent(with: down ? .keyDown : .keyUp, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: g.windowNumber, context: nil,
                                  characters: "w", charactersIgnoringModifiers: "w", isARepeat: false, keyCode: code), posted: posted)
        }
        func mouse(_ t: NSEvent.EventType, posted: Bool, dx: Double = 0, at: NSPoint? = nil) {
            send(NSEvent.mouseEvent(with: t, location: at ?? middle, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: g.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1), posted: posted, dx: dx)
        }
        var moved = 0.0
        input.onEvent = { e in if e.kind == .mouseMove { DispatchQueue.main.async { moved += Double(e.dx) } } }
        key(0x0D, true, posted: true)
        check(await wait(2) { input.heldButtons == [87] }, "an agent's W goes through")
        mouse(.leftMouseDown, posted: true)
        check(await wait(2) { input.heldButtons == [87, 1] } && !p.isCaptured, "its click too, without taking your mouse")
        mouse(.leftMouseUp, posted: true); key(0x0D, false, posted: true)
        check(await wait(2) { input.heldButtons.isEmpty }, "and both let go")
        mouse(.mouseMoved, posted: true, dx: 25)
        check(await wait(2) { moved == 25 }, "its camera moves count without the mouse being held (\(moved))")
        mouse(.mouseMoved, posted: true, dx: 25, at: NSPoint(x: middle.x, y: g.frame.height - 10))
        try? await Task.sleep(for: .seconds(0.3))
        check(moved == 25, "but not over the title bar")
        key(0x35, true, posted: true); key(0x35, false, posted: true)
        try? await Task.sleep(for: .seconds(0.3))
        check(p.isPlaying, "an agent's Esc doesn't pause the world")
        if p.usesMouse {
            mouse(.leftMouseDown, posted: false)
            check(await wait(2) { p.isCaptured && input.heldButtons == [1] }, "your click counts and takes the mouse")
            mouse(.leftMouseUp, posted: false)
            key(0x35, true, posted: false)
            check(await wait(2) { !p.isCaptured && p.isPlaying }, "Esc lets it go")
        }
        key(0x35, true, posted: false)
        check(await wait(2) { p.isPaused }, "Esc again pauses")
        p.resume()
        g.performClose(nil)
        check(await wait(10) { !p.isActive }, "closing the window stops the world")
        await p.waitUntilClosed()
        check(!MouseCapture.shared.isOn && !g.isVisible, "and everything is put back")
        end()
    }

    /// `--selftest-compare <world> --worlds-root <scratch> --out <scratch>`: real and world side by side.
    @MainActor private static func compare(_ app: AppModel, world name: String) async {
        _ = await ready(app, name)
        let p = app.player, out = URL(fileURLWithPath: LaunchMode.value("--out") ?? NSTemporaryDirectory(), isDirectory: true)
        check(p.suggestions.contains { if case .recording(let u, _) = $0 { p.heldOut.contains(u) } else { false } }, "held-out recordings are offered first")
        if case .recording(let u, _)? = p.start { check(p.heldOut.contains(u), "and the first choice is one") }
        check(p.compareBlocked == nil, "this moment can be compared (\(p.compareBlocked ?? "yes"))")
        // Near the end of a recording, so the end comes soon.
        if let r = p.startedRecording, let w = p.world { p.choose(recording: r.url, at: max(0.5, r.meta.duration - 7), in: w) }
        p.compare()
        check(await wait(240) { p.isPlaying || p.errorMessage != nil } && p.isPlaying && p.comparing, "compares \(p.errorMessage ?? "")")
        guard p.isPlaying else { exit(1) }
        check(await wait(60) { p.comparison.match.count >= 4 }, "results arrive: \(p.comparison.match.prefix(4).map { String(format: "%.2f", $0) })")
        check(p.realFrames.shown > 0 && abs(p.realFrames.shown - p.frames.shown) <= 2, "a real picture for every one of the world's (\(p.realFrames.shown), \(p.frames.shown))")
        if let a = p.realFrames.last { savePNG(a, out.appendingPathComponent("real.png")) }
        if let b = p.frames.last { savePNG(b, out.appendingPathComponent("world.png")) }
        check(await wait(180) { p.comparison.ended }, String(format: "ends with the recording: true for %.1f of %.1f s", p.comparison.trueSeconds, p.comparison.seconds.last ?? 0))
        p.restart()
        check(await wait(60) { !p.comparison.ended && !p.comparison.match.isEmpty && p.comparison.match.count < 12 }, "Replay starts over")
        await p.stop()
        await p.waitUntilClosed()
        check(!p.isActive && !p.comparing, "Close goes back")
        end()
    }

    private static func size(_ u: URL?) -> Int { u.flatMap { (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.size] as? Int } ?? 0 }

    private static func savePNG(_ pb: CVPixelBuffer, _ u: URL) {
        let ci = CIImage(cvPixelBuffer: pb)
        guard let cg = CIContext().createCGImage(ci, from: ci.extent) else { return }
        try? NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])?.write(to: u)
    }

    @MainActor private static func split() {
        let ids = (0 ..< 400).map { _ in UUID() }
        let a = TrainingController.split(ids, id: { $0 }, share: 0.05)
        check(a.train.count + a.heldOut.count == 400 && Set(a.train).isDisjoint(with: a.heldOut), "every recording is on exactly one side")
        check((8 ... 36).contains(a.heldOut.count), "about 5% held out (\(a.heldOut.count) of 400)")
        let b = TrainingController.split(Array(ids.prefix(200)), id: { $0 }, share: 0.05)
        check(Set(b.heldOut).isSubset(of: a.heldOut) || b.heldOut.count == 1, "adding recordings never moves one to the other side")
        check(TrainingController.split(Array(ids.prefix(3)), id: { $0 }, share: 0).heldOut.count == 1, "three recordings: one is held out")
        check(TrainingController.split(Array(ids.prefix(2)), id: { $0 }, share: 0.5).heldOut.isEmpty, "two recordings: none is held out")
        check(TrainingController.split(Array(ids.prefix(4)), id: { $0 }, share: 1).train.count >= 2, "never holds out more than half")
    }

    private static func line(_ step: Int, loss: Double = 0.5, _ phase: TrainingPhase? = nil) -> WorldLogLine {
        WorldLogLine(progress: WorldProgress(step: step, totalSteps: 50000, runStart: 0, loss: loss, learningRate: 1e-4, secondsPerStep: 1, gameSecondsPerSecond: 4, passes: 1, peakMemoryGB: 20, phase: phase))
    }

    @MainActor private static func history() {
        var h = TrainingHistory()
        let t0 = Date()
        h.add((1 ... 50000).map { line($0, loss: 1 / Double($0) + 0.1) })
        check(h.loss.count == 1 && h.loss[0].points.count == TrainingHistory.chartPoints && h.loss[0].points.last?.step == 50000, "50,000 steps thin to \(h.loss.first?.points.count ?? 0) points in \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
        h.add(WorldMetrics(step: 49000, heldOut: 0.2, controlUse: 1.2, longPlay: [], liveliness: nil))
        h.add([line(30001)])
        check(h.last?.step == 30001 && h.progress.count == 30001 && h.metrics.isEmpty, "going on from an earlier checkpoint drops what came after it")
        h.add(WorldProgress(step: 30002, totalSteps: 50000, runStart: 0, loss: .nan, learningRate: 1e-4, secondsPerStep: 1, gameSecondsPerSecond: 4, passes: 1, peakMemoryGB: 20))
        check(h.loss.allSatisfy { $0.points.allSatisfy { $0.value.isFinite } }, "a broken loss never reaches the chart")
        var s = TrainingHistory()
        s.add((1 ... 100).map { line($0, loss: 0.4, .training) } + (101 ... 130).map { line($0, loss: 9, .selfPlay) } + (131 ... 150).map { line($0, loss: 0.1, .picture) } + (151 ... 200).map { line($0, loss: 0.3, .training) })
        check(s.loss.map(\.stage) == [.training, .selfPlay, .picture, .training] && s.loss.allSatisfy { r in Set(r.points.map { ($0.value * 1000).rounded() }).count == 1 }, "each stage has its own loss line, and none leaks into another")
        s.add(WorldMetrics(step: 90, heldOut: 0.08, controlUse: 1.2, longPlay: [], liveliness: nil, phase: .training))
        s.add(WorldMetrics(step: 120, heldOut: 0.4, controlUse: 1.4, longPlay: [.init(seconds: 1, error: 0.2)], liveliness: 0.9, phase: .selfPlay))
        s.add(WorldMetrics(step: 130, heldOut: 0.35, controlUse: 1.4, longPlay: [.init(seconds: 1, error: 0.2)], liveliness: 0.9))
        check(s.best(in: .training)?.step == 90 && s.best(in: .selfPlay)?.step == 130, "each stage has its own best")
        var t = WorldTraining()
        let p = RunPlan(steps: 4600, training: t)
        check(p.learning + p.practising == 4600 && p.sharpening == 1500 && RunPlan(total: p.total, training: t) == p, "a run's stages can be told from its length (\(p.learning), \(p.practising), \(p.sharpening))")
        let small = RunPlan(steps: 900, training: t)
        check(abs(RunPlan(total: small.total, training: t).practising - small.practising) <= 1, "also for a short run")
        t.sharpensPicture = false
        let d = WorldDefinition(name: "x", engine: .waypoint), whole = RunPlan(steps: 4600, training: t), full = whole.seconds(d)
        check(full.aboutDuration == "about 4 hours", "4,600 steps are \(full.aboutDuration)")
        check(whole.seconds(after: whole.learning, d) > full * 0.4, "after learning the game, about half the time is still to come")
        check(abs(whole.seconds(d, measured: { $0 == .training ? 3.8 : nil }) - full * 2) < 1, "a Mac half as fast takes twice as long in every stage")
        var big = WorldDefinition(name: "y", engine: .scratch); big.scratch.dim = 1280
        check(abs(RunPlan.pace(.training, big) - 4.4) < 1e-9, "a world from scratch twice as wide takes four times as long per step")
    }

    @MainActor private static func logReader() async {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("wt-log-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: u) }
        let e = TrainingJSON.encoder()
        let l = (1 ... 3).map { try! e.encode(line($0)) + Data([0x0A]) }
        try? (l[0] + l[1].prefix(20)).write(to: u)
        let r = TrainingLogReader()
        let a = await r.read(u)
        check(a.lines.count == 1 && a.restarted, "reads whole lines only")
        if let h = try? FileHandle(forWritingTo: u) { _ = try? h.seekToEnd(); try? h.write(contentsOf: l[1].dropFirst(20) + l[2]); try? h.close() }
        let b = await r.read(u)
        check(b.lines.compactMap { $0.progress?.step } == [2, 3] && !b.restarted, "goes on from where it stopped")
        try? l[2].write(to: u)
        let c = await r.read(u)
        check(c.restarted && c.lines.count == 1, "notices when the log begins again")
    }

    @MainActor private static func settings() {
        var s = StoredSettings(); s.recordKind = .recording; s.play.quality = .fast
        let d = try! JSONEncoder().encode(s)
        var o = try! JSONSerialization.jsonObject(with: d) as! [String: Any]
        o["pauseHotkey"] = "nonsense"; o["showsKeys"] = nil; o["somethingNew"] = 3
        let back = StoredSettings.decodeMerging(try! JSONSerialization.data(withJSONObject: o))
        check(back?.recordKind == .recording && back?.play.quality == .fast && back?.pauseHotkey == StoredSettings().pauseHotkey && back?.showsKeys == true, "one broken setting doesn't reset the others")
        check(!PlayCommand.allCases.contains { StoredSettings().isDuplicate($0) }, "default shortcuts don't collide")
    }

    /// Plays through a run with a pretend engine: what the Training tab shows at every turn.
    @MainActor private static func trainingFlow(_ app: AppModel) async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wt-train-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for _ in 0 ..< 100 where !app.library.loaded { try? await Task.sleep(for: .milliseconds(50)) }
        guard let folder = app.library.all.first(where: { app.library.recordings(in: $0.folder).count >= 4 })?.folder, let key = app.library.folderKey(folder) else { print("note  no folder with 4 recordings: training flow skipped"); return }
        let store = WorldStore(root: root), t = TrainingController(settings: app.settings, worlds: store, library: app.library, downloads: app.downloads)
        let engine = PretendEngine(t)
        t.engineForTests = engine
        var d = WorldDefinition(name: "Flow", engine: .scratch)
        guard let empty = store.create(d) else { return }
        t.show(empty)
        t.start(empty)
        check(!t.isActive && t.errorMessage?.contains("Choose the folders") == true, "without folders it says what to do")
        store.update(empty.id) { $0.folders = [key] }
        t.start(store.entry(empty.id)!)
        await engine.settle()
        check(t.isTraining(empty.id) && t.errorMessage == nil, "starts")
        let r = engine.request
        check((r?.heldOutRecordings.count ?? 0) >= 1 && (r?.trainRecordings.count ?? 0) >= 2 && Set(r!.trainRecordings).isDisjoint(with: r!.heldOutRecordings), "sends \(r?.trainRecordings.count ?? 0) to learn from and \(r?.heldOutRecordings.count ?? 0) held out")
        check(t.blocked(store.entry(empty.id)!) != nil, "can't be started twice")
        await engine.send(.phase(.preparing, "")); await engine.send(.preparation(.init(done: 3, total: 9, current: "x")))
        check(t.footerLine == "Preparing recordings 33%" && t.canPause, "shows how far the preparation is")
        await engine.send(.facts(WorldFacts(mouseScale: 0.1, aspect: 1.7, controls: [UsedControl(index: 87, share: 0.5)], usesMouse: false, seconds: 10, recordings: 3)))
        check(store.entry(empty.id)?.definition.facts?.aspect == 1.7, "keeps what it learned about the game")
        await engine.send(.phase(.training, ""))
        for i in 1 ... 20 { await engine.send(.progress(line(i * 10).progress!)) }
        await engine.send(.validation(WorldMetrics(step: 200, heldOut: 0.2, controlUse: 1.1, longPlay: [.init(seconds: 5, error: .nan)], liveliness: nil)))
        check(t.history.last?.step == 200 && t.history.metrics.count == 1 && t.secondsLeft != nil, "steps, checks (even with a broken number) and time left arrive")
        await engine.send(.phase(.validating, "")); check(t.stage == .training && t.phase == .validating, "a check in between doesn't change the stage")
        await engine.send(.phase(.training, ""))
        t.pause(); check(t.pausing, "pause is asked for")
        await engine.settle(); check(t.phase == .paused && !t.pausing && t.secondsLeft == nil, "and done")
        await engine.send(.phase(.validating, "")); await engine.send(.phase(.training, ""))
        check(t.phase == .paused, "what the engine still finishes doesn't end the pause")
        t.resume(); await engine.settle(); check(t.phase == .training, "goes on")
        t.stop(); await engine.settle(); check(t.phase == .stopped && !t.isActive, "stops")
        check(t.errorMessage == nil, "without an error")
        engine.request = nil
        t.start(store.entry(empty.id)!)
        await engine.settle(); let early = engine.request == nil
        for _ in 0 ..< 40 where engine.request == nil { await engine.settle() }
        check(early && engine.request != nil, "starting again waits until the engine is free")
        await engine.send(.phase(.training, ""))
        t.engineLost(nil)
        check(t.phase == .failed && t.errorMessage?.contains("stopped unexpectedly") == true && !t.isActive, "a crashed engine is explained")
        await engine.send(.phase(.training, "")); check(!t.isActive, "and its last words change nothing")
        d = store.entry(empty.id)!.definition; d.startFrom = StartingWorld(worldID: UUID()); store.saveEdits(d)
        t.start(store.entry(empty.id)!)
        check(!t.isActive && t.errorMessage?.contains("starting point") == true, "a missing starting world is explained")
    }

    private final class PretendEngine: NSObject, EngineServiceProtocol {
        private let receiver: EngineEventReceiver
        var request: WorldTrainingRequest?
        @MainActor init(_ t: TrainingController) { receiver = EngineEventReceiver { e in DispatchQueue.main.async { MainActor.assumeIsolated { t.handle(e) } } } }
        func send(_ e: TrainingEvent) async { receiver.receive(e.encoded()); await settle() }
        @MainActor func settle() async { try? await Task.sleep(for: .milliseconds(20)) }
        func ping(reply: @escaping (String) -> Void) { reply("pretend") }
        private var done: (() -> Void)?
        func submit(_ r: Data, reply: @escaping (String?) -> Void) { request = try? JSONDecoder().decode(WorldTrainingRequest.self, from: r); reply(request == nil ? "bad request" : nil) }
        func control(_ command: String, reply: @escaping (Bool) -> Void) {
            // Like the real one, it says nothing about being paused.
            if command == "stop" { receiver.receive(TrainingEvent.phase(.stopped, "").encoded()) }
            reply(true)
            // Like the real one, it is free for the next job only a moment after the last event.
            if command == "stop" { DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.done?(); self.done = nil } }
        }
        func holdPriority(reply: @escaping () -> Void) { done = reply }
    }

    @MainActor private static func library(_ app: AppModel) async {
        let root = app.library.root, cache = LibraryMetaCache()
        func ms(_ f: @escaping @Sendable () -> Int) async -> (Int, Int) { await Task.detached { let t = Date(); let n = f(); return (n, Int(Date().timeIntervalSince(t) * 1000)) }.value }
        let a = await ms { LibraryFileSystem(root: root).scan(cache: cache).recordings.count }
        let b = await ms { LibraryFileSystem(root: root).scan(cache: cache).recordings.count }
        check(a.0 == b.0 && b.1 < 1000, "\(a.0) recordings: read in \(a.1) ms, looked through again in \(b.1) ms")
    }

    @MainActor private static func worlds() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wt-worlds-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let s = WorldStore(root: root)
        var d = WorldDefinition(name: "Cars / night: 1", engine: .waypoint); d.folders = ["Car"]
        let a = s.create(d)
        check(a?.url.lastPathComponent == "Cars - night- 1.wtworld" && a?.name == "Cars / night: 1", "names with / and : are safe on disk and kept in the app")
        let b = s.create(WorldDefinition(name: "Cars / night: 1", engine: .scratch))
        check(b != nil && b?.url != a?.url, "the same name twice makes two worlds")
        check(s.create(WorldDefinition(name: String(repeating: "Long name 😀 ", count: 40), engine: .scratch)) != nil, "a very long name works")
        guard let a else { return }
        // Training writes facts while the editor is open.
        var disk = try! a.package.read(); disk.facts = WorldFacts(mouseScale: 1, aspect: 1.5, controls: [], usesMouse: true, seconds: 1, recordings: 1); disk.playsCheckpoint = "x"
        try! a.package.write(disk)
        var edited = a.definition; edited.notes = "hello"
        s.saveEdits(edited)
        let after = try! a.package.read()
        check(after.notes == "hello" && after.facts?.aspect == 1.5 && after.playsCheckpoint == "x", "editing never undoes what training wrote")
        try? FileManager.default.createDirectory(at: a.package.checkpoint(".half"), withIntermediateDirectories: true)
        let ck = a.package.checkpoint("best"); try? FileManager.default.createDirectory(at: ck, withIntermediateDirectories: true)
        try? Data(count: 10).write(to: ck.appendingPathComponent("weights.safetensors")); try? a.package.writeInfo(CheckpointInfo(name: "best", step: 5, heldOut: 0.1))
        s.refresh()
        let c = await s.duplicate(s.entry(a.id)!)
        check(c != nil && c!.id != a.id && c!.trainedSteps == 5 && c!.name.hasSuffix("copy") && !FileManager.default.fileExists(atPath: c!.package.checkpoint(".half").path), "a duplicate has its checkpoints, its own id, and nothing half-written")
        check(s.using(folder: "Car").count == 2, "worlds are found by their folder")
        let order = s.worlds.map(\.id); s.move(order[0], to: order[2])
        check(WorldStore(root: root).worlds.map(\.id) == s.worlds.map(\.id) && s.worlds.map(\.id) != order, "the order of the list is kept")
        // Finder's Duplicate keeps the id, and its name sorts before the original's.
        let original = s.entry(a.id)!, twin = root.appendingPathComponent(original.url.deletingPathExtension().lastPathComponent + " copy of mine.wtworld")
        try! FileManager.default.copyItem(at: original.url, to: twin)
        let fresh = WorldStore(root: root)
        s.refresh()
        for t in [s, fresh] {
            check(t.entry(a.id)?.url.lastPathComponent == original.url.lastPathComponent, "a copy made in Finder never takes its original's place")
        }
        check(s.worlds.count == order.count + 1 && Set(s.worlds.map(\.id)).count == s.worlds.count, "it becomes a world of its own")
    }

    /// `--selftest-train <world name> --worlds-root <scratch>`: a short real run in the engine, with pause,
    /// resume and stop, followed the way the Training tab does.
    @MainActor private static func train(_ app: AppModel, world name: String) async {
        func wait(_ s: Double, _ ok: @MainActor () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(s)
            while Date() < end { if ok() { return true }; try? await Task.sleep(for: .milliseconds(100)) }
            return ok()
        }
        _ = await wait(20) { app.library.loaded }
        guard let w = app.worlds.worlds.first(where: { $0.name == name }) else { print("no such world"); exit(1) }
        let t = app.training
        app.selectedWorldID = w.id; app.tab = .training
        if let g = LaunchMode.value("--memory").flatMap(Double.init) { app.settings.stored.trainingMemoryGB = g }
        let minutes = LaunchMode.value("--minutes").flatMap(Double.init) ?? 10
        if LaunchMode.has("--prepare-only") {
            // Light on the graphics chip: the engine, its events and stopping, without a training step.
            t.start(w)
            check(t.isTraining(w.id), "training starts (\(t.errorMessage ?? "no error"))")
            check(await wait(minutes * 60) { (t.preparation?.done ?? 0) >= 1 || !t.isActive } && t.isActive, "the engine prepares recordings: \(t.footerLine ?? "–"), \(t.preparation?.current ?? "") \(t.errorMessage ?? "")")
            await t.stopAndWait(timeout: 120)
            check(!t.isActive && t.phase == .stopped && t.errorMessage == nil, "stopping in the middle isn't an error (\(t.phase?.title ?? "–") \(t.errorMessage ?? ""))")
            t.start(w)
            check(await wait(60) { t.preparation != nil || !t.isActive } && t.isActive, "and it can start again right away (\(t.errorMessage ?? "no error"))")
            await t.stopAndWait(timeout: 120)
            print(failures == 0 ? "all passed" : "\(failures) failed")
            exit(failures == 0 ? 0 : 1)
        }
        if LaunchMode.value("--whole") != nil {
            // The whole run, through every stage, to the end.
            var seen: [TrainingPhase] = []
            t.start(w)
            let done = await wait(minutes * 60) { if let s = t.stage, seen.last != s { seen.append(s); print("note  \(s.title) from step \(t.live?.step ?? 0), \(t.secondsLeft.map(\.roughDuration) ?? "–") left") }; return !t.isActive }
            check(done && t.phase == .finished, "finishes (\(t.phase?.title ?? "–") \(t.errorMessage ?? ""))")
            check(seen == [.preparing, .training, .selfPlay, .picture], "every stage was shown: \(seen.map(\.rawValue))")
            check(Set(t.history.loss.map(\.stage)).count == 3 && !t.history.metrics(in: .training).isEmpty && !t.history.metrics(in: .selfPlay).isEmpty, "losses for \(t.history.loss.count) stages, \(t.history.metrics.count) checks")
            let e = app.worlds.entry(w.id)!
            check(e.best != nil && !e.package.previews().isEmpty, "a best checkpoint and \(e.package.previews().count) previews")
            print(failures == 0 ? "all passed" : "\(failures) failed")
            exit(failures == 0 ? 0 : 1)
        }
        t.start(w)
        check(t.isTraining(w.id), "training starts (\(t.errorMessage ?? "no error"))")
        check(await wait(minutes * 60) { t.live != nil || !t.isActive } && t.isActive, "recordings are prepared and steps arrive (\(t.errorMessage ?? t.message))")
        let first = t.live?.step ?? 0
        check(await wait(300) { (t.live?.step ?? 0) >= first + 3 }, "it goes on: step \(t.live?.step ?? 0) of \(t.live?.totalSteps ?? 0), loss \(t.live?.loss ?? 0)")
        check(app.worlds.entry(w.id)?.definition.facts != nil, "what it learned about the game is saved: \(app.worlds.entry(w.id)?.definition.facts?.controls.prefix(4).map { ControlMap.label($0.index) } ?? [])")
        t.pause()
        check(await wait(60) { t.phase == .paused }, "pauses")
        let at = t.live?.step ?? 0
        try? await Task.sleep(for: .seconds(5))
        check(t.live?.step == at, "no steps while paused")
        t.resume()
        check(await wait(60) { (t.live?.step ?? 0) > at }, "goes on")
        await t.stopAndWait(timeout: 180)
        check(!t.isActive && t.phase != .failed, "stops (\(t.phase?.title ?? "–") \(t.errorMessage ?? ""))")
        let e = app.worlds.entry(w.id)
        check(e?.isTrained == true, "a checkpoint is saved: \(e?.checkpoints.map(\.label) ?? [])")
        check(!t.history.isEmpty, "\(t.history.progress.count) steps in the chart")
        print(failures == 0 ? "all passed" : "\(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }

    @MainActor private static func mouse() {
        let before = NSEvent.mouseLocation
        var released = 0
        MouseCapture.shared.capture(at: nil) { released += 1 }
        check(MouseCapture.shared.isOn, "the mouse can be captured")
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        check(!MouseCapture.shared.isOn && released == 1, "losing focus frees the mouse")
        MouseCapture.shared.release(); MouseCapture.shared.release()
        check(released == 1, "freeing it again changes nothing")
        check(NSEvent.mouseLocation == before, "the pointer is where it was")
    }
}
