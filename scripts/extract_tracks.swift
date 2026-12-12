import Foundation
import AVFoundation
import Vision
import CoreImage
import CoreGraphics

// Usage:
//   extract_tracks <input_video> <output_tracks.json> [--ocr-stride 3] [--dense start:end ...]
//
// Extracts:
//   1. Consecutive-frame VNHomographicImageRegistrationRequest (all frames)
//   2. Apple Vision accurate OCR (zh-Hans + en-US) on strided + dense frames
// Automatically applies track.preferredTransform so coordinates match upright display orientation.

struct OCRBox: Codable {
    let text: String
    let x: Double
    let y: Double
    let w: Double
    let h: Double
    let conf: Float
}

struct FrameTrack: Codable {
    let index: Int
    let pts: Double
    // Column-major 3x3 warpTransform mapping (curr -> prev) in regWidth x regHeight bottom-left pixel coords.
    let homography: [Double]?
    let ocr: [OCRBox]?
}

struct TrackDump: Codable {
    let width: Int
    let height: Int
    let regWidth: Int
    let regHeight: Int
    let frames: [FrameTrack]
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
if args.count < 3 {
    fputs("Usage: extract_tracks <input_video> <output_tracks.json> [--ocr-stride N] [--dense start:end ...]\n", stderr)
    exit(1)
}

let videoPath = args[1]
let outPath = args[2]
var ocrStride = 3
var denseRanges = [(Int, Int)]()

var ai = 3
while ai < args.count {
    if args[ai] == "--ocr-stride", ai + 1 < args.count, let v = Int(args[ai + 1]) {
        ocrStride = max(1, v)
        ai += 2
    } else if args[ai] == "--dense", ai + 1 < args.count {
        let parts = args[ai + 1].split(separator: ":")
        if parts.count == 2, let s = Int(parts[0]), let e = Int(parts[1]) {
            denseRanges.append((s, e))
        }
        ai += 2
    } else {
        ai += 1
    }
}

let asset = AVURLAsset(url: URL(fileURLWithPath: videoPath))
let sem = DispatchSemaphore(value: 0)
var videoTrack: AVAssetTrack?
var naturalSize = CGSize.zero
var preferredTransform = CGAffineTransform.identity

Task {
    if let tr = try? await asset.loadTracks(withMediaType: .video).first {
        videoTrack = tr
        naturalSize = (try? await tr.load(.naturalSize)) ?? .zero
        preferredTransform = (try? await tr.load(.preferredTransform)) ?? .identity
    }
    sem.signal()
}
sem.wait()

guard let track = videoTrack else { fatalError("No video track found in \(videoPath)") }

let orientation = orientationFromTransform(preferredTransform)
let rotated = (orientation == .right || orientation == .left)
let outW = Int(round(rotated ? naturalSize.height : naturalSize.width))
let outH = Int(round(rotated ? naturalSize.width : naturalSize.height))

// Target ~540px on short side for fast registration, ~1080px on short side for crisp OCR
let shortSide = Double(min(outW, outH))
let regScale = min(1.0, 540.0 / shortSide)
let ocrScale = min(1.0, 1080.0 / shortSide)
let regW = Int(round(Double(outW) * regScale))
let regH = Int(round(Double(outH) * regScale))
let ocrW = Int(round(Double(outW) * ocrScale))
let ocrH = Int(round(Double(outH) * ocrScale))

print("Video: \(outW)x\(outH) (orientation=\(orientation.rawValue)) | reg=\(regW)x\(regH) | ocr=\(ocrW)x\(ocrH) | stride=\(ocrStride)")

let reader = try AVAssetReader(asset: asset)
let trackOutput = AVAssetReaderTrackOutput(
    track: track,
    outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
)
trackOutput.alwaysCopiesSampleData = false
reader.add(trackOutput)
guard reader.startReading() else { fatalError("Reader failed: \(String(describing: reader.error))") }

let ciContext = CIContext(options: [.useSoftwareRenderer: false])

func needsOCR(_ idx: Int) -> Bool {
    if idx % ocrStride == 0 { return true }
    for (s, e) in denseRanges {
        if idx >= s && idx <= e { return true }
    }
    return false
}

let ocrGroup = DispatchGroup()
let ocrSem = DispatchSemaphore(value: 4)
let ocrQueue = DispatchQueue(label: "ocr.queue", attributes: .concurrent)
let lock = NSLock()
var ocrMap = [Int: [OCRBox]]()
var ptsList = [Double]()
var homogList = [[Double]?]()

var prevRegCG: CGImage?
var frameIdx = 0
let t0 = CFAbsoluteTimeGetCurrent()

while let sample = trackOutput.copyNextSampleBuffer() {
    autoreleasepool {
        guard let pb = CMSampleBufferGetImageBuffer(sample) else { return }
        let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
        ptsList.append(pts)

        let upright = CIImage(cvPixelBuffer: pb).oriented(orientation)

        let regCI = upright.transformed(by: CGAffineTransform(scaleX: regScale, y: regScale))
        let regCG = ciContext.createCGImage(regCI, from: CGRect(x: 0, y: 0, width: regW, height: regH))!

        var hMat: [Double]? = nil
        if let prev = prevRegCG {
            // targetedCGImage = curr, performed on prev -> warpTransform maps curr -> prev (bottom-left px)
            let req = VNHomographicImageRegistrationRequest(targetedCGImage: regCG, options: [:])
            let handler = VNImageRequestHandler(cgImage: prev, options: [:])
            if (try? handler.perform([req])) != nil,
               let obs = req.results?.first as? VNImageHomographicAlignmentObservation {
                let m = obs.warpTransform
                hMat = [
                    Double(m.columns.0.x), Double(m.columns.0.y), Double(m.columns.0.z),
                    Double(m.columns.1.x), Double(m.columns.1.y), Double(m.columns.1.z),
                    Double(m.columns.2.x), Double(m.columns.2.y), Double(m.columns.2.z),
                ]
            }
        }
        homogList.append(hMat)
        prevRegCG = regCG

        if needsOCR(frameIdx) {
            let ocrCI = upright.transformed(by: CGAffineTransform(scaleX: ocrScale, y: ocrScale))
            let ocrCG = ciContext.createCGImage(ocrCI, from: CGRect(x: 0, y: 0, width: ocrW, height: ocrH))!
            let idxCopy = frameIdx
            ocrSem.wait()
            ocrGroup.enter()
            ocrQueue.async {
                defer {
                    ocrSem.signal()
                    ocrGroup.leave()
                }
                let req = VNRecognizeTextRequest()
                req.recognitionLevel = .accurate
                req.recognitionLanguages = ["zh-Hans", "en-US"]
                req.usesLanguageCorrection = false
                let handler = VNImageRequestHandler(cgImage: ocrCG, options: [:])
                try? handler.perform([req])
                var boxes = [OCRBox]()
                for o in req.results ?? [] {
                    guard let top = o.topCandidates(1).first else { continue }
                    let bb = o.boundingBox
                    boxes.append(OCRBox(
                        text: top.string,
                        x: Double(bb.origin.x),
                        y: Double(1.0 - bb.origin.y - bb.size.height),
                        w: Double(bb.size.width),
                        h: Double(bb.size.height),
                        conf: top.confidence
                    ))
                }
                lock.lock()
                ocrMap[idxCopy] = boxes
                lock.unlock()
            }
        }

        frameIdx += 1
        if frameIdx % 100 == 0 {
            let elapsed = CFAbsoluteTimeGetCurrent() - t0
            print(String(format: "Processed %d frames (%.1fs)...", frameIdx, elapsed))
            fflush(stdout)
        }
    }
}

ocrGroup.wait()

var results = [FrameTrack]()
results.reserveCapacity(frameIdx)
for i in 0..<frameIdx {
    results.append(FrameTrack(index: i, pts: ptsList[i], homography: homogList[i], ocr: ocrMap[i]))
}

let dump = TrackDump(width: outW, height: outH, regWidth: regW, regHeight: regH, frames: results)
let data = try JSONEncoder().encode(dump)
try data.write(to: URL(fileURLWithPath: outPath))

let dt = CFAbsoluteTimeGetCurrent() - t0
print(String(format: "DONE: %d frames, %d OCR frames -> %@ (%d bytes, %.2fs)",
             frameIdx, ocrMap.count, outPath, data.count, dt))
