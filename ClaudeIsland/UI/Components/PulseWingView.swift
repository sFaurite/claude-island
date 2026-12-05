//
//  PulseWingView.swift
//  ClaudeIsland
//
//  Élément « pulse » des ailes : mini-histogramme défilant (façon historique CPU),
//  VU-mètre à échelle log absolue (haut = record de débit, crête tenue qui
//  redescend, rouge quand le record tombe) et débit courant en tokens/s, pour le
//  périmètre du sélecteur (compte ou Σ).
//  Vue à part, seule abonnée à PulseMonitor : le rafraîchissement à la seconde
//  ne redessine pas le reste de l'aile.
//

import SwiftUI

struct PulseWingView: View {
    @ObservedObject var monitor: PulseMonitor = .shared
    /// Id de compte, ou "all" (Σ)
    let scope: String
    let height: CGFloat
    let fontSize: CGFloat

    private let barWidth: CGFloat = 1.5
    private let barSpacing: CGFloat = 0.5
    /// Plancher de l'échelle : une activité faible ne remplit pas tout l'histogramme.
    private let scaleFloor: Double = 200
    /// Orange réservé aux barres au-dessus de ce débit absolu (et dans le haut de
    /// l'échelle) : un petit reste régulier qui défile reste vert.
    private static let orangeThreshold: Double = 1_000
    private let meterWidth: CGFloat = 4

    var body: some View {
        let snap = monitor.snapshot
        let bars = snap.bars(for: scope)
        let rate = snap.rate(for: scope)
        let meter = snap.meter(for: scope)
        let peak = max(scaleFloor, bars.max() ?? 0)
        let barsHeight = max(8, height - 12)

        HStack(spacing: 4) {
            histogram(bars, first: snap.firstBucket, peak: peak, height: barsHeight)
            vuMeter(meter, height: barsHeight)
            ZStack(alignment: .trailing) {
                // Largeur réservée : le chiffre ne fait pas bouger les quotas voisins.
                Text("888,8k t/s").hidden()
                Text(Self.format(rate))
                    .foregroundColor(meter.hot ? TerminalColors.red : rate > 0 ? .white.opacity(0.8) : .white.opacity(0.3))
            }
            .font(.system(size: fontSize - 1, weight: .bold, design: .monospaced))
            .fixedSize()
        }
        .help(Self.helpText + "\n" + Self.recordText(meter))
        .onAppear { monitor.start() }
        .onDisappear { monitor.stop() }
    }

    private func histogram(_ bars: [Double], first: Int, peak: Double, height: CGFloat) -> some View {
        HStack(alignment: .bottom, spacing: barSpacing) {
            // Identifiant = indice absolu de la barre : à chaque nouvelle barre, les
            // autres glissent d'un cran vers la gauche (défilement animé).
            ForEach(Array(bars.enumerated()).map { (id: first + $0.offset, value: $0.element) }, id: \.id) { bar in
                let ratio = bar.value > 0 ? sqrt(min(1, bar.value / peak)) : 0
                RoundedRectangle(cornerRadius: 0.5)
                    .fill(Self.color(ratio, value: bar.value))
                    .frame(width: barWidth, height: bar.value > 0 ? max(1, CGFloat(ratio) * height) : 0.5)
                    .opacity(bar.value > 0 ? 1 : 0.25)
            }
        }
        .frame(width: CGFloat(PulseMonitor.barCount) * (barWidth + barSpacing) - barSpacing,
               height: height, alignment: .bottomLeading)
        .background(alignment: .bottom) {
            Rectangle().fill(.white.opacity(0.12)).frame(height: 0.5)
        }
        .animation(.easeOut(duration: 0.35), value: first)
        .animation(.easeOut(duration: 0.35), value: bars)
        .clipped()
    }

    /// Vert, orangé (couleur Claude) seulement pour un vrai pic : haut de l'échelle
    /// ET au-dessus du seuil absolu.
    private static func color(_ ratio: Double, value: Double) -> Color {
        ratio > 0.75 && value >= orangeThreshold
            ? TerminalColors.prompt
            : TerminalColors.green.opacity(0.55 + 0.45 * ratio)
    }

    // MARK: - VU-mètre

    /// Échelle log absolue de meterFloor (10 t/s) au record : remplissage vert → ambre,
    /// graduations aux puissances de 10, repère de crête ; tout passe au rouge
    /// (avec un halo) quand le niveau bat le record.
    private func vuMeter(_ meter: PulseMeter, height: CGFloat) -> some View {
        let level = CGFloat(meter.position(meter.level))
        let peak = CGFloat(meter.position(meter.peak))
        let hot = meter.hot
        return ZStack(alignment: .bottom) {
            RoundedRectangle(cornerRadius: 1)
                .fill(.white.opacity(0.08))
            // Remplissage : dégradé sur toute la hauteur, masqué au niveau courant.
            LinearGradient(colors: hot ? [TerminalColors.red, TerminalColors.red]
                                       : [TerminalColors.green, TerminalColors.yellow, TerminalColors.amber],
                           startPoint: .bottom, endPoint: .top)
                .mask(alignment: .bottom) {
                    Rectangle().frame(height: level * height)
                }
                .animation(.easeOut(duration: 0.3), value: level)
            // Graduations : 100, 1k, 10k, 100k… sous le record
            ForEach(decades(meter), id: \.self) { pos in
                Rectangle()
                    .fill(.black.opacity(0.55))
                    .frame(height: 0.5)
                    .offset(y: -CGFloat(pos) * height)
            }
            // Repère de crête
            if peak > 0 {
                Rectangle()
                    .fill(hot ? TerminalColors.red : .white.opacity(0.9))
                    .frame(height: 1)
                    .offset(y: -max(0, peak * height - 1))
                    .animation(.linear(duration: PulseMonitor.sampleInterval), value: peak)
            }
        }
        .frame(width: meterWidth, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 1))
        .shadow(color: hot ? TerminalColors.red.opacity(0.9) : .clear, radius: hot ? 3 : 0)
        .animation(.easeInOut(duration: 0.25), value: hot)
    }

    /// Positions (0…1) des puissances de 10 entre le bas de l'échelle et le record.
    private func decades(_ meter: PulseMeter) -> [Double] {
        var out: [Double] = []
        var v = PulseMonitor.meterFloor * 10
        while v < meter.record {
            out.append(meter.position(v))
            v *= 10
        }
        return out
    }

    private static func recordText(_ meter: PulseMeter) -> String {
        var text = "VU-mètre : échelle log de 10 t/s au record, " + format(meter.record)
        if let at = meter.recordAt {
            text += " (" + at.formatted(.dateTime.day().month().year().hour().minute().locale(Locale(identifier: "fr_FR"))) + ")"
        }
        text += " ; graduations à 100, 1k, 10k… ; repère = crête récente. Rouge : record battu."
        return text
    }

    static func format(_ rate: Double) -> String {
        let fr = Locale(identifier: "fr_FR")
        switch rate {
        case 0: return "0 t/s"
        case ..<10: return rate.formatted(.number.precision(.fractionLength(1)).locale(fr)) + " t/s"
        case ..<1000: return "\(Int(rate.rounded())) t/s"
        case ..<100_000:
            return (rate / 1000).formatted(.number.precision(.fractionLength(1)).locale(fr)) + "k t/s"
        default:
            return "\(Int((rate / 1000).rounded()))k t/s"
        }
    }

    private static let helpText = """
        Pulsation : débit en tokens/s de tous les appels en cours, toutes sessions \
        confondues (sous-agents compris), pour le compte sélectionné ou la somme Σ.
        Tokens = entrée + écriture de cache + sortie (comme le compteur du jour).
        Chiffre : moyenne sur 20 s. Histogramme : 40 barres de 2 s (80 s), échelle racine.
        Un appel n'est connu qu'à sa fin : ses tokens sont alors étalés sur sa durée.
        """
}
