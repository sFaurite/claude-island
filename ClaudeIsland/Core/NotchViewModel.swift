//
//  NotchViewModel.swift
//  ClaudeIsland
//
//  State management for the dynamic island
//

import AppKit
import Combine
import os.log
import SwiftUI

private let logger = Logger(subsystem: "com.claudeisland", category: "Notch")

enum NotchStatus: Equatable {
    case closed
    case opened
    case popping
}

enum NotchOpenReason {
    case click
    case hover
    case hotkey
    case notification
    case boot
    case unknown
}

enum NotchContentType: Equatable {
    case instances
    case menu
    case chat(SessionState)

    var id: String {
        switch self {
        case .instances: return "instances"
        case .menu: return "menu"
        case .chat(let session): return "chat-\(session.sessionId)"
        }
    }
}

@MainActor
class NotchViewModel: ObservableObject {
    // MARK: - Published State

    @Published var status: NotchStatus = .closed
    @Published var openReason: NotchOpenReason = .unknown
    @Published var contentType: NotchContentType = .instances
    @Published var isHovering: Bool = false
    @Published var isWindowHidden: Bool = false
    /// When true, the notch pill is hidden but the fullscreen wings stay visible.
    @Published var isNotchHidden: Bool = false
    @Published var selectedSettingsTab: SettingsTab = .appearance
    @Published var showWingsSettings: Bool = AppSettings.showWingsInFullscreen
    @Published var wingsVisible: Bool = false
    @Published var wingsExpandedHeight: CGFloat = 0  // 0 = collapsed
    @Published var isMouseOverWings: Bool = false
    @Published var expandedWingSection: WingSection? = nil

    // MARK: - Dependencies

    private let screenSelector = ScreenSelector.shared
    private let soundSelector = SoundSelector.shared

    // MARK: - Geometry

    let geometry: NotchGeometry
    let spacing: CGFloat = 12
    let hasPhysicalNotch: Bool

    var deviceNotchRect: CGRect { geometry.deviceNotchRect }
    var screenRect: CGRect { geometry.screenRect }
    var windowHeight: CGFloat { geometry.windowHeight }

    /// L'écran de l'encoche est-il l'écran principal (celui de la barre de menus) ?
    /// L'écran principal a toujours son origine en (0, 0). Valeur fixe : le view
    /// model est recréé à chaque changement de configuration d'écran.
    var isOnPrimaryScreen: Bool { screenRect.origin == .zero }

    /// Dynamic opened size based on content type
    var openedSize: CGSize {
        switch contentType {
        case .chat:
            // Large size for chat view
            return CGSize(
                width: min(screenRect.width * 0.5, 600),
                height: 580
            )
        case .menu:
            // Dynamic height based on active tab and wings state
            let menuExtra: CGFloat
            switch selectedSettingsTab {
            case .appearance:
                menuExtra = showWingsSettings ? 240 : 100
            case .shortcuts:
                menuExtra = 80
            case .system:
                menuExtra = 20
            }
            return CGSize(
                width: min(screenRect.width * 0.4, 480),
                height: 480 + menuExtra + screenSelector.expandedPickerHeight + soundSelector.expandedPickerHeight
            )
        case .instances:
            return CGSize(
                width: min(screenRect.width * 0.4, 480),
                height: 320
            )
        }
    }

    // MARK: - Animation

    var animation: Animation {
        .easeOut(duration: 0.25)
    }

    // MARK: - Private

    private var cancellables = Set<AnyCancellable>()
    private let events = EventMonitors.shared
    private var hoverTimer: DispatchWorkItem?

    // MARK: - Initialization

    init(deviceNotchRect: CGRect, screenRect: CGRect, windowHeight: CGFloat, hasPhysicalNotch: Bool) {
        self.geometry = NotchGeometry(
            deviceNotchRect: deviceNotchRect,
            screenRect: screenRect,
            windowHeight: windowHeight
        )
        self.hasPhysicalNotch = hasPhysicalNotch
        setupEventHandlers()
        observeSelectors()
    }

    private func observeSelectors() {
        screenSelector.$isPickerExpanded
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        soundSelector.$isPickerExpanded
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }

    // MARK: - Event Handling

    private func setupEventHandlers() {
        events.mouseLocation
            .throttle(for: .milliseconds(50), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] location in
                self?.handleMouseMove(location)
            }
            .store(in: &cancellables)

        events.mouseDown
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.handleMouseDown()
            }
            .store(in: &cancellables)

        GlobalHotkeyManager.shared.hotkeyTriggered
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                self?.handleHotkeyToggle()
            }
            .store(in: &cancellables)

        GlobalHotkeyManager.shared.hideHotkeyTriggered
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                self?.toggleNotchHidden()
            }
            .store(in: &cancellables)

        GlobalHotkeyManager.shared.hideAllHotkeyTriggered
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                self?.toggleWindowHidden()
            }
            .store(in: &cancellables)
    }

    private func toggleWindowHidden() {
        // Mode manuel : le raccourci ne pilote que les ailes (voir AppDelegate) ;
        // l'encoche reste cliquable pour garder l'accès aux réglages.
        if AppSettings.isWingsManualModeActive {
            if isWindowHidden { isWindowHidden = false }
            return
        }
        isWindowHidden.toggle()
    }

    /// Toggle notch-only visibility. Wings remain visible in fullscreen.
    private func toggleNotchHidden() {
        isNotchHidden.toggle()
        if isNotchHidden && status == .opened {
            notchClose()
        }
    }

    private func handleHotkeyToggle() {
        // A show hotkey should always reveal the notch, even if previously force-hidden.
        if isNotchHidden { isNotchHidden = false }
        if isWindowHidden { isWindowHidden = false }
        if status == .opened {
            notchClose()
        } else {
            notchOpen(reason: .hotkey)
        }
    }

    /// Whether we're in chat mode (sticky behavior)
    private var isInChatMode: Bool {
        if case .chat = contentType { return true }
        return false
    }

    /// The chat session we're viewing (persists across close/open)
    private var currentChatSession: SessionState?

    private func handleMouseMove(_ location: CGPoint) {
        let inNotch = geometry.isPointInNotch(location)
        let inOpened = status == .opened && geometry.isPointInOpenedPanel(location, size: openedSize)

        let newHovering = inNotch || inOpened

        // Track whether mouse is over a wing bar (not the notch gap, not below)
        if wingsVisible && status != .opened {
            let wingsTop = screenRect.maxY
            let wingsBottom = wingsTop - deviceNotchRect.height
            let notchLeft = screenRect.midX - deviceNotchRect.width / 2 - 16
            let notchRight = screenRect.midX + deviceNotchRect.width / 2 + 16
            let inWingsVertical = location.y >= wingsBottom && location.y <= wingsTop
            let inWingsHorizontal = location.x < notchLeft || location.x > notchRight
            // Also include expanded detail panel area — toute la largeur, sous
            // l'encoche comprise (panneau en pleine largeur ou déplacé)
            let inExpandedArea = expandedWingSection != nil
                && location.y >= (wingsBottom - wingsExpandedHeight)
                && location.y < wingsBottom
            let overWings = (inWingsVertical && inWingsHorizontal) || inExpandedArea
            if overWings != isMouseOverWings {
                isMouseOverWings = overWings
            }
        } else if isMouseOverWings {
            isMouseOverWings = false
        }

        // Only update if changed to prevent unnecessary re-renders
        guard newHovering != isHovering else { return }

        isHovering = newHovering

        // Cancel any pending hover timer
        hoverTimer?.cancel()
        hoverTimer = nil

        // Start hover timer to auto-expand after 1 second
        if isHovering && (status == .closed || status == .popping) && AppSettings.autoOpenNotch && !isNotchHidden {
            let workItem = DispatchWorkItem { [weak self] in
                guard let self = self, self.isHovering else { return }
                self.notchOpen(reason: .hover)
            }
            hoverTimer = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: workItem)
        }
    }

    private func handleMouseDown() {
        let location = NSEvent.mouseLocation

        switch status {
        case .opened:
            if geometry.isPointOutsidePanel(location, size: openedSize) {
                notchClose()
                // Re-post the click so it reaches the window/app behind us
                repostClickAt(location)
            } else if geometry.notchScreenRect.contains(location) {
                // Clicking notch while opened - only close if NOT in chat mode
                if !isInChatMode {
                    notchClose()
                }
            }
        case .closed, .popping:
            if geometry.isPointInNotch(location) && !isNotchHidden {
                notchOpen(reason: .click)
            }
            // Collapse expanded wing section when clicking outside wings area
            if expandedWingSection != nil {
                let wingsTop = screenRect.maxY
                let wingsBottom = wingsTop - deviceNotchRect.height - wingsExpandedHeight
                let notchLeft = screenRect.midX - deviceNotchRect.width / 2 - 16
                let notchRight = screenRect.midX + deviceNotchRect.width / 2 + 16
                let inWingsHorizontal = location.x < notchLeft || location.x > notchRight
                let wingsArea = CGRect(
                    x: screenRect.minX,
                    y: wingsBottom,
                    width: screenRect.width,
                    height: wingsTop - wingsBottom
                )
                // Sous les ailes, la colonne de l'encoche fait partie de la zone
                // des panneaux (pleine largeur) ; seule la hauteur des ailes l'exclut.
                let inNotchColumnAtBars = !inWingsHorizontal && location.y >= wingsTop - deviceNotchRect.height
                if !wingsArea.contains(location) || inNotchColumnAtBars {
                    expandedWingSection = nil
                }
            }
        }
    }

    /// Re-posts a mouse click at the given screen location so it reaches windows behind us
    private func repostClickAt(_ location: CGPoint) {
        // Small delay to let the window's ignoresMouseEvents update
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            // Convert to CGEvent coordinate system (screen coordinates with Y from top-left)
            guard let screen = NSScreen.main else { return }
            let screenHeight = screen.frame.height
            let cgPoint = CGPoint(x: location.x, y: screenHeight - location.y)

            // Create and post mouse down event
            if let mouseDown = CGEvent(
                mouseEventSource: nil,
                mouseType: .leftMouseDown,
                mouseCursorPosition: cgPoint,
                mouseButton: .left
            ) {
                mouseDown.post(tap: .cghidEventTap)
            }

            // Create and post mouse up event
            if let mouseUp = CGEvent(
                mouseEventSource: nil,
                mouseType: .leftMouseUp,
                mouseCursorPosition: cgPoint,
                mouseButton: .left
            ) {
                mouseUp.post(tap: .cghidEventTap)
            }
        }
    }

    // MARK: - Actions

    func notchOpen(reason: NotchOpenReason = .unknown) {
        logger.notice("notchOpen reason=\(String(describing: reason), privacy: .public)")
        openReason = reason
        status = .opened

        // Don't restore chat on notification - show instances list instead
        if reason == .notification {
            currentChatSession = nil
            return
        }

        // Restore chat session if we had one open before
        if let chatSession = currentChatSession {
            // Avoid unnecessary updates if already showing this chat
            if case .chat(let current) = contentType, current.sessionId == chatSession.sessionId {
                return
            }
            contentType = .chat(chatSession)
        }
    }

    func notchClose() {
        // Save chat session before closing if in chat mode
        if case .chat(let session) = contentType {
            currentChatSession = session
        }
        status = .closed
        contentType = .instances
    }

    func notchPop() {
        guard status == .closed else { return }
        status = .popping
    }

    func notchUnpop() {
        guard status == .popping else { return }
        status = .closed
    }

    func toggleMenu() {
        contentType = contentType == .menu ? .instances : .menu
    }

    func showChat(for session: SessionState) {
        // Avoid unnecessary updates if already showing this chat
        if case .chat(let current) = contentType, current.sessionId == session.sessionId {
            return
        }
        contentType = .chat(session)
    }

    /// Go back to instances list and clear saved chat state
    func exitChat() {
        currentChatSession = nil
        contentType = .instances
    }

    /// Perform boot animation: expand briefly then collapse
    /// Skipped when auto-open is off: the window is rebuilt on every screen
    /// parameter change (wake, display, Dock…), which replayed this animation.
    func performBootAnimation() {
        guard AppSettings.autoOpenNotch else { return }
        notchOpen(reason: .boot)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self = self, self.openReason == .boot else { return }
            self.notchClose()
        }
    }
}
