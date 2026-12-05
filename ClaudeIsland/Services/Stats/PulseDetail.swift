//
//  PulseDetail.swift
//  ClaudeIsland
//
//  Contenu du panneau étendu de la pulsation, calculé par PulseMonitor (seulement
//  quand le panneau est ouvert) à partir des appels API de la journée :
//    • historique 30 min (tranches de 15 s) pour l'échelle log fixe ;
//    • parallélisme (1 min / 5 min), pic du jour, journée, vitesse de génération ;
//    • qui consomme (1 min), décomposition du flux (5 min), taximètre.
//  Mêmes conventions que la mini-vue : tokens = input + cache_creation + output,
//  étalés sur la durée de chaque appel.
//

import Foundation

nonisolated struct PulseDetail: Equatable, Sendable {
    struct SessionRate: Equatable, Identifiable, Sendable {
        let id: String
        let project: String
        let title: String?
        let accountId: String
        let subagents: Int
        let family: ModelFamily
        let rate: Double
    }

    struct FamilyValue: Equatable, Identifiable, Sendable {
        var id: ModelFamily { family }
        let family: ModelFamily
        let value: Double
    }

    /// Historique : toujours 30 min ; le nombre de barres suit la largeur du panneau.
    static let historySpan: TimeInterval = 1800
    /// Nombres de barres possibles (tranches de 15, 12, 10, 8, 7,5, 6 et 5 s).
    static let historyCounts = [120, 150, 180, 225, 240, 300, 360]
    static let nowWindow: TimeInterval = 60  // « qui consomme », sessions actives
    static let flowWindow: TimeInterval = 300 // décomposition, appels/min, €/h
    static let generationWindow: TimeInterval = 1800

    // Historique (t/s moyen par tranche de 15 s)
    var historyFirst = 0
    var history: [Double] = []
    // Parallélisme
    var activeSessions = 0
    var activeSubagents = 0
    var callsPerMinute = 0.0
    var medianCallSeconds: Double?
    // Pic du jour (moyenne glissante 20 s, comme le chiffre)
    var dayPeak = 0.0
    var dayPeakAt: Date?
    // Journée (UTC, comme le compteur du jour)
    var activeSeconds = 0.0
    var dayTokens = 0.0
    var busiestHour: Int?
    // Vitesse de génération : tokens de sortie / durée de l'appel, médiane par famille
    var generation: [FamilyValue] = []
    // Qui consomme maintenant
    var top: [SessionRate] = []
    var othersRate = 0.0
    // Décomposition du flux (t/s sur 5 min)
    var mixInput = 0.0
    var mixWrite = 0.0
    var mixOutput = 0.0
    var families: [FamilyValue] = []
    // Taximètre
    var costPerHourUSD = 0.0
    var costLastHourUSD = 0.0
    var costTodayUSD = 0.0
    var cacheReadRatio: Double?

    var avgActiveRate: Double { activeSeconds > 0 ? dayTokens / activeSeconds : 0 }
}

/// Agrégats de la journée, coûteux (grille de 2 s) : recalculés toutes les 5 s.
nonisolated struct PulseDayStats: Sendable {
    var computedAt: Date
    var peak = 0.0
    var peakAt: Date?
    var activeSeconds = 0.0
    var tokens = 0.0
    var busiestHour: Int?
}

nonisolated enum PulseDetailBuilder {
    /// Minuit UTC du jour (les jours UTC sont alignés sur l'époque Unix).
    static func utcDayStart(_ now: Date) -> Date {
        Date(timeIntervalSince1970: (now.timeIntervalSince1970 / 86400).rounded(.down) * 86400)
    }

    /// Part d'un événement [s, f] dans [a, b) (fraction 0…1).
    @inline(__always)
    private static func fraction(_ s: Double, _ f: Double, _ a: Double, _ b: Double) -> Double {
        let d = f - s
        guard d > 0.001 else { return (f >= a && f < b) ? 1 : 0 }
        let overlap = min(b, f) - max(a, s)
        return overlap > 0 ? overlap / d : 0
    }

    // MARK: - Détail courant

    static func build(_ data: TodayTokensCache.PulseData, now: Date, idsByUuid: [String: String],
                      pricing: ModelPricing, day: [String: PulseDayStats],
                      historyCount: Int) -> [String: PulseDetail] {
        let historyBucket = PulseDetail.historySpan / Double(historyCount)
        let scopes = ClaudeAccount.all.map(\.id) + ["all"]
        let defaultId = ClaudeAccount.all.first?.id ?? ClaudeAccount.primary.id
        let t = now.timeIntervalSinceReferenceDate
        let dayStart = utcDayStart(now).timeIntervalSinceReferenceDate
        let hCurrent = Int((t / historyBucket).rounded(.down))
        let hFirst = hCurrent - historyCount + 1
        let hStart = Double(hFirst) * historyBucket

        final class Acc {
            var detail = PulseDetail()
            init(historyCount: Int) { detail.history = Array(repeating: 0, count: historyCount) }
            var sessionTokens: [String: Double] = [:]
            var sessionAgents: [String: Set<String>] = [:]
            var sessionFamilies: [String: [ModelFamily: Double]] = [:]
            var sessionAccount: [String: String] = [:]
            var activeSessions = Set<String>()
            var activeAgents = Set<String>()
            var calls = 0
            var durations: [Double] = []
            var generation: [ModelFamily: [Double]] = [:]
            var families: [ModelFamily: Double] = [:]
            var cost5 = 0.0
            var read60 = 0.0
            var prompt60 = 0.0
        }
        var accs: [String: Acc] = [:]
        for scope in scopes { accs[scope] = Acc(historyCount: historyCount) }
        var familyOf: [String: ModelFamily] = [:]
        var priceOf: [String: ModelPrice?] = [:]   // recherche de tarif une fois par modèle

        for e in data.events {
            let s = e.start.timeIntervalSinceReferenceDate
            let f = e.end.timeIntervalSinceReferenceDate
            let id = idsByUuid[e.accountUuid] ?? defaultId
            let family: ModelFamily
            if let known = familyOf[e.model] { family = known } else {
                family = ModelInfo.parse(e.model).family
                familyOf[e.model] = family
            }
            let price: ModelPrice?
            if let known = priceOf[e.model] { price = known } else {
                price = pricing.price(for: e.model)
                priceOf[e.model] = .some(price)
            }
            let cost = e.costUSD(pricing, price: price)
            let duration = f - s
            let tokens = Double(e.tokens)

            let fHour = fraction(s, f, t - 3600, t + 1)
            let fFlow = fraction(s, f, t - PulseDetail.flowWindow, t + 1)
            let fNow = fraction(s, f, t - PulseDetail.nowWindow, t + 1)

            for scope in [id, "all"] {
                guard let acc = accs[scope] else { continue }
                if f >= dayStart { acc.detail.costTodayUSD += cost }
                if fHour > 0 {
                    acc.detail.costLastHourUSD += cost * fHour
                    acc.read60 += Double(e.read) * fHour
                    acc.prompt60 += Double(e.input + e.write5m + e.write1h + e.read) * fHour
                }
                if fFlow > 0 {
                    acc.cost5 += cost * fFlow
                    acc.detail.mixInput += Double(e.input) * fFlow
                    acc.detail.mixWrite += Double(e.write5m + e.write1h) * fFlow
                    acc.detail.mixOutput += Double(e.output) * fFlow
                    acc.families[family, default: 0] += tokens * fFlow
                }
                if !e.isDelta, f >= t - PulseDetail.flowWindow {
                    acc.calls += 1
                    if duration > 0.5 { acc.durations.append(duration) }
                }
                if !e.isDelta, f >= t - PulseDetail.generationWindow, e.output >= 50, duration >= 0.5 {
                    acc.generation[family, default: []].append(Double(e.output) / duration)
                }
                if fNow > 0 {
                    acc.activeSessions.insert(e.session)
                    if e.isSubagent {
                        acc.activeAgents.insert(e.agent)
                        acc.sessionAgents[e.session, default: []].insert(e.agent)
                    }
                    acc.sessionTokens[e.session, default: 0] += tokens * fNow
                    acc.sessionFamilies[e.session, default: [:]][family, default: 0] += tokens * fNow
                    acc.sessionAccount[e.session] = id
                }
                if f >= hStart {
                    let lo = max(hFirst, Int((s / historyBucket).rounded(.down)))
                    let hi = min(hCurrent, Int((f / historyBucket).rounded(.down)))
                    if lo <= hi {
                        for b in lo...hi {
                            let a = Double(b) * historyBucket
                            acc.detail.history[b - hFirst] += tokens * fraction(s, f, a, a + historyBucket)
                        }
                    }
                }
            }
        }

        let elapsedInCurrent = max(1, t - Double(hCurrent) * historyBucket)
        var out: [String: PulseDetail] = [:]
        for (scope, acc) in accs {
            var d = acc.detail
            d.historyFirst = hFirst
            d.history = d.history.enumerated().map { i, v in
                let rate = v / (i == historyCount - 1 ? elapsedInCurrent : historyBucket)
                return (rate * 10).rounded() / 10
            }
            d.activeSessions = acc.activeSessions.count
            d.activeSubagents = acc.activeAgents.count
            d.callsPerMinute = Double(acc.calls) / (PulseDetail.flowWindow / 60)
            d.medianCallSeconds = median(acc.durations)
            d.generation = ModelFamily.allCases.compactMap { fam in
                guard let speeds = acc.generation[fam], speeds.count >= 3, let m = median(speeds) else { return nil }
                return PulseDetail.FamilyValue(family: fam, value: m.rounded())
            }
            d.families = ModelFamily.allCases.compactMap { fam in
                guard let v = acc.families[fam], v > 0 else { return nil }
                return PulseDetail.FamilyValue(family: fam, value: round1(v / PulseDetail.flowWindow))
            }
            d.mixInput = round1(d.mixInput / PulseDetail.flowWindow)
            d.mixWrite = round1(d.mixWrite / PulseDetail.flowWindow)
            d.mixOutput = round1(d.mixOutput / PulseDetail.flowWindow)
            d.costPerHourUSD = round3(acc.cost5 * 3600 / PulseDetail.flowWindow)
            d.costLastHourUSD = round3(d.costLastHourUSD)
            d.costTodayUSD = round3(d.costTodayUSD)
            d.cacheReadRatio = acc.prompt60 > 0 ? round3(acc.read60 / acc.prompt60) : nil

            let ranked = acc.sessionTokens.sorted { $0.value > $1.value }
            d.top = ranked.prefix(5).map { session, tokens in
                let info = data.sessions[session]
                let family = acc.sessionFamilies[session]?.max { $0.value < $1.value }?.key ?? .other
                return PulseDetail.SessionRate(
                    id: session,
                    project: projectName(session: session, cwd: info?.cwd),
                    title: info?.title,
                    accountId: acc.sessionAccount[session] ?? defaultId,
                    subagents: acc.sessionAgents[session]?.count ?? 0,
                    family: family,
                    rate: round1(tokens / PulseDetail.nowWindow)
                )
            }
            d.othersRate = round1(ranked.dropFirst(5).reduce(0) { $0 + $1.value } / PulseDetail.nowWindow)

            if let ds = day[scope] {
                d.dayPeak = ds.peak
                d.dayPeakAt = ds.peakAt
                d.activeSeconds = ds.activeSeconds
                d.dayTokens = ds.tokens
                d.busiestHour = ds.busiestHour
            }
            out[scope] = d
        }
        return out
    }

    // MARK: - Journée (grille de 2 s depuis minuit UTC)

    static func dayStats(_ events: [TodayTokensCache.PulseEvent], now: Date,
                         idsByUuid: [String: String]) -> [String: PulseDayStats] {
        let scopes = ClaudeAccount.all.map(\.id) + ["all"]
        let defaultId = ClaudeAccount.all.first?.id ?? ClaudeAccount.primary.id
        let bucket = PulseMonitor.bucketSeconds
        let window = Int(PulseMonitor.rateWindow / bucket)
        let dayStart = utcDayStart(now).timeIntervalSinceReferenceDate
        let t = now.timeIntervalSinceReferenceDate
        let n = max(1, Int(((t - dayStart) / bucket).rounded(.up)) + 1)
        var grids: [String: [Double]] = [:]
        for scope in scopes { grids[scope] = Array(repeating: 0, count: n) }

        for e in events {
            let f = e.end.timeIntervalSinceReferenceDate
            guard f >= dayStart else { continue }
            let s = max(dayStart, e.start.timeIntervalSinceReferenceDate)
            let id = idsByUuid[e.accountUuid] ?? defaultId
            let tokens = Double(e.tokens)
            let lo = max(0, Int(((s - dayStart) / bucket).rounded(.down)))
            let hi = min(n - 1, Int(((f - dayStart) / bucket).rounded(.down)))
            guard lo <= hi else { continue }
            for b in lo...hi {
                let a = dayStart + Double(b) * bucket
                let v = tokens * fraction(e.start.timeIntervalSinceReferenceDate, f, a, a + bucket)
                guard v > 0 else { continue }
                grids[id, default: Array(repeating: 0, count: n)][b] += v
                grids["all"]![b] += v
            }
        }

        let tz = Double(TimeZone.current.secondsFromGMT(for: now))
        var out: [String: PulseDayStats] = [:]
        for (scope, g) in grids {
            var st = PulseDayStats(computedAt: now)
            var sum = 0.0
            var hours = Array(repeating: 0.0, count: 24)
            for (b, v) in g.enumerated() {
                sum += v
                if b >= window { sum -= g[b - window] }
                let rate = sum / PulseMonitor.rateWindow
                if rate > st.peak {
                    st.peak = rate
                    st.peakAt = Date(timeIntervalSinceReferenceDate: dayStart + Double(b + 1) * bucket)
                }
                if v > 0 {
                    st.activeSeconds += bucket
                    st.tokens += v
                    let local = dayStart + Double(b) * bucket + tz
                    let hour = Int((local / 3600).rounded(.down)) % 24
                    hours[(hour + 24) % 24] += v
                }
            }
            st.peak = round1(st.peak)
            if let best = hours.indices.max(by: { hours[$0] < hours[$1] }), hours[best] > 0 {
                st.busiestHour = best
            }
            out[scope] = st
        }
        return out
    }

    // MARK: - Outils

    /// Nom du projet : dernier composant du dossier de travail ; à défaut, nom du
    /// dossier du transcript (chemin encodé, « -Users-…-Projet »).
    static func projectName(session: String, cwd: String?) -> String {
        if let cwd, !cwd.isEmpty { return (cwd as NSString).lastPathComponent }
        let dir = ((session as NSString).deletingLastPathComponent as NSString).lastPathComponent
        let home = FileManager.default.homeDirectoryForCurrentUser.path.replacingOccurrences(of: "/", with: "-")
        let trimmed = dir.hasPrefix(home + "-") ? String(dir.dropFirst(home.count + 1)) : dir
        return trimmed.isEmpty ? "~" : trimmed
    }

    private static func median(_ xs: [Double]) -> Double? {
        guard !xs.isEmpty else { return nil }
        let sorted = xs.sorted()
        let mid = sorted.count / 2
        return sorted.count % 2 == 0 ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
    }

    private static func round1(_ v: Double) -> Double { (v * 10).rounded() / 10 }
    private static func round3(_ v: Double) -> Double { (v * 1000).rounded() / 1000 }
}
