import QuartzCore
import SwiftUI

/// A bottom sheet with medium and large detents that runs edge to edge at
/// both heights. The system sheet floats inset from the screen edges below
/// its large detent and offers no way to turn that off, so this one draws its
/// own panel inside a transparent full-screen cover.
///
/// Like the system sheet, dragging moves it between half height and full
/// screen, scrolling content at half height pulls it up first, pulling down
/// on content that's scrolled to the top brings it back down, and a flick
/// down from half height or a tap on the dimmed backdrop dismisses it.
extension View {
    func edgeSheet<Item: Identifiable, SheetContent: View>(
        item: Binding<Item?>,
        @ViewBuilder content: @escaping (Item) -> SheetContent
    ) -> some View {
        modifier(EdgeSheetPresenter(item: item, sheetContent: content))
    }
}

/// What the sheet shares with its content.
@MainActor @Observable
final class EdgeSheetContext {
    /// 0 at the medium detent, 1 at the large one, following the finger.
    fileprivate(set) var expansion: CGFloat = 0
    /// Content reports whether its scroll view sits at the top, so a pull
    /// down there moves the sheet instead of bouncing the list.
    var isScrolledToTop = true
    fileprivate var dismissAction: () -> Void = {}

    /// Slides the sheet away, then clears the presenting binding.
    func dismiss() { dismissAction() }

    /// How far the sheet has turned from glass to solid, 0...1. It happens
    /// over the last 40% of the pull, so the glass stays clear until the
    /// sheet is nearly full screen.
    nonisolated static func solidity(_ expansion: CGFloat) -> CGFloat {
        min(max((expansion - 0.6) / 0.4, 0), 1)
    }

    var solidity: CGFloat { Self.solidity(expansion) }
}

extension EnvironmentValues {
    @Entry var edgeSheet: EdgeSheetContext?
}

private struct EdgeSheetPresenter<Item: Identifiable, SheetContent: View>: ViewModifier {
    @Binding var item: Item?
    let sheetContent: (Item) -> SheetContent
    /// What the cover shows. It outlives `item` while the panel slides away.
    @State private var shown: Item?

    func body(content: Content) -> some View {
        content
            .fullScreenCover(item: coverBinding) { shownItem in
                EdgeSheetContainer(
                    isPresented: item?.id == shownItem.id,
                    requestDismiss: { item = nil },
                    didDismiss: { setShown(nil) }
                ) {
                    sheetContent(shownItem)
                }
                .presentationBackground(.clear)
            }
            .onChange(of: item?.id, initial: true) {
                if shown == nil, let item { setShown(item) }
            }
    }

    private var coverBinding: Binding<Item?> {
        Binding { shown } set: { newValue in
            shown = newValue
            if newValue == nil { item = nil }
        }
    }

    /// The cover itself appears and disappears instantly; the panel inside
    /// does the animating.
    private func setShown(_ value: Item?) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { shown = value }
    }
}

/// Where the panel's top edge sits, written every frame of a drag or spring.
/// Only the small views that place the panel and dim the backdrop read it,
/// so a frame re-evaluates those and nothing else.
@MainActor @Observable
private final class PanelPosition {
    /// From the top of the screen. Nil until the cover first lays out.
    var top: CGFloat?
}

private struct EdgeSheetContainer<Content: View>: View {
    var isPresented: Bool
    var requestDismiss: () -> Void
    var didDismiss: () -> Void
    @ViewBuilder var content: Content

    private enum Detent { case medium, large }
    private enum DragMode { case panel, content }

    @State private var context = EdgeSheetContext()
    @State private var position = PanelPosition()
    @State private var detent = Detent.medium
    @State private var dragMode: DragMode?
    @State private var dragStartTop: CGFloat = 0
    @State private var isDismissing = false
    /// Settles and slides run frame by frame rather than through a SwiftUI
    /// animation, so content laid out from `expansion` (a list row that grows
    /// with the sheet) resizes each frame just as it does under the finger.
    /// A SwiftUI animation interpolates the content but lets the list jump
    /// its row to the final height, which shows as a jitter.
    @State private var spring = SpringDriver()
    private static var cornerRadius: CGFloat { 38 }

    var body: some View {
        GeometryReader { proxy in
            let height = proxy.size.height + proxy.safeAreaInsets.top + proxy.safeAreaInsets.bottom
            let metrics = Metrics(height: height, safeTop: proxy.safeAreaInsets.top)

            ZStack(alignment: .top) {
                Backdrop(position: position, metrics: metrics) { dismiss(metrics: metrics) }
                PlacedPanel(position: position, metrics: metrics) {
                    panel(metrics: metrics)
                }
            }
            .ignoresSafeArea()
            .onAppear {
                context.dismissAction = { dismiss(metrics: metrics) }
                guard position.top == nil else { return }
                setTop(height, metrics: metrics)
                // Start once the first layout has landed, so its cost
                // doesn't eat the opening frames.
                DispatchQueue.main.async {
                    guard !isDismissing else { return }
                    settle(to: metrics.mediumTop, metrics: metrics)
                }
            }
            .onChange(of: isPresented) {
                if !isPresented { slideAway(metrics: metrics) }
            }
            .onChange(of: proxy.size) {
                // Rotation or a split-view resize: snap to the same detent.
                guard !isDismissing, position.top != nil else { return }
                setTop(detent == .large ? metrics.largeTop : metrics.mediumTop, metrics: metrics)
            }
        }
    }

    private func panel(metrics: Metrics) -> some View {
        content
            .environment(\.edgeSheet, context)
            // At half height the list stays put and drags move the sheet, as
            // with the system sheet. A pull down from the top does the same.
            .scrollDisabled(detent == .medium || dragMode == .panel)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background { SheetBackground(context: context) }
            .overlay(alignment: .top) {
                Capsule()
                    .fill(.secondary.opacity(0.5))
                    .frame(width: 36, height: 5)
                    .padding(.top, 6)
                    .accessibilityHidden(true)
            }
            .clipShape(UnevenRoundedRectangle(topLeadingRadius: Self.cornerRadius,
                                              topTrailingRadius: Self.cornerRadius,
                                              style: .continuous))
            .simultaneousGesture(drag(metrics: metrics))
            .accessibilityAction(.escape) { dismiss(metrics: metrics) }
    }

    private func drag(metrics: Metrics) -> some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .global)
            .onChanged { value in
                if dragMode == nil {
                    spring.stop()
                    let pullingDown = value.translation.height > 0
                    let movesPanel = detent == .medium || (pullingDown && context.isScrolledToTop)
                    dragMode = movesPanel ? .panel : .content
                    dragStartTop = position.top ?? metrics.mediumTop
                }
                guard dragMode == .panel else { return }
                setTop(metrics.rubberBanded(dragStartTop + value.translation.height), metrics: metrics)
            }
            .onEnded { value in
                defer { dragMode = nil }
                guard dragMode == .panel else { return }
                let current = position.top ?? metrics.mediumTop
                let projected = dragStartTop + value.predictedEndTranslation.height
                let dismissLine = metrics.mediumTop + (metrics.height - metrics.mediumTop) * 0.35
                if projected > dismissLine && current > metrics.mediumTop - 20 {
                    dismiss(metrics: metrics, velocity: value.velocity.height)
                    return
                }
                let target: Detent = abs(projected - metrics.largeTop) < abs(projected - metrics.mediumTop)
                    ? .large : .medium
                detent = target
                settle(to: target == .large ? metrics.largeTop : metrics.mediumTop,
                       velocity: value.velocity.height, metrics: metrics)
            }
    }

    private func setTop(_ value: CGFloat, metrics: Metrics) {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            position.top = value
            // Below the medium detent this stays 0; skipping the write keeps
            // the content from re-evaluating on every frame of a slide.
            let expansion = metrics.expansion(top: value)
            if context.expansion != expansion { context.expansion = expansion }
        }
    }

    private func settle(to target: CGFloat, velocity: CGFloat = 0, metrics: Metrics) {
        spring.animate(from: position.top ?? metrics.height, to: target, velocity: velocity,
                       response: 0.38, damping: 0.88) { value in
            setTop(value, metrics: metrics)
        }
    }

    /// Slides the panel away first and clears the presenting binding only
    /// once it's off screen. Clearing it re-renders the feed behind, which
    /// would otherwise land on the first frames of the slide.
    private func dismiss(metrics: Metrics, velocity: CGFloat = 0) {
        slideAway(metrics: metrics, velocity: velocity, clearsBinding: true)
    }

    /// Also runs when the binding was cleared from outside, which reports
    /// back through `isPresented`.
    private func slideAway(metrics: Metrics, velocity: CGFloat = 0, clearsBinding: Bool = false) {
        guard !isDismissing else { return }
        isDismissing = true
        spring.animate(from: position.top ?? metrics.height, to: metrics.height, velocity: max(velocity, 0),
                       response: 0.32, damping: 1) { value in
            setTop(value, metrics: metrics)
        } completion: {
            if clearsBinding { requestDismiss() }
            didDismiss()
        }
    }

    fileprivate struct Metrics {
        let height: CGFloat
        let safeTop: CGFloat

        /// Where the system's large sheet sits, just under the status bar.
        var largeTop: CGFloat { safeTop + 10 }
        var mediumTop: CGFloat { (height / 2).rounded() }

        func expansion(top: CGFloat) -> CGFloat {
            let travel = mediumTop - largeTop
            guard travel > 0 else { return 0 }
            return min(max((mediumTop - top) / travel, 0), 1)
        }

        /// Past the large detent the panel resists, as the system sheet does.
        func rubberBanded(_ top: CGFloat) -> CGFloat {
            guard top < largeTop else { return top }
            let overshoot = largeTop - top
            return largeTop - overshoot / (1 + overshoot / 60) * 0.5
        }
    }

    /// Places the panel. Above the medium detent it grows with the drag.
    /// Below it the panel keeps its medium height and slides, so opening and
    /// closing move one laid-out view instead of re-laying the list out on
    /// every frame.
    private struct PlacedPanel<Panel: View>: View {
        let position: PanelPosition
        let metrics: Metrics
        @ViewBuilder var panel: Panel

        var body: some View {
            let top = position.top ?? metrics.height
            panel
                .frame(height: max(metrics.height - min(top, metrics.mediumTop), 0), alignment: .top)
                .offset(y: top)
        }
    }

    /// The dim behind the panel. It fades in as the panel rises to half
    /// height and darkens a little more toward full screen.
    private struct Backdrop: View {
        let position: PanelPosition
        let metrics: Metrics
        var onTap: () -> Void

        var body: some View {
            let top = position.top ?? metrics.height
            let shown = 1 - min(max((top - metrics.mediumTop) / (metrics.height - metrics.mediumTop), 0), 1)
            Color.black
                .opacity(Double(shown) * (0.2 + 0.15 * metrics.expansion(top: top)))
                .contentShape(.rect)
                .onTapGesture(perform: onTap)
                .accessibilityHidden(true)
        }
    }
}

/// Liquid Glass below full screen, like the system sheet, turning into the
/// solid grouped background (pitch black in dark mode) over the last part of
/// the pull. Once fully black the glass is
/// dropped so it isn't rendered under an opaque layer.
private struct SheetBackground: View {
    let context: EdgeSheetContext

    var body: some View {
        let solid = EdgeSheetContext.solidity(context.expansion)
        ZStack {
            if solid < 1 {
                if #available(iOS 26.0, *) {
                    Color.clear.glassEffect(.regular, in: .rect)
                } else {
                    Rectangle().fill(.regularMaterial)
                }
            }
            Color(.systemGroupedBackground).opacity(solid)
        }
    }
}

/// A spring run on the display link, handing each frame's value to a closure.
@MainActor
private final class SpringDriver: NSObject {
    private var link: CADisplayLink?
    private var position: CGFloat = 0
    private var velocity: CGFloat = 0
    private var target: CGFloat = 0
    private var stiffness: CGFloat = 0
    private var friction: CGFloat = 0
    private var lastTimestamp: CFTimeInterval?
    private var onFrame: ((CGFloat) -> Void)?
    private var completion: (() -> Void)?

    /// `response` and `damping` match SwiftUI's `spring(response:dampingFraction:)`.
    func animate(from start: CGFloat, to end: CGFloat, velocity initialVelocity: CGFloat,
                 response: CGFloat, damping: CGFloat,
                 onFrame: @escaping (CGFloat) -> Void, completion: (() -> Void)? = nil) {
        stop()
        position = start
        velocity = initialVelocity
        target = end
        stiffness = pow(2 * .pi / response, 2)
        friction = 4 * .pi * damping / response
        self.onFrame = onFrame
        self.completion = completion
        lastTimestamp = nil
        let link = CADisplayLink(target: self, selector: #selector(step(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    /// Stops where it is, without calling the completion. A drag that grabs
    /// the sheet mid-settle takes over from here.
    func stop() {
        link?.invalidate()
        link = nil
        onFrame = nil
        completion = nil
    }

    @objc private func step(_ link: CADisplayLink) {
        let now = link.targetTimestamp
        let elapsed = min(now - (lastTimestamp ?? link.timestamp), 1.0 / 30)
        lastTimestamp = now
        // Small fixed steps keep the integration stable at any frame rate.
        let substeps = max(Int((elapsed * 480).rounded(.up)), 1)
        let dt = CGFloat(elapsed) / CGFloat(substeps)
        for _ in 0..<substeps {
            let acceleration = -stiffness * (position - target) - friction * velocity
            velocity += acceleration * dt
            position += velocity * dt
        }
        if abs(position - target) < 0.5 && abs(velocity) < 20 {
            let onFrame = onFrame, completion = completion
            stop()
            onFrame?(target)
            completion?()
        } else {
            onFrame?(position)
        }
    }
}
