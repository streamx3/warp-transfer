// SPDX-License-Identifier: MPL-2.0
//
// Derives the app icon artwork from the owner's original: crops the rounded square out of its
// black frame and fills the frame's corners by continuing the burst's rays outward, so the art is
// a full-bleed square. The system masks the corners itself (its mask is less round than the
// original's, so slivers of the frame would otherwise show). Nothing else is changed.
//
//     swift Scripts/make-icon-art.swift Apps/Icon/original/warp-core-icon-original.webp \
//         Apps/Icon/AppIcon.icon/Assets/warp-burst.png
//
// Deterministic: the same original gives the same PNG.
import Foundation
import ImageIO
import CoreGraphics
import UniformTypeIdentifiers

let args = CommandLine.arguments
let input = URL(fileURLWithPath: args[1]), output = URL(fileURLWithPath: args[2])
let outSize = Int(args.count > 3 ? args[3] : "1024")!
let fill = args.count > 4 ? args[4] != "nofill" : true

guard let src = CGImageSourceCreateWithURL(input as CFURL, nil),
      let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { fatalError("cannot read \(input.path)") }
let W = img.width, H = img.height
let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
var px = [UInt8](repeating: 0, count: W * H * 4)
CGContext(data: &px, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4, space: srgb,
          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!.draw(img, in: CGRect(x: 0, y: 0, width: W, height: H))
func v(_ x: Int, _ y: Int) -> Int { let i = (y * W + x) * 4; return max(Int(px[i]), Int(px[i+1]), Int(px[i+2])) }

// 1. The rounded square: the frame is near-black (<= 8); the art starts where the middle row
//    and column first get brighter than that.
let T = 12
func first(_ s: [(Int, Int)]) -> Int { s.firstIndex { v($0.0, $0.1) > T }! }
let l = first((0..<W).map { ($0, H / 2) }), r = W - 1 - first((0..<W).reversed().map { ($0, H / 2) })
let t = first((0..<H).map { (W / 2, $0) }), b = H - 1 - first((0..<H).reversed().map { (W / 2, $0) })
let side = min(r - l, b - t) + 1
let x0 = (l + r + 1 - side) / 2, y0 = (t + b + 1 - side) / 2
FileHandle.standardError.write("square \(side) px at (\(x0), \(y0))\n".data(using: .utf8)!)

// 2. The frame left inside that square: flood-fill from its four corners through dark pixels,
//    then grow by 2 px to take the anti-aliased edge with it.
var frame = [Bool](repeating: false, count: side * side)
var stack: [(Int, Int)] = [(0, 0), (side - 1, 0), (0, side - 1), (side - 1, side - 1)]
while let (x, y) = stack.popLast() {
    guard x >= 0, y >= 0, x < side, y < side, !frame[y * side + x], v(x0 + x, y0 + y) <= 20 else { continue }
    frame[y * side + x] = true
    stack += [(x + 1, y), (x - 1, y), (x, y + 1), (x, y - 1)]
}
for _ in 0..<2 {
    var grown = frame
    for y in 0..<side { for x in 0..<side where !frame[y * side + x] {
        if (x > 0 && frame[y * side + x - 1]) || (x < side - 1 && frame[y * side + x + 1])
            || (y > 0 && frame[(y - 1) * side + x]) || (y < side - 1 && frame[(y + 1) * side + x]) { grown[y * side + x] = true }
    } }
    frame = grown
}
FileHandle.standardError.write("corner pixels to fill: \(frame.filter { $0 }.count)\n".data(using: .utf8)!)

// 3. Crop, and fill each frame pixel with the art found further in along its ray to the centre
//    (4 px past the edge, clear of anti-aliasing): the burst's streaks continue outward.
var out = [UInt8](repeating: 255, count: side * side * 4)
let c = Double(side - 1) / 2
for y in 0..<side { for x in 0..<side {
    var sx = x, sy = y
    if fill && frame[y * side + x] {
        let dx = c - Double(x), dy = c - Double(y), len = (dx * dx + dy * dy).squareRoot()
        var s = 0.0, inside = 0
        while s < len {
            let qx = Int((Double(x) + dx / len * s).rounded()), qy = Int((Double(y) + dy / len * s).rounded())
            if !frame[qy * side + qx] { inside += 1; if inside > 4 { sx = qx; sy = qy; break } }
            s += 1
        }
    }
    let i = ((y0 + sy) * W + (x0 + sx)) * 4, o = (y * side + x) * 4
    out[o] = px[i]; out[o + 1] = px[i + 1]; out[o + 2] = px[i + 2]
} }

// 4. Scale to the icon size and write an opaque sRGB PNG.
let full = CGContext(data: &out, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4, space: srgb,
                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!.makeImage()!
let dst = CGContext(data: nil, width: outSize, height: outSize, bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
dst.interpolationQuality = .high
dst.draw(full, in: CGRect(x: 0, y: 0, width: outSize, height: outSize))
let dest = CGImageDestinationCreateWithURL(output as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(dest, dst.makeImage()!, nil)
guard CGImageDestinationFinalize(dest) else { fatalError("cannot write \(output.path)") }
