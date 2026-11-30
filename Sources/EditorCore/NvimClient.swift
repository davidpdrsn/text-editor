import Foundation

/// A Neovim child process and the MessagePack-RPC connection to it.
///
/// Everything Neovim sends arrives on `queue` in the order Neovim sent it:
/// notifications, its requests, and the responses to requests made here.
/// So when a request returns, every notification sent before its response
/// has already been handled.
public final class NvimClient: @unchecked Sendable {
    public enum Failure: Error, CustomStringConvertible {
        case error(MessagePackValue)
        case exited

        public var description: String {
            switch self {
            case .error(let value): "Neovim error: \(value)"
            case .exited: "Neovim exited"
            }
        }
    }

    /// Called on `queue` for each notification, with its method and arguments.
    public var onNotification: (@Sendable (String, [MessagePackValue]) -> Void)?
    /// Called on `queue` for each request from Neovim. It returns the result.
    public var onRequest: (@Sendable (String, [MessagePackValue]) -> MessagePackValue)?
    /// Called on `queue` when the process ends.
    public var onExit: (@Sendable () -> Void)?

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var nextID: Int64 = 0
    private var pending: [Int64: @Sendable (Result<MessagePackValue, Failure>) -> Void] = [:]
    private var exited = false
    private var decoder = MessagePack.Decoder()

    /// Starts `executable` as an embedded Neovim without user config,
    /// plugins, swap files or shada.
    public init(executable: URL, queue: DispatchQueue) throws {
        // Writing to a Neovim that exited would otherwise kill the app.
        signal(SIGPIPE, SIG_IGN)
        self.queue = queue
        process.executableURL = executable
        process.arguments = ["--embed", "--headless", "--clean", "-n", "-i", "NONE"]
        var environment = ProcessInfo.processInfo.environment
        for key in environment.keys where key.hasPrefix("NVIM") || key == "VIMRUNTIME" || key == "VIM" {
            environment[key] = nil
        }
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self, !data.isEmpty else { return }
            self.received(data)
        }
        process.terminationHandler = { [weak self] _ in
            self?.terminated()
        }
        try process.run()
    }

    deinit {
        stop()
    }

    public func stop() {
        output.fileHandleForReading.readabilityHandler = nil
        if process.isRunning {
            process.terminate()
        }
    }

    public func request(_ method: String, _ params: [MessagePackValue] = []) async throws -> MessagePackValue {
        try await withCheckedThrowingContinuation { continuation in
            send(method, params) { continuation.resume(with: $0) }
        }
    }

    /// Writes a request now, so it reaches Neovim before anything sent
    /// later, and calls `completion` on `queue` with the response.
    public func send(
        _ method: String, _ params: [MessagePackValue] = [],
        completion: @escaping @Sendable (Result<MessagePackValue, Failure>) -> Void
    ) {
        lock.lock()
        if exited {
            lock.unlock()
            queue.async { completion(.failure(.exited)) }
            return
        }
        let id = nextID
        nextID += 1
        pending[id] = completion
        lock.unlock()
        write(.array([0, .int(id), .string(method), .array(params)]))
    }

    public func notify(_ method: String, _ params: [MessagePackValue] = []) {
        write(.array([2, .string(method), .array(params)]))
    }

    private func write(_ message: MessagePackValue) {
        lock.lock()
        defer { lock.unlock() }
        guard !exited else { return }
        try? input.fileHandleForWriting.write(contentsOf: MessagePack.encode(message))
    }

    // MARK: Receiving

    private func received(_ data: Data) {
        let messages: [MessagePackValue]
        do {
            messages = try decoder.feed(data)
        } catch {
            stop()
            return
        }
        for message in messages {
            guard let parts = message.arrayValue, let type = parts.first?.intValue else { continue }
            switch type {
            case 0 where parts.count == 4:
                let id = parts[1]
                let method = parts[2].stringValue ?? ""
                let params = parts[3].arrayValue ?? []
                queue.async { [weak self] in
                    guard let self else { return }
                    let result = self.onRequest?(method, params) ?? .null
                    self.write(.array([1, id, .null, result]))
                }
            case 1 where parts.count == 4:
                guard let id = parts[1].intValue else { continue }
                lock.lock()
                let completion = pending.removeValue(forKey: Int64(id))
                lock.unlock()
                let error = parts[2]
                let result = parts[3]
                queue.async {
                    completion?(error != .null ? .failure(.error(error)) : .success(result))
                }
            case 2 where parts.count == 3:
                let method = parts[1].stringValue ?? ""
                let params = parts[2].arrayValue ?? []
                queue.async { [weak self] in
                    self?.onNotification?(method, params)
                }
            default:
                continue
            }
        }
    }

    private func terminated() {
        lock.lock()
        exited = true
        let waiting = pending
        pending = [:]
        lock.unlock()
        queue.async { [weak self] in
            for completion in waiting.values {
                completion(.failure(.exited))
            }
            self?.onExit?()
        }
    }
}
