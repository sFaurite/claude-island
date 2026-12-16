//
//  ModelPricing.swift
//  ClaudeIsland
//
//  Coût « équivalent API » de l'usage — ce que coûterait l'usage sans forfait.
//  Source unique des tarifs : PRICING dans refresh-claude-stats.mjs, recopié
//  dans stats-cache.json (champ `pricing`) et décodé ici pour chiffrer le
//  compteur live. Cache antérieur au v3 → pas de table → coût 0.
//

import Foundation

nonisolated struct ModelPrice: Codable, Sendable {
    /// Motif cherché dans l'id du modèle ; le 1er qui correspond l'emporte.
    let match: String
    // USD / million de tokens
    let input: Double
    let write5m: Double
    let write1h: Double
    let read: Double
    let output: Double
}

nonisolated struct ModelPricing: Codable, Sendable {
    /// Taux USD → EUR du mois en cours (`pricing.usdToEur` de stats-cache.json), posé
    /// par StatsReader à chaque lecture du cache : coûts en direct (pulsation).
    /// L'historique, lui, est converti par `rate(forDay:)`.
    nonisolated(unsafe) static var usdToEur = 0.90

    let webSearchUSD: Double
    /// Absent des caches écrits avant le 13/11/2026.
    var usdToEur: Double?
    /// Taux moyen BCE de chaque mois ("yyyy-MM"), tenu par maj-tarifs.mjs : un coût est
    /// converti au taux de son mois, un mois terminé ne bouge donc plus. Absent des
    /// caches écrits avant le 16/12/2026.
    var usdToEurByMonth: [String: Double]?
    let models: [ModelPrice]

    static let empty = ModelPricing(webSearchUSD: 0, models: [])

    /// Taux USD → EUR d'un jour "yyyy-MM-dd" : celui de son mois ; s'il manque (début de
    /// mois, avant la mise à jour hebdomadaire), le dernier connu avant lui, sinon le premier.
    func rate(forDay day: String) -> Double {
        guard let rates = usdToEurByMonth, !rates.isEmpty else { return usdToEur ?? Self.usdToEur }
        let month = String(day.prefix(7))
        if let exact = rates[month] { return exact }
        let key = rates.keys.filter { $0 < month }.max() ?? rates.keys.min()!
        return rates[key]!
    }

    /// Tarif d'un modèle (première correspondance de la table), nil = non tarifé.
    func price(for model: String) -> ModelPrice? {
        models.first(where: { model.contains($0.match) })
    }

    /// Coût USD d'un usage dédupliqué. Fast mode : tarif ×2 sur toutes les catégories.
    func costUSD(model: String, input: Int, write5m: Int, write1h: Int,
                 read: Int, output: Int, webSearches: Int, fast: Bool) -> Double {
        guard let p = price(for: model) else { return 0 }
        return costUSD(price: p, input: input, write5m: write5m, write1h: write1h,
                       read: read, output: output, webSearches: webSearches, fast: fast)
    }

    /// Même calcul, tarif déjà trouvé (calculs répétés sur de nombreux usages).
    func costUSD(price p: ModelPrice, input: Int, write5m: Int, write1h: Int,
                 read: Int, output: Int, webSearches: Int, fast: Bool) -> Double {
        let tokens = Double(input) * p.input + Double(write5m) * p.write5m
            + Double(write1h) * p.write1h + Double(read) * p.read + Double(output) * p.output
        return (tokens / 1_000_000 + Double(webSearches) * webSearchUSD) * (fast ? 2 : 1)
    }
}
