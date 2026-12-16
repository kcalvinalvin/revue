import Foundation

/// Pure geometry and velocity rules for interactive sidebar/drawer swipe-to-close
/// and left-edge swipe-to-open gestures.
public enum SidebarSwipePhysics: Sendable {
    /// Minimum horizontal-to-vertical dominance ratio to lock onto a horizontal
    /// close swipe instead of letting a vertical list scroll proceed (~43.6° max angle).
    public static let closeHorizontalDominanceRatio: Double = 1.05

    /// Minimum horizontal-to-vertical dominance ratio to accept a left-edge open swipe.
    public static let edgeOpenHorizontalDominanceRatio: Double = 1.0

    /// Minimum cumulative translation magnitude (pt) above which cumulative displacement
    /// is preferred over instantaneous velocity when judging initial pan direction.
    /// Avoids 1-frame digitizer velocity jitter falsely rejecting steady horizontal drags.
    public static let directionTranslationMinDistancePt: Double = 6.0

    /// Velocity magnitude (pt/s) above which instantaneous velocity is used when
    /// cumulative translation is still below `directionTranslationMinDistancePt`.
    public static let directionVelocityMinSpeedPtPerSec: Double = 20.0

    /// Fraction of sidebar width that commits a close on slow drags without flick velocity.
    public static let closeDistanceFraction: Double = 0.28

    /// Lower and upper bounds (pt) for the distance threshold to close a sidebar.
    public static let minCloseDistancePt: Double = 56.0
    public static let maxCloseDistancePt: Double = 96.0

    /// Leftward flick velocity (pt/s) that immediately commits a close once the drag has
    /// moved at least `minFlickTravelPt` to the left.
    public static let closeFlickVelocityPtPerSec: Double = -360.0
    public static let minFlickTravelPt: Double = 20.0

    /// Rightward reversal velocity (pt/s) that cancels a close and snaps the sidebar back open.
    public static let cancelReversalVelocityPtPerSec: Double = 240.0

    /// Deceleration projection window (seconds) used for medium-speed swipes.
    public static let projectionSeconds: Double = 0.16

    /// Determines whether an initial pan motion should lock in as a leftward sidebar-close drag.
    public static func shouldBeginClosePan(
        translationX: Double,
        translationY: Double,
        velocityX: Double,
        velocityY: Double
    ) -> Bool {
        let travel = hypot(translationX, translationY)
        let speed = hypot(velocityX, velocityY)
        let dx: Double
        let dy: Double
        if travel >= directionTranslationMinDistancePt {
            dx = translationX
            dy = translationY
        } else if speed >= directionVelocityMinSpeedPtPerSec {
            dx = velocityX
            dy = velocityY
        } else {
            dx = translationX
            dy = translationY
        }
        guard dx < 0 else { return false }
        return abs(dx) > abs(dy) * closeHorizontalDominanceRatio
    }

    /// Determines whether an initial left-edge screen pan should open a closed sidebar.
    /// When UIKit queries `gestureRecognizerShouldBegin` before movement accumulates,
    /// near-zero deltas are allowed because `UIScreenEdgePanGestureRecognizer` already
    /// constrains recognition to the physical left edge.
    public static func shouldBeginEdgeOpenPan(
        translationX: Double,
        translationY: Double,
        velocityX: Double,
        velocityY: Double
    ) -> Bool {
        let travel = hypot(translationX, translationY)
        let speed = hypot(velocityX, velocityY)
        let dx: Double
        let dy: Double
        if travel >= directionTranslationMinDistancePt {
            dx = translationX
            dy = translationY
        } else if speed >= directionVelocityMinSpeedPtPerSec {
            dx = velocityX
            dy = velocityY
        } else {
            dx = translationX
            dy = translationY
        }
        if hypot(dx, dy) < 1.0 {
            return true
        }
        guard dx > 0 else { return false }
        return abs(dx) >= abs(dy) * edgeOpenHorizontalDominanceRatio
    }

    /// Clamps a close-drag translation to `[-sidebarWidth, 0]`.
    public static func clampedCloseOffset(
        translationX: Double,
        sidebarWidth: Double
    ) -> Double {
        let width = max(0, sidebarWidth)
        return min(0, max(-width, translationX))
    }

    /// Returns normalized dismiss progress in `[0, 1]` for a negative close-drag offset.
    public static func dismissProgress(
        dragOffset: Double,
        sidebarWidth: Double
    ) -> Double {
        guard sidebarWidth > 0 else { return 0 }
        return min(1, max(0, -dragOffset / sidebarWidth))
    }

    /// Distance threshold (positive pt) needed to commit closing a sidebar of the given width.
    public static func closeDistanceThreshold(forSidebarWidth sidebarWidth: Double) -> Double {
        let raw = max(0, sidebarWidth) * closeDistanceFraction
        return min(maxCloseDistancePt, max(minCloseDistancePt, raw))
    }

    /// Decides on finger release whether the sidebar should close (`true`) or snap back open (`false`).
    public static func shouldCommitClose(
        translationX: Double,
        velocityX: Double,
        sidebarWidth: Double
    ) -> Bool {
        // Explicit rightward reversal flick cancels closing even after dragging partway left.
        if velocityX > cancelReversalVelocityPtPerSec {
            return false
        }
        // Brisk leftward flick commits close once the user has moved clearly leftward.
        if velocityX <= closeFlickVelocityPtPerSec && translationX <= -minFlickTravelPt {
            return true
        }
        let threshold = closeDistanceThreshold(forSidebarWidth: sidebarWidth)
        // Deliberate slow drag past distance threshold commits close.
        if translationX <= -threshold {
            return true
        }
        // Medium-speed swipe whose projected resting offset crosses the threshold commits close.
        if translationX <= -minFlickTravelPt && velocityX < 0 {
            let projected = translationX + velocityX * projectionSeconds
            if projected <= -threshold {
                return true
            }
        }
        return false
    }
}
