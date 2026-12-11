//
//  PulseDetailPanel.swift
//  ClaudeIsland
//
//  Panneau étendu de la pulsation (clic sur l'élément « pulse » de l'aile) :
//    • en-tête : parallélisme, records, journée, vitesse de génération ;
//    • historique 30 min à échelle log FIXE (graduations, record, pic du jour) ;
//    • qui consomme maintenant (1 min) et décomposition du flux (5 min) ;
//    • taximètre (coût équivalent API).
//  Largeur réglable (poignée sur le bord extérieur, double-clic = défaut) ; la
//  hauteur en découle (height(fontSize:width:)) : la zone cliquable des ailes en
//  dépend. L'historique grandit avec la largeur : plus haut, barres plus fines.
//

import SwiftUI

struct PulseDetailPanel: View {
    @ObservedObject var monitor: PulseMonitor = .shared
    /// Id de compte, ou "all" (Σ)
    let scope: String
    let fontSize: CGFloat
    /// Plusieurs comptes : cartouche de compte devant chaque session
    let multiAccount: Bool
    /// Largeur mémorisée (préférence pulsePanelWidth), bornée par l'appelant
    let width: CGFloat
    /// Largeur maximale (place disponible sous l'aile)
    let maxWidth: CGFloat
    /// Fin du redimensionnement : nouvelle largeur à mémoriser
    let onResize: (CGFloat) -> Void
    /// Poignées de largeur (absentes en pleine largeur)
    var resizable: Bool = true
    /// Largeur provisoire pendant le glisser (voir PanelResizeHandles)
    var onLiveResize: ((CGFloat?, Bool) -> Void)? = nil

    static let defaultWidth: CGFloat = 560
    static let minWidth: CGFloat = 560
    private static let padding: CGFloat = 10
    private static let rows = 5

    @State private var dragWidth: CGFloat?

    private static func line(_ fontSize: CGFloat) -> CGFloat { fontSize + 5 }

    /// Hauteur de l'historique : 100 pt à la largeur par défaut, jusqu'à 240 pt.
    static func chartHeight(width: CGFloat) -> CGFloat {
        min(240, 100 + (width - defaultWidth) * 0.3)
    }

    /// Hauteur totale, déterministe (voir les cadres de chaque bloc dans body).
    static func height(fontSize: CGFloat, width: CGFloat) -> CGFloat {
        let l = line(fontSize)
        return 2 * padding + (l + 2) + 8 + 5 * l + 8 + chartHeight(width: width) + l + 8
            + bottomHeight(fontSize) + 8 + 2 * l
    }

    /// Barres de l'historique : la plus fine résolution laissant ≥ 4 pt par barre.
    static func historyCount(width: CGFloat) -> Int {
        let plot = width - 2 * padding - HistoryChart.gutter
        return PulseDetail.historyCounts.last { plot / CGFloat($0) >= 4 } ?? PulseDetail.historyCounts[0]
    }

    private static func bottomHeight(_ fontSize: CGFloat) -> CGFloat {
        let l = line(fontSize)
        return max(l + CGFloat(rows) * (l + 2), l + 2 * (10 + 3 * l) + 6)
    }

    private var l: CGFloat { Self.line(fontSize) }
    private var titleFont: Font { .system(size: fontSize, weight: .bold, design: .monospaced) }
    private var labelFont: Font { .system(size: fontSize - 1, weight: .medium, design: .monospaced) }
    private var valueFont: Font { .system(size: fontSize - 1, weight: .bold, design: .monospaced) }

    var body: some View {
        let d = monitor.detail[scope] ?? PulseDetail()
        let meter = monitor.snapshot.meter(for: scope)
        let width = dragWidth ?? self.width
        let inner = width - 2 * Self.padding
        let whoWidth = (inner - 14) * 0.58

        VStack(alignment: .leading, spacing: 8) {
            titleRow(meter).frame(height: l + 2)
            statColumns(d, meter: meter, width: inner).frame(height: 5 * l, alignment: .top)
            VStack(spacing: 0) {
                HistoryChart(history: d.history, record: meter.record, dayPeak: d.dayPeak,
                             fontSize: fontSize)
                    .frame(width: inner, height: Self.chartHeight(width: width))
                timeAxis(width: inner).frame(width: inner, height: l)
            }
            HStack(alignment: .top, spacing: 14) {
                whoSection(d, width: whoWidth).frame(width: whoWidth, alignment: .topLeading)
                flowSection(d).frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .frame(width: inner, height: Self.bottomHeight(fontSize), alignment: .top)
            taximeter(d).frame(width: inner, height: 2 * l, alignment: .top)
        }
        .padding(Self.padding)
        .frame(width: width, height: Self.height(fontSize: fontSize, width: width), alignment: .top)
        .panelResizeHandles(width: self.width, minWidth: Self.minWidth, maxWidth: maxWidth,
                            dragWidth: $dragWidth, onResize: onResize,
                            onReset: { onResize(min(max(Self.minWidth, maxWidth), Self.defaultWidth)) },
                            enabled: resizable, onLiveResize: onLiveResize)
        .onAppear {
            monitor.startDetail()
            monitor.setHistoryCount(Self.historyCount(width: width))
        }
        .onChange(of: Self.historyCount(width: width)) { _, count in monitor.setHistoryCount(count) }
        .onDisappear { monitor.stopDetail() }
    }

    // MARK: - Titre

    private func titleRow(_ meter: PulseMeter) -> some View {
        HStack(spacing: 8) {
            Text("Pulsation" + scopeSuffix)
                .font(titleFont).foregroundColor(.white.opacity(0.7))
            Spacer()
            Text(PulseWingView.format(meter.level))
                .font(titleFont)
                .foregroundColor(meter.hot ? TerminalColors.red : .white.opacity(0.85))
            Text("moy. 20 s")
                .font(labelFont).foregroundColor(.white.opacity(0.35))
        }
    }

    private var scopeSuffix: String {
        guard multiAccount else { return "" }
        if scope == "all" { return " — Σ" }
        return " — " + (ClaudeAccount.all.first { $0.id == scope }?.label ?? scope)
    }

    // MARK: - En-tête : 4 colonnes

    private func statColumns(_ d: PulseDetail, meter: PulseMeter, width: CGFloat) -> some View {
        let col = (width - 3 * 12) / 4
        return HStack(alignment: .top, spacing: 12) {
            column("Parallélisme", [
                (plural(d.activeSessions, "session active", "sessions actives"), nil),
                (plural(d.activeSubagents, "sous-agent", "sous-agents"), nil),
                (Self.decimal(d.callsPerMinute) + " appels/min", nil),
                ("durée méd. " + (d.medianCallSeconds.map { Self.duration($0) } ?? "—"), nil),
            ], width: col, help: "Sessions et sous-agents ayant terminé un appel dans la dernière minute ; appels et durée médiane d'un appel sur 5 min.")
            column("Records", [
                ("Record " + PulseWingView.format(meter.record), TerminalColors.red.opacity(0.85)),
                (meter.recordAt.map { "le " + Self.dateTime($0) } ?? "—", nil),
                ("Pic jour " + (d.dayPeak > 0 ? PulseWingView.format(d.dayPeak).replacingOccurrences(of: " t/s", with: "") : "—")
                    + (d.dayPeakAt.map { " · " + Self.time($0) } ?? ""), TerminalColors.amber.opacity(0.9)),
                ("Écart " + Self.decibels(level: meter.level, record: meter.record), nil),
            ], width: col, help: "Débit moyen sur 20 s. Écart au record en décibels (10·log₁₀ du rapport) : −10 dB = 10 fois moins que le record.")
            column("Journée (UTC)", [
                ("Actif " + Self.hours(d.activeSeconds), nil),
                ("Moy. " + (d.avgActiveRate > 0 ? PulseWingView.format(d.avgActiveRate) : "—"), nil),
                ("Pointe " + (d.busiestHour.map { "\($0) h–\(($0 + 1) % 24) h" } ?? "—"), nil),
                ("Total " + Self.tokens(d.dayTokens), nil),
            ], width: col, help: "Depuis minuit UTC, comme le compteur du jour. Actif = temps avec du débit ; moyenne pendant l'activité ; heure locale la plus chargée.")
            column("Génération", generationLines(d), width: col,
                   help: "Vitesse de génération : tokens de sortie (réflexion comprise) divisés par la durée de l'appel, médiane par famille sur 30 min (au moins 3 appels).")
        }
    }

    private func generationLines(_ d: PulseDetail) -> [(String, Color?)] {
        let lines = d.generation.prefix(4).map { g in
            (g.family.label.padding(toLength: 7, withPad: " ", startingAt: 0) + "\(Int(g.value)) t/s",
             Optional(ModelUsageStyle.familyColors[g.family] ?? .gray))
        }
        return lines.isEmpty ? [("— pas assez d'appels", nil)] : Array(lines)
    }

    private func column(_ title: String, _ lines: [(String, Color?)], width: CGFloat, help: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(labelFont).foregroundColor(.white.opacity(0.4)).frame(height: l)
            ForEach(Array(lines.enumerated()), id: \.offset) { _, item in
                Text(item.0)
                    .font(valueFont)
                    .foregroundColor(item.1 ?? .white.opacity(0.75))
                    .lineLimit(1)
                    .frame(height: l)
            }
        }
        .frame(width: width, alignment: .leading)
        .contentShape(Rectangle())
        .help(help)
    }

    /// Repères de temps placés exactement sous l'historique : toutes les 10 min,
    /// toutes les 5 min quand le graphe est large.
    private func timeAxis(width: CGFloat) -> some View {
        let plot = width - HistoryChart.gutter
        let step = plot >= 700 ? 5 : 10
        let marks = stride(from: 30, through: 0, by: -step).map { $0 }
        return ZStack(alignment: .topLeading) {
            // Ancre à l'origine : sans elle, le ZStack se recale sur le 1er repère.
            Color.clear.frame(width: 1, height: 1)
            ForEach(marks, id: \.self) { minutes in
                let x = HistoryChart.gutter + plot * CGFloat(30 - minutes) / 30
                Text(minutes == 30 ? "−30 min" : minutes == 0 ? "maintenant" : "−\(minutes)")
                    .fixedSize()
                    .alignmentGuide(.leading) { d in
                        minutes == 30 ? -x : minutes == 0 ? -(x - d.width) : -(x - d.width / 2)
                    }
            }
        }
        .frame(width: width, alignment: .topLeading)
        .font(labelFont)
        .foregroundColor(.white.opacity(0.35))
    }

    // MARK: - Qui consomme

    private func whoSection(_ d: PulseDetail, width: CGFloat) -> some View {
        let total = d.top.reduce(0) { $0 + $1.rate } + d.othersRate
        return VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("Qui consomme · 1 min").font(labelFont).foregroundColor(.white.opacity(0.4))
                Spacer()
                if d.othersRate > 0 {
                    Text("autres " + PulseWingView.format(d.othersRate))
                        .font(labelFont).foregroundColor(.white.opacity(0.35))
                }
            }
            .frame(height: l)
            if d.top.isEmpty {
                Text("Aucun appel terminé dans la dernière minute")
                    .font(labelFont).foregroundColor(.white.opacity(0.35))
                    .frame(height: l + 2)
            }
            ForEach(d.top) { row in
                sessionRow(row, share: total > 0 ? row.rate / total : 0, width: width)
            }
        }
    }

    private func sessionRow(_ row: PulseDetail.SessionRate, share: Double, width: CGFloat) -> some View {
        HStack(spacing: 5) {
            if multiAccount, let account = ClaudeAccount.all.first(where: { $0.id == row.accountId }) {
                Text(account.short)
                    .font(.system(size: fontSize - 2, weight: .bold, design: .serif))
                    .foregroundColor(.black.opacity(0.8))
                    .padding(.horizontal, 2)
                    .background(RoundedRectangle(cornerRadius: 2).fill(.white.opacity(0.65)))
                    .frame(width: 18)
            }
            Text(row.project)
                .font(valueFont).foregroundColor(.white.opacity(0.85))
                .lineLimit(1)
                .frame(maxWidth: 140, alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)
            Text(row.title ?? "")
                .font(labelFont).foregroundColor(.white.opacity(0.4))
                .lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            if row.subagents > 0 {
                Text("+\(row.subagents) ag.")
                    .font(labelFont).foregroundColor(TerminalColors.cyan.opacity(0.8))
                    .help("\(row.subagents) sous-agent(s) actif(s) dans la dernière minute")
            }
            Circle()
                .fill(ModelUsageStyle.familyColors[row.family] ?? .gray)
                .frame(width: 5, height: 5)
                .help(row.family.label)
            Text(PulseWingView.format(row.rate))
                .font(valueFont).foregroundColor(.white.opacity(0.85))
                .frame(width: 70, alignment: .trailing)
        }
        .frame(height: l)
        .padding(.horizontal, 3)
        .frame(width: width, alignment: .leading)
        .background(alignment: .leading) {
            RoundedRectangle(cornerRadius: 2)
                .fill(TerminalColors.green.opacity(0.13))
                .frame(width: max(0, width * CGFloat(min(1, share))))
        }
        .help(row.title.map { row.project + " — " + $0 } ?? row.project)
    }

    // MARK: - Décomposition du flux

    private func flowSection(_ d: PulseDetail) -> some View {
        let mixTotal = d.mixInput + d.mixWrite + d.mixOutput
        let mix: [(String, Double, Color)] = [
            ("Entrée", d.mixInput, TerminalColors.blue),
            ("Écriture cache", d.mixWrite, TerminalColors.amber),
            ("Sortie", d.mixOutput, TerminalColors.green),
        ]
        let famTotal = d.families.reduce(0) { $0 + $1.value }
        let topFamilies = d.families.sorted { $0.value > $1.value }
        var famLines: [(String, Double, Color)] = topFamilies.prefix(2).map {
            ($0.family.label, $0.value, ModelUsageStyle.familyColors[$0.family] ?? .gray)
        }
        if topFamilies.count > 2 {
            famLines.append(("Autres", topFamilies.dropFirst(2).reduce(0) { $0 + $1.value }, .gray))
        }
        let famSegments = topFamilies.map { ($0.family.label, $0.value, ModelUsageStyle.familyColors[$0.family] ?? Color.gray) }

        return VStack(alignment: .leading, spacing: 0) {
            Text("Flux · 5 min").font(labelFont).foregroundColor(.white.opacity(0.4)).frame(height: l)
            stacked(mix, total: mixTotal)
            legend(mix, total: mixTotal)
            Spacer().frame(height: 6)
            stacked(famSegments, total: famTotal)
            legend(famLines, total: famTotal)
        }
        .help("Débits moyens sur 5 min. Sortie = vrais tokens générés ; écriture cache = contexte mis en cache ; les lectures de cache sont exclues (voir le taximètre).")
    }

    private func stacked(_ parts: [(String, Double, Color)], total: Double) -> some View {
        GeometryReader { geo in
            HStack(spacing: 1) {
                if total > 0 {
                    ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                        if part.1 > 0 {
                            Rectangle().fill(part.2.opacity(0.85))
                                .frame(width: max(1, (geo.size.width - CGFloat(parts.count)) * CGFloat(part.1 / total)))
                        }
                    }
                } else {
                    Rectangle().fill(.white.opacity(0.08))
                }
            }
        }
        .frame(height: 6)
        .clipShape(RoundedRectangle(cornerRadius: 2))
        .padding(.vertical, 2)
    }

    private func legend(_ parts: [(String, Double, Color)], total: Double) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(0..<3, id: \.self) { i in
                if i < parts.count {
                    let part = parts[i]
                    HStack(spacing: 4) {
                        RoundedRectangle(cornerRadius: 1).fill(part.2).frame(width: 6, height: 6)
                        Text(part.0).font(labelFont).foregroundColor(.white.opacity(0.55))
                        Spacer(minLength: 4)
                        Text(PulseWingView.format(part.1)).font(valueFont).foregroundColor(.white.opacity(0.75))
                        Text(total > 0 ? "\(Int((part.1 / total * 100).rounded())) %" : "—")
                            .font(labelFont).foregroundColor(.white.opacity(0.4))
                            .frame(width: 34, alignment: .trailing)
                    }
                    .frame(height: l)
                } else {
                    Color.clear.frame(height: l)
                }
            }
        }
    }

    // MARK: - Taximètre

    private func taximeter(_ d: PulseDetail) -> some View {
        HStack(alignment: .top, spacing: 0) {
            meterCell("En cours (5 min)", Self.euros(d.costPerHourUSD) + "/h", TerminalColors.amber)
            meterCell("Dernière heure", Self.euros(d.costLastHourUSD), nil)
            meterCell("Aujourd'hui (UTC)", Self.euros(d.costTodayUSD), nil)
            meterCell("Cache lu (1 h)", d.cacheReadRatio.map { "\(Int(($0 * 100).rounded())) %" } ?? "—", nil)
        }
        .help("Coût équivalent API (tarifs de stats-cache.json, lectures de cache comprises), en euros. Cache lu = part des tokens d'entrée servis par le cache.")
    }

    private func meterCell(_ label: String, _ value: String, _ color: Color?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(label).font(labelFont).foregroundColor(.white.opacity(0.4)).frame(height: l)
            Text(value).font(titleFont).foregroundColor(color ?? .white.opacity(0.8)).frame(height: l)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Formats

    private static let fr = Locale(identifier: "fr_FR")

    private func plural(_ n: Int, _ one: String, _ many: String) -> String {
        "\(n) " + (n > 1 ? many : one)
    }

    static func decimal(_ v: Double) -> String {
        v.formatted(.number.precision(.fractionLength(v < 10 ? 1 : 0)).locale(fr))
    }

    static func duration(_ s: Double) -> String {
        s < 60 ? decimal(s) + " s" : "\(Int(s / 60)) min \(Int(s.truncatingRemainder(dividingBy: 60))) s"
    }

    static func hours(_ seconds: Double) -> String {
        let minutes = Int(seconds / 60)
        return minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h \(String(format: "%02d", minutes % 60))"
    }

    static func tokens(_ v: Double) -> String {
        switch v {
        case ..<1000: return "\(Int(v))"
        case ..<1_000_000: return (v / 1000).formatted(.number.precision(.fractionLength(1)).locale(fr)) + "k"
        default: return (v / 1_000_000).formatted(.number.precision(.fractionLength(1)).locale(fr)) + "M"
        }
    }

    static func euros(_ usd: Double) -> String {
        let eur = usd * ModelPricing.usdToEur
        let digits = eur < 10 ? 2 : (eur < 1000 ? 1 : 0)
        return eur.formatted(.number.precision(.fractionLength(digits)).locale(fr)) + " €"
    }

    static func decibels(level: Double, record: Double) -> String {
        guard level > 0, record > 0 else { return "—" }
        let db = 10 * log10(level / record)
        return db.formatted(.number.precision(.fractionLength(1)).locale(fr)).replacingOccurrences(of: "-", with: "−") + " dB"
    }

    static func time(_ date: Date) -> String {
        date.formatted(.dateTime.hour().minute().locale(fr))
    }

    static func dateTime(_ date: Date) -> String {
        date.formatted(.dateTime.day().month(.twoDigits).year(.twoDigits).hour().minute().locale(fr))
    }
}

// MARK: - Historique 30 min, échelle log fixe

private struct HistoryChart: View {
    let history: [Double]
    let record: Double
    let dayPeak: Double
    let fontSize: CGFloat

    static let gutter: CGFloat = 30
    private static let floor = PulseMonitor.meterFloor

    var body: some View {
        // Haut fixe : la décade au-dessus du record (et du pic du jour).
        let top = pow(10, ceil(log10(max(record, dayPeak, 1_000) * 1.0001)))
        Canvas { ctx, size in
            let plot = CGRect(x: Self.gutter, y: 4, width: size.width - Self.gutter, height: size.height - 6)
            func y(_ v: Double) -> CGFloat {
                guard v > Self.floor else { return plot.maxY }
                let pos = min(1, log(v / Self.floor) / log(top / Self.floor))
                return plot.maxY - CGFloat(pos) * plot.height
            }
            let label = Font.system(size: fontSize - 2, weight: .medium, design: .monospaced)

            // Graduations
            var v = Self.floor * 10
            while v <= top {
                let yy = y(v)
                var path = Path()
                path.move(to: CGPoint(x: plot.minX, y: yy))
                path.addLine(to: CGPoint(x: plot.maxX, y: yy))
                ctx.stroke(path, with: .color(.white.opacity(0.08)), lineWidth: 0.5)
                ctx.draw(Text(Self.short(v)).font(label).foregroundColor(.white.opacity(0.35)),
                         at: CGPoint(x: plot.minX - 4, y: yy), anchor: .trailing)
                v *= 10
            }
            var base = Path()
            base.move(to: CGPoint(x: plot.minX, y: plot.maxY))
            base.addLine(to: CGPoint(x: plot.maxX, y: plot.maxY))
            ctx.stroke(base, with: .color(.white.opacity(0.15)), lineWidth: 0.5)

            // Barres
            let n = max(1, history.count)
            let slot = plot.width / CGFloat(n)
            for (i, value) in history.enumerated() where value > Self.floor {
                let top = y(value)
                let rect = CGRect(x: plot.minX + CGFloat(i) * slot, y: top,
                                  width: max(1, slot - 0.8), height: plot.maxY - top)
                // Paliers absolus : vert < 1k, jaune < 10k, orange au-delà (vrais pics)
                let color = value >= 10_000 ? TerminalColors.prompt
                    : value >= 1_000 ? TerminalColors.yellow.opacity(0.75)
                    : TerminalColors.green.opacity(0.8)
                ctx.fill(Path(rect), with: .color(color))
            }

            // Repères : record, pic du jour. Libellé du record sous sa ligne, celui du
            // pic au-dessus de la sienne, tous deux à droite ; si les deux lignes sont
            // trop proches pour loger les deux libellés entre elles, celui du pic passe
            // à gauche (sinon ils se recouvrent).
            func line(_ value: Double, _ color: Color) {
                var path = Path()
                path.move(to: CGPoint(x: plot.minX, y: y(value)))
                path.addLine(to: CGPoint(x: plot.maxX, y: y(value)))
                ctx.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            }
            let recordColor = TerminalColors.red.opacity(0.85)
            let peakColor = TerminalColors.amber.opacity(0.9)
            var recordRect: CGRect?
            if record > Self.floor {
                line(record, recordColor)
                let text = ctx.resolve(Text("record " + PulseWingView.format(record)).font(label).foregroundColor(recordColor))
                let sz = text.measure(in: size)
                let rect = CGRect(x: plot.maxX - 2 - sz.width, y: y(record) + 2, width: sz.width, height: sz.height)
                ctx.draw(text, in: rect)
                recordRect = rect
            }
            if dayPeak > Self.floor, dayPeak < record * 0.97 {
                line(dayPeak, peakColor)
                let text = ctx.resolve(Text("pic du jour " + PulseWingView.format(dayPeak)).font(label).foregroundColor(peakColor))
                let sz = text.measure(in: size)
                var rect = CGRect(x: plot.maxX - 2 - sz.width, y: y(dayPeak) - 2 - sz.height, width: sz.width, height: sz.height)
                if let r = recordRect, r.insetBy(dx: 0, dy: -1).intersects(rect) {
                    rect.origin.x = plot.minX + 2
                }
                ctx.draw(text, in: rect)
            }
        }
    }

    private static func short(_ v: Double) -> String {
        switch v {
        case ..<1000: return "\(Int(v))"
        case ..<1_000_000: return "\(Int(v / 1000))k"
        default: return "\(Int(v / 1_000_000))M"
        }
    }
}
