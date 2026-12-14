import Crypto
import Foundation

/// Per-conversation per-sender sequence allocation (PLAN §5: ordering + gap
/// detection). Persisted by the app in GRDB; in-memory here for tests and relays.
public protocol SeqAllocating: Sendable {
    /// Next sequence number for (conversation, sender). Monotonic, gap-free.
    func nextSeq(conversation: String) -> Int
}

/// Thread-safe in-memory allocator.
public final class SeqAllocator: SeqAllocating, @unchecked Sendable {
    private var counters: [String: Int] = [:]
    private let lock = NSLock()

    public init() {}

    public func nextSeq(conversation: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let next = (counters[conversation] ?? 0) + 1
        counters[conversation] = next
        return next
    }
}

/// Gap analysis on receive: given the highest seq seen for (conversation, sender)
/// and the incoming seq, classify the envelope.
public enum SeqCheck: Equatable, Sendable {
    /// In order — advance the watermark.
    case ok
    /// Gap: expected `expected`, got `got` → trigger history re-fetch (PLAN §9).
    case gap(expected: Int, got: Int)
    /// Already seen or older than the watermark — dedupe.
    case duplicate
}

public enum Sequencing {
    public static func classify(incoming: Int, watermark: Int) -> SeqCheck {
        if incoming == watermark + 1 { return .ok }
        if incoming <= watermark { return .duplicate }
        return .gap(expected: watermark + 1, got: incoming)
    }
}

// MARK: - Chunking (PLAN §5: attachments ~256 KiB chunks, stored as blobs with TTL)

/// Splits raw (already client-side-encrypted) blob bytes into wire chunks.
public enum Chunker {
    public static func split(_ data: Data, blobID: String, chunkSize: Int = ChatProtocol.chunkSize) -> [BlobChunk] {
        let total = max(1, (data.count + chunkSize - 1) / chunkSize)
        var chunks: [BlobChunk] = []
        chunks.reserveCapacity(total)
        var offset = 0
        for index in 0..<total {
            let end = min(offset + chunkSize, data.count)
            chunks.append(BlobChunk(blobID: blobID, index: index, total: total, data: data.subdata(in: offset..<end)))
            offset = end
        }
        return chunks
    }
}

/// One chunk on the wire.
public struct BlobChunk: Codable, Sendable, Equatable {
    public var blobID: String
    public var index: Int
    public var total: Int
    public var data: Data

    public init(blobID: String, index: Int, total: Int, data: Data) {
        self.blobID = blobID
        self.index = index
        self.total = total
        self.data = data
    }

    var envelope: Envelope {
        let encoder = JSONEncoder()
        let payload = (try? encoder.encode(self)) ?? Data()
        return Envelope(type: .chunk, body: payload)
    }
}

/// Reassembles chunks in order, verifying count and final SHA-256.
public final class BlobAssembler: @unchecked Sendable {
    public let blobID: String
    public let totalChunks: Int
    private var chunks: [Int: Data] = [:]
    private let lock = NSLock()

    public init(blobID: String, totalChunks: Int) {
        self.blobID = blobID
        self.totalChunks = totalChunks
    }

    public var receivedCount: Int {
        lock.lock(); defer { lock.unlock() }
        return chunks.count
    }

    public var complete: Bool {
        lock.lock(); defer { lock.unlock() }
        return chunks.count == totalChunks
    }

    /// Add a chunk; throws on duplicate/unknown index.
    public func add(_ chunk: BlobChunk) throws {
        guard chunk.blobID == blobID, chunk.index >= 0, chunk.index < totalChunks else {
            throw ChatCoreError.invalidEnvelope("chunk out of range")
        }
        lock.lock(); defer { lock.unlock() }
        guard chunks[chunk.index] == nil else {
            throw ChatCoreError.invalidEnvelope("duplicate chunk \(chunk.index)")
        }
        chunks[chunk.index] = chunk.data
    }

    /// Assemble in order and verify SHA-256 against the encrypted-blob hash
    /// announced in the attachment metadata (when provided).
    public func assemble(expectedSHA256: String? = nil) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        guard chunks.count == totalChunks else {
            throw ChatCoreError.chunkAssemblyIncomplete(got: chunks.count, want: totalChunks)
        }
        var out = Data(capacity: totalChunks * ChatProtocol.chunkSize)
        for i in 0..<totalChunks {
            guard let part = chunks[i] else {
                throw ChatCoreError.chunkAssemblyIncomplete(got: chunks.count, want: totalChunks)
            }
            out.append(part)
        }
        if let expectedSHA256 {
            let hex = Data(Crypto.SHA256.hash(data: out)).hexString
            guard hex == expectedSHA256.lowercased() else {
                throw ChatCoreError.cryptoFailure("assembled blob hash mismatch")
            }
        }
        return out
    }
}
