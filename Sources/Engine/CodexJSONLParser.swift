import Foundation
import os

/// Incremental, zero-lag C-streamed JSONL parser for OpenAI Codex CLI session logs
/// (`~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl`). Read-only, ~2 MB peak RAM.
public enum CodexJSONLParser {
    private struct CodexLineDTO: Decodable {
        struct PayloadDTO: Decodable {
            struct InfoDTO: Decodable {
                struct TokenUsageDTO: Decodable {
                    let input_tokens: Int64?
                    let cached_input_tokens: Int64?
                    let output_tokens: Int64?
                    let reasoning_output_tokens: Int64?
                    let total_tokens: Int64?
                }
                let last_token_usage: TokenUsageDTO?
                let total_token_usage: TokenUsageDTO?
            }
            let type: String?
            let id: String?
            let cwd: String?
            let model: String?
            let info: InfoDTO?
        }
        let timestamp: String?
        let type: String?
        let payload: PayloadDTO?
    }

    private struct CachedSessionState: Sendable {
        let inode: Int64
        let byteOffset: Int64
        let mtimeNs: Int64
        let sessionId: String
        let project: String
        let currentModel: String
    }

    private static let sessionCache = OSAllocatedUnfairLock<[String: CachedSessionState]>(initialState: [:])

    private static let needleTokenCount: [UInt8] = Array("\"token_count\"".utf8)
    private static let needleSessionMeta: [UInt8] = Array("\"session_meta\"".utf8)
    private static let needleTurnContext: [UInt8] = Array("\"turn_context\"".utf8)

    private static let headScanLimit: Int64 = 64 * 1024
    private static let tailWindowBytes: Int64 = 256 * 1024

    public static func parseIncremental(
        fileURL: URL,
        existingCursor: FileCursor?
    ) -> (records: [UsageRecord], cursor: FileCursor)? {
        let path = fileURL.path
        var st = stat()
        guard stat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }

        let fileSize = Int64(st.st_size)
        let inode = Int64(st.st_ino)
        let mtimeNs = safeMtimeNs(st.st_mtimespec)
        let mtime = Date(timeIntervalSince1970: Double(st.st_mtimespec.tv_sec))

        var startOffset: Int64 = 0
        if let cur = existingCursor {
            if cur.inode == inode && cur.byteOffset == fileSize && cur.mtimeNs == mtimeNs {
                return nil
            }
            if cur.inode == inode && cur.byteOffset <= fileSize {
                startOffset = cur.byteOffset
            }
        }

        guard let fp = fopen(path, "rb") else { return nil }
        defer { fclose(fp) }

        let decoder = JSONDecoder()
        var sessionId = fileURL.deletingPathExtension().lastPathComponent
        var project = "general"
        var currentModel = "gpt-5-codex"

        // Recover session_meta / turn_context state when resuming mid-file without O(N²) full rescans:
        // 1. O(1) in-memory cache hit for active streaming files
        // 2. Bounded head (64 KB) + backward tail-window (256 KB) recovery on cold restart
        if startOffset > 0 {
            let cached = sessionCache.withLock { $0[path] }
            if let cached,
               cached.inode == inode,
               cached.byteOffset == startOffset,
               existingCursor?.mtimeNs == cached.mtimeNs {
                sessionId = cached.sessionId
                project = cached.project
                currentModel = cached.currentModel
            } else if let cached,
                      cached.inode == inode,
                      cached.byteOffset > 0,
                      cached.byteOffset < startOffset {
                sessionId = cached.sessionId
                project = cached.project
                currentModel = cached.currentModel
                if fseeko(fp, off_t(cached.byteOffset), SEEK_SET) == 0 {
                    scanContextRange(
                        fp: fp,
                        fromOffset: cached.byteOffset,
                        upToOffset: startOffset,
                        decoder: decoder,
                        sessionId: &sessionId,
                        project: &project,
                        currentModel: &currentModel
                    )
                }
            } else {
                recoverContextForColdResume(
                    fp: fp,
                    startOffset: startOffset,
                    decoder: decoder,
                    sessionId: &sessionId,
                    project: &project,
                    currentModel: &currentModel
                )
            }
            guard fseeko(fp, off_t(startOffset), SEEK_SET) == 0 else { return nil }
        }

        var records: [UsageRecord] = []
        var consumedOffset = startOffset
        var lineBuf: UnsafeMutablePointer<CChar>?
        var lineCap: Int = 0
        defer { if let lineBuf { free(lineBuf) } }

        while true {
            let readLen = getline(&lineBuf, &lineCap, fp)
            if readLen <= 0 { break }
            guard let buf = lineBuf else { break }

            let endsWithNewline = (buf[readLen - 1] == 0x0A)
            if !endsWithNewline {
                // EOF without trailing '\n': parse if valid complete JSON; hold back only truncated/mid-write lines.
                let probeData = Data(bytesNoCopy: buf, count: readLen, deallocator: .none)
                guard (try? JSONSerialization.jsonObject(with: probeData)) != nil else {
                    break
                }
            }
            consumedOffset += Int64(readLen)

            let hasMeta = needleSessionMeta.withUnsafeBytes { memmem(buf, readLen, $0.baseAddress, $0.count) != nil }
            let hasTurn = needleTurnContext.withUnsafeBytes { memmem(buf, readLen, $0.baseAddress, $0.count) != nil }
            let hasTok = needleTokenCount.withUnsafeBytes { memmem(buf, readLen, $0.baseAddress, $0.count) != nil }
            guard hasMeta || hasTurn || hasTok else { continue }

            let lineData = Data(bytesNoCopy: buf, count: readLen, deallocator: .none)
            guard let dto = try? decoder.decode(CodexLineDTO.self, from: lineData) else { continue }

            if dto.type == "session_meta" || dto.type == "turn_context" {
                applyContext(from: dto, sessionId: &sessionId, project: &project, currentModel: &currentModel)
                continue
            }
            guard dto.type == "event_msg",
                  dto.payload?.type == "token_count",
                  let lastUsage = dto.payload?.info?.last_token_usage else { continue }

            let rawInput = max(0, lastUsage.input_tokens ?? 0)
            let cachedIn = min(rawInput, max(0, lastUsage.cached_input_tokens ?? 0))
            let uncachedIn = max(0, rawInput - cachedIn)
            let outTok = max(0, lastUsage.output_tokens ?? 0)
            guard uncachedIn > 0 || cachedIn > 0 || outTok > 0 else { continue }

            let tsStr = dto.timestamp ?? ""
            let ts = (!tsStr.isEmpty ? LocalDateFormatting.parseISO8601(tsStr) : nil) ?? mtime
            let (day, hour) = LocalDateFormatting.dayAndHour(from: ts)
            let dedupeKey: String
            if let totalTokens = dto.payload?.info?.total_token_usage?.total_tokens, totalTokens > 0 {
                dedupeKey = "codex:\(sessionId):total:\(totalTokens)"
            } else {
                dedupeKey = "codex:\(sessionId):\(tsStr):\(rawInput + outTok)"
            }

            let pricing = PricingCatalog.pricing(for: currentModel)
            let (cost, saved) = pricing.computeCost(
                input: uncachedIn,
                output: outTok,
                cacheRead: cachedIn,
                cacheCreate: 0
            )

            records.append(UsageRecord(
                dedupeKey: dedupeKey,
                day: day,
                hour: hour,
                provider: ProviderKind.codex.rawValue,
                source: "codex-cli",
                model: pricing.canonicalName,
                project: project,
                sessionId: "codex:\(sessionId)",
                inputTokens: uncachedIn,
                outputTokens: outTok,
                cacheReadTokens: cachedIn,
                cacheCreateTokens: 0,
                costUSD: cost,
                cacheSavedUSD: saved,
                isEstimated: pricing.isEstimated
            ))
        }

        let newCursor = FileCursor(
            path: path,
            inode: inode,
            byteOffset: consumedOffset,
            lastStepIdx: -1,
            lastGenIdx: -1,
            mtimeNs: mtimeNs
        )

        let state = CachedSessionState(
            inode: inode,
            byteOffset: consumedOffset,
            mtimeNs: mtimeNs,
            sessionId: sessionId,
            project: project,
            currentModel: currentModel
        )
        sessionCache.withLock { cache in
            if cache.count >= 512 {
                cache.removeAll(keepingCapacity: true)
            }
            cache[path] = state
        }

        return (records, newCursor)
    }

    // MARK: - Context Recovery Helpers

    @inline(__always)
    private static func applyContext(
        from dto: CodexLineDTO,
        sessionId: inout String,
        project: inout String,
        currentModel: inout String
    ) {
        if dto.type == "session_meta" {
            if let id = dto.payload?.id, !id.isEmpty { sessionId = id }
            if let cwd = dto.payload?.cwd,
               let p = ProjectNormalizer.fromDirectoryPath(cwd),
               p != "general" {
                project = p
            }
        } else if dto.type == "turn_context" {
            if let m = dto.payload?.model, !m.isEmpty { currentModel = m }
            if let cwd = dto.payload?.cwd,
               let p = ProjectNormalizer.fromDirectoryPath(cwd),
               p != "general" {
                project = p
            }
        }
    }

    private static func scanContextRange(
        fp: UnsafeMutablePointer<FILE>,
        fromOffset: Int64,
        upToOffset: Int64,
        decoder: JSONDecoder,
        sessionId: inout String,
        project: inout String,
        currentModel: inout String
    ) {
        var buf: UnsafeMutablePointer<CChar>?
        var cap: Int = 0
        defer { if let buf { free(buf) } }

        var pos = fromOffset
        while pos < upToOffset {
            let len = getline(&buf, &cap, fp)
            if len <= 0 { break }
            pos += Int64(len)
            guard let ptr = buf else { break }
            let hasMeta = needleSessionMeta.withUnsafeBytes { memmem(ptr, len, $0.baseAddress, $0.count) != nil }
            let hasTurn = needleTurnContext.withUnsafeBytes { memmem(ptr, len, $0.baseAddress, $0.count) != nil }
            guard hasMeta || hasTurn else { continue }
            let data = Data(bytesNoCopy: ptr, count: len, deallocator: .none)
            if let dto = try? decoder.decode(CodexLineDTO.self, from: data) {
                applyContext(from: dto, sessionId: &sessionId, project: &project, currentModel: &currentModel)
            }
        }
    }

    private static func recoverContextForColdResume(
        fp: UnsafeMutablePointer<FILE>,
        startOffset: Int64,
        decoder: JSONDecoder,
        sessionId: inout String,
        project: inout String,
        currentModel: inout String
    ) {
        // 1. Scan head (up to 64 KB) for session_meta and initial turn_context
        let headEnd = min(startOffset, headScanLimit)
        if fseeko(fp, 0, SEEK_SET) == 0 {
            scanContextRange(
                fp: fp,
                fromOffset: 0,
                upToOffset: headEnd,
                decoder: decoder,
                sessionId: &sessionId,
                project: &project,
                currentModel: &currentModel
            )
        }
        guard startOffset > headEnd else { return }

        // 2. Walk backward from startOffset in 256 KB windows until we capture the latest turn_context
        var buf: UnsafeMutablePointer<CChar>?
        var cap: Int = 0
        defer { if let buf { free(buf) } }

        var tailSessionId: String?
        var tailProject: String?
        var tailModel: String?
        var windowEnd = startOffset

        while windowEnd > headEnd {
            let windowStart = max(headEnd, windowEnd - tailWindowBytes)
            // Seek 1 byte before windowStart and skip to the next '\n' so we align cleanly on a line boundary
            let seekTarget = max(0, windowStart - 1)
            guard fseeko(fp, off_t(seekTarget), SEEK_SET) == 0 else { break }

            var pos = seekTarget
            if seekTarget > 0 {
                let skipped = getline(&buf, &cap, fp)
                if skipped <= 0 { break }
                pos += Int64(skipped)
            }

            var winSessionId: String?
            var winProject: String?
            var winModel: String?

            while pos < windowEnd {
                let len = getline(&buf, &cap, fp)
                if len <= 0 { break }
                pos += Int64(len)
                guard let ptr = buf else { break }
                let hasMeta = needleSessionMeta.withUnsafeBytes { memmem(ptr, len, $0.baseAddress, $0.count) != nil }
                let hasTurn = needleTurnContext.withUnsafeBytes { memmem(ptr, len, $0.baseAddress, $0.count) != nil }
                guard hasMeta || hasTurn else { continue }
                let data = Data(bytesNoCopy: ptr, count: len, deallocator: .none)
                guard let dto = try? decoder.decode(CodexLineDTO.self, from: data) else { continue }

                if dto.type == "session_meta" {
                    if let id = dto.payload?.id, !id.isEmpty { winSessionId = id }
                    if let cwd = dto.payload?.cwd,
                       let p = ProjectNormalizer.fromDirectoryPath(cwd),
                       p != "general" {
                        winProject = p
                    }
                } else if dto.type == "turn_context" {
                    if let m = dto.payload?.model, !m.isEmpty { winModel = m }
                    if let cwd = dto.payload?.cwd,
                       let p = ProjectNormalizer.fromDirectoryPath(cwd),
                       p != "general" {
                        winProject = p
                    }
                }
            }

            if tailSessionId == nil, let id = winSessionId { tailSessionId = id }
            if tailProject == nil, let p = winProject { tailProject = p }
            if tailModel == nil, let m = winModel { tailModel = m }

            if tailModel != nil && (tailProject != nil || project != "general") {
                break
            }
            windowEnd = windowStart
        }

        if let id = tailSessionId { sessionId = id }
        if let p = tailProject { project = p }
        if let m = tailModel { currentModel = m }
    }

    @inline(__always)
    private static func safeMtimeNs(_ ts: timespec) -> Int64 {
        let (secNs, overflow1) = Int64(ts.tv_sec).multipliedReportingOverflow(by: 1_000_000_000)
        if overflow1 { return ts.tv_sec >= 0 ? Int64.max : Int64.min }
        let (total, overflow2) = secNs.addingReportingOverflow(Int64(ts.tv_nsec))
        return overflow2 ? (secNs >= 0 ? Int64.max : Int64.min) : total
    }
}
