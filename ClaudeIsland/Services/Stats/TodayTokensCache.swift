//
//  TodayTokensCache.swift
//  ClaudeIsland
//
//  Cache incrémental du compteur « tokens du jour » calculé à partir des JSONL.
//
//  Avant (17/09/2026) : à chaque rafraîchissement des ailes (120 s), StatsReader
//  parcourait ~6 000 répertoires / 25 000 fichiers (≈0,3 s) puis relisait et
//  reparsait intégralement les ~30 Mo de JSONL du jour (≈0,8 s) — 42 % du CPU
//  de l'app. Ici :
//    • le parcours complet n'a lieu qu'au démarrage, au changement de jour UTC,
//      toutes les 30 min par sécurité, ou si FSEvents signale une perte
//      d'événements ; entre-temps, seuls les fichiers signalés modifiés par
//      FSEvents (et ceux déjà connus du jour) sont re-statés ;
//    • chaque fichier n'est reparsé qu'à partir de l'offset déjà traité (les
//      JSONL sont en append seul) ; un fichier inchangé (taille + mtime) n'est
//      pas relu.
//
//  Sémantique alignée sur refresh-claude-stats.mjs : par message.id (ou
//  fichier|timestamp), input/cache comptés une fois et output = valeur finale
//  (max). Depuis le 23/09/2026 : tokens = input + cache_creation + output
//  (intensité, lectures de cache exclues) et coût équivalent API (USD, tarifs
//  ModelPricing, lectures de cache incluses).
//
//  Pulsation (04/12/2026) : chaque appel API nouvellement vu produit un
//  PulseEvent (tokens étalés de la ligne précédente du fichier — requête ou
//  résultat d'outil — jusqu'à la réponse), consommé par PulseMonitor (débit
//  tokens/s des ailes). pulse() ne traite que les fichiers signalés par FSEvents.
//

import Foundation
import os.log

nonisolated final class TodayTokensCache: @unchecked Sendable {
    static let shared = TodayTokensCache()

    private static let logger = Logger(subsystem: "com.claudeisland", category: "TodayTokensCache")

    /// Parcours complet de secours (rattrape un fichier ancien repris aujourd'hui
    /// sans événement reçu, ou toute désynchronisation).
    private static let fullWalkInterval: TimeInterval = 30 * 60

    struct Usage {
        var model: String
        var input: Int
        var write5m: Int
        var write1h: Int
        var read: Int
        var output: Int
        var webSearches: Int
        var fast: Bool
        /// Compte (accountUuid de la dernière ligne session-owner du fichier) ; nil = inconnu.
        var accountUuid: String?

        var tokens: Int { input + write5m + write1h + output }
        func costUSD(_ pricing: ModelPricing) -> Double {
            pricing.costUSD(model: model, input: input, write5m: write5m, write1h: write1h,
                            read: read, output: output, webSearches: webSearches, fast: fast)
        }
    }

    struct Today: Sendable {
        let tokens: Int
        let costUSD: Double
        /// Ventilation par accountUuid ("" = inconnu : vieux fichier, sous-agent orphelin).
        var byAccountUuid: [String: AccountToday] = [:]
    }

    struct AccountToday: Sendable {
        var tokens: Int = 0
        var costUSD: Double = 0
    }

    /// Un appel API (ou le surcroît de sortie d'un appel déjà vu), étalé sur sa durée.
    struct PulseEvent: Sendable {
        let start: Date
        let end: Date
        /// input + cache_creation + output, même définition que le compteur du jour
        let tokens: Int
        /// "" = inconnu
        let accountUuid: String
        /// Transcript de la session principale (sous-agent → session parente)
        let session: String
        /// Transcript qui a produit l'appel (le sous-agent lui-même le cas échéant)
        let agent: String
        let isSubagent: Bool
        let model: String
        /// Détail des tokens de l'événement (pour un surcroît de sortie : output seul)
        let input: Int
        let write5m: Int
        let write1h: Int
        let read: Int
        let output: Int
        let webSearches: Int
        let fast: Bool
        /// Surcroît de sortie d'un appel déjà vu (pas un nouvel appel)
        let isDelta: Bool

        func costUSD(_ pricing: ModelPricing, price: ModelPrice?) -> Double {
            guard let price else { return 0 }
            return pricing.costUSD(price: price, input: input, write5m: write5m, write1h: write1h,
                                   read: read, output: output, webSearches: webSearches, fast: fast)
        }
    }

    /// Session principale : dossier de travail et titre (lignes ai-title).
    struct PulseSessionInfo: Sendable, Equatable {
        var cwd: String?
        var title: String?
    }

    struct PulseData: Sendable {
        let events: [PulseEvent]
        /// Par transcript (session principale ou sous-agent)
        let sessions: [String: PulseSessionInfo]
    }

    /// Événements conservés : la journée UTC entière (panneau étendu : journée, pic du
    /// jour), et au moins les 35 dernières minutes (historique de 30 min après minuit UTC).
    static let pulseRecentRetention: TimeInterval = 35 * 60
    /// Durée maximale prêtée à un appel (ligne précédente très ancienne : reprise de session).
    private static let pulseMaxCallDuration: TimeInterval = 5 * 60

    /// Appel trouvé par parseTail (nouvelle clé, ou sortie revue à la hausse).
    private struct ParsedCall {
        let key: String
        let usage: Usage
        let start: Date?
        let end: Date
    }

    private struct FileState {
        var size: UInt64
        var mtime: Date
        /// Octets déjà parsés (toujours juste après un « \n »)
        var parsedOffset: UInt64
        /// Blocs usage du jour trouvés dans ce fichier, par clé de dédup
        var usage: [String: Usage]
        /// accountUuid de la dernière ligne session-owner lue (compte courant du fichier)
        var owner: String? = nil
        /// Horodatage de la dernière ligne lue (début présumé de l'appel suivant)
        var lastTimestamp: Date? = nil
        /// Dossier de travail (premier « cwd » lu) et titre de session (dernière ligne ai-title)
        var cwd: String? = nil
        var title: String? = nil
    }

    private let lock = NSLock()
    private var dayPrefix = ""
    private var files: [String: FileState] = [:]
    private var dirtyPaths: Set<String> = []
    private var needsFullWalk = true
    private var lastFullWalk: Date?
    private var stream: FSEventStreamRef?
    private let eventQueue = DispatchQueue(label: "com.claudeisland.today-tokens-fsevents")
    /// Dédup globale de la pulsation : clé → sortie déjà comptée (vidée au changement de jour).
    private var pulseOutput: [String: Int] = [:]
    private var pulseEvents: [PulseEvent] = []
    private var pulseSessions: [String: PulseSessionInfo] = [:]

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoFormatterNoFraction = ISO8601DateFormatter()

    private static func parseISO(_ s: String) -> Date? {
        isoFormatter.date(from: s) ?? isoFormatterNoFraction.date(from: s)
    }

    private static let utcDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = TimeZone(identifier: "UTC")
        return f
    }()

    /// Racines scannées : sessions CLI (Mac + miroir VM) et sessions Desktop local-agent-mode.
    static let roots: [URL] = {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            home.appendingPathComponent(".claude/projects"),
            home.appendingPathComponent(".claude-island/projects"),
            home.appendingPathComponent("Library/Application Support/Claude/local-agent-mode-sessions"),
        ]
    }()

    private init() {}

    // MARK: - API

    /// Tokens (input + cache_creation + output final) et coût API des blocs usage
    /// datés d'aujourd'hui (UTC). `pricing` : table lue dans stats-cache.json.
    func today(pricing: ModelPricing) -> Today {
        lock.lock(); defer { lock.unlock() }

        let now = Date()
        let (prefix, todayStart) = prepareLocked(now: now)

        let candidates: Set<String>
        let fullWalk = needsFullWalk || (lastFullWalk.map { now.timeIntervalSince($0) > Self.fullWalkInterval } ?? true)
        if fullWalk {
            candidates = fullWalkLocked(now: now, todayStart: todayStart)
        } else {
            candidates = Set(files.keys).union(dirtyPaths)
            dirtyPaths.removeAll()
        }

        let t0 = CFAbsoluteTimeGetCurrent()
        let reparsed = processLocked(candidates, prefix: prefix, todayStart: todayStart, now: now)
        // Agrégation globale : input une fois, output = max (indépendant de l'ordre)
        var merged: [String: Usage] = [:]
        for state in files.values {
            for (key, u) in state.usage {
                if var m = merged[key] {
                    m.output = max(m.output, u.output)
                    merged[key] = m
                } else {
                    merged[key] = u
                }
            }
        }
        let total = merged.values.reduce(0) { $0 + $1.tokens }
        let cost = merged.values.reduce(0) { $0 + $1.costUSD(pricing) }
        // Ventilation par compte. Un sous-agent (pas de ligne session-owner) prend le
        // compte de sa session parente <dossier>/<session>.jsonl.
        var parentOwner: [String: String] = [:]
        for path in files.keys where path.contains("/subagents/") {
            if let range = path.range(of: "/subagents/") {
                let parent = String(path[..<range.lowerBound]) + ".jsonl"
                if let owner = files[parent]?.owner { parentOwner[path] = owner }
            }
        }
        var byAccount: [String: AccountToday] = [:]
        var seen = Set<String>()
        for (path, state) in files {
            for (key, u) in state.usage where !seen.contains(key) {
                seen.insert(key)
                guard let m = merged[key] else { continue }
                let uuid = u.accountUuid ?? parentOwner[path] ?? ""
                byAccount[uuid, default: AccountToday()].tokens += m.tokens
                byAccount[uuid, default: AccountToday()].costUSD += m.costUSD(pricing)
            }
        }

        let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        Self.logger.debug("todayTokens=\(total) cost=\(cost, format: .fixed(precision: 2)) files=\(self.files.count) reparsed=\(reparsed) fullWalk=\(fullWalk) \(ms, format: .fixed(precision: 1))ms")
        return Today(tokens: total, costUSD: cost, byAccountUuid: byAccount)
    }

    /// Appels API de la journée UTC (et des 35 dernières minutes). Léger : ne relit que
    /// les fichiers signalés par FSEvents depuis le dernier passage (parcours complet
    /// seulement au premier appel ou après une perte d'événements).
    func pulse() -> PulseData {
        lock.lock(); defer { lock.unlock() }

        let now = Date()
        let (prefix, todayStart) = prepareLocked(now: now)
        let candidates: Set<String>
        if needsFullWalk {
            candidates = fullWalkLocked(now: now, todayStart: todayStart)
        } else {
            candidates = dirtyPaths
            dirtyPaths.removeAll()
        }
        if !candidates.isEmpty {
            processLocked(candidates, prefix: prefix, todayStart: todayStart, now: now)
        }
        let horizon = pulseHorizon(now)
        pulseEvents.removeAll { $0.end < horizon }
        return PulseData(events: pulseEvents, sessions: pulseSessions)
    }

    /// Début de la journée UTC, ou 35 min plus tôt si minuit UTC est plus proche.
    private func pulseHorizon(_ now: Date) -> Date {
        return min(PulseDetailBuilder.utcDayStart(now), now.addingTimeInterval(-Self.pulseRecentRetention))
    }

    // MARK: - Étapes communes (verrou tenu)

    /// Flux FSEvents, changement de jour UTC. Renvoie le préfixe du jour et le
    /// début du jour local (pré-filtre mtime volontairement permissif : minuit local
    /// ≤ début du jour UTC en CEST ; le filtre fin se fait sur le préfixe de timestamp).
    private func prepareLocked(now: Date) -> (prefix: String, todayStart: Date) {
        startStreamIfNeeded()
        let prefix = Self.utcDateFormatter.string(from: now)
        if prefix != dayPrefix {
            dayPrefix = prefix
            files.removeAll()
            dirtyPaths.removeAll()
            pulseOutput.removeAll()
            needsFullWalk = true
        }
        return (prefix, Calendar.current.startOfDay(for: now))
    }

    private func fullWalkLocked(now: Date, todayStart: Date) -> Set<String> {
        var found = Set<String>()
        for root in Self.roots { Self.walk(root, todayStart: todayStart, into: &found) }
        // Fichiers disparus ou plus « du jour »
        for path in files.keys where !found.contains(path) { files.removeValue(forKey: path) }
        dirtyPaths.removeAll()
        needsFullWalk = false
        lastFullWalk = now
        return found
    }

    /// Re-state les candidats, reparse la fin des fichiers modifiés et alimente la pulsation.
    @discardableResult
    private func processLocked(_ candidates: Set<String>, prefix: String, todayStart: Date, now: Date) -> Int {
        var reparsed = 0
        let horizon = pulseHorizon(now)
        // Sessions principales d'abord : un sous-agent prend le compte (ligne
        // session-owner) de sa session parente, qui doit donc être déjà lue.
        let ordered: [String] = Array(candidates).sorted { a, b in
            !a.contains("/subagents/") && b.contains("/subagents/")
        }
        for path in ordered {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                  let size = (attrs[.size] as? NSNumber)?.uint64Value,
                  let mtime = attrs[.modificationDate] as? Date else {
                files.removeValue(forKey: path)
                continue
            }
            guard mtime >= todayStart else {
                files.removeValue(forKey: path)
                continue
            }
            if let cached = files[path], cached.size == size, cached.mtime == mtime {
                continue
            }
            var state: FileState
            if let cached = files[path], size >= cached.size, cached.parsedOffset <= size {
                state = cached   // append seul : on repart de l'offset connu
            } else {
                state = FileState(size: 0, mtime: mtime, parsedOffset: 0, usage: [:])
            }
            let calls = Self.parseTail(path: path, from: &state, todayPrefix: prefix)
            state.size = size
            state.mtime = mtime
            files[path] = state
            reparsed += 1
            if state.cwd != nil || state.title != nil {
                let info = PulseSessionInfo(cwd: state.cwd, title: state.title)
                if pulseSessions[path] != info { pulseSessions[path] = info }
            }
            if !calls.isEmpty { recordPulse(calls, path: path, horizon: horizon) }
        }
        return reparsed
    }

    /// Dédup globale (input une fois, sortie au maximum, comme le compteur du jour) ;
    /// seuls les appels terminés dans la fenêtre de rétention deviennent des événements.
    private func recordPulse(_ calls: [ParsedCall], path: String, horizon: Date) {
        var parentOwner: String?? = nil   // résolu à la demande (sous-agent → session parente)
        let session: String
        if let range = path.range(of: "/subagents/") {
            session = String(path[..<range.lowerBound]) + ".jsonl"
        } else {
            session = path
        }
        let isSubagent = session != path
        for call in calls {
            let previous = pulseOutput[call.key]
            let tokens: Int
            if let previous {
                guard call.usage.output > previous else { continue }
                tokens = call.usage.output - previous
            } else {
                tokens = call.usage.tokens
            }
            pulseOutput[call.key] = max(previous ?? 0, call.usage.output)
            guard tokens > 0, call.end >= horizon else { continue }
            var start = call.start ?? call.end
            if start > call.end { start = call.end }
            start = max(start, call.end.addingTimeInterval(-Self.pulseMaxCallDuration))
            var uuid = call.usage.accountUuid
            if uuid == nil {
                if parentOwner == nil {
                    if let range = path.range(of: "/subagents/") {
                        parentOwner = .some(files[String(path[..<range.lowerBound]) + ".jsonl"]?.owner)
                    } else {
                        parentOwner = .some(nil)
                    }
                }
                uuid = parentOwner ?? nil
            }
            let u = call.usage
            let isDelta = previous != nil
            pulseEvents.append(PulseEvent(
                start: start, end: call.end, tokens: tokens, accountUuid: uuid ?? "",
                session: session, agent: path, isSubagent: isSubagent, model: u.model,
                input: isDelta ? 0 : u.input, write5m: isDelta ? 0 : u.write5m,
                write1h: isDelta ? 0 : u.write1h, read: isDelta ? 0 : u.read,
                output: tokens - (isDelta ? 0 : u.input + u.write5m + u.write1h),
                webSearches: isDelta ? 0 : u.webSearches, fast: u.fast, isDelta: isDelta
            ))
        }
    }

    // MARK: - Parcours

    private static func walk(_ dir: URL, todayStart: Date, into found: inout Set<String>) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey]) else {
            return
        }
        for item in items {
            let rv = try? item.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey])
            if rv?.isDirectory == true {
                walk(item, todayStart: todayStart, into: &found)
            } else if item.pathExtension == "jsonl", let mtime = rv?.contentModificationDate, mtime >= todayStart {
                found.insert(item.path)
            }
        }
    }

    // MARK: - Parsing incrémental

    /// Parse les lignes complètes ajoutées depuis `state.parsedOffset` et met à jour `state`.
    /// Renvoie les appels du jour nouveaux pour ce fichier (ou dont la sortie a augmenté).
    private static func parseTail(path: String, from state: inout FileState, todayPrefix: String) -> [ParsedCall] {
        var calls: [ParsedCall] = []
        guard let handle = FileHandle(forReadingAtPath: path) else { return calls }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: state.parsedOffset)) != nil,
              let data = try? handle.readToEnd(), !data.isEmpty else { return calls }

        // Ne traiter que jusqu'au dernier « \n » : la dernière ligne peut être en cours d'écriture.
        guard let lastNewline = data.lastIndex(of: 0x0A) else { return calls }
        let complete = data[data.startIndex...lastNewline]
        state.parsedOffset += UInt64(complete.count)

        let needleAssistant = "\"assistant\"".utf8, needleUsage = "\"usage\"".utf8
        let needleOwner = "\"session-owner\"".utf8
        var lineStart = complete.startIndex
        while lineStart < complete.endIndex {
            let lineEnd = complete[lineStart...].firstIndex(of: 0x0A) ?? complete.endIndex
            let line = complete[lineStart..<lineEnd]
            lineStart = lineEnd + 1
            guard !line.isEmpty else { continue }
            if contains(line, needleOwner),
               let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
               obj["type"] as? String == "session-owner" {
                state.owner = obj["accountUuid"] as? String
                continue
            }
            guard contains(line, needleAssistant), contains(line, needleUsage) else {
                // Requête (prompt, résultat d'outil, api-request) : début de l'appel suivant.
                // Les lignes attachment/progress, écrites après la requête, ne comptent pas.
                switch firstType(line) {
                case "user", "api-request":
                    if let ts = topLevelTimestamp(line) { state.lastTimestamp = ts }
                    if state.cwd == nil { state.cwd = stringValue(line, key: "cwd") }
                case "ai-title":
                    if let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                       let title = obj["aiTitle"] as? String, !title.isEmpty {
                        state.title = title
                    }
                default:
                    break
                }
                continue
            }

            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  obj["type"] as? String == "assistant",
                  let timestamp = obj["timestamp"] as? String,
                  timestamp.hasPrefix(todayPrefix),
                  let message = obj["message"] as? [String: Any],
                  let model = message["model"] as? String,
                  let usage = message["usage"] as? [String: Any] else {
                if ["user", "api-request"].contains(firstType(line)), let ts = topLevelTimestamp(line) {
                    state.lastTimestamp = ts
                }
                continue
            }
            let end = parseISO(timestamp)
            let callStart = state.lastTimestamp
            if let end { state.lastTimestamp = end }

            let key: String
            if let mid = message["id"] as? String {
                key = "msg:\(mid)"
            } else {
                key = "\(path)|\(timestamp)"
            }
            let output = usage["output_tokens"] as? Int ?? 0
            if var existing = state.usage[key] {
                if output > existing.output, let end {
                    existing.output = output
                    calls.append(ParsedCall(key: key, usage: existing, start: callStart, end: end))
                }
                existing.output = max(existing.output, output)
                state.usage[key] = existing
            } else {
                // Répartition des écritures par TTL ; absente → tout en 5 min.
                let created = usage["cache_creation_input_tokens"] as? Int ?? 0
                let byTTL = usage["cache_creation"] as? [String: Any]
                let write1h = byTTL?["ephemeral_1h_input_tokens"] as? Int ?? 0
                let serverTools = usage["server_tool_use"] as? [String: Any]
                state.usage[key] = Usage(
                    model: model,
                    input: usage["input_tokens"] as? Int ?? 0,
                    write5m: max(0, created - write1h),
                    write1h: write1h,
                    read: usage["cache_read_input_tokens"] as? Int ?? 0,
                    output: output,
                    webSearches: serverTools?["web_search_requests"] as? Int ?? 0,
                    fast: usage["speed"] as? String == "fast",
                    accountUuid: state.owner
                )
                if let end, let u = state.usage[key] {
                    calls.append(ParsedCall(key: key, usage: u, start: callStart, end: end))
                }
            }
        }
        return calls
    }

    /// Type de la ligne = valeur de la première clé "type" (pour user, api-request,
    /// ai-title, c'est celle du niveau supérieur — vérifié sur les transcriptions 2.1.x).
    private static func firstType(_ line: Data.SubSequence) -> String? {
        stringValue(line, key: "type", maxLength: 32)
    }

    /// Valeur de la première occurrence de "key":"…" (sans échappement), sans décoder le JSON.
    private static func stringValue(_ line: Data.SubSequence, key: String, maxLength: Int = 1024) -> String? {
        let needle = Array("\"\(key)\":\"".utf8)
        return line.withUnsafeBytes { buf -> String? in
            let bytes = buf.bindMemory(to: UInt8.self)
            guard bytes.count > needle.count else { return nil }
            var i = 0
            while i <= bytes.count - needle.count {
                if bytes[i] == needle[0] {
                    var j = 1
                    while j < needle.count && bytes[i + j] == needle[j] { j += 1 }
                    if j == needle.count {
                        let from = i + needle.count
                        var to = from
                        while to < bytes.count && bytes[to] != 0x22 && bytes[to] != 0x5C && to - from < maxLength { to += 1 }
                        guard to < bytes.count, bytes[to] == 0x22 else { return nil }
                        return String(decoding: UnsafeBufferPointer(rebasing: bytes[from..<to]), as: UTF8.self)
                    }
                }
                i += 1
            }
            return nil
        }
    }

    /// Horodatage de premier niveau d'une ligne, sans décoder le JSON : première
    /// occurrence de "timestamp":"…" (les JSON imbriqués dans du texte sont échappés).
    private static func topLevelTimestamp(_ line: Data.SubSequence) -> Date? {
        let needle = Array("\"timestamp\":\"".utf8)
        return line.withUnsafeBytes { buf -> Date? in
            let bytes = buf.bindMemory(to: UInt8.self)
            guard bytes.count >= needle.count + 20 else { return nil }
            var i = 0
            let last = bytes.count - needle.count
            while i <= last {
                if bytes[i] == needle[0] {
                    var j = 1
                    while j < needle.count && bytes[i + j] == needle[j] { j += 1 }
                    if j == needle.count {
                        let from = i + needle.count
                        var to = from
                        while to < bytes.count && bytes[to] != 0x22 && to - from < 40 { to += 1 }
                        guard to < bytes.count, bytes[to] == 0x22 else { return nil }
                        let s = String(decoding: UnsafeBufferPointer(rebasing: bytes[from..<to]), as: UTF8.self)
                        return parseISO(s)
                    }
                }
                i += 1
            }
            return nil
        }
    }

    private static func contains(_ line: Data.SubSequence, _ needle: String.UTF8View) -> Bool {
        let n = Array(needle)
        guard n.count <= line.count else { return false }
        return line.withUnsafeBytes { buf -> Bool in
            let bytes = buf.bindMemory(to: UInt8.self)
            var i = 0
            let last = bytes.count - n.count
            while i <= last {
                if bytes[i] == n[0] {
                    var j = 1
                    while j < n.count && bytes[i + j] == n[j] { j += 1 }
                    if j == n.count { return true }
                }
                i += 1
            }
            return false
        }
    }

    // MARK: - FSEvents

    private func startStreamIfNeeded() {
        guard stream == nil else { return }
        let paths = Self.roots.filter { FileManager.default.fileExists(atPath: $0.path) }.map { $0.path }
        guard !paths.isEmpty else { return }

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, count, eventPaths, eventFlags, _ in
            guard let info else { return }
            let cache = Unmanaged<TodayTokensCache>.fromOpaque(info).takeUnretainedValue()
            guard let paths = unsafeBitCast(eventPaths, to: NSArray.self) as? [String] else { return }
            cache.handleEvents(paths: paths, flags: Array(UnsafeBufferPointer(start: eventFlags, count: count)))
        }
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagUseCFTypes)
        guard let s = FSEventStreamCreate(nil, callback, &context, paths as CFArray,
                                          FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1.0, flags) else {
            Self.logger.warning("FSEventStreamCreate failed — fallback: full walk at every refresh")
            return
        }
        FSEventStreamSetDispatchQueue(s, eventQueue)
        FSEventStreamStart(s)
        stream = s
    }

    private func handleEvents(paths: [String], flags: [FSEventStreamEventFlags]) {
        lock.lock(); defer { lock.unlock() }
        let rescan = UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged
                            | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagUserDropped
                            | kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount)
        for (path, flag) in zip(paths, flags) {
            if flag & rescan != 0 {
                needsFullWalk = true
            } else if path.hasSuffix(".jsonl") {
                dirtyPaths.insert(path)
            }
        }
    }
}
