import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox
import os

/// H.264 or HEVC → `CVPixelBuffer`, through an explicit `VTDecompressionSession`.
///
/// Why not feed compressed samples straight to `AVSampleBufferDisplayLayer`? Because only the
/// decompression session lets us pin realtime behaviour (hardware decode, no output reordering)
/// and hand the layer an already-decoded `IOSurface` buffer, which is the shortest path
/// from UDP to the panel that exists on iOS. Decoding happens on a private serial queue, and the
/// `VTDecompressionSessionDecodeFrame` call is left synchronous (no
/// `_EnableAsynchronousDecompression`) so frame order is exactly arrival order.
///
/// The codec is not sniffed from the bytes: `CONFIG` declares it and `setCodec(_:)` sets it, so
/// the decoder never has to tell an H.264 SPS (`0x67`) from an HEVC one (`0x42`) by guessing.
///
/// Rotation is not handled here: `ScreenEncoder` is fed from a `VirtualDisplay` sized in the
/// phone's current rotation, so decoded frames are already upright.
final class VideoDecoder {

    /// Called for every decoded frame, on the decode queue.
    var onFrame: ((CVPixelBuffer) -> Void)?

    /// Called when the decoder cannot continue without a fresh parameter set / IDR.
    var onNeedsKeyframe: ((String) -> Void)?

    private let queue = DispatchQueue(label: "com.f0n3.decode")

    private var session: VTDecompressionSession?
    private var formatDescription: CMVideoFormatDescription?
    private var codec: Proto.Codec = .h264
    /// HEVC only: VPS, SPS and PPS together.
    private var vps: Data?
    private var sps: Data?
    private var pps: Data?

    // MARK: - Public API

    func decode(_ accessUnit: Data, keyframe: Bool, config: Bool) {
        queue.async { [weak self] in
            self?.decodeOnQueue(accessUnit, keyframe: keyframe, config: config)
        }
    }

    /// Drops the session and the cached parameter sets, e.g. after `CONFIG` announced a new
    /// resolution or rotation. The next keyframe rebuilds everything.
    func reset() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.invalidateSession()
            self.vps = nil
            self.sps = nil
            self.pps = nil
        }
    }

    /// Tells the decoder which codec the stream is in, ahead of the first frame.
    ///
    /// A switch has to invalidate the session and the parameter sets: the format description
    /// built for one codec is not valid for the other, and a decoder that kept it would fail
    /// every frame until the next keyframe anyway — or, worse, decode garbage.
    func setCodec(_ codec: Proto.Codec) {
        queue.async { [weak self] in
            guard let self = self, self.codec != codec else { return }
            self.codec = codec
            self.invalidateSession()
            self.vps = nil
            self.sps = nil
            self.pps = nil
        }
    }

    // MARK: - Decoding

    private func decodeOnQueue(_ accessUnit: Data, keyframe: Bool, config: Bool) {
        let units = AnnexB.nalUnits(in: accessUnit)
        guard !units.isEmpty else { return }

        var payload: [Data] = []
        payload.reserveCapacity(units.count)
        var parameterSetsChanged = false

        let grammar = NalGrammar.forCodec(codec)
        for unit in units {
            guard let header = unit.first else { continue }
            let type = grammar.type(of: header)
            if type == grammar.spsType {
                if unit != sps {
                    sps = unit
                    parameterSetsChanged = true
                }
            } else if type == grammar.ppsType {
                if unit != pps {
                    pps = unit
                    parameterSetsChanged = true
                }
            } else if let vpsType = grammar.vpsType, type == vpsType {
                if unit != vps {
                    vps = unit
                    parameterSetsChanged = true
                }
            } else if type == grammar.audType {
                // Access unit delimiter: never needed, and not valid inside an AVCC sample.
            } else {
                payload.append(unit)
            }
        }

        if parameterSetsChanged || session == nil {
            rebuildSession()
        }

        // A CONFIG access unit is parameter sets only — nothing to decode.
        if config { return }
        guard !payload.isEmpty else { return }

        guard let session = session, let formatDescription = formatDescription else {
            // Without SPS/PPS there is nothing to decode yet. Ask once per failure, and never
            // loop: the server forces an IDR every 5 s anyway.
            if !keyframe { onNeedsKeyframe?("no format description") }
            return
        }

        let sampleData = AnnexB.lengthPrefixedSample(from: payload)
        guard !sampleData.isEmpty else { return }
        guard let sampleBuffer = makeSampleBuffer(
            sampleData,
            formatDescription: formatDescription,
            isKeyframe: keyframe
        ) else {
            onNeedsKeyframe?("cannot wrap access unit")
            return
        }

        var infoFlags = VTDecodeInfoFlags()
        let status = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: [],
            infoFlagsOut: &infoFlags
        ) { [weak self] status, _, imageBuffer, _, _ in
            guard let self = self else { return }
            if status != noErr {
                self.queue.async { self.handleDecodeFailure(status) }
                return
            }
            guard let imageBuffer = imageBuffer else { return }
            self.onFrame?(imageBuffer)
        }

        if status != noErr {
            handleDecodeFailure(status)
        }
    }

    private func handleDecodeFailure(_ status: OSStatus) {
        Log.video.error("decode failed: \(Int(status))")
        // The session is in an unknown state and every later frame would fail the same way.
        invalidateSession()
        onNeedsKeyframe?("decode error \(status)")
    }

    // MARK: - VideoToolbox setup

    private func rebuildSession() {
        invalidateSession()
        guard let sps = sps, let pps = pps, !sps.isEmpty, !pps.isEmpty else { return }
        let description: CMVideoFormatDescription?
        switch codec {
        case .h264:
            description = Self.makeAVCFormatDescription(sps: sps, pps: pps)
        case .hevc:
            guard let vps = vps, !vps.isEmpty else { return }
            description = Self.makeHEVCFormatDescription(vps: vps, sps: sps, pps: pps)
        }
        guard let formatDescription = description else {
            Log.video.error("cannot build a format description from parameter sets")
            onNeedsKeyframe?("bad parameter sets")
            return
        }
        self.formatDescription = formatDescription
        session = Self.makeSession(formatDescription: formatDescription)
        if session == nil { onNeedsKeyframe?("cannot create a decompression session") }
    }

    private func invalidateSession() {
        if let session = session {
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
        formatDescription = nil
    }

    /// `CMVideoFormatDescriptionCreateFromH264ParameterSets` needs both pointers to stay valid
    /// for the duration of the call, so the parameter sets are copied into one buffer and both
    /// pointers are taken from it. `nalUnitHeaderLength: 4` matches the length prefix that
    /// `AnnexB.lengthPrefixedSample` writes.
    private static func makeAVCFormatDescription(sps: Data, pps: Data) -> CMVideoFormatDescription? {
        makeFormatDescription(parameterSets: [sps, pps]) { count, pointers, sizes, description in
            CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: kCFAllocatorDefault,
                parameterSetCount: count,
                parameterSetPointers: pointers,
                parameterSetSizes: sizes,
                nalUnitHeaderLength: 4,
                formatDescriptionOut: description
            )
        }
    }

    private static func makeHEVCFormatDescription(
        vps: Data,
        sps: Data,
        pps: Data
    ) -> CMVideoFormatDescription? {
        makeFormatDescription(parameterSets: [vps, sps, pps]) { count, pointers, sizes, description in
            CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: kCFAllocatorDefault,
                parameterSetCount: count,
                parameterSetPointers: pointers,
                parameterSetSizes: sizes,
                nalUnitHeaderLength: 4,
                extensions: nil,
                formatDescriptionOut: description
            )
        }
    }

    /// Both `CMVideoFormatDescriptionCreate*` calls need every parameter-set pointer to stay valid
    /// for the duration of the call, so the sets are copied into one buffer and the pointer table
    /// is taken from it.
    private static func makeFormatDescription(
        parameterSets: [Data],
        build: (
            _ count: Int,
            _ pointers: UnsafePointer<UnsafePointer<UInt8>>,
            _ sizes: UnsafePointer<Int>,
            _ description: UnsafeMutablePointer<CMVideoFormatDescription?>
        ) -> OSStatus
    ) -> CMVideoFormatDescription? {
        var combined = Data()
        combined.reserveCapacity(parameterSets.reduce(0) { $0 + $1.count })
        var sizes: [Int] = []
        sizes.reserveCapacity(parameterSets.count)
        for set in parameterSets {
            combined.append(set)
            sizes.append(set.count)
        }

        var description: CMVideoFormatDescription?
        let status: OSStatus = combined.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            let first = base.assumingMemoryBound(to: UInt8.self)
            var offset = 0
            var pointers: [UnsafePointer<UInt8>] = []
            pointers.reserveCapacity(parameterSets.count)
            for set in parameterSets {
                pointers.append(first + offset)
                offset += set.count
            }
            return sizes.withUnsafeBufferPointer { sizeBuffer -> OSStatus in
                pointers.withUnsafeBufferPointer { pointerBuffer -> OSStatus in
                    guard let sizeBase = sizeBuffer.baseAddress,
                          let pointerBase = pointerBuffer.baseAddress else { return -1 }
                    return build(sizes.count, pointerBase, sizeBase, &description)
                }
            }
        }
        return status == noErr ? description : nil
    }

    private static func makeSession(formatDescription: CMVideoFormatDescription) -> VTDecompressionSession? {
        // The app's floor is iOS 15 (the driven phone runs 15.6.1) and this key only exists from
        // iOS 17, so it has to be optional. Below 17, VideoToolbox already prefers a hardware
        // decoder for H.264 on its own; the key only makes that preference explicit.
        var decoderSpecification: [String: Any] = [:]
        if #available(iOS 17.0, *) {
            // Hardware decode is the whole point; asking without requiring it still allows a
            // software fallback on a device whose encoder produced something unusual.
            decoderSpecification[kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder as String] = true
        }
        let imageBufferAttributes: [String: Any] = [
            // Hardware H.264 decoders are natively 420 (NV12); asking for 32BGRA made
            // VideoToolbox convert every frame on the critical path, and the display layer
            // converts to the panel's format anyway. Video range because the encoder declares
            // `COLOR_RANGE_LIMITED`. Flip to 32BGRA here if colour ever looks wrong.
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ]

        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: formatDescription,
            decoderSpecification: decoderSpecification as CFDictionary,
            imageBufferAttributes: imageBufferAttributes as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &session
        )
        guard status == noErr, let created = session else {
            Log.video.error("VTDecompressionSessionCreate failed: \(Int(status))")
            return nil
        }

        // Realtime: never reorder for B-frames (the encoder emits none) and never build a queue.
        _ = VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        return created
    }

    private func makeSampleBuffer(
        _ sampleData: Data,
        formatDescription: CMVideoFormatDescription,
        isKeyframe: Bool
    ) -> CMSampleBuffer? {
        let length = sampleData.count
        var blockBuffer: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: length,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: length,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard blockStatus == kCMBlockBufferNoErr, let block = blockBuffer else { return nil }

        let copyStatus: OSStatus = sampleData.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: block,
                offsetIntoDestination: 0,
                dataLength: length
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        var sampleBuffer: CMSampleBuffer?
        var sampleSize = length
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: .invalid,
            decodeTimeStamp: .invalid
        )
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sample = sampleBuffer else { return nil }

        if !isKeyframe {
            // Without this the decoder waits for a frame it will never get and stalls the stream.
            if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
               CFArrayGetCount(attachments) > 0,
               let raw = CFArrayGetValueAtIndex(attachments, 0) {
                let dictionary = unsafeBitCast(raw, to: CFMutableDictionary.self)
                CFDictionarySetValue(
                    dictionary,
                    Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                    Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
                )
            }
        }
        return sample
    }
}

// MARK: - NAL grammar

/// How to read a NAL unit header for one codec: where the type sits, and which types are
/// parameter sets to lift out of the sample and which is the delimiter to throw away.
///
/// H.264 keeps a 5-bit type under the forbidden-zero bit; HEVC keeps a 6-bit type one bit higher
/// (`(byte >> 1) & 0x3F`). Using the H.264 rule on HEVC finds nothing, so every HEVC keyframe would
/// hand its VPS/SPS/PPS to the decoder as payload.
private struct NalGrammar {
    let isHEVC: Bool

    func type(of header: UInt8) -> Int {
        isHEVC ? Int((header >> 1) & 0x3F) : Int(header & 0x1F)
    }

    var vpsType: Int? { isHEVC ? 32 : nil }
    var spsType: Int { isHEVC ? 33 : 7 }
    var ppsType: Int { isHEVC ? 34 : 8 }
    var audType: Int { isHEVC ? 35 : 9 }

    static func forCodec(_ codec: Proto.Codec) -> NalGrammar {
        NalGrammar(isHEVC: codec == .hevc)
    }
}

// MARK: - Annex-B

/// The wire carries Annex-B (start-code) NAL units; VideoToolbox wants AVCC (4-byte big-endian
/// length prefixes) plus SPS/PPS lifted out into the format description.
enum AnnexB {

    /// Splits a buffer into NAL units, tolerating both framings.
    ///
    /// `MediaCodec` normally emits Annex-B, but a few devices hand back `CODEC_CONFIG` buffers
    /// that are already length-prefixed. Detection is unambiguous: a start code at offset 0 means
    /// Annex-B, otherwise the buffer is accepted as AVCC only when the length prefix chain lands
    /// exactly on the end of the buffer.
    static func nalUnits(in data: Data) -> [Data] {
        let bytes = [UInt8](data)
        guard !bytes.isEmpty else { return [] }
        if startCodeLength(bytes, at: 0) != nil {
            return annexBUnits(bytes)
        }
        if let units = avccUnits(bytes) { return units }
        return annexBUnits(bytes)
    }

    /// Concatenates NAL units with 4-byte big-endian length prefixes, the AVCC framing that
    /// `CMVideoFormatDescriptionCreateFromH264ParameterSets(nalUnitHeaderLength: 4)` declares.
    static func lengthPrefixedSample(from units: [Data]) -> Data {
        var sample = Data()
        sample.reserveCapacity(units.reduce(0) { $0 + $1.count + 4 })
        for unit in units {
            let length = UInt32(truncatingIfNeeded: unit.count)
            sample.append(UInt8((length >> 24) & 0xFF))
            sample.append(UInt8((length >> 16) & 0xFF))
            sample.append(UInt8((length >> 8) & 0xFF))
            sample.append(UInt8(length & 0xFF))
            sample.append(unit)
        }
        return sample
    }

    // MARK: Framing scanners

    private static func startCodeLength(_ bytes: [UInt8], at index: Int) -> Int? {
        if index + 4 <= bytes.count,
           bytes[index] == 0, bytes[index + 1] == 0, bytes[index + 2] == 0, bytes[index + 3] == 1 {
            return 4
        }
        if index + 3 <= bytes.count,
           bytes[index] == 0, bytes[index + 1] == 0, bytes[index + 2] == 1 {
            return 3
        }
        return nil
    }

    private static func annexBUnits(_ bytes: [UInt8]) -> [Data] {
        var units: [Data] = []
        var index = 0
        var unitStart: Int?
        while index < bytes.count {
            if let codeLength = startCodeLength(bytes, at: index) {
                if let start = unitStart, index > start {
                    append(unit: Array(bytes[start..<index]), to: &units)
                }
                index += codeLength
                unitStart = index
            } else {
                index += 1
            }
        }
        if let start = unitStart, start < bytes.count {
            append(unit: Array(bytes[start..<bytes.count]), to: &units)
        }
        return units
    }

    private static func avccUnits(_ bytes: [UInt8]) -> [Data]? {
        var units: [Data] = []
        var index = 0
        while index + 4 <= bytes.count {
            let length = (Int(bytes[index]) << 24)
                | (Int(bytes[index + 1]) << 16)
                | (Int(bytes[index + 2]) << 8)
                | Int(bytes[index + 3])
            guard length > 0, index + 4 + length <= bytes.count else { return nil }
            units.append(Data(bytes[(index + 4)..<(index + 4 + length)]))
            index += 4 + length
        }
        return index == bytes.count && !units.isEmpty ? units : nil
    }

    /// Trailing zero bytes belong to the start code (`trailing_zero_8bits`), never to the NAL.
    /// A well-formed H.264 unit always ends in the `rbsp_trailing_bits` stop bit, so its last
    /// byte is non-zero; trimming here keeps a stray zero out of the length-prefixed sample.
    private static func append(unit: [UInt8], to units: inout [Data]) {
        var end = unit.count
        while end > 0 && unit[end - 1] == 0 { end -= 1 }
        guard end > 0 else { return }
        units.append(Data(unit[0..<end]))
    }
}
