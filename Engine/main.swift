import Foundation
import MLX
import WTCore
import WTTraining

/// Training runs in this process, away from the app: heavy GPU work can't take the app down, and
/// all of its memory goes back to the system when a job ends.
final class EngineService: NSObject, EngineServiceProtocol {
    weak var connection: NSXPCConnection?
    private let lock = NSLock()
    private var job: TrainingControl?
    /// Unanswered `holdPriority` requests; answered when the job ends (see the protocol).
    private var holds: [() -> Void] = []

    init(connection: NSXPCConnection) { self.connection = connection }

    func ping(reply: @escaping (String) -> Void) {
        let x = MLXArray([1, 2, 3] as [Float]).sum().item(Float.self)
        reply("engine pid \(getpid()): " + (x == 6 ? "MLX ok" : "MLX failed"))
    }

    func submit(_ request: Data, reply: @escaping (String?) -> Void) {
        guard let r = try? JSONDecoder().decode(WorldTrainingRequest.self, from: request) else { reply("The training request couldn't be read."); return }
        let control = TrainingControl()
        lock.lock()
        guard job == nil else { lock.unlock(); reply("Another world is already training."); return }
        job = control
        lock.unlock()
        reply(nil)
        // Keeps macOS from napping or idle-sleeping while a world trains.
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled, .latencyCritical], reason: "Training a world")
        let thread = Thread { [self] in
            WorldTrainer(r, control: control) { [weak self] e in (self?.connection?.remoteObjectProxyWithErrorHandler { _ in } as? EngineClientProtocol)?.receive(e.encoded()) }.run()
            ProcessInfo.processInfo.endActivity(activity)
            lock.lock(); job = nil; let h = holds; holds = []; lock.unlock()
            h.forEach { $0() }
        }
        thread.qualityOfService = .userInitiated; thread.stackSize = 64 << 20; thread.name = "World training"
        thread.start()
    }

    func control(_ command: String, reply: @escaping (Bool) -> Void) {
        lock.lock(); let j = job; lock.unlock()
        guard let j else { reply(false); return }
        switch command {
        case "pause": j.pause()
        case "resume": j.resume()
        case "stop": j.stop()
        default: reply(false); return
        }
        reply(true)
    }

    func holdPriority(reply: @escaping () -> Void) {
        lock.lock()
        guard job != nil else { lock.unlock(); reply(); return }
        holds.append(reply)
        lock.unlock()
    }

    /// The app went away: save and end.
    func disconnected() { lock.lock(); let j = job; lock.unlock(); j?.stop() }
}

final class ServiceDelegate: NSObject, NSXPCListenerDelegate {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.setCodeSigningRequirement(EngineXPC.clientRequirement)
        connection.exportedInterface = NSXPCInterface(with: EngineServiceProtocol.self)
        connection.remoteObjectInterface = NSXPCInterface(with: EngineClientProtocol.self)
        let service = EngineService(connection: connection)
        connection.exportedObject = service
        connection.invalidationHandler = { [weak service] in service?.disconnected() }
        connection.interruptionHandler = { [weak service] in service?.disconnected() }
        connection.resume()
        return true
    }
}

let delegate = ServiceDelegate()
let listener = NSXPCListener.service()
listener.delegate = delegate
listener.resume()
