import CoreGraphics

/// ENTRANCE-GPU-COST A2 (`no-unseen-work`): a card whose frame in its nearest scroll view starts at or below that scroll
/// view's visible height at the first geometry callback skips its entrance. Pure; pinned by `EntranceFoldTests`.
enum EntranceFold {
    /// `visibleHeight` is `bounds(of: .scrollView)?.height`: nil outside any scroll view. Nil, zero, negative or non-finite
    /// heights and a non-finite `minY` count as "not below" (the entrance plays as before).
    static func startsBelowFold(minY: CGFloat, visibleHeight: CGFloat?) -> Bool {
        guard let visibleHeight, visibleHeight.isFinite, visibleHeight > 0, minY.isFinite else { return false }
        return minY >= visibleHeight
    }
}
