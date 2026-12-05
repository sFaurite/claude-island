//
//  PulseMonitor.swift
//  ClaudeIsland
//
//  Pulsation d'activité (élément « pulse » de l'aile gauche) : débit en tokens/s
//  de tous les appels API de toutes les sessions (CLI Mac, miroir VM, Desktop,
//  sous-agents), ventilé par compte pour suivre le sélecteur I / II / Σ.
//
//  Source : TodayTokensCache.pulse() — chaque appel API y est un événement dont
//  les tokens (input + cache_creation + output, la définition du compteur du jour)
//  sont étalés de la ligne précédente du transcript (requête, résultat d'outil)
//  jusqu'à la réponse. Les lignes d'usage n'arrivent qu'en fin d'appel : le bord
//  droit de l'histogramme se complète donc à mesure que les appels se terminent.
//
//  Tempo :
//    • échantillonnage toutes les secondes (FSEvents à 1 s de latence) ;
//    • histogramme de 40 barres de 2 s (80 s d'historique), alignées sur l'horloge ;
//    • chiffre = moyenne glissante sur les 20 dernières secondes.
//
//  VU-mètre (04/12/2026) : niveau = le chiffre, sur une échelle log absolue de
//  10 t/s au record de débit jamais atteint (max du record historique calculé
//  par refresh-claude-stats.mjs — champ pulseRecord de stats-cache.json — et du
//  record vu en direct, conservé dans les préférences). Repère de crête : tenu
//  2 s puis redescend doucement (÷ 1,25 par seconde, soit une décade en ~10 s).
//  Niveau au-dessus du record : nouveau record, le mètre passe au rouge 3 s.
//

import Combine
import Foundation

nonisolated struct PulseSnapshot: Equatable {
    /// Indice absolu (temps / durée de barre) de la première barre : identifiant stable
    /// des barres, pour que l'histogramme défile au lieu de se redessiner.
    var firstBucket: Int = 0
    /// Débit moyen (tokens/s) de chaque barre, par id de compte et "all" (Σ).
    var bars: [String: [Double]] = [:]
    /// Débit courant (tokens/s, moyenne glissante), par id de compte et "all".
    var rate: [String: Double] = [:]

    func bars(for scope: String) -> [Double] {
        bars[scope] ?? Array(repeating: 0, count: PulseMonitor.barCount)
    }
    func rate(for scope: String) -> Double { rate[scope] ?? 0 }

    /// VU-mètre, par id de compte et "all".
    var meters: [String: PulseMeter] = [:]

    func meter(for scope: String) -> PulseMeter { meters[scope] ?? PulseMeter() }

    var isIdle: Bool {
        rate.values.allSatisfy { $0 == 0 } && bars.values.allSatisfy { $0.allSatisfy { $0 == 0 } }
            && meters.values.allSatisfy { $0.peak == 0 && !$0.hot }
    }
}

nonisolated struct PulseMeter: Equatable {
    /// Niveau courant (tokens/s) = le chiffre affiché
    var level: Double = 0
    /// Repère de crête (tokens/s)
    var peak: Double = 0
    /// Haut de l'échelle : record de débit (tokens/s)
    var record: Double = PulseMonitor.defaultRecord
    var recordAt: Date?
    /// Record battu à l'instant
    var hot = false

    /// Position (0…1) d'un débit sur l'échelle log [meterFloor, record].
    func position(_ rate: Double) -> Double {
        guard rate > PulseMonitor.meterFloor, record > PulseMonitor.meterFloor else { return 0 }
        return min(1, log(rate / PulseMonitor.meterFloor) / log(record / PulseMonitor.meterFloor))
    }
}

@MainActor
final class PulseMonitor: ObservableObject {
    static let shared = PulseMonitor()

    nonisolated static let sampleInterval: TimeInterval = 1
    nonisolated static let bucketSeconds: TimeInterval = 2
    nonisolated static let barCount = 40
    nonisolated static let rateWindow: TimeInterval = 20
    /// Bas de l'échelle log du VU-mètre
    nonisolated static let meterFloor: Double = 10
    /// Haut de l'échelle tant qu'aucun record n'est connu
    nonisolated static let defaultRecord: Double = 10_000
    nonisolated static let peakHold: TimeInterval = 2
    nonisolated static let peakFallPerSecond: Double = 1.25
    nonisolated static let hotDuration: TimeInterval = 3
    private nonisolated static let liveRecordKey = "pulseLiveRecord"

    @Published private(set) var snapshot = PulseSnapshot()
    /// Panneau étendu, par id de compte et "all" ; calculé seulement quand il est ouvert.
    @Published private(set) var detail: [String: PulseDetail] = [:]
    private var detailClients = 0

    private var clients = 0
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "com.claudeisland.pulse", qos: .utility)

    // Accès sur `queue` uniquement
    nonisolated(unsafe) private var idsByUuid: [String: String] = [:]
    nonisolated(unsafe) private var idsLoadedAt: Date?
    nonisolated(unsafe) private var lastSnapshot = PulseSnapshot()
    nonisolated(unsafe) private var peaks: [String: (value: Double, heldUntil: Date)] = [:]
    nonisolated(unsafe) private var hotUntil: [String: Date] = [:]
    /// Records historiques (stats-cache.json), relus toutes les 5 min
    nonisolated(unsafe) private var cacheRecords: [String: (rate: Double, at: Date?)] = [:]
    nonisolated(unsafe) private var cacheRecordsLoadedAt: Date?
    /// Records vus en direct (préférences)
    nonisolated(unsafe) private var liveRecords: [String: (rate: Double, at: Date?)] = PulseMonitor.loadLiveRecords()
    nonisolated(unsafe) private var pricing: ModelPricing = .empty
    nonisolated(unsafe) private var detailWanted = false
    nonisolated(unsafe) private var historyCount = 120
    nonisolated(unsafe) private var lastDetail: [String: PulseDetail] = [:]
    nonisolated(unsafe) private var dayStats: [String: PulseDayStats] = [:]

    private init() {}

    /// Une vue affichée = un client ; l'échantillonnage s'arrête quand plus aucune ne l'est.
    func start() {
        clients += 1
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: Self.sampleInterval, leeway: .milliseconds(100))
        t.setEventHandler { [weak self] in self?.sample() }
        t.resume()
        timer = t
    }

    func stop() {
        clients = max(0, clients - 1)
        guard clients == 0 else { return }
        timer?.cancel()
        timer = nil
    }

    /// Panneau étendu ouvert : calcul du détail à chaque échantillon.
    func startDetail() {
        detailClients += 1
        start()
        queue.async { [weak self] in
            self?.detailWanted = true
            self?.dayStats = [:]   // recalcul immédiat des agrégats du jour
        }
    }

    /// Nombre de barres de l'historique, selon la largeur du panneau.
    func setHistoryCount(_ count: Int) {
        queue.async { [weak self] in self?.historyCount = count }
    }

    func stopDetail() {
        detailClients = max(0, detailClients - 1)
        if detailClients == 0 { queue.async { [weak self] in self?.detailWanted = false } }
        stop()
    }

    nonisolated private func sample() {
        let now = Date()
        if idsLoadedAt.map({ now.timeIntervalSince($0) > 60 }) ?? true {
            idsByUuid = ClaudeAccount.accountIdsByUuid()
            idsLoadedAt = now
        }
        if cacheRecordsLoadedAt.map({ now.timeIntervalSince($0) > 300 }) ?? true {
            let loaded = Self.loadCache()
            cacheRecords = loaded.records
            if let p = loaded.pricing { pricing = p }
            cacheRecordsLoadedAt = now
        }
        let data = TodayTokensCache.shared.pulse()
        var snap = Self.compute(events: data.events, now: now, idsByUuid: idsByUuid)
        updateMeters(&snap, now: now)
        if detailWanted { sampleDetail(data, now: now) }
        // Au repos, seul le décalage des barres change : rien à publier.
        guard snap != lastSnapshot,
              !(snap.isIdle && lastSnapshot.isIdle && snap.meters == lastSnapshot.meters) else { return }
        lastSnapshot = snap
        DispatchQueue.main.async { [weak self] in self?.snapshot = snap }
    }

    nonisolated private func sampleDetail(_ data: TodayTokensCache.PulseData, now: Date) {
        if dayStats.values.first.map({ now.timeIntervalSince($0.computedAt) >= 5 }) ?? true {
            dayStats = PulseDetailBuilder.dayStats(data.events, now: now, idsByUuid: idsByUuid)
        }
        let detail = PulseDetailBuilder.build(data, now: now, idsByUuid: idsByUuid,
                                              pricing: pricing, day: dayStats, historyCount: historyCount)
        guard detail != lastDetail else { return }
        lastDetail = detail
        DispatchQueue.main.async { [weak self] in self?.detail = detail }
    }

    /// Niveau, crête tenue puis descendante, record et dépassement, par périmètre.
    nonisolated private func updateMeters(_ snap: inout PulseSnapshot, now: Date) {
        var liveChanged = false
        for (scope, level) in snap.rate {
            let cached = cacheRecords[scope]
            let live = liveRecords[scope]
            let known = max(cached?.rate ?? 0, live?.rate ?? 0)
            var record = known > 0 ? known : Self.defaultRecord
            var recordAt = (cached?.rate ?? 0) >= (live?.rate ?? 0) ? cached?.at : live?.at
            if level > known {
                liveRecords[scope] = (level, now)
                liveChanged = true
            }
            // Record battu : il devient le haut de l'échelle et le mètre passe au rouge
            // (pas tant qu'aucun record n'est connu : l'échelle provisoire ne compte pas).
            if level > record {
                if known > 0 { hotUntil[scope] = now.addingTimeInterval(Self.hotDuration) }
                record = level
                recordAt = now
            }

            var peak = peaks[scope] ?? (0, now)
            if level >= peak.value {
                peak = (level, now.addingTimeInterval(Self.peakHold))
            } else if now > peak.heldUntil {
                let fallen = peak.value / pow(Self.peakFallPerSecond, Self.sampleInterval)
                peak.value = max(level, fallen < Self.meterFloor ? 0 : fallen)
            }
            peaks[scope] = peak

            snap.meters[scope] = PulseMeter(
                level: level,
                peak: (peak.value * 10).rounded() / 10,
                record: (record * 10).rounded() / 10,
                recordAt: recordAt,
                hot: hotUntil[scope].map { now < $0 } ?? false
            )
        }
        if liveChanged { Self.saveLiveRecords(liveRecords) }
    }

    nonisolated private static func loadLiveRecords() -> [String: (rate: Double, at: Date?)] {
        guard let dict = UserDefaults.standard.dictionary(forKey: liveRecordKey) as? [String: [Double]] else { return [:] }
        return dict.compactMapValues { v in
            guard let rate = v.first else { return nil }
            return (rate, v.count > 1 ? Date(timeIntervalSince1970: v[1]) : nil)
        }
    }

    nonisolated private static func saveLiveRecords(_ records: [String: (rate: Double, at: Date?)]) {
        let dict = records.mapValues { [$0.rate, $0.at?.timeIntervalSince1970 ?? 0] }
        UserDefaults.standard.set(dict, forKey: liveRecordKey)
    }

    nonisolated private struct CacheFile: Decodable {
        struct Record: Decodable { let rate: Double; let at: String? }
        struct PulseRecord: Decodable { let all: Record?; let byAccount: [String: Record]? }
        let pulseRecord: PulseRecord?
        let pricing: ModelPricing?
    }

    /// pulseRecord (recalculé chaque heure sur tout l'historique) et tarifs (taximètre)
    /// de stats-cache.json.
    nonisolated private static func loadCache() -> (records: [String: (rate: Double, at: Date?)], pricing: ModelPricing?) {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/stats-cache.json")
        guard let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(CacheFile.self, from: data) else { return ([:], nil) }
        guard let pr = file.pulseRecord else { return ([:], file.pricing) }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var out: [String: (rate: Double, at: Date?)] = [:]
        if let all = pr.all { out["all"] = (all.rate, all.at.flatMap { iso.date(from: $0) }) }
        for (id, r) in pr.byAccount ?? [:] { out[id] = (r.rate, r.at.flatMap { iso.date(from: $0) }) }
        // Un seul compte : son record est celui de Σ.
        if ClaudeAccount.all.count == 1, let all = out["all"] { out[ClaudeAccount.all[0].id] = all }
        return (out, file.pricing)
    }

    nonisolated static func compute(events: [TodayTokensCache.PulseEvent], now: Date,
                                    idsByUuid: [String: String]) -> PulseSnapshot {
        let defaultId = ClaudeAccount.all.first?.id ?? ClaudeAccount.primary.id
        let scopes = ClaudeAccount.all.map(\.id)
        let t = now.timeIntervalSinceReferenceDate
        let current = Int((t / bucketSeconds).rounded(.down))
        let first = current - barCount + 1
        let windowStart = Double(first) * bucketSeconds
        let rateStart = t - rateWindow

        var tokens: [String: [Double]] = [:]
        for id in scopes { tokens[id] = Array(repeating: 0, count: barCount) }
        var recent: [String: Double] = [:]

        for e in events {
            let s = e.start.timeIntervalSinceReferenceDate
            let f = e.end.timeIntervalSinceReferenceDate
            guard f >= windowStart || f >= rateStart else { continue }
            let id = idsByUuid[e.accountUuid] ?? defaultId
            let duration = f - s
            let total = Double(e.tokens)
            // Part de l'événement dans [a, b)
            func share(_ a: Double, _ b: Double) -> Double {
                guard duration > 0.001 else { return (f >= a && f < b) ? total : 0 }
                let overlap = min(b, f) - max(a, s)
                return overlap > 0 ? total * overlap / duration : 0
            }
            recent[id, default: 0] += share(rateStart, t + 1)
            let lo = max(first, Int((s / bucketSeconds).rounded(.down)))
            let hi = min(current, Int((f / bucketSeconds).rounded(.down)))
            guard lo <= hi else { continue }
            if tokens[id] == nil { tokens[id] = Array(repeating: 0, count: barCount) }
            for b in lo...hi {
                let a = Double(b) * bucketSeconds
                tokens[id]![b - first] += share(a, a + bucketSeconds)
            }
        }

        var snap = PulseSnapshot(firstBucket: first)
        var all = Array(repeating: 0.0, count: barCount)
        var allRate = 0.0
        for (id, values) in tokens {
            // Barre en cours : rapportée au temps écoulé, pas aux 2 s pleines.
            let elapsedInCurrent = max(0.5, t - Double(current) * bucketSeconds)
            let rates = values.enumerated().map { i, v in
                v / (i == barCount - 1 ? elapsedInCurrent : bucketSeconds)
            }
            snap.bars[id] = rates.map(Self.round)
            for i in 0..<barCount { all[i] += rates[i] }
            let r = (recent[id] ?? 0) / rateWindow
            snap.rate[id] = Self.round(r)
            allRate += r
        }
        snap.bars["all"] = all.map(Self.round)
        snap.rate["all"] = Self.round(allRate)
        return snap
    }

    /// Arrondi à 0,1 token/s : évite des publications pour des écarts invisibles.
    nonisolated private static func round(_ v: Double) -> Double { (v * 10).rounded() / 10 }
}
