//
//  HeatmapSelection.swift
//  ClaudeIsland
//
//  Période sur laquelle se calcule le dégradé de la heatmap détaillée : deux
//  barres verticales, calées sur les semaines, que l'on fait glisser. Les jours
//  hors période s'effacent et ne pèsent plus sur l'échelle des couleurs.
//

import AppKit
import SwiftUI

/// Bornes de la période. Une borne absente suit l'historique : sans `end`, les
/// nouvelles semaines entrent d'elles-mêmes dans la période.
struct HeatmapSelection: Equatable {
    /// Lundi de la première semaine incluse
    var start: Date?
    /// Lundi de la première semaine exclue
    var end: Date?

    var isFull: Bool { start == nil && end == nil }

    /// Demi-journée de tolérance : les bornes mémorisées sont des minuits locaux,
    /// décalés après un changement de fuseau.
    private static let tolerance: TimeInterval = 12 * 3600

    func contains(_ day: Date) -> Bool {
        if let start, day < start - Self.tolerance { return false }
        if let end, day >= end - Self.tolerance { return false }
        return true
    }

    /// Colonnes [lo, hi[ de la période, d'après le lundi de chaque semaine affichée.
    func columns(in mondays: [Date]) -> (lo: Int, hi: Int) {
        func column(_ bound: Date) -> Int { mondays.prefix { $0 < bound - Self.tolerance }.count }
        return (start.map(column) ?? 0, end.map(column) ?? mondays.count)
    }

    /// Période des colonnes [lo, hi[ ; une barre en butée redevient une borne absente.
    init(columns lo: Int, _ hi: Int, in mondays: [Date]) {
        start = lo <= 0 ? nil : mondays[lo]
        end = hi >= mondays.count ? nil : mondays[hi]
    }

    init(start: Date? = nil, end: Date? = nil) {
        self.start = start
        self.end = end
    }
}

/// Les deux barres, à poser sur la grille (origine : coin haut gauche de la première colonne).
struct HeatmapSelectionBars: View {
    /// Lundi de chaque colonne
    let mondays: [Date]
    /// Largeur d'une colonne et hauteur de la grille
    let step: CGFloat
    let height: CGFloat
    let selection: HeatmapSelection
    /// Période provisoire pendant le glisser (nil sinon)
    @Binding var dragSelection: HeatmapSelection?
    /// Relâchement ou double-clic : période à mémoriser
    let onSelect: (HeatmapSelection) -> Void

    /// Place à réserver de chaque côté de la grille pour saisir une barre en butée.
    static let inset: CGFloat = 6
    /// Zone de saisie : large vers l'extérieur de la période, étroite vers l'intérieur
    /// (deux barres voisines restent saisissables, les jours restent survolables).
    private static let outerGrip: CGFloat = 9
    private static let innerGrip: CGFloat = 4

    /// Colonnes au début du glisser
    @State private var dragStart: (lo: Int, hi: Int)?

    var body: some View {
        let cols = (dragSelection ?? selection).columns(in: mondays)
        ZStack(alignment: .topLeading) {
            bar(leading: true, column: cols.lo)
            bar(leading: false, column: cols.hi)
        }
    }

    private func bar(leading: Bool, column: Int) -> some View {
        let active = dragSelection != nil || !selection.isFull
        let grip = Self.outerGrip + Self.innerGrip
        let lineX = leading ? Self.outerGrip : Self.innerGrip
        return ZStack(alignment: .topLeading) {
            Color.clear
            Rectangle()
                .fill(.white.opacity(active ? 0.8 : 0.3))
                .frame(width: 1.5, height: height)
                .offset(x: lineX - 0.75)
            Capsule()
                .fill(.white.opacity(active ? 1 : 0.5))
                .frame(width: 4, height: 18)
                .offset(x: lineX - 2, y: (height - 18) / 2)
        }
        .frame(width: grip, height: height)
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
        }
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { value in
                    let from = dragStart ?? selection.columns(in: mondays)
                    dragStart = from
                    dragSelection = moved(from, leading: leading, by: Int((value.translation.width / step).rounded()))
                }
                .onEnded { _ in
                    if let dragSelection { onSelect(dragSelection) }
                    dragSelection = nil
                    dragStart = nil
                }
        )
        .simultaneousGesture(TapGesture(count: 2).onEnded { onSelect(HeatmapSelection()) })
        .help("Glisser pour choisir la période du dégradé · double-clic : tout l'historique")
        .offset(x: CGFloat(column) * step - lineX)
    }

    /// Déplace une barre ; il reste toujours au moins une semaine entre les deux.
    private func moved(_ from: (lo: Int, hi: Int), leading: Bool, by delta: Int) -> HeatmapSelection {
        let count = mondays.count
        guard count > 0 else { return HeatmapSelection() }
        if leading {
            let hi = max(1, from.hi)
            return HeatmapSelection(columns: min(max(0, from.lo + delta), hi - 1), hi, in: mondays)
        } else {
            let lo = min(count - 1, from.lo)
            return HeatmapSelection(columns: lo, max(min(count, from.hi + delta), lo + 1), in: mondays)
        }
    }
}
