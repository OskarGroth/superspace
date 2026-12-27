import Foundation

// MARK: - Canonical Routines Models (Matches shared/types.ts RoutineRecord & RoutineRunRecord; 100% AppKit-Free)

public struct RoutineScheduleSpecModel: Equatable, Sendable, Codable {
    public let kind: String // daily | weekdays | weekly | interval | cron
    public let hour: Int?
    public let minute: Int?
    public let days: [Int]?
    public let intervalMinutes: Int?
    public let cron: String?
    public let label: String

    public init(
        kind: String = "daily",
        hour: Int? = nil,
        minute: Int? = nil,
        days: [Int]? = nil,
        intervalMinutes: Int? = nil,
        cron: String? = nil,
        label: String = ""
    ) {
        self.kind = kind
        self.hour = hour
        self.minute = minute
        self.days = days
        self.intervalMinutes = intervalMinutes
        self.cron = cron
        self.label = label
    }

    private enum CodingKeys: String, CodingKey {
        case kind, hour, minute, days, intervalMinutes, cron, label
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "daily"
        self.hour = try c.decodeIfPresent(Int.self, forKey: .hour)
        self.minute = try c.decodeIfPresent(Int.self, forKey: .minute)
        self.days = try c.decodeIfPresent([Int].self, forKey: .days)
        self.intervalMinutes = try c.decodeIfPresent(Int.self, forKey: .intervalMinutes)
        self.cron = try c.decodeIfPresent(String.self, forKey: .cron)
        self.label = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
    }
}

public struct RoutineRecordModel: Identifiable, Equatable, Sendable, Codable {
    public let id: String
    public let spaceId: String
    public let title: String
    public let prompt: String
    public let cwd: String
    public let projectKey: String?
    public let backend: String
    public let profile: String?
    public let model: String?
    public let sessionMode: String // fresh_worktree | rolling_session
    public let scheduleText: String
    public let scheduleSpec: RoutineScheduleSpecModel
    public let timezone: String
    public let enabled: Bool
    public let draftedBy: String?
    public let skipWhenQuotaTight: Bool
    public let checkCommand: String?
    public let maxTurns: Int
    public let maxWallMs: Int
    public let rollingSessionId: String?
    public let nextRunAt: Double?
    public let lastRunAt: Double?
    public let lastRunId: String?
    public let lastRunStatus: String?
    public let lastSummary: String?
    public let revision: Int
    public let createdAt: Double
    public let updatedAt: Double
    public let archivedAt: Double?

    public init(
        id: String,
        spaceId: String = "main",
        title: String,
        prompt: String = "",
        cwd: String = "",
        projectKey: String? = nil,
        backend: String = "claude",
        profile: String? = nil,
        model: String? = nil,
        sessionMode: String = "fresh_worktree",
        scheduleText: String = "",
        scheduleSpec: RoutineScheduleSpecModel? = nil,
        timezone: String = TimeZone.current.identifier,
        enabled: Bool = true,
        draftedBy: String? = nil,
        skipWhenQuotaTight: Bool = true,
        checkCommand: String? = nil,
        maxTurns: Int = 8,
        maxWallMs: Int = 1_800_000,
        rollingSessionId: String? = nil,
        nextRunAt: Double? = nil,
        lastRunAt: Double? = nil,
        lastRunId: String? = nil,
        lastRunStatus: String? = nil,
        lastSummary: String? = nil,
        revision: Int = 1,
        createdAt: Double = 0,
        updatedAt: Double = 0,
        archivedAt: Double? = nil
    ) {
        self.id = id
        self.spaceId = spaceId
        self.title = title
        self.prompt = prompt
        self.cwd = cwd
        self.projectKey = projectKey
        self.backend = backend
        self.profile = profile
        self.model = model
        self.sessionMode = sessionMode
        self.scheduleText = scheduleText
        self.scheduleSpec = scheduleSpec ?? RoutineScheduleSpecModel(kind: "daily", label: scheduleText)
        self.timezone = timezone
        self.enabled = enabled
        self.draftedBy = draftedBy
        self.skipWhenQuotaTight = skipWhenQuotaTight
        self.checkCommand = checkCommand
        self.maxTurns = maxTurns
        self.maxWallMs = maxWallMs
        self.rollingSessionId = rollingSessionId
        self.nextRunAt = nextRunAt
        self.lastRunAt = lastRunAt
        self.lastRunId = lastRunId
        self.lastRunStatus = lastRunStatus
        self.lastSummary = lastSummary
        self.revision = revision
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.archivedAt = archivedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, spaceId, title, prompt, cwd, projectKey, backend, profile, model
        case sessionMode, scheduleText, scheduleSpec, timezone, enabled, draftedBy
        case skipWhenQuotaTight, checkCommand, maxTurns, maxWallMs, rollingSessionId
        case nextRunAt, lastRunAt, lastRunId, lastRunStatus, lastSummary
        case revision, createdAt, updatedAt, archivedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.spaceId = try c.decodeIfPresent(String.self, forKey: .spaceId) ?? "main"
        self.title = try c.decodeIfPresent(String.self, forKey: .title) ?? "Untitled routine"
        self.prompt = try c.decodeIfPresent(String.self, forKey: .prompt) ?? ""
        self.cwd = try c.decodeIfPresent(String.self, forKey: .cwd) ?? ""
        self.projectKey = try c.decodeIfPresent(String.self, forKey: .projectKey)
        self.backend = try c.decodeIfPresent(String.self, forKey: .backend) ?? "claude"
        let rawProfile = try c.decodeIfPresent(String.self, forKey: .profile)?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.profile = (rawProfile?.isEmpty == false) ? rawProfile : nil
        let rawModel = try c.decodeIfPresent(String.self, forKey: .model)?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.model = (rawModel?.isEmpty == false) ? rawModel : nil
        self.sessionMode = try c.decodeIfPresent(String.self, forKey: .sessionMode) ?? "fresh_worktree"
        let rawScheduleText = try c.decodeIfPresent(String.self, forKey: .scheduleText) ?? ""
        self.scheduleText = rawScheduleText
        self.scheduleSpec = try c.decodeIfPresent(RoutineScheduleSpecModel.self, forKey: .scheduleSpec)
            ?? RoutineScheduleSpecModel(kind: "daily", label: rawScheduleText)
        self.timezone = try c.decodeIfPresent(String.self, forKey: .timezone) ?? TimeZone.current.identifier
        self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        let rawDraftedBy = try c.decodeIfPresent(String.self, forKey: .draftedBy)?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.draftedBy = (rawDraftedBy?.isEmpty == false) ? rawDraftedBy : nil
        self.skipWhenQuotaTight = try c.decodeIfPresent(Bool.self, forKey: .skipWhenQuotaTight) ?? true
        let rawCheck = try c.decodeIfPresent(String.self, forKey: .checkCommand)?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.checkCommand = (rawCheck?.isEmpty == false) ? rawCheck : nil
        self.maxTurns = try c.decodeIfPresent(Int.self, forKey: .maxTurns) ?? 8
        self.maxWallMs = try c.decodeIfPresent(Int.self, forKey: .maxWallMs) ?? 1_800_000
        self.rollingSessionId = try c.decodeIfPresent(String.self, forKey: .rollingSessionId)
        self.nextRunAt = try c.decodeIfPresent(Double.self, forKey: .nextRunAt)
        self.lastRunAt = try c.decodeIfPresent(Double.self, forKey: .lastRunAt)
        self.lastRunId = try c.decodeIfPresent(String.self, forKey: .lastRunId)
        self.lastRunStatus = try c.decodeIfPresent(String.self, forKey: .lastRunStatus)
        self.lastSummary = try c.decodeIfPresent(String.self, forKey: .lastSummary)
        self.revision = try c.decodeIfPresent(Int.self, forKey: .revision) ?? 1
        self.createdAt = try c.decodeIfPresent(Double.self, forKey: .createdAt) ?? 0
        self.updatedAt = try c.decodeIfPresent(Double.self, forKey: .updatedAt) ?? 0
        self.archivedAt = try c.decodeIfPresent(Double.self, forKey: .archivedAt)
    }

    public var isDraft: Bool {
        draftedBy != nil && !enabled && archivedAt == nil
    }

    public var isRunning: Bool {
        lastRunStatus?.lowercased() == "running"
    }

    public var scheduleLabel: String {
        let specLabel = scheduleSpec.label.trimmingCharacters(in: .whitespacesAndNewlines)
        if !specLabel.isEmpty { return specLabel }
        let raw = scheduleText.trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? "Scheduled" : raw
    }

    public var repoBasename: String {
        let trimmed = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let last = (trimmed as NSString).lastPathComponent
            if !last.isEmpty && last != "/" { return last }
        }
        if let pk = projectKey?.trimmingCharacters(in: .whitespacesAndNewlines), !pk.isEmpty {
            return (pk as NSString).lastPathComponent
        }
        return "Workspace"
    }

    public var backendDisplayLabel: String {
        let base: String = {
            switch backend.lowercased() {
            case "codex": return "Codex"
            case "antigravity": return "Gemini"
            default: return "Claude"
            }
        }()
        if let p = profile, !p.isEmpty, p != "main" {
            return "\(base) (\(p))"
        }
        return base
    }

    public func withOverrides(
        enabled: Bool? = nil,
        archivedAt: Double? = nil,
        lastRunStatus: String? = nil,
        lastRunAt: Double? = nil
    ) -> RoutineRecordModel {
        RoutineRecordModel(
            id: id,
            spaceId: spaceId,
            title: title,
            prompt: prompt,
            cwd: cwd,
            projectKey: projectKey,
            backend: backend,
            profile: profile,
            model: model,
            sessionMode: sessionMode,
            scheduleText: scheduleText,
            scheduleSpec: scheduleSpec,
            timezone: timezone,
            enabled: enabled ?? self.enabled,
            draftedBy: (enabled == true) ? nil : draftedBy,
            skipWhenQuotaTight: skipWhenQuotaTight,
            checkCommand: checkCommand,
            maxTurns: maxTurns,
            maxWallMs: maxWallMs,
            rollingSessionId: rollingSessionId,
            nextRunAt: nextRunAt,
            lastRunAt: lastRunAt ?? self.lastRunAt,
            lastRunId: lastRunId,
            lastRunStatus: lastRunStatus ?? self.lastRunStatus,
            lastSummary: lastSummary,
            revision: revision,
            createdAt: createdAt,
            updatedAt: updatedAt,
            archivedAt: archivedAt ?? self.archivedAt
        )
    }
}

public struct RoutineRunRecordModel: Identifiable, Equatable, Sendable, Codable {
    public let id: String
    public let routineId: String
    public let trigger: String // schedule | manual | catchup
    public let status: String  // running | completed_quiet | surfaced | needs_human | failed | deferred_quota | skipped_overlap | cancelled
    public let startedAt: Double
    public let finishedAt: Double?
    public let sessionId: String?
    public let goalId: String?
    public let workId: String?
    public let worktreePath: String?
    public let summary: String?
    public let reason: String?
    public let hasChanges: Bool?
    public let surfacedToNow: Bool?

    public init(
        id: String,
        routineId: String,
        trigger: String = "schedule",
        status: String = "completed_quiet",
        startedAt: Double = 0,
        finishedAt: Double? = nil,
        sessionId: String? = nil,
        goalId: String? = nil,
        workId: String? = nil,
        worktreePath: String? = nil,
        summary: String? = nil,
        reason: String? = nil,
        hasChanges: Bool? = nil,
        surfacedToNow: Bool? = nil
    ) {
        self.id = id
        self.routineId = routineId
        self.trigger = trigger
        self.status = status
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.sessionId = sessionId
        self.goalId = goalId
        self.workId = workId
        self.worktreePath = worktreePath
        self.summary = summary
        self.reason = reason
        self.hasChanges = hasChanges
        self.surfacedToNow = surfacedToNow
    }

    private enum CodingKeys: String, CodingKey {
        case id, routineId, trigger, status, startedAt, finishedAt
        case sessionId, goalId, workId, worktreePath, summary, reason
        case hasChanges, surfacedToNow
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.routineId = try c.decodeIfPresent(String.self, forKey: .routineId) ?? ""
        self.trigger = try c.decodeIfPresent(String.self, forKey: .trigger) ?? "schedule"
        self.status = try c.decodeIfPresent(String.self, forKey: .status) ?? "completed_quiet"
        self.startedAt = try c.decodeIfPresent(Double.self, forKey: .startedAt) ?? 0
        self.finishedAt = try c.decodeIfPresent(Double.self, forKey: .finishedAt)
        let rawSid = try c.decodeIfPresent(String.self, forKey: .sessionId)?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.sessionId = (rawSid?.isEmpty == false) ? rawSid : nil
        self.goalId = try c.decodeIfPresent(String.self, forKey: .goalId)
        self.workId = try c.decodeIfPresent(String.self, forKey: .workId)
        self.worktreePath = try c.decodeIfPresent(String.self, forKey: .worktreePath)
        let rawSummary = try c.decodeIfPresent(String.self, forKey: .summary)?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.summary = (rawSummary?.isEmpty == false) ? rawSummary : nil
        let rawReason = try c.decodeIfPresent(String.self, forKey: .reason)?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.reason = (rawReason?.isEmpty == false) ? rawReason : nil
        self.hasChanges = try c.decodeIfPresent(Bool.self, forKey: .hasChanges)
        self.surfacedToNow = try c.decodeIfPresent(Bool.self, forKey: .surfacedToNow)
    }
}

public struct RoutinesListResponseModel: Equatable, Sendable, Codable {
    public let routines: [RoutineRecordModel]
    public let recentRuns: [String: [RoutineRunRecordModel]]

    public init(
        routines: [RoutineRecordModel] = [],
        recentRuns: [String: [RoutineRunRecordModel]] = [:]
    ) {
        self.routines = routines
        self.recentRuns = recentRuns
    }

    private enum CodingKeys: String, CodingKey {
        case routines, recentRuns
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.routines = try c.decodeIfPresent([RoutineRecordModel].self, forKey: .routines) ?? []
        self.recentRuns = try c.decodeIfPresent([String: [RoutineRunRecordModel]].self, forKey: .recentRuns) ?? [:]
    }
}

public struct ParseRoutineScheduleResponseModel: Equatable, Sendable, Codable {
    public let ok: Bool
    public let scheduleText: String?
    public let scheduleSpec: RoutineScheduleSpecModel?
    public let nextRunAt: Double?
    public let error: String?

    public init(
        ok: Bool,
        scheduleText: String? = nil,
        scheduleSpec: RoutineScheduleSpecModel? = nil,
        nextRunAt: Double? = nil,
        error: String? = nil
    ) {
        self.ok = ok
        self.scheduleText = scheduleText
        self.scheduleSpec = scheduleSpec
        self.nextRunAt = nextRunAt
        self.error = error
    }

    private enum CodingKeys: String, CodingKey {
        case ok, scheduleText, scheduleSpec, nextRunAt, error
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        self.scheduleText = try c.decodeIfPresent(String.self, forKey: .scheduleText)
        self.scheduleSpec = try c.decodeIfPresent(RoutineScheduleSpecModel.self, forKey: .scheduleSpec)
        self.nextRunAt = try c.decodeIfPresent(Double.self, forKey: .nextRunAt)
        self.error = try c.decodeIfPresent(String.self, forKey: .error)
    }
}

public struct RoutineRunsResponseModel: Equatable, Sendable, Codable {
    public let runs: [RoutineRunRecordModel]

    public init(runs: [RoutineRunRecordModel] = []) {
        self.runs = runs
    }

    private enum CodingKeys: String, CodingKey {
        case runs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.runs = try c.decodeIfPresent([RoutineRunRecordModel].self, forKey: .runs) ?? []
    }
}

public struct RoutineMutationResult: Equatable, Sendable {
    public let ok: Bool
    public let routine: RoutineRecordModel?
    public let run: RoutineRunRecordModel?
    public let statusCode: Int
    public let message: String

    public init(
        ok: Bool,
        routine: RoutineRecordModel? = nil,
        run: RoutineRunRecordModel? = nil,
        statusCode: Int = 0,
        message: String = ""
    ) {
        self.ok = ok
        self.routine = routine
        self.run = run
        self.statusCode = statusCode
        self.message = message
    }
}

private struct RoutineMutationEnvelope: Decodable {
    let routine: RoutineRecordModel?
    let run: RoutineRunRecordModel?
    let error: String?
}

// MARK: - Natural-Language Routine Splitter & Local Schedule Preview Helper (100% AppKit-Free)

public struct RoutineNaturalLanguageSplit: Equatable, Sendable {
    public let scheduleText: String
    public let prompt: String
    public let title: String

    public init(scheduleText: String, prompt: String, title: String) {
        self.scheduleText = scheduleText
        self.prompt = prompt
        self.title = title
    }
}

public struct LocalRoutineSchedulePreview: Equatable, Sendable {
    public let label: String
    public let nextRunAtMs: Double?

    public init(label: String, nextRunAtMs: Double?) {
        self.label = label
        self.nextRunAtMs = nextRunAtMs
    }
}

public enum RoutineScheduleHelper {
    public static let quickPresets: [(chip: String, scheduleText: String)] = [
        ("Weekdays 9:00", "Weekdays at 9:00"),
        ("Nightly 2:00", "Nightly at 2:00"),
        ("Every 4h", "Every 4 hours")
    ]

    private static let dayContinuationTokens: Set<String> = [
        "mon", "monday", "mondays",
        "tue", "tues", "tuesday", "tuesdays",
        "wed", "weds", "wednesday", "wednesdays",
        "thu", "thur", "thurs", "thursday", "thursdays",
        "fri", "friday", "fridays",
        "sat", "saturday", "saturdays",
        "sun", "sunday", "sundays",
        "and", "&"
    ]

    /// Splits natural-language routine phrasing such as `"every weekday at 9, check flaky tests"`,
    /// `"Weekdays at 9:30 — run tests"`, `"Weekdays at 9:30, check https://example.com"`,
    /// `"nightly at 2:30am: audit open PRs"`, `"every mon, wed, fri at 8:30, run tests"`, or
    /// `"0 9 * * 1,3,5, run tests"` into schedule text, prompt, and a clean sentence-case title.
    /// Scans in earliest-position order so URL colons (`://`), clock colons (`\d:\d`), multi-day commas,
    /// cron-field commas (`1,3,5`), and colons inside prompts never mis-split.
    public static func splitNaturalLanguage(_ rawInput: String) -> RoutineNaturalLanguageSplit? {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let dashDelimiters = [" — ", " – ", " - "]
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex {
            // 1. Dash delimiters (` — `, ` – `, ` - `)
            for dashSep in dashDelimiters {
                if trimmed[idx...].hasPrefix(dashSep) {
                    let left = String(trimmed[..<idx]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let afterDash = trimmed.index(idx, offsetBy: dashSep.count)
                    let right = String(trimmed[afterDash...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !left.isEmpty, !right.isEmpty, looksLikeSchedulePhrase(left) {
                        return RoutineNaturalLanguageSplit(
                            scheduleText: left,
                            prompt: right,
                            title: deriveTitle(from: right)
                        )
                    }
                }
            }

            let ch = trimmed[idx]

            // 2. Colon delimiter (skip clock colons `\d:\d` and URL scheme colons `://`)
            if ch == ":" {
                let prevIsDigit = idx > trimmed.startIndex && trimmed[trimmed.index(before: idx)].isNumber
                let nextIdx = trimmed.index(after: idx)
                let nextIsDigit = nextIdx < trimmed.endIndex && trimmed[nextIdx].isNumber
                let isURLColon = trimmed[idx...].hasPrefix("://")
                if !(prevIsDigit && nextIsDigit) && !isURLColon {
                    let left = String(trimmed[..<idx]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let right = String(trimmed[nextIdx...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !left.isEmpty, !right.isEmpty, looksLikeSchedulePhrase(left) {
                        return RoutineNaturalLanguageSplit(
                            scheduleText: left,
                            prompt: right,
                            title: deriveTitle(from: right)
                        )
                    }
                }
            }

            // 3. Comma delimiter (skip weekday list commas `mon, wed, fri` and 5-field cron internal commas `0 9 * * 1,3,5`)
            if ch == "," {
                let nextIdx = trimmed.index(after: idx)
                let left = String(trimmed[..<idx]).trimmingCharacters(in: .whitespacesAndNewlines)
                let right = String(trimmed[nextIdx...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !left.isEmpty, !right.isEmpty, looksLikeSchedulePhrase(left) {
                    let nextCharIsNonWhitespace = nextIdx < trimmed.endIndex && !trimmed[nextIdx].isWhitespace
                    let firstRightWord = right
                        .split { !$0.isLetter && $0 != "&" }
                        .first
                        .map { String($0).lowercased() } ?? ""
                    let isCronInternalComma: Bool = {
                        guard isFiveFieldCron(left), nextCharIsNonWhitespace else { return false }
                        let immediateChar = trimmed[nextIdx]
                        if immediateChar.isNumber || immediateChar == "*" || immediateChar == "?" {
                            return true
                        }
                        return dayContinuationTokens.contains(firstRightWord)
                    }()
                    if !isCronInternalComma && !dayContinuationTokens.contains(firstRightWord) {
                        return RoutineNaturalLanguageSplit(
                            scheduleText: left,
                            prompt: right,
                            title: deriveTitle(from: right)
                        )
                    }
                }
            }

            idx = trimmed.index(after: idx)
        }

        return nil
    }

    private static func isFiveFieldCron(_ text: String) -> Bool {
        let parts = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace })
        guard parts.count == 5 else { return false }
        for (i, part) in parts.enumerated() {
            let valid = part.allSatisfy { ch in
                if ch.isNumber || ch == "*" || ch == "/" || ch == "," || ch == "-" || ch == "?" {
                    return true
                }
                // Month (field 3) and day-of-week (field 4) allow short names like MON,WED,FRI or JAN-DEC
                return i >= 3 && ch.isLetter
            }
            if !valid { return false }
        }
        return true
    }

    /// Derives a crisp, concise sentence-case title from a routine prompt.
    public static func deriveTitle(from rawPrompt: String) -> String {
        let cleaned = rawPrompt
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return "Untitled routine" }
        let capitalized = cleaned.prefix(1).uppercased() + cleaned.dropFirst()
        if capitalized.count <= 64 { return capitalized }
        let idx = capitalized.index(capitalized.startIndex, offsetBy: 63)
        return String(capitalized[..<idx]).trimmingCharacters(in: .whitespaces) + "…"
    }

    public static func looksLikeSchedulePhrase(_ text: String) -> Bool {
        let lower = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lower.isEmpty else { return false }
        let prefixes = [
            "every ", "weekdays", "weekday", "daily", "nightly", "hourly", "weekly",
            "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
            "mon ", "tue ", "wed ", "thu ", "fri ", "sat ", "sun ", "at "
        ]
        if prefixes.contains(where: { lower.hasPrefix($0) }) {
            return true
        }
        // Standard 5-field cron expression
        return isFiveFieldCron(lower)
    }

    /// Lightweight local schedule preview (0ms feedback before `/api/routines/parse-schedule` responds).
    public static func previewLocally(
        _ rawText: String,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> LocalRoutineSchedulePreview? {
        let lower = rawText.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lower.isEmpty else { return nil }

        // 1. Interval: "every 4h", "every 4 hours", "every 30m", "every 30 minutes", "hourly"
        if lower == "hourly" || lower == "every hour" || lower == "every 1h" || lower == "every 1 hour" {
            let next = now.addingTimeInterval(3600).timeIntervalSince1970 * 1000.0
            return LocalRoutineSchedulePreview(label: "Every hour", nextRunAtMs: next)
        }
        if lower.hasPrefix("every ") {
            let rest = String(lower.dropFirst("every ".count)).trimmingCharacters(in: .whitespaces)
            if let (amount, unit) = parseInterval(rest) {
                if unit == "h" {
                    let lbl = amount == 1 ? "Every hour" : "Every \(amount) hours"
                    let next = now.addingTimeInterval(Double(amount) * 3600.0).timeIntervalSince1970 * 1000.0
                    return LocalRoutineSchedulePreview(label: lbl, nextRunAtMs: next)
                } else if unit == "m" {
                    let lbl = amount == 1 ? "Every minute" : "Every \(amount) minutes"
                    let next = now.addingTimeInterval(Double(amount) * 60.0).timeIntervalSince1970 * 1000.0
                    return LocalRoutineSchedulePreview(label: lbl, nextRunAtMs: next)
                }
            }
        }

        // 2. Weekdays: "every weekday at 9", "weekdays at 9:30", "weekdays 9:00"
        if lower.contains("weekday") {
            let hm = parseHourMinute(in: lower) ?? (9, 0)
            let label = "Weekdays at \(formatClock(hour: hm.0, minute: hm.1))"
            let nextMs = nextOccurrenceMs(weekdaysOnly: true, weekdayTarget: nil, hour: hm.0, minute: hm.1, now: now, calendar: calendar)
            return LocalRoutineSchedulePreview(label: label, nextRunAtMs: nextMs)
        }

        // 3. Nightly: "nightly", "nightly at 2", "nightly 2:00"
        if lower.hasPrefix("nightly") || lower.hasPrefix("every night") {
            let hm = parseHourMinute(in: lower) ?? (2, 0)
            let label = "Daily at \(formatClock(hour: hm.0, minute: hm.1))"
            let nextMs = nextOccurrenceMs(weekdaysOnly: false, weekdayTarget: nil, hour: hm.0, minute: hm.1, now: now, calendar: calendar)
            return LocalRoutineSchedulePreview(label: label, nextRunAtMs: nextMs)
        }

        // 4. Daily: "daily at 9", "every day at 8:30", "every morning at 8"
        if lower.hasPrefix("daily") || lower.hasPrefix("every day") || lower.hasPrefix("every morning") {
            let hm = parseHourMinute(in: lower) ?? (9, 0)
            let label = "Daily at \(formatClock(hour: hm.0, minute: hm.1))"
            let nextMs = nextOccurrenceMs(weekdaysOnly: false, weekdayTarget: nil, hour: hm.0, minute: hm.1, now: now, calendar: calendar)
            return LocalRoutineSchedulePreview(label: label, nextRunAtMs: nextMs)
        }

        // 5. Weekly specific day(s): "every monday at 9", "fridays at 16:00", "every mon, wed, fri at 8:30"
        let dayMap: [(tokens: [String], weekday: Int, plural: String, short: String)] = [
            (["sunday", "sundays", "sun"], 1, "Sundays", "Sun"),
            (["monday", "mondays", "mon"], 2, "Mondays", "Mon"),
            (["tuesday", "tuesdays", "tue", "tues"], 3, "Tuesdays", "Tue"),
            (["wednesday", "wednesdays", "wed", "weds"], 4, "Wednesdays", "Wed"),
            (["thursday", "thursdays", "thu", "thur", "thurs"], 5, "Thursdays", "Thu"),
            (["friday", "fridays", "fri"], 6, "Fridays", "Fri"),
            (["saturday", "saturdays", "sat"], 7, "Saturdays", "Sat")
        ]
        let words = Set(lower.split { !$0.isLetter }.map(String.init))
        let matchedDays = dayMap.filter { entry in entry.tokens.contains(where: { words.contains($0) }) }
        if !matchedDays.isEmpty {
            let hm = parseHourMinute(in: lower) ?? (9, 0)
            let daySet = Set(matchedDays.map(\.weekday))
            let dayLabel: String = (matchedDays.count == 1)
                ? matchedDays[0].plural
                : matchedDays.map(\.short).joined(separator: ", ")
            let label = "\(dayLabel) at \(formatClock(hour: hm.0, minute: hm.1))"
            let nextMs = nextOccurrenceMs(weekdaysOnly: false, weekdayTargets: daySet, hour: hm.0, minute: hm.1, now: now, calendar: calendar)
            return LocalRoutineSchedulePreview(label: label, nextRunAtMs: nextMs)
        }

        // 6. Bare 5-field cron
        let cronFields = lower.split(whereSeparator: { $0.isWhitespace })
        if cronFields.count == 5 && cronFields.allSatisfy({ f in
            f.allSatisfy { $0.isNumber || $0 == "*" || $0 == "/" || $0 == "," || $0 == "-" }
        }) {
            return LocalRoutineSchedulePreview(label: "Cron \(rawText.trimmingCharacters(in: .whitespaces))", nextRunAtMs: nil)
        }

        return nil
    }

    /// Formats a schedule label + optional next run epoch ms into calm plain English:
    /// e.g. `"Weekdays at 9:00 · Next Mon 9:00"`.
    public static func formatScheduleAndNextRun(
        label: String,
        nextRunAtMs: Double?,
        enabled: Bool = true,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = cleanLabel.isEmpty ? "Scheduled" : cleanLabel
        guard enabled else {
            return "Paused · \(base)"
        }
        guard let nextMs = nextRunAtMs, nextMs > 0 else {
            return base
        }
        let nextStr = formatNextRun(epochMs: nextMs, now: now, calendar: calendar)
        return "\(base) · \(nextStr)"
    }

    public static func formatNextRun(
        epochMs: Double,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        let target = Date(timeIntervalSince1970: epochMs / 1000.0)
        let comps = calendar.dateComponents([.hour, .minute, .weekday], from: target)
        let clock = formatClock(hour: comps.hour ?? 0, minute: comps.minute ?? 0)
        if calendar.isDate(target, inSameDayAs: now) {
            return "Next Today \(clock)"
        }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
           calendar.isDate(target, inSameDayAs: tomorrow) {
            return "Next Tomorrow \(clock)"
        }
        let shortDays = ["", "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
        let wd = comps.weekday ?? 1
        let dayName = (wd >= 1 && wd < shortDays.count) ? shortDays[wd] : "Soon"
        return "Next \(dayName) \(clock)"
    }

    /// Calm plain-English summary of a routine's latest run status.
    public static func formatLastRunSummary(
        routine: RoutineRecordModel,
        recentRuns: [RoutineRunRecordModel] = [],
        referenceNowMs: Double? = nil
    ) -> String {
        let nowMs = referenceNowMs ?? (Date().timeIntervalSince1970 * 1000.0)
        let latestRun = recentRuns.first
        let status = (routine.lastRunStatus ?? latestRun?.status ?? "").lowercased()
        let runAt = routine.lastRunAt ?? latestRun?.finishedAt ?? latestRun?.startedAt
        let rawSummary = (routine.lastSummary ?? latestRun?.summary ?? latestRun?.reason)?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if status == "running" {
            return "Running…"
        }
        if status.isEmpty && runAt == nil {
            return "Not run yet"
        }

        let agoPrefix: String = {
            guard let ts = runAt, ts > 0 else { return "" }
            let rel = compactAgo(epochMs: ts, nowMs: nowMs)
            return rel == "just now" ? "Ran just now" : "Ran \(rel)"
        }()

        switch status {
        case "completed_quiet":
            return agoPrefix.isEmpty ? "Quiet" : "\(agoPrefix) · Quiet"
        case "surfaced":
            if let s = rawSummary, !s.isEmpty {
                return agoPrefix.isEmpty ? s : "\(agoPrefix) · \(s)"
            }
            return agoPrefix.isEmpty ? "Surfaced" : "\(agoPrefix) · Surfaced"
        case "needs_human":
            if let s = rawSummary, !s.isEmpty {
                return agoPrefix.isEmpty ? "Needs you · \(s)" : "\(agoPrefix) · Needs you"
            }
            return agoPrefix.isEmpty ? "Needs you" : "\(agoPrefix) · Needs you"
        case "deferred_quota":
            return "Deferred · quota tight"
        case "skipped_overlap":
            return "Skipped · already running"
        case "cancelled":
            return agoPrefix.isEmpty ? "Cancelled" : "\(agoPrefix) · Cancelled"
        case "failed":
            if let s = rawSummary, !s.isEmpty {
                return "Failed · \(s)"
            }
            return agoPrefix.isEmpty ? "Failed" : "\(agoPrefix) · Failed"
        default:
            if let s = rawSummary, !s.isEmpty {
                return agoPrefix.isEmpty ? s : "\(agoPrefix) · \(s)"
            }
            return agoPrefix.isEmpty ? "Not run yet" : agoPrefix
        }
    }

    public static func formatRunStatusLabel(_ status: String) -> String {
        switch status.lowercased() {
        case "running": return "Running…"
        case "completed_quiet": return "Quiet"
        case "surfaced": return "Surfaced"
        case "needs_human": return "Needs you"
        case "deferred_quota": return "Deferred · quota tight"
        case "skipped_overlap": return "Skipped · overlap"
        case "cancelled": return "Cancelled"
        case "failed": return "Failed"
        default: return status.isEmpty ? "Run" : status
        }
    }

    public static func compactAgo(epochMs: Double, nowMs: Double) -> String {
        let deltaSec = max(0, (nowMs - epochMs) / 1000.0)
        if deltaSec < 60 { return "just now" }
        let mins = Int(deltaSec / 60.0)
        if mins < 60 { return "\(mins)m ago" }
        let hrs = Int(deltaSec / 3600.0)
        if hrs < 24 { return "\(hrs)h ago" }
        let days = Int(deltaSec / 86400.0)
        return "\(days)d ago"
    }

    // MARK: - Private Time Parsing Helpers

    private static func formatClock(hour: Int, minute: Int) -> String {
        let h = max(0, min(23, hour))
        let m = max(0, min(59, minute))
        return String(format: "%d:%02d", h, m)
    }

    private static func parseInterval(_ s: String) -> (Int, String)? {
        let chars = Array(s)
        var i = 0
        var numStr = ""
        while i < chars.count && chars[i].isNumber {
            numStr.append(chars[i])
            i += 1
        }
        guard let n = Int(numStr), n > 0 else { return nil }
        let unitPart = String(chars[i...]).trimmingCharacters(in: .whitespaces)
        if unitPart == "h" || unitPart == "hr" || unitPart == "hrs" || unitPart == "hour" || unitPart == "hours" {
            return (n, "h")
        }
        if unitPart == "m" || unitPart == "min" || unitPart == "mins" || unitPart == "minute" || unitPart == "minutes" {
            return (n, "m")
        }
        return nil
    }

    private static func parseHourMinute(in text: String) -> (Int, Int)? {
        // Scan tokens for `HH:MM`, `H`, `Ham`, `Hpm`, `HH:MMam/pm`
        let tokens = text.split { ch in !(ch.isNumber || ch == ":" || ch == "a" || ch == "p" || ch == "m") }.map(String.init)
        for idx in tokens.indices {
            var tok = tokens[idx]
            var ampm: String? = nil
            if tok.hasSuffix("am") {
                ampm = "am"
                tok = String(tok.dropLast(2))
            } else if tok.hasSuffix("pm") {
                ampm = "pm"
                tok = String(tok.dropLast(2))
            } else if idx + 1 < tokens.count && (tokens[idx + 1] == "am" || tokens[idx + 1] == "pm") {
                ampm = tokens[idx + 1]
            }
            if tok.contains(":") {
                let parts = tok.split(separator: ":")
                if parts.count == 2, var h = Int(parts[0]), let m = Int(parts[1]), m >= 0 && m <= 59 {
                    if ampm == "pm" && h < 12 { h += 12 }
                    if ampm == "am" && h == 12 { h = 0 }
                    if h >= 0 && h <= 23 { return (h, m) }
                }
            } else if var h = Int(tok), h >= 0 && h <= 23 {
                if ampm == "pm" && h < 12 { h += 12 }
                if ampm == "am" && h == 12 { h = 0 }
                return (h, 0)
            }
        }
        return nil
    }

    private static func nextOccurrenceMs(
        weekdaysOnly: Bool,
        weekdayTarget: Int? = nil,
        weekdayTargets: Set<Int>? = nil,
        hour: Int,
        minute: Int,
        now: Date,
        calendar: Calendar
    ) -> Double? {
        for dayOffset in 0...8 {
            guard let day = calendar.date(byAdding: .day, value: dayOffset, to: now) else { continue }
            var comps = calendar.dateComponents([.year, .month, .day, .weekday], from: day)
            let wd = comps.weekday ?? 1
            if weekdaysOnly && (wd == 1 || wd == 7) { continue }
            if let targetWd = weekdayTarget, wd != targetWd { continue }
            if let targets = weekdayTargets, !targets.contains(wd) { continue }
            comps.hour = hour
            comps.minute = minute
            comps.second = 0
            if let candidate = calendar.date(from: comps), candidate > now {
                return candidate.timeIntervalSince1970 * 1000.0
            }
        }
        return nil
    }
}

// MARK: - Routines Client API Extension (100% AppKit-Free)

public extension SuperspaceClient {
    /// Fetches routines & recent runs via `GET /api/routines?includeArchived=0|1`.
    /// Monotonically guarded so stale fetches never overwrite newer toggles or host switches,
    /// and older hosts returning 404 degrade silently without error banners.
    @discardableResult
    func fetchRoutines(includeArchived: Bool = false) async -> RoutinesListResponseModel? {
        let captured = snapshotRequestContextWithHostGen()
        let ctx = captured.context
        let myHostGen = captured.hostGen
        let (myFetchGen, myListRunsSeq): (UInt64, UInt64) = stateLock.withLock {
            routinesFetchGen &+= 1
            routineRunsFetchSeq &+= 1
            return (routinesFetchGen, routineRunsFetchSeq)
        }
        guard var comps = URLComponents(url: ctx.baseURL.appendingPathComponent("api/routines"), resolvingAgainstBaseURL: false) else {
            return nil
        }
        comps.queryItems = [URLQueryItem(name: "includeArchived", value: includeArchived ? "1" : "0")]
        guard let url = comps.url else { return nil }

        DispatchQueue.main.async { [weak self] in
            guard let self, self.currentHostSwitchGen == myHostGen, self.originString == ctx.origin, let s = self.state else { return }
            if !s.routinesLoaded {
                s.routinesLoading = true
                s.markDirty()
            }
        }

        let req = Self.makeAuthenticatedGet(url: url, context: ctx)
        do {
            let (data, resp) = try await ctx.session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 404 || code == 501 {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.currentHostSwitchGen == myHostGen, self.originString == ctx.origin, let s = self.state else { return }
                    let allowed = self.stateLock.withLock { () -> Bool in
                        guard self.hostSwitchGen == myHostGen, myFetchGen >= self.lastAppliedRoutinesFetchGen else { return false }
                        self.lastAppliedRoutinesFetchGen = myFetchGen
                        return true
                    }
                    guard allowed else { return }
                    s.routinesSupported = false
                    s.routinesLoaded = true
                    s.routinesLoading = false
                    s.routinesError = nil
                    s.routineComposer.reset()
                    s.markDirty()
                }
                return nil
            }
            guard (200..<300).contains(code) else {
                let errMsg = Self.extractRoutineError(data: data, decodedError: nil, fallback: "Couldn’t load routines (HTTP \(code))")
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.currentHostSwitchGen == myHostGen, self.originString == ctx.origin, let s = self.state else { return }
                    let allowed = self.stateLock.withLock { () -> Bool in
                        guard self.hostSwitchGen == myHostGen, myFetchGen >= self.lastAppliedRoutinesFetchGen else { return false }
                        return true
                    }
                    guard allowed else { return }
                    s.routinesLoading = false
                    s.routinesLoaded = true
                    s.routinesError = errMsg
                    s.markDirty()
                }
                return nil
            }
            guard let decoded = try? JSONDecoder().decode(RoutinesListResponseModel.self, from: data) else {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.currentHostSwitchGen == myHostGen, self.originString == ctx.origin, let s = self.state else { return }
                    s.routinesLoading = false
                    s.routinesLoaded = true
                    s.routinesError = "Couldn’t read routines response from host."
                    s.markDirty()
                }
                return nil
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.currentHostSwitchGen == myHostGen, self.originString == ctx.origin, let s = self.state else { return }
                var freshRecentRuns: [String: [RoutineRunRecordModel]] = [:]
                let allowed = self.stateLock.withLock { () -> Bool in
                    guard self.hostSwitchGen == myHostGen, myFetchGen > self.lastAppliedRoutinesFetchGen else { return false }
                    self.lastAppliedRoutinesFetchGen = myFetchGen
                    // Only apply per-routine `recentRuns` whose list-start sequence is newer than the last applied
                    // `/runs` or list fetch for that routine — preventing an older list fetch from clobbering a newer `/runs` fetch!
                    for (rid, runs) in decoded.recentRuns where !runs.isEmpty {
                        if myListRunsSeq > (self.lastAppliedRoutineRunsFetchGenById[rid] ?? 0) {
                            self.lastAppliedRoutineRunsFetchGenById[rid] = myListRunsSeq
                            freshRecentRuns[rid] = runs
                        }
                    }
                    return true
                }
                guard allowed else { return }
                s.applyFetchedRoutines(decoded.routines, recentRuns: freshRecentRuns, fetchGen: myFetchGen)
            }
            return decoded
        } catch {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.currentHostSwitchGen == myHostGen, self.originString == ctx.origin, let s = self.state else { return }
                s.routinesLoading = false
                s.routinesLoaded = true
                if s.effectiveRoutines.isEmpty {
                    s.routinesError = "Couldn’t reach host to load routines."
                }
                s.markDirty()
            }
            return nil
        }
    }

    /// Parses a natural-language or cron schedule via `POST /api/routines/parse-schedule`.
    /// Validates `expectedHostGen` before transmitting HTTP so host switches during debounce never leak across hosts.
    @discardableResult
    func parseRoutineSchedule(text: String, expectedHostGen: UInt64? = nil) async -> ParseRoutineScheduleResponseModel? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let captured = snapshotRequestContextWithHostGen()
        if let expectedHostGen, captured.hostGen != expectedHostGen {
            return nil
        }
        let ctx = captured.context
        guard let url = URL(string: "/api/routines/parse-schedule", relativeTo: ctx.baseURL) else {
            return nil
        }
        let req = Self.makeAuthenticatedPost(url: url, body: ["text": trimmed], context: ctx)
        do {
            let (data, resp) = try await ctx.session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 404 || code == 501 {
                return nil
            }
            if let decoded = try? JSONDecoder().decode(ParseRoutineScheduleResponseModel.self, from: data) {
                return decoded
            }
            return nil
        } catch {
            return nil
        }
    }

    /// Builds the canonical JSON payload for `POST /api/routines`.
    static func buildCreateRoutinePayload(
        title: String,
        prompt: String,
        cwd: String,
        backend: String,
        profile: String? = nil,
        model: String? = nil,
        scheduleText: String,
        sessionMode: String = "fresh_worktree",
        enabled: Bool = true,
        skipWhenQuotaTight: Bool = true,
        checkCommand: String? = nil,
        maxTurns: Int? = nil,
        maxWallMs: Int? = nil
    ) -> [String: Any] {
        var body: [String: Any] = [
            "title": title.trimmingCharacters(in: .whitespacesAndNewlines),
            "prompt": prompt.trimmingCharacters(in: .whitespacesAndNewlines),
            "cwd": cwd.trimmingCharacters(in: .whitespacesAndNewlines),
            "backend": backend.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            "scheduleText": scheduleText.trimmingCharacters(in: .whitespacesAndNewlines),
            "sessionMode": sessionMode,
            "enabled": enabled,
            "skipWhenQuotaTight": skipWhenQuotaTight
        ]
        if let p = profile?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty {
            body["profile"] = p
        }
        if let m = model?.trimmingCharacters(in: .whitespacesAndNewlines), !m.isEmpty {
            body["model"] = m
        }
        if let cmd = checkCommand?.trimmingCharacters(in: .whitespacesAndNewlines), !cmd.isEmpty {
            body["checkCommand"] = cmd
        }
        if let maxTurns, maxTurns > 0 {
            body["maxTurns"] = maxTurns
        }
        if let maxWallMs, maxWallMs > 0 {
            body["maxWallMs"] = maxWallMs
        }
        return body
    }

    /// Creates a new Routine via `POST /api/routines`.
    @discardableResult
    func createRoutine(
        title: String,
        prompt: String,
        cwd: String,
        backend: String,
        profile: String? = nil,
        model: String? = nil,
        scheduleText: String,
        sessionMode: String = "fresh_worktree",
        enabled: Bool = true,
        skipWhenQuotaTight: Bool = true,
        checkCommand: String? = nil,
        maxTurns: Int? = nil,
        maxWallMs: Int? = nil,
        expectedHostGen: UInt64? = nil
    ) async -> RoutineMutationResult {
        let snap = snapshotRequestContextWithHostGen()
        let hostGen = snap.hostGen
        if let expectedHostGen, expectedHostGen != hostGen {
            return RoutineMutationResult(ok: false, message: "Host changed before creating routine.")
        }
        guard let url = URL(string: "/api/routines", relativeTo: snap.context.baseURL) else {
            return RoutineMutationResult(ok: false, message: "Invalid host URL.")
        }
        let body = Self.buildCreateRoutinePayload(
            title: title,
            prompt: prompt,
            cwd: cwd,
            backend: backend,
            profile: profile,
            model: model,
            scheduleText: scheduleText,
            sessionMode: sessionMode,
            enabled: enabled,
            skipWhenQuotaTight: skipWhenQuotaTight,
            checkCommand: checkCommand,
            maxTurns: maxTurns,
            maxWallMs: maxWallMs
        )
        let req = Self.makeAuthenticatedPost(url: url, body: body, context: snap.context)
        do {
            let (data, resp) = try await snap.context.session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let decoded = try? JSONDecoder().decode(RoutineMutationEnvelope.self, from: data)
            if (200..<300).contains(code) {
                if let created = decoded?.routine {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.currentHostSwitchGen == hostGen, self.originString == snap.context.origin, let s = self.state else { return }
                        s.upsertRoutineIfFresh(created)
                    }
                }
                if currentHostSwitchGen == hostGen {
                    _ = await fetchRoutines()
                }
                return RoutineMutationResult(ok: true, routine: decoded?.routine, statusCode: code, message: "Routine saved")
            }
            let errMsg = Self.extractRoutineError(data: data, decodedError: decoded?.error, fallback: "Couldn’t save routine (HTTP \(code))")
            return RoutineMutationResult(ok: false, statusCode: code, message: errMsg)
        } catch {
            return RoutineMutationResult(ok: false, message: "Couldn’t reach host to save routine.")
        }
    }

    /// Updates a Routine via `PATCH /api/routines/:id`.
    @discardableResult
    func updateRoutine(
        routineId: String,
        fields: [String: Any],
        expectedRevision: Int? = nil,
        expectedHostGen: UInt64? = nil
    ) async -> RoutineMutationResult {
        guard !routineId.isEmpty else {
            return RoutineMutationResult(ok: false, message: "Missing routine identifier.")
        }
        let snap = snapshotRequestContextWithHostGen()
        let hostGen = snap.hostGen
        if let expectedHostGen, expectedHostGen != hostGen {
            return RoutineMutationResult(ok: false, message: "Host changed before updating routine.")
        }
        guard let encodedId = Self.encodePathSegment(routineId),
              let url = URL(string: "/api/routines/\(encodedId)", relativeTo: snap.context.baseURL) else {
            return RoutineMutationResult(ok: false, message: "Invalid routine identifier.")
        }
        var body = fields
        if let expectedRevision {
            body["expectedRevision"] = expectedRevision
        }
        let req = Self.makeAuthenticatedPatch(url: url, body: body, context: snap.context)
        do {
            let (data, resp) = try await snap.context.session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let decoded = try? JSONDecoder().decode(RoutineMutationEnvelope.self, from: data)
            if (200..<300).contains(code) {
                if let updated = decoded?.routine {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.currentHostSwitchGen == hostGen, self.originString == snap.context.origin, let s = self.state else { return }
                        s.upsertRoutineIfFresh(updated)
                    }
                }
                if currentHostSwitchGen == hostGen {
                    _ = await fetchRoutines()
                }
                return RoutineMutationResult(ok: true, routine: decoded?.routine, statusCode: code, message: "Routine updated")
            }
            if code == 409 && currentHostSwitchGen == hostGen {
                _ = await fetchRoutines()
            }
            let errMsg = Self.extractRoutineError(
                data: data,
                decodedError: decoded?.error,
                fallback: code == 409 ? "Routine changed — refreshed" : "Couldn’t update routine (HTTP \(code))"
            )
            return RoutineMutationResult(ok: false, statusCode: code, message: errMsg)
        } catch {
            return RoutineMutationResult(ok: false, message: "Couldn’t reach host to update routine.")
        }
    }

    /// Triggers an immediate manual run via `POST /api/routines/:id/run`.
    @discardableResult
    func runRoutineNow(
        routineId: String,
        ignoreQuotaPace: Bool = false,
        expectedHostGen: UInt64? = nil
    ) async -> RoutineMutationResult {
        guard !routineId.isEmpty else {
            return RoutineMutationResult(ok: false, message: "Missing routine identifier.")
        }
        let snap = snapshotRequestContextWithHostGen()
        let hostGen = snap.hostGen
        if let expectedHostGen, expectedHostGen != hostGen {
            return RoutineMutationResult(ok: false, message: "Host changed before running routine.")
        }
        guard let encodedId = Self.encodePathSegment(routineId),
              let url = URL(string: "/api/routines/\(encodedId)/run", relativeTo: snap.context.baseURL) else {
            return RoutineMutationResult(ok: false, message: "Invalid routine identifier.")
        }
        var body: [String: Any] = [:]
        if ignoreQuotaPace {
            body["ignoreQuotaPace"] = true
        }
        let myRunStartSeq: UInt64 = stateLock.withLock {
            routineRunsFetchSeq &+= 1
            return routineRunsFetchSeq
        }
        let req = Self.makeAuthenticatedPost(url: url, body: body, context: snap.context)
        do {
            let (data, resp) = try await snap.context.session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let decoded = try? JSONDecoder().decode(RoutineMutationEnvelope.self, from: data)
            if (200..<300).contains(code) {
                let runRecord = decoded?.run
                let updatedRoutine = decoded?.routine
                if runRecord != nil {
                    stateLock.withLock {
                        if myRunStartSeq > (lastAppliedRoutineRunsFetchGenById[routineId] ?? 0) {
                            lastAppliedRoutineRunsFetchGenById[routineId] = myRunStartSeq
                        }
                    }
                }
                if updatedRoutine != nil || runRecord != nil {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.currentHostSwitchGen == hostGen, self.originString == snap.context.origin, let s = self.state else { return }
                        if let u = updatedRoutine {
                            s.upsertRoutineIfFresh(u)
                        }
                        if let r = runRecord {
                            var runs = s.routineRecentRunsById[routineId] ?? []
                            if let existingIdx = runs.firstIndex(where: { $0.id == r.id }) {
                                if runs[existingIdx].status == "running" || r.status != "running" {
                                    runs[existingIdx] = r
                                }
                            } else {
                                runs.insert(r, at: 0)
                            }
                            s.routineRecentRunsById[routineId] = runs
                            s.markDirty()
                        }
                    }
                }
                if currentHostSwitchGen == hostGen {
                    _ = await fetchRoutines()
                }
                return RoutineMutationResult(
                    ok: true,
                    routine: decoded?.routine,
                    run: decoded?.run,
                    statusCode: code,
                    message: "Routine started"
                )
            }
            let errMsg = Self.extractRoutineError(data: data, decodedError: decoded?.error, fallback: "Couldn’t run routine (HTTP \(code))")
            return RoutineMutationResult(ok: false, statusCode: code, message: errMsg)
        } catch {
            return RoutineMutationResult(ok: false, message: "Couldn’t reach host to run routine.")
        }
    }

    /// Archives a Routine via `POST /api/routines/:id/archive`.
    @discardableResult
    func archiveRoutine(
        routineId: String,
        expectedRevision: Int? = nil,
        expectedHostGen: UInt64? = nil
    ) async -> RoutineMutationResult {
        guard !routineId.isEmpty else {
            return RoutineMutationResult(ok: false, message: "Missing routine identifier.")
        }
        let snap = snapshotRequestContextWithHostGen()
        let hostGen = snap.hostGen
        if let expectedHostGen, expectedHostGen != hostGen {
            return RoutineMutationResult(ok: false, message: "Host changed before archiving routine.")
        }
        guard let encodedId = Self.encodePathSegment(routineId),
              let url = URL(string: "/api/routines/\(encodedId)/archive", relativeTo: snap.context.baseURL) else {
            return RoutineMutationResult(ok: false, message: "Invalid routine identifier.")
        }
        var body: [String: Any] = [:]
        if let expectedRevision {
            body["expectedRevision"] = expectedRevision
        }
        let req = Self.makeAuthenticatedPost(url: url, body: body, context: snap.context)
        do {
            let (data, resp) = try await snap.context.session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let decoded = try? JSONDecoder().decode(RoutineMutationEnvelope.self, from: data)
            if (200..<300).contains(code) {
                if currentHostSwitchGen == hostGen {
                    _ = await fetchRoutines()
                }
                return RoutineMutationResult(ok: true, routine: decoded?.routine, statusCode: code, message: "Routine archived")
            }
            if code == 409 && currentHostSwitchGen == hostGen {
                _ = await fetchRoutines()
            }
            let errMsg = Self.extractRoutineError(
                data: data,
                decodedError: decoded?.error,
                fallback: code == 409 ? "Routine changed — refreshed" : "Couldn’t archive routine (HTTP \(code))"
            )
            return RoutineMutationResult(ok: false, statusCode: code, message: errMsg)
        } catch {
            return RoutineMutationResult(ok: false, message: "Couldn’t reach host to archive routine.")
        }
    }

    /// Fetches run history for a single Routine via `GET /api/routines/:id/runs?limit=20`.
    /// Monotonically guarded per `routineId` so stale run-history fetches never overwrite fresher SSE or manual-run history.
    @discardableResult
    func fetchRoutineRuns(routineId: String, limit: Int = 20) async -> [RoutineRunRecordModel]? {
        guard !routineId.isEmpty else { return nil }
        let snap = snapshotRequestContextWithHostGen()
        let hostGen = snap.hostGen
        let myRunsGen: UInt64 = stateLock.withLock {
            routineRunsFetchSeq &+= 1
            return routineRunsFetchSeq
        }
        guard let encodedId = Self.encodePathSegment(routineId),
              var comps = URLComponents(url: snap.context.baseURL.appendingPathComponent("api/routines/\(encodedId)/runs"), resolvingAgainstBaseURL: false) else {
            return nil
        }
        comps.queryItems = [URLQueryItem(name: "limit", value: String(max(1, min(100, limit))))]
        guard let url = comps.url else { return nil }
        let req = Self.makeAuthenticatedGet(url: url, context: snap.context)
        do {
            let (data, resp) = try await snap.context.session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(code),
                  let decoded = try? JSONDecoder().decode(RoutineRunsResponseModel.self, from: data) else {
                return nil
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.currentHostSwitchGen == hostGen, self.originString == snap.context.origin, let s = self.state else { return }
                let allowed = self.stateLock.withLock { () -> Bool in
                    guard self.hostSwitchGen == hostGen,
                          myRunsGen > (self.lastAppliedRoutineRunsFetchGenById[routineId] ?? 0) else {
                        return false
                    }
                    self.lastAppliedRoutineRunsFetchGenById[routineId] = myRunsGen
                    return true
                }
                guard allowed else { return }
                s.routineRecentRunsById[routineId] = decoded.runs
                s.markDirty()
            }
            return decoded.runs
        } catch {
            return nil
        }
    }

    internal func scheduleDebouncedRoutinesRefresh() {
        let captured = snapshotRequestContextWithHostGen()
        let pinnedHostGen = captured.hostGen
        let pinnedOrigin = captured.context.origin
        let prevTask: Task<Void, Never>? = stateLock.withLock {
            let old = routinesDebounceTask
            routinesDebounceTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 120_000_000)
                guard !Task.isCancelled, let self else { return }
                guard self.currentHostSwitchGen == pinnedHostGen, self.originString == pinnedOrigin else { return }
                _ = await self.fetchRoutines()
            }
            return old
        }
        prevTask?.cancel()
    }

    private static func extractRoutineError(data: Data, decodedError: String?, fallback: String) -> String {
        if let err = decodedError?.trimmingCharacters(in: .whitespacesAndNewlines), !err.isEmpty {
            return err
        }
        if let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let err = (obj["error"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !err.isEmpty {
            return err
        }
        return fallback
    }
}
