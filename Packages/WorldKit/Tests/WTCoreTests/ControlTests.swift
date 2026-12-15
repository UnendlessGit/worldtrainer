import Foundation
import Testing
@testable import WTCore

private func key(_ t: Double, _ code: UInt16, _ down: Bool) -> InputEventRecord { InputEventRecord(timeNs: Int64(t * 1e9), kind: down ? .keyDown : .keyUp, code: code) }
private let W: UInt16 = 13, A: UInt16 = 0, vW = 87, vA = 65

struct ControlTests {
    @Test func heldShareAndAlignment() {
        // 16 fps, chunks of 4 = 0.25 s. The codec shows frames 3 behind, so chunk 0 shows up to t = 0.
        let c = ControlTimeline.build(events: [key(0.0625, W, true), key(0.3125, W, false)], start: 0, fps: 16, framesPerChunk: 4, chunks: 4, lag: 3)
        #expect(c[0].buttons[vW] == 0) // pressed after the last frame chunk 0 shows
        #expect(abs(c[1].buttons[vW] - 0.75) < 0.01) // 0...0.25: held from 0.0625
        #expect(abs(c[2].buttons[vW] - 0.25) < 0.01) // 0.25...0.5: let go at 0.3125
        #expect(c[3].buttons[vW] == 0)
    }
    @Test func withoutLag() {
        let c = ControlTimeline.build(events: [key(0.02, W, true)], start: 0, fps: 16, framesPerChunk: 1, chunks: 3, lag: 0)
        #expect(c[0].buttons[vW] == 0) // chunk 0 shows t = 0, before the press
        #expect(c[1].buttons[vW] > 0.6 && c[2].buttons[vW] == 1)
    }
    @Test func quickTapIsNeverLost() {
        let c = ControlTimeline.build(events: [key(0.10, A, true), key(0.105, A, false)], start: 0, fps: 16, framesPerChunk: 4, chunks: 2, lag: 3)
        #expect(c[1].buttons[vA] >= 0.08)
    }
    @Test func heldFromBeforeTheStart() {
        let c = ControlTimeline.build(events: [key(-5, W, true)], start: 0, fps: 16, framesPerChunk: 4, chunks: 2, lag: 3)
        #expect(c.allSatisfy { $0.buttons[vW] == 1 })
    }
    @Test func mouseAddsUp() {
        var e = (1 ... 4).map { InputEventRecord(timeNs: Int64(Double($0) * 0.02 * 1e9), kind: .mouseMove, dx: 2, dy: -1) }
        e.append(InputEventRecord(timeNs: 200_000_000, kind: .scroll, dy: 3))
        let c = ControlTimeline.build(events: e, start: 0, fps: 16, framesPerChunk: 4, chunks: 2, lag: 3)
        #expect(c[1].dx == 8 && c[1].dy == -4 && c[1].scroll == 3)
    }
    @Test func everyKeyHasItsOwnCode() {
        #expect(Set(ControlMap.virtualKey.values).count == ControlMap.virtualKey.count)
        for k in KeyCatalog.all { #expect(ControlMap.virtualKey[k.id] != nil, "\(k.id)") }
    }
    @Test func trainingLengthGrowsGently() {
        let s = [600.0, 3600, 10_000, 48_000, 360_000, 3_600_000].map { WorldTraining.automaticSteps(seconds: $0, clipSeconds: 4) }
        #expect(s == s.sorted() && s[0] >= 1200 && s[2] == 4800 && s.last! == 36000)
        var t = WorldTraining(); t.selfPlayShare = 0.5
        #expect(t.selfPlaySteps(of: 4800) == 800)
        t.selfPlayShare = 1; #expect(t.selfPlaySteps(of: 500) == 500)
        t.selfPlayShare = 0; #expect(t.selfPlaySteps(of: 500) == 0)
    }
    @Test func worldsSurviveARoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wtworld")
        defer { try? FileManager.default.removeItem(at: dir) }
        var d = WorldDefinition(name: "City", engine: .waypoint)
        d.folders = ["Car"]; d.picture.masks = [CodableRect(x: 0.1, y: 0.2, width: 0.3, height: 0.1)]
        let p = WorldPackage(url: dir)
        try p.write(d)
        let r = try p.read()
        #expect(r.id == d.id && r.folders == d.folders && r.picture == d.picture && r.training == d.training)
        #expect(p.checkpoints().isEmpty && p.playCheckpoint(r) == nil)
    }
    @Test func heldOutRecordingsNeverChangeSides() {
        let ids = (0 ..< 400).map { _ in UUID() }, few = HeldOut.split(Array(ids.prefix(200)), id: { $0 }, share: 0.05), all = HeldOut.split(ids, id: { $0 }, share: 0.05)
        #expect(Set(few.heldOut).isSubset(of: Set(all.heldOut)) && all.heldOut.count > 5 && all.heldOut.count < 45)
        #expect(all.train.count + all.heldOut.count == 400)
        #expect(HeldOut.split(Array(ids.prefix(3)), id: { $0 }, share: 0).heldOut.count == 1)
        #expect(HeldOut.split(Array(ids.prefix(2)), id: { $0 }, share: 0.5).heldOut.isEmpty)
        #expect(HeldOut.split(Array(ids.prefix(4)), id: { $0 }, share: 1).train.count == 2)
    }
    @Test func pictureSettingsChangeTheCache() {
        var a = PictureSettings(), b = a
        #expect(a.cacheKey == b.cacheKey)
        b.cropTop = 0.05; #expect(a.cacheKey != b.cacheKey)
        a.fps = 20; #expect(a.cacheKey != PictureSettings().cacheKey)
    }
    /// Going on from an older checkpoint makes lower step numbers newer. Those must win, and the best stays on top.
    @Test func newestCheckpointIsByDate() throws {
        let w = WorldPackage(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wtworld"))
        defer { try? FileManager.default.removeItem(at: w.url) }
        for (name, step, age) in [("step-5000", 5000, 100.0), ("step-3250", 3250, 10.0), (WorldPackage.best, 3000, 200.0)] {
            try FileManager.default.createDirectory(at: w.checkpoint(name), withIntermediateDirectories: true)
            try Data().write(to: w.weights(name))
            try w.writeInfo(CheckpointInfo(name: name, step: step, date: Date().addingTimeInterval(-age)))
        }
        #expect(w.checkpoints().map(\.name) == [WorldPackage.best, "step-3250", "step-5000"])
    }
    @Test func learnedRecordingsAreNeverCalledHeldOut() throws {
        let w = WorldPackage(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wtworld")), a = UUID(), b = UUID()
        defer { try? FileManager.default.removeItem(at: w.url) }
        try FileManager.default.createDirectory(at: w.url, withIntermediateDirectories: true)
        #expect(w.seen() == nil)
        w.remember(learned: [a], heldOut: [b]); w.remember(learned: [], heldOut: [a, b])
        #expect(w.seen()?.learned == [a] && w.seen()?.heldOut == [b])
    }
    @Test func onlyOneTrainerPerWorld() throws {
        let w = WorldPackage(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wtworld"))
        defer { try? FileManager.default.removeItem(at: w.url) }
        try FileManager.default.createDirectory(at: w.url, withIntermediateDirectories: true)
        #expect(!TrainingLock.isHeld(w))
        var lock = TrainingLock.take(w)
        #expect(lock != nil && TrainingLock.isHeld(w) && TrainingLock.take(w) == nil)
        lock = nil
        #expect(!TrainingLock.isHeld(w))
    }
}
