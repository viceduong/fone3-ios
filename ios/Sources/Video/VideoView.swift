import AVFoundation
import CoreMedia
import UIKit
import os

/// Hosts the `AVSampleBufferDisplayLayer` that the mirrored video is presented on.
///
/// The layer is the view's backing layer (`layerClass`), so there is no sublayer geometry to
/// maintain and no compositing layer between the decoded `IOSurface` and the display. Every
/// buffer carries a presentation stamp taken from the host clock, which is what makes the frame
/// present at the next vertical sync instead of waiting for a control timebase that nobody
/// drives.
final class VideoView: UIView {

    /// Called when the layer had to be flushed because it stopped rendering; the caller should
    /// ask the server for a keyframe, because everything between the flush and the next IDR is
    /// undecodable.
    var onNeedsKeyframe: (() -> Void)?

    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }

    private var displayLayer: AVSampleBufferDisplayLayer {
        // `layerClass` pins the type, so this cast cannot fail.
        layer as! AVSampleBufferDisplayLayer
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        backgroundColor = .black
        // Input is the surface's job (`MirrorSurfaceView`); a hit-testable view here would
        // steal touches from it.
        isUserInteractionEnabled = false
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.black.cgColor
    }

    // MARK: - Presentation

    /// Shows one decoded frame. Main thread only: `CALayer` state is not documented as
    /// thread-safe, and the decoder calls back on its own queue.
    func present(_ pixelBuffer: CVPixelBuffer) {
        guard Thread.isMainThread else { return }

        recoverIfNeeded()

        var formatDescription: CMVideoFormatDescription?
        let descriptionStatus = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDescription
        )
        guard descriptionStatus == noErr, let description = formatDescription else {
            Log.video.error("cannot describe the decoded frame: \(Int(descriptionStatus))")
            return
        }

        // A host-clock stamp of "now" is the documented way to say "show this on the next
        // vsync" without a control timebase: the layer drops anything stamped in the past.
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: description,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sample = sampleBuffer else {
            Log.video.error("cannot wrap the decoded frame: \(Int(sampleStatus))")
            return
        }

        displayLayer.enqueue(sample)

        if displayLayer.status == .failed {
            // Enqueueing failed: drop whatever is stuck and start over on the next keyframe.
            recoverIfNeeded(force: true)
        }
    }

    /// Removes any queued frames so a stale buffer cannot be shown after a stall.
    func flush() {
        guard Thread.isMainThread else { return }
        displayLayer.flushAndRemoveImage()
    }

    private func recoverIfNeeded(force: Bool = false) {
        let failed = displayLayer.status == .failed
        guard force || failed || displayLayer.requiresFlushToResumeDecoding else { return }
        if let error = displayLayer.error {
            Log.video.error("display layer stopped: \(error.localizedDescription, privacy: .public)")
        }
        displayLayer.flushAndRemoveImage()
        onNeedsKeyframe?()
    }
}
