import Foundation

/// XPC interface of `WorldTrainerEngine.xpc`. Payloads are JSON so the protocol can grow.
@objc public protocol EngineServiceProtocol {
    func ping(reply: @escaping (String) -> Void)
    /// Starts a job (``WorldTrainingRequest``); replies with an error message or nil.
    func submit(_ request: Data, reply: @escaping (String?) -> Void)
    /// "pause", "resume" or "stop".
    func control(_ command: String, reply: @escaping (Bool) -> Void)
    /// Answered only when the running job ends. macOS throttles an XPC service that holds no
    /// unanswered request, which would make training about twice as slow.
    func holdPriority(reply: @escaping () -> Void)
}

@objc public protocol EngineClientProtocol { func receive(_ event: Data) }

public enum EngineXPC {
    public static let serviceName = WorldTrainerInfo.engineBundleIdentifier
    private static func requirement(_ id: String) -> String {
        "identifier \"\(id)\" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.1] exists and certificate leaf[subject.OU] = \"V5S6J7KC33\""
    }
    public static let clientRequirement = requirement(WorldTrainerInfo.bundleIdentifier)
    public static let serviceRequirement = requirement(WorldTrainerInfo.engineBundleIdentifier)
}
