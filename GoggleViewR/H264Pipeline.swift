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

    /// Slice NALs of the access unit (picture) being assembled. VideoToolbox must get ALL slices of a
    /// picture in ONE sample: feeding every slice as its own sample decodes each slice as a separate,
    /// mostly empty picture (a few rows of image, the rest flat green).
    private var pending = [[UInt8]]()
    private var pendingKey = false

    private(set) var nalCounts = [Int: Int]()
    /// Pictures handed to the display layer / dropped before the first IDR / layer failures (diagnostics).
    private(set) var pictures = 0
    private(set) var droppedBeforeKey = 0
    private(set) var layerFailures = 0
    private(set) var multiSlicePictures = 0

    func feed(_ data: Data) {
        queue.async { [self] in
            carry.append(contentsOf: data)
            let (nals, rest) = Self.extractNalUnits(carry)
            carry = rest
            if carry.count > 4_000_000 { carry.removeAll() } // runaway guard
            for nal in nals { handle(nal) }
        }
    }

    /// One-line diagnostics for the log (pictures decoded, multi-slice pictures, NAL type histogram).
    var summary: String {
        queue.sync { () -> String in
            let nals = nalCounts.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: ",")
            return "h264 pictures=\(pictures) multiSlice=\(multiSlicePictures) droppedBeforeIDR=\(droppedBeforeKey) layerFailures=\(layerFailures) nal=[\(nals)]"
        }
    }

    func reset() {
        queue.async { [self] in
            carry.removeAll(); pending.removeAll(); pendingKey = false
            sps = nil; pps = nil; format = nil; sawKey = false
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
        guard let first = nal.first, first & 0x80 == 0 else { return }   // forbidden_zero_bit must be 0
        let type = Int(first & 0x1F)
        nalCounts[type, default: 0] += 1
        onNal?(type, nal)
        switch type {
        case 7:
            flushPicture()
            if sps != nal { sps = nal; format = nil }
        case 8:
            flushPicture()
            if pps != nal { pps = nal; format = nil }
        case 6, 9:                      // SEI / access unit delimiter start a new picture
            flushPicture()
        case 5, 1:
            // first_mb_in_slice == 0  <=>  the first RBSP bit (MSB of byte 1) is 1 (ue(v) of 0 is "1").
            // A new picture starts there; the slices that follow belong to it.
            let startsPicture = nal.count > 1 && (nal[1] & 0x80) != 0
            if startsPicture { flushPicture() }
            if format == nil { makeFormat() }
            guard format != nil else { return }
            if type == 5 && startsPicture { sawKey = true }
            guard sawKey else { droppedBeforeKey += 1; return }   // wait for the first IDR
            pending.append(nal)
            if type == 5 { pendingKey = true }
        default:
            break
        }
    }

    /// Hands the assembled picture (all its slices) to the decoder as one sample.
    private func flushPicture() {
        guard !pending.isEmpty else { return }
        let slices = pending
        let key = pendingKey
        pending.removeAll(keepingCapacity: true)
        pendingKey = false
        if slices.count > 1 { multiSlicePictures += 1 }
        enqueue(slices, key: key)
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

    private func enqueue(_ slices: [[UInt8]], key: Bool) {
        guard let format = format else { return }
        // Annex-B -> AVCC: every slice gets a 4-byte big-endian length prefix, all slices share one sample.
        var avcc = [UInt8]()
        avcc.reserveCapacity(slices.reduce(0) { $0 + $1.count + 4 })
        for nal in slices {
            let n = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: n) { avcc.append(contentsOf: $0) }
            avcc.append(contentsOf: nal)
        }
        pictures += 1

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
            if layer.status == .failed {
                layer.flush()
                self?.queue.async {
                    self?.layerFailures += 1
                    self?.sawKey = false; self?.pending.removeAll(); self?.pendingKey = false
                }
                return          // resume at the next IDR
            }
            layer.enqueue(sb)
        }
    }
}
