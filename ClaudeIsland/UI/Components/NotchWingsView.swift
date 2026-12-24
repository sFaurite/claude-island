//
//  NotchWingsView.swift
//  ClaudeIsland
//
//  Wings displayed on each side of the notch when menu bar is hidden (fullscreen)
//  Left wing: Anthropic rate limits  |  Right wing: activity heatmap + daily stats
//

import Combine
import SwiftUI
import os.log

// MARK: - Controller

@MainActor
final class NotchWingsController: ObservableObject {
    @Published var rateLimits: RateLimitData?
    /// Comptes supplémentaires (~/.config/claude-comptes/comptes.json), sans le principal.
    @Published var otherLimits: [AccountRateLimits] = RateLimitService.others.map {
        AccountRateLimits(account: $0.account, data: RateLimitService.loadFromDisk(account: $0.account))
    }
    @Published var stats: DailyStats?
    /// Statistiques par compte (id de compte), pour les panneaux étendus.
    @Published var statsByAccount: [String: DailyStats] = [:]
    @Published var tick: Bool = false // forces view refresh for staleness check

    private static let logger = Logger(subsystem: "com.claudeisland", category: "NotchWingsController")
    private var refreshTimer: Timer?
    private var tickTimer: Timer?
    private var activity: NSObjectProtocol?

    init() {
        // Rate limits : chargement instantané depuis le cache disque (~1ms)
        self.rateLimits = RateLimitService.loadFromDisk()

        // Stats : chargement depuis le fichier cache (async pour ne pas bloquer le main thread)
        Task { @MainActor [weak self] in
            let loaded = await Task.detached { StatsReader.readAll() }.value
            // Ne pas écraser si startAutoRefresh() a déjà mis à jour entre-temps
            if self?.stats == nil {
                self?.stats = loaded?.all
                self?.statsByAccount = loaded?.byAccount ?? [:]
            }
        }
    }

    func refresh() {
        Task {
            async let rl = fetchRateLimits()
            async let others = fetchOtherLimits()
            async let st = Task.detached { StatsReader.readAll() }.value

            rateLimits = await rl
            otherLimits = await others
            let set = await st
            stats = set?.all
            statsByAccount = set?.byAccount ?? [:]
        }
    }

    func startAutoRefresh() {
        // Prevent App Nap from suspending the refresh/tick timers.
        // Without this, LSUIElement apps that are never frontmost see their
        // scheduled timers coalesced indefinitely — the rate-limit pill freezes
        // on a stale value (e.g. "4h") until a UI event wakes the runloop.
        if activity == nil {
            activity = Foundation.ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep],
                reason: "Notch wings rate-limit refresh"
            )
        }

        refresh()
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refresh()
            }
        }
        // Tick every 30s to re-evaluate staleness in the view
        tickTimer?.invalidate()
        tickTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tick.toggle()
            }
        }
    }

    func stopAutoRefresh() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        tickTimer?.invalidate()
        tickTimer = nil
        if let activity {
            Foundation.ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }

    private func fetchRateLimits() async -> RateLimitData? {
        do {
            let data = try await RateLimitService.shared.fetch()
            return data
        } catch {
            Self.logger.warning("Rate limit fetch failed: \(error.localizedDescription, privacy: .public)")
            return rateLimits
        }
    }

    /// Un relevé par compte supplémentaire ; en cas d'échec (pas encore connecté,
    /// 429), on garde la valeur précédente ou le cache disque.
    private func fetchOtherLimits() async -> [AccountRateLimits] {
        var result: [AccountRateLimits] = []
        for service in RateLimitService.others {
            let previous = otherLimits.first(where: { $0.id == service.account.id })?.data
            do {
                result.append(AccountRateLimits(account: service.account, data: try await service.fetch()))
            } catch {
                let fallback = previous ?? RateLimitService.loadFromDisk(account: service.account)
                // Un quota factice resté sur le disque ne survit pas à la fin de la démo.
                result.append(AccountRateLimits(account: service.account, data: fallback?.demo == true ? nil : fallback))
            }
        }
        return result
    }
}

// MARK: - Wing Section

enum WingSection: Equatable {
    case rateLimitFable, rateLimit5h, rateLimit7j, overage
    case heatmap, tokensAllTime, tokensToday, daily, record
    case pulse

    /// Map from element id to WingSection
    static func from(elementId: String) -> WingSection? {
        switch elementId {
        case "fable":         return .rateLimitFable
        case "5h":            return .rateLimit5h
        case "7j":            return .rateLimit7j
        case "heatmap":       return .heatmap
        case "tokensAllTime": return .tokensAllTime
        case "tokensToday":   return .tokensToday
        case "lastDay":       return .daily
        case "record":        return .record
        case "pulse":         return .pulse
        default:              return nil
        }
    }

    /// Determine side dynamically from wingsElements config
    func isLeft(in elements: [WingElement]) -> Bool {
        switch self {
        case .overage:
            return elements.first(where: { $0.id == "5h" })?.side == .left
        case .rateLimitFable:
            return elements.first(where: { $0.id == "fable" })?.side == .left
        case .rateLimit5h:
            return elements.first(where: { $0.id == "5h" })?.side == .left
        case .rateLimit7j:
            return elements.first(where: { $0.id == "7j" })?.side == .left
        case .heatmap:
            return elements.first(where: { $0.id == "heatmap" })?.side == .left
        case .tokensAllTime:
            return elements.first(where: { $0.id == "tokensAllTime" })?.side == .left
        case .tokensToday:
            return elements.first(where: { $0.id == "tokensToday" })?.side == .left
        case .daily:
            return elements.first(where: { $0.id == "lastDay" })?.side == .left
        case .record:
            return elements.first(where: { $0.id == "record" })?.side == .left
        case .pulse:
            return elements.first(where: { $0.id == "pulse" })?.side == .left
        }
    }
}

// MARK: - Wings View

struct NotchWingsView: View {
    let rateLimits: RateLimitData?
    /// Quotas des comptes supplémentaires : un groupe de pastilles par compte, préfixé
    /// de son initiale ; le compte principal reste au plus près de l'encoche.
    var otherLimits: [AccountRateLimits] = []
    let stats: DailyStats?
    /// Statistiques par compte : les panneaux étendus basculent entre C, M et Σ.
    var statsByAccount: [String: DailyStats] = [:]
    let notchWidth: CGFloat
    let height: CGFloat
    var tick: Bool = false // triggers re-render for staleness
    @Binding var expandedSection: WingSection?
    @Binding var expandedHeight: CGFloat

    @AppStorage("wingsLayout") private var wingsLayoutRaw: String = WingsLayout.both.rawValue
    @AppStorage("wingsFontSize") private var fontSizeRaw: Double = 10
    /// Panneau all-time : affichage par jour (false) ou par mois (true).
    @AppStorage("allTimeCostMonthly") private var allTimeMonthly: Bool = false
    /// Panneau all-time : vue « cost » (coût, projection) ou « models » (détail par modèle).
    @AppStorage("allTimeView") private var allTimeView: String = "cost"
    /// Vue Modèles : « bars » (histogramme) ou « graph » (courbes dans le temps).
    @AppStorage("allTimeModelStyle") private var modelStyleRaw: String = "bars"
    @AppStorage("allTimeModelCurve") private var modelCurveRaw: String = ModelCurve.value.rawValue
    @AppStorage("allTimeModelMetric") private var modelMetricRaw: String = ModelMetric.cost.rawValue
    @AppStorage("allTimeModelPeriod") private var modelPeriodRaw: String = ModelPeriod.all.rawValue
    /// Familles masquées (valeurs séparées par des virgules).
    @AppStorage("allTimeModelHidden") private var modelHiddenRaw: String = ""
    /// Record : jour au plus de tokens (false) ou au coût API le plus élevé (true).
    @AppStorage("recordByCost") private var recordByCost: Bool = false
    /// Sélecteur général : id de compte, ou "all" (Σ, par défaut). Il pilote la heatmap
    /// et les compteurs des ailes et tous les panneaux étendus ; les barres de quota
    /// de l'encoche restent, elles, toujours affichées pour tous les comptes.
    @AppStorage("statsScope") private var statsScope: String = "all"
    /// Panneau de la pulsation : largeur choisie à la poignée (bornée à la place disponible).
    @AppStorage("pulsePanelWidth") private var pulsePanelWidth: Double = Double(PulseDetailPanel.defaultWidth)
    /// Panneau heatmap : largeur choisie à la poignée (0 = tout l'historique, borné à la place).
    @AppStorage("heatmapPanelWidth") private var heatmapPanelWidth: Double = 0
    @State private var heatmapDragWidth: CGFloat?
    @State private var heatmapHover: HeatmapHover?
    /// Période du dégradé de la heatmap (secondes depuis 2001, 0 = borne absente) et
    /// période provisoire pendant le glisser d'une barre.
    @AppStorage("heatmapSelectionStart") private var heatmapSelectionStart: Double = 0
    @AppStorage("heatmapSelectionEnd") private var heatmapSelectionEnd: Double = 0
    @State private var heatmapSelectionDrag: HeatmapSelection?
    /// Position des panneaux déplacés (décalage x,y par section, JSON) et panneaux
    /// en pleine largeur (sections séparées par des virgules).
    @AppStorage("wingPanelOffsets") private var panelOffsetsRaw: String = ""
    @AppStorage("maximizedWingPanels") private var maximizedRaw: String = ""
    /// Décalage provisoire pendant le déplacement d'un panneau
    @State private var panelDrag: CGSize?
    @State private var panelDragStart: CGSize?
    /// Taille du panneau ouvert (colonne d'onglets comprise), pour borner le déplacement
    @State private var panelSize: CGSize = .zero
    @State private var panelControlsHovered = false
    /// Pendant un redimensionnement : glissement horizontal qui garde fixe le bord
    /// opposé à la poignée tirée (le panneau est ancré côté encoche).
    @State private var resizeShift: CGFloat = 0
    /// Largeur de la vue entière (pour borner les panneaux redimensionnables).
    @State private var totalWidth: CGFloat = 0
    /// En-tête du tableau de projection survolé (bulle d'aide).
    @State private var hoveredProjectionHeader: Int?
    @AppStorage("wingsElements") private var wingsElementsData: Data = {
        (try? JSONEncoder().encode(WingElement.defaultElements)) ?? Data()
    }()

    private var layout: WingsLayout { WingsLayout(rawValue: wingsLayoutRaw) ?? .both }
    private var fontSize: CGFloat { CGFloat(fontSizeRaw) }
    private var wingsElements: [WingElement] {
        (try? JSONDecoder().decode([WingElement].self, from: wingsElementsData)) ?? WingElement.defaultElements
    }
    private var leftElements: [WingElement] {
        wingsElements.filter { $0.side == .left && $0.visible }
    }
    private var rightElements: [WingElement] {
        wingsElements.filter { $0.side == .right && $0.visible }
    }
    private var wingFont: Font { Font.system(size: fontSize, weight: .medium, design: .monospaced) }
    private var smallFont: Font { Font.system(size: fontSize - 1, weight: .medium, design: .monospaced) }
    private var boldFont: Font { Font.system(size: fontSize - 1, weight: .bold, design: .monospaced) }
    private let wingPadding: CGFloat = 6
    /// Marge extérieure de la vue et espace réservé de part et d'autre de l'encoche.
    private let outerPadding: CGFloat = 5
    private let notchGap: CGFloat = 10
    private let wingCornerRadius: CGFloat = 6
    private var detailPanelHeight: CGFloat {
        guard let section = expandedSection else { return 108 }
        let base = basePanelHeight(section) + panelOffset(section).height
        // Sélecteur en onglets verticaux sur le bord droit : il n'ajoute pas de hauteur,
        // il en impose seulement un minimum.
        return showsScopeSwitch(section) ? max(base, scopeSwitchHeight) : base
    }

    private func basePanelHeight(_ section: WingSection) -> CGFloat {
        switch section {
        case .daily:
            // Place réservée pour le périmètre le plus long (le panneau ne change pas de taille).
            let rows = allScopes.compactMap { statsFor($0)?.last7Days.count }.max() ?? 0
            guard rows > 0 else { return 108 }
            return CGFloat(20 + 18 + rows * 18)
        case .tokensAllTime where allTimeView == "models":
            // Marges, titre, onglets, 2 lignes de bascules, pastilles, synthèse
            // (6 intervalles de 8), corps (histogramme ou graphe)
            return 6 * fontSize + 108 + ModelUsageStyle.bodyHeight(fontSize: fontSize, graph: modelStyle == "graph")
        case .pulse:
            return PulseDetailPanel.height(fontSize: fontSize, width: pulseWidth)
        case .heatmap:
            return heatmapPanelHeight
        case .tokensAllTime:
            // Bloc de base + onglets + tableau de projection (titre, en-tête,
            // 3 lignes) + graphe de tendance (légende, 90 pt, note)
            return 108 + allTimeTabsHeight + 8 + 5 * (fontSize + 6) + 8 + 90 + 2 * (fontSize + 6) + 16
        default:
            return 108
        }
    }

    var body: some View {
        let _ = tick // consumed to trigger re-render for staleness
        HStack(alignment: .top, spacing: 0) {
            if layout.showLeft {
                VStack(alignment: .trailing, spacing: 4) {
                    leftWingBar
                    if let section = expandedSection, section.isLeft(in: wingsElements), !isMaximized(section) {
                        placedPanel(for: section)
                            .transition(.asymmetric(
                                insertion: .move(edge: .top).combined(with: .opacity),
                                removal: .opacity
                            ))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            } else {
                Color.clear
                    .frame(maxWidth: .infinity)
                    .allowsHitTesting(false)
            }

            Color.clear
                .frame(width: notchWidth + notchGap, height: height)
                .allowsHitTesting(false)

            if layout.showRight {
                VStack(alignment: .leading, spacing: 4) {
                    rightWingBar
                    if let section = expandedSection, !section.isLeft(in: wingsElements), !isMaximized(section) {
                        placedPanel(for: section)
                            .transition(.asymmetric(
                                insertion: .move(edge: .top).combined(with: .opacity),
                                removal: .opacity
                            ))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Color.clear
                    .frame(maxWidth: .infinity)
                    .allowsHitTesting(false)
            }
        }
        // Panneau en pleine largeur : sous les deux ailes, encoche comprise.
        .overlay(alignment: .top) {
            if let section = expandedSection, isMaximized(section) {
                detailPanel(for: section)
                    .padding(.top, height + 4)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, outerPadding)
        .background(alignment: .top) {
            Color.black
                .frame(height: height)
                .frame(maxWidth: .infinity)
                .allowsHitTesting(false)
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: expandedSection)
        .onChange(of: expandedSection) { _, newValue in
            expandedHeight = newValue != nil ? detailPanelHeight + 8 : 0
        }
        .onChange(of: allTimeView) { _, _ in
            if expandedSection == .tokensAllTime { expandedHeight = detailPanelHeight + 8 }
        }
        .onChange(of: modelStyleRaw) { _, _ in
            if expandedSection == .tokensAllTime { expandedHeight = detailPanelHeight + 8 }
        }
        .onChange(of: statsScope) { _, _ in
            if expandedSection != nil { expandedHeight = detailPanelHeight + 8 }
        }
        .onChange(of: pulseWidth) { _, _ in
            if expandedSection == .pulse { expandedHeight = detailPanelHeight + 8 }
        }
        .onChange(of: panelDrag) { _, _ in
            if expandedSection != nil { expandedHeight = detailPanelHeight + 8 }
        }
        .onChange(of: panelOffsetsRaw) { _, _ in
            if expandedSection != nil { expandedHeight = detailPanelHeight + 8 }
        }
        .onChange(of: maximizedRaw) { _, _ in
            if expandedSection != nil { expandedHeight = detailPanelHeight + 8 }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { totalWidth = $0 }

    }

    // MARK: - Toggle


    private var pulseWidth: CGFloat {
        if isMaximized(.pulse) { return max(PulseDetailPanel.minWidth, fullPanelWidth) }
        return min(max(PulseDetailPanel.minWidth, CGFloat(pulsePanelWidth)), max(PulseDetailPanel.minWidth, fullPanelWidth))
    }

    // MARK: - Déplacement et pleine largeur des panneaux

    /// Colonne d'onglets de compte accolée aux panneaux
    private static let scopeSwitchWidth: CGFloat = 30

    /// Largeur d'un panneau en pleine largeur (hors colonne d'onglets)
    private var fullPanelWidth: CGFloat {
        totalWidth - 2 * outerPadding - (multiAccount ? Self.scopeSwitchWidth : 0)
    }

    /// Place d'un côté de l'encoche
    private var sideWidth: CGFloat {
        (totalWidth - 2 * outerPadding - (notchWidth + notchGap)) / 2
    }

    private static func key(_ section: WingSection) -> String { "\(section)" }

    /// Seuls les panneaux redimensionnables passent en pleine largeur.
    private func isMaximizable(_ section: WingSection) -> Bool { section == .pulse || section == .heatmap }

    private func isMaximized(_ section: WingSection) -> Bool {
        isMaximizable(section) && maximizedRaw.split(separator: ",").contains(Substring(Self.key(section)))
    }

    private func toggleMaximized(_ section: WingSection) {
        var set = Set(maximizedRaw.split(separator: ",").map(String.init))
        let k = Self.key(section)
        if set.contains(k) { set.remove(k) } else { set.insert(k) }
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
            maximizedRaw = set.sorted().joined(separator: ",")
        }
    }

    private var storedOffsets: [String: [Double]] {
        (try? JSONDecoder().decode([String: [Double]].self, from: Data(panelOffsetsRaw.utf8))) ?? [:]
    }

    /// Décalage du panneau (provisoire pendant le déplacement), borné à l'écran :
    /// à l'horizontale d'un bord à l'autre (sous l'encoche et l'autre aile compris),
    /// vers le bas seulement.
    private func panelOffset(_ section: WingSection) -> CGSize {
        guard !isMaximized(section) else { return .zero }
        let stored = storedOffsets[Self.key(section)].map { CGSize(width: $0.first ?? 0, height: $0.last ?? 0) } ?? .zero
        let base = panelDrag ?? stored
        return clampOffset(CGSize(width: base.width + resizeShift, height: base.height), section: section)
    }

    /// Suivi d'un redimensionnement : le bord tiré suit la souris, l'autre reste
    /// en place. Panneau gauche ancré par son bord droit (poignée droite : on le
    /// glisse d'autant), panneau droit par son bord gauche (poignée gauche).
    private func liveResize(_ section: WingSection, committedWidth: CGFloat) -> (CGFloat?, Bool) -> Void {
        { width, leading in
            let anchoredRight = section.isLeft(in: wingsElements)
            if let width {
                let d = width - committedWidth
                resizeShift = anchoredRight ? (leading ? 0 : d) : (leading ? -d : 0)
            } else {
                let off = panelOffset(section)
                resizeShift = 0
                storeOffset(off, for: section)
            }
        }
    }

    private func clampOffset(_ offset: CGSize, section: WingSection) -> CGSize {
        // Repère : la largeur utile de la vue (marges ôtées). Panneau gauche collé à
        // l'encoche par son bord droit (en sideWidth), panneau droit par son bord
        // gauche (en full − sideWidth).
        // Bord gauche du panneau (L) borné à [0, full − largeur].
        let full = totalWidth - 2 * outerPadding
        let w = min(panelSize.width, full)
        let x: CGFloat
        if section.isLeft(in: wingsElements) {
            // L = sideWidth − w + x
            x = min(full - sideWidth, max(w - sideWidth, offset.width))
        } else {
            // L = full − sideWidth + x
            x = min(sideWidth - w, max(sideWidth - full, offset.width))
        }
        let maxDown = (NSScreen.main?.frame.height ?? 900) * 0.6
        return CGSize(width: x.rounded(), height: min(maxDown, max(0, offset.height)).rounded())
    }

    private func storeOffset(_ offset: CGSize, for section: WingSection) {
        var all = storedOffsets
        if offset == .zero { all.removeValue(forKey: Self.key(section)) }
        else { all[Self.key(section)] = [offset.width, offset.height] }
        panelOffsetsRaw = (try? String(data: JSONEncoder().encode(all), encoding: .utf8)) ?? ""
    }

    /// Panneau sous son aile, à sa position choisie.
    private func placedPanel(for section: WingSection) -> some View {
        detailPanel(for: section)
            .onGeometryChange(for: CGSize.self) { $0.size } action: { panelSize = $0 }
            .offset(panelOffset(section))
    }

    /// Pastille en haut du panneau : poignée de déplacement (double-clic : position
    /// d'origine) et, pour les panneaux redimensionnables, pleine largeur / retour.
    private func panelControls(for section: WingSection) -> some View {
        let maximized = isMaximized(section)
        return HStack(spacing: 6) {
            if !maximized {
                Image(systemName: "arrow.up.and.down.and.arrow.left.and.right")
                    .frame(width: 14, height: 12)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { value in
                                let start = panelDragStart ?? panelOffset(section)
                                panelDragStart = start
                                panelDrag = clampOffset(CGSize(width: start.width + value.translation.width,
                                                               height: start.height + value.translation.height),
                                                        section: section)
                            }
                            .onEnded { _ in
                                if let off = panelDrag { storeOffset(off, for: section) }
                                panelDrag = nil
                                panelDragStart = nil
                            }
                    )
                    .simultaneousGesture(TapGesture(count: 2).onEnded {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                            storeOffset(.zero, for: section)
                        }
                    })
                    .onHover { inside in
                        if inside { NSCursor.openHand.push() } else { NSCursor.pop() }
                    }
                    .help("Glisser pour déplacer le panneau · double-clic : position d'origine")
            }
            if isMaximizable(section) {
                Image(systemName: maximized ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .frame(width: 14, height: 12)
                    .contentShape(Rectangle())
                    .onTapGesture { toggleMaximized(section) }
                    .help(maximized ? "Revenir à la taille précédente" : "Pleine largeur")
            }
        }
        .font(.system(size: 8, weight: .bold))
        .foregroundColor(.white.opacity(panelControlsHovered || panelDrag != nil ? 0.85 : 0.35))
        .padding(.horizontal, 5)
        .background(Capsule().fill(.white.opacity(panelControlsHovered ? 0.14 : 0.06)))
        .onHover { panelControlsHovered = $0 }
        .padding(.top, 2)
    }

    private func toggleSection(_ section: WingSection) {
        if expandedSection == section {
            expandedSection = nil
        } else {
            expandedSection = section
        }
    }

    private var wingBackground: some View {
        RoundedRectangle(cornerRadius: wingCornerRadius)
            .fill(.black.opacity(0.7))
            .background(
                RoundedRectangle(cornerRadius: wingCornerRadius)
                    .fill(.ultraThinMaterial)
            )
    }

    // MARK: - Left Wing Bar (Rate Limits)

    private let staleThreshold: TimeInterval = 600 // 10 minutes

    private var leftWingBar: some View {
        HStack(spacing: 6) {
            dynamicWingContent(for: .left)
        }
        .padding(.horizontal, wingPadding)
        .padding(.vertical, 4)
        .frame(height: height)
        .background(wingBackground)
        .clipShape(RoundedRectangle(cornerRadius: wingCornerRadius))
    }

    // MARK: - Right Wing Bar (Heatmap + Stats)

    private var rightWingBar: some View {
        HStack(spacing: 5) {
            dynamicWingContent(for: .right)
        }
        .padding(.horizontal, wingPadding)
        .padding(.vertical, 4)
        .frame(height: height)
        .background(wingBackground)
        .clipShape(RoundedRectangle(cornerRadius: wingCornerRadius))
    }

    // MARK: - Dynamic Wing Content

    @ViewBuilder
    private func dynamicWingContent(for side: WingSide) -> some View {
        let visibleElements = wingsElements.filter { $0.side == side && $0.visible }
        let hasRateLimits = rateLimits != nil
        // Un élément de stats garde sa place s'il a du contenu dans au moins un périmètre.
        let hasStats = allScopes.contains { statsFor($0) != nil }
        let needsData = visibleElements.contains { ["fable", "5h", "7j"].contains($0.id) } ? hasRateLimits : true
        let needsStats = visibleElements.contains { ["heatmap", "tokensAllTime", "tokensToday", "lastDay", "record"].contains($0.id) } ? hasStats : true

        let hasQuota = visibleElements.contains { Self.quotaElementIDs.contains($0.id) }
        if visibleElements.isEmpty || (!needsData && !needsStats) {
            Text("—")
                .font(wingFont)
                .foregroundColor(.white.opacity(0.4))
        } else {
            let multi = hasOtherAccounts && hasQuota

            // Stale warning for rate limits on this side (en multi-compte : dans chaque ligne)
            if !multi, let rl = rateLimits,
               visibleElements.contains(where: { $0.id == "fable" || $0.id == "5h" || $0.id == "7j" }),
               rl.fetchedAt.timeIntervalSinceNow < -staleThreshold {
                staleWarning(since: rl.fetchedAt)
            }

            // Éléments réellement rendus (évite un séparateur orphelin quand un élément est vide, ex. 5h nul).
            // En multi-compte, les pastilles de quota du côté forment un seul bloc, à la place de la première.
            let renderedElements = renderedWingElements(visibleElements, multi: multi)
            let firstStatsID = renderedElements.first(where: { Self.statsElementIDs.contains($0.id) })?.id
            ForEach(Array(renderedElements.enumerated()), id: \.element.id) { index, element in
                if index > 0 {
                    // Separator: vertical bar around heatmap / pulse, dot between others
                    if Self.graphElementIDs.contains(element.id) || Self.graphElementIDs.contains(renderedElements[index - 1].id) {
                        Rectangle().fill(.white.opacity(0.15)).frame(width: 1, height: 20)
                            .allowsHitTesting(false)
                    } else {
                        // Compte sans activité : les points entre emplacements vides disparaissent (la place reste).
                        Text("·").font(wingFont).foregroundColor(.white.opacity(0.2))
                            .opacity(scopedStats == nil && Self.statsElementIDs.contains(element.id) ? 0 : 1)
                            .allowsHitTesting(false)
                    }
                }

                Group {
                if multi && Self.quotaElementIDs.contains(element.id) {
                    quotaRows(visibleElements.filter { Self.quotaElementIDs.contains($0.id) })
                } else if Self.statsElementIDs.contains(element.id) {
                    // Place du plus grand périmètre réservée par des copies invisibles ;
                    // « aucune activité » dans le premier emplacement si le compte est vide.
                    ZStack(alignment: .leading) {
                        ForEach(otherScopes, id: \.self) { scope in
                            wingElementView(for: element, stats: statsFor(scope))
                                .hidden()
                                .allowsHitTesting(false)
                        }
                        if scopedStats == nil && element.id == firstStatsID {
                            Text("aucune activité")
                                .font(wingFont)
                                .foregroundColor(.white.opacity(0.4))
                                .fixedSize()
                        } else {
                            wingElementView(for: element, stats: scopedStats)
                        }
                    }
                } else {
                    wingElementView(for: element, stats: scopedStats)
                }
                }
                // Taille naturelle pour tous, sauf la heatmap : elle prend la place
                // restante dans l'aile (semaines anciennes masquées si besoin).
                .fixedSize(horizontal: element.id != "heatmap", vertical: false)
            }

            // Overage pill (always follows rate limits if present on this side)
            if !multi, let rl = rateLimits, rl.overageUtilization > 0,
               visibleElements.contains(where: { $0.id == "5h" || $0.id == "7j" }) {
                overagePill(utilization: rl.overageUtilization)
                    .contentShape(Rectangle())
                    .onTapGesture { toggleQuota(.overage, account: nil) }
            }
        }
    }

    private func staleWarning(since date: Date) -> some View {
        HStack(spacing: 3) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: fontSize - 2))
            Text(formatElapsed(since: date))
                .font(smallFont)
        }
        .foregroundColor(TerminalColors.amber)
        .allowsHitTesting(false)
    }

    // MARK: - Comptes supplémentaires

    private static let quotaElementIDs: Set<String> = ["fable", "5h", "7j"]
    /// Éléments graphiques, séparés de leurs voisins par un trait vertical.
    private static let graphElementIDs: Set<String> = ["heatmap", "pulse"]
    private static let statsElementIDs: Set<String> = ["heatmap", "tokensAllTime", "tokensToday", "lastDay", "record"]

    /// Au moins un compte supplémentaire a un quota à montrer (connecté ou en démo).
    private var hasOtherAccounts: Bool { otherLimits.contains { $0.data != nil } }

    private func renderedWingElements(_ visible: [WingElement], multi: Bool) -> [WingElement] {
        guard multi, let firstQuota = visible.first(where: { Self.quotaElementIDs.contains($0.id) }) else {
            return visible.filter { wingElementHasContent($0) }
        }
        return visible.filter { element in
            Self.quotaElementIDs.contains(element.id) ? element.id == firstQuota.id : wingElementHasContent(element)
        }
    }

    private struct QuotaRowModel: Identifiable {
        let id: String
        let account: ClaudeAccount
        let data: RateLimitData?
        /// nil = compte principal (convention de toggleQuota)
        let accountID: String?
    }

    /// Bloc de quotas multi-compte, dans la hauteur de l'aile : une colonne de
    /// cartouches (C, M…), puis une colonne par quota dont le libellé (« Fable »,
    /// « 7j ») est commun et centré, avec une barre par compte empilée à sa droite.
    private func quotaRows(_ quotaElements: [WingElement]) -> some View {
        let primary = ClaudeAccount.all.first ?? .primary
        let rows = [QuotaRowModel(id: primary.id, account: primary, data: rateLimits, accountID: nil)]
            + otherLimits.filter { $0.data != nil }.map {
                QuotaRowModel(id: $0.id, account: $0.account, data: $0.data, accountID: $0.account.id)
            }
        let rowHeight = max(10, (height - 8) / CGFloat(rows.count))
        let columns = quotaElements.filter { element in
            rows.contains { row in row.data.map { quotaHasContent(element.id, $0) } ?? false }
        }
        let anyOverage = rows.contains { ($0.data?.overageUtilization ?? 0) > 0 }

        return HStack(spacing: 5) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(rows) { row in
                    HStack(spacing: 2) {
                        accountBadge(row.account, demo: row.data?.demo == true, height: rowHeight - 3,
                                     active: statsScope == "all" || statsScope == row.account.id)
                            .contentShape(Rectangle())
                            .onTapGesture { selectAccount(row.account.id) }
                        if let data = row.data, data.demo != true, data.fetchedAt.timeIntervalSinceNow < -staleThreshold {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: fontSize - 3))
                                .foregroundColor(TerminalColors.amber)
                                .help("Quota relevé " + formatElapsed(since: data.fetchedAt))
                        }
                    }
                    .frame(height: rowHeight)
                }
            }
            ForEach(Array(columns.enumerated()), id: \.element.id) { index, element in
                if index > 0 {
                    Text("·").font(wingFont).foregroundColor(.white.opacity(0.2))
                        .allowsHitTesting(false)
                }
                HStack(spacing: 4) {
                    Text(Self.quotaLabel(element.id))
                        .font(boldFont)
                        .foregroundColor(.white.opacity(0.5))
                        .fixedSize()
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(rows) { row in
                            Group {
                                if let data = row.data, quotaHasContent(element.id, data) {
                                    quotaPillBody(element.id, data: data, account: row.accountID)
                                } else {
                                    Text("—").font(smallFont).foregroundColor(.white.opacity(0.3))
                                }
                            }
                            .frame(height: rowHeight)
                        }
                    }
                }
            }
            if anyOverage {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { row in
                        Group {
                            if let data = row.data, data.overageUtilization > 0 {
                                overagePill(utilization: data.overageUtilization)
                                    .contentShape(Rectangle())
                                    .onTapGesture { toggleQuota(.overage, account: row.accountID) }
                            } else {
                                Color.clear.frame(width: 1)
                            }
                        }
                        .frame(height: rowHeight)
                    }
                }
            }
        }
    }

    private static func quotaLabel(_ id: String) -> String {
        switch id {
        case "fable": return "Fable"
        default: return id
        }
    }

    /// Cartouches de l'encoche = sélecteur général. Tous allumés : Σ. Un clic sur un
    /// cartouche n'allume que lui ; un nouveau clic sur le même revient à Σ.
    private func selectAccount(_ id: String) {
        statsScope = statsScope == id ? "all" : id
    }

    /// Libellé court (I, II) dans un cartouche blanc de hauteur fixe : les cartouches
    /// empilés ne se touchent pas, ont tous la largeur du plus long libellé et le
    /// libellé y est centré. Éteint quand le compte n'est pas dans le périmètre affiché.
    private func accountBadge(_ account: ClaudeAccount, demo: Bool, height: CGFloat? = nil, active: Bool = true) -> some View {
        let h = height ?? (fontSize + 2)
        let font = Font.system(size: max(7, h - 2), weight: .bold, design: .serif)
        let widest = ClaudeAccount.all.map(\.short).max { $0.count < $1.count } ?? account.short
        let help: String
        if !multiAccount {
            help = account.label
        } else if statsScope == account.id {
            help = "\(account.label) seul — cliquer pour revenir à la somme (Σ)"
        } else {
            help = "\(account.label)\(demo ? " (quota factice)" : "") — cliquer pour n'afficher que ce compte"
        }
        return ZStack {
            Text(widest).font(font).hidden()
            Text(account.short)
                .font(font)
                .foregroundColor(active ? .black.opacity(0.85) : .white.opacity(0.45))
        }
        .padding(.horizontal, 3)
        .frame(height: h)
        .background(RoundedRectangle(cornerRadius: 3).fill(.white.opacity(active ? 0.7 : 0.15)))
        .fixedSize()
        .help(help)
    }

    private func quotaHasContent(_ id: String, _ rl: RateLimitData) -> Bool {
        switch id {
        case "fable": return rl.fableUtilization != nil && rl.fableReset != nil
        case "5h": return rl.fiveHourUtilization != nil && rl.fiveHourReset != nil
        default: return true
        }
    }

    /// Pastille de quota d'un compte (nil = compte principal) ; un clic ouvre son détail.
    @ViewBuilder
    private func quotaPill(_ id: String, data rl: RateLimitData, account: String?) -> some View {
        switch id {
        case "fable":
            if let util = rl.fableUtilization, let reset = rl.fableReset {
                rateLimitPill(label: "Fable", utilization: util, reset: reset, forceUnit: .days, windowSeconds: 7 * 86400)
                    .contentShape(Rectangle())
                    .onTapGesture { toggleQuota(.rateLimitFable, account: account) }
            }
        case "5h":
            if let util = rl.fiveHourUtilization, let reset = rl.fiveHourReset {
                rateLimitPill(label: "5h", utilization: util, reset: reset, forceUnit: nil, windowSeconds: 5 * 3600)
                    .contentShape(Rectangle())
                    .onTapGesture { toggleQuota(.rateLimit5h, account: account) }
            }
        case "7j":
            rateLimitPill(label: "7j", utilization: rl.sevenDayUtilization, reset: rl.sevenDayReset, forceUnit: .days, windowSeconds: 7 * 86400)
                .contentShape(Rectangle())
                .onTapGesture { toggleQuota(.rateLimit7j, account: account) }
        default:
            EmptyView()
        }
    }

    /// Barre + pourcentage + reset d'un quota (sans libellé : colonne multi-compte).
    @ViewBuilder
    private func quotaPillBody(_ id: String, data rl: RateLimitData, account: String?) -> some View {
        switch id {
        case "fable":
            if let util = rl.fableUtilization, let reset = rl.fableReset {
                rateLimitPillBody(utilization: util, reset: reset, forceUnit: .days, windowSeconds: 7 * 86400,
                                  combined: combinedQuota("fable", account: account))
                    .contentShape(Rectangle())
                    .onTapGesture { toggleQuota(.rateLimitFable, account: account) }
            }
        case "5h":
            if let util = rl.fiveHourUtilization, let reset = rl.fiveHourReset {
                rateLimitPillBody(utilization: util, reset: reset, forceUnit: nil, windowSeconds: 5 * 3600,
                                  combined: combinedQuota("5h", account: account))
                    .contentShape(Rectangle())
                    .onTapGesture { toggleQuota(.rateLimit5h, account: account) }
            }
        case "7j":
            rateLimitPillBody(utilization: rl.sevenDayUtilization, reset: rl.sevenDayReset, forceUnit: .days, windowSeconds: 7 * 86400,
                              combined: combinedQuota("7j", account: account))
                .contentShape(Rectangle())
                .onTapGesture { toggleQuota(.rateLimit7j, account: account) }
        default:
            EmptyView()
        }
    }

    /// Ouvre (ou referme) le détail d'un quota ; un clic sur la même pastille d'un
    /// autre compte bascule le panneau sur ce compte au lieu de le fermer.
    private func toggleQuota(_ section: WingSection, account: String?) {
        // Barre d'un compte : le sélecteur général passe sur ce compte.
        let id = account ?? ClaudeAccount.all.first?.id ?? "all"
        let target = hasOtherAccounts ? id : statsScope
        if expandedSection == section && statsScope == target {
            expandedSection = nil
        } else {
            statsScope = target
            expandedSection = section
        }
    }

    /// Quota affiché dans le panneau de détail, et suffixe de titre quand il y a plusieurs comptes.
    private var detailLimits: RateLimitData? { limitsFor(statsScope) }

    private func limitsFor(_ scope: String) -> RateLimitData? {
        guard hasOtherAccounts else { return rateLimits }
        if scope == "all" { return combinedLimits }
        if scope == ClaudeAccount.all.first?.id { return rateLimits }
        return otherLimits.first(where: { $0.id == scope })?.data
    }

    /// Σ : part utilisée de la capacité cumulée des comptes (abonnements de même
    /// taille) = moyenne des taux ; reset moyen, ce qui donne l'attendu moyen.
    private var combinedLimits: RateLimitData? {
        let all = ([rateLimits] + otherLimits.map(\.data)).compactMap { $0 }
        guard !all.isEmpty else { return nil }
        func mean(_ xs: [Double]) -> Double? { xs.isEmpty ? nil : xs.reduce(0, +) / Double(xs.count) }
        func meanDate(_ ds: [Date]) -> Date? {
            ds.isEmpty ? nil : Date(timeIntervalSinceReferenceDate: ds.map(\.timeIntervalSinceReferenceDate).reduce(0, +) / Double(ds.count))
        }
        let fables = all.compactMap { r in r.fableUtilization.flatMap { u in r.fableReset.map { (u, $0) } } }
        let fives = all.compactMap { r in r.fiveHourUtilization.flatMap { u in r.fiveHourReset.map { (u, $0) } } }
        return RateLimitData(
            fiveHourUtilization: mean(fives.map(\.0)),
            fiveHourReset: meanDate(fives.map(\.1)),
            sevenDayUtilization: mean(all.map(\.sevenDayUtilization)) ?? 0,
            sevenDayReset: meanDate(all.map(\.sevenDayReset)) ?? Date(),
            overageUtilization: mean(all.map(\.overageUtilization)) ?? 0,
            fableUtilization: mean(fables.map(\.0)),
            fableReset: meanDate(fables.map(\.1)),
            fetchedAt: all.map(\.fetchedAt).min() ?? Date(),
            demo: all.contains { $0.demo == true } ? true : nil
        )
    }

    private func titleSuffix(_ scope: String) -> String {
        guard hasOtherAccounts else { return "" }
        if scope == "all" { return " — Σ des comptes" }
        guard let account = ClaudeAccount.all.first(where: { $0.id == scope }) else { return "" }
        return " — " + account.label + (limitsFor(scope)?.demo == true ? " (démo)" : "")
    }

    // MARK: - Sélecteur de périmètre (C / M / Σ)

    private var scopeTabHeight: CGFloat { fontSize + 10 }
    private let scopeTabSpacing: CGFloat = 2
    /// Hauteur de la colonne d'onglets, retrait sous le coin arrondi du panneau compris.
    private var scopeSwitchHeight: CGFloat {
        let n = CGFloat(ClaudeAccount.all.count)
        return wingCornerRadius + n * scopeTabHeight + (n - 1) * scopeTabSpacing + 6
    }

    private func isQuotaSection(_ section: WingSection) -> Bool {
        [.rateLimitFable, .rateLimit5h, .rateLimit7j, .overage].contains(section)
    }

    /// Sélecteur affiché dès qu'il y a plusieurs comptes à départager (quota ou stats).
    private var multiAccount: Bool {
        ClaudeAccount.all.count > 1 && (hasOtherAccounts || !statsByAccount.isEmpty)
    }

    private func showsScopeSwitch(_ section: WingSection) -> Bool { multiAccount }

    /// Statistiques du périmètre choisi (Σ par défaut).
    private var scopedStats: DailyStats? { statsFor(statsScope) }

    private func statsFor(_ scope: String) -> DailyStats? {
        scope == "all" || statsByAccount.isEmpty ? stats : statsByAccount[scope]
    }

    /// Tous les périmètres du sélecteur (I, II…, Σ) ; chaque bloc réserve la place du
    /// plus grand, pour que rien ne bouge quand on change de compte.
    private var allScopes: [String] {
        multiAccount ? ClaudeAccount.all.map(\.id) + ["all"] : [statsScope]
    }

    /// Périmètres autres que le courant (copies invisibles qui réservent la place).
    private var otherScopes: [String] { allScopes.filter { $0 != statsScope } }

    private func scopeSwitch(for section: WingSection) -> some View {
        let sum = isQuotaSection(section) ? "la capacité cumulée des comptes" : "la somme des comptes"
        // Colonne d'onglets accrochée au bord droit du panneau : coins arrondis côté
        // extérieur seulement, départ sous le coin arrondi du panneau. Même sélection
        // que les cartouches de l'encoche : tous allumés = Σ ; un clic n'allume que
        // l'onglet cliqué ; un nouveau clic sur le même revient à Σ.
        let options = ClaudeAccount.all.map { account in
            (id: account.id, label: account.short,
             help: statsScope == account.id
                ? "\(account.label) seul — cliquer pour revenir à \(sum) (Σ)"
                : "\(account.label) — cliquer pour n'afficher que ce compte")
        }
        return VStack(spacing: scopeTabSpacing) {
            ForEach(options, id: \.id) { option in
                let isOn = statsScope == "all" || statsScope == option.id
                Text(option.label)
                    .font(.system(size: fontSize, weight: .bold, design: .serif))
                    .foregroundColor(isOn ? .black.opacity(0.85) : .white.opacity(0.6))
                    .frame(width: 24, height: scopeTabHeight)
                    .background(RoundedRectangle(cornerRadius: 4).fill(isOn ? Color.white.opacity(0.75) : Color.white.opacity(0.08)))
                    .contentShape(Rectangle())
                    .onTapGesture { selectAccount(option.id) }
                    .help(option.help)
            }
        }
        .padding(3)
        .background(wingBackground)
        .clipShape(UnevenRoundedRectangle(
            topLeadingRadius: 0, bottomLeadingRadius: 0,
            bottomTrailingRadius: wingCornerRadius, topTrailingRadius: wingCornerRadius
        ))
        .padding(.top, wingCornerRadius)
    }

    /// Panneau d'un compte sans activité enregistrée : même taille et même fond que
    /// le panneau Σ (copie invisible), message centré.
    private func emptyScopePanel(_ scope: String, section: WingSection) -> some View {
        let label = ClaudeAccount.all.first(where: { $0.id == scope })?.label ?? scope
        return detailPanelBody(for: section, scope: "all")
            .hidden()
            .overlay {
                Text("Aucune activité enregistrée sur le compte \(label)")
                    .font(smallFont)
                    .foregroundColor(.white.opacity(0.5))
            }
            .background(wingBackground)
            .clipShape(RoundedRectangle(cornerRadius: wingCornerRadius))
    }

    private func wingElementHasContent(_ element: WingElement) -> Bool {
        switch element.id {
        case "fable":
            guard let rl = rateLimits else { return false }
            return rl.fableUtilization != nil && rl.fableReset != nil
        case "5h":
            guard let rl = rateLimits else { return false }
            return rl.fiveHourUtilization != nil && rl.fiveHourReset != nil
        case "7j":
            return rateLimits != nil
        case "heatmap", "tokensAllTime", "tokensToday":
            return allScopes.contains { statsFor($0) != nil }
        case "record":
            return allScopes.contains { (statsFor($0)?.recordTokens ?? 0) > 0 }
        case "lastDay":
            return allScopes.contains { statsFor($0)?.lastDayDate != nil }
        default:
            return true
        }
    }

    @ViewBuilder
    private func wingElementView(for element: WingElement, stats: DailyStats?) -> some View {
        switch element.id {
        case "pulse":
            PulseWingView(scope: multiAccount ? statsScope : "all", height: height, fontSize: fontSize)
                .contentShape(Rectangle())
                .onTapGesture { toggleSection(.pulse) }
        case "fable", "5h", "7j":
            if let rl = rateLimits {
                quotaPill(element.id, data: rl, account: nil)
            }
        case "heatmap":
            if let st = stats {
                ActivityHeatmap(entries: st.heatmapEntries, byCost: recordByCost)
                    .contentShape(Rectangle())
                    .onTapGesture { toggleSection(.heatmap) }
            }
        case "tokensAllTime":
            if let st = stats {
                Text("Σ " + formatTokens(st.totalTokensAllTime) + " · " + formatEuros(st.totalCostAllTimeEUR))
                    .font(boldFont).foregroundColor(.white.opacity(0.5))
                    .contentShape(Rectangle())
                    .onTapGesture { toggleSection(.tokensAllTime) }
            }
        case "tokensToday":
            if let st = stats {
                let todayTokens = st.todayLiveTokens > 0 ? st.todayLiveTokens : st.totalTokens
                Text("⇡ " + formatTokens(todayTokens) + " · " + formatEuros(st.todayCostEUR))
                    .font(boldFont).foregroundColor(.white.opacity(0.7))
                    .contentShape(Rectangle())
                    .onTapGesture { toggleSection(.tokensToday) }
            }
        case "lastDay":
            if let st = stats, let lastDate = st.lastDayDate {
                HStack(spacing: 4) {
                    Text(formatShortDate(lastDate))
                        .font(boldFont).foregroundColor(.white.opacity(0.35))
                    Text(formatTokens(st.lastDayTokens) + " · " + formatEuros(st.lastDayCostEUR))
                        .font(wingFont).foregroundColor(.white.opacity(0.5))
                }
                .contentShape(Rectangle())
                .onTapGesture { toggleSection(.daily) }
            }
        case "record":
            if let st = stats, st.recordTokens > 0 {
                let rec = st.record(byCost: recordByCost)
                HStack(spacing: 2) {
                    Text("🏆").font(.system(size: fontSize - 3))
                    Text(recordByCost
                         ? formatShortDate(rec.date) + " " + formatEuros(rec.costEUR) + " · " + formatTokens(rec.tokens)
                         : formatShortDate(rec.date) + " " + formatTokens(rec.tokens) + " · " + formatEuros(rec.costEUR))
                        .font(smallFont)
                }
                .foregroundColor(TerminalColors.amber.opacity(0.7))
                .contentShape(Rectangle())
                .onTapGesture { toggleSection(.record) }
            }
        default:
            EmptyView()
        }
    }

    // MARK: - Left Detail Panel

    @ViewBuilder
    private func rateLimitDetail(title: String, utilization: Double, reset: Date, windowSeconds: TimeInterval,
                                 pool: PoolPace? = nil) -> some View {
        let timeRemaining = max(0, reset.timeIntervalSinceNow)
        let elapsed = windowSeconds - timeRemaining
        let expectedUtil = min(1.0, max(0, elapsed / windowSeconds))
        // Fenêtres hebdo : deux attendus supplémentaires qui ne comptent que le
        // temps utile — hors samedi/dimanche, puis heures ouvrées seules
        // (8h–19h hors week-end). Ils dépassent l'attendu linéaire en journée,
        // plafonnent le reste du temps et le rejoignent au reset.
        let weekdayUtil = weekdayExpectedUtilization(reset: reset, windowSeconds: windowSeconds)
        let officeUtil = officeExpectedUtilization(reset: reset, windowSeconds: windowSeconds)

        return VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: fontSize, weight: .bold, design: .monospaced))
                .foregroundColor(.white.opacity(0.7))

            progressBar(utilization: utilization, expectedUtilization: expectedUtil, secondaryExpected: weekdayUtil, tertiaryExpected: officeUtil, barWidth: 180, barHeight: 5)

            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Utilisé").font(smallFont).foregroundColor(.white.opacity(0.4))
                    Text(formatPercent1(utilization))
                        .font(boldFont)
                        .foregroundColor(paceColor(utilization, expected: expectedUtil, weekday: weekdayUtil, office: officeUtil))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Attendu").font(smallFont).foregroundColor(.white.opacity(0.4))
                    Text(formatPercent1(expectedUtil))
                        .font(boldFont).foregroundColor(TerminalColors.amber.opacity(0.8))
                }
                if let weekdayUtil {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Hors WE").font(smallFont).foregroundColor(.white.opacity(0.4))
                        Text(formatPercent1(weekdayUtil))
                            .font(boldFont).foregroundColor(TerminalColors.orange.opacity(0.9))
                    }
                }
                if let officeUtil {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Ouvré").font(smallFont).foregroundColor(.white.opacity(0.4))
                        Text(formatPercent1(officeUtil))
                            .font(boldFont).foregroundColor(TerminalColors.red.opacity(0.9))
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Reset").font(smallFont).foregroundColor(.white.opacity(0.4))
                    Text(formatDetailedResetTime(reset))
                        .font(boldFont).foregroundColor(.white.opacity(0.6))
                }
            }

            Text("Reset le \(formatExactResetDateTime(reset))")
                .font(smallFont).foregroundColor(.white.opacity(0.4))

            paceSummary(utilization: utilization, expected: expectedUtil, weekday: weekdayUtil, office: officeUtil)

            if let pool {
                poolSummary(pool)
            }
        }
        .padding(10)
        .background(wingBackground)
        .clipShape(RoundedRectangle(cornerRadius: wingCornerRadius))
    }

    /// Attendus nommés, triés par valeur croissante.
    private static func orderedMarks(expected: Double, weekday: Double?, office: Double?) -> [(name: String, value: Double)] {
        var marks: [(name: String, value: Double)] = [(name: "linéaire", value: expected)]
        if let weekday { marks.append((name: "hors week-end", value: weekday)) }
        if let office { marks.append((name: "heures ouvrées", value: office)) }
        return marks.sorted { $0.value < $1.value }
    }

    /// Phrase de synthèse : quel attendu est dépassé, et de combien.
    /// Les repères n'étant pas ordonnés entre eux (la nuit, l'attendu heures
    /// ouvrées repasse sous l'attendu hors week-end), on les trie par valeur.
    @ViewBuilder
    private func paceSummary(utilization: Double, expected: Double, weekday: Double?, office: Double?) -> some View {
        let marks = Self.orderedMarks(expected: expected, weekday: weekday, office: office)
        let exceeded = marks.filter { utilization > $0.value }

        if let highest = marks.last, utilization > highest.value {
            Text("▲ +\(formatPercent1(utilization - highest.value)) au-dessus de l'attendu \(highest.name)")
                .font(smallFont).foregroundColor(TerminalColors.red.opacity(0.8))
        } else if let lastExceeded = exceeded.last,
                  let nextMark = marks.first(where: { utilization <= $0.value }) {
            Text("◆ +\(formatPercent1(utilization - lastExceeded.value)) vs \(lastExceeded.name), dans la marge \(nextMark.name)")
                .font(smallFont)
                .foregroundColor((exceeded.count >= 2 ? TerminalColors.orange : TerminalColors.yellow).opacity(0.9))
        } else {
            Text("✓ Sous le rythme attendu")
                .font(smallFont).foregroundColor(TerminalColors.green.opacity(0.8))
        }
    }

    /// Réserve commune : tient-on jusqu'aux resets avec tous les comptes ?
    private func poolSummary(_ pool: PoolPace) -> some View {
        let fr = Locale(identifier: "fr_FR")
        let level = Self.poolLevel(pool.ratio)
        let rate = (pool.perDay * 100).formatted(.number.precision(.fractionLength(0)).locale(fr))
        let text: String
        if let date = pool.exhaustion {
            text = "Σ \(pool.accounts) comptes · \(rate) %/j · épuisés " + formatExactResetDateTime(date)
        } else {
            let pct = (pool.ratio * 100).formatted(.number.precision(.fractionLength(0)).locale(fr))
            text = "Σ \(pool.accounts) comptes · \(rate) %/j · réserve utilisée ≤ \(pct) % avant reset"
        }
        return Text(text)
            .font(smallFont)
            .foregroundColor(Self.levelColor(level).opacity(0.85))
            .help("Réserve commune : rythme cumulé de tous les comptes (part d'un quota par jour), "
                  + "projeté sur une fenêtre en tenant compte des resets décalés. "
                  + "C'est elle qui colore les pourcentages des pastilles.")
    }

    private func overageDetail(utilization: Double) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(TerminalColors.red)
                Text("Overage Actif")
                    .font(.system(size: fontSize, weight: .bold, design: .monospaced))
                    .foregroundColor(TerminalColors.red.opacity(0.9))
            }

            progressBar(utilization: utilization, expectedUtilization: 0, barWidth: 180, barHeight: 5)

            Text("Utilisation : \(Int(utilization * 100))%")
                .font(boldFont).foregroundColor(TerminalColors.red.opacity(0.8))

            Text("Dépassement du quota inclus")
                .font(smallFont).foregroundColor(.white.opacity(0.5))
        }
        .padding(10)
        .background(wingBackground)
        .clipShape(RoundedRectangle(cornerRadius: wingCornerRadius))
    }

    // MARK: - Right Detail Panel

    @ViewBuilder
    // MARK: - Unified Detail Panel

    private func detailPanel(for section: WingSection) -> some View {
        HStack(alignment: .top, spacing: 0) {
            // Le panneau garde la taille du plus grand périmètre (copies invisibles) :
            // la colonne d'onglets ne bouge pas quand on change de compte.
            ZStack(alignment: .topTrailing) {
                // Pulsation et heatmap : taille calculée, pas besoin de copies (la
                // pulsation calculerait à la seconde ; la heatmap suit sa poignée).
                if section != .pulse && section != .heatmap {
                    ForEach(otherScopes, id: \.self) { scope in
                        panelContent(for: section, scope: scope)
                            .hidden()
                            .allowsHitTesting(false)
                    }
                }
                panelContent(for: section, scope: statsScope)
            }
            .overlay(alignment: .top) { panelControls(for: section) }
            if showsScopeSwitch(section) {
                scopeSwitch(for: section)
            }
        }
    }

    @ViewBuilder
    private func panelContent(for section: WingSection, scope: String) -> some View {
        if !isQuotaSection(section), section != .pulse, showsScopeSwitch(section), statsFor(scope) == nil {
            emptyScopePanel(scope, section: section)
        } else {
            detailPanelBody(for: section, scope: scope)
        }
    }

    @ViewBuilder
    private func detailPanelBody(for section: WingSection, scope: String) -> some View {
        let stats = statsFor(scope)
        let detailLimits = limitsFor(scope)
        let detailTitleSuffix = titleSuffix(scope)
        switch section {
        case .rateLimitFable:
            if let rl = detailLimits, let util = rl.fableUtilization, let reset = rl.fableReset {
                rateLimitDetail(title: "Current week (Fable)" + detailTitleSuffix, utilization: util, reset: reset, windowSeconds: 7 * 86400, pool: poolPace("fable"))
            }
        case .rateLimit5h:
            if let rl = detailLimits, let util = rl.fiveHourUtilization, let reset = rl.fiveHourReset {
                rateLimitDetail(title: "Rate Limit 5h" + detailTitleSuffix, utilization: util, reset: reset, windowSeconds: 5 * 3600, pool: poolPace("5h"))
            }
        case .rateLimit7j:
            if let rl = detailLimits {
                rateLimitDetail(title: "Rate Limit 7j" + detailTitleSuffix, utilization: rl.sevenDayUtilization, reset: rl.sevenDayReset, windowSeconds: 7 * 86400, pool: poolPace("7j"))
            }
        case .overage:
            if let rl = detailLimits {
                overageDetail(utilization: rl.overageUtilization)
            }
        case .heatmap:
            if let st = stats {
                heatmapDetail(st)
            }
        case .tokensAllTime:
            if let st = stats {
                tokensAllTimeDetail(st)
            }
        case .tokensToday:
            if let st = stats {
                tokensTodayDetail(st)
            }
        case .daily:
            if let st = stats {
                dailyDetail(st)
            }
        case .record:
            if let st = stats {
                recordDetail(st)
            }
        case .pulse:
            PulseDetailPanel(scope: multiAccount ? scope : "all", fontSize: fontSize, multiAccount: multiAccount,
                             width: pulseWidth, maxWidth: max(PulseDetailPanel.minWidth, fullPanelWidth),
                             onResize: { pulsePanelWidth = Double($0) },
                             resizable: !isMaximized(.pulse),
                             onLiveResize: liveResize(.pulse, committedWidth: pulseWidth))
                .background(wingBackground)
                .clipShape(RoundedRectangle(cornerRadius: wingCornerRadius))
        }
    }

    // MARK: - Panneau heatmap (redimensionnable, défilant)

    private static let heatmapCell: CGFloat = 8
    private static let heatmapGap: CGFloat = 1.5
    private static let heatmapStep = heatmapCell + heatmapGap
    private static let heatmapPadH: CGFloat = 12
    private static let heatmapPadV: CGFloat = 10
    /// Colonne des jours (L, Ma…) et marges de la grille, où se rangent les barres de sélection
    private static let heatmapLabels: CGFloat = 14 + 2 * HeatmapSelectionBars.inset
    /// Sous la grille : place de l'ascenseur horizontal (en surimpression)
    private static let heatmapScrollerPad: CGFloat = 10
    private static let heatmapCaption: CGFloat = 28
    private static let heatmapMinWidth: CGFloat = 320

    /// Nombre de semaines (colonnes) de l'historique, du lundi du premier jour au dernier.
    private static func heatmapWeeks(_ entries: [HeatmapEntry]) -> Int {
        guard let first = entries.map(\.date).min(), let last = entries.map(\.date).max() else { return 0 }
        let calendar = Calendar.current
        let firstDay = calendar.startOfDay(for: first)
        let monday = calendar.date(byAdding: .day, value: -((calendar.component(.weekday, from: firstDay) + 5) % 7),
                                   to: firstDay) ?? firstDay
        let days = calendar.dateComponents([.day], from: monday, to: calendar.startOfDay(for: last)).day ?? 0
        return days / 7 + 1
    }

    /// « 320 jours actifs sur 332 » : jours d'activité, sur les jours calendaires du
    /// premier jour d'activité à aujourd'hui inclus.
    private static func heatmapDayCount(_ entries: [HeatmapEntry]) -> String {
        guard let first = entries.map(\.date).min() else { return "" }
        let calendar = Calendar.current
        let span = calendar.dateComponents([.day], from: calendar.startOfDay(for: first),
                                           to: calendar.startOfDay(for: Date())).day ?? 0
        let active = entries.count
        return "\(active) \(active > 1 ? "jours actifs" : "jour actif") sur \(max(active, span + 1))"
    }

    /// Largeur qui montre tout l'historique du plus long périmètre (largeur par défaut).
    private var heatmapNaturalWidth: CGFloat {
        let weeks = allScopes.compactMap { statsFor($0).map { Self.heatmapWeeks($0.heatmapEntries) } }.max() ?? 0
        return (2 * Self.heatmapPadH + Self.heatmapLabels + CGFloat(weeks) * Self.heatmapStep + 1).rounded(.up)
    }

    /// Largeur mémorisée (0 = par défaut : tout l'historique), bornée à la place sous l'aile.
    private var heatmapWidth: CGFloat {
        if isMaximized(.heatmap) { return max(Self.heatmapMinWidth, fullPanelWidth) }
        let wanted = heatmapPanelWidth > 0 ? CGFloat(heatmapPanelWidth) : heatmapNaturalWidth
        return min(max(Self.heatmapMinWidth, wanted), max(Self.heatmapMinWidth, fullPanelWidth))
    }

    private var heatmapTitleHeight: CGFloat { fontSize + 8 }

    private var heatmapPanelHeight: CGFloat {
        2 * Self.heatmapPadV + heatmapTitleHeight + 8
            + DetailActivityHeatmap.monthRowHeight + DetailActivityHeatmap.monthRowSpacing
            + 7 * Self.heatmapStep + Self.heatmapScrollerPad + 4 + Self.heatmapCaption
    }

    private func heatmapDetail(_ st: DailyStats) -> some View {
        let width = heatmapDragWidth ?? heatmapWidth
        let gridWidth = width - 2 * Self.heatmapPadH - 14
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Activité")
                    .font(.system(size: fontSize, weight: .bold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.7))
                Text(Self.heatmapDayCount(st.heatmapEntries))
                    .font(smallFont)
                    .foregroundColor(.white.opacity(0.4))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7) // panneau réduit à sa largeur minimale
                    .help("Jours avec activité, sur le nombre de jours écoulés depuis le premier")
                Spacer()
                recordMetricToggle
            }
            .frame(height: heatmapTitleHeight)

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .top, spacing: 0) {
                    VStack(spacing: 1.5) {
                        ForEach(Array(["L", "Ma", "Me", "J", "V", "S", "D"].enumerated()), id: \.offset) { _, day in
                            Text(day)
                                .font(.system(size: 8, weight: .medium, design: .monospaced))
                                .foregroundColor(.white.opacity(0.4))
                                .frame(width: 14, height: 8)
                        }
                    }
                    .padding(.top, DetailActivityHeatmap.monthRowHeight + DetailActivityHeatmap.monthRowSpacing + Self.heatmapGap / 2)
                    // Tout l'historique, défilable ; ouvert sur les semaines récentes.
                    ScrollView(.horizontal) {
                        DetailActivityHeatmap(
                            entries: st.heatmapEntries,
                            recordDate: parseDate(st.record(byCost: recordByCost).date),
                            byCost: recordByCost,
                            cellSize: Self.heatmapCell,
                            cellGap: Self.heatmapGap,
                            selection: heatmapSelection,
                            dragSelection: $heatmapSelectionDrag,
                            onSelect: storeHeatmapSelection,
                            hover: $heatmapHover
                        )
                        .padding(.horizontal, HeatmapSelectionBars.inset)
                        .padding(.bottom, Self.heatmapScrollerPad)
                        .frame(minWidth: gridWidth, alignment: .leading)
                    }
                    .defaultScrollAnchor(.trailing)
                    .frame(width: gridWidth)
                }
                heatmapCaption(st.heatmapEntries)
            }
        }
        .padding(.vertical, Self.heatmapPadV)
        .padding(.horizontal, Self.heatmapPadH)
        .frame(width: width, height: heatmapPanelHeight, alignment: .top)
        .panelResizeHandles(width: heatmapWidth, minWidth: Self.heatmapMinWidth, maxWidth: max(Self.heatmapMinWidth, fullPanelWidth),
                            dragWidth: $heatmapDragWidth,
                            onResize: { heatmapPanelWidth = Double($0) },
                            onReset: { heatmapPanelWidth = 0 },
                            enabled: !isMaximized(.heatmap),
                            onLiveResize: liveResize(.heatmap, committedWidth: heatmapWidth))
        .background(wingBackground)
        .clipShape(RoundedRectangle(cornerRadius: wingCornerRadius))
    }

    private var heatmapSelection: HeatmapSelection {
        func date(_ t: Double) -> Date? { t == 0 ? nil : Date(timeIntervalSinceReferenceDate: t) }
        return HeatmapSelection(start: date(heatmapSelectionStart), end: date(heatmapSelectionEnd))
    }

    private func storeHeatmapSelection(_ selection: HeatmapSelection) {
        heatmapSelectionStart = selection.start?.timeIntervalSinceReferenceDate ?? 0
        heatmapSelectionEnd = selection.end?.timeIntervalSinceReferenceDate ?? 0
    }

    private static let heatmapPeriodFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "dd/MM/yy"
        return f
    }()

    /// Période du dégradé : jours extrêmes et maximum, qui donne la couleur la plus chaude.
    private func heatmapPeriodText(_ entries: [HeatmapEntry], _ selection: HeatmapSelection) -> HeatmapHover {
        let kept = entries.filter { selection.contains(Calendar.current.startOfDay(for: $0.date)) }
        guard let first = kept.map(\.date).min(), let last = kept.map(\.date).max() else {
            return HeatmapHover(date: "Dégradé : aucun jour dans la période",
                                stats: "double-clic sur une barre : tout l'historique", isRecord: false)
        }
        let peak = recordByCost ? formatEuros(kept.map(\.costEUR).max() ?? 0)
                                : formatTokens(kept.map(\.tokenCount).max() ?? 0) + " tokens"
        let f = Self.heatmapPeriodFormatter
        return HeatmapHover(date: "Dégradé : \(f.string(from: first)) → \(f.string(from: last))",
                            stats: "max \(peak) · double-clic : tout l'historique", isRecord: false)
    }

    /// Légende du jour survolé : date (🏆 si record) puis messages, tokens et coût.
    /// À défaut, ou pendant le glisser d'une barre : la période du dégradé.
    private func heatmapCaption(_ entries: [HeatmapEntry]) -> some View {
        let selection = heatmapSelectionDrag ?? heatmapSelection
        let period = selection.isFull ? nil : heatmapPeriodText(entries, selection)
        let shown = heatmapSelectionDrag != nil ? period : (heatmapHover ?? period)
        let isRecord = shown?.isRecord == true
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text("🏆")
                    .font(.system(size: 10))
                    .opacity(isRecord ? 1 : 0)
                Text(shown?.date ?? " ")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundColor(isRecord ? TerminalColors.amber : .white.opacity(0.7))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            Text(shown?.stats ?? " ")
                .font(.system(size: 9, weight: .medium, design: .monospaced))
                .foregroundColor(isRecord ? TerminalColors.amber.opacity(0.7) : .white.opacity(0.5))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .opacity(shown == nil ? 0 : 1)
        .frame(height: Self.heatmapCaption, alignment: .topLeading)
        .animation(.easeOut(duration: 0.15), value: shown == nil)
    }

    private func tokensAllTimeDetail(_ st: DailyStats) -> some View {
        let dayCount = max(1, st.heatmapEntries.count)
        let monthly = allTimeMonthly
        // Par jour : moyenne sur les jours d'activité ; par mois : sur la durée
        // de l'historique en mois (30,44 j).
        let divisor = monthly ? st.monthsOfHistory : Double(dayCount)
        let avgTokens = Int(Double(st.totalTokensAllTime) / divisor)
        let unit = monthly ? "mois" : "jour"

        // Largeur fixe (graphe + légende sur une ligne) ; le haut se répartit dessus.
        let panelWidth = allTimePanelWidth

        return VStack(alignment: .leading, spacing: 8) {
            Text("Tokens — All Time")
                .font(.system(size: fontSize, weight: .bold, design: .monospaced))
                .foregroundColor(.white.opacity(0.7))

            allTimeTabs

            if showModels {
                modelsSection(st, monthly: monthly)
            } else {
            HStack(alignment: .top, spacing: 0) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Total").font(smallFont).foregroundColor(.white.opacity(0.4))
                    Text(formatTokens(st.totalTokensAllTime))
                        .font(boldFont).foregroundColor(.white.opacity(0.7))
                }
                Spacer(minLength: 12)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Moy/\(unit)").font(smallFont).foregroundColor(.white.opacity(0.4))
                    Text("~" + formatTokens(avgTokens))
                        .font(boldFont).foregroundColor(.white.opacity(0.6))
                }
                Spacer(minLength: 12)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Coût API").font(smallFont).foregroundColor(.white.opacity(0.4))
                    Text(formatEuros(st.totalCostAllTimeEUR))
                        .font(boldFont).foregroundColor(.white.opacity(0.7))
                }
                Spacer(minLength: 12)
                VStack(alignment: .leading, spacing: 2) {
                    Text("€/\(unit)").font(smallFont).foregroundColor(.white.opacity(0.4))
                    Text("~" + formatEuros(st.totalCostAllTimeEUR / divisor))
                        .font(boldFont).foregroundColor(.white.opacity(0.6))
                }
            }

            HStack(spacing: 4) {
                Text("\(dayCount) jours d'activité")
                    .font(smallFont).foregroundColor(.white.opacity(0.4))
                Text("·").font(smallFont).foregroundColor(.white.opacity(0.2))
                Text("\(st.totalMessagesAllTime) msgs")
                    .font(smallFont).foregroundColor(.white.opacity(0.4))
            }

            workdayProjection(st.workdayCostAverages, monthly: monthly)
                .zIndex(1) // la bulle d'aide des en-têtes passe au-dessus du graphe

            if monthly {
                if !st.monthlyCosts.isEmpty {
                    MonthlyCostChart(months: st.monthlyCosts, fontSize: fontSize)
                }
            } else if st.workdayCostTrend.count > 1 {
                WorkdayCostChart(points: st.workdayCostTrend, fontSize: fontSize)
            }
            }
        }
        .frame(width: panelWidth, alignment: .leading)
        .padding(10)
        .background(wingBackground)
        .clipShape(RoundedRectangle(cornerRadius: wingCornerRadius))
    }

    /// « Conso moyenne » glissante, comme l'autonomie projetée d'un véhicule
    /// électrique : coût par jour ouvré actif et projection sur un ETP (200 j/an).
    @ViewBuilder
    /// En mode mois : même moyenne convertie en mois d'ETP (200 j / 12 ≈ 16,7 j ouvrés).
    private func workdayProjection(_ averages: [WorkdayCostAverage], monthly: Bool) -> some View {
        if !averages.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                Text(monthly ? "Projection — par mois d'ETP (200 j/an)" : "Projection — par jour ouvré actif")
                    .font(boldFont).foregroundColor(.white.opacity(0.6))
                    .padding(.bottom, 1)
                let headers = projectionHeaders(monthly: monthly)
                HStack(spacing: 0) {
                    ForEach(headers.indices, id: \.self) { index in
                        projectionHeader(headers[index], index: index, leading: index == 0)
                    }
                }
                .font(smallFont)
                .zIndex(1) // la bulle passe au-dessus des lignes
                ForEach(averages.indices, id: \.self) { index in
                    let avg = averages[index]
                    HStack(spacing: 0) {
                        Text(avg.label).frame(maxWidth: .infinity, alignment: .leading)
                            .foregroundColor(.white.opacity(0.5))
                        Text(formatEuros(monthly ? avg.perFTEYearEUR / 12 : avg.perWorkdayEUR))
                            .frame(maxWidth: .infinity, alignment: .trailing)
                            .foregroundColor(.white.opacity(0.7))
                        Text(formatEuros(avg.perFTEYearEUR)).frame(maxWidth: .infinity, alignment: .trailing)
                            .foregroundColor(TerminalColors.amber.opacity(0.8))
                        Text(formatEuros(avg.perRealYearEUR)).frame(maxWidth: .infinity, alignment: .trailing)
                            .foregroundColor(TerminalColors.amber.opacity(0.5))
                        Text("\(avg.workdays)").frame(maxWidth: .infinity, alignment: .trailing)
                            .foregroundColor(.white.opacity(0.35))
                    }
                    .font(boldFont)
                }
            }
        }
    }

    /// En-têtes du tableau de projection et explication affichée au survol.
    private func projectionHeaders(monthly: Bool) -> [(title: String, help: String)] {
        [
            ("Période", "Fenêtre glissante jusqu'à hier : la journée en cours, incomplète, est exclue."),
            monthly
                ? ("€/mois ETP", "Coût par jour ouvré × 200 j ÷ 12 : le coût d'un mois d'ETP.")
                : ("€/j ouvré", "Coût de la période, week-ends compris, ÷ jours ouvrés actifs. Le travail du week-end est réparti sur la semaine."),
            ("ETP/an", "€/j ouvré × 200 jours travaillés par an : le coût d'un équivalent temps plein."),
            ("Réel/an", "Coût de la période ÷ jours calendaires × 365 : ce qu'on paie vraiment au rythme actuel, week-ends, congés et jours sans activité compris."),
            ("Jours", "Jours ouvrés (lun–ven) avec activité dans la période : le diviseur du €/j ouvré."),
        ]
    }

    /// En-tête de colonne qui s'éclaire au survol et affiche une bulle d'aide
    /// sous lui, ancrée sur son bord (gauche pour la 1re colonne, droit sinon).
    private func projectionHeader(_ header: (title: String, help: String), index: Int, leading: Bool) -> some View {
        let hovered = hoveredProjectionHeader == index
        return Text(header.title)
            .foregroundColor(.white.opacity(hovered ? 0.75 : 0.35))
            .underline(hovered, pattern: .dot, color: .white.opacity(0.3))
            .frame(maxWidth: .infinity, alignment: leading ? .leading : .trailing)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { hoveredProjectionHeader = index }
                else if hoveredProjectionHeader == index { hoveredProjectionHeader = nil }
            }
            .overlay(alignment: leading ? .topLeading : .topTrailing) {
                if hovered {
                    projectionTooltip(header.title, header.help)
                        .offset(y: fontSize + 6)
                        .transition(.opacity.combined(with: .offset(y: -3)))
                        .allowsHitTesting(false)
                }
            }
            .animation(.easeOut(duration: 0.12), value: hovered)
    }

    private func projectionTooltip(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(boldFont).foregroundColor(TerminalColors.amber.opacity(0.85))
            Text(text)
                .font(smallFont).foregroundColor(.white.opacity(0.7))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(width: 210, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 5)
                .fill(Color(white: 0.09))
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.white.opacity(0.14), lineWidth: 1))
                .shadow(color: .black.opacity(0.6), radius: 6, y: 2)
        )
        .compositingGroup()
        .fixedSize()
    }

    // MARK: - Vue Modèles

    private var showModels: Bool { allTimeView == "models" }
    private var modelStyle: String { modelStyleRaw == "graph" ? "graph" : "bars" }
    private var modelMetric: ModelMetric { ModelMetric(rawValue: modelMetricRaw) ?? .cost }
    private var modelPeriod: ModelPeriod { ModelPeriod(rawValue: modelPeriodRaw) ?? .all }
    private var hiddenFamilies: Set<ModelFamily> {
        Set(modelHiddenRaw.split(separator: ",").compactMap { ModelFamily(rawValue: String($0)) })
    }

    private func toggleFamily(_ family: ModelFamily) {
        var hidden = hiddenFamilies
        if hidden.contains(family) { hidden.remove(family) } else { hidden.insert(family) }
        modelHiddenRaw = hidden.map(\.rawValue).sorted().joined(separator: ",")
    }

    /// Bascule segmentée générique (même style que les bascules jour/mois et tokens/€).
    private func segmented<T: Hashable>(_ options: [(value: T, label: String)], selection: T,
                                        onSelect: @escaping (T) -> Void) -> some View {
        HStack(spacing: 0) {
            ForEach(options.indices, id: \.self) { index in
                let selected = options[index].value == selection
                Text(options[index].label)
                    .font(smallFont)
                    .foregroundColor(.white.opacity(selected ? 0.85 : 0.35))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(.white.opacity(selected ? 0.15 : 0)))
                    .contentShape(Rectangle())
                    .onTapGesture { onSelect(options[index].value) }
            }
        }
        .padding(1)
        .background(RoundedRectangle(cornerRadius: 5).stroke(.white.opacity(0.15), lineWidth: 1))
    }

    private var modelCurve: ModelCurve { ModelCurve(rawValue: modelCurveRaw) ?? .value }

    /// Hauteur de la barre d'onglets (libellé, soulignement, filet).
    private var allTimeTabsHeight: CGFloat { fontSize + 10 }

    /// Onglets du panneau all-time : Coût (projection) / Modèles (mémorisé).
    /// Onglets soulignés posés sur un filet — une navigation entre deux vues,
    /// de nature différente des bascules segmentées (réglages d'affichage)
    /// comme jour / mois, qui se loge à droite de la barre quand il s'applique.
    private var allTimeTabs: some View {
        HStack(alignment: .bottom, spacing: 16) {
            ForEach([("cost", "Coût"), ("models", "Modèles")], id: \.0) { value, label in
                let selected = allTimeView == value
                VStack(spacing: 4) {
                    Text(label)
                        .font(.system(size: fontSize, weight: selected ? .bold : .medium, design: .monospaced))
                        .foregroundColor(.white.opacity(selected ? 0.9 : 0.4))
                    Capsule()
                        .fill(selected ? TerminalColors.amber : .clear)
                        .frame(height: 2)
                }
                .fixedSize()
                .contentShape(Rectangle())
                .onTapGesture { allTimeView = value }
            }
            Spacer(minLength: 8)
            if !showModels || modelStyle == "graph" {
                periodToggle.padding(.bottom, 4)
            }
        }
        .frame(height: allTimeTabsHeight, alignment: .bottom)
        .overlay(alignment: .bottom) {
            Rectangle().fill(.white.opacity(0.12)).frame(height: 1)
        }
    }

    @ViewBuilder
    private func modelsSection(_ st: DailyStats, monthly: Bool) -> some View {
        let metric = modelMetric
        let period = modelPeriod
        let hidden = hiddenFamilies
        var selection = ModelSelection()
        let _ = { selection.period = period; selection.metric = metric; selection.hiddenFamilies = hidden }()
        let totals = ModelBreakdown.totals(st.modelDays, selection: selection)
        let ranked = ModelBreakdown.ranked(totals, maxModels: selection.maxModels, metric: metric)
        let familyTotals = ModelBreakdown.familyTotals(st.modelDays, period: period, metric: metric)
        let sumTokens = totals.reduce(0) { $0 + $1.tokens }
        let sumCost = totals.reduce(0.0) { $0 + $1.costEUR }

        VStack(alignment: .leading, spacing: 8) {
            // Ligne 1 : métrique et type d'affichage
            HStack(spacing: 8) {
                segmented([(ModelMetric.cost, "€"), (ModelMetric.tokens, "tokens")], selection: metric) { modelMetricRaw = $0.rawValue }
                Spacer(minLength: 8)
                segmented([("bars", "histogramme"), ("graph", "graphe")], selection: modelStyle) { modelStyleRaw = $0 }
            }

            // Ligne 2 : période, et lecture des courbes en mode graphe
            HStack(spacing: 8) {
                segmented(ModelPeriod.allCases.map { ($0, $0.label) }, selection: period) { modelPeriodRaw = $0.rawValue }
                Spacer(minLength: 8)
                if modelStyle == "graph" {
                    segmented(ModelCurve.allCases.map { ($0, $0.label) }, selection: modelCurve) { modelCurveRaw = $0.rawValue }
                }
            }

            // Pastilles de famille : filtre multiple, teinte = teinte du graphe
            HStack(spacing: 5) {
                ForEach(ModelFamily.allCases.filter { (familyTotals[$0] ?? 0) > 0 || hidden.contains($0) }, id: \.self) { family in
                    let isHidden = hidden.contains(family)
                    HStack(spacing: 4) {
                        Circle()
                            .fill(ModelUsageStyle.colors(for: [ModelInfo(id: family.rawValue, family: family, label: "", version: [])])[family.rawValue] ?? .gray)
                            .frame(width: 6, height: 6)
                        Text(family.label).font(smallFont)
                    }
                    .foregroundColor(.white.opacity(isHidden ? 0.25 : 0.7))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(.white.opacity(isHidden ? 0 : 0.1)))
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(.white.opacity(isHidden ? 0.1 : 0.0), lineWidth: 1))
                    .contentShape(Rectangle())
                    .onTapGesture { toggleFamily(family) }
                }
                Spacer(minLength: 0)
            }

            // Synthèse de la sélection
            Text("\(period == .all ? "Depuis le début" : "\(period.label) glissants") · \(formatEuros(sumCost)) · \(formatTokens(sumTokens)) · \(totals.count) modèle\(totals.count > 1 ? "s" : "")")
                .font(smallFont).foregroundColor(.white.opacity(0.4)).lineLimit(1)

            Group {
                if totals.isEmpty {
                    Text("Aucun usage pour ce filtre")
                        .font(smallFont).foregroundColor(.white.opacity(0.4))
                } else if modelStyle == "graph" {
                    ModelLineChart(
                        points: ModelBreakdown.series(st.modelDays, selection: selection, monthly: monthly, curve: modelCurve),
                        totals: ranked, metric: metric, curve: modelCurve, monthly: monthly,
                        shortPeriod: period != .all, fontSize: fontSize)
                } else {
                    ModelHistogram(totals: ranked, metric: metric, fontSize: fontSize)
                }
            }
            .frame(height: ModelUsageStyle.bodyHeight(fontSize: fontSize, graph: modelStyle == "graph"), alignment: .top)
        }
    }

    /// Bascule jour / mois du panneau all-time (mémorisée).
    private var periodToggle: some View {
        HStack(spacing: 0) {
            ForEach([false, true], id: \.self) { isMonthly in
                let selected = allTimeMonthly == isMonthly
                Text(isMonthly ? "mois" : "jour")
                    .font(smallFont)
                    .foregroundColor(.white.opacity(selected ? 0.85 : 0.35))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(.white.opacity(selected ? 0.15 : 0)))
                    .contentShape(Rectangle())
                    .onTapGesture { allTimeMonthly = isMonthly }
            }
        }
        .padding(1)
        .background(RoundedRectangle(cornerRadius: 5).stroke(.white.opacity(0.15), lineWidth: 1))
    }

    /// Largeur du panneau all-time : de quoi tenir la légende du graphe sur une
    /// ligne (3 × « ▬ Total 1.2k € » + date) à la taille de police choisie.
    private var allTimePanelWidth: CGFloat { max(360, fontSize * 38) }

    private func tokensTodayDetail(_ st: DailyStats) -> some View {
        let todayTokens = st.todayLiveTokens > 0 ? st.todayLiveTokens : st.totalTokens

        return VStack(alignment: .leading, spacing: 8) {
            Text("Tokens — Aujourd'hui")
                .font(.system(size: fontSize, weight: .bold, design: .monospaced))
                .foregroundColor(.white.opacity(0.7))

            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Tokens").font(smallFont).foregroundColor(.white.opacity(0.4))
                    Text(formatTokens(todayTokens))
                        .font(boldFont).foregroundColor(.white.opacity(0.7))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Coût API").font(smallFont).foregroundColor(.white.opacity(0.4))
                    Text(formatEuros(st.todayCostEUR))
                        .font(boldFont).foregroundColor(.white.opacity(0.7))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Messages").font(smallFont).foregroundColor(.white.opacity(0.4))
                    Text("\(st.messageCount)")
                        .font(boldFont).foregroundColor(.white.opacity(0.7))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Sessions").font(smallFont).foregroundColor(.white.opacity(0.4))
                    Text("\(st.sessionCount)")
                        .font(boldFont).foregroundColor(.white.opacity(0.7))
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                if st.recordTokens > 0 {
                    let pct = Double(todayTokens) / Double(st.recordTokens) * 100
                    Text("\(Int(pct))% du record (\(formatTokens(st.recordTokens)))")
                        .font(smallFont).foregroundColor(.white.opacity(0.4))
                }
                if st.costRecordCostEUR > 0 {
                    let pct = st.todayCostEUR / st.costRecordCostEUR * 100
                    Text("\(Int(pct))% du record en coût (\(formatEuros(st.costRecordCostEUR)))")
                        .font(smallFont).foregroundColor(.white.opacity(0.4))
                }
            }
        }
        .padding(10)
        .background(wingBackground)
        .clipShape(RoundedRectangle(cornerRadius: wingCornerRadius))
    }

    private func dailyDetail(_ st: DailyStats) -> some View {
        let days = st.last7Days
        let maxTokens = days.map(\.tokens).max() ?? 0
        let minTokens = days.map(\.tokens).min() ?? 0
        let recordDay = st.record(byCost: recordByCost).date
        let hasRecord = days.contains { $0.date == recordDay }

        return VStack(alignment: .leading, spacing: 0) {
            if !days.isEmpty {
                Text("7 derniers jours")
                    .font(.system(size: fontSize, weight: .bold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.7))
                    .padding(.bottom, 4)

                // Header row
                HStack(spacing: 0) {
                    Text("Date")
                        .frame(width: 68, alignment: .leading)
                    Text("Msgs")
                        .frame(width: 54, alignment: .trailing)
                    Text("Sess")
                        .frame(width: 40, alignment: .trailing)
                    Text("Tools")
                        .frame(width: 54, alignment: .trailing)
                    Text("Tokens")
                        .frame(width: 60, alignment: .trailing)
                    Text("Coût")
                        .frame(width: 60, alignment: .trailing)
                }
                .font(smallFont)
                .foregroundColor(.white.opacity(0.35))

                // Data rows
                ForEach(Array(days.enumerated()), id: \.offset) { _, entry in
                    let isWeekendRow: Bool = {
                        let df = DateFormatter()
                        df.dateFormat = "yyyy-MM-dd"
                        guard let d = df.date(from: entry.date) else { return false }
                        let wd = Calendar.current.component(.weekday, from: d)
                        return wd == 1 || wd == 7
                    }()
                    let isRecord = entry.date == recordDay
                    let rowColor: Color = {
                        if isRecord { return TerminalColors.amber.opacity(isWeekendRow ? 0.7 : 0.9) }
                        if maxTokens != minTokens {
                            if entry.tokens == maxTokens { return TerminalColors.green.opacity(isWeekendRow ? 0.7 : 0.9) }
                            if entry.tokens == minTokens { return TerminalColors.blue.opacity(isWeekendRow ? 0.4 : 0.5) }
                        }
                        return .white.opacity(isWeekendRow ? 0.45 : 0.7)
                    }()
                    HStack(spacing: 0) {
                        Text(formatDayDate(entry.date))
                            .frame(width: 68, alignment: .leading)
                            .overlay(alignment: .leading) {
                                if isRecord {
                                    Text("🏆")
                                        .font(.system(size: fontSize - 2))
                                        .offset(x: -18)
                                }
                            }
                        Text("\(entry.messages)")
                            .frame(width: 54, alignment: .trailing)
                        Text("\(entry.sessions)")
                            .frame(width: 40, alignment: .trailing)
                        Text("\(entry.toolCalls)")
                            .frame(width: 54, alignment: .trailing)
                        Text(formatTokens(entry.tokens))
                            .frame(width: 60, alignment: .trailing)
                        Text(formatEuros(entry.costEUR))
                            .frame(width: 60, alignment: .trailing)
                    }
                    .font(smallFont)
                    .foregroundColor(rowColor)
                    .padding(.vertical, 1)
                    .padding(.horizontal, -2)
                    .background(
                        Group {
                            if isWeekendRow {
                                DiagonalHatching(spacing: 5, lineWidth: 1, color: .white.opacity(0.18))
                                    .clipShape(RoundedRectangle(cornerRadius: 3))
                            }
                        }
                    )
                }
            } else {
                Text("Pas de données")
                    .font(smallFont).foregroundColor(.white.opacity(0.4))
            }
        }
        .padding(.vertical, 10)
        .padding(.leading, hasRecord ? 24 : 10)
        .padding(.trailing, 10)
        .background(wingBackground)
        .clipShape(RoundedRectangle(cornerRadius: wingCornerRadius))
    }

    private func recordDetail(_ st: DailyStats) -> some View {
        let todayTokens = st.todayLiveTokens > 0 ? st.todayLiveTokens : st.totalTokens
        let byTokens = st.record(byCost: false)
        let byCost = st.record(byCost: true)
        let rec = recordByCost ? byCost : byTokens
        let other = recordByCost ? byTokens : byCost
        let pctOfRecord: Double = recordByCost
            ? (rec.costEUR > 0 ? st.todayCostEUR / rec.costEUR * 100 : 0)
            : (rec.tokens > 0 ? Double(todayTokens) / Double(rec.tokens) * 100 : 0)
        let highlight = TerminalColors.amber.opacity(0.9)
        let dim = TerminalColors.amber.opacity(0.6)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                Text("🏆").font(.system(size: fontSize))
                Text("Record")
                    .font(.system(size: fontSize, weight: .bold, design: .monospaced))
                    .foregroundColor(TerminalColors.amber.opacity(0.9))
                Spacer(minLength: 12)
                recordMetricToggle
            }

            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Date").font(smallFont).foregroundColor(.white.opacity(0.4))
                    Text(formatShortDate(rec.date))
                        .font(boldFont).foregroundColor(dim)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Tokens").font(smallFont).foregroundColor(.white.opacity(0.4))
                    Text(formatTokens(rec.tokens))
                        .font(boldFont).foregroundColor(recordByCost ? dim : highlight)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Coût API").font(smallFont).foregroundColor(.white.opacity(0.4))
                    Text(formatEuros(rec.costEUR))
                        .font(boldFont).foregroundColor(recordByCost ? highlight : dim)
                }
            }

            // L'autre record, s'il tombe un autre jour
            if other.date != rec.date, !other.date.isEmpty {
                Text("Record \(recordByCost ? "tokens" : "coût") : \(formatShortDate(other.date)) · \(formatTokens(other.tokens)) · \(formatEuros(other.costEUR))")
                    .font(smallFont).foregroundColor(.white.opacity(0.4))
            }

            if st.isToday, rec.date == st.date {
                Text("🎉 Nouveau record !")
                    .font(boldFont).foregroundColor(highlight)
            } else if st.isToday {
                Text(recordByCost
                     ? "Aujourd'hui : \(formatEuros(st.todayCostEUR)) (\(Int(pctOfRecord))% du record)"
                     : "Aujourd'hui : \(formatTokens(todayTokens)) (\(Int(pctOfRecord))% du record)")
                    .font(smallFont).foregroundColor(.white.opacity(0.5))
            }
        }
        // Largeur au contenu : sans ça le Spacer du titre étire le panneau
        .fixedSize(horizontal: true, vertical: false)
        .padding(10)
        .background(wingBackground)
        .clipShape(RoundedRectangle(cornerRadius: wingCornerRadius))
    }

    /// Bascule tokens / coût du record (mémorisée, pilote aussi la barre).
    private var recordMetricToggle: some View {
        HStack(spacing: 0) {
            ForEach([false, true], id: \.self) { isCost in
                let selected = recordByCost == isCost
                Text(isCost ? "€" : "tokens")
                    .font(smallFont)
                    .foregroundColor(.white.opacity(selected ? 0.85 : 0.35))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(.white.opacity(selected ? 0.15 : 0)))
                    .contentShape(Rectangle())
                    .onTapGesture { recordByCost = isCost }
            }
        }
        .padding(1)
        .background(RoundedRectangle(cornerRadius: 5).stroke(.white.opacity(0.15), lineWidth: 1))
    }

    // MARK: - Rate Limit Pill

    private enum ResetUnit { case days }

    private func rateLimitPill(label: String, utilization: Double, reset: Date, forceUnit: ResetUnit?, windowSeconds: TimeInterval) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(boldFont)
                .foregroundColor(.white.opacity(0.5))
                .fixedSize(horizontal: true, vertical: false) // évite « Fable » → « Fab… »

            rateLimitPillBody(utilization: utilization, reset: reset, forceUnit: forceUnit, windowSeconds: windowSeconds)
        }
    }

    /// Barre, pourcentage et délai de reset (sans libellé).
    private func rateLimitPillBody(utilization: Double, reset: Date, forceUnit: ResetUnit?, windowSeconds: TimeInterval,
                                   combined: CombinedQuota? = nil) -> some View {
        let timeRemaining = max(0, reset.timeIntervalSinceNow)
        let elapsed = windowSeconds - timeRemaining
        let expectedUtil = min(1.0, max(0, elapsed / windowSeconds))
        // Fenêtres hebdo : même lecture que le panel de détail
        // (attendus hors week-end puis heures ouvrées)
        let weekdayUtil = weekdayExpectedUtilization(reset: reset, windowSeconds: windowSeconds)
        let officeUtil = officeExpectedUtilization(reset: reset, windowSeconds: windowSeconds)

        // Σ sélectionné (plusieurs comptes) : barre combinée — couleur et repères
        // disent la réserve commune. Un compte sélectionné : son rythme seul.
        let level = combined.map { Self.poolLevel($0.pool.ratio) }
            ?? paceLevel(utilization, expected: expectedUtil, weekday: weekdayUtil, office: officeUtil)

        return HStack(spacing: 4) {
            progressBar(utilization: utilization, expectedUtilization: expectedUtil, secondaryExpected: weekdayUtil, tertiaryExpected: officeUtil,
                        combinedMarks: combined?.marks)

            // Le temps de reset (« 1h », « 4j ») suffit à indiquer le compte à
            // rebours ; l'icône ↻ était redondante et a été retirée pour gagner de la place.
            (Text("\(Int(utilization * 100))%")
                .foregroundColor(Self.levelColor(level).opacity(0.9))
            + Text(" \(formatResetTime(reset, forceUnit: forceUnit))")
                .foregroundColor(.white.opacity(0.4)))
                .font(smallFont)
                .fixedSize(horizontal: true, vertical: false)
                .help(combined.map { combinedHelp($0) } ?? "")
        }
    }

    private func overagePill(utilization: Double) -> some View {
        HStack(spacing: 4) {
            Text("ovg")
                .font(boldFont)
                .foregroundColor(TerminalColors.red.opacity(0.7))

            Text("\(Int(utilization * 100))%")
                .font(smallFont)
                .foregroundColor(TerminalColors.red.opacity(0.9))
        }
    }

    // MARK: - Progress Bar

    /// Barre de progression. `expectedUtilization` = attendu linéaire (repère ambre).
    /// `secondaryExpected` (fenêtres hebdo) = attendu hors week-end (repère orange).
    /// `tertiaryExpected` (fenêtres hebdo) = attendu heures ouvrées (repère rouge).
    /// Le remplissage est découpé par les repères triés : vert sous le plus bas,
    /// puis jaune / orange / rouge à mesure qu'on franchit les suivants. Sans
    /// repère supplémentaire, le comportement d'origine est conservé.
    /// `combinedMarks` (Σ, plusieurs comptes) : à la place des attendus du compte,
    /// les niveaux de ce compte où la réserve commune passe en jaune, orange, rouge.
    private func progressBar(utilization: Double, expectedUtilization: Double, secondaryExpected: Double? = nil, tertiaryExpected: Double? = nil, barWidth: CGFloat = 40, barHeight: CGFloat = 3, combinedMarks: [Double]? = nil) -> some View {
        // Repères (valeur, couleur du tick), dans l'ordre de restriction croissante.
        var markers: [(value: Double, color: Color)] = []
        if let combinedMarks {
            let colors = [TerminalColors.yellow, TerminalColors.orange, TerminalColors.red.opacity(0.9)]
            markers = zip(combinedMarks, colors).map { (min(max(0, $0), 1.0), $1) }
        } else {
            markers.append((min(max(0, expectedUtilization), 1.0), TerminalColors.amber))
            if let secondaryExpected {
                markers.append((min(max(0, secondaryExpected), 1.0), TerminalColors.orange))
            }
            if let tertiaryExpected {
                markers.append((min(max(0, tertiaryExpected), 1.0), TerminalColors.red.opacity(0.9)))
            }
        }
        // Les repères ne sont pas ordonnés entre eux (la nuit, l'attendu heures
        // ouvrées stagne et repasse sous l'attendu hors week-end) : on trie.
        let bounds = markers.map(\.value).sorted()
        let zones = Self.zoneLevels(boundCount: bounds.count).map(Self.levelColor)

        // Segments de remplissage (largeur relative, couleur), du plus bas au plus haut.
        let actual = min(max(0, utilization), 1.0)
        var segments: [(width: Double, color: Color)] = []
        var previous = 0.0
        for (index, bound) in bounds.enumerated() {
            let upTo = min(actual, bound)
            if upTo > previous { segments.append((upTo - previous, zones[index])) }
            previous = max(previous, bound)
        }
        if actual > previous { segments.append((actual - previous, zones[bounds.count])) }

        return GeometryReader { geo in
            let w = geo.size.width

            ZStack(alignment: .leading) {
                // Background
                Capsule()
                    .fill(.white.opacity(0.15))
                    .frame(height: barHeight)

                // Remplissage par zones, découpé en capsule
                HStack(spacing: 0) {
                    ForEach(segments.indices, id: \.self) { index in
                        Rectangle()
                            .fill(segments[index].color)
                            .frame(width: index == 0
                                   ? max(1, w * segments[index].width)
                                   : w * segments[index].width)
                    }
                }
                .frame(height: barHeight)
                .frame(maxWidth: .infinity, alignment: .leading)
                .clipShape(Capsule())

                // Repères : ambre (linéaire), orange (hors week-end), rouge (heures ouvrées) ;
                // Σ : seuils de la réserve commune (un seuil hors d'atteinte n'est pas tracé).
                ForEach(markers.indices.filter { combinedMarks == nil || markers[$0].value < 0.999 }, id: \.self) { index in
                    RoundedRectangle(cornerRadius: 0.5)
                        .fill(markers[index].color)
                        .frame(width: 1, height: barHeight + 2)
                        .offset(x: w * markers[index].value - 0.5)
                }
            }
        }
        .frame(width: barWidth, height: barHeight + 2)
    }

    /// Niveaux (0 vert, 1 jaune, 2 orange, 3 rouge) des `boundCount + 1` zones de
    /// remplissage, du plus permissif au plus strict. Avec un seul repère on garde
    /// le vert/rouge d'origine.
    private static func zoneLevels(boundCount: Int) -> [Int] {
        switch boundCount {
        case 0: return [0]
        case 1: return [0, 3]
        case 2: return [0, 2, 3]
        default: return [0, 1, 2, 3]
        }
    }

    // MARK: - Attendus hors week-end / heures ouvrées
    //
    // Les trois repères appliquent la même formule, seule la notion de « temps
    // utile » change (linéaire 168 h, hors WE 120 h, ouvré 55 h par semaine) :
    //
    //   attendu = temps utile écoulé depuis le début de la fenêtre
    //             ÷ temps utile total de la fenêtre
    //
    // Pourquoi le temps UTILE écoulé et non le temps écoulé tout court
    // (« minutes écoulées × 100 % / minutes utiles ») : cette variante donne
    // des droites sans croisement, mais qui ne finissent pas à 100 % au reset —
    // l'attendu ouvré atteindrait 100 % au bout de 55 h (2,3 jours) puis ~300 %
    // au reset, car elle suppose une consommation au rythme ouvré 24 h/24.
    //
    // Conséquences assumées de ce choix :
    //   • paliers : l'attendu ouvré ne monte qu'entre 8 h et 19 h, plat la nuit ;
    //     il juge donc aussi l'HEURE de consommation (beaucoup à 9 h = rouge,
    //     la même chose à 22 h passe). Si seule compte la journée, c'est
    //     l'attendu hors WE qu'il faut lire : c'est l'ouvré lissé sur 24 h
    //     (chaque jour de semaine = 1/5 dans les deux cas, d'où leur égalité
    //     chaque matin à 8 h) ;
    //   • croisements : deux courbes allant de 0 à 100 % avec des formes
    //     différentes se croisent forcément (ex. le week-end, le linéaire
    //     rattrape les deux autres quand il reste des jours ouvrés après) —
    //     d'où le tri des repères dans progressBar / paceColor / paceSummary.

    /// Bornes des heures ouvrées prises en compte par l'attendu « heures ouvrées ».
    static let officeStartHour = 8
    static let officeEndHour = 19

    /// Part du temps utile (hors samedi/dimanche, calendrier local) écoulé dans la
    /// fenêtre `[reset − windowSeconds, reset]`. Nil hors fenêtres hebdomadaires.
    private func weekdayExpectedUtilization(reset: Date, windowSeconds: TimeInterval, now: Date = Date()) -> Double? {
        expectedUtilization(reset: reset, windowSeconds: windowSeconds, now: now, useful: { Self.workingSeconds(from: $0, to: $1) })
    }

    /// Même lecture, restreinte aux heures ouvrées (8h–19h, hors week-end) :
    /// c'est l'attendu de quelqu'un qui ne travaille ni le soir ni le week-end.
    private func officeExpectedUtilization(reset: Date, windowSeconds: TimeInterval, now: Date = Date()) -> Double? {
        expectedUtilization(reset: reset, windowSeconds: windowSeconds, now: now, useful: { Self.officeSeconds(from: $0, to: $1) })
    }

    /// Fraction du temps utile écoulée, `useful` définissant ce qui compte comme utile.
    private func expectedUtilization(
        reset: Date,
        windowSeconds: TimeInterval,
        now: Date,
        useful: (Date, Date) -> TimeInterval
    ) -> Double? {
        guard windowSeconds >= 6 * 86400 else { return nil }
        let start = reset.addingTimeInterval(-windowSeconds)
        let total = useful(start, reset)
        guard total > 0 else { return nil }
        let elapsed = useful(start, min(max(now, start), reset))
        return min(1.0, max(0, elapsed / total))
    }

    /// Secondes hors week-end entre deux dates, en découpant jour par jour.
    static func workingSeconds(from start: Date, to end: Date, calendar: Calendar = .current) -> TimeInterval {
        guard end > start else { return 0 }
        var total: TimeInterval = 0
        var cursor = start
        while cursor < end {
            let dayStart = calendar.startOfDay(for: cursor)
            guard let nextDay = calendar.date(byAdding: .day, value: 1, to: dayStart) else { break }
            let segmentEnd = min(nextDay, end)
            if !calendar.isDateInWeekend(cursor) {
                total += segmentEnd.timeIntervalSince(cursor)
            }
            cursor = segmentEnd
        }
        return total
    }

    /// Secondes ouvrées (8h–19h, hors week-end) entre deux dates, jour par jour.
    static func officeSeconds(from start: Date, to end: Date, calendar: Calendar = .current) -> TimeInterval {
        guard end > start else { return 0 }
        var total: TimeInterval = 0
        var cursor = calendar.startOfDay(for: start)
        while cursor < end {
            guard let nextDay = calendar.date(byAdding: .day, value: 1, to: cursor) else { break }
            if !calendar.isDateInWeekend(cursor),
               let open = calendar.date(bySettingHour: officeStartHour, minute: 0, second: 0, of: cursor),
               let close = calendar.date(bySettingHour: officeEndHour, minute: 0, second: 0, of: cursor) {
                let from = max(open, start)
                let to = min(close, end)
                if to > from { total += to.timeIntervalSince(from) }
            }
            cursor = nextDay
        }
        return total
    }

    // MARK: - Helpers

    /// Couleur du rythme, alignée sur les zones de la barre : rouge au-delà du
    /// repère le plus haut, orange / jaune selon le nombre de repères franchis,
    /// sinon la couleur par niveau d'utilisation.
    private func paceColor(_ util: Double, expected: Double, weekday: Double?, office: Double? = nil) -> Color {
        Self.levelColor(paceLevel(util, expected: expected, weekday: weekday, office: office))
    }

    /// Niveau du rythme propre d'un compte : 0 vert, 1 jaune, 2 orange, 3 rouge.
    private func paceLevel(_ util: Double, expected: Double, weekday: Double?, office: Double? = nil) -> Int {
        let bounds = [expected, weekday, office].compactMap { $0 }.sorted()
        // Sans repères (fenêtre 5 h) : seuils absolus.
        guard let highest = bounds.last else { return util < 0.5 ? 0 : util < 0.8 ? 2 : 3 }
        if util > highest { return 3 }
        switch bounds.filter({ util > $0 }).count {
        // Sous tous les attendus : vert, comme « ✓ Sous le rythme attendu »
        // (les seuils absolus 50/80 % donnaient de l'ambre à 56 % sous le rythme).
        case 0: return 0
        case 1 where bounds.count >= 3: return 1
        default: return 2
        }
    }

    static func levelColor(_ level: Int) -> Color {
        switch level {
        case ...0: return TerminalColors.green
        case 1: return TerminalColors.yellow
        case 2: return TerminalColors.orange
        default: return TerminalColors.red
        }
    }

    // MARK: - Réserve commune (plusieurs comptes)

    /// Rythme de l'ensemble des comptes pour un quota : consommation cumulée
    /// rapportée au temps écoulé, projetée jusqu'à une fenêtre entière en tenant
    /// compte des resets décalés (un compte remis à zéro rend une fenêtre pleine).
    struct PoolPace {
        /// Plus forte part de la capacité disponible consommée à l'un des resets à
        /// venir (et en fin d'horizon) au rythme actuel : > 1 = blocage prévu.
        let ratio: Double
        /// Rythme cumulé, en part d'un quota par jour
        let perDay: Double
        /// Date où tous les comptes seraient épuisés au rythme actuel (nil : jamais sur l'horizon)
        let exhaustion: Date?
        let accounts: Int
    }

    /// Barre combinée d'un compte (Σ) : réserve commune et seuils de ce compte.
    struct CombinedQuota {
        let pool: PoolPace
        /// Utilisation de ce compte à laquelle la réserve commune passerait en
        /// jaune, orange, rouge (autres comptes inchangés)
        let marks: [Double]
    }

    private static func poolWindow(_ id: String) -> TimeInterval { id == "5h" ? 5 * 3600 : 7 * 86400 }

    /// Quotas de tous les comptes (compte principal : id nil, comme dans les lignes).
    private func poolQuotas(_ id: String) -> [(account: String?, u: Double, reset: Date)] {
        let entries: [(String?, RateLimitData?)] = [(nil, rateLimits)] + otherLimits.map { ($0.account.id, $0.data) }
        return entries.compactMap { account, data in
            guard let rl = data else { return nil }
            switch id {
            case "fable": return rl.fableUtilization.flatMap { u in rl.fableReset.map { (account, u, $0) } }
            case "5h": return rl.fiveHourUtilization.flatMap { u in rl.fiveHourReset.map { (account, u, $0) } }
            default: return (account, rl.sevenDayUtilization, rl.sevenDayReset)
            }
        }
    }

    /// Réserve commune, seulement avec Σ sélectionné et plusieurs comptes.
    private func poolPace(_ id: String, now: Date = Date()) -> PoolPace? {
        guard hasOtherAccounts, statsScope == "all" else { return nil }
        let quotas = poolQuotas(id)
        guard quotas.count >= 2 else { return nil }
        return Self.poolPace(quotas.map { ($0.u, $0.reset) }, window: Self.poolWindow(id), now: now)
    }

    private func combinedQuota(_ id: String, account: String?, now: Date = Date()) -> CombinedQuota? {
        guard let pool = poolPace(id, now: now) else { return nil }
        let quotas = poolQuotas(id)
        guard let index = quotas.firstIndex(where: { $0.account == account }) else { return nil }
        let window = Self.poolWindow(id)
        // Le ratio croît avec l'utilisation du compte : dichotomie pour chaque seuil.
        func ratio(at u: Double) -> Double {
            var q = quotas.map { ($0.u, $0.reset) }
            q[index].0 = u
            return Self.poolPace(q, window: window, now: now).ratio
        }
        let marks = Self.poolThresholds.map { target -> Double in
            if ratio(at: 0) > target { return 0 }
            if ratio(at: 1) <= target { return 1 }
            var lo = 0.0, hi = 1.0
            for _ in 0..<24 {
                let mid = (lo + hi) / 2
                if ratio(at: mid) > target { hi = mid } else { lo = mid }
            }
            return lo
        }
        return CombinedQuota(pool: pool, marks: marks)
    }

    /// Calcul pur (testable) de la réserve commune.
    /// Rythme = Σ utilisations ÷ plus long temps écoulé dans les fenêtres en cours
    /// (temps calendaire : les comptes ont consommé en parallèle, pas bout à bout),
    /// avec un plancher de 7 % de fenêtre pour ne pas extrapoler quelques heures.
    /// Puis, d'échéance en échéance (chaque reset, et la fin de l'horizon d'une
    /// fenêtre) : besoin = rythme × durée, capacité = restes + fenêtres rendues.
    static func poolPace(_ quotas: [(u: Double, reset: Date)], window: TimeInterval, now: Date) -> PoolPace {
        let elapsed = quotas.map { min(window, max(0, window - $0.reset.timeIntervalSince(now))) }
        let rate = quotas.map(\.u).reduce(0, +) / max(elapsed.max() ?? 0, window * 0.07)   // part de quota / s
        var capacity = quotas.map { max(0, 1 - $0.u) }.reduce(0, +)
        let horizon = now.addingTimeInterval(window)
        let resets = quotas.map(\.reset).filter { $0 > now && $0 <= horizon }.sorted()
        var ratio = 0.0
        var exhaustion: Date?
        var previous = now
        var used = 0.0
        for checkpoint in resets + [horizon] {
            let need = rate * checkpoint.timeIntervalSince(now)
            ratio = max(ratio, capacity > 0 ? need / capacity : (need > 0 ? .infinity : 0))
            if exhaustion == nil, need > capacity, rate > 0 {
                exhaustion = previous.addingTimeInterval(max(0, capacity - used) / rate)
            }
            used = need
            previous = checkpoint
            if checkpoint < horizon { capacity += 1 }   // fenêtre rendue par ce reset
        }
        return PoolPace(ratio: ratio, perDay: rate * 86400, exhaustion: exhaustion, accounts: quotas.count)
    }

    /// Seuils de la réserve commune : jaune, orange, rouge (blocage prévu).
    static let poolThresholds: [Double] = [0.75, 0.9, 1.0]

    static func poolLevel(_ ratio: Double) -> Int {
        ratio > poolThresholds[2] ? 3 : ratio > poolThresholds[1] ? 2 : ratio > poolThresholds[0] ? 1 : 0
    }

    private func combinedHelp(_ combined: CombinedQuota) -> String {
        let fr = Locale(identifier: "fr_FR")
        let pool = combined.pool
        func pct(_ x: Double) -> String { (x * 100).formatted(.number.precision(.fractionLength(0)).locale(fr)) + " %" }
        var text = "Σ : barre combinée des \(pool.accounts) comptes (sélectionner un compte pour son rythme seul)."
        text += "\nRythme cumulé : " + pct(pool.perDay) + " d'un quota par jour ; au plus "
            + pct(pool.ratio) + " de la capacité disponible consommés avant un reset."
        if let date = pool.exhaustion {
            text += "\nÉpuisement de tous les comptes prévu " + formatExactResetDateTime(date) + "."
        } else {
            text += "\nPas d'épuisement prévu sur la fenêtre à venir."
        }
        let names = ["jaune", "orange", "rouge (blocage prévu)"]
        let marks = zip(combined.marks, names).map { $0 < 0.999 ? "\($1) à " + pct($0) : "\($1) hors d'atteinte" }
        text += "\nRepères : la réserve commune passe en " + marks.joined(separator: ", ") + " de ce compte."
        return text
    }

    private func colorForUtilization(_ util: Double, expected: Double? = nil) -> Color {
        if let exp = expected, util > exp {
            return TerminalColors.red
        }
        if util < 0.5 { return TerminalColors.green }
        if util < 0.8 { return TerminalColors.amber }
        return TerminalColors.red
    }

    private func formatResetTime(_ date: Date, forceUnit: ResetUnit? = nil) -> String {
        let interval = date.timeIntervalSinceNow
        guard interval > 0 else { return "" }

        if forceUnit == .days {
            let days = interval / 86400
            if days >= 1 {
                return String(format: "%.0fj", days)
            }
            // Less than 1 day: fall through to h/m format
        }

        let minutes = Int(interval) / 60
        if minutes < 60 { return "\(max(1, minutes))m" }
        // Arrondi au plus proche (2h59 → « 3h ») pour rester cohérent avec le
        // panel de détail qui affiche « 2h 59m » ; la troncature donnait « 2h ».
        let hours = Int((Double(minutes) / 60).rounded())
        if hours < 24 { return "\(hours)h" }
        return String(format: "%.0fj", max(1, interval / 86400))
    }

    private func formatShortDate(_ dateStr: String) -> String {
        let parts = dateStr.split(separator: "-")
        guard parts.count == 3 else { return dateStr }
        return "\(parts[2])/\(parts[1])"
    }

    private func formatDayDate(_ dateStr: String) -> String {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        df.locale = Locale(identifier: "fr_FR")
        guard let date = df.date(from: dateStr) else { return formatShortDate(dateStr) }
        let weekday = Calendar.current.component(.weekday, from: date)
        let names = ["Di", "Lu", "Ma", "Me", "Je", "Ve", "Sa"]
        return "\(names[weekday - 1]) \(formatShortDate(dateStr))"
    }

    /// Pourcentage avec une décimale et virgule française (ex. "2,4%").
    private func formatPercent1(_ ratio: Double) -> String {
        String(format: "%.1f%%", ratio * 100).replacingOccurrences(of: ".", with: ",")
    }

    private func formatDetailedResetTime(_ date: Date) -> String {
        let interval = max(0, date.timeIntervalSinceNow)
        let totalMinutes = Int(interval) / 60
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours > 0 {
            return "\(hours)h \(minutes)m"
        }
        return "\(max(1, minutes))m"
    }

    private func formatExactResetDateTime(_ date: Date) -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "fr_FR")
        df.dateFormat = "EEE dd/MM 'à' HH:mm"
        return df.string(from: date)
    }

    private func formatElapsed(since date: Date) -> String {
        let seconds = Int(-date.timeIntervalSinceNow)
        if seconds < 60 { return "\(seconds)s" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        return "\(hours)h"
    }

    private func parseDate(_ dateStr: String) -> Date? {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd"
        fmt.timeZone = .current
        return fmt.date(from: dateStr)
    }

    /// Coût équivalent API, déjà en euros (converti par StatsReader au taux du mois).
    private func formatEuros(_ eur: Double) -> String {
        if eur >= 1_000 {
            return String(format: "%.1fk €", eur / 1_000)
        } else if eur >= 10 {
            return String(format: "%.0f €", eur)
        }
        return String(format: "%.1f €", eur)
    }

    private func formatTokens(_ count: Int) -> String {
        if count >= 1_000_000_000 {
            return String(format: "%.2fB", Double(count) / 1_000_000_000)
        } else if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000)
        } else if count >= 1_000 {
            return String(format: "%.1fK", Double(count) / 1_000)
        }
        return "\(count)"
    }
}

// MARK: - Activity Heatmap

private struct ActivityHeatmap: View {
    let entries: [HeatmapEntry]
    /// Intensité pilotée par le coût (€) plutôt que les tokens.
    var byCost: Bool = false
    var cellSize: CGFloat = 3
    var cellGap: CGFloat = 1
    /// Au plus un an (53 semaines) dans l'aile ; l'historique complet est dans le panneau.
    static let maxWeeks = 53
    /// En dessous, l'aile déborde plutôt que de réduire la heatmap à rien.
    static let minWeeks = 8

    var body: some View {
        let grid = Array(buildGrid().suffix(Self.maxWeeks))
        let maxValue = entries.map(metric).max() ?? 1
        let p75 = percentile75()
        let step = cellSize + cellGap
        let fullWidth = CGFloat(max(1, grid.count)) * step - cellGap
        let minWidth = CGFloat(min(max(1, grid.count), Self.minWeeks)) * step - cellGap

        // Largeur souple : la place laissée par les autres éléments de l'aile.
        // Les semaines les plus anciennes tombent quand elle manque ; les plus
        // récentes restent collées au bord droit.
        Canvas { context, size in
            let fit = min(grid.count, Int((size.width + cellGap) / step))
            guard fit > 0 else { return }
            let x0 = size.width - (CGFloat(fit) * step - cellGap)
            for (i, col) in grid.suffix(fit).enumerated() {
                for row in 0..<7 {
                    let x = x0 + CGFloat(i) * step
                    let y = CGFloat(row) * step
                    let rect = CGRect(x: x, y: y, width: cellSize, height: cellSize)
                    context.fill(
                        RoundedRectangle(cornerRadius: cellSize > 4 ? 1 : 0.5).path(in: rect),
                        with: .color(colorForValue(col[row], max: maxValue, p75: p75))
                    )
                }
            }
        }
        .frame(minWidth: minWidth, idealWidth: fullWidth, maxWidth: fullWidth)
        .frame(height: 7 * step - cellGap)
    }

    /// Build a calendar grid: columns = weeks, rows = day of week (Mon=0 .. Sun=6)
    private func buildGrid() -> [[Double]] {
        guard let firstEntry = entries.min(by: { $0.date < $1.date }),
              let lastEntry = entries.max(by: { $0.date < $1.date }) else {
            return []
        }

        let calendar = Calendar.current

        // Build lookup: day -> métrique affichée (tokens ou coût)
        var lookup: [Date: Double] = [:]
        for entry in entries {
            let day = calendar.startOfDay(for: entry.date)
            lookup[day] = metric(entry)
        }

        // Find the Monday on or before the first entry
        let firstDay = calendar.startOfDay(for: firstEntry.date)
        let lastDay = calendar.startOfDay(for: lastEntry.date)
        let firstWeekday = (calendar.component(.weekday, from: firstDay) + 5) % 7 // Mon=0
        let startDate = calendar.date(byAdding: .day, value: -firstWeekday, to: firstDay)!

        // Build columns from startDate to lastDay
        var grid: [[Double]] = []
        var current = startDate

        while current <= lastDay {
            var column = [Double](repeating: 0, count: 7)
            for row in 0..<7 {
                let day = calendar.date(byAdding: .day, value: row, to: current)!
                if day >= firstDay && day <= lastDay {
                    column[row] = lookup[day] ?? 0
                } else {
                    column[row] = -1 // Outside range — won't be drawn
                }
            }
            grid.append(column)
            current = calendar.date(byAdding: .day, value: 7, to: current)!
        }

        return grid
    }

    private func metric(_ entry: HeatmapEntry) -> Double {
        byCost ? entry.costEUR : Double(entry.tokenCount)
    }

    private func percentile75() -> Double {
        let nonZero = entries.map(metric).filter { $0 > 0 }.sorted()
        guard !nonZero.isEmpty else { return 1 }
        let index = Int(Double(nonZero.count - 1) * 0.75)
        return nonZero[index]
    }

    private func colorForValue(_ value: Double, max: Double, p75: Double) -> Color {
        if value < 0 { return .clear }
        if value == 0 { return .white.opacity(0.06) }

        let threshold = p75

        if value <= threshold {
            // Phase 1: Linear orange gradient
            let ratio = value / threshold
            let opacity = 0.06 + ratio * 0.94
            return TerminalColors.prompt.opacity(opacity)
        } else {
            // Phase 2: Heated metal — orange → amber → yellow → white
            let range = max - threshold
            guard range > 0 else { return .white }
            let normalized = min((value - threshold) / range, 1.0)
            let r = 0.85 + pow(normalized, 0.2) * 0.15
            let g = 0.47 + pow(normalized, 0.45) * 0.53
            let b = 0.34 + pow(normalized, 0.9) * 0.66
            return Color(red: min(r, 1), green: min(g, 1), blue: min(b, 1))
        }
    }
}

// MARK: - Diagonal Hatching

private struct DiagonalHatching: View {
    let spacing: CGFloat
    let lineWidth: CGFloat
    let color: Color

    var body: some View {
        Canvas { context, size in
            var x: CGFloat = -size.height
            while x < size.width + size.height {
                var path = Path()
                path.move(to: CGPoint(x: x, y: size.height))
                path.addLine(to: CGPoint(x: x + size.height, y: 0))
                context.stroke(path, with: .color(color), lineWidth: lineWidth)
                x += spacing
            }
        }
    }
}

// MARK: - Detail Activity Heatmap (with tooltips)

/// Jour survolé dans la heatmap détaillée (légende affichée hors de la zone défilante).
struct HeatmapHover: Equatable {
    let date: String
    let stats: String
    let isRecord: Bool
}

private struct DetailActivityHeatmap: View {
    let entries: [HeatmapEntry]
    let recordDate: Date?
    /// Intensité et info-bulle pilotées par le coût (€) plutôt que les tokens.
    var byCost: Bool = false
    var cellSize: CGFloat = 6
    var cellGap: CGFloat = 1
    /// Période du dégradé, et période provisoire pendant le glisser d'une barre
    var selection: HeatmapSelection
    @Binding var dragSelection: HeatmapSelection?
    let onSelect: (HeatmapSelection) -> Void
    @Binding var hover: HeatmapHover?

    /// Rangée des repères de mois, au-dessus de la grille.
    static let monthRowHeight: CGFloat = 10
    static let monthRowSpacing: CGFloat = 2
    /// Jours hors de la période du dégradé : presque transparents.
    private static let outsideOpacity = 0.12

    struct Cell {
        let date: Date
        let messageCount: Int
        let tokenCount: Int
        let costEUR: Double
        let inRange: Bool
        let isRecord: Bool
    }

    private static let tooltipDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "E dd/MM/yy"
        f.locale = Locale(identifier: "fr_FR")
        return f
    }()

    private static let monthFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMM"
        f.locale = Locale(identifier: "fr_FR")
        return f
    }()

    var body: some View {
        let grid = buildGrid()
        let period = dragSelection ?? selection
        // L'échelle des couleurs ne dépend que des jours de la période.
        let scale = entries.filter { period.contains(Calendar.current.startOfDay(for: $0.date)) }.map(metric)
        let maxValue = scale.max() ?? 1
        let p75 = percentile75(scale)
        VStack(alignment: .leading, spacing: Self.monthRowSpacing) {
            monthRow(grid)
            HStack(alignment: .top, spacing: 0) {
                ForEach(0..<grid.count, id: \.self) { col in
                    VStack(spacing: 0) {
                        ForEach(0..<7, id: \.self) { row in
                            let cell = grid[col][row]
                            RoundedRectangle(cornerRadius: 1)
                                .fill(colorForCell(cell, max: maxValue, p75: p75))
                                .frame(width: cellSize, height: cellSize)
                                .overlay(
                                    cell.isRecord
                                        ? RoundedRectangle(cornerRadius: 1)
                                            .strokeBorder(TerminalColors.amber, lineWidth: 1.5)
                                            .allowsHitTesting(false)
                                        : nil
                                )
                                .opacity(period.contains(cell.date) ? 1 : Self.outsideOpacity)
                                .padding(cellGap / 2)
                                .contentShape(Rectangle())
                                .onHover { hovering in
                                    let info = hoverInfo(for: cell)
                                    if hovering && cell.inRange {
                                        hover = info
                                    } else if !hovering && hover == info {
                                        hover = nil
                                    }
                                }
                        }
                    }
                }
            }
            .overlay(alignment: .topLeading) {
                HeatmapSelectionBars(mondays: grid.compactMap { $0.first?.date },
                                     step: cellSize + cellGap, height: 7 * (cellSize + cellGap),
                                     selection: selection, dragSelection: $dragSelection, onSelect: onSelect)
            }
        }
    }

    /// Nom du mois au-dessus de la première semaine qui l'entame (avec l'année
    /// en janvier et au tout début) ; un libellé trop proche du précédent saute.
    private func monthRow(_ grid: [[Cell]]) -> some View {
        let calendar = Calendar.current
        let step = cellSize + cellGap
        var labels: [(col: Int, text: String)] = []
        var lastMonth = -1
        for (col, column) in grid.enumerated() {
            guard let day = column.first(where: { $0.inRange })?.date ?? column.first?.date else { continue }
            let month = calendar.component(.month, from: day)
            guard month != lastMonth else { continue }
            lastMonth = month
            // Libellé précédent qui déborderait sur celui-ci (mois entamé en fin de
            // colonne, au tout début) : on le retire.
            if let prev = labels.last, CGFloat(prev.col) * step + Self.labelWidth(prev.text) + 3 > CGFloat(col) * step {
                labels.removeLast()
            }
            var text = Self.monthFormatter.string(from: day)
            if month == 1 || labels.isEmpty {
                text += " " + String(calendar.component(.year, from: day) % 100)
            }
            labels.append((col, text))
        }
        return ZStack(alignment: .topLeading) {
            Color.clear.frame(width: CGFloat(grid.count) * step, height: Self.monthRowHeight)
            ForEach(labels, id: \.col) { label in
                Text(label.text)
                    .font(.system(size: 8, weight: .medium, design: .monospaced))
                    .foregroundColor(.white.opacity(0.4))
                    .fixedSize()
                    .offset(x: CGFloat(label.col) * step + cellGap / 2)
            }
        }
    }

    /// Largeur approchée d'un libellé en police monospace de 8 pt.
    private static func labelWidth(_ text: String) -> CGFloat { CGFloat(text.count) * 4.9 }

    private func hoverInfo(for cell: Cell) -> HeatmapHover {
        let parts = cellText(for: cell).split(separator: "\n").map(String.init)
        return HeatmapHover(date: parts.first ?? "", stats: parts.last ?? "", isRecord: cell.isRecord)
    }

    private func cellText(for cell: Cell) -> String {
        let dateStr = Self.tooltipDateFormatter.string(from: cell.date)
        let tokenStr = formatTokensCompact(cell.tokenCount) + " tokens"
        let costStr = formatEurosCompact(cell.costEUR)
        let values = byCost ? "\(costStr) · \(tokenStr)" : "\(tokenStr) · \(costStr)"
        return "\(dateStr)\n\(cell.messageCount) msgs · \(values)"
    }

    private func metric(_ entry: HeatmapEntry) -> Double {
        byCost ? entry.costEUR : Double(entry.tokenCount)
    }

    private func metric(_ cell: Cell) -> Double {
        byCost ? cell.costEUR : Double(cell.tokenCount)
    }

    private func formatEurosCompact(_ eur: Double) -> String {
        if eur >= 1_000 { return String(format: "%.1fk €", eur / 1_000) }
        if eur >= 10 { return String(format: "%.0f €", eur) }
        return String(format: "%.1f €", eur)
    }

    private func formatTokensCompact(_ count: Int) -> String {
        if count >= 1_000_000 { return String(format: "%.1fM", Double(count) / 1_000_000) }
        if count >= 1_000 { return String(format: "%.1fK", Double(count) / 1_000) }
        return "\(count)"
    }

    private func percentile75(_ values: [Double]) -> Double {
        let nonZero = values.filter { $0 > 0 }.sorted()
        guard !nonZero.isEmpty else { return 1 }
        let index = Int(Double(nonZero.count - 1) * 0.75)
        return nonZero[index] > 0 ? nonZero[index] : 1
    }

    private func colorForCell(_ cell: Cell, max: Double, p75: Double) -> Color {
        guard cell.inRange else { return .clear }
        let value = metric(cell)
        if value == 0 { return .white.opacity(0.06) }

        let threshold = p75

        if value <= threshold {
            // Phase 1: Linear orange gradient
            let ratio = value / threshold
            let opacity = 0.06 + ratio * 0.94
            return TerminalColors.prompt.opacity(opacity)
        } else {
            // Phase 2: Heated metal — orange → amber → yellow → white
            let range = max - threshold
            guard range > 0 else { return .white }
            let normalized = min((value - threshold) / range, 1.0)
            let r = 0.85 + pow(normalized, 0.2) * 0.15
            let g = 0.47 + pow(normalized, 0.45) * 0.53
            let b = 0.34 + pow(normalized, 0.9) * 0.66
            return Color(red: min(r, 1), green: min(g, 1), blue: min(b, 1))
        }
    }

    private func buildGrid() -> [[Cell]] {
        guard let firstEntry = entries.min(by: { $0.date < $1.date }),
              let lastEntry = entries.max(by: { $0.date < $1.date }) else {
            return []
        }

        let calendar = Calendar.current
        let recordDay = recordDate.map { calendar.startOfDay(for: $0) }
        var msgLookup: [Date: Int] = [:]
        var tokLookup: [Date: Int] = [:]
        var costLookup: [Date: Double] = [:]
        for entry in entries {
            let day = calendar.startOfDay(for: entry.date)
            msgLookup[day] = entry.messageCount
            tokLookup[day] = entry.tokenCount
            costLookup[day] = entry.costEUR
        }

        let firstDay = calendar.startOfDay(for: firstEntry.date)
        let lastDay = calendar.startOfDay(for: lastEntry.date)
        let firstWeekday = (calendar.component(.weekday, from: firstDay) + 5) % 7
        let startDate = calendar.date(byAdding: .day, value: -firstWeekday, to: firstDay)!

        var grid: [[Cell]] = []
        var current = startDate

        while current <= lastDay {
            var column: [Cell] = []
            for row in 0..<7 {
                let day = calendar.date(byAdding: .day, value: row, to: current)!
                let inRange = day >= firstDay && day <= lastDay
                column.append(Cell(
                    date: day,
                    messageCount: inRange ? (msgLookup[day] ?? 0) : 0,
                    tokenCount: inRange ? (tokLookup[day] ?? 0) : 0,
                    costEUR: inRange ? (costLookup[day] ?? 0) : 0,
                    inRange: inRange,
                    isRecord: recordDay != nil && day == recordDay
                ))
            }
            grid.append(column)
            current = calendar.date(byAdding: .day, value: 7, to: current)!
        }

        return grid
    }
}
