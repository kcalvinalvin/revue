import RevueCore
import SwiftUI
import UIKit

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
                    isWide: isWide,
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
    let isWide: Bool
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
        view.isWide = isWide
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
    var isWide: Bool = true
    var sidebarWidth: CGFloat = 280
    var allowsEdgeOpen: Bool = true

    var onCloseDragChanged: (@MainActor (CGFloat) -> Void)?
    var onCloseDragEnded: (@MainActor (CGFloat, CGFloat) -> Void)?
    var onCloseDragCancelled: (@MainActor () -> Void)?
    var onEdgeOpen: (@MainActor () -> Void)?

    private weak var attachedHostView: UIView?
    private var isTrackingCloseDrag: Bool = false
    private var gestureDelegate: SidebarSwipeGestureDelegate?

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
        if let host = attachedHostView {
            host.removeGestureRecognizer(closePanGesture)
            host.removeGestureRecognizer(edgeOpenGesture)
        }
        attachedHostView = nil
        syncEnabledState()
    }

    func syncEnabledState() {
        let hasHost = (attachedHostView != nil)
        closePanGesture.isEnabled = hasHost && isTabActive && isSidebarVisible
        edgeOpenGesture.isEnabled = hasHost && isTabActive && !isSidebarVisible && allowsEdgeOpen
    }

    fileprivate var hostView: UIView? {
        attachedHostView
    }

    fileprivate var activeCloseRect: CGRect {
        if isWide {
            let hitWidth = min(bounds.width, safeAreaInsets.left + sidebarWidth)
            return CGRect(x: 0, y: 0, width: max(0, hitWidth), height: bounds.height)
        }
        return bounds
    }

    fileprivate func isHorizontallyScrollable(_ scrollView: UIScrollView) -> Bool {
        guard scrollView.isScrollEnabled else { return false }
        return scrollView.alwaysBounceHorizontal || scrollView.contentSize.width > scrollView.bounds.width + 1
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
            if let scrollView = view as? UIScrollView, isHorizontallyScrollable(scrollView) {
                return true
            }
            cursor = view.superview
        }
        return false
    }

    private func findHostView() -> UIView? {
        var cursor = superview
        while let view = cursor {
            if view.next is UIViewController {
                return view
            }
            cursor = view.superview
        }
        return superview
    }

    @objc private func handleClosePan(_ gr: UIPanGestureRecognizer) {
        guard let host = attachedHostView else { return }
        let translation = gr.translation(in: host)
        let velocity = gr.velocity(in: host)

        switch gr.state {
        case .began:
            isTrackingCloseDrag = true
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
            guard isTrackingCloseDrag else { return }
            isTrackingCloseDrag = false
            onCloseDragEnded?(translation.x, velocity.x)

        case .cancelled, .failed:
            guard isTrackingCloseDrag else { return }
            isTrackingCloseDrag = false
            onCloseDragCancelled?()

        default:
            break
        }
    }

    @objc private func handleEdgeOpen(_ gr: UIScreenEdgePanGestureRecognizer) {
        guard gr.state == .began,
              isTabActive,
              !isSidebarVisible,
              allowsEdgeOpen else {
            return
        }
        onEdgeOpen?()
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
              anchor.window != nil,
              anchor.bounds.width > 1,
              anchor.bounds.height > 1 else {
            return false
        }
        if gestureRecognizer === anchor.closePanGesture {
            guard anchor.isSidebarVisible else { return false }
            let pt = touch.location(in: anchor)
            guard anchor.activeCloseRect.contains(pt) else { return false }
            return !anchor.shouldYieldTouchToInteractiveSubview(touch.view)
        }
        if gestureRecognizer === anchor.edgeOpenGesture {
            guard !anchor.isSidebarVisible, anchor.allowsEdgeOpen else { return false }
            let edgeZone = max(44, anchor.safeAreaInsets.left + 44)
            return touch.location(in: anchor).x <= edgeZone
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
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard let anchor = anchorView,
              anchor.isTabActive,
              gestureRecognizer.isEnabled else {
            return false
        }
        if gestureRecognizer === anchor.closePanGesture {
            guard anchor.isSidebarVisible,
                  anchor.window != nil,
                  let scrollView = otherGestureRecognizer.view as? UIScrollView,
                  scrollView.window === anchor.window,
                  otherGestureRecognizer === scrollView.panGestureRecognizer,
                  !anchor.isHorizontallyScrollable(scrollView) else {
                return false
            }
            let scrollFrame = scrollView.convert(scrollView.bounds, to: anchor)
            if anchor.isWide {
                let trailingEdge = anchor.safeAreaInsets.left + anchor.sidebarWidth
                return scrollFrame.minX < trailingEdge - 1 && anchor.activeCloseRect.intersects(scrollFrame)
            }
            return anchor.activeCloseRect.intersects(scrollFrame)
        }
        if gestureRecognizer === anchor.edgeOpenGesture {
            guard !anchor.isSidebarVisible,
                  anchor.allowsEdgeOpen,
                  anchor.window != nil,
                  let scrollView = otherGestureRecognizer.view as? UIScrollView,
                  scrollView.window === anchor.window,
                  otherGestureRecognizer === scrollView.panGestureRecognizer else {
                return false
            }
            return true
        }
        return false
    }
}
