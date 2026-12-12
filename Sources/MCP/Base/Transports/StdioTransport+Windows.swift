#if os(Windows)
    import Logging

    import Foundation
    @preconcurrency import SystemPackage

    /// Newline-delimited MCP over synchronous Windows byte pipes.
    ///
    /// The transport duplicates the supplied CRT descriptors' native handles. The
    /// caller retains its descriptors and must not concurrently read or write them.
    /// Frames, queued message counts and queued payload bytes are independently
    /// bounded. Disconnect waits for native I/O completion before releasing the
    /// owned duplicates. Input EOF finishes the receive stream and leaves output open.
    /// - SeeAlso: https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/stdio
    public actor StdioTransport: Transport {
        /// The logger used by the transport.
        public nonisolated let logger: Logger
        private let inputDescriptor: Int32
        private let outputDescriptor: Int32
        private let maximumMessageBytes: Int
        private let maximumQueuedMessages: Int
        private let maximumQueuedBytes: Int
        private let writeTimeout: Duration
        private let mailbox: WindowsStdioMailbox
        private var output: WindowsStdioPipe?
        private var reader: Task<Void, Never>?
        private var writers: [UUID: Task<Void, any Error>] = [:]
        private var writerTail: Task<Void, any Error>?
        private var queuedWriteBytes = 0
        private var pending = Data()
        private var closed = false
        private var cleanup: Task<Void, Never>?
        private lazy var messageStream: AsyncThrowingStream<Data, any Error> = {
            let mailbox = mailbox
            let lifetime = WindowsStdioReceiveLifetime { [weak self] in
                if mailbox.finish(throwing: CancellationError()) {
                    Task { [weak self] in await self?.disconnect() }
                }
            }
            return AsyncThrowingStream(unfolding: {
                try await withTaskCancellationHandler {
                    try await mailbox.next()
                } onCancel: {
                    lifetime.cancel()
                }
            })
        }()

        /// Creates a transport using caller-owned descriptors.
        ///
        /// `connect()` validates the limits before duplicating handles. Queue byte
        /// limits count payload bytes. Each outbound frame also carries a newline.
        public init(
            input: FileDescriptor = .standardInput,
            output: FileDescriptor = .standardOutput,
            logger: Logger? = nil,
            maximumMessageBytes: Int = 16_777_216,
            maximumQueuedMessages: Int = 32,
            maximumQueuedBytes: Int = 16_777_216,
            writeTimeout: Duration = .seconds(30)
        ) {
            inputDescriptor = input.rawValue
            outputDescriptor = output.rawValue
            self.logger =
                logger
                ?? Logger(
                    label: "mcp.transport.stdio", factory: { _ in SwiftLogNoOpLogHandler() })
            self.maximumMessageBytes = maximumMessageBytes
            self.maximumQueuedMessages = maximumQueuedMessages
            self.maximumQueuedBytes = maximumQueuedBytes
            self.writeTimeout = writeTimeout
            mailbox = WindowsStdioMailbox(
                maximumMessages: maximumQueuedMessages, maximumBytes: maximumQueuedBytes)
        }

        deinit {
            reader?.cancel()
            for writer in writers.values { writer.cancel() }
            mailbox.finish(throwing: MCPError.connectionClosed)
        }

        /// Duplicates the native pipe handles and starts reading input.
        public func connect() async throws {
            guard !closed else { throw MCPError.connectionClosed }
            guard output == nil else { throw MCPError.alreadyConnected }
            try Task.checkCancellation()
            guard (1...16_777_216).contains(maximumMessageBytes),
                (1...256).contains(maximumQueuedMessages),
                (maximumMessageBytes...16_777_216).contains(maximumQueuedBytes),
                writeTimeout > .zero, writeTimeout <= .seconds(60)
            else { throw MCPError.invalidParams("Invalid Windows stdio bounds.") }
            let input = try WindowsStdioPipe(descriptor: inputDescriptor)
            output = try WindowsStdioPipe(descriptor: outputDescriptor)
            reader = Task { [weak self, input] in
                defer { input.close() }
                do {
                    while !Task.isCancelled {
                        guard let chunk = try await input.read() else {
                            await self?.receivedEOF()
                            return
                        }
                        guard try await self?.receiveChunk(chunk) == true else { return }
                    }
                } catch { await self?.retire(throwing: error) }
            }
        }

        /// Returns the shared receive stream. Iterate it from one task at a time.
        public func receive() -> AsyncThrowingStream<Data, any Error> {
            messageStream
        }

        /// Sends one complete UTF-8 message followed by a newline.
        public func send(_ message: Data, options: TransportSendOptions) async throws {
            guard !closed else { throw MCPError.connectionClosed }
            guard let output else { throw MCPError.notConnected }
            try Task.checkCancellation()
            guard !message.isEmpty, message.count <= maximumMessageBytes,
                !message.contains(0x0A), String(data: message, encoding: .utf8) != nil
            else { throw MCPError.invalidRequest("Invalid Windows stdio frame.") }
            guard writers.count < maximumQueuedMessages,
                message.count <= maximumQueuedBytes - queuedWriteBytes
            else {
                retire(throwing: WindowsStdioError.capacity)
                await cleanup?.value
                throw WindowsStdioError.capacity
            }
            let id = UUID()
            let predecessor = writerTail
            let deadline = ContinuousClock.now + writeTimeout
            var line = message
            line.append(0x0A)
            let payload = line
            let task = Task {
                // A failed predecessor may have left a partial frame on the pipe.
                try await predecessor?.value
                try Task.checkCancellation()
                try await output.write(payload, deadline: deadline)
            }
            writers[id] = task
            writerTail = task
            queuedWriteBytes += message.count
            logger.trace(
                "Message queued",
                metadata: [
                    "queuedMessages": "\(writers.count)", "queuedPayloadBytes": "\(queuedWriteBytes)",
                ])
            defer {
                writers.removeValue(forKey: id)
                queuedWriteBytes -= message.count
                if writers.isEmpty { writerTail = nil }
            }
            do {
                try await withTaskCancellationHandler {
                    try await task.value
                    try Task.checkCancellation()
                } onCancel: { [weak self] in
                    task.cancel()
                    Task { [weak self] in await self?.retire(throwing: CancellationError()) }
                }
            } catch {
                let failure = closed ? MCPError.connectionClosed : error
                retire(throwing: error)
                await cleanup?.value
                try Task.checkCancellation()
                throw failure
            }
        }

        /// Finishes the stream and joins native I/O before releasing the owned handles.
        public func disconnect() async {
            retire()
            await cleanup?.value
        }

        private func receiveChunk(_ chunk: Data) throws -> Bool {
            guard !closed else { return false }
            let unsearched = pending.endIndex
            pending.append(chunk)
            var start = pending.startIndex
            var search = unsearched
            while let newline = pending[search...].firstIndex(of: 0x0A) {
                let size = pending.distance(from: start, to: newline)
                guard size <= maximumMessageBytes else {
                    throw MCPError.parseError("Windows stdio frame exceeds its byte limit.")
                }
                let message = Data(pending[start..<newline])
                start = pending.index(after: newline)
                search = start
                if message.isEmpty { continue }
                guard String(data: message, encoding: .utf8) != nil else {
                    throw MCPError.parseError("Windows stdio frame is not UTF-8.")
                }
                try mailbox.offer(message)
            }
            if start != pending.startIndex {
                pending = Data(pending[start...])
            }
            guard pending.count <= maximumMessageBytes else {
                throw MCPError.parseError("Windows stdio frame exceeds its byte limit.")
            }
            return true
        }

        private func receivedEOF() {
            if pending.isEmpty {
                mailbox.finish()
            } else {
                retire(throwing: MCPError.parseError("Truncated Windows stdio frame at EOF."))
            }
        }

        private func retire(throwing error: (any Error)? = nil) {
            guard !closed else { return }
            closed = true
            pending.removeAll(keepingCapacity: false)
            mailbox.finish(throwing: error)
            let reading = reader
            let writing = Array(writers.values)
            let ownedOutput = output
            reader = nil
            output = nil
            reading?.cancel()
            for writer in writing { writer.cancel() }
            cleanup = Task {
                await reading?.value
                for writer in writing { _ = await writer.result }
                ownedOutput?.close()
            }
        }
    }

    /// A pre-cancelled unfolding stream discards its producer without invoking it.
    /// Producer release cancels a live mailbox. A finished mailbox leaves output alone.
    private final class WindowsStdioReceiveLifetime: Sendable {
        private let finish: @Sendable () -> Void

        init(_ finish: @escaping @Sendable () -> Void) { self.finish = finish }

        func cancel() { finish() }

        deinit { cancel() }
    }
#endif
