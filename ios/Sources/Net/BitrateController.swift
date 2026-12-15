import Foundation

/// AIMD congestion control for the video rate, driven by the statistics both ends already send.
///
/// The phone encodes to whatever bitrate `SETTINGS` last asked for and never adapts on its own:
/// it cannot see the loss the client sees, only its own send cost. This is the half that can, so
/// it owns the decision and sends `BITRATE` (0x1D) once a second when the answer changes.
///
/// The shape is deliberately small and pure — no sockets, no timers, no UIKit — so the policy can
/// be read in one screen and reasoned about without a device:
///
/// * **Cut multiplicatively** the moment the link looks congested: the phone's send cost crosses
///   its high-water mark, the receiver dropped a frame or asked for fragments, or the round trip
///   has drifted well above the baseline. A congested link needs a fast, unambiguous retreat.
/// * **Raise additively** after a few clean ticks in a row, by one small step, toward the ceiling
///   the session was granted. Slow probing is what keeps the next cut small.
///
/// The ceiling is the `CONFIG.bitrateKbps` from the phone: it already reflects the client's own
/// quality preset and whatever the phone clamped it to, so the controller never needs to know
/// which preset was chosen — it only moves inside the envelope it was handed.
struct BitrateController {

    /// One second of evidence. Counts are deltas since the previous tick, not cumulative totals.
    struct Sample {
        /// Access units the receiver threw away without decoding.
        var droppedAccessUnits: Int
        /// NACKs sent this tick: a frame arrived incomplete.
        var retransmitRequests: Int
        /// `STATS.frameCostMs`: how long the phone spent handing its last frame to the socket.
        var serverFrameCostMs: Int
        /// `PONG` round trip, when one has been measured.
        var roundTripMs: Double?
    }

    /// Below this the picture stops being legible at any usable size, so a link that bad is
    /// better served by dropping frames than by a rate nobody can read. Matches the floor the
    /// phone clamps `BITRATE` to (`MirrorService.MIN_ADAPTIVE_KBPS`), so asking for less would
    /// only desynchronise the HUD from reality.
    static let floorKbps = 400

    /// `STATS.frameCostMs` at or above this means the phone's socket writes are already queueing
    /// on a slower link; 8 ms is roughly one 60 Hz frame budget of slack.
    private static let sendCostHighWaterMs = 8

    /// Additive-decrease-free probing: raise only after this many clean ticks.
    private static let cleanTicksBeforeRaise = 3

    /// Multiplicative cut factor.
    private static let cutFactor = 0.8

    /// The highest rate the session is allowed: `CONFIG.bitrateKbps`.
    private(set) var ceilingKbps: Int

    /// The rate currently in force (what the HUD shows and the last `BITRATE` carried).
    private(set) var currentKbps: Int

    /// Drifting low-water mark for RTT. Updated each tick so a stale number from a faster moment
    /// cannot permanently mask queueing on a link that has since got worse.
    private var rttBaselineMs: Double?

    private var cleanTicks = 0

    init(ceilingKbps: Int) {
        let ceiling = max(ceilingKbps, Self.floorKbps)
        self.ceilingKbps = ceiling
        self.currentKbps = ceiling
    }

    /// Adopt a new `CONFIG` ceiling. Identical values are ignored because the phone re-sends
    /// `CONFIG` whenever its capability mask changes, and resetting the controller on those would
    /// undo the adaptation for no reason.
    mutating func setCeiling(_ kbps: Int) {
        let ceiling = max(kbps, Self.floorKbps)
        guard ceiling != ceilingKbps else { return }
        ceilingKbps = ceiling
        reset()
    }

    /// Start over at the ceiling, forgetting a past session's adaptation.
    mutating func reset() {
        currentKbps = ceilingKbps
        cleanTicks = 0
        rttBaselineMs = nil
    }

    /// Fold one tick of evidence in. Returns the new rate when it changed, nil when it held.
    @discardableResult
    mutating func update(_ sample: Sample) -> Int? {
        let congested = isCongested(sample)
        let previous = currentKbps
        if congested {
            cleanTicks = 0
            let cut = Int(Double(currentKbps) * Self.cutFactor)
            currentKbps = max(Self.floorKbps, min(ceilingKbps, cut))
        } else {
            cleanTicks += 1
            if cleanTicks >= Self.cleanTicksBeforeRaise, currentKbps < ceilingKbps {
                let step = max(50, ceilingKbps / 20)
                currentKbps = min(ceilingKbps, currentKbps + step)
                cleanTicks = 0
            }
        }
        return currentKbps == previous ? nil : currentKbps
    }

    private mutating func isCongested(_ sample: Sample) -> Bool {
        if sample.serverFrameCostMs >= Self.sendCostHighWaterMs { return true }
        if sample.droppedAccessUnits > 0 { return true }
        if sample.retransmitRequests > 0 { return true }
        if let rtt = sample.roundTripMs {
            let baseline: Double
            if let previous = rttBaselineMs {
                // Drift upwards at 1 ms per tick (a slow 60 s climb across a 100 ms gap) but snap
                // down instantly: the best RTT seen recently is the honest measure of the path.
                baseline = min(rtt, previous + 1)
            } else {
                baseline = rtt
            }
            rttBaselineMs = baseline
            if rtt > baseline * 1.5 + 30 { return true }
        }
        return false
    }
}
