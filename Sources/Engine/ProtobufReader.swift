import Foundation

/// Minimal, crash-safe zero-copy binary protobuf wire decoder for Antigravity SQLite blobs.
public enum ProtobufWire {
    public struct Field: Sendable {
        public let number: Int
        public let wireType: UInt8
        public let varint: UInt64
        public let slice: Data
    }

    private static let maxFieldNumber = 536_870_911 // (1 << 29) - 1

    public static func scan(_ data: Data) -> [Field] {
        var fields: [Field] = []
        fields.reserveCapacity(12)
        var i = data.startIndex
        let end = data.endIndex

        while i < end {
            guard let (key, nextIdx) = readVarint(data, from: i) else { break }
            i = nextIdx
            let fieldNum = Int(key >> 3)
            let wireType = UInt8(key & 0x07)
            if fieldNum <= 0 || fieldNum > maxFieldNumber { break }

            switch wireType {
            case 0: // varint
                guard let (val, afterVal) = readVarint(data, from: i) else { return fields }
                i = afterVal
                fields.append(Field(number: fieldNum, wireType: 0, varint: val, slice: Data()))
            case 1: // 64-bit
                guard end - i >= 8 else { return fields }
                let sub = data[i..<(i + 8)]
                i += 8
                fields.append(Field(number: fieldNum, wireType: 1, varint: 0, slice: sub))
            case 2: // length-delimited
                guard let (len, afterLen) = readVarint(data, from: i) else { return fields }
                i = afterLen
                let remaining = end - i
                guard remaining >= 0, len <= UInt64(remaining) else { return fields }
                let byteCount = Int(len)
                let sub = data[i..<(i + byteCount)]
                i += byteCount
                fields.append(Field(number: fieldNum, wireType: 2, varint: 0, slice: sub))
            case 5: // 32-bit
                guard end - i >= 4 else { return fields }
                let sub = data[i..<(i + 4)]
                i += 4
                fields.append(Field(number: fieldNum, wireType: 5, varint: 0, slice: sub))
            default:
                return fields
            }
        }
        return fields
    }

    private static func readVarint(_ data: Data, from start: Data.Index) -> (UInt64, Data.Index)? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        var idx = start
        let end = data.endIndex
        while idx < end {
            let byte = data[idx]
            idx += 1
            if shift == 63 && byte > 1 { return nil }
            result |= UInt64(byte & 0x7F) << shift
            if (byte & 0x80) == 0 {
                return (result, idx)
            }
            shift += 7
            if shift >= 64 { return nil }
        }
        return nil
    }
}

public struct AntigravityModelUsage: Sendable {
    public var modelEnum: UInt64 = 0
    public var inputTokens: Int64 = 0
    public var outputTokens: Int64 = 0
    public var cacheCreateTokens: Int64 = 0
    public var cacheReadTokens: Int64 = 0
    public var responseId: String = ""
    public var apiRequestId: String = ""

    public var hasTokens: Bool {
        inputTokens > 0 || outputTokens > 0 || cacheReadTokens > 0 || cacheCreateTokens > 0
    }

    public var stableKey: String? {
        if !responseId.isEmpty { return responseId }
        if !apiRequestId.isEmpty { return apiRequestId }
        return nil
    }
}

public struct AntigravityStepDecoded: Sendable {
    public var timestamp: Date?
    public var modelEnum: UInt64 = 0
    public var usage: AntigravityModelUsage?
}

public struct AntigravityGenDecoded: Sendable {
    public var modelEnum: UInt64 = 0
    public var modelSlug: String = ""
    public var lastStepIndex: Int?
    public var usage: AntigravityModelUsage?
    public var rootCascadeId: String?
    public var parentCascadeId: String?
}

public enum AntigravityBlobDecoder {
    @inline(__always)
    private static func safeTokenCount(_ varint: UInt64) -> Int64 {
        let signed = Int64(bitPattern: varint)
        return signed > 0 ? signed : 0
    }

    public static func decodeUsage(_ data: Data) -> AntigravityModelUsage {
        var u = AntigravityModelUsage()
        for f in ProtobufWire.scan(data) {
            switch (f.number, f.wireType) {
            case (1, 0): u.modelEnum = f.varint
            case (2, 0): u.inputTokens = safeTokenCount(f.varint)
            case (3, 0): u.outputTokens = safeTokenCount(f.varint)
            case (4, 0): u.cacheCreateTokens = safeTokenCount(f.varint)
            case (5, 0): u.cacheReadTokens = safeTokenCount(f.varint)
            case (7, 2): u.responseId = String(data: f.slice, encoding: .utf8) ?? ""
            case (11, 2): u.apiRequestId = String(data: f.slice, encoding: .utf8) ?? ""
            default: break
            }
        }
        return u
    }

    public static func decodeTimestamp(_ data: Data) -> Date? {
        for f in ProtobufWire.scan(data) where f.number == 1 && f.wireType == 0 {
            let secs = TimeInterval(f.varint)
            if secs > 1_600_000_000 && secs < 2_200_000_000 {
                return Date(timeIntervalSince1970: secs)
            }
        }
        return nil
    }

    public static func decodeStepMetadata(_ data: Data) -> AntigravityStepDecoded {
        var out = AntigravityStepDecoded()
        for f in ProtobufWire.scan(data) {
            switch (f.number, f.wireType) {
            case (1, 2):
                if out.timestamp == nil { out.timestamp = decodeTimestamp(f.slice) }
            case (8, 2):
                if let ts = decodeTimestamp(f.slice) { out.timestamp = ts }
            case (9, 2):
                let u = decodeUsage(f.slice)
                if u.hasTokens { out.usage = u }
            case (11, 0):
                out.modelEnum = f.varint
            default:
                break
            }
        }
        return out
    }

    public static func decodeGenMetadata(_ data: Data) -> AntigravityGenDecoded {
        var out = AntigravityGenDecoded()
        for f in ProtobufWire.scan(data) where f.number == 1 && f.wireType == 2 {
            for sub in ProtobufWire.scan(f.slice) {
                switch (sub.number, sub.wireType) {
                case (3, 0):
                    out.modelEnum = sub.varint
                case (4, 2):
                    let u = decodeUsage(sub.slice)
                    if u.hasTokens { out.usage = u }
                case (19, 2):
                    if let slug = String(data: sub.slice, encoding: .utf8), !slug.isEmpty {
                        out.modelSlug = slug
                    }
                case (20, 2):
                    // Key-value map entry: field 1 = key, field 2 = value
                    var k = "", v = ""
                    for kv in ProtobufWire.scan(sub.slice) where kv.wireType == 2 {
                        if kv.number == 1 { k = String(data: kv.slice, encoding: .utf8) ?? "" }
                        if kv.number == 2 { v = String(data: kv.slice, encoding: .utf8) ?? "" }
                    }
                    if k == "last_step_index", let idx = Int(v) {
                        out.lastStepIndex = idx
                    } else if k == "root_cascade_id", !v.isEmpty {
                        out.rootCascadeId = v
                    } else if k == "parent_cascade_id", !v.isEmpty {
                        out.parentCascadeId = v
                    }
                default:
                    break
                }
            }
        }
        return out
    }

    /// Extracts parent/root cascade UUID strings from Antigravity `parent_references.data` blobs.
    public static func decodeParentReferenceIds(_ data: Data) -> [String] {
        var ids: [String] = []
        var seen = Set<String>()
        for f in ProtobufWire.scan(data) where f.wireType == 2 {
            guard (f.number == 1 || f.number == 6 || f.slice.count == 36),
                  let str = String(data: f.slice, encoding: .utf8) else { continue }
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 64, !trimmed.contains("/") else { continue }
            if seen.insert(trimmed).inserted {
                ids.append(trimmed)
            }
        }
        return ids
    }

    /// Extracts workspace URIs/paths and parent/root cascade IDs from `trajectory_metadata_blob.data`.
    public static func decodeTrajectoryMetadata(_ data: Data) -> (workspaceURIs: [String], cascadeIds: [String]) {
        var uris: [String] = []
        var seenURIs = Set<String>()
        var ids: [String] = []
        var seenIds = Set<String>()

        @inline(__always)
        func addURI(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            if seenURIs.insert(trimmed).inserted {
                uris.append(trimmed)
            }
        }

        @inline(__always)
        func addId(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 64, !trimmed.contains("/") else { return }
            if seenIds.insert(trimmed).inserted {
                ids.append(trimmed)
            }
        }

        for f in ProtobufWire.scan(data) where f.wireType == 2 {
            switch f.number {
            case 1:
                for sub in ProtobufWire.scan(f.slice) where sub.wireType == 2 && (sub.number == 1 || sub.number == 2) {
                    if let s = String(data: sub.slice, encoding: .utf8), !s.isEmpty {
                        addURI(s)
                    }
                }
            case 5, 6:
                if let s = String(data: f.slice, encoding: .utf8) {
                    addId(s)
                }
            case 7:
                if let s = String(data: f.slice, encoding: .utf8), !s.isEmpty {
                    addURI(s)
                }
            default:
                break
            }
        }

        // Fallback 1: bounded recursive protobuf wire walk over nested wireType-2 fields
        // so extracted URI strings respect exact protobuf length delimiters without bleeding into adjacent tags.
        if uris.isEmpty {
            var remainingBudget = 512
            for candidate in collectNestedWorkspaceURIs(in: data, depth: 0, maxDepth: 4, budget: &remainingBudget) {
                addURI(candidate)
            }
        }

        // Fallback 2: printable byte scan only for non-protobuf raw blobs when structured scanning yielded nothing.
        if uris.isEmpty {
            for candidate in scanPrintablePaths(in: data) {
                addURI(candidate)
            }
        }

        return (uris, ids)
    }

    private static func collectNestedWorkspaceURIs(
        in data: Data,
        depth: Int,
        maxDepth: Int,
        budget: inout Int
    ) -> [String] {
        guard depth <= maxDepth, budget > 0 else { return [] }
        var found: [String] = []
        for f in ProtobufWire.scan(data) where f.wireType == 2 {
            guard budget > 0 else { break }
            budget -= 1
            let slice = f.slice
            guard slice.count >= 4 else { continue }
            if let str = String(data: slice, encoding: .utf8),
               looksLikeCleanWorkspaceURI(str) {
                found.append(str)
            } else if depth < maxDepth {
                found.append(contentsOf: collectNestedWorkspaceURIs(
                    in: slice,
                    depth: depth + 1,
                    maxDepth: maxDepth,
                    budget: &budget
                ))
            }
        }
        return found
    }

    private static func looksLikeCleanWorkspaceURI(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 8 else { return false }
        for scalar in trimmed.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F {
                return false
            }
        }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("file:///") {
            return true
        }
        if trimmed.hasPrefix("/") {
            return lower.contains("/developer/")
                || lower.contains("/desktop/projects/")
                || lower.contains("/projects/")
                || lower.contains("/workspace/")
                || lower.contains("/workspaces/")
                || lower.contains("/repos/")
                || lower.contains("/src/")
                || lower.hasPrefix("/users/")
                || lower.hasPrefix("/home/")
        }
        return false
    }

    /// Scans printable UTF-8/ASCII runs in a binary blob for `file:///` URIs or `/Developer/` / `/Desktop/Projects/` paths.
    private static func scanPrintablePaths(in data: Data) -> [String] {
        var results: [String] = []
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            let count = rawBuf.count
            var i = 0
            while i < count {
                // Skip non-printable bytes
                while i < count && (base[i] < 0x20 || base[i] > 0x7E) { i += 1 }
                let start = i
                while i < count && base[i] >= 0x20 && base[i] <= 0x7E { i += 1 }
                let len = i - start
                guard len >= 10 else { continue }
                let runData = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base + start), count: len, deallocator: .none)
                guard let run = String(data: runData, encoding: .ascii) else { continue }

                if let r = run.range(of: "file:///") {
                    let tail = String(run[r.lowerBound...])
                    // Stop at first quote/whitespace/control delimiter if embedded in text
                    let clean = tail.prefix { $0 != "\"" && $0 != "'" && $0 != "\n" && $0 != "\r" }
                    if clean.count > 8 { results.append(String(clean)) }
                } else if let r = run.range(of: "/Users/") ?? run.range(of: "/Developer/") {
                    let tail = String(run[r.lowerBound...])
                    if tail.contains("/Developer/") || tail.contains("/Desktop/Projects/") || tail.contains("/Projects/") {
                        let clean = tail.prefix { $0 != "\"" && $0 != "'" && $0 != "\n" && $0 != "\r" }
                        if clean.count > 8 { results.append(String(clean)) }
                    }
                }
            }
        }
        return results
    }
}
