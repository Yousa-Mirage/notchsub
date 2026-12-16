import Foundation

/// Maps a channel's own buffer time to the session timeline.
///
/// Every transcription engine reports times in seconds since its own `SampleBuffer` was created. The session
/// timeline is the system-audio buffer's time: `MeetingRecorder.begin(originSeconds:)` takes that buffer's position,
/// and a sentence's `startMs` is its position in the archived (system) audio. The microphone buffer starts later
/// and on another device clock, so its times are shifted by `offset` before they are recorded or compared.
struct ChannelClock: Equatable, Sendable {
    /// Session seconds minus channel seconds.
    var offset: TimeInterval

    /// Anchors the clock: at the same instant the session buffer was at `sessionSeconds` and the channel buffer at `channelSeconds`.
    init(sessionSeconds: TimeInterval, channelSeconds: TimeInterval) {
        offset = sessionSeconds - channelSeconds
    }

    func toSession(_ seconds: TimeInterval) -> TimeInterval {
        seconds + offset
    }

    func toSession(_ segment: TranscriptSegment) -> TranscriptSegment {
        var shifted = segment
        shifted.start = toSession(segment.start)
        shifted.end = toSession(segment.end)
        return shifted
    }
}

/// Keeps a `ChannelClock` anchored while audio flows, from the channel's audio thread.
///
/// Re-anchors after `invalidate()` (capture started or restarted: either stream may have a gap) and every
/// `interval` seconds of channel audio, so the two device clocks cannot drift apart over a long meeting.
final class ChannelClockAnchor: @unchecked Sendable {
    let interval: TimeInterval
    private let lock = NSLock()
    private var clock: ChannelClock?
    private var anchoredAt: TimeInterval = 0
    private var needsAnchor = true

    init(interval: TimeInterval = 30) {
        self.interval = interval
    }

    /// The current mapping; `nil` until the first audio arrived.
    var current: ChannelClock? { lock.withLock { clock } }

    /// Re-anchor with the next audio.
    func invalidate() {
        lock.withLock { needsAnchor = true }
    }

    /// Call right after appending new channel audio. The end of the newest chunk is "now" on the channel; the session
    /// buffer's position now is the matching point on the session timeline (each side is off by at most one audio chunk).
    /// - Parameters:
    ///   - channelSeconds: the channel buffer's position (total samples so far, including the new audio).
    ///   - sessionSeconds: the session buffer's position now; only evaluated when re-anchoring.
    func update(channelSeconds: TimeInterval, sessionSeconds: () -> TimeInterval) {
        lock.withLock {
            guard needsAnchor || clock == nil || channelSeconds - anchoredAt >= interval else { return }
            clock = ChannelClock(sessionSeconds: sessionSeconds(), channelSeconds: channelSeconds)
            anchoredAt = channelSeconds
            needsAnchor = false
        }
    }
}
