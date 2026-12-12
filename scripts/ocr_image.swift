import Foundation
import Vision
import AppKit

// Usage: ocr_image <img1.jpg> [img2.jpg ...]
// Prints top-left normalized [x, y, w, h] and recognized text using Apple Vision (zh-Hans + en-US).

for arg in CommandLine.arguments.dropFirst() {
    guard let nsImage = NSImage(contentsOfFile: arg),
          let cgImage = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
        fputs("Failed to load \(arg)\n", stderr)
        continue
    }
    let req = VNRecognizeTextRequest()
    req.recognitionLevel = .accurate
    req.recognitionLanguages = ["zh-Hans", "en-US"]
    req.usesLanguageCorrection = false

    let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
    try? handler.perform([req])

    print("=== \(URL(fileURLWithPath: arg).lastPathComponent) (\(cgImage.width)x\(cgImage.height)) ===")
    for o in req.results ?? [] {
        guard let top = o.topCandidates(1).first else { continue }
        let bb = o.boundingBox
        let x = bb.origin.x
        let y = 1.0 - bb.origin.y - bb.size.height
        print(String(format: "  [%.4f, %.4f, %.4f, %.4f] \"%@\"", x, y, bb.size.width, bb.size.height, top.string))
    }
}
