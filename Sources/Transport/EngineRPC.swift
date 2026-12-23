import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2Posix
import SwiftProtobuf

private struct EngineError: LocalizedError {
    let description: String
    var errorDescription: String? { description }
}

private struct RequestSerializer: MessageSerializer {
    func serialize<Bytes: GRPCContiguousBytes>(_ message: Macubernetes_V1_Request) throws -> Bytes {
        let data = try message.serializedData()
        guard data.count <= 16 << 20 else {
            throw EngineError(description: "请求大小超过 16 MiB")
        }
        return Bytes(data)
    }
}

private struct ResponseDeserializer: MessageDeserializer {
    func deserialize<Bytes: GRPCContiguousBytes>(_ bytes: Bytes) throws -> Macubernetes_V1_Response {
        try bytes.withUnsafeBytes { try Macubernetes_V1_Response(serializedBytes: Data($0)) }
    }
}

extension Macubernetes_V1_Response {
    fileprivate func checkedPayload() throws -> String {
        guard error.isEmpty else { throw EngineError(description: error) }
        return payload
    }
}

/// Each engine launch has a private Unix socket and a new session token.
/// Keep heartbeats and short requests independent of streamed Pod snapshots.
public final class EngineRPC: Sendable {
    private typealias Client = GRPCClient<HTTP2ClientTransport.Posix>
    private let control: Client
    private let events: Client
    private let streams: Client
    private let runners: [Task<Void, Never>]
    private let token: String

    public init(path: String, token: String) throws {
        func makeClient() throws -> Client {
            let transport = try HTTP2ClientTransport.Posix(
                target: .unixDomainSocket(path: path, authority: "localhost"),
                transportSecurity: .plaintext
            )
            return Client(transport: transport)
        }

        self.token = token
        control = try makeClient()
        events = try makeClient()
        streams = try makeClient()
        runners = [control, events, streams].map { client in
            Task.detached {
                // A failed runner closes its client. The supervisor sees this on the next RPC.
                try? await client.runConnections()
            }
        }
    }

    private func request(_ command: String, _ payload: String) -> ClientRequest<Macubernetes_V1_Request> {
        var message = Macubernetes_V1_Request()
        message.token = token
        message.command = command
        message.payload = payload
        return ClientRequest(message: message)
    }

    private static var options: CallOptions {
        var options = CallOptions.defaults
        // NIO transport 2.13.3 reads maxRequestMessageBytes for the inbound
        // decoder. Set both limits and enforce the smaller request cap above.
        options.maxRequestMessageBytes = 32 << 20
        options.maxResponseMessageBytes = 32 << 20
        return options
    }

    public func call(_ command: String, _ payload: String, timeout: Int) async throws -> String {
        var options = Self.options
        options.timeout = .seconds(timeout)
        options.waitForReady = !command.hasPrefix("terminal")
        return try await control.unary(
            request: request(command, payload),
            descriptor: MethodDescriptor(fullyQualifiedService: "macubernetes.v1.Engine", method: "Call"),
            serializer: RequestSerializer(), deserializer: ResponseDeserializer(), options: options
        ) { response in
            try response.message.checkedPayload()
        }
    }

    public func subscribe(_ payload: String, command: String = "subscribe") -> AsyncThrowingStream<String, Error> {
        let request = request(command, payload)
        let channel = command == "subscribe" ? events : streams
        // A log event is a complete rolling snapshot. Keep the final frame and closing status
        // while the UI is busy. Terminal traffic and Pod deltas are ordered.
        let snapshots = command == "followLogs"
        return AsyncThrowingStream(
            bufferingPolicy: snapshots ? .bufferingNewest(2) : .bufferingOldest(command == "subscribe" ? 8 : 64)
        ) {
            continuation in
            let task = Task.detached { [channel] in
                do {
                    try await channel.serverStreaming(
                        request: request,
                        descriptor: MethodDescriptor(
                            fullyQualifiedService: "macubernetes.v1.Engine", method: "Subscribe"),
                        serializer: RequestSerializer(), deserializer: ResponseDeserializer(), options: Self.options
                    ) { response in
                        for try await message in response.messages {
                            try Task.checkCancellation()
                            switch continuation.yield(try message.checkedPayload()) {
                            case .enqueued:
                                break
                            case .dropped:
                                if snapshots { continue }
                                // Status-only events may follow a new snapshot. Resubscribe instead
                                // of silently displaying a potentially outdated list as current.
                                throw EngineError(description: "更新过快，需重新同步资源")
                            case .terminated:
                                throw CancellationError()
                            @unknown default:
                                throw CancellationError()
                            }
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }

    public func shutdown() {
        control.beginGracefulShutdown()
        events.beginGracefulShutdown()
        streams.beginGracefulShutdown()
        for runner in runners { runner.cancel() }
    }

    deinit { shutdown() }
}
