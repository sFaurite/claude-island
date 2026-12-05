//
//  PanelResizeHandles.swift
//  ClaudeIsland
//
//  Poignées de redimensionnement en largeur des panneaux étendus des ailes
//  (pulsation, heatmap) : une sur chaque bord. Tirer une poignée vers
//  l'extérieur élargit, vers l'intérieur rétrécit ; double-clic : largeur par
//  défaut. Pendant le glisser, la largeur provisoire passe par `dragWidth` (le
//  panneau se met en page avec) ; elle n'est mémorisée qu'au relâchement.
//

import AppKit
import SwiftUI

struct PanelResizeHandles: ViewModifier {
    /// Largeur mémorisée du panneau
    let width: CGFloat
    let minWidth: CGFloat
    /// Place disponible sous l'aile
    let maxWidth: CGFloat
    /// Largeur provisoire pendant le glisser (nil sinon)
    @Binding var dragWidth: CGFloat?
    /// Fin du redimensionnement : largeur à mémoriser
    let onResize: (CGFloat) -> Void
    /// Double-clic : retour à la largeur par défaut
    let onReset: () -> Void
    /// Sans poignées (panneau en pleine largeur)
    var enabled: Bool = true
    /// Pendant le glisser : largeur provisoire et poignée tirée (gauche = true) ;
    /// nil à la fin. Sert à garder fixe le bord opposé d'un panneau ancré.
    var onLiveResize: ((CGFloat?, Bool) -> Void)? = nil

    @State private var dragStart: CGFloat?

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content
                .overlay(alignment: .leading) { handle(leading: true) }
                .overlay(alignment: .trailing) { handle(leading: false) }
        } else {
            content
        }
    }

    private func handle(leading: Bool) -> some View {
        ZStack {
            Color.clear.frame(width: 10)
            Capsule()
                .fill(.white.opacity(dragWidth != nil ? 0.5 : 0.22))
                .frame(width: 3, height: 34)
        }
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
        }
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { value in
                    let start = dragStart ?? width
                    dragStart = start
                    let delta = leading ? -value.translation.width : value.translation.width
                    dragWidth = clamp(start + delta)
                    onLiveResize?(dragWidth, leading)
                }
                .onEnded { _ in
                    if let w = dragWidth { onResize(w) }
                    dragWidth = nil
                    dragStart = nil
                    onLiveResize?(nil, leading)
                }
        )
        .simultaneousGesture(TapGesture(count: 2).onEnded { onReset() })
        .help("Glisser pour redimensionner · double-clic : largeur par défaut")
    }

    private func clamp(_ w: CGFloat) -> CGFloat {
        min(max(minWidth, w), max(minWidth, maxWidth)).rounded()
    }
}

extension View {
    func panelResizeHandles(width: CGFloat, minWidth: CGFloat, maxWidth: CGFloat,
                            dragWidth: Binding<CGFloat?>,
                            onResize: @escaping (CGFloat) -> Void,
                            onReset: @escaping () -> Void, enabled: Bool = true,
                            onLiveResize: ((CGFloat?, Bool) -> Void)? = nil) -> some View {
        modifier(PanelResizeHandles(width: width, minWidth: minWidth, maxWidth: maxWidth,
                                    dragWidth: dragWidth, onResize: onResize, onReset: onReset,
                                    enabled: enabled, onLiveResize: onLiveResize))
    }
}
