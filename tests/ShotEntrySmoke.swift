import Cocoa

enum ShotEntrySmoke {
    static func run(_ window: ShotWindow) {
        setbuf(stdout, nil)
        window.shot.sel = CGRect(x: 60, y: 110, width: 550, height: 500)
        window.shot.hasSel = true; window.layoutBars()
        let before = window.shot.result()!.tiffRepresentation!
        let existingWindows = NSApp.windows.filter { $0.isVisible }.count
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            let stack = window.mainPill.subviews.first as! NSStackView
            let button = stack.views.compactMap { $0 as? NSButton }.first { $0.action == #selector(ShotWindow.doTranslate) }!
            button.performClick(nil)
            guard let panel = window.translationPanel else { preconditionFailure("Toolbar did not open translation") }
            precondition(window.isVisible && panel.window === window)
            precondition(NSApp.windows.filter { $0.isVisible }.count == existingWindows)
            precondition(!panel.frame.intersects(window.shot.sel))
            print("PASS: original screenshot window retained; no extra window; panel outside selection")
            var attempts = 0
            var timer: Timer?
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
                attempts += 1
                if attempts > 75 { print("FAIL: translation timed out"); exit(1) }
                panel.web.evaluateJavaScript("document.getElementById('status').textContent") { value, error in
                    guard let text = value as? String, text.hasPrefix("已翻译") || text.contains("未完成") else { return }
                    timer?.invalidate()
                    precondition(text == "已翻译 3 段", text)
                    panel.web.evaluateJavaScript("document.querySelectorAll('.row')[0].querySelector('button').click();JSON.stringify({count:document.querySelectorAll('.row').length,pinned:pinned,overflow:document.documentElement.scrollWidth>innerWidth})") { value, error in
                        print("UI: \(value ?? "nil"); error: \(String(describing:error))")
                        precondition(error == nil)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                            precondition(window.shot.translationRects.count == 2)
                            precondition(window.shot.translationRects.allSatisfy { $0.minY > 140 && $0.maxY < 225 })
                            precondition(window.shot.result()!.tiffRepresentation! == before, "Highlight changed screenshot export")
                            print("PASS: paragraph maps to both original lines; screenshot export unchanged")
                            let capture = Process(); capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                            capture.arguments = ["-x", "-l", String(window.windowNumber), "/tmp/aishot_inline_translation.png"]
                            capture.terminationHandler = { _ in DispatchQueue.main.async {
                                panel.web.evaluateJavaScript("pin(3,false);pinned") { _, _ in
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                        precondition(window.shot.translationRects.count == 1 && window.shot.translationRects[0].minY > 500)
                                        window.shot.onEditStarted?()
                                        precondition(window.translationPanel == nil && window.shot.translationRects.isEmpty && !window.mainPill.isHidden && !window.shot.readingTranslation)
                                        precondition(window.isVisible && window.shot.anns.isEmpty)
                                        print("PASS: third paragraph located; editing dismisses translation and restores tools")
                                        window.doOCR()
                                        precondition(window.resultPanel != nil && window.translationPanel == nil)
                                        window.closeResult()
                                        print("PASS: original OCR panel still opens and closes")
                                        NSApp.terminate(nil)
                                    }
                                }
                            } }
                            try! capture.run()
                        }
                    }
                }
            }
        }
    }
}
