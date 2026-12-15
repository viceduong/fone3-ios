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

    // The description of the decoded frame depends only on its pixel format and dimensions, which
    // never change mid-stream: caching it takes a main-thread allocation off every frame.
    private struct DescriptionKey: Equatable {
        let width: Int
        let height: Int
        let pixelFormat: OSType
    }
    private var descriptionKey: DescriptionKey?
    private var cachedDescription: CMVideoFormatDescription?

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

        guard let description = describe(pixelBuffer) else { return }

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
        // Show it as soon as the display can take it rather than waiting for the stamp's vsync
        // slot: the stamp alone costs up to one refresh of presentation latency.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0,
           let raw = CFArrayGetValueAtIndex(attachments, 0) {
            let dictionary = unsafeBitCast(raw, to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dictionary,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }

        displayLayer.enqueue(sample)

        if displayLayer.status == .failed {
            // Enqueueing failed: drop whatever is stuck and start over on the next keyframe.
            recoverIfNeeded(force: true)
        }
    }

    /// Returns the (cached) description of a decoded frame, building it only when the pixel
    /// format or the dimensions actually change.
    private func describe(_ pixelBuffer: CVPixelBuffer) -> CMVideoFormatDescription? {
        let key = DescriptionKey(
            width: CVPixelBufferGetWidth(pixelBuffer),
            height: CVPixelBufferGetHeight(pixelBuffer),
            pixelFormat: CVPixelBufferGetPixelFormatType(pixelBuffer)
        )
        if key == descriptionKey, let cached = cachedDescription { return cached }

        var description: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &description
        )
        guard status == noErr, let description else {
            Log.video.error("cannot describe the decoded frame: \(Int(status))")
            return nil
        }
        descriptionKey = key
        cachedDescription = description
        return description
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
