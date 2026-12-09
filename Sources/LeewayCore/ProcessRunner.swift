import Foundation

public struct ProcessRequest: Sendable {
    public let executable: String
    public let arguments: [String]
    public let environment: [String: String]
    public let workingDirectory: URL
    /// Text written to standard input in one write that never blocks, so it should stay small: what the pipe
    /// cannot take at once (a few KiB at least) is dropped. Without it standard input reads /dev/null.
    public let input: String?
    /// Keeps standard input open until the output read so far satisfies it, for servers that stop at end of input.
    /// Without it standard input closes right after `input` is written.
    public let closesInputWhen: (@Sendable (String) -> Bool)?
    /// Once the output satisfies `closesInputWhen`, how long the child may take to exit before it is stopped;
    /// the output read so far is returned, not a timeout.
    public let exitGrace: TimeInterval
    public let timeout: TimeInterval
    public let isCancelled: @Sendable () -> Bool

    public init(executable: String, arguments: [String], environment: [String: String], workingDirectory: URL,
                input: String? = nil, closesInputWhen: (@Sendable (String) -> Bool)? = nil, exitGrace: TimeInterval = 5,
                timeout: TimeInterval = 90, isCancelled: @escaping @Sendable () -> Bool = { Task.isCancelled }) {
        self.executable = executable; self.arguments = arguments; self.environment = environment
        self.workingDirectory = workingDirectory; self.input = input; self.closesInputWhen = closesInputWhen
        self.exitGrace = exitGrace; self.timeout = timeout; self.isCancelled = isCancelled
    }
}

public struct ProcessOutput: Sendable {
    public let exitCode: Int32
    public let stdout: String
    public init(exitCode: Int32, stdout: String) { self.exitCode = exitCode; self.stdout = stdout }
}

public protocol ProcessRunner: Sendable {
    func run(_ request: ProcessRequest) throws -> ProcessOutput
}
