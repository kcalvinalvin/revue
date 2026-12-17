import RevueCore
import SwiftUI
import UIKit

/// Shared identifier for nested overlay close-pan recognizers (such as
/// `ReviewShellViewController`'s slide-over Navigator drawer) that should take
/// precedence over the outer split sidebar's close pan when open.
enum SidebarSwipeGestureNames {
    static let overlayClosePan = "revue.overlayClosePan"
}

/// Shared T3-Code responsive split-pane container used across Reviews, Files, and Threads.
/// Supports interactive left-swipe to close the sidebar (in both wide split-pane and
/// compact overlay drawer modes) and left-edge swipe to open when the sidebar is hidden.
@MainActor
struct T3SplitSidebarShell<Sidebar: View, Detail: View>: View {
    @Binding var isSidebarVisible: Bool
    let isTabActive: Bool
    let allowsEdgeOpen: Bool
    var onSidebarClosed: (@MainActor () -> Void)? = nil
    let sidebar: @MainActor (Bool) -> Sidebar
    let detail: Detail

    @State private var interactiveDragOffset: CGFloat = 0
    @State private var dragResetGeneration: UInt64 = 0

    init(
        isSidebarVisible: Binding<Bool>,
        isTabActive: Bool,
        allowsEdgeOpen: Bool = true,
        onSidebarClosed: (@MainActor () -> Void)? = nil,
        @ViewBuilder sidebar: @escaping @MainActor (_ collapseAfterSelect: Bool) -> Sidebar,
        @ViewBuilder detail: @MainActor () -> Detail
    ) {
        _isSidebarVisible = isSidebarVisible
        self.isTabActive = isTabActive
        self.allowsEdgeOpen = allowsEdgeOpen
        self.onSidebarClosed = onSidebarClosed
        self.sidebar = sidebar
        self.detail = detail()
    }

    var body: some View {
        GeometryReader { geo in
            let isWide = geo.size.width >= T3SplitLayout.wideThreshold
            let sidebarWidth = isWide
                ? T3SplitLayout.sidebarWidth(for: geo.size.width)
                : T3SplitLayout.compactDrawerWidth(for: geo.size.width)

            ZStack(alignment: .leading) {
                if isWide {
                    HStack(spacing: 0) {
                        if isSidebarVisible {
                            sidebar(false)
                                .frame(width: sidebarWidth)
                                .overlay(alignment: .trailing) {
                                    Rectangle()
                                        .fill(T3QueuePalette.hairline)
                                        .frame(width: 1)
                                        .ignoresSafeArea()
                                }
                                .offset(x: interactiveDragOffset)
                                .zIndex(1)
                                .transition(.move(edge: .leading))
                        }

                        detail
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .zIndex(0)
                    }
                } else {
                    ZStack(alignment: .leading) {
                        detail
                            .frame(maxWidth: .infinity, maxHeight: .infinity)

                        if isSidebarVisible {
                            let progress = SidebarSwipePhysics.dismissProgress(
                                dragOffset: Double(interactiveDragOffset),
                                sidebarWidth: Double(sidebarWidth)
                            )
                            Color.black.opacity(0.55 * (1.0 - progress))
                                .ignoresSafeArea()
                                .onTapGesture {
                                    closeSidebar()
                                }

                            sidebar(true)
                                .frame(width: sidebarWidth)
                                .overlay(alignment: .trailing) {
                                    Rectangle()
                                        .fill(T3QueuePalette.hairline)
                                        .frame(width: 1)
                                        .ignoresSafeArea()
                                }
                                .offset(x: interactiveDragOffset)
                                .transition(.move(edge: .leading))
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                SidebarSwipeGestureBridge(
                    isTabActive: isTabActive,
                    isSidebarVisible: isSidebarVisible,
                    sidebarWidth: sidebarWidth,
                    allowsEdgeOpen: allowsEdgeOpen,
                    onCloseDragChanged: { offset in
                        dragResetGeneration &+= 1
                        interactiveDragOffset = offset
                    },
                    onCloseDragEnded: { translationX, velocityX in
                        handleCloseDragEnded(
                            translationX: translationX,
                            velocityX: velocityX,
                            sidebarWidth: sidebarWidth
                        )
                    },
                    onCloseDragCancelled: {
                        snapSidebarBackOpen()
                    },
                    onEdgeOpen: {
                        openSidebar()
                    }
                )
                .ignoresSafeArea()
            )
            .animation(.easeInOut(duration: 0.2), value: isSidebarVisible)
        }
        .background(T3QueuePalette.canvasBackground.ignoresSafeArea())
        .onChange(of: isSidebarVisible) { _, visible in
            if visible {
                dragResetGeneration &+= 1
                if interactiveDragOffset != 0 {
                    withAnimation(.easeOut(duration: 0.2)) {
                        interactiveDragOffset = 0
                    }
                }
            } else {
                onSidebarClosed?()
            }
        }
        .onChange(of: isTabActive) { _, active in
            if !active && interactiveDragOffset != 0 {
                dragResetGeneration &+= 1
                interactiveDragOffset = 0
            }
        }
    }

    private func handleCloseDragEnded(
        translationX: CGFloat,
        velocityX: CGFloat,
        sidebarWidth: CGFloat
    ) {
        let shouldClose = SidebarSwipePhysics.shouldCommitClose(
            translationX: Double(translationX),
            velocityX: Double(velocityX),
            sidebarWidth: Double(sidebarWidth)
        )
        if shouldClose {
            closeSidebarFromSwipe()
        } else {
            snapSidebarBackOpen()
        }
    }

    private func closeSidebarFromSwipe() {
        let gen = dragResetGeneration &+ 1
        dragResetGeneration = gen
        withAnimation(.easeOut(duration: 0.18)) {
            isSidebarVisible = false
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 240_000_000)
            if dragResetGeneration == gen && !isSidebarVisible {
                interactiveDragOffset = 0
            }
        }
    }

    private func closeSidebar() {
        dragResetGeneration &+= 1
        withAnimation(.easeInOut(duration: 0.2)) {
            interactiveDragOffset = 0
            isSidebarVisible = false
        }
    }

    private func openSidebar() {
        dragResetGeneration &+= 1
        withAnimation(.easeInOut(duration: 0.2)) {
            interactiveDragOffset = 0
            isSidebarVisible = true
        }
    }

    private func snapSidebarBackOpen() {
        dragResetGeneration &+= 1
        withAnimation(.spring(response: 0.24, dampingFraction: 0.88)) {
            interactiveDragOffset = 0
        }
    }
}

// MARK: - UIKit Pan & Edge-Pan Bridge

@MainActor
private struct SidebarSwipeGestureBridge: UIViewRepresentable {
    let isTabActive: Bool
    let isSidebarVisible: Bool
    let sidebarWidth: CGFloat
    let allowsEdgeOpen: Bool
    let onCloseDragChanged: @MainActor (CGFloat) -> Void
    let onCloseDragEnded: @MainActor (CGFloat, CGFloat) -> Void
    let onCloseDragCancelled: @MainActor () -> Void
    let onEdgeOpen: @MainActor () -> Void

    func makeUIView(context: Context) -> SidebarSwipeAnchorView {
        let view = SidebarSwipeAnchorView(frame: .zero)
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        sync(view)
        return view
    }

    func updateUIView(_ uiView: SidebarSwipeAnchorView, context: Context) {
        sync(uiView)
    }

    static func dismantleUIView(_ uiView: SidebarSwipeAnchorView, coordinator: ()) {
        uiView.detachGestures()
    }

    private func sync(_ view: SidebarSwipeAnchorView) {
        view.isTabActive = isTabActive
        view.isSidebarVisible = isSidebarVisible
        view.sidebarWidth = sidebarWidth
        view.allowsEdgeOpen = allowsEdgeOpen
        view.onCloseDragChanged = onCloseDragChanged
        view.onCloseDragEnded = onCloseDragEnded
        view.onCloseDragCancelled = onCloseDragCancelled
        view.onEdgeOpen = onEdgeOpen
        view.attachGesturesIfNeeded()
        view.syncEnabledState()
    }
}

@MainActor
private final class SidebarSwipeAnchorView: UIView {
    var isTabActive: Bool = false
    var isSidebarVisible: Bool = false
    var sidebarWidth: CGFloat = 280
    var allowsEdgeOpen: Bool = true

    var onCloseDragChanged: (@MainActor (CGFloat) -> Void)?
    var onCloseDragEnded: (@MainActor (CGFloat, CGFloat) -> Void)?
    var onCloseDragCancelled: (@MainActor () -> Void)?
    var onEdgeOpen: (@MainActor () -> Void)?

    private weak var attachedHostView: UIView?
    private var isTrackingCloseDrag: Bool = false
    private var gestureDelegate: SidebarSwipeGestureDelegate?
    fileprivate weak var lastClosePanTouchView: UIView?
    fileprivate weak var lastEdgeOpenTouchView: UIView?
    fileprivate var closePanStartX: CGFloat?

    fileprivate let closePanGesture: UIPanGestureRecognizer
    fileprivate let edgeOpenGesture: UIScreenEdgePanGestureRecognizer

    override init(frame: CGRect) {
        closePanGesture = UIPanGestureRecognizer()
        edgeOpenGesture = UIScreenEdgePanGestureRecognizer()
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false

        let delegate = SidebarSwipeGestureDelegate(anchorView: self)
        gestureDelegate = delegate

        closePanGesture.addTarget(self, action: #selector(handleClosePan(_:)))
        closePanGesture.maximumNumberOfTouches = 1
        closePanGesture.cancelsTouchesInView = true
        closePanGesture.delaysTouchesBegan = false
        closePanGesture.delegate = delegate
        closePanGesture.isEnabled = false

        edgeOpenGesture.addTarget(self, action: #selector(handleEdgeOpen(_:)))
        edgeOpenGesture.edges = .left
        edgeOpenGesture.cancelsTouchesInView = true
        edgeOpenGesture.delaysTouchesBegan = false
        edgeOpenGesture.delegate = delegate
        edgeOpenGesture.isEnabled = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        attachGesturesIfNeeded()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            detachGestures()
        } else {
            attachGesturesIfNeeded()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if attachedHostView == nil, window != nil {
            attachGesturesIfNeeded()
        }
    }

    func attachGesturesIfNeeded() {
        guard window != nil else { return }
        guard let targetHost = findHostView() else { return }
        if attachedHostView === targetHost {
            syncEnabledState()
            return
        }
        detachGestures()
        targetHost.addGestureRecognizer(closePanGesture)
        targetHost.addGestureRecognizer(edgeOpenGesture)
        attachedHostView = targetHost
        syncEnabledState()
    }

    func detachGestures() {
        isTrackingCloseDrag = false
        lastClosePanTouchView = nil
        lastEdgeOpenTouchView = nil
        closePanStartX = nil
        if let host = attachedHostView {
            host.removeGestureRecognizer(closePanGesture)
            host.removeGestureRecognizer(edgeOpenGesture)
        }
        attachedHostView = nil
        syncEnabledState()
    }

    func syncEnabledState() {
        let hasHost = (attachedHostView != nil)
        let shouldEnableClose = hasHost && isTabActive && isSidebarVisible
        if closePanGesture.isEnabled != shouldEnableClose {
            closePanGesture.isEnabled = shouldEnableClose
        }
        let shouldEnableEdgeOpen = hasHost && isTabActive && !isSidebarVisible && allowsEdgeOpen
        if edgeOpenGesture.isEnabled != shouldEnableEdgeOpen {
            edgeOpenGesture.isEnabled = shouldEnableEdgeOpen
        }
    }

    fileprivate var hostView: UIView? {
        attachedHostView
    }

    fileprivate func hasActiveModalPresentation() -> Bool {
        var responder: UIResponder? = attachedHostView?.next
        while let current = responder {
            if let vc = current as? UIViewController,
               let presented = vc.presentedViewController,
               !presented.isBeingDismissed {
                return true
            }
            responder = current.next
        }
        if let rootVC = window?.rootViewController, Self.hasPresentedModal(in: rootVC) {
            return true
        }
        return false
    }

    private static func hasPresentedModal(in vc: UIViewController) -> Bool {
        if let presented = vc.presentedViewController, !presented.isBeingDismissed {
            return true
        }
        for child in vc.children {
            if hasPresentedModal(in: child) {
                return true
            }
        }
        return false
    }

    private static func isRepresentableWrapper(_ view: UIView) -> Bool {
        let name = String(describing: type(of: view))
        return name.contains("PlatformViewHost") || name.contains("ViewRepresentable")
    }

    fileprivate func isHorizontallyScrollable(_ scrollView: UIScrollView) -> Bool {
        guard scrollView.isScrollEnabled else { return false }
        if scrollView.alwaysBounceHorizontal {
            return true
        }
        let visibleWidth = scrollView.bounds.width
            - scrollView.adjustedContentInset.left
            - scrollView.adjustedContentInset.right
        return visibleWidth > 0 && scrollView.contentSize.width > visibleWidth + 4
    }

    fileprivate func shouldYieldTouchToInteractiveSubview(_ startView: UIView?) -> Bool {
        var cursor = startView
        while let view = cursor, view !== attachedHostView {
            if view is UISlider || view is UISwitch || view is UISegmentedControl {
                return true
            }
            if (view is UITextField || view is UITextView) && view.isFirstResponder {
                return true
            }
            if let textView = view as? UITextView, textView.selectedRange.length > 0 {
                return true
            }
            if let scrollView = view as? UIScrollView, isHorizontallyScrollable(scrollView) {
                return true
            }
            cursor = view.superview
        }
        return false
    }

    private func cancelCompetingNonPanGestures(
        startingFrom startView: UIView?,
        upTo rootView: UIView,
        excluding activeRecognizer: UIGestureRecognizer
    ) {
        var visited = Set<ObjectIdentifier>()
        var cursor = startView
        while let view = cursor {
            cancelNonPanGestures(on: view, excluding: activeRecognizer, visited: &visited)
            if view === rootView {
                break
            }
            cursor = view.superview
        }
        cancelNonPanGestures(on: rootView, excluding: activeRecognizer, visited: &visited)
    }

    private func cancelNonPanGestures(
        on view: UIView,
        excluding activeRecognizer: UIGestureRecognizer,
        visited: inout Set<ObjectIdentifier>
    ) {
        guard let recognizers = view.gestureRecognizers else { return }
        for recognizer in recognizers {
            let id = ObjectIdentifier(recognizer)
            guard visited.insert(id).inserted else { continue }
            guard recognizer !== activeRecognizer, recognizer.isEnabled else { continue }
            // Mirror `shouldRecognizeSimultaneouslyWith`: standard UIKit gestures are already
            // failed by UIKit's exclusivity/failure rules, so only cancel simultaneous
            // non-standard recognizers (like SwiftUI's UIKitGestureRecognizer) and instant
            // touch-down press recognizers to prevent stray taps on finger-up.
            guard !(recognizer is UIPanGestureRecognizer),
                  !(recognizer is UITapGestureRecognizer),
                  !(recognizer is UISwipeGestureRecognizer),
                  !(recognizer is UIPinchGestureRecognizer),
                  !(recognizer is UIRotationGestureRecognizer),
                  !(recognizer is UIHoverGestureRecognizer) else {
                continue
            }
            if let longPress = recognizer as? UILongPressGestureRecognizer,
               longPress.minimumPressDuration > 0.05 {
                continue
            }
            let isParticipating = recognizer.numberOfTouches > 0
                || recognizer.state == .began
                || recognizer.state == .changed
            if isParticipating {
                recognizer.isEnabled = false
                recognizer.isEnabled = true
            }
        }
    }

    private func findHostView() -> UIView? {
        var cursor = superview
        var hostingFallback: UIView?
        while let view = cursor {
            if !Self.isRepresentableWrapper(view) {
                if view.next is UIViewController {
                    return view
                }
                if hostingFallback == nil {
                    let className = String(describing: type(of: view))
                    if className.contains("HostingView") {
                        hostingFallback = view
                    }
                }
            }
            cursor = view.superview
        }
        if let rootView = window?.rootViewController?.view,
           rootView !== self,
           !Self.isRepresentableWrapper(rootView),
           isDescendant(of: rootView) {
            return rootView
        }
        if let hostingFallback {
            return hostingFallback
        }
        return nil
    }

    @objc private func handleClosePan(_ gr: UIPanGestureRecognizer) {
        guard let host = attachedHostView else { return }
        var translation = gr.translation(in: host)
        let velocity = gr.velocity(in: host)

        switch gr.state {
        case .began:
            isTrackingCloseDrag = true
            // UIKit resets pan translation to (0, 0) when transitioning from .possible -> .began.
            // Restore the pre-began horizontal travel from touch-down so fast flicks track immediately
            // without losing initial distance.
            if gr.numberOfTouches > 0, let startX = closePanStartX {
                let rawX = gr.location(in: host).x - startX
                if abs(translation.x) < 1 && rawX < 0 {
                    translation.x = rawX
                    gr.setTranslation(translation, in: host)
                }
            }
            cancelCompetingNonPanGestures(
                startingFrom: lastClosePanTouchView,
                upTo: host,
                excluding: gr
            )
            let clamped = CGFloat(
                SidebarSwipePhysics.clampedCloseOffset(
                    translationX: Double(translation.x),
                    sidebarWidth: Double(sidebarWidth)
                )
            )
            onCloseDragChanged?(clamped)

        case .changed:
            guard isTrackingCloseDrag else { return }
            let clamped = CGFloat(
                SidebarSwipePhysics.clampedCloseOffset(
                    translationX: Double(translation.x),
                    sidebarWidth: Double(sidebarWidth)
                )
            )
            onCloseDragChanged?(clamped)

        case .ended:
            let wasTracking = isTrackingCloseDrag
            isTrackingCloseDrag = false
            lastClosePanTouchView = nil
            closePanStartX = nil
            guard wasTracking else { return }
            onCloseDragEnded?(translation.x, velocity.x)

        case .cancelled, .failed:
            let wasTracking = isTrackingCloseDrag
            isTrackingCloseDrag = false
            lastClosePanTouchView = nil
            closePanStartX = nil
            guard wasTracking else { return }
            onCloseDragCancelled?()

        default:
            break
        }
    }

    @objc private func handleEdgeOpen(_ gr: UIScreenEdgePanGestureRecognizer) {
        switch gr.state {
        case .began:
            guard isTabActive,
                  !isSidebarVisible,
                  allowsEdgeOpen else {
                lastEdgeOpenTouchView = nil
                return
            }
            if let host = attachedHostView {
                cancelCompetingNonPanGestures(
                    startingFrom: lastEdgeOpenTouchView,
                    upTo: host,
                    excluding: gr
                )
            }
            lastEdgeOpenTouchView = nil
            onEdgeOpen?()

        case .ended, .cancelled, .failed:
            lastEdgeOpenTouchView = nil

        default:
            break
        }
    }
}

@MainActor
private final class SidebarSwipeGestureDelegate: NSObject, UIGestureRecognizerDelegate {
    private weak var anchorView: SidebarSwipeAnchorView?

    init(anchorView: SidebarSwipeAnchorView) {
        self.anchorView = anchorView
        super.init()
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let anchor = anchorView,
              anchor.isTabActive,
              let hostView = anchor.hostView,
              hostView.window != nil,
              hostView.bounds.width > 1,
              hostView.bounds.height > 1 else {
            return false
        }
        if anchor.hasActiveModalPresentation() {
            return false
        }
        if gestureRecognizer === anchor.closePanGesture {
            guard anchor.isSidebarVisible else { return false }
            let pt = touch.location(in: hostView)
            guard hostView.bounds.contains(pt) else { return false }
            guard !anchor.shouldYieldTouchToInteractiveSubview(touch.view) else {
                return false
            }
            anchor.lastClosePanTouchView = touch.view
            anchor.closePanStartX = pt.x
            return true
        }
        if gestureRecognizer === anchor.edgeOpenGesture {
            guard !anchor.isSidebarVisible, anchor.allowsEdgeOpen else { return false }
            let edgeZone = max(44, hostView.safeAreaInsets.left + 44)
            guard touch.location(in: hostView).x <= edgeZone else { return false }
            anchor.lastEdgeOpenTouchView = touch.view
            return true
        }
        return true
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let anchor = anchorView,
              anchor.isTabActive,
              let hostView = anchor.hostView else {
            return false
        }
        if gestureRecognizer === anchor.closePanGesture {
            guard anchor.isSidebarVisible else { return false }
            let velocity = anchor.closePanGesture.velocity(in: hostView)
            let translation = anchor.closePanGesture.translation(in: hostView)
            return SidebarSwipePhysics.shouldBeginClosePan(
                translationX: Double(translation.x),
                translationY: Double(translation.y),
                velocityX: Double(velocity.x),
                velocityY: Double(velocity.y)
            )
        }
        if gestureRecognizer === anchor.edgeOpenGesture {
            guard !anchor.isSidebarVisible, anchor.allowsEdgeOpen else { return false }
            let velocity = anchor.edgeOpenGesture.velocity(in: hostView)
            let translation = anchor.edgeOpenGesture.translation(in: hostView)
            return SidebarSwipePhysics.shouldBeginEdgeOpenPan(
                translationX: Double(translation.x),
                translationY: Double(translation.y),
                velocityX: Double(velocity.x),
                velocityY: Double(velocity.y)
            )
        }
        return true
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard let anchor = anchorView,
              anchor.isTabActive,
              let hostView = anchor.hostView,
              gestureRecognizer === anchor.closePanGesture,
              anchor.isSidebarVisible,
              otherGestureRecognizer.isEnabled else {
            return false
        }
        // Only yield to explicitly tagged nested overlay close-pan recognizers (such as
        // ReviewShellViewController's Navigator drawer) — never to arbitrary private UIKit
        // UIPanGestureRecognizer subclasses (e.g. UIContextMenuInteraction / UITextInteraction).
        guard otherGestureRecognizer.name == SidebarSwipeGestureNames.overlayClosePan,
              let otherView = otherGestureRecognizer.view,
              otherView !== hostView,
              otherView.isDescendant(of: hostView) else {
            return false
        }
        return true
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard let anchor = anchorView,
              anchor.isTabActive,
              gestureRecognizer.isEnabled,
              let hostView = anchor.hostView,
              let window = hostView.window else {
            return false
        }
        if gestureRecognizer === anchor.closePanGesture {
            guard anchor.isSidebarVisible else { return false }
            if let scrollView = otherGestureRecognizer.view as? UIScrollView,
               scrollView.window === window,
               otherGestureRecognizer === scrollView.panGestureRecognizer {
                return !anchor.isHorizontallyScrollable(scrollView)
            }
            if otherGestureRecognizer is UITapGestureRecognizer,
               let otherView = otherGestureRecognizer.view,
               otherView.window === window,
               otherView.isDescendant(of: hostView) {
                return true
            }
            return false
        }
        if gestureRecognizer === anchor.edgeOpenGesture {
            guard !anchor.isSidebarVisible,
                  anchor.allowsEdgeOpen else {
                return false
            }
            if let scrollView = otherGestureRecognizer.view as? UIScrollView,
               scrollView.window === window,
               otherGestureRecognizer === scrollView.panGestureRecognizer {
                return true
            }
            if otherGestureRecognizer is UITapGestureRecognizer,
               let otherView = otherGestureRecognizer.view,
               otherView.window === window,
               otherView.isDescendant(of: hostView) {
                return true
            }
            return false
        }
        return false
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard let anchor = anchorView,
              anchor.isTabActive,
              gestureRecognizer.isEnabled else {
            return false
        }
        let isTrackedGesture = (gestureRecognizer === anchor.closePanGesture && anchor.isSidebarVisible)
            || (gestureRecognizer === anchor.edgeOpenGesture && !anchor.isSidebarVisible && anchor.allowsEdgeOpen)
        guard isTrackedGesture else { return false }

        // Never run simultaneously with pan, edge-pan, tap, swipe, pinch, or rotation gestures.
        // Scroll pans, taps, and child overlay pans are coordinated via failure requirements above.
        if otherGestureRecognizer is UIPanGestureRecognizer
            || otherGestureRecognizer is UITapGestureRecognizer
            || otherGestureRecognizer is UISwipeGestureRecognizer
            || otherGestureRecognizer is UIPinchGestureRecognizer
            || otherGestureRecognizer is UIRotationGestureRecognizer {
            return false
        }
        // Preserve intentional long presses (e.g., CodeCanvas loupe and row .contextMenu),
        // while allowing instant touch-down/SwiftUI recognizers so SwiftUI.UIKitGestureRecognizer
        // on _UIHostingView never kills our pan on touch-down before pan hysteresis is reached.
        if let longPress = otherGestureRecognizer as? UILongPressGestureRecognizer,
           longPress.minimumPressDuration > 0.05 {
            return false
        }
        return true
    }
}
