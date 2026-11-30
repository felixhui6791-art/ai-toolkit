import AppKit

enum BrandAssetError: Error {
    case missingLogo, renderFailed, iconutilFailed
}

func exportPNG(_ logo: NSImage, pixels: Int, inset: CGFloat, to url: URL) throws {
    guard let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0
    ), let graphics = NSGraphicsContext(bitmapImageRep: bitmap) else { throw BrandAssetError.renderFailed }

    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = graphics
    let canvas = NSRect(x: 0, y: 0, width: pixels, height: pixels)
    graphics.cgContext.clear(canvas)
    graphics.imageInterpolation = .high
    logo.draw(in: canvas.insetBy(dx: inset, dy: inset))
    guard let data = bitmap.representation(using: .png, properties: [:]) else { throw BrandAssetError.renderFailed }
    try data.write(to: url, options: .atomic)
}

func buildBrandAssets(project: URL) throws {
    let files = FileManager.default
    let assets = project.appendingPathComponent("assets", isDirectory: true)
    guard let logo = NSImage(contentsOf: assets.appendingPathComponent("product-logo.svg")) else {
        throw BrandAssetError.missingLogo
    }
    let resources = project.appendingPathComponent("screenshot/AIShot.app/Contents/Resources", isDirectory: true)
    try files.createDirectory(at: resources, withIntermediateDirectories: true)
    try exportPNG(logo, pixels: 36, inset: 0, to: assets.appendingPathComponent("menu-icon.png"))

    let work = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? files.removeItem(at: work) }
    let iconset = work.appendingPathComponent("Product.iconset", isDirectory: true)
    try files.createDirectory(at: iconset, withIntermediateDirectories: true)
    for size in [16, 32, 128, 256, 512] {
        for scale in [1, 2] {
            let pixels = size * scale
            let name = "icon_\(size)x\(size)" + (scale == 2 ? "@2x" : "") + ".png"
            try exportPNG(logo, pixels: pixels, inset: CGFloat(pixels) * 0.095,
                          to: iconset.appendingPathComponent(name))
        }
    }
    let iconutil = Process()
    iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    iconutil.arguments = ["--convert", "icns", "--output", resources.appendingPathComponent("ProductIcon.icns").path, iconset.path]
    try iconutil.run()
    iconutil.waitUntilExit()
    guard iconutil.terminationStatus == 0 else { throw BrandAssetError.iconutilFailed }
}

guard CommandLine.arguments.count == 2 else {
    fputs("Usage: swift build_brand_assets.swift <project-directory>\n", stderr)
    exit(2)
}
let project = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try buildBrandAssets(project: project)
