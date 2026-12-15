import CoreServices
import Foundation

/// Tells when anything below a folder changes on disk (FSEvents), at most once per `interval`.
/// Only listens; never touches the folder.
final class FolderWatcher {
    private var stream: FSEventStreamRef?
    private let interval: TimeInterval
    private let onChange: @MainActor () -> Void
    private var pending = false
    private var last = Date.distantPast

    init(interval: TimeInterval, onChange: @escaping @MainActor () -> Void) {
        self.interval = interval
        self.onChange = onChange
    }

    deinit { stop() }

    func watch(_ url: URL) {
        stop()
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue().changed()
        }
        guard let s = FSEventStreamCreate(nil, callback, &ctx, [url.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1,
                                          FSEventStreamCreateFlags(kFSEventStreamCreateFlagNone)) else { return }
        FSEventStreamSetDispatchQueue(s, .main)
        FSEventStreamStart(s)
        stream = s
    }

    func stop() {
        guard let s = stream else { return }
        FSEventStreamStop(s); FSEventStreamInvalidate(s); FSEventStreamRelease(s)
        stream = nil
    }

    /// On the main queue. Bursts (a recording being written) come out as one change per interval.
    private func changed() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, interval - Date().timeIntervalSince(last))) { [weak self] in
            guard let self else { return }
            pending = false
            last = Date()
            MainActor.assumeIsolated { self.onChange() }
        }
    }
}
