import Foundation

/// Errors thrown across ChatCore.
public enum ChatCoreError: Error, Sendable, Equatable {
    case protocolVersionMismatch(got: Int, want: Int)
    case alreadySigned
    case missingSignature
    case invalidEnvelope(String)
    case cryptoFailure(String)
    case cardDecodeFailure(String)
    case invalidEndpoint(String)
    case sequenceGap(expected: Int, got: Int)
    case chunkAssemblyIncomplete(got: Int, want: Int)
    case transportClosed
}

extension ChatCoreError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case let .protocolVersionMismatch(got, want):
            return "Protocol version mismatch (got \(got), want \(want))"
        case .alreadySigned:
            return "Envelope is already signed"
        case .missingSignature:
            return "Envelope has no signature"
        case let .invalidEnvelope(why):
            return "Invalid envelope: \(why)"
        case let .cryptoFailure(why):
            return "Crypto failure: \(why)"
        case let .cardDecodeFailure(why):
            return "Contact card could not be read: \(why)"
        case let .invalidEndpoint(why):
            return "Invalid endpoint: \(why)"
        case let .sequenceGap(expected, got):
            return "Sequence gap: expected \(expected), got \(got)"
        case let .chunkAssemblyIncomplete(got, want):
            return "Chunk assembly incomplete: \(got)/\(want) chunks"
        case .transportClosed:
            return "Transport closed"
        }
    }
}
