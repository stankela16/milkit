import Foundation
import os
import SQLite3

public enum RealHomeResolver {
    /// Resolves the actual macOS user home directory (`/Users/<name>`), even if launched inside a profiled HOME env.
    public static var homeDirectory: URL {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: dir), isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    /// Honors `CLAUDE_CONFIG_DIR` when set, otherwise falls back to `<home>/.claude`.
    public static func claudeConfigDirectory(home: URL) -> URL {
        if let override = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            let expanded = (override as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: true)
        }
        return home.appendingPathComponent(".claude", isDirectory: true)
    }

    public static var claudeConfigDirectory: URL {
        claudeConfigDirectory(home: homeDirectory)
    }

    /// Honors `CODEX_HOME` when set, otherwise falls back to `<home>/.codex`.
    public static func codexHomeDirectory(home: URL) -> URL {
        if let override = ProcessInfo.processInfo.environment["CODEX_HOME"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            let expanded = (override as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: true)
        }
        return home.appendingPathComponent(".codex", isDirectory: true)
    }

    public static var codexHomeDirectory: URL {
        codexHomeDirectory(home: homeDirectory)
    }
}

public enum ProjectNormalizer {
    private struct KnownDirsSnapshot: Sendable {
        var loadedAt: TimeInterval = 0
        var devDirs: [String: String] = [:]   // normalized slug -> real folder name in ~/Developer
        var homeDirs: [String: String] = [:]  // normalized slug -> real folder name in ~
    }

    private static let gitRootCache = OSAllocatedUnfairLock<[String: String?]>(initialState: [:])
    private static let knownDirsCache = OSAllocatedUnfairLock<KnownDirsSnapshot>(initialState: KnownDirsSnapshot())

    private static let devRootSingleNames: Set<String> = [
        "developer", "projects", "code", "workspace", "workspaces", "repos", "sites"
    ]
    private static let archiveFolderNames: Set<String> = ["_archive", "archived", "archive"]
    private static let noiseLeafNames: Set<String> = ["subagents", "tmp", "temp", "caches"]

    public static func fromDirectoryPath(_ cwd: String) -> String? {
        let trimmed = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let expanded: String
        if trimmed == "~" {
            expanded = RealHomeResolver.homeDirectory.path
        } else if trimmed.hasPrefix("~/") {
            expanded = RealHomeResolver.homeDirectory.path + String(trimmed.dropFirst(1))
        } else if trimmed.hasPrefix("~") {
            expanded = (trimmed as NSString).expandingTildeInPath
        } else {
            expanded = trimmed
        }

        var standardized = URL(fileURLWithPath: expanded).standardizedFileURL.path
        while standardized.count > 1 && standardized.hasSuffix("/") {
            standardized.removeLast()
        }
        let fsPathForGit = standardized

        if standardized.lowercased().hasSuffix(".code-workspace") {
            standardized = String(standardized.dropLast(".code-workspace".count))
            while standardized.count > 1 && standardized.hasSuffix("/") {
                standardized.removeLast()
            }
        }

        let components = URL(fileURLWithPath: standardized).pathComponents.filter { $0 != "/" }
        guard let leaf = components.last, !components.isEmpty else { return "general" }

        let lowerPath = standardized.lowercased()
        let leafLower = leaf.lowercased()

        // 1. Noise / Home-dir filter FIRST
        if isHomeDirectoryPath(standardized, components: components) {
            return "general"
        }
        if isExactSystemTempRoot(lowerPath) {
            return "general"
        }
        if isHardNoisePath(lowerPath, leafLower: leafLower) {
            return "general"
        }
        if isUnderSystemTemp(lowerPath) || isEphemeralSwarmWorktree(lowerPath, leafLower: leafLower) {
            // System temp paths & ephemeral Antigravity swarm worktrees normalize to "general"
            // unless a real disk-backed .git root/worktree still exists on disk and resolves to the main repo.
            if let gitProject = resolveGitRootProject(for: fsPathForGit, stopAtTempRoot: isUnderSystemTemp(lowerPath)),
               !gitProject.hasPrefix("swarm-") {
                return gitProject
            }
            return "general"
        }

        // 2. Dev-Root Canonicalization (highest priority for consistency across nested repos & subdirs)
        if let devProject = resolveDevRootProject(from: components) {
            return devProject
        }

        // 3. Git Root & Git Worktree Resolution (when NOT under a known dev root)
        if let gitProject = resolveGitRootProject(for: fsPathForGit, stopAtTempRoot: false) {
            return gitProject
        }

        // 4. Fallback to normalized leaf component
        return normalize(leaf)
    }

    public static func fromClaudeFolderName(_ folder: String) -> String {
        let trimmed = folder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "general" }

        let trimmedDashes = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        guard !trimmedDashes.isEmpty else { return "general" }

        let lower = trimmed.lowercased()

        // Noise / temp folders -> "general"
        if lower.hasPrefix("-private-var-folders-")
            || lower.hasPrefix("-var-folders-")
            || lower == "-tmp"
            || lower == "-private-tmp"
            || lower.hasPrefix("-tmp-")
            || lower.hasPrefix("-private-tmp-")
            || lower.contains("t3-caches")
            || lower.contains("scratch-workspaces")
            || lower.contains("t3code-claude-title")
            || lower.contains("claude-title")
            || lower.contains("-library-caches-")
            || lower.hasSuffix("-library-caches") {
            return "general"
        }

        let homeUserRaw = RealHomeResolver.homeDirectory.lastPathComponent.lowercased()
        let homeUserSlug = homeUserRaw.replacingOccurrences(
            of: #"[\s._]+"#,
            with: "-",
            options: .regularExpression
        )
        let homeUserVariants: [String] = homeUserSlug == homeUserRaw
            ? [homeUserRaw]
            : [homeUserSlug, homeUserRaw]

        // Bare home directory folder: -Users-<user> or -home-<user>
        // Also determine the post-username search offset so usernames like "code" or "developer"
        // or dotted usernames like "john.doe" (encoded as "john-doe") don't confuse marker matching.
        var markerSearchStart = trimmed.startIndex
        if lower.hasPrefix("-users-") || lower.hasPrefix("-home-") {
            let prefixLen = lower.hasPrefix("-users-") ? 7 : 6
            let afterPrefixIdx = trimmed.index(trimmed.startIndex, offsetBy: prefixLen)
            let afterUsers = String(trimmed[afterPrefixIdx...])
            let afterUsersLower = afterUsers.lowercased()
            if afterUsersLower.isEmpty
                || homeUserVariants.contains(afterUsersLower)
                || !afterUsers.contains("-") {
                return "general"
            }
            var matchedDashIdx: String.Index?
            for variant in homeUserVariants {
                if let matchRange = trimmed.range(
                    of: variant + "-",
                    options: [.caseInsensitive, .anchored],
                    range: afterPrefixIdx..<trimmed.endIndex
                ) {
                    matchedDashIdx = trimmed.index(before: matchRange.upperBound)
                    break
                }
            }
            if let matchedDashIdx {
                markerSearchStart = matchedDashIdx
            } else if let dash = trimmed[afterPrefixIdx...].firstIndex(of: "-") {
                markerSearchStart = dash
            }
        }

        // Case-insensitive dev-root markers: pick the EARLIEST (leftmost) marker after `-Users-<user>`
        // (breaking ties by longest marker) so a project named `my-developer-portal` under `~/code`
        // matches `-code-` instead of being hijacked by `-developer-`.
        let markers = [
            "-desktop-projects-",
            "-developer-",
            "-workspaces-",
            "-workspace-",
            "-projects-",
            "-code-",
            "-repos-",
            "-sites-",
            "-src-"
        ]
        var bestMarker: (marker: String, range: Range<String.Index>)?
        for marker in markers {
            if let range = trimmed.range(
                of: marker,
                options: .caseInsensitive,
                range: markerSearchStart..<trimmed.endIndex
            ) {
                if let current = bestMarker {
                    if range.lowerBound < current.range.lowerBound
                        || (range.lowerBound == current.range.lowerBound && marker.count > current.marker.count) {
                        bestMarker = (marker, range)
                    }
                } else {
                    bestMarker = (marker, range)
                }
            }
        }
        if let chosen = bestMarker {
            var tail = String(trimmed[chosen.range.upperBound...])
                .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
            let tailLower = tail.lowercased()
            for archivePrefix in ["_archive-", "archived-", "archive-"] {
                if tailLower.hasPrefix(archivePrefix) {
                    tail = String(tail.dropFirst(archivePrefix.count))
                    break
                }
            }
            if tail.isEmpty || archiveFolderNames.contains(tail.lowercased()) {
                return "general"
            }
            let normalizedTail = normalize(tail)
            if chosen.marker == "-developer-",
               homeUserVariants.contains(where: { lower.hasPrefix("-users-\($0)-developer-") }),
               let matched = matchExistingDevDir(forSlug: normalizedTail) {
                return matched
            }
            return normalizedTail
        }

        // Bare dev-root folder with nothing after (e.g. -Users-alice-Developer)
        let bareDevSuffixes = [
            "-desktop-projects", "-developer", "-workspaces", "-workspace",
            "-projects", "-code", "-repos", "-sites", "-src"
        ]
        if bareDevSuffixes.contains(where: { lower.hasSuffix($0) }) {
            return "general"
        }

        // Outside markers: extract full project slug after -Users-<user>- (don't blindly take only last hyphen word)
        if lower.hasPrefix("-users-") || lower.hasPrefix("-home-") {
            let prefixLen = lower.hasPrefix("-users-") ? 7 : 6
            let afterUsers = String(trimmed.dropFirst(prefixLen))
            var matchedRest: String?
            for variant in homeUserVariants {
                if let matchRange = afterUsers.range(
                    of: variant + "-",
                    options: [.caseInsensitive, .anchored]
                ) {
                    matchedRest = String(afterUsers[matchRange.upperBound...])
                    break
                }
            }
            let rest: String
            if let matchedRest {
                rest = matchedRest
            } else if let dash = afterUsers.firstIndex(of: "-") {
                rest = String(afterUsers[afterUsers.index(after: dash)...])
            } else {
                return "general"
            }
            let cleanedRest = rest.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
            guard !cleanedRest.isEmpty else { return "general" }
            let restSlug = normalize(cleanedRest)
            if let matched = matchExistingDevOrHomeDir(forSlug: restSlug) {
                return matched
            }
            return restSlug
        }

        let fallbackSlug = normalize(trimmedDashes)
        if let matched = matchExistingDevOrHomeDir(forSlug: fallbackSlug) {
            return matched
        }
        return fallbackSlug
    }

    internal static func extractPath(fromWorkspaceURI rawURI: String) -> String? {
        let trimmed = rawURI.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let decodedPath: String
        if trimmed.lowercased().hasPrefix("file://") {
            // Parse URL BEFORE removingPercentEncoding so %20 and encoded characters don't break URL(string:).
            if let url = URL(string: trimmed), url.isFileURL {
                decodedPath = url.path(percentEncoded: false)
            } else {
                var stripped = String(trimmed.dropFirst("file://".count))
                if stripped.lowercased().hasPrefix("localhost/") {
                    stripped = String(stripped.dropFirst("localhost".count))
                }
                decodedPath = stripped.removingPercentEncoding ?? stripped
            }
        } else if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") {
            decodedPath = trimmed.removingPercentEncoding ?? trimmed
        } else {
            return nil
        }

        guard !decodedPath.isEmpty else { return nil }
        return decodedPath
    }

    public static func fromWorkspaceURI(_ rawURI: String) -> String? {
        guard let decodedPath = extractPath(fromWorkspaceURI: rawURI) else { return nil }
        return fromDirectoryPath(decodedPath)
    }

    public static func fromWorkspaceURIJSON(_ raw: String) -> String? {
        guard !raw.isEmpty,
              let data = raw.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [String],
              !arr.isEmpty else {
            return nil
        }

        var sawGeneral = false
        for rawURI in arr {
            let trimmed = rawURI.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            guard let project = fromWorkspaceURI(trimmed) else { continue }
            if project != "general" {
                return project
            }
            sawGeneral = true
        }
        return sawGeneral ? "general" : nil
    }

    public static func normalize(_ name: String) -> String {
        var cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.lowercased().hasSuffix(".code-workspace") {
            cleaned = String(cleaned.dropLast(".code-workspace".count))
        }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleaned.isEmpty else { return "general" }

        // Collapse whitespace runs to "-" and collapse consecutive "-" so space-separated folder names
        // (e.g. "acme site", "demo hackathon") merge cleanly with Claude hyphen-encoded folder names.
        var slug = ""
        slug.reserveCapacity(cleaned.count)
        var prevHyphen = false
        for scalar in cleaned.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) || scalar == "-" {
                if !slug.isEmpty && !prevHyphen {
                    slug.append("-")
                    prevHyphen = true
                }
            } else {
                slug.unicodeScalars.append(scalar)
                prevHyphen = false
            }
        }
        while slug.hasSuffix("-") {
            slug.removeLast()
        }

        if slug.isEmpty || isNoiseLeaf(slug) {
            return "general"
        }
        return slug
    }

    // MARK: - Internal Resolution Helpers

    private static func isNoiseLeaf(_ lower: String) -> Bool {
        if lower.isEmpty || lower == "/" || lower == "." || lower == ".." { return true }
        if noiseLeafNames.contains(lower) { return true }
        if lower.hasPrefix("t3code-claude-title") || lower.hasPrefix("claude-title") { return true }
        if lower.contains("scratch-workspaces") || lower.contains("t3-caches") { return true }
        return false
    }

    private static func isHomeDirectoryPath(_ standardized: String, components: [String]) -> Bool {
        var realHome = RealHomeResolver.homeDirectory.standardizedFileURL.path
        while realHome.count > 1 && realHome.hasSuffix("/") { realHome.removeLast() }
        if standardized == realHome { return true }

        var envHome = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        while envHome.count > 1 && envHome.hasSuffix("/") { envHome.removeLast() }
        if standardized == envHome { return true }

        if components.count == 2 {
            let rootLower = components[0].lowercased()
            if rootLower == "users" || rootLower == "home" {
                return true
            }
        }
        return false
    }

    private static func isExactSystemTempRoot(_ lowerPath: String) -> Bool {
        lowerPath == "/"
            || lowerPath == "/tmp"
            || lowerPath == "/private/tmp"
            || lowerPath == "/var/tmp"
            || lowerPath == "/private/var/tmp"
            || lowerPath == "/var/folders"
            || lowerPath == "/private/var/folders"
    }

    private static func isUnderSystemTemp(_ lowerPath: String) -> Bool {
        lowerPath.hasPrefix("/private/var/folders/")
            || lowerPath.hasPrefix("/var/folders/")
            || lowerPath.hasPrefix("/private/tmp/")
            || lowerPath.hasPrefix("/tmp/")
    }

    private static func isEphemeralSwarmWorktree(_ lowerPath: String, leafLower: String) -> Bool {
        lowerPath.contains("/.gemini/antigravity/worktrees/")
            || lowerPath.contains("/.gemini/antigravity-ide/worktrees/")
            || lowerPath.contains("/.gemini/antigravity-cli/worktrees/")
            || (lowerPath.contains("/worktrees/") && leafLower.hasPrefix("swarm-"))
    }

    private static func isHardNoisePath(_ lowerPath: String, leafLower: String) -> Bool {
        if leafLower == "subagents" || leafLower == "tmp" || leafLower == "temp" { return true }
        if lowerPath.contains("/library/caches/")
            || lowerPath.hasSuffix("/library/caches")
            || lowerPath.contains("/.cache/")
            || lowerPath.hasSuffix("/.cache") {
            return true
        }
        if lowerPath.contains("scratch-workspaces")
            || lowerPath.contains("t3-caches")
            || lowerPath.contains("t3code-claude-title")
            || lowerPath.contains("claude-title") {
            return true
        }
        return false
    }

    private static func resolveDevRootProject(from components: [String]) -> String? {
        for idx in 0..<components.count {
            let compLower = components[idx].lowercased()
            let projectIdx: Int?

            if compLower == "desktop",
               idx + 1 < components.count,
               components[idx + 1].lowercased() == "projects" {
                projectIdx = idx + 2
            } else if devRootSingleNames.contains(compLower) {
                // Anchor dev-root names under top-level / user / volume / Documents roots so
                // subdirs like `<repo>/code` or `<repo>/sites/landing` don't hijack project identity.
                let isAnchored = (idx == 0)
                    || (idx == 1 && components[0].lowercased() == "opt")
                    || (idx == 2 && ["users", "home", "volumes"].contains(components[0].lowercased()))
                    || (idx == 3 && ["users", "home"].contains(components[0].lowercased())
                        && ["desktop", "documents"].contains(components[2].lowercased()))
                projectIdx = isAnchored ? (idx + 1) : nil
            } else if compLower == "src" {
                // Treat `src` as a dev root when anchored under /Users/<user>/src, /home/<user>/src, /Volumes/<vol>/src, /opt/src, or /src
                // so `<repo>/src/<subdir>` inside a custom repo doesn't misattribute to `<subdir>`.
                let isAnchored = (idx == 0)
                    || (idx == 1 && components[0].lowercased() == "opt")
                    || (idx == 2 && ["users", "home", "volumes"].contains(components[0].lowercased()))
                projectIdx = isAnchored ? (idx + 1) : nil
            } else {
                projectIdx = nil
            }

            guard let pIdx = projectIdx else { continue }
            guard pIdx < components.count else { return "general" }

            var candidate = components[pIdx]
            if archiveFolderNames.contains(candidate.lowercased()) {
                if pIdx + 1 < components.count {
                    candidate = components[pIdx + 1]
                } else {
                    return "general"
                }
            }
            return normalize(candidate)
        }
        return nil
    }

    private static func resolveGitRootProject(for path: String, stopAtTempRoot: Bool) -> String? {
        var st = stat()
        var startDir = path
        if stat(path, &st) == 0 && (st.st_mode & S_IFMT) != S_IFDIR {
            startDir = URL(fileURLWithPath: path).deletingLastPathComponent().standardizedFileURL.path
        }

        let cacheKey = "\(stopAtTempRoot ? "T:" : "N:")\(startDir)"
        if let cached = gitRootCache.withLock({ $0[cacheKey] }) {
            return cached
        }

        let resolved = walkForGitRootProject(startingAt: startDir, stopAtTempRoot: stopAtTempRoot)
        gitRootCache.withLock { cache in
            if cache.count >= 4096 {
                cache.removeAll(keepingCapacity: true)
            }
            cache[cacheKey] = resolved
        }
        return resolved
    }

    private static func walkForGitRootProject(startingAt startDir: String, stopAtTempRoot: Bool) -> String? {
        var realHome = RealHomeResolver.homeDirectory.standardizedFileURL.path
        while realHome.count > 1 && realHome.hasSuffix("/") { realHome.removeLast() }
        var envHome = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        while envHome.count > 1 && envHome.hasSuffix("/") { envHome.removeLast() }
        var tempRoot = FileManager.default.temporaryDirectory.standardizedFileURL.path
        while tempRoot.count > 1 && tempRoot.hasSuffix("/") { tempRoot.removeLast() }
        let privateTempRoot = tempRoot.hasPrefix("/private") ? tempRoot : "/private" + tempRoot

        var current = startDir
        for _ in 0...10 {
            if current.isEmpty || current == "/" || current == realHome || current == envHome {
                break
            }
            let lower = current.lowercased()
            if lower == "/users" || lower == "/home" || lower == "/volumes"
                || lower == "/tmp" || lower == "/private/tmp"
                || lower == "/var/tmp" || lower == "/private/var/tmp"
                || lower == "/var/folders" || lower == "/private/var/folders" {
                break
            }
            if stopAtTempRoot {
                if current == tempRoot || current == privateTempRoot {
                    break
                }
                let comps = URL(fileURLWithPath: current).pathComponents.filter { $0 != "/" }
                if comps.last == "T" && (lower.hasPrefix("/var/folders/") || lower.hasPrefix("/private/var/folders/")) {
                    break
                }
            } else {
                let comps = URL(fileURLWithPath: current).pathComponents.filter { $0 != "/" }
                if comps.count == 2 && (comps[0].lowercased() == "users" || comps[0].lowercased() == "home") {
                    break
                }
            }

            let dotGitPath = (current as NSString).appendingPathComponent(".git")
            var st = stat()
            if stat(dotGitPath, &st) == 0 {
                let fileType = st.st_mode & S_IFMT
                if fileType == S_IFDIR {
                    let name = normalize(URL(fileURLWithPath: current).lastPathComponent)
                    return name == "general" ? nil : name
                }
                if fileType == S_IFREG {
                    if let worktreeMain = parseGitWorktreeMainProject(dotGitFile: dotGitPath, parentDir: current) {
                        return worktreeMain
                    }
                    let name = normalize(URL(fileURLWithPath: current).lastPathComponent)
                    return name == "general" ? nil : name
                }
            }

            let parent = URL(fileURLWithPath: current).deletingLastPathComponent().standardizedFileURL.path
            if parent == current { break }
            current = parent
        }
        return nil
    }

    private static func parseGitWorktreeMainProject(dotGitFile: String, parentDir: String) -> String? {
        var st = stat()
        guard stat(dotGitFile, &st) == 0, st.st_size > 0, st.st_size <= 65_536 else { return nil }
        guard let content = try? String(contentsOfFile: dotGitFile, encoding: .utf8) else { return nil }

        for rawLine in content.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard trimmed.lowercased().hasPrefix("gitdir:") else { continue }
            let target = String(trimmed.dropFirst("gitdir:".count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !target.isEmpty else { return nil }

            let resolvedGitDir: String
            if target.hasPrefix("/") {
                resolvedGitDir = URL(fileURLWithPath: target).standardizedFileURL.path
            } else {
                resolvedGitDir = URL(
                    fileURLWithPath: target,
                    relativeTo: URL(fileURLWithPath: parentDir, isDirectory: true)
                ).standardizedFileURL.path
            }

            if let range = resolvedGitDir.range(of: "/.git/worktrees/") {
                let mainRepoPath = String(resolvedGitDir[..<range.lowerBound])
                let mainName = normalize(URL(fileURLWithPath: mainRepoPath).lastPathComponent)
                return mainName == "general" ? nil : mainName
            }
            return nil
        }
        return nil
    }

    private static func loadKnownDirsSnapshot() -> KnownDirsSnapshot {
        let now = Date().timeIntervalSinceReferenceDate
        let cached = knownDirsCache.withLock { $0 }
        if cached.loadedAt > 0 && (now - cached.loadedAt) < 60 {
            return cached
        }

        let fm = FileManager.default
        let home = RealHomeResolver.homeDirectory
        var devDirs: [String: String] = [:]
        var homeDirs: [String: String] = [:]

        let devURL = home.appendingPathComponent("Developer", isDirectory: true)
        if let entries = try? fm.contentsOfDirectory(
            at: devURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for entry in entries {
                let name = entry.lastPathComponent
                if archiveFolderNames.contains(name.lowercased()) || name.hasPrefix("_") { continue }
                let slug = normalize(name)
                if slug != "general" {
                    devDirs[slug] = name
                }
            }
        }

        let ignoredHomeDirs: Set<String> = [
            "library", "applications", "desktop", "documents", "downloads",
            "movies", "music", "pictures", "public", "developer", "antigravityprofiles"
        ]
        if let entries = try? fm.contentsOfDirectory(
            at: home,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for entry in entries {
                let name = entry.lastPathComponent
                if ignoredHomeDirs.contains(name.lowercased()) { continue }
                if (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    let slug = normalize(name)
                    if slug != "general" {
                        homeDirs[slug] = name
                    }
                }
            }
        }

        let fresh = KnownDirsSnapshot(loadedAt: now, devDirs: devDirs, homeDirs: homeDirs)
        knownDirsCache.withLock { $0 = fresh }
        return fresh
    }

    private static func matchExistingDevDir(forSlug slug: String) -> String? {
        let snap = loadKnownDirsSnapshot()
        if snap.devDirs[slug] != nil {
            return slug
        }
        let fm = FileManager.default
        let devRoot = RealHomeResolver.homeDirectory.appendingPathComponent("Developer", isDirectory: true)
        // Check longest matching ~/Developer/<dir> prefix whose remaining segment actually exists as a subdirectory
        let sortedKeys = snap.devDirs.keys.sorted { $0.count > $1.count }
        for dirSlug in sortedKeys {
            guard slug.hasPrefix(dirSlug + "-"), let actualName = snap.devDirs[dirSlug] else { continue }
            let remainder = String(slug.dropFirst(dirSlug.count + 1))
            let parentURL = devRoot.appendingPathComponent(actualName, isDirectory: true)
            if fm.fileExists(atPath: parentURL.appendingPathComponent(remainder).path) {
                return dirSlug
            }
            if let firstSeg = remainder.split(separator: "-").first,
               fm.fileExists(atPath: parentURL.appendingPathComponent(String(firstSeg)).path) {
                return dirSlug
            }
        }
        return nil
    }

    private static func matchExistingDevOrHomeDir(forSlug slug: String) -> String? {
        let snap = loadKnownDirsSnapshot()
        if snap.devDirs[slug] != nil || snap.homeDirs[slug] != nil {
            return slug
        }
        if let devMatch = matchExistingDevDir(forSlug: slug) {
            return devMatch
        }
        let fm = FileManager.default
        let home = RealHomeResolver.homeDirectory
        let sortedHome = snap.homeDirs.keys.sorted { $0.count > $1.count }
        for dirSlug in sortedHome {
            guard slug.hasPrefix(dirSlug + "-"), let actualName = snap.homeDirs[dirSlug] else { continue }
            let remainder = String(slug.dropFirst(dirSlug.count + 1))
            let parentURL = home.appendingPathComponent(actualName, isDirectory: true)
            if fm.fileExists(atPath: parentURL.appendingPathComponent(remainder).path) {
                return dirSlug
            }
        }
        return nil
    }
}

/// Safe 3-branch read-only SQLite opener (never writes or creates -wal/-shm next to foreign DBs).
public enum SafeReadOnlySQLite {
    public static func withConnection<T>(to dbPath: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        let fm = FileManager.default
        let shmExists = fm.fileExists(atPath: dbPath + "-shm")
        let walPath = dbPath + "-wal"
        let walSize = (try? fm.attributesOfItem(atPath: walPath)[.size] as? Int64) ?? 0

        var tempDir: URL?
        defer {
            if let tempDir { try? fm.removeItem(at: tempDir) }
        }

        let isTempCopy: Bool
        let uri: String

        if shmExists {
            // Active WAL: read directly in read-only mode
            isTempCopy = false
            uri = "file:\(percentEncodePath(dbPath))?mode=ro"
        } else if walSize == 0 {
            // Clean cold DB: immutable read-only (<1 ms, zero lock/copy)
            isTempCopy = false
            uri = "file:\(percentEncodePath(dbPath))?mode=ro&immutable=1"
        } else {
            // Orphan non-empty -wal without -shm: read via short-lived isolated temp copy.
            // Open temp copy RW (no ?mode=ro) so SQLite can recover WAL frames safely without touching the original DB.
            let tmp = fm.temporaryDirectory.appendingPathComponent("milkit-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(
                at: tmp,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            tempDir = tmp
            let dstDB = tmp.appendingPathComponent("db.sqlite")
            try fm.copyItem(atPath: dbPath, toPath: dstDB.path)
            if fm.fileExists(atPath: walPath) {
                try fm.copyItem(atPath: walPath, toPath: dstDB.path + "-wal")
            } else {
                // WAL vanished mid-copy (likely checkpointed); re-copy post-checkpoint main DB so no frames are missed.
                try fm.removeItem(at: dstDB)
                try fm.copyItem(atPath: dbPath, toPath: dstDB.path)
            }
            isTempCopy = true
            uri = "file:\(percentEncodePath(dstDB.path))"
        }

        let openFlags: Int32 = isTempCopy
            ? (SQLITE_OPEN_READWRITE | SQLITE_OPEN_URI)
            : (SQLITE_OPEN_READONLY | SQLITE_OPEN_URI)

        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(uri, &handle, openFlags, nil)
        guard rc == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw NSError(domain: "SafeReadOnlySQLite", code: Int(rc))
        }
        defer { sqlite3_close(handle) }
        sqlite3_busy_timeout(handle, 500)
        return try body(handle)
    }

    private static func percentEncodePath(_ path: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "?#")
        return path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path
    }
}

public enum LocalDateFormatting {
    public static func dayAndHour(from date: Date) -> (day: String, hour: Int) {
        let rawInterval = date.timeIntervalSince1970
        let safeInterval = rawInterval.isFinite ? min(max(rawInterval, -62_135_596_800), 253_402_300_799) : 0
        var t = time_t(safeInterval)
        var local = tm()
        localtime_r(&t, &local)
        let y = max(0, Int(local.tm_year) + 1900)
        let m = Int(local.tm_mon) + 1
        let d = Int(local.tm_mday)
        let h = Int(local.tm_hour)
        // Fast ASCII YYYY-MM-DD (4-digit zero-padded year) without String(format:) overhead
        let yStr = y < 10 ? "000\(y)" : (y < 100 ? "00\(y)" : (y < 1000 ? "0\(y)" : "\(y)"))
        let dayStr = "\(yStr)-\(m < 10 ? "0" : "")\(m)-\(d < 10 ? "0" : "")\(d)"
        return (dayStr, h)
    }

    private static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2:
            let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
            return isLeap ? 29 : 28
        default: return 0
        }
    }

    /// Zero-allocation fast ISO-8601 parser (`YYYY-MM-DDTHH:MM:SS[.fff](Z|±HH:MM|±HHMM)`), ~10,000x faster than allocating `ISO8601DateFormatter`.
    public static func parseISO8601(_ str: String) -> Date? {
        let bytes = Array(str.utf8)
        guard bytes.count >= 20,
              bytes[4] == 0x2D, bytes[7] == 0x2D,
              (bytes[10] == 0x54 || bytes[10] == 0x20),
              bytes[13] == 0x3A, bytes[16] == 0x3A else {
            return fallbackParseISO8601(str)
        }

        @inline(__always)
        func digits(_ start: Int, _ len: Int) -> Int? {
            var v = 0
            for i in start..<(start + len) {
                let c = bytes[i]
                guard c >= 0x30 && c <= 0x39 else { return nil }
                v = v * 10 + Int(c - 0x30)
            }
            return v
        }

        guard let year = digits(0, 4),
              let month = digits(5, 2),
              let day = digits(8, 2),
              let hour = digits(11, 2),
              let minute = digits(14, 2),
              let second = digits(17, 2) else {
            return fallbackParseISO8601(str)
        }

        guard (1970...2100).contains(year),
              (1...12).contains(month),
              (1...daysInMonth(year: year, month: month)).contains(day),
              (0...23).contains(hour),
              (0...59).contains(minute),
              (0...60).contains(second) else {
            return nil
        }

        var idx = 19
        var fracSeconds = 0.0
        if idx < bytes.count && bytes[idx] == 0x2E { // '.'
            idx += 1
            let fracStart = idx
            var scale = 0.1
            while idx < bytes.count && bytes[idx] >= 0x30 && bytes[idx] <= 0x39 {
                fracSeconds += Double(bytes[idx] - 0x30) * scale
                scale *= 0.1
                idx += 1
            }
            guard idx > fracStart else { return nil }
        }

        // Require an explicit timezone indicator consuming all remaining bytes
        guard idx < bytes.count else {
            return fallbackParseISO8601(str)
        }

        var tzOffsetSeconds = 0
        let tz = bytes[idx]
        if tz == 0x5A || tz == 0x7A { // 'Z' or 'z'
            guard idx + 1 == bytes.count else { return nil }
            tzOffsetSeconds = 0
        } else if (tz == 0x2B || tz == 0x2D), idx + 5 <= bytes.count { // '+' or '-'
            let sign = (tz == 0x2B) ? 1 : -1
            guard let tzH = digits(idx + 1, 2) else {
                return fallbackParseISO8601(str)
            }
            let minStart = (bytes[idx + 3] == 0x3A) ? idx + 4 : idx + 3
            guard minStart + 2 == bytes.count, let tzM = digits(minStart, 2) else {
                return fallbackParseISO8601(str)
            }
            guard tzH <= 23, tzM <= 59 else { return nil }
            tzOffsetSeconds = sign * (tzH * 3600 + tzM * 60)
        } else {
            return fallbackParseISO8601(str)
        }

        var t = tm()
        t.tm_year = Int32(year - 1900)
        t.tm_mon = Int32(month - 1)
        t.tm_mday = Int32(day)
        t.tm_hour = Int32(hour)
        t.tm_min = Int32(minute)
        t.tm_sec = Int32(second)
        let utcSec = timegm(&t)
        guard utcSec != -1 else { return nil }
        return Date(timeIntervalSince1970: Double(utcSec - tzOffsetSeconds) + fracSeconds)
    }

    private static func fallbackParseISO8601(_ str: String) -> Date? {
        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = isoFrac.date(from: str) { return d }
        let isoBasic = ISO8601DateFormatter()
        isoBasic.formatOptions = [.withInternetDateTime]
        return isoBasic.date(from: str)
    }
}

/// Reads `conversation_summaries.db` across all Antigravity profiles to map conversation UUID -> project name.
public enum AntigravityProjectMapLoader {
    private static let antigravitySubdirs = ["antigravity", "antigravity-ide", "antigravity-cli"]

    /// Returns all existing `conversation_summaries.db` paths across profiled and default Antigravity directories.
    public static func summaryPaths(home: URL) -> [String] {
        let fm = FileManager.default
        var paths: [String] = []

        let profilesRoot = home.appendingPathComponent("AntigravityProfiles", isDirectory: true)
        if let profiles = try? fm.contentsOfDirectory(at: profilesRoot, includingPropertiesForKeys: nil) {
            for p in profiles.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
            where p.lastPathComponent.hasPrefix("Profile") {
                for sub in antigravitySubdirs {
                    let cand = p.appendingPathComponent("home/.gemini/\(sub)/conversation_summaries.db").path
                    if fm.fileExists(atPath: cand) { paths.append(cand) }
                }
            }
        }
        for sub in antigravitySubdirs {
            let cand = home.appendingPathComponent(".gemini/\(sub)/conversation_summaries.db").path
            if fm.fileExists(atPath: cand) { paths.append(cand) }
        }
        return paths
    }

    public static func loadMap(home: URL) -> [String: String] {
        let geminiProjectsByPath = loadGeminiProjectsMap(home: home)

        var directMap: [String: String] = [:]
        var projectIdToProject: [String: String] = [:]
        var convToProjectId: [String: String] = [:]
        var parentMap: [String: String] = [:]
        var allConvIds = Set<String>()

        for path in summaryPaths(home: home) {
            try? SafeReadOnlySQLite.withConnection(to: path) { db in
                // 1. Primary query with parent_conversation_id & project_id; graceful fallback for older schemas.
                var stmt: OpaquePointer?
                let extendedSQL = "SELECT conversation_id, workspace_uris, parent_conversation_id, project_id FROM conversation_summaries"
                let legacySQL = "SELECT conversation_id, workspace_uris FROM conversation_summaries"
                let hasExtended: Bool
                if sqlite3_prepare_v2(db, extendedSQL, -1, &stmt, nil) == SQLITE_OK {
                    hasExtended = true
                } else if sqlite3_prepare_v2(db, legacySQL, -1, &stmt, nil) == SQLITE_OK {
                    hasExtended = false
                } else {
                    hasExtended = false
                    stmt = nil
                }

                if let s = stmt {
                    defer { sqlite3_finalize(s) }
                    while sqlite3_step(s) == SQLITE_ROW {
                        guard let cId = sqlite3_column_text(s, 0) else { continue }
                        let convId = String(cString: cId).trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !convId.isEmpty else { continue }
                        allConvIds.insert(convId)

                        let uriJson = sqlite3_column_text(s, 1).map { String(cString: $0) } ?? ""
                        let parentId = hasExtended
                            ? (sqlite3_column_text(s, 2).map { String(cString: $0) } ?? "")
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                            : ""
                        let projectId = hasExtended
                            ? (sqlite3_column_text(s, 3).map { String(cString: $0) } ?? "")
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                            : ""

                        let isValidProjectId = !projectId.isEmpty && !projectId.lowercased().hasPrefix("outside-")
                        if isValidProjectId {
                            convToProjectId[convId] = projectId
                        }
                        if !parentId.isEmpty && parentId != convId {
                            parentMap[convId] = parentId
                        } else if let worktreeParent = extractWorktreeParentConversationId(from: uriJson),
                                  worktreeParent != convId {
                            parentMap[convId] = worktreeParent
                        }

                        if let proj = resolveProjectFromWorkspaceURIs(uriJson, geminiProjectsByPath: geminiProjectsByPath),
                           proj != "general" {
                            directMap[convId] = proj
                            if isValidProjectId {
                                projectIdToProject[projectId] = proj
                            }
                        }
                    }
                }

                // 2. Also query conversation_parents table if present
                var pStmt: OpaquePointer?
                let parentSQL = "SELECT conversation_id, parent_id FROM conversation_parents"
                if sqlite3_prepare_v2(db, parentSQL, -1, &pStmt, nil) == SQLITE_OK, let ps = pStmt {
                    defer { sqlite3_finalize(ps) }
                    while sqlite3_step(ps) == SQLITE_ROW {
                        guard let cId = sqlite3_column_text(ps, 0),
                              let cParent = sqlite3_column_text(ps, 1) else { continue }
                        let convId = String(cString: cId).trimmingCharacters(in: .whitespacesAndNewlines)
                        let parentId = String(cString: cParent).trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !convId.isEmpty, !parentId.isEmpty, parentId != convId else { continue }
                        allConvIds.insert(convId)
                        if parentMap[convId] == nil {
                            parentMap[convId] = parentId
                        }
                    }
                }
            }
        }

        // 3. Multi-hop parent & projectId resolution (cycle-guarded, max depth 16)
        var resolved = directMap
        for convId in allConvIds where resolved[convId] == nil {
            var current = convId
            var visited: Set<String> = [convId]
            var inherited: String?

            for _ in 0..<16 {
                guard let parent = parentMap[current], !visited.contains(parent) else { break }
                visited.insert(parent)
                if let proj = resolved[parent] ?? directMap[parent] {
                    inherited = proj
                    break
                }
                if let pid = convToProjectId[parent], let proj = projectIdToProject[pid] {
                    inherited = proj
                    break
                }
                current = parent
            }

            if inherited == nil,
               let pid = convToProjectId[convId],
               let proj = projectIdToProject[pid] {
                inherited = proj
            }

            if let inherited, inherited != "general" {
                resolved[convId] = inherited
            }
        }

        return resolved
    }

    private static func extractWorktreeParentConversationId(from rawJSON: String) -> String? {
        guard rawJSON.contains("/worktrees/"),
              let data = rawJSON.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [String] else {
            return nil
        }
        for uri in arr {
            let comps = uri.split(separator: "/")
            if let wtIdx = comps.firstIndex(where: { $0.lowercased() == "worktrees" }),
               wtIdx + 1 < comps.count {
                let candidate = String(comps[wtIdx + 1])
                if candidate.count >= 32 && candidate.contains("-") {
                    return candidate
                }
            }
        }
        return nil
    }

    private static func resolveProjectFromWorkspaceURIs(
        _ rawJSON: String,
        geminiProjectsByPath: [String: String]
    ) -> String? {
        guard !rawJSON.isEmpty,
              let data = rawJSON.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [String],
              !arr.isEmpty else {
            return nil
        }

        if !geminiProjectsByPath.isEmpty {
            for rawURI in arr {
                guard let rawPath = ProjectNormalizer.extractPath(fromWorkspaceURI: rawURI) else { continue }
                let expanded: String
                if rawPath == "~" {
                    expanded = RealHomeResolver.homeDirectory.path
                } else if rawPath.hasPrefix("~/") {
                    expanded = RealHomeResolver.homeDirectory.path + String(rawPath.dropFirst(1))
                } else {
                    expanded = rawPath
                }
                var std = URL(fileURLWithPath: expanded).standardizedFileURL.path
                while std.count > 1 && std.hasSuffix("/") { std.removeLast() }
                if let mapped = geminiProjectsByPath[std], mapped != "general" {
                    return mapped
                }
            }
        }

        return ProjectNormalizer.fromWorkspaceURIJSON(rawJSON)
    }

    private static func loadGeminiProjectsMap(home: URL) -> [String: String] {
        var result: [String: String] = [:]
        let fm = FileManager.default
        var jsonPaths: [URL] = [home.appendingPathComponent(".gemini/projects.json")]

        let profilesRoot = home.appendingPathComponent("AntigravityProfiles", isDirectory: true)
        if let profiles = try? fm.contentsOfDirectory(at: profilesRoot, includingPropertiesForKeys: nil) {
            for p in profiles where p.lastPathComponent.hasPrefix("Profile") {
                jsonPaths.append(p.appendingPathComponent("home/.gemini/projects.json"))
            }
        }

        for url in jsonPaths {
            guard let data = try? Data(contentsOf: url),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let projects = obj["projects"] as? [String: String] else {
                continue
            }
            for (rawPath, rawName) in projects {
                var std = URL(fileURLWithPath: rawPath).standardizedFileURL.path
                while std.count > 1 && std.hasSuffix("/") { std.removeLast() }
                let normalized = ProjectNormalizer.normalize(rawName)
                if normalized != "general" {
                    result[std] = normalized
                }
            }
        }
        return result
    }
}

/// Incremental streaming byte-offset parser for Claude Code `~/.claude/projects/**/*.jsonl`.
/// Uses C `getline` + `memmem` raw byte pre-filter + pure-Swift `JSONDecoder` for ~2 MB peak RAM
/// even on 80+ MB session files containing base64 tool outputs.
public enum ClaudeJSONLParser {
    private struct ClaudeLineDTO: Decodable {
        struct MessageDTO: Decodable {
            struct UsageDTO: Decodable {
                struct CacheCreationDTO: Decodable {
                    let ephemeral_5m_input_tokens: Int64?
                    let ephemeral_1h_input_tokens: Int64?
                }
                let input_tokens: Int64?
                let output_tokens: Int64?
                let cache_read_input_tokens: Int64?
                let cache_creation_input_tokens: Int64?
                let cache_creation: CacheCreationDTO?
            }
            let id: String?
            let model: String?
            let usage: UsageDTO?
        }
        let type: String?
        let requestId: String?
        let sessionId: String?
        let cwd: String?
        let timestamp: String?
        let isApiErrorMessage: Bool?
        let message: MessageDTO?
    }

    private struct CachedProjectState: Sendable {
        let inode: Int64
        let byteOffset: Int64
        let pinnedProject: String?
    }

    private static let projectCache = OSAllocatedUnfairLock<[String: CachedProjectState]>(initialState: [:])
    private static let headProjectScanLimit: Int64 = 64 * 1024

    private static let needleUsage: [UInt8] = Array("\"usage\"".utf8)
    private static let needleAssistant: [UInt8] = Array("\"assistant\"".utf8)

    @inline(__always)
    private static func safeMtimeNs(_ ts: timespec) -> Int64 {
        let (secNs, overflow1) = Int64(ts.tv_sec).multipliedReportingOverflow(by: 1_000_000_000)
        if overflow1 { return ts.tv_sec >= 0 ? Int64.max : Int64.min }
        let (total, overflow2) = secNs.addingReportingOverflow(Int64(ts.tv_nsec))
        return overflow2 ? (secNs >= 0 ? Int64.max : Int64.min) : total
    }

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
                return nil // Unchanged
            }
            if cur.inode == inode && cur.byteOffset <= fileSize {
                startOffset = cur.byteOffset
            }
        }

        guard let fp = fopen(path, "rb") else { return nil }
        defer { fclose(fp) }

        let (projectDirName, fallbackSessionStem) = resolveClaudeFolderAndSession(for: fileURL)
        let folderProject = projectDirName.map(ProjectNormalizer.fromClaudeFolderName) ?? "general"
        let decoder = JSONDecoder()

        var pinnedSessionProject: String?
        if startOffset > 0 {
            if let cached = projectCache.withLock({ $0[path] }),
               cached.inode == inode,
               cached.byteOffset <= startOffset {
                pinnedSessionProject = cached.pinnedProject
            } else {
                pinnedSessionProject = recoverPinnedProjectFromHead(
                    fp: fp,
                    limit: min(startOffset, headProjectScanLimit),
                    decoder: decoder
                )
            }
            guard fseeko(fp, off_t(startOffset), SEEK_SET) == 0 else { return nil }
        }
        var records: [UsageRecord] = []
        var consumedOffset = startOffset
        var lineBuf: UnsafeMutablePointer<CChar>?
        var lineCap: Int = 0
        defer {
            if let lineBuf { free(lineBuf) }
        }

        while true {
            let readLen = getline(&lineBuf, &lineCap, fp)
            if readLen <= 0 { break }
            guard let buf = lineBuf else { break }

            let endsWithNewline = (buf[readLen - 1] == 0x0A)
            if !endsWithNewline {
                // EOF without trailing '\n': parse if valid complete JSON; hold back only incomplete/truncated lines mid-write.
                let probeData = Data(bytesNoCopy: buf, count: readLen, deallocator: .none)
                let isValidJSON = (try? JSONSerialization.jsonObject(with: probeData)) != nil
                if !isValidJSON {
                    break
                }
            }
            consumedOffset += Int64(readLen)

            // Ultra-fast C memmem byte scan: skips >90% of JSONL volume (user prompts, base64 images, tool results)
            let hasUsage = needleUsage.withUnsafeBytes { nPtr in
                memmem(buf, readLen, nPtr.baseAddress, nPtr.count) != nil
            }
            guard hasUsage else { continue }

            let hasAssistant = needleAssistant.withUnsafeBytes { nPtr in
                memmem(buf, readLen, nPtr.baseAddress, nPtr.count) != nil
            }
            guard hasAssistant else { continue }

            let lineData = Data(bytesNoCopy: buf, count: readLen, deallocator: .none)
            guard let dto = try? decoder.decode(ClaudeLineDTO.self, from: lineData),
                  dto.type == "assistant",
                  let msg = dto.message,
                  let usage = msg.usage else { continue }

            let inTok = max(0, usage.input_tokens ?? 0)
            let outTok = max(0, usage.output_tokens ?? 0)
            let crTok = max(0, usage.cache_read_input_tokens ?? 0)
            let rawCC = max(0, usage.cache_creation_input_tokens ?? 0)
            let cc1h = max(0, usage.cache_creation?.ephemeral_1h_input_tokens ?? 0)
            let explicit5m = max(0, usage.cache_creation?.ephemeral_5m_input_tokens ?? 0)
            let cc5m = max(explicit5m, max(0, rawCC - cc1h))
            let ccTotal = max(rawCC, cc5m + cc1h)
            guard inTok > 0 || outTok > 0 || crTok > 0 || ccTotal > 0 else { continue }

            let msgId = msg.id ?? ""
            let reqId = dto.requestId ?? ""
            let tsStr = dto.timestamp ?? ""
            let ts = (!tsStr.isEmpty ? LocalDateFormatting.parseISO8601(tsStr) : nil) ?? mtime
            let (day, hour) = LocalDateFormatting.dayAndHour(from: ts)

            let resolvedSession = (dto.sessionId?.isEmpty == false) ? dto.sessionId! : fallbackSessionStem

            // Prefer consistent session-level project pinning; fall back to folderProject when cwd is noise/temp/home.
            let resolvedProject: String
            if let cwd = dto.cwd,
               let cwdProj = ProjectNormalizer.fromDirectoryPath(cwd),
               cwdProj != "general" {
                if pinnedSessionProject == nil {
                    pinnedSessionProject = cwdProj
                }
                resolvedProject = pinnedSessionProject ?? cwdProj
            } else {
                resolvedProject = pinnedSessionProject ?? folderProject
            }

            let dedupeKey: String
            if !msgId.isEmpty || !reqId.isEmpty {
                dedupeKey = "cc:\(msgId):\(reqId)"
            } else {
                dedupeKey = "cc:\(resolvedSession):\(tsStr):\(inTok):\(outTok)"
            }

            // Never fabricate a paid model for synthetic error / missing-model records
            let rawModel: String
            if dto.isApiErrorMessage == true {
                rawModel = "<synthetic>"
            } else if let m = msg.model?.trimmingCharacters(in: .whitespacesAndNewlines), !m.isEmpty {
                rawModel = m
            } else {
                rawModel = "<synthetic>"
            }

            let pricing = PricingCatalog.pricing(for: rawModel)
            let (cost, saved) = pricing.computeCost(
                input: inTok,
                output: outTok,
                cacheRead: crTok,
                cacheCreate: cc5m,
                cacheCreate1h: cc1h
            )

            records.append(UsageRecord(
                dedupeKey: dedupeKey,
                day: day,
                hour: hour,
                provider: ProviderKind.claude.rawValue,
                source: "claude-code",
                model: pricing.canonicalName,
                project: resolvedProject,
                sessionId: "cc:\(resolvedSession)",
                inputTokens: inTok,
                outputTokens: outTok,
                cacheReadTokens: crTok,
                cacheCreateTokens: ccTotal,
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

        let cachedState = CachedProjectState(
            inode: inode,
            byteOffset: consumedOffset,
            pinnedProject: pinnedSessionProject
        )
        projectCache.withLock { cache in
            if cache.count >= 512 {
                cache.removeAll(keepingCapacity: true)
            }
            cache[path] = cachedState
        }

        return (records, newCursor)
    }

    private static func recoverPinnedProjectFromHead(
        fp: UnsafeMutablePointer<FILE>,
        limit: Int64,
        decoder: JSONDecoder
    ) -> String? {
        guard limit > 0, fseeko(fp, 0, SEEK_SET) == 0 else { return nil }
        var buf: UnsafeMutablePointer<CChar>?
        var cap: Int = 0
        defer { if let buf { free(buf) } }

        var pos: Int64 = 0
        while pos < limit {
            let len = getline(&buf, &cap, fp)
            if len <= 0 { break }
            pos += Int64(len)
            guard let ptr = buf else { break }
            let hasUsage = needleUsage.withUnsafeBytes { memmem(ptr, len, $0.baseAddress, $0.count) != nil }
            guard hasUsage else { continue }
            let hasAssistant = needleAssistant.withUnsafeBytes { memmem(ptr, len, $0.baseAddress, $0.count) != nil }
            guard hasAssistant else { continue }
            let data = Data(bytesNoCopy: ptr, count: len, deallocator: .none)
            guard let dto = try? decoder.decode(ClaudeLineDTO.self, from: data),
                  dto.type == "assistant",
                  dto.message?.usage != nil,
                  let cwd = dto.cwd,
                  let proj = ProjectNormalizer.fromDirectoryPath(cwd),
                  proj != "general" else { continue }
            return proj
        }
        return nil
    }

    /// Walks up parent directories until finding the folder whose parent is literally `"projects"`
    /// (`~/.claude/projects/<encoded-project>/...`), ensuring `"subagents"` or session UUIDs
    /// never become `projectDirName`.
    private static func resolveClaudeFolderAndSession(for fileURL: URL) -> (projectDirName: String?, sessionStem: String) {
        let immediateParent = fileURL.deletingLastPathComponent()
        let fileStem = fileURL.deletingPathExtension().lastPathComponent

        // Primary: walk up to find directory whose parent is literally "projects"
        var current = immediateParent
        var childBelowCurrent: URL?
        for _ in 0..<8 {
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            if parent.lastPathComponent == "projects" {
                let candidate = current.lastPathComponent
                let sessionStem = childBelowCurrent?.lastPathComponent ?? fileStem
                if isInvalidProjectDirCandidate(candidate) {
                    return (nil, sessionStem)
                }
                return (candidate, sessionStem)
            }
            childBelowCurrent = current
            current = parent
        }

        // Fallback (e.g. unit test paths without an ancestor named "projects")
        var fallbackDir = immediateParent
        var fallbackSession = fileStem
        if fallbackDir.lastPathComponent.lowercased() == "subagents" {
            let sessionDir = fallbackDir.deletingLastPathComponent()
            fallbackSession = sessionDir.lastPathComponent
            fallbackDir = sessionDir.deletingLastPathComponent()
        }

        for _ in 0..<4 {
            let candidate = fallbackDir.lastPathComponent
            if candidate.isEmpty || candidate == "/" {
                return (nil, fallbackSession)
            }
            if !isInvalidProjectDirCandidate(candidate) {
                return (candidate, fallbackSession)
            }
            let parent = fallbackDir.deletingLastPathComponent()
            if parent.path == fallbackDir.path { break }
            fallbackDir = parent
        }

        return (nil, fallbackSession)
    }

    private static func isInvalidProjectDirCandidate(_ name: String) -> Bool {
        let lower = name.lowercased()
        if lower == "subagents" || lower == "tmp" || lower == "temp" || lower == "t" {
            return true
        }
        return UUID(uuidString: name) != nil
    }
}

/// Incremental read-only parser for Antigravity `conversations/*.db`.
public enum AntigravityDBParser {
    @inline(__always)
    private static func safeMtimeNs(_ ts: timespec) -> Int64 {
        let (secNs, overflow1) = Int64(ts.tv_sec).multipliedReportingOverflow(by: 1_000_000_000)
        if overflow1 { return ts.tv_sec >= 0 ? Int64.max : Int64.min }
        let (total, overflow2) = secNs.addingReportingOverflow(Int64(ts.tv_nsec))
        return overflow2 ? (secNs >= 0 ? Int64.max : Int64.min) : total
    }

    private static func isMissingTableError(db: OpaquePointer, rc: Int32) -> Bool {
        guard rc == SQLITE_ERROR, let cMsg = sqlite3_errmsg(db) else { return false }
        let msg = String(cString: cMsg).lowercased()
        return msg.contains("no such table") || msg.contains("no such column")
    }

    public static func parseIncremental(
        dbURL: URL,
        sourceName: String,
        projectMap: [String: String],
        existingCursor: FileCursor?
    ) -> (records: [UsageRecord], cursor: FileCursor)? {
        let path = dbURL.path
        var dbSt = stat()
        guard stat(path, &dbSt) == 0 else { return nil }
        let inode = Int64(dbSt.st_ino)
        let dbMtimeNs = safeMtimeNs(dbSt.st_mtimespec)
        var walSt = stat()
        let walMtimeNs: Int64 = (stat(path + "-wal", &walSt) == 0)
            ? safeMtimeNs(walSt.st_mtimespec)
            : dbMtimeNs
        let mtimeNs = max(dbMtimeNs, walMtimeNs)
        let effectiveMtime = Date(timeIntervalSince1970: Double(mtimeNs) / 1_000_000_000.0)

        let lastStep = (existingCursor?.inode == inode) ? (existingCursor?.lastStepIdx ?? -1) : -1
        let lastGen = (existingCursor?.inode == inode) ? (existingCursor?.lastGenIdx ?? -1) : -1
        if let cur = existingCursor, cur.inode == inode, cur.mtimeNs == mtimeNs {
            return nil // Unchanged
        }

        let convId = dbURL.deletingPathExtension().lastPathComponent
        var resolvedProject = projectMap[convId] ?? "general"
        var records: [UsageRecord] = []
        var maxFinalStep = lastStep
        var maxGenIdx = lastGen

        do {
            try SafeReadOnlySQLite.withConnection(to: path) { db in
                // 1. Scan all gen_metadata rows to rebuild full enumToSlug / responseToSlug model caches
                //    (preventing incremental model-1319 / model-1533 loss), while only emitting usage records for
                //    idx > lastGen (plus re-checking idx == lastGen so streaming token updates to the latest row
                //    are captured monotonically, and never advancing maxGenIdx past trailing empty/in-progress rows).
                var responseToSlug: [String: String] = [:]
                var enumToSlug: [UInt64: String] = [:]
                var genEntries: [(idx: Int64, decoded: AntigravityGenDecoded)] = []
                var genCascadeIds: [String] = []
                var seenCascadeIds = Set<String>()

                var stmt: OpaquePointer?
                let genSQL = "SELECT idx, data FROM gen_metadata ORDER BY idx ASC"
                let genPrepRC = sqlite3_prepare_v2(db, genSQL, -1, &stmt, nil)
                if genPrepRC == SQLITE_OK, let s = stmt {
                    defer { sqlite3_finalize(s) }
                    var stepRC = sqlite3_step(s)
                    while stepRC == SQLITE_ROW {
                        let idx = sqlite3_column_int64(s, 0)
                        if let ptr = sqlite3_column_blob(s, 1) {
                            let len = Int(sqlite3_column_bytes(s, 1))
                            if len > 0 {
                                let blobData = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: ptr), count: len, deallocator: .none)
                                let decoded = AntigravityBlobDecoder.decodeGenMetadata(blobData)
                                if !decoded.modelSlug.isEmpty {
                                    if decoded.modelEnum > 0 { enumToSlug[decoded.modelEnum] = decoded.modelSlug }
                                    if let uEnum = decoded.usage?.modelEnum, uEnum > 0 { enumToSlug[uEnum] = decoded.modelSlug }
                                    if let key = decoded.usage?.stableKey { responseToSlug[key] = decoded.modelSlug }
                                }
                                if resolvedProject == "general" {
                                    if let pid = decoded.parentCascadeId, seenCascadeIds.insert(pid).inserted {
                                        genCascadeIds.append(pid)
                                    }
                                    if let rid = decoded.rootCascadeId, seenCascadeIds.insert(rid).inserted {
                                        genCascadeIds.append(rid)
                                    }
                                }
                                if decoded.usage != nil {
                                    if idx > maxGenIdx { maxGenIdx = idx }
                                    if idx > lastGen || (lastGen >= 0 && idx == lastGen) {
                                        genEntries.append((idx, decoded))
                                    }
                                }
                            }
                        }
                        stepRC = sqlite3_step(s)
                    }
                    guard stepRC == SQLITE_DONE else {
                        throw NSError(domain: "AntigravityDBParser", code: Int(stepRC))
                    }
                } else if !isMissingTableError(db: db, rc: genPrepRC) {
                    throw NSError(domain: "AntigravityDBParser", code: Int(genPrepRC))
                }

                // 1b. Fallback project resolution directly from DB metadata when projectMap[convId] is missing/"general"
                if resolvedProject == "general" {
                    resolvedProject = try resolveFallbackProject(
                        db: db,
                        genCascadeIds: genCascadeIds,
                        projectMap: projectMap
                    ) ?? "general"
                }

                // 2. Read steps (new or still in-progress status < 3) for accurate timestamps + usage.
                //    Advance maxFinalStep across contiguous terminal rows (status >= 3: done/error/cancelled)
                //    without requiring zero-based/gapless indices so sparse or failed steps never freeze the watermark.
                var stepTimestamps: [Int: Date] = [:]
                var seenResponseKeys = Set<String>()
                var canAdvanceWatermark = true
                stmt = nil
                let stepSQL = "SELECT idx, status, metadata FROM steps WHERE (idx > ? OR status < 3) ORDER BY idx ASC"
                let stepPrepRC = sqlite3_prepare_v2(db, stepSQL, -1, &stmt, nil)
                if stepPrepRC == SQLITE_OK, let s = stmt {
                    defer { sqlite3_finalize(s) }
                    sqlite3_bind_int64(s, 1, lastStep)
                    var stepRC = sqlite3_step(s)
                    while stepRC == SQLITE_ROW {
                        let idx = sqlite3_column_int64(s, 0)
                        let status = sqlite3_column_int(s, 1)
                        if idx > lastStep {
                            if canAdvanceWatermark && status >= 3 {
                                maxFinalStep = idx
                            } else {
                                canAdvanceWatermark = false
                            }
                        }

                        if let ptr = sqlite3_column_blob(s, 2) {
                            let len = Int(sqlite3_column_bytes(s, 2))
                            if len > 0 {
                                let blobData = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: ptr), count: len, deallocator: .none)
                                let decoded = AntigravityBlobDecoder.decodeStepMetadata(blobData)
                                if let ts = decoded.timestamp {
                                    stepTimestamps[Int(idx)] = ts
                                }
                                if let u = decoded.usage, u.hasTokens {
                                    let stableKey = u.stableKey ?? "step:\(convId):\(idx)"
                                    seenResponseKeys.insert(stableKey)
                                    let mEnum = u.modelEnum > 0 ? u.modelEnum : decoded.modelEnum
                                    let rawModel = responseToSlug[stableKey]
                                        ?? enumToSlug[mEnum]
                                        ?? PricingCatalog.modelSlug(forEnum: mEnum)
                                    let pricing = PricingCatalog.pricing(for: rawModel)
                                    let (cost, saved) = pricing.computeCost(
                                        input: u.inputTokens,
                                        output: u.outputTokens,
                                        cacheRead: u.cacheReadTokens,
                                        cacheCreate: u.cacheCreateTokens
                                    )
                                    let ts = decoded.timestamp ?? effectiveMtime
                                    let (day, hour) = LocalDateFormatting.dayAndHour(from: ts)

                                    records.append(UsageRecord(
                                        dedupeKey: "agy:\(stableKey)",
                                        day: day,
                                        hour: hour,
                                        provider: ProviderKind.antigravity.rawValue,
                                        source: sourceName,
                                        model: pricing.canonicalName,
                                        project: resolvedProject,
                                        sessionId: "agy:\(convId)",
                                        inputTokens: u.inputTokens,
                                        outputTokens: u.outputTokens,
                                        cacheReadTokens: u.cacheReadTokens,
                                        cacheCreateTokens: u.cacheCreateTokens,
                                        costUSD: cost,
                                        cacheSavedUSD: saved,
                                        isEstimated: pricing.isEstimated
                                    ))
                                }
                            }
                        }
                        stepRC = sqlite3_step(s)
                    }
                    guard stepRC == SQLITE_DONE else {
                        throw NSError(domain: "AntigravityDBParser", code: Int(stepRC))
                    }
                } else if !isMissingTableError(db: db, rc: stepPrepRC) {
                    throw NSError(domain: "AntigravityDBParser", code: Int(stepPrepRC))
                }

                // 3. Emit any new gen_metadata usages not already captured from steps.
                //    Query steps WHERE idx = ? on demand when last_step_index <= lastStep is missing from stepTimestamps.
                var stepLookupStmt: OpaquePointer?
                var preparedStepLookup = false
                defer {
                    if let stepLookupStmt { sqlite3_finalize(stepLookupStmt) }
                }

                for (gIdx, g) in genEntries {
                    guard let u = g.usage, u.hasTokens else { continue }
                    let stableKey = u.stableKey ?? "gen:\(convId):\(gIdx)"
                    if seenResponseKeys.contains(stableKey) { continue }
                    let mEnum = u.modelEnum > 0 ? u.modelEnum : g.modelEnum
                    let rawModel = !g.modelSlug.isEmpty
                        ? g.modelSlug
                        : (responseToSlug[stableKey] ?? enumToSlug[mEnum] ?? PricingCatalog.modelSlug(forEnum: mEnum))
                    let pricing = PricingCatalog.pricing(for: rawModel)
                    let (cost, saved) = pricing.computeCost(
                        input: u.inputTokens,
                        output: u.outputTokens,
                        cacheRead: u.cacheReadTokens,
                        cacheCreate: u.cacheCreateTokens
                    )

                    var stepTs: Date?
                    if let targetIdx = g.lastStepIndex {
                        if let cached = stepTimestamps[targetIdx] {
                            stepTs = cached
                        } else {
                            if !preparedStepLookup {
                                preparedStepLookup = true
                                let lookupRC = sqlite3_prepare_v2(
                                    db,
                                    "SELECT metadata FROM steps WHERE idx = ? AND metadata IS NOT NULL",
                                    -1,
                                    &stepLookupStmt,
                                    nil
                                )
                                if lookupRC != SQLITE_OK && !isMissingTableError(db: db, rc: lookupRC) {
                                    throw NSError(domain: "AntigravityDBParser", code: Int(lookupRC))
                                }
                            }
                            if let lookup = stepLookupStmt {
                                sqlite3_reset(lookup)
                                sqlite3_clear_bindings(lookup)
                                sqlite3_bind_int64(lookup, 1, Int64(targetIdx))
                                let rc = sqlite3_step(lookup)
                                if rc == SQLITE_ROW, let ptr = sqlite3_column_blob(lookup, 0) {
                                    let len = Int(sqlite3_column_bytes(lookup, 0))
                                    if len > 0 {
                                        let blobData = Data(
                                            bytesNoCopy: UnsafeMutableRawPointer(mutating: ptr),
                                            count: len,
                                            deallocator: .none
                                        )
                                        if let fetchedTs = AntigravityBlobDecoder.decodeStepMetadata(blobData).timestamp {
                                            stepTimestamps[targetIdx] = fetchedTs
                                            stepTs = fetchedTs
                                        }
                                    }
                                } else if rc != SQLITE_DONE && rc != SQLITE_ROW {
                                    throw NSError(domain: "AntigravityDBParser", code: Int(rc))
                                }
                            }
                        }
                    }

                    let ts = stepTs ?? effectiveMtime
                    let (day, hour) = LocalDateFormatting.dayAndHour(from: ts)

                    records.append(UsageRecord(
                        dedupeKey: "agy:\(stableKey)",
                        day: day,
                        hour: hour,
                        provider: ProviderKind.antigravity.rawValue,
                        source: sourceName,
                        model: pricing.canonicalName,
                        project: resolvedProject,
                        sessionId: "agy:\(convId)",
                        inputTokens: u.inputTokens,
                        outputTokens: u.outputTokens,
                        cacheReadTokens: u.cacheReadTokens,
                        cacheCreateTokens: u.cacheCreateTokens,
                        costUSD: cost,
                        cacheSavedUSD: saved,
                        isEstimated: pricing.isEstimated
                    ))
                }
            }
        } catch {
            return nil
        }

        let newCursor = FileCursor(
            path: path,
            inode: inode,
            byteOffset: 0,
            lastStepIdx: maxFinalStep,
            lastGenIdx: maxGenIdx,
            mtimeNs: mtimeNs
        )
        return (records, newCursor)
    }

    private static func resolveFallbackProject(
        db: OpaquePointer,
        genCascadeIds: [String],
        projectMap: [String: String]
    ) throws -> String? {
        // 1. Check root_cascade_id / parent_cascade_id extracted from gen_metadata
        for cid in genCascadeIds {
            if let proj = projectMap[cid], proj != "general" {
                return proj
            }
        }

        // 2. Check parent_references table for parent/root cascade IDs in projectMap
        var stmt: OpaquePointer?
        let parentPrepRC = sqlite3_prepare_v2(db, "SELECT data FROM parent_references", -1, &stmt, nil)
        if parentPrepRC == SQLITE_OK, let s = stmt {
            defer { sqlite3_finalize(s) }
            var stepRC = sqlite3_step(s)
            while stepRC == SQLITE_ROW {
                if let ptr = sqlite3_column_blob(s, 0) {
                    let len = Int(sqlite3_column_bytes(s, 0))
                    if len > 0 {
                        let blobData = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: ptr), count: len, deallocator: .none)
                        for cid in AntigravityBlobDecoder.decodeParentReferenceIds(blobData) {
                            if let proj = projectMap[cid], proj != "general" {
                                return proj
                            }
                        }
                    }
                }
                stepRC = sqlite3_step(s)
            }
            guard stepRC == SQLITE_DONE else {
                throw NSError(domain: "AntigravityDBParser", code: Int(stepRC))
            }
        } else if !isMissingTableError(db: db, rc: parentPrepRC) {
            throw NSError(domain: "AntigravityDBParser", code: Int(parentPrepRC))
        }

        // 3. Check trajectory_metadata_blob for workspace URIs/paths and parent cascade IDs
        stmt = nil
        let trajPrepRC = sqlite3_prepare_v2(db, "SELECT data FROM trajectory_metadata_blob", -1, &stmt, nil)
        if trajPrepRC == SQLITE_OK, let s = stmt {
            defer { sqlite3_finalize(s) }
            var stepRC = sqlite3_step(s)
            while stepRC == SQLITE_ROW {
                if let ptr = sqlite3_column_blob(s, 0) {
                    let len = Int(sqlite3_column_bytes(s, 0))
                    if len > 0 {
                        let blobData = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: ptr), count: len, deallocator: .none)
                        let meta = AntigravityBlobDecoder.decodeTrajectoryMetadata(blobData)
                        for cid in meta.cascadeIds {
                            if let proj = projectMap[cid], proj != "general" {
                                return proj
                            }
                        }
                        for uri in meta.workspaceURIs {
                            if let proj = ProjectNormalizer.fromWorkspaceURI(uri), proj != "general" {
                                return proj
                            }
                        }
                    }
                }
                stepRC = sqlite3_step(s)
            }
            guard stepRC == SQLITE_DONE else {
                throw NSError(domain: "AntigravityDBParser", code: Int(stepRC))
            }
        } else if !isMissingTableError(db: db, rc: trajPrepRC) {
            throw NSError(domain: "AntigravityDBParser", code: Int(trajPrepRC))
        }

        return nil
    }
}
