import Foundation
import Observation
import WTCore

/// Downloads the pretrained files into the Pretrained folder. Bytes go straight into a `.part` file
/// next to the final one, so a pause, a lost connection or quitting the app never starts over.
@MainActor @Observable
final class DownloadCenter: NSObject {
    struct Item: Identifiable {
        let id: String
        let title: String
        let purpose: String
        let url: URL
        let destination: URL
        let expectedBytes: Int64
        let licence: String
        var received: Int64 = 0
        var bytesPerSecond = 0.0
        var state = State.notStarted
        enum State: Equatable { case notStarted, downloading, paused, done, failed(String) }
        var fraction: Double { expectedBytes > 0 ? min(1, Double(received) / Double(expectedBytes)) : 0 }
        var part: URL { destination.appendingPathExtension("part") }
        var secondsLeft: Double? { bytesPerSecond > 1000 ? Double(expectedBytes - received) / bytesPerSecond : nil }
    }

    private(set) var items: [Item] = []
    let root: URL
    @ObservationIgnored private var writers: [String: PartWriter] = [:]

    init(root: URL) {
        self.root = root
        super.init()
        var seen = Set<String>()
        for f in WorldEngine.allCases.flatMap(PretrainedFile.needed) where seen.insert(f.name).inserted {
            items.append(Item(id: f.name, title: f == .waypoint ? "Waypoint 1.5" : "Picture decoder",
                              purpose: f == .waypoint ? "The pretrained world model, 360p" : "Turns what a world imagines into pictures. Every world needs it.",
                              url: f.url, destination: root.appendingPathComponent(f.name), expectedBytes: f.bytes, licence: f.licence))
        }
        refresh()
    }

    /// Looks at what is on disk (files can also arrive from outside the app).
    func refresh() {
        for i in items.indices where items[i].state != .downloading {
            if Self.size(items[i].destination) == items[i].expectedBytes { items[i].state = .done; items[i].received = items[i].expectedBytes; continue }
            let part = Self.size(items[i].part) ?? 0
            items[i].received = part
            if items[i].state == .done || items[i].state == .notStarted { items[i].state = part > 0 ? .paused : .notStarted }
        }
    }

    private static func size(_ url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path))?[.size] as? Int64
    }

    func item(_ id: String) -> Item? { items.first { $0.id == id } }
    func needed(for e: WorldEngine) -> [Item] { PretrainedFile.needed(for: e).compactMap { item($0.name) } }
    func missing(for e: WorldEngine) -> [Item] { needed(for: e).filter { $0.state != .done } }
    func isReady(_ e: WorldEngine) -> Bool { missing(for: e).isEmpty }

    func start(_ id: String) {
        guard let i = items.firstIndex(where: { $0.id == id }), items[i].state != .done, items[i].state != .downloading else { return }
        let item = items[i]
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let free = (try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? .max
            let left = item.expectedBytes - (Self.size(item.part) ?? 0)
            guard free > left + 1_000_000_000 else {
                items[i].state = .failed("Not enough free space: it needs \(left.bytesText) and some room to spare. Free up space, then try again.")
                return
            }
            let w = try PartWriter(url: item.url, part: item.part, expected: item.expectedBytes) { [weak self] e in self?.handle(e, id) }
            writers[id] = w
            items[i].state = .downloading
            items[i].bytesPerSecond = 0
            w.start()
        } catch { items[i].state = .failed(error.localizedDescription) }
    }

    func pause(_ id: String) {
        writers.removeValue(forKey: id)?.cancel()
        if let i = items.firstIndex(where: { $0.id == id }), items[i].state == .downloading { items[i].state = .paused }
    }

    func delete(_ id: String) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        pause(id)
        try? FileManager.default.removeItem(at: items[i].destination)
        try? FileManager.default.removeItem(at: items[i].part)
        items[i].state = .notStarted; items[i].received = 0
    }

    private func handle(_ e: PartWriter.Event, _ id: String) {
        guard writers[id] != nil, let i = items.firstIndex(where: { $0.id == id }) else { return }
        switch e {
        case .progress(let n, let rate):
            items[i].received = n; items[i].bytesPerSecond = rate
        case .finished:
            writers[id] = nil
            let got = Self.size(items[i].part) ?? 0
            guard got == items[i].expectedBytes else {
                try? FileManager.default.removeItem(at: items[i].part)
                items[i].received = 0
                items[i].state = .failed("The file came out at \(got.bytesText) instead of \(items[i].expectedBytes.bytesText), so it was thrown away. Try again.")
                return
            }
            do {
                try? FileManager.default.removeItem(at: items[i].destination)
                try FileManager.default.moveItem(at: items[i].part, to: items[i].destination)
                items[i].received = got; items[i].state = .done
            } catch { items[i].state = .failed(error.localizedDescription) }
        case .failed(let m):
            writers[id] = nil
            items[i].received = Self.size(items[i].part) ?? 0
            items[i].state = .failed(m)
        }
    }
}
