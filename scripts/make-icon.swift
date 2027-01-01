// Génère la mascotte recadrée et l'icône d'app d'Earfox à partir de Design/logo.png.
// Usage : swift scripts/make-icon.swift   (depuis la racine du dépôt)
//
// Sorties :
//   Design/mascot.png          le renard recadré au plus près (fond transparent)
//   Design/AppIcon-1024.png    l'icône 1024×1024 (grille macOS : carré arrondi 824×824 centré)

import AppKit
import CoreGraphics
import SwiftUI

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let logoURL = root.appending(path: "Design/logo.png")
let mascotURL = root.appending(path: "Design/mascot.png")
let iconURL = root.appending(path: "Design/AppIcon-1024.png")

func loadImage(_ url: URL) -> CGImage {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
    else { fatalError("Impossible de lire \(url.path)") }
    return image
}

func writePNG(_ image: CGImage, to url: URL) {
    guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
        fatalError("Impossible d'écrire \(url.path)")
    }
    CGImageDestinationAddImage(destination, image, nil)
    CGImageDestinationFinalize(destination)
}

func makeContext(width: Int, height: Int) -> CGContext {
    CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
}

/// Rectangle englobant des pixels non transparents (coordonnées image, origine en haut à gauche).
func opaqueBounds(of image: CGImage, threshold: UInt8 = 6) -> CGRect {
    let width = image.width, height = image.height
    let context = makeContext(width: width, height: height)
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    let data = context.data!.bindMemory(to: UInt8.self, capacity: context.bytesPerRow * height)
    var minX = width, minY = height, maxX = -1, maxY = -1
    for y in 0..<height {
        let row = data + y * context.bytesPerRow
        for x in 0..<width where row[x * 4 + 3] > threshold {
            minX = min(minX, x); maxX = max(maxX, x)
            minY = min(minY, y); maxY = max(maxY, y)
        }
    }
    // Le contexte bitmap a son origine en haut à gauche en mémoire : la ligne 0 est le haut de l'image.
    return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
}

func color(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
    CGColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
        green: CGFloat((hex >> 8) & 0xFF) / 255,
        blue: CGFloat(hex & 0xFF) / 255,
        alpha: alpha
    )
}

// MARK: - Mascotte recadrée

let logo = loadImage(logoURL)
let bounds = opaqueBounds(of: logo)
let margin: CGFloat = 8
let cropRect = bounds.insetBy(dx: -margin, dy: -margin)
    .intersection(CGRect(x: 0, y: 0, width: logo.width, height: logo.height))
let mascot = logo.cropping(to: cropRect)!
writePNG(mascot, to: mascotURL)
print("Mascotte : \(Int(cropRect.width))×\(Int(cropRect.height)) → \(mascotURL.lastPathComponent)")

// MARK: - Icône

let size = 1024
let canvas = makeContext(width: size, height: size)
let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
let tilePath = RoundedRectangle(cornerRadius: 185, style: .continuous).path(in: tile).cgPath

// Ombre portée légère, sous le carré (le contexte CG a l'origine en bas à gauche : y négatif = vers le bas).
canvas.saveGState()
canvas.setShadow(offset: CGSize(width: 0, height: -10), blur: 22, color: color(0x5A3020, alpha: 0.28))
canvas.addPath(tilePath)
canvas.setFillColor(color(0xFBE3CF))
canvas.fillPath()
canvas.restoreGState()

// Dégradé crème (haut) → pêche (bas).
canvas.saveGState()
canvas.addPath(tilePath)
canvas.clip()
let gradient = CGGradient(
    colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
    colors: [color(0xFFF4E8), color(0xFBD9C2), color(0xF2A98C)] as CFArray,
    locations: [0, 0.5, 1]
)!
canvas.drawLinearGradient(
    gradient,
    start: CGPoint(x: tile.midX, y: tile.maxY),
    end: CGPoint(x: tile.midX, y: tile.minY),
    options: []
)

// Halo doux derrière le renard.
let halo = CGGradient(
    colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
    colors: [color(0xFFFFFF, alpha: 0.75), color(0xFFFFFF, alpha: 0)] as CFArray,
    locations: [0, 1]
)!
canvas.drawRadialGradient(
    halo,
    startCenter: CGPoint(x: tile.midX, y: tile.midY + 40), startRadius: 0,
    endCenter: CGPoint(x: tile.midX, y: tile.midY + 40), endRadius: 380,
    options: []
)

// Le renard, centré, avec une ombre très douce pour le détacher du fond.
let maxFoxWidth: CGFloat = 672
let maxFoxHeight: CGFloat = 672
let scale = min(maxFoxWidth / CGFloat(mascot.width), maxFoxHeight / CGFloat(mascot.height))
let foxSize = CGSize(width: CGFloat(mascot.width) * scale, height: CGFloat(mascot.height) * scale)
let foxRect = CGRect(
    x: tile.midX - foxSize.width / 2,
    y: tile.midY - foxSize.height / 2 - 4,
    width: foxSize.width,
    height: foxSize.height
)
canvas.setShadow(offset: CGSize(width: 0, height: -8), blur: 18, color: color(0x8A4A30, alpha: 0.22))
canvas.interpolationQuality = .high
canvas.draw(mascot, in: foxRect)
canvas.restoreGState()

// Liseré intérieur très léger pour la finition.
canvas.saveGState()
canvas.addPath(tilePath)
canvas.setStrokeColor(color(0xFFFFFF, alpha: 0.55))
canvas.setLineWidth(3)
canvas.strokePath()
canvas.restoreGState()

writePNG(canvas.makeImage()!, to: iconURL)
print("Icône : \(iconURL.lastPathComponent)")
