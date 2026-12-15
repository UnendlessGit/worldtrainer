import Foundation

/// Held by whatever trains a world (the app's engine or `wtctl`) for as long as it does, so nothing
/// else trains, resets or deletes it meanwhile. The system lets go of it even after a crash.
public final class TrainingLock {
    private let file: Int32
    private init(_ f: Int32) { file = f }
    deinit { flock(file, LOCK_UN); close(file) }

    private static func url(_ p: WorldPackage) -> URL { p.url.appendingPathComponent("training.lock") }

    /// nil = someone else is training this world. Waits a moment first, in case someone is only looking.
    public static func take(_ p: WorldPackage) -> TrainingLock? {
        let f = open(url(p).path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard f >= 0 else { return nil }
        for _ in 0 ..< 20 {
            if flock(f, LOCK_EX | LOCK_NB) == 0 { return TrainingLock(f) }
            usleep(100_000)
        }
        close(f)
        return nil
    }

    /// Is something training this world right now?
    public static func isHeld(_ p: WorldPackage) -> Bool {
        let f = open(url(p).path, O_RDONLY | O_CLOEXEC)
        guard f >= 0 else { return false }
        defer { close(f) }
        if flock(f, LOCK_SH | LOCK_NB) == 0 { flock(f, LOCK_UN); return false }
        return errno == EWOULDBLOCK
    }
}
