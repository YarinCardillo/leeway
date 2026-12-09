import Foundation
import Darwin

public struct SystemProcessRunner: ProcessRunner {
    private let groups = ProcessGroups()
    public init() {}

    /// Terminates all owned process groups with bounded escalation and rejects subsequent launches.
    public func shutdown() { groups.shutdown() }

    /// Runs an argument vector with closed or request-fed stdin, bounded output, and a private process group.
    /// Launch failure and timeout use 127 and 124, with no process output on timeout. A child stopped after its
    /// answer (see `ProcessRequest.exitGrace`) reports its signal status and the output read.
    public func run(_ request: ProcessRequest) throws -> ProcessOutput {
        let pipe = Pipe(), input = request.input.map { ProcessInput(text: $0, closesWhen: request.closesInputWhen) }
        let pid: pid_t
        do {
            pid = try groups.launch {
                try spawn(request, stdout: pipe.fileHandleForWriting.fileDescriptor, stdin: input?.childDescriptor)
            }
        }
        catch is CancellationError { throw CancellationError() }
        catch {
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
            return ProcessOutput(exitCode: 127, stdout: "")
        }
        defer { groups.finish(pid); input?.close() }
        input?.start()
        return try capture(pid, pipe: pipe, request: request, input: input)
    }

    private func capture(_ pid: pid_t, pipe: Pipe, request: ProcessRequest, input: ProcessInput?) throws -> ProcessOutput {
        let finished = DispatchSemaphore(value: 0), drained = DispatchGroup()
        let output = ProcessCapture(), state = ProcessExit()
        try? pipe.fileHandleForWriting.close()
        drained.enter()
        DispatchQueue.global().async { output.drain(pipe.fileHandleForReading, input: input); drained.leave() }
        DispatchQueue.global().async { state.reap(pid); finished.signal() }
        let timedOut = wait(pid, request: request, answeredAt: { input?.answeredAt }, finished: finished)
        guard drained.wait(timeout: .now() + 1) == .success else {
            // A descendant still holds the output open; an answer already read is kept.
            kill(-pid, SIGKILL)
            _ = drained.wait(timeout: .now() + 1)
            let isAnswered = input?.answeredAt != nil && !request.isCancelled()
            return isAnswered ? ProcessOutput(exitCode: state.code, stdout: output.string) : ProcessOutput(exitCode: 124, stdout: "")
        }
        try checkCancellation(request)
        return ProcessOutput(exitCode: timedOut ? 124 : state.code, stdout: timedOut ? "" : output.string)
    }

    /// Waits for the child until the timeout, or until the exit grace after its answer; true on a timeout.
    private func wait(_ pid: pid_t, request: ProcessRequest, answeredAt: () -> DispatchTime?,
        finished: DispatchSemaphore) -> Bool {
        let deadline = DispatchTime.now() + max(request.timeout, 0)
        while finished.wait(timeout: min(deadline, .now() + 0.05)) == .timedOut {
            let graceEnd = answeredAt().map { $0 + max(request.exitGrace, 0) } ?? deadline
            if request.isCancelled() || DispatchTime.now() >= min(deadline, graceEnd) {
                stopGroup(pid, finished: finished)
                return !request.isCancelled() && answeredAt() == nil
            }
        }
        return false
    }

    private func checkCancellation(_ request: ProcessRequest) throws {
        if request.isCancelled() { throw CancellationError() }
    }

    private func spawn(_ request: ProcessRequest, stdout: Int32, stdin: Int32?) throws -> pid_t {
        try checkCancellation(request)
        var actions: posix_spawn_file_actions_t?, attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw CoreError.process }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { throw CoreError.process }
        defer { posix_spawnattr_destroy(&attributes) }
        try configure(&actions, attributes: &attributes, request: request, stdout: stdout, stdin: stdin)
        let executable = request.executable.contains("/") ? request.executable : "/usr/bin/env"
        let arguments = [executable] + (request.executable.contains("/") ? [] : [request.executable]) + request.arguments
        return try withCStrings(arguments) { argv in
            try withCStrings(request.environment.map { $0.key + "=" + $0.value }) { env in
                var pid: pid_t = 0
                guard posix_spawn(&pid, executable, &actions, &attributes, argv, env) == 0 else { throw CoreError.process }
                return pid
            }
        }
    }

    private func configure(_ actions: inout posix_spawn_file_actions_t?, attributes: inout posix_spawnattr_t?,
        request: ProcessRequest, stdout: Int32, stdin: Int32?) throws {
        let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK)
        var defaults = sigset_t(), mask = sigset_t()
        sigemptyset(&defaults); sigemptyset(&mask)
        for value in [SIGINT, SIGTERM, SIGHUP, SIGPIPE] { sigaddset(&defaults, value) }
        let inputAction = stdin.map { posix_spawn_file_actions_adddup2(&actions, $0, STDIN_FILENO) }
            ?? posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        guard inputAction == 0, posix_spawnattr_setflags(&attributes, flags) == 0,
              posix_spawnattr_setsigdefault(&attributes, &defaults) == 0,
              posix_spawnattr_setsigmask(&attributes, &mask) == 0,
              posix_spawnattr_setpgroup(&attributes, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, stdout, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_addchdir_np(&actions, request.workingDirectory.path) == 0 else { throw CoreError.process }
    }

    private func stopGroup(_ pid: pid_t, finished: DispatchSemaphore) {
        kill(-pid, SIGTERM)
        _ = finished.wait(timeout: .now() + 0.5)
        // The direct child exiting does not imply that its descendants have closed stdout.
        kill(-pid, SIGKILL)
        _ = finished.wait(timeout: .now() + 0.5)
    }

    private func withCStrings<T>(_ strings: [String], body: (UnsafePointer<UnsafeMutablePointer<CChar>?>) throws -> T) rethrows -> T {
        let pointers = strings.map { strdup($0) } + [nil]
        defer { pointers.forEach { free($0) } }
        return try pointers.withUnsafeBufferPointer { try body($0.baseAddress!) }
    }
}

private final class ProcessExit: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Int32 = 127
    var code: Int32 { lock.withLock { result } }

    func reap(_ pid: pid_t) {
        var status: Int32 = 0
        var found: pid_t
        repeat { found = waitpid(pid, &status, 0) } while found < 0 && errno == EINTR
        let exit = found < 0 ? 127 : ((status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f))
        lock.withLock { result = exit }
    }
}

private final class ProcessCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private let limit = 4 * 1024 * 1024
    var string: String { lock.withLock { String(decoding: data, as: UTF8.self) } }

    func drain(_ handle: FileHandle, input: ProcessInput?) {
        defer { try? handle.close() }
        while let chunk = nextChunk(handle) {
            lock.withLock {
                if data.count < limit { data.append(chunk.prefix(limit - data.count)) }
            }
            input?.observe(string)
        }
    }

    /// Returns what the pipe holds as soon as it holds anything, so input can close on an answer that is not
    /// the end of output. Nil at end of output or on a read error.
    private func nextChunk(_ handle: FileHandle) -> Data? {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(handle.fileDescriptor, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            return count > 0 ? Data(buffer.prefix(count)) : nil
        }
    }
}

/// The standard input of one launch. Its write end closes once, at the first of: the text written when nothing
/// holds it open, the output its request waits for, or the end of the launch.
private final class ProcessInput: @unchecked Sendable {
    private let lock = NSLock()
    private let pipe = Pipe()
    private let text: String
    private let closesWhen: (@Sendable (String) -> Bool)?
    private var isOpen = true
    private var answered: DispatchTime?

    init(text: String, closesWhen: (@Sendable (String) -> Bool)?) {
        self.text = text; self.closesWhen = closesWhen
    }

    var childDescriptor: Int32 { pipe.fileHandleForReading.fileDescriptor }
    /// When the output first satisfied `closesWhen`.
    var answeredAt: DispatchTime? { lock.withLock { answered } }

    /// Writes the text once the child holds the read end, without blocking, so the timeout always runs: text the
    /// full pipe cannot take is dropped. A child that already exited makes the write fail instead of raising
    /// SIGPIPE; its exit status and output report the outcome.
    func start() {
        try? pipe.fileHandleForReading.close()
        let writer = pipe.fileHandleForWriting
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        _ = fcntl(writer.fileDescriptor, F_SETFL, fcntl(writer.fileDescriptor, F_GETFL) | O_NONBLOCK)
        // One write call: FileHandle retries a full pipe, which would block again.
        _ = Array(text.utf8).withUnsafeBytes { Darwin.write(writer.fileDescriptor, $0.baseAddress, $0.count) }
        if closesWhen == nil { close() }
    }

    func observe(_ output: String) {
        guard answeredAt == nil, closesWhen?(output) == true else { return }
        lock.withLock { answered = .now() }
        close()
    }

    func close() {
        lock.withLock {
            guard isOpen else { return }
            isOpen = false
            try? pipe.fileHandleForWriting.close()
        }
    }
}
