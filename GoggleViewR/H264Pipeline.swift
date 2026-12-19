import AVFoundation
import CoreMedia
import Foundation

/// Port of io.basco.djiaoa.VideoDecoder. Android feeds NAL units into MediaCodec;
/// here we hand them to AVSampleBufferDisplayLayer, which decodes with VideoToolbox.
final class H264Pipeline {

    weak var layer: AVSampleBufferDisplayLayer?
    var onSize: ((Int, Int) -> Void)?
    /// Every NAL (SPS/PPS/slices) before the first-IDR gate. Used by the RTMP publisher.
    var onNal: ((Int, [UInt8]) -> Void)?
    private let queue = DispatchQueue(label: "gvr.h264")

    private var carry = [UInt8]()
    private var sps: [UInt8]?
    private var pps: [UInt8]?
    private var format: CMVideoFormatDescription?
    private var sawKey = false

    private(set) var nalCounts = [Int: Int]()

    func feed(_ data: Data) {
        queue.async { [self] in
            carry.append(contentsOf: data)
            let (nals, rest) = Self.extractNalUnits(carry)
            carry = rest
            if carry.count > 4_000_000 { carry.removeAll() } // runaway guard
            for nal in nals { handle(nal) }
        }
    }

    func reset() {
        queue.async { [self] in
            carry.removeAll(); sps = nil; pps = nil; format = nil; sawKey = false
            DispatchQueue.main.async { self.layer?.flushAndRemoveImage() }
        }
    }

    // MARK: Annex-B splitting (same algorithm as extractNalUnits)

    static func extractNalUnits(_ d: [UInt8]) -> ([[UInt8]], [UInt8]) {
        var starts: [(at: Int, after: Int)] = []
        var i = 0
        while i + 2 < d.count {
            if d[i] == 0 && d[i + 1] == 0 {
                if i + 3 < d.count && d[i + 2] == 0 && d[i + 3] == 1 {
                    starts.append((i, i + 4)); i += 4; continue
                } else if d[i + 2] == 1 {
                    starts.append((i, i + 3)); i += 3; continue
                }
            }
            i += 1
        }
        guard !starts.isEmpty else { return ([], d) }
        var nals: [[UInt8]] = []
        for k in 0..<(starts.count - 1) {
            var end = starts[k + 1].at
            while end > starts[k].after && d[end - 1] == 0 { end -= 1 }
            if end > starts[k].after { nals.append(Array(d[starts[k].after..<end])) }
        }
        return (nals, Array(d[starts[starts.count - 1].at...]))
    }

    // MARK: NAL handling (same state machine as VideoDecoder.loop)

    private func handle(_ nal: [UInt8]) {
        guard let first = nal.first else { return }
        let type = Int(first & 0x1F)
        nalCounts[type, default: 0] += 1
        onNal?(type, nal)
        switch type {
        case 7:
            if sps != nal { sps = nal; format = nil }
        case 8:
            if pps != nal { pps = nal; format = nil }
        case 5, 1:
            if format == nil { makeFormat() }
            guard format != nil else { return }
            if type == 5 { sawKey = true }
            guard sawKey else { return }          // wait for first IDR
            enqueue(nal, key: type == 5)
        default:
            break
        }
    }

    private func makeFormat() {
        guard let sps = sps, let pps = pps else { return }
        var fmt: CMVideoFormatDescription?
        let status = sps.withUnsafeBufferPointer { sp in
            pps.withUnsafeBufferPointer { pp in
                let ptrs: [UnsafePointer<UInt8>] = [sp.baseAddress!, pp.baseAddress!]
                let sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: 2,
                    parameterSetPointers: ptrs, parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4, formatDescriptionOut: &fmt)
            }
        }
        guard status == noErr, let f = fmt else { return }
        format = f
        let dim = CMVideoFormatDescriptionGetDimensions(f)
        DispatchQueue.main.async { self.onSize?(Int(dim.width), Int(dim.height)) }
    }

    private func enqueue(_ nal: [UInt8], key: Bool) {
        guard let format = format else { return }
        // Annex-B -> AVCC: 4-byte big-endian length prefix.
        var avcc = [UInt8](repeating: 0, count: 4 + nal.count)
        let n = UInt32(nal.count).bigEndian
        withUnsafeBytes(of: n) { avcc.replaceSubrange(0..<4, with: $0) }
        avcc.replaceSubrange(4..., with: nal)

        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: avcc.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: avcc.count, flags: 0, blockBufferOut: &block) == noErr,
              let bb = block,
              CMBlockBufferReplaceDataBytes(with: avcc, blockBuffer: bb,
                                            offsetIntoDestination: 0, dataLength: avcc.count) == noErr
        else { return }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid)
        var size = avcc.count
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: bb, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
              let sb = sample else { return }

        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true),
           CFArrayGetCount(arr) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(arr, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            if !key {
                CFDictionarySetValue(dict,
                    Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                    Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
        }
        DispatchQueue.main.async { [weak self] in
            guard let layer = self?.layer else { return }
            if layer.status == .failed { layer.flush(); self?.sawKey = false }
            layer.enqueue(sb)
        }
    }
}
