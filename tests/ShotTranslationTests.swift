import Cocoa

@main
enum ShotTranslationTests {
    static func line(_ text: String, _ y: CGFloat, x: CGFloat = 0.1, width: CGFloat = 0.7) -> ShotTextLine {
        ShotTextLine(text: text, rect: CGRect(x: x, y: y, width: width, height: 0.03))
    }
    static func main() throws {
        let wrapped = ShotTranslationModel.segments([line("Read the original", 0.1), line("and its translation. Next sentence.", 0.14)])
        precondition(wrapped.count == 2 && wrapped[0].rects.count == 2 && wrapped[1].rects.count == 1)
        precondition(ShotTranslationModel.segments([line("First heading", 0.1), line("Second heading", 0.3)]).count == 2)
        precondition(ShotTranslationModel.segments([line("Left", 0.1, x: 0.1, width: 0.3), line("Right", 0.1, x: 0.6, width: 0.3)]).count == 2)
        precondition(ShotTranslationModel.segments([line("这里是第一句。这里是第二句。", 0.1)]).count == 2)
        let hyphen = ShotTranslationModel.segments([line("Transla-", 0.1), line("tion works.", 0.14)])
        precondition(hyphen[0].source == "Translation works." && hyphen[0].rects.count == 2)
        precondition(ShotTranslationModel.segments([]).isEmpty)
        let reordered = try ShotTranslationModel.decode("{\"translations\":[{\"id\":2,\"text\":\"二\"},{\"id\":1,\"text\":\"一\"}]}", ids: [1, 2])
        precondition(reordered[1] == "一" && reordered[2] == "二")
        for invalid in ["{\"translations\":[{\"id\":1,\"text\":\"一\"}]}",
                        "{\"translations\":[{\"id\":1,\"text\":\"一\"},{\"id\":1,\"text\":\"二\"}]}",
                        "{\"translations\":[{\"id\":1,\"text\":\"一\"},{\"id\":9,\"text\":\"九\"}]}"] {
            do { _ = try ShotTranslationModel.decode(invalid, ids: [1, 2]); preconditionFailure("Invalid IDs accepted") }
            catch {}
        }
        let task = ShotTranslationJob(); task.cancel()
        var called = false
        task.translate(wrapped, target: "简体中文", project: "/missing") { _, _ in called = true }
        precondition(!called && task.cancelled)
        print("PASS: geometry, paragraphs, columns, Chinese, hyphenation, empty OCR, reordered IDs, invalid responses, cancellation")
        if CommandLine.arguments.contains("--fixture") {
            _ = NSApplication.shared
            let size = NSScreen.main!.frame.size, image = NSImage(size: NSScreen.main!.frame.size)
            image.lockFocusFlipped(true)
            NSColor(white: 0.94, alpha: 1).setFill(); CGRect(origin: .zero, size: size).fill()
            NSColor.white.setFill(); CGRect(x: 60, y: 110, width: 550, height: 500).fill()
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 23), .foregroundColor: NSColor.black]
            "Read the original paragraph".draw(at: CGPoint(x: 90, y: 150), withAttributes: attrs)
            "and compare its translation.".draw(at: CGPoint(x: 90, y: 185), withAttributes: attrs)
            "Click a sentence to locate it.".draw(at: CGPoint(x: 90, y: 330), withAttributes: attrs)
            "Save a word to your dictionary.".draw(at: CGPoint(x: 90, y: 520), withAttributes: attrs)
            image.unlockFocus()
            let bitmap = NSBitmapImageRep(data: image.tiffRepresentation!)!
            try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "/tmp/aishot_translation_fixture.png"))
        }
    }
}
