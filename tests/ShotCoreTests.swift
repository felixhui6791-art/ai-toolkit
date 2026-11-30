import Cocoa

enum ShotCoreTests {
    static func bitmap(_ image: NSImage) -> NSBitmapImageRep {
        NSBitmapImageRep(data: image.tiffRepresentation!)!
    }
    static func mosaicStroke(_ image: NSImage) {
        let view = ShotView(frame: NSRect(x: 0, y: 0, width: 300, height: 1800), image: image)
        view.hasSel = true; view.sel = NSRect(x: 0, y: 0, width: 200, height: 200)
        let plain = bitmap(view.result()!)
        var stroke = Annotation(tool: .mosaic, color: .clear, width: 20)
        stroke.points = [NSPoint(x: 40, y: 100), NSPoint(x: 160, y: 100)]
        view.anns = [stroke]
        let marked = bitmap(view.result()!)
        var a = [Int](repeating: 0, count: 4), b = [Int](repeating: 0, count: 4)
        var changedOnStroke = 0
        for x in stride(from: 50, to: 150, by: 5) {
            plain.getPixel(&a, atX: x, y: 100); marked.getPixel(&b, atX: x, y: 100)
            if a != b { changedOnStroke += 1 }
        }
        precondition(changedOnStroke >= 10, "Mosaic stroke did not pixelate its path: \(changedOnStroke)")
        for (x, y) in [(100, 20), (100, 180), (5, 100), (195, 100)] {
            plain.getPixel(&a, atX: x, y: y); marked.getPixel(&b, atX: x, y: y)
            precondition(a == b, "Mosaic leaked outside its stroke at \(x),\(y)")
        }
        print("PASS: mosaic stroke pixelates along its path and nowhere else")
    }
    static func run() {
        setbuf(stdout,nil)
        NSApp.setActivationPolicy(.prohibited)
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 300, pixelsHigh: 1800,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 1200, bitsPerPixel: 32)!
        for y in 0..<1800 {
            for x in 0..<300 {
                let i = y * rep.bytesPerRow + x * 4
                rep.bitmapData![i] = UInt8(x % 256)
                rep.bitmapData![i+1] = UInt8(y % 256)
                rep.bitmapData![i+2] = 70
                rep.bitmapData![i+3] = 255
            }
        }
        let image = NSImage(size: NSSize(width: 300, height: 1800))
        image.addRepresentation(rep)
        mosaicStroke(image)
        for scale in [1.0, 2.0] {
            let view = ShotView(frame: NSRect(x: 0, y: 0, width: 300/scale, height: 1800/scale), image: image)
            view.hasSel = true; view.sel = NSRect(x: 10, y: 20, width: 100, height: 100)
            let output = bitmap(view.result()!)
            precondition(output.pixelsWide == Int(100*scale) && output.pixelsHigh == Int(100*scale))
            var pixel = [Int](repeating: 0, count: 4)
            output.getPixel(&pixel, atX: 0, y: 0)
            precondition(abs(pixel[0]-Int(10*scale)) <= 2 && abs(pixel[1]-Int(20*scale)) <= 2,
                         "Crop orientation changed: \(pixel)")
            var annotation = Annotation(tool: .rect, color: .red, width: 2)
            annotation.rect = NSRect(x: 30, y: 40, width: 20, height: 15)
            view.anns = [annotation]
            let marked = bitmap(view.result()!)
            marked.getPixel(&pixel, atX: Int(20*scale), y: Int(22*scale))
            precondition(pixel[0] > 220 && pixel[1] < 30, "Annotation shifted: \(pixel)")
            view.undoStack = [[]]; view.undo()
            precondition(bitmap(view.result()!).pixelsWide == Int(100*scale))
        }
        print("PASS: 1x/2x export pixel dimensions, crop orientation, annotation coordinates and undo")
        AnnotationEditingTests.run()

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("shot-core-" + UUID().uuidString)
        try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for withWarnings in [false, true] {
            let path = directory.appendingPathComponent(withWarnings ? "warnings.png" : "plain.png").path
            if withWarnings { try! "y=300 off=80 sim=0".write(toFile: path + ".dupes", atomically: true, encoding: .utf8) }
            let window = EditorWindow(image: image, savePath: path)
            window.isReleasedWhenClosed = false
            window.shot.startText(at:CGPoint(x:10,y:10))
            precondition(window.saveButton?.keyEquivalent == "")
            window.shot.textEditor!.insertText("中文", replacementRange:NSRange(location:0,length:0))
            window.shot.textEditor!.insertNewline(nil)
            window.shot.textEditor!.insertText("second line", replacementRange:NSRange(location:NSNotFound,length:0))
            precondition(window.shot.textEditor!.string == "中文\nsecond line")
            window.makeFirstResponder(window.saveButton)
            window.shot.changeFont(size:24,bold:true)
            precondition(window.firstResponder === window.shot.textEditor)
            window.makeFirstResponder(window.saveButton)
            window.shot.changeColor(.systemBlue)
            precondition(window.firstResponder === window.shot.textEditor)
            try! window.writeResult()
            precondition(window.saveButton?.keyEquivalent == "\r" && window.shot.anns.count == 1)
            let saved = NSBitmapImageRep(data: try! Data(contentsOf: URL(fileURLWithPath: path)))!
            precondition(saved.pixelsWide == 300 && saved.pixelsHigh == 1800)
            let root = window.contentView!
            for width in [640.0, 900.0] {
                window.setContentSize(NSSize(width: width, height: 600))
                root.layoutSubtreeIfNeeded()
                var commands = 0
                func check(_ view: NSView) {
                    if let button = view as? NSButton {
                        if button.image != nil { precondition(!(button.toolTip ?? "").isEmpty) }
                        let rect = button.convert(button.bounds, to: root)
                        precondition(root.bounds.contains(rect), "Hidden button \(button.title): \(rect) in \(root.bounds)")
                        if button.title.contains("保存") || button.title == "复制" { commands += 1 }
                    }
                    for child in view.subviews { check(child) }
                }
                check(root.subviews.last!)
                precondition(commands == 2)
                if width == 640 && withWarnings, let preview = root.bitmapImageRepForCachingDisplay(in:root.bounds) {
                    root.cacheDisplay(in:root.bounds,to:preview)
                    try! preview.representation(using:.png,properties:[:])!.write(to:FileManager.default.temporaryDirectory.appendingPathComponent("aishot-toolbar-preview.png"))
                }
            }
            if withWarnings {
                window.shot.changeFont(size:32,bold:true)
                window.doTrimAll()
                precondition(window.styleControls?.shot === window.shot && window.shot.textFontSize == 32 && window.shot.textBold)
                window.shot.startText(at:CGPoint(x:10,y:200))
                precondition(window.saveButton?.keyEquivalent == "")
                window.shot.finishText(commit:false)
            }
            window.close()
        }
        print("PASS: all long-image toolbar controls fit at 640/900 points, with and without seam warnings")
        let invalid = EditorWindow(image: image, savePath: directory.appendingPathComponent("missing/result.png").path)
        invalid.isReleasedWhenClosed = false
        do {
            try invalid.writeResult()
            preconditionFailure("Saving to an unavailable directory must fail")
        } catch {
            precondition(invalid.shot.hasSel && invalid.shot.result() != nil)
        }
        invalid.close()
        print("PASS: editor writes exact pixels and reports write failure without discarding the image")
        exit(0)
    }
}
