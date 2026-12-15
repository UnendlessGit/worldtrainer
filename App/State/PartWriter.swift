import Foundation

/// Streams one URL into a part file, going on from the bytes already there.
final class PartWriter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Event: Sendable { case progress(Int64, Double), finished, failed(String) }
    private let url: URL, part: URL, expected: Int64
    private let handle: FileHandle
    private let send: @MainActor (Event) -> Void
    private var session: URLSession!
    private var written: Int64
    private var lastReport = Date.distantPast, window: (Date, Int64)
    private var cancelled = false

    init(url: URL, part: URL, expected: Int64, send: @escaping @MainActor (Event) -> Void) throws {
        self.url = url; self.part = part; self.expected = expected; self.send = send
        if !FileManager.default.fileExists(atPath: part.path) { FileManager.default.createFile(atPath: part.path, contents: nil) }
        handle = try FileHandle(forWritingTo: part)
        written = Int64(try handle.seekToEnd())
        window = (Date(), written)
        super.init()
        let q = OperationQueue(); q.maxConcurrentOperationCount = 1; q.qualityOfService = .utility
        let c = URLSessionConfiguration.default
        c.urlCache = nil; c.timeoutIntervalForRequest = 60
        session = URLSession(configuration: c, delegate: self, delegateQueue: q)
    }

    func start() {
        if written == expected { return finish(.finished) }
        if written > expected { try? handle.truncate(atOffset: 0); written = 0 }
        var r = URLRequest(url: url)
        r.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if written > 0 { r.setValue("bytes=\(written)-", forHTTPHeaderField: "Range") }
        session.dataTask(with: r).resume()
    }

    func cancel() { cancelled = true; session.invalidateAndCancel() }

    private func report(_ e: Event) { let send = send; Task { @MainActor in send(e) } }

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch code {
        case 206: completionHandler(.allow)
        case 200:
            // The server sends it from the start.
            try? handle.truncate(atOffset: 0); written = 0; window = (Date(), 0)
            completionHandler(.allow)
        default:
            finish(.failed("The download server answered with an error (\(code)). Try again later."))
            completionHandler(.cancel)
        }
    }

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        do { try handle.write(contentsOf: data) } catch {
            finish(.failed("Couldn't write the file: \(error.localizedDescription)"))
            dataTask.cancel()
            return
        }
        written += Int64(data.count)
        let now = Date()
        guard now.timeIntervalSince(lastReport) > 0.25 else { return }
        lastReport = now
        let dt = now.timeIntervalSince(window.0)
        report(.progress(written, dt > 0.2 ? Double(written - window.1) / dt : 0))
        if dt > 5 { window = (now, written) }
    }

    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            if (error as NSError).code != NSURLErrorCancelled { finish(.failed("The connection stopped: \(error.localizedDescription) What arrived is kept; press Resume to go on.")) }
        } else if written < expected {
            finish(.failed("The connection stopped early. What arrived is kept; press Resume to go on."))
        } else { finish(.finished) }
    }

    private var done = false
    private func finish(_ e: Event) {
        guard !done else { return }
        done = true
        try? handle.close()
        session.finishTasksAndInvalidate()
        if !cancelled { report(e) }
    }
}
