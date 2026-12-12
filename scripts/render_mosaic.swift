import Foundation
import AVFoundation
import CoreImage
import CoreGraphics

// Usage:
//   render_mosaic <input_video> <masks.json> <output_video_only.mov> [--style mosaic|blur|solid] [--bitrate 42000000]
//
// masks.json supports BOTH:
//   - Single quad per frame:  { "width": W, "height": H, "quads": [ [pt0, pt1, pt2, pt3], ... ] }
//   - Multi-quad per frame:   { "width": W, "height": H, "multiQuads": [ [ [pt0..pt3], [pt0..pt3] ], ... ] }
// All coordinates are top-left normalized [0..1, 0..1] in upright display orientation.

struct QuadPt: Codable {
    let x: Double
    let y: Double
}

struct MasksFile: Codable {
    let width: Int
    let height: Int
    let quads: [[QuadPt]]?
    let multiQuads: [[[QuadPt]]]?
}

func orientationFromTransform(_ t: CGAffineTransform) -> CGImagePropertyOrientation {
    let angle = atan2(t.b, t.a)
    let deg = Int(round(angle * 180.0 / .pi))
    switch (deg + 360) % 360 {
    case 90:  return .right
    case 180: return .down
    case 270: return .left
    default:  return .up
    }
}

let args = CommandLine.arguments
if args.count < 4 {
    fputs("Usage: render_mosaic <input_video> <masks.json> <output_video_only.mov> [--style mosaic|blur|solid] [--bitrate N]\n", stderr)
    exit(1)
}

let videoPath = args[1]
let masksPath = args[2]
let outVideoOnly = args[3]
var style = "mosaic"
var bitRate = 42_000_000

var ai = 4
while ai < args.count {
    if args[ai] == "--style", ai + 1 < args.count {
        style = args[ai + 1].lowercased()
        ai += 2
    } else if args[ai] == "--bitrate", ai + 1 < args.count, let v = Int(args[ai + 1]) {
        bitRate = v
        ai += 2
    } else {
        ai += 1
    }
}

let masksData = try Data(contentsOf: URL(fileURLWithPath: masksPath))
let masksFile = try JSONDecoder().decode(MasksFile.self, from: masksData)

let framePolys: [[[QuadPt]]]
if let mq = masksFile.multiQuads {
    framePolys = mq
} else if let q = masksFile.quads {
    framePolys = q.map { [$0] }
} else {
    fatalError("masks.json must contain either 'quads' or 'multiQuads'")
}

let outW = masksFile.width
let outH = masksFile.height
print("Loaded \(framePolys.count) frames for \(outW)x\(outH) | style=\(style) | bitrate=\(bitRate)")

try? FileManager.default.removeItem(atPath: outVideoOnly)

let asset = AVURLAsset(url: URL(fileURLWithPath: videoPath))
let sem = DispatchSemaphore(value: 0)
var videoTrack: AVAssetTrack?
var preferredTransform = CGAffineTransform.identity
var nominalFPS: Float = 60.0

Task {
    if let tr = try? await asset.loadTracks(withMediaType: .video).first {
        videoTrack = tr
        preferredTransform = (try? await tr.load(.preferredTransform)) ?? .identity
        let fps = (try? await tr.load(.nominalFrameRate)) ?? 60.0
        if fps > 1 { nominalFPS = fps }
    }
    sem.signal()
}
sem.wait()
guard let track = videoTrack else { fatalError("No video track") }

let orientation = orientationFromTransform(preferredTransform)

let reader = try AVAssetReader(asset: asset)
let trackOutput = AVAssetReaderTrackOutput(
    track: track,
    outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
)
trackOutput.alwaysCopiesSampleData = false
reader.add(trackOutput)

let writer = try AVAssetWriter(outputURL: URL(fileURLWithPath: outVideoOnly), fileType: .mov)
let videoSettings: [String: Any] = [
    AVVideoCodecKey: AVVideoCodecType.hevc,
    AVVideoWidthKey: outW,
    AVVideoHeightKey: outH,
    AVVideoCompressionPropertiesKey: [
        AVVideoAverageBitRateKey: bitRate,
        AVVideoExpectedSourceFrameRateKey: Int(round(nominalFPS)),
        AVVideoMaxKeyFrameIntervalKey: Int(round(nominalFPS))
    ],
    AVVideoColorPropertiesKey: [
        AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
    ]
]
let writerInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
writerInput.expectsMediaDataInRealTime = false

let adaptor = AVAssetWriterInputPixelBufferAdaptor(
    assetWriterInput: writerInput,
    sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: outW,
        kCVPixelBufferHeightKey as String: outH,
        kCVPixelBufferMetalCompatibilityKey as String: true
    ]
)
writer.add(writerInput)

guard reader.startReading() else { fatalError("Reader failed: \(String(describing: reader.error))") }
guard writer.startWriting() else { fatalError("Writer failed: \(String(describing: writer.error))") }
writer.startSession(atSourceTime: .zero)

let colorSpace = CGColorSpace(name: CGColorSpace.itur_709)!
let ciContext = CIContext(options: [
    .useSoftwareRenderer: false,
    .workingColorSpace: colorSpace
])

let maskW = max(1, outW / 2)
let maskH = max(1, outH / 2)
let grayCS = CGColorSpaceCreateDeviceGray()
guard let maskCtx = CGContext(
    data: nil,
    width: maskW,
    height: maskH,
    bitsPerComponent: 8,
    bytesPerRow: maskW,
    space: grayCS,
    bitmapInfo: CGImageAlphaInfo.none.rawValue
) else { fatalError("Failed to create mask CGContext") }

let fullExtent = CGRect(x: 0, y: 0, width: outW, height: outH)
let featherRadius = max(3.0, Double(min(outW, outH)) * 0.0028)

func makeMaskCI(polys: [[QuadPt]]) -> CIImage {
    maskCtx.setFillColor(gray: 0.0, alpha: 1.0)
    maskCtx.fill(CGRect(x: 0, y: 0, width: maskW, height: maskH))
    maskCtx.setFillColor(gray: 1.0, alpha: 1.0)

    for poly in polys {
        if poly.count < 3 { continue }
        maskCtx.beginPath()
        for (i, pt) in poly.enumerated() {
            let px = CGFloat(pt.x) * CGFloat(maskW)
            let py = CGFloat(1.0 - pt.y) * CGFloat(maskH)
            if i == 0 { maskCtx.move(to: CGPoint(x: px, y: py)) }
            else { maskCtx.addLine(to: CGPoint(x: px, y: py)) }
        }
        maskCtx.closePath()
        maskCtx.fillPath()
    }

    let cgMask = maskCtx.makeImage()!
    return CIImage(cgImage: cgMask)
        .transformed(by: CGAffineTransform(scaleX: Double(outW) / Double(maskW),
                                           y: Double(outH) / Double(maskH)))
        .clampedToExtent()
        .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: featherRadius])
        .cropped(to: fullExtent)
}

let solidFill = CIImage(color: CIColor(red: 0.12, green: 0.12, blue: 0.14, alpha: 1.0)).cropped(to: fullExtent)
let shortSide = Double(min(outW, outH))
var frameIdx = 0
let t0 = CFAbsoluteTimeGetCurrent()

while let sample = trackOutput.copyNextSampleBuffer() {
    autoreleasepool {
        guard let inPB = CMSampleBufferGetImageBuffer(sample) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)

        while !writerInput.isReadyForMoreMediaData {
            Thread.sleep(forTimeInterval: 0.002)
        }

        let upright = CIImage(cvPixelBuffer: inPB).oriented(orientation)
        let polys = framePolys[min(frameIdx, framePolys.count - 1)]

        let composited: CIImage
        if polys.isEmpty {
            composited = upright
        } else {
            // Compute reference width for adaptive blur/mosaic scaling
            var refW = shortSide * 0.5
            if let q = polys.first, q.count >= 4 {
                let topW = hypot(q[1].x - q[0].x, q[1].y - q[0].y) * Double(outW)
                let botW = hypot(q[2].x - q[3].x, q[2].y - q[3].y) * Double(outW)
                refW = min(max((topW + botW) * 0.5, shortSide * 0.22), shortSide * 0.95)
            }

            let redacted: CIImage
            if style == "solid" {
                redacted = solidFill
            } else if style == "blur" {
                let rad = max(18.0, min(60.0, refW * 0.032))
                redacted = upright
                    .clampedToExtent()
                    .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: rad])
                    .cropped(to: fullExtent)
            } else {
                // Default: pre-blur + adaptive pixellate (unrecoverable mosaic)
                let preBlur = max(10.0, min(26.0, refW * 0.015))
                let pixScale = max(24.0, min(60.0, refW * 0.036))
                redacted = upright
                    .clampedToExtent()
                    .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: preBlur])
                    .applyingFilter("CIPixellate", parameters: [
                        kCIInputScaleKey: pixScale,
                        kCIInputCenterKey: CIVector(x: 0, y: 0)
                    ])
                    .cropped(to: fullExtent)
            }

            let maskCI = makeMaskCI(polys: polys)
            composited = redacted.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: upright,
                kCIInputMaskImageKey: maskCI
            ])
        }

        var outPBOpt: CVPixelBuffer?
        guard let pool = adaptor.pixelBufferPool else { fatalError("No pixelBufferPool") }
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &outPBOpt)
        guard let outPB = outPBOpt else { fatalError("Failed to allocate outPB") }

        ciContext.render(composited, to: outPB, bounds: fullExtent, colorSpace: colorSpace)
        adaptor.append(outPB, withPresentationTime: pts)

        frameIdx += 1
        if frameIdx % 100 == 0 {
            let dt = CFAbsoluteTimeGetCurrent() - t0
            print(String(format: "Rendered %d / %d frames (%.1fs, %.1f fps)...",
                         frameIdx, framePolys.count, dt, Double(frameIdx) / dt))
            fflush(stdout)
        }
    }
}

writerInput.markAsFinished()
let finSem = DispatchSemaphore(value: 0)
writer.finishWriting { finSem.signal() }
finSem.wait()

if writer.status != .completed {
    fatalError("Writer failed: \(String(describing: writer.error))")
}

let dt = CFAbsoluteTimeGetCurrent() - t0
print(String(format: "RENDER COMPLETE: %d frames in %.2fs (%.1f fps)", frameIdx, dt, Double(frameIdx) / dt))
