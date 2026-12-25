//
//  StatsReader.swift
//  ClaudeIsland
//
//  Reads daily stats from ~/.claude/stats-cache.json
//  Les coûts y sont en dollars ; tout ce que ce fichier expose est en euros, chaque
//  jour converti au taux de son mois (ModelPricing.rate(forDay:)).
//

import Foundation
import os.log

nonisolated struct HeatmapEntry: Sendable {
    let date: Date
    let messageCount: Int
    let tokenCount: Int
    let costEUR: Double
}

nonisolated struct DayHistoryEntry: Sendable {
    let date: String      // "yyyy-MM-dd"
    let messages: Int
    let sessions: Int
    let toolCalls: Int
    let tokens: Int
    let costEUR: Double
}

/// Coût moyen par jour ouvré actif sur une période glissante — « conso moyenne »
/// servant à projeter un coût annuel par ETP.
nonisolated struct WorkdayCostAverage: Sendable {
    let label: String         // "Total", "90 j", "30 j"
    let perWorkdayEUR: Double
    let workdays: Int         // jours lun–ven avec activité dans la période
    /// Coût moyen par jour calendaire (week-ends, congés et jours sans activité compris).
    let perCalendarDayEUR: Double

    /// Jours travaillés par an retenus pour un ETP.
    static let workdaysPerFTE = 200.0
    var perFTEYearEUR: Double { perWorkdayEUR * Self.workdaysPerFTE }
    /// Coût annuel réel au rythme de la période : jours calendaires × 365.
    var perRealYearEUR: Double { perCalendarDayEUR * 365 }
}

/// Un point du graphe de tendance : moyennes €/jour ouvré actif sur les
/// fenêtres se terminant au jour `date` (UTC). nil tant que la fenêtre n'est
/// pas couverte par l'historique (une moyenne 90 j sur 40 jours tromperait).
nonisolated struct WorkdayCostPoint: Sendable {
    let date: Date
    let totalEUR: Double?
    let d90EUR: Double?
    let d30EUR: Double?
}

/// Coût réel d'un mois calendaire (UTC). Le mois en cours porte une projection
/// de fin de mois au prorata du temps écoulé.
nonisolated struct MonthCost: Sendable {
    let month: Date           // 1er du mois, 00:00 UTC
    let costEUR: Double
    let projectedEUR: Double? // mois en cours uniquement
}

nonisolated struct DailyStats: Sendable {
    let messageCount: Int
    let sessionCount: Int
    let toolCallCount: Int
    let totalTokens: Int
    let totalSessionsAllTime: Int
    let totalMessagesAllTime: Int
    let totalTokensAllTime: Int
    let todayLiveTokens: Int  // computed from JSONL files
    // Coût équivalent API, en euros — cf. ModelPricing
    let todayCostEUR: Double
    let totalCostAllTimeEUR: Double
    let recordDate: String    // day with most tokens
    let recordTokens: Int
    let recordCostEUR: Double
    // Record en coût API (jour le plus cher) — peut différer du record en tokens
    let costRecordDate: String
    let costRecordTokens: Int
    let costRecordCostEUR: Double
    let date: String
    let isToday: Bool
    let heatmapEntries: [HeatmapEntry]
    // Last non-empty day (excluding today)
    let lastDayDate: String?
    let lastDayMessages: Int
    let lastDaySessions: Int
    let lastDayToolCalls: Int
    let lastDayTokens: Int
    let lastDayCostEUR: Double
    let workdayCostAverages: [WorkdayCostAverage]
    let workdayCostTrend: [WorkdayCostPoint]
    let monthlyCosts: [MonthCost]
    /// Durée de l'historique en mois (du 1er jour à maintenant, 30,44 j/mois).
    let monthsOfHistory: Double
    let last7Days: [DayHistoryEntry]
    /// Usage par jour et par modèle (vue Modèles du panneau all-time).
    let modelDays: [ModelDayUsage]

    /// Record selon la métrique choisie (tokens ou coût API).
    func record(byCost: Bool) -> (date: String, tokens: Int, costEUR: Double) {
        byCost
            ? (costRecordDate, costRecordTokens, costRecordCostEUR)
            : (recordDate, recordTokens, recordCostEUR)
    }
}

/// Statistiques tous comptes et par compte.
nonisolated struct StatsSet: Sendable {
    let all: DailyStats?
    let byAccount: [String: DailyStats]
}

/// `nonisolated` est indispensable : le projet isole tout sur le fil principal par défaut,
/// et `Task.detached { StatsReader.readAll() }` y revenait. À chaque affichage des ailes,
/// la lecture bloquait l'interface (~1,8 s mesurées le 25/12/2026).
nonisolated struct StatsReader: Sendable {
    private static let logger = Logger(subsystem: "com.claudeisland", category: "StatsReader")
    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = .current
        return f
    }()
    // Le cache (refresh-claude-stats.mjs) regroupe les jours via toISOString,
    // donc en UTC. On utilise ce formateur UTC pour identifier « aujourd'hui »
    // côté app, afin de viser exactement la même clé de jour que le cache.
    private static let utcDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = TimeZone(identifier: "UTC")
        return f
    }()

    /// Statistiques tous comptes confondus (barre des ailes).
    static func read() -> DailyStats? { readAll()?.all }

    /// Tous comptes (`all`) et, quand plusieurs comptes sont déclarés, chaque compte
    /// (`byAccount`, clé = id de compte) : panneaux étendus, sélecteur C / M / Σ.
    static func readAll() -> StatsSet? {
        let path = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/stats-cache.json")

        guard let data = try? Data(contentsOf: path) else {
            logger.warning("stats-cache.json not found")
            return nil
        }

        guard let cache = try? JSONDecoder().decode(StatsCache.self, from: data) else {
            logger.warning("Failed to decode stats-cache.json")
            return nil
        }
        if let rate = cache.pricing?.usdToEur, rate > 0 { ModelPricing.usdToEur = rate }

        let live = TodayTokensCache.shared.today(pricing: cache.pricing ?? .empty)
        let pricing = cache.pricing ?? .empty
        let all = build(cache, pricing: pricing, liveTokens: live.tokens, liveCostUSD: live.costUSD)

        var byAccount: [String: DailyStats] = [:]
        if let slices = cache.byAccount, ClaudeAccount.all.count > 1 {
            // Compteur live du jour ventilé par accountUuid ; inconnu → compte par défaut,
            // comme dans refresh-claude-stats.mjs.
            let idsByUuid = ClaudeAccount.accountIdsByUuid()
            let defaultId = ClaudeAccount.all[0].id
            var liveById: [String: TodayTokensCache.AccountToday] = [:]
            for (uuid, part) in live.byAccountUuid {
                let id = idsByUuid[uuid] ?? defaultId
                liveById[id, default: .init()].tokens += part.tokens
                liveById[id, default: .init()].costUSD += part.costUSD
            }
            for (id, slice) in slices {
                let part = liveById[id] ?? .init()
                if let stats = build(slice, pricing: pricing, liveTokens: part.tokens, liveCostUSD: part.costUSD) {
                    byAccount[id] = stats
                }
            }
        }
        return StatsSet(all: all, byAccount: byAccount)
    }

    private static func build(_ cache: StatsCache, pricing: ModelPricing, liveTokens: Int, liveCostUSD: Double) -> DailyStats? {
        let today = utcDateFormatter.string(from: Date())

        // Try today first, then fall back to most recent day
        let activity: DailyActivityEntry?
        let modelTokens: DailyModelTokenEntry?
        let isToday: Bool
        let date: String

        if let todayActivity = cache.dailyActivity.first(where: { $0.date == today }) {
            activity = todayActivity
            modelTokens = cache.dailyModelTokens.first { $0.date == today }
            isToday = true
            date = today
        } else if let lastActivity = cache.dailyActivity.last {
            activity = lastActivity
            modelTokens = cache.dailyModelTokens.last { $0.date == lastActivity.date }
            isToday = false
            date = lastActivity.date
        } else {
            return nil
        }

        let dayTokens = modelTokens?.tokensByModel.values.reduce(0, +) ?? 0

        // All-time tokens (intensité) : input + écritures de cache + output
        let allTimeCacheTokens = cache.modelUsage.values.reduce(0) { sum, usage in
            sum + usage.inputTokens + usage.outputTokens + (usage.cacheCreationInputTokens ?? 0)
        }
        let liveCost = liveCostUSD * pricing.rate(forDay: today)

        // Build token / cost lookup by date (euros, au taux du mois de chaque jour)
        var tokensByDate: [String: Int] = [:]
        var costByDate: [String: Double] = [:]
        for entry in cache.dailyModelTokens {
            tokensByDate[entry.date] = entry.tokensByModel.values.reduce(0, +)
            costByDate[entry.date] = (entry.costUSD ?? 0) * pricing.rate(forDay: entry.date)
        }
        let cachedTodayCost = costByDate[today] ?? 0
        let allTimeCacheCost = costByDate.values.reduce(0, +)
        // Use live values for today if higher than cache
        if liveTokens > (tokensByDate[today] ?? 0) {
            tokensByDate[today] = liveTokens
        }
        let todayCost = max(liveCost, cachedTodayCost)

        // Heatmap entries from dailyActivity
        let heatmap = cache.dailyActivity.compactMap { entry -> HeatmapEntry? in
            guard let d = dateFormatter.date(from: entry.date) else { return nil }
            let cost = entry.date == today ? todayCost : (costByDate[entry.date] ?? 0)
            return HeatmapEntry(date: d, messageCount: entry.messageCount,
                                tokenCount: tokensByDate[entry.date] ?? 0, costEUR: cost)
        }

        // All-time = cache total + any live tokens beyond what cache already knows for today
        let allTimeTokens = allTimeCacheTokens + max(0, liveTokens - dayTokens)
        let allTimeCost = allTimeCacheCost + max(0, liveCost - cachedTodayCost)

        // Record day (most tokens in a single day)
        var recDate = ""
        var recTokens = 0
        for entry in cache.dailyModelTokens {
            let total = entry.tokensByModel.values.reduce(0, +)
            if total > recTokens {
                recTokens = total
                recDate = entry.date
            }
        }
        // Compare with today's live tokens
        if liveTokens > recTokens {
            recTokens = liveTokens
            recDate = today
        }
        let recCost = recDate == today ? todayCost : (costByDate[recDate] ?? 0)

        // Record day by API cost (today at its live cost)
        var costRecDate = ""
        var costRecCost = 0.0
        for (d, cost) in costByDate where d != today && cost > costRecCost {
            costRecCost = cost
            costRecDate = d
        }
        if todayCost > costRecCost {
            costRecCost = todayCost
            costRecDate = today
        }
        let costRecTokens = tokensByDate[costRecDate] ?? 0

        // Last non-empty day excluding today
        let lastDay = cache.dailyActivity
            .filter { $0.date != today && $0.messageCount > 0 }
            .last
        let lastDayTokenCount = lastDay.flatMap { tokensByDate[$0.date] } ?? 0

        // Last 7 non-empty days excluding today (most recent first)
        let recentDays = cache.dailyActivity
            .filter { $0.date != today && $0.messageCount > 0 }
            .suffix(7)
            .reversed()
            .map { entry in
                DayHistoryEntry(
                    date: entry.date,
                    messages: entry.messageCount,
                    sessions: entry.sessionCount,
                    toolCalls: entry.toolCallCount,
                    tokens: tokensByDate[entry.date] ?? 0,
                    costEUR: costByDate[entry.date] ?? 0
                )
            }
        let last7Days = Array(recentDays)

        // Usage par modèle. Cache sans costByModel (avant l'ajout du champ) : coût
        // estimé au prix moyen par token du modèle sur tout l'historique.
        let avgCostPerToken: [String: Double] = cache.modelUsage.mapValues { usage in
            let tokens = usage.inputTokens + usage.outputTokens + (usage.cacheCreationInputTokens ?? 0)
            return tokens > 0 ? (usage.costUSD ?? 0) / Double(tokens) : 0
        }
        let modelDays = cache.dailyModelTokens.map { entry in
            let rate = pricing.rate(forDay: entry.date)
            let costUSD = entry.costByModel ?? entry.tokensByModel.reduce(into: [:]) { acc, pair in
                acc[pair.key] = Double(pair.value) * (avgCostPerToken[pair.key] ?? 0)
            }
            return ModelDayUsage(date: entry.date, tokens: entry.tokensByModel,
                                 costEUR: costUSD.mapValues { $0 * rate })
        }

        let workdayAverages = Self.workdayCostAverages(costByDate: costByDate, today: today)
        let workdayTrend = Self.workdayCostTrend(costByDate: costByDate, today: today)
        // Aujourd'hui au coût live (plus frais que le cache horaire)
        var costWithToday = costByDate
        costWithToday[today] = todayCost
        let monthly = Self.monthlyCosts(costByDate: costWithToday, now: Date())
        let firstDay = costByDate.keys.min().flatMap { utcDateFormatter.date(from: $0) }
        let months = firstDay.map { max(1 / 30.44, Date().timeIntervalSince($0) / 86400 / 30.44) } ?? 1

        return DailyStats(
            messageCount: activity?.messageCount ?? 0,
            sessionCount: activity?.sessionCount ?? 0,
            toolCallCount: activity?.toolCallCount ?? 0,
            totalTokens: dayTokens,
            totalSessionsAllTime: cache.totalSessions,
            totalMessagesAllTime: cache.totalMessages,
            totalTokensAllTime: allTimeTokens,
            todayLiveTokens: liveTokens,
            todayCostEUR: todayCost,
            totalCostAllTimeEUR: allTimeCost,
            recordDate: recDate,
            recordTokens: recTokens,
            recordCostEUR: recCost,
            costRecordDate: costRecDate,
            costRecordTokens: costRecTokens,
            costRecordCostEUR: costRecCost,
            date: date,
            isToday: isToday,
            heatmapEntries: heatmap,
            lastDayDate: lastDay?.date,
            lastDayMessages: lastDay?.messageCount ?? 0,
            lastDaySessions: lastDay?.sessionCount ?? 0,
            lastDayToolCalls: lastDay?.toolCallCount ?? 0,
            lastDayTokens: lastDayTokenCount,
            lastDayCostEUR: lastDay.flatMap { costByDate[$0.date] } ?? 0,
            workdayCostAverages: workdayAverages,
            workdayCostTrend: workdayTrend,
            monthlyCosts: monthly,
            monthsOfHistory: months,
            last7Days: last7Days,
            modelDays: modelDays
        )
    }
}

nonisolated extension StatsReader {
    /// Moyennes par jour ouvré actif : tout l'historique, 90 et 30 derniers jours.
    /// Tout le coût de la période (week-ends compris) est réparti sur les seuls
    /// jours lun–ven avec activité : le week-end est du travail « en plus », et
    /// les congés sont exclus comme dans les 200 j/an d'un ETP. Aujourd'hui,
    /// journée incomplète, est exclu. Clés de jour UTC (comme le cache).
    static func workdayCostAverages(costByDate: [String: Double], today: String) -> [WorkdayCostAverage] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        guard let todayDate = utcDateFormatter.date(from: today) else { return [] }

        // Premier jour d'activité : borne basse des jours calendaires (« Total »,
        // ou fenêtre plus longue que l'historique).
        let firstDate = costByDate.filter { $0.value > 0 && $0.key < today }.keys.min()
            .flatMap { utcDateFormatter.date(from: $0) }

        func average(label: String, days: Int?) -> WorkdayCostAverage {
            let from = days.flatMap { calendar.date(byAdding: .day, value: -$0, to: todayDate) }
            let start = [from, firstDate].compactMap { $0 }.max() ?? todayDate
            let calendarDays = max(calendar.dateComponents([.day], from: start, to: todayDate).day ?? 0, 0)
            var cost = 0.0
            var workdays = 0
            for (key, eur) in costByDate where key < today {
                guard let date = utcDateFormatter.date(from: key) else { continue }
                if let from, date < from { continue }
                cost += eur
                if eur > 0, !calendar.isDateInWeekend(date) { workdays += 1 }
            }
            return WorkdayCostAverage(label: label, perWorkdayEUR: workdays > 0 ? cost / Double(workdays) : 0,
                                      workdays: workdays,
                                      perCalendarDayEUR: calendarDays > 0 ? cost / Double(calendarDays) : 0)
        }
        return [average(label: "Total", days: nil), average(label: "90 j", days: 90), average(label: "30 j", days: 30)]
    }

    /// Coûts réels par mois calendaire UTC, du plus ancien au mois en cours.
    /// Projection du mois en cours = coût à date ÷ fraction du mois écoulée.
    static func monthlyCosts(costByDate: [String: Double], now: Date) -> [MonthCost] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        var byMonth: [Date: Double] = [:]
        for (key, eur) in costByDate {
            guard let date = utcDateFormatter.date(from: key),
                  let month = calendar.dateInterval(of: .month, for: date)?.start else { continue }
            byMonth[month, default: 0] += eur
        }
        guard let current = calendar.dateInterval(of: .month, for: now) else { return [] }
        let elapsed = now.timeIntervalSince(current.start) / current.duration
        return byMonth.keys.sorted().map { month in
            let eur = byMonth[month] ?? 0
            let isCurrent = month == current.start
            return MonthCost(month: month, costEUR: eur,
                             projectedEUR: isCurrent && elapsed > 0 ? eur / elapsed : nil)
        }
    }

    /// Série quotidienne des mêmes moyennes (dernier point = tableau), du premier
    /// jour de l'historique à hier. Sommes préfixes → une seule passe.
    static func workdayCostTrend(costByDate: [String: Double], today: String) -> [WorkdayCostPoint] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        guard let todayDate = utcDateFormatter.date(from: today),
              let firstKey = costByDate.keys.min(),
              let firstDate = utcDateFormatter.date(from: firstKey),
              firstDate < todayDate else { return [] }

        // Jours continus [premier jour, hier] ; cumuls coût et jours ouvrés actifs.
        var dates: [Date] = []
        var cumCost: [Double] = [0]
        var cumWorkdays: [Int] = [0]
        var day = firstDate
        while day < todayDate {
            let eur = costByDate[utcDateFormatter.string(from: day)] ?? 0
            let isWorkday = eur > 0 && !calendar.isDateInWeekend(day)
            dates.append(day)
            cumCost.append(cumCost.last! + eur)
            cumWorkdays.append(cumWorkdays.last! + (isWorkday ? 1 : 0))
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }

        // Moyenne sur les `window` derniers jours se terminant à l'index i (nil si
        // l'historique ne couvre pas la fenêtre ou sans jour ouvré actif).
        func average(endingAt i: Int, window: Int?) -> Double? {
            let lower = window.map { i + 1 - $0 } ?? 0
            guard lower >= 0 else { return nil }
            let workdays = cumWorkdays[i + 1] - cumWorkdays[lower]
            guard workdays > 0 else { return nil }
            return (cumCost[i + 1] - cumCost[lower]) / Double(workdays)
        }
        return dates.indices.map { i in
            WorkdayCostPoint(date: dates[i],
                             totalEUR: average(endingAt: i, window: nil),
                             d90EUR: average(endingAt: i, window: 90),
                             d30EUR: average(endingAt: i, window: 30))
        }
    }
}

// MARK: - Codable Models

private nonisolated struct StatsCache: Codable {
    let dailyActivity: [DailyActivityEntry]
    let dailyModelTokens: [DailyModelTokenEntry]
    let modelUsage: [String: ModelUsageEntry]
    let totalSessions: Int
    let totalMessages: Int
    let pricing: ModelPricing?    // absent avant le cache v3 (et dans les tranches par compte)
    /// Même structure par compte (plusieurs comptes déclarés seulement).
    let byAccount: [String: StatsCache]?
}

private nonisolated struct DailyActivityEntry: Codable {
    let date: String
    let messageCount: Int
    let sessionCount: Int
    let toolCallCount: Int
}

private nonisolated struct DailyModelTokenEntry: Codable {
    let date: String
    let tokensByModel: [String: Int]
    let costUSD: Double?          // absent avant le cache v3
    let costByModel: [String: Double]?  // absent avant l'ajout du détail par modèle
}

private nonisolated struct ModelUsageEntry: Codable {
    let inputTokens: Int
    let outputTokens: Int
    let cacheCreationInputTokens: Int?
    let costUSD: Double?
}
