import Foundation

/// The pure decisions behind the Ask stream's error recoveries and its failure
/// card. They live here, away from the network code, so they can be unit tested.
public enum AskStreamPolicy {
    /// Whether a 400 body says the model or server cannot take function tools.
    /// Ollama answers "<model> does not support tools" for a model without the
    /// tools capability. llama.cpp's server refuses `tools` unless it was started
    /// with `--jinja`. The `reasoning_effort` refusal is a different problem with
    /// its own recovery (reasoning off, tools kept), so it never matches here.
    public static func isToolsUnsupported(_ body: String) -> Bool {
        let b = body.lowercased()
        guard b.contains("tool"), !b.contains("reasoning_effort") else { return false }
        if b.contains("does not support tools") || b.contains("doesn't support tools")
            || b.contains("jinja") {
            return true
        }
        return b.contains("tools")
            && (b.contains("not supported") || b.contains("unsupported"))
    }

    /// Whether a 400 body names Anthropic's server-side web search, for example
    /// because an admin disabled web search for the organization. The turn can
    /// then be replayed without the search tool instead of failing every Ask.
    public static func isWebSearchRejected(_ body: String) -> Bool {
        let b = body.lowercased()
        return b.contains("web_search") || b.contains("web search")
    }

    /// Whether a failed Ask should offer Open Settings rather than Try again.
    /// A missing key and a key the provider rejects (HTTP 401 or 403) fail the
    /// same way on every retry; only a new key in Settings fixes them. A signed-out
    /// CLI keeps Try again: its message says to sign in from Terminal, and Retry
    /// is what the user needs once they have.
    public static func failureNeedsSetup(isConfigured: Bool, httpStatus: Int?) -> Bool {
        !isConfigured || httpStatus == 401 || httpStatus == 403
    }
}

/// Reads a CLI child's stdout or stderr without losing its last bytes.
///
/// A `Process` termination handler can run before the pipe's readability
/// handler has read everything the child wrote just before it exited. For
/// `claude -p` and `codex exec --json` that tail is the final answer event, so
/// dropping it ended the round with "returned no answer". `finish()` stops the
/// handler, reads whatever is still buffered in the pipe, and adds a newline so
/// a last line written without one is still parsed. Reads and deliveries run
/// under one lock, so the bytes reach the sink in the order the child wrote them.
public final class CLIPipeReader: @unchecked Sendable {
    private let lock = NSLock()
    private let handle: FileHandle
    private var finished = false

    /// The most `finish()` reads, so a grandchild that keeps the pipe open and
    /// keeps writing cannot hold the termination handler forever.
    static let maxDrainBytes = 8 << 20

    public init(_ handle: FileHandle) {
        self.handle = handle
    }

    /// Starts delivering each chunk the child writes to `sink`.
    public func start(_ sink: @escaping @Sendable (Data) -> Void) {
        handle.readabilityHandler = { [self] h in
            lock.lock(); defer { lock.unlock() }
            guard !finished else { return }
            let data = h.availableData
            if !data.isEmpty { sink(data) }
        }
    }

    /// Call once the child has exited. Delivers every byte still buffered, then a
    /// newline. Never blocks: a pipe a grandchild still holds open is read only
    /// as far as it has data.
    public func finish(_ sink: (Data) -> Void) {
        handle.readabilityHandler = nil
        lock.lock(); defer { lock.unlock() }
        guard !finished else { return }
        finished = true
        let rest = Self.drainBuffered(handle.fileDescriptor)
        if !rest.isEmpty { sink(rest) }
        sink(Data([0x0A]))
    }

    /// Everything readable on `fd` right now, stopping at end of file or at the
    /// first moment no more data is ready.
    static func drainBuffered(_ fd: Int32) -> Data {
        var out = Data()
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while out.count < maxDrainBytes {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, 0) > 0,
                  pfd.revents & Int16(POLLIN | POLLHUP) != 0 else { break }
            let n = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            guard n > 0 else { break }
            out.append(contentsOf: chunk[0..<n])
        }
        return out
    }
}
