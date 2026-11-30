import Cocoa
import WebKit

private final class TranslationBridge: NSObject, WKScriptMessageHandler {
    weak var owner: ScreenshotTranslationPanel?
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let action = body["action"] as? String else { return }
        owner?.handle(action, id: (body["id"] as? NSNumber)?.intValue)
    }
}

final class ScreenshotTranslationPanel: NSView, WKNavigationDelegate {
    let image: NSImage
    let web: WKWebView
    private let bridge = TranslationBridge()
    private let project: String
    private let target: String
    private var job: ShotTranslationJob?
    private var segments: [ShotTranslationSegment] = []
    private var translations: [Int: String] = [:]
    private var failures = Set<Int>()
    private var status = "正在识别截图…"
    private var ready = false
    private var busy = true
    private var closed = false
    var onClose: (() -> Void)?
    var onLocate: (([CGRect]) -> Void)?

    init(image: NSImage, frame: CGRect, project: String) {
        self.image = image
        self.project = project
        let config = (try? Data(contentsOf: URL(fileURLWithPath: project + "/config.json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        target = (config?["live_translate"] as? [String: Any])?["target_language"] as? String ?? "简体中文"
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.add(bridge, name: "shotTranslation")
        web = WKWebView(frame: .zero, configuration: configuration)
        super.init(frame: frame)
        bridge.owner = self
        wantsLayer = true; layer?.backgroundColor = NSColor.white.cgColor; layer?.cornerRadius = 8
        web.frame = bounds; web.autoresizingMask = [.width, .height]
        addSubview(web)
        web.navigationDelegate = self
        web.loadHTMLString(Self.html, baseURL: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    func stop() {
        closed = true; job?.cancel(); job = nil
        web.configuration.userContentController.removeScriptMessageHandler(forName: "shotTranslation")
        onLocate?([])
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { ready = true; publish() }
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(navigationAction.navigationType == .linkActivated ? .cancel : .allow)
    }
    func start() {
        guard let data = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: data), let image = bitmap.cgImage else {
            busy = false; status = "无法读取截图"; publish(); return
        }
        let task = ShotTranslationJob(); job = task
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let segments = ShotTranslationModel.segments(try ShotTranslationModel.recognize(image))
                DispatchQueue.main.async {
                    guard let self = self, !self.closed, self.job === task else { return }
                    self.segments = segments
                    if segments.isEmpty { self.busy = false; self.status = "未识别到文字"; self.publish(); return }
                    self.beginTranslation()
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self = self, !self.closed, self.job === task else { return }
                    self.busy = false; self.status = "识别失败，请重新截图"; self.publish()
                }
            }
        }
    }
    private func beginTranslation() {
        job?.cancel()
        let pending = segments.filter { translations[$0.id] == nil }
        let task = ShotTranslationJob(); job = task
        failures = []; busy = true
        status = "正在翻译 \(translations.count)/\(segments.count) 段"; publish()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            task.translate(pending, target: self.target, project: self.project) { values, errors in
                DispatchQueue.main.async { [weak self] in
                    guard let self = self, !self.closed, self.job === task else { return }
                    self.translations.merge(values) { _, new in new }; self.failures = errors
                    self.busy = self.translations.count + errors.count < self.segments.count
                    self.status = self.busy ? "正在翻译 \(self.translations.count)/\(self.segments.count) 段"
                        : (errors.isEmpty ? "已翻译 \(self.segments.count) 段" : "\(errors.count) 段未完成，请检查本地模型后重试")
                    self.publish()
                }
            }
        }
    }
    fileprivate func handle(_ action: String, id: Int?) {
        guard !closed else { return }
        switch action {
        case "locate", "hover":
            onLocate?(segments.first(where: { $0.id == id })?.rects ?? [])
        case "copy":
            let text = segments.compactMap { translations[$0.id] }.joined(separator: "\n\n")
            if !text.isEmpty { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string) }
        case "retry": if !busy && !failures.isEmpty { beginTranslation() }
        case "close": onClose?()
        default: break
        }
    }
    private func publish() {
        guard ready, !closed else { return }
        let rows: [[String: Any]] = segments.map { ["id": $0.id, "source": $0.source, "translation": translations[$0.id] ?? "",
            "failed": failures.contains($0.id)] }
        let payload: [String: Any] = ["rows": rows, "status": status, "target": target, "busy": busy,
            "canCopy": !translations.isEmpty, "canRetry": !busy && !failures.isEmpty]
        guard let data = try? JSONSerialization.data(withJSONObject: payload), let json = String(data: data, encoding: .utf8) else { return }
        web.evaluateJavaScript("render(\(json))", completionHandler: nil)
    }

    private static let html = """
    <!doctype html><html lang="zh-CN"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
    <style>
    *{box-sizing:border-box}body{margin:0;background:white;color:#20252b;font:14px -apple-system,'PingFang SC',sans-serif;letter-spacing:0}
    header{height:44px;display:flex;align-items:center;gap:8px;padding:0 14px;border-bottom:1px solid #e3e7ea;position:sticky;top:0;background:white;z-index:3}
    header strong{font-size:13px}#target{font-size:11px;color:#667078;flex:1;min-width:0;overflow-wrap:anywhere}
    button{border:0;background:transparent;color:#55616c;cursor:pointer;border-radius:4px;height:28px;min-width:28px;font:inherit;padding:0 5px}
    button:hover,button:focus-visible{background:#edf3f7}button:disabled{opacity:.3;cursor:default}#status{font-size:12px;color:#62726c;padding:12px 16px;border-bottom:1px solid #e3e7ea}
    main{padding:0 14px}.row{display:grid;grid-template-columns:30px minmax(0,1fr);gap:10px;padding:14px 4px;border-bottom:1px solid #dce1e5;scroll-margin-top:50px}
    .row.active{background:#fff7eb;box-shadow:inset 3px 0 #df6414}.number{font-size:12px;font-weight:600;font-variant-numeric:tabular-nums}.row.pinned .number{color:#a44810;background:#ffead5}
    .pair{min-width:0}.label{font-size:10px;font-weight:600;color:#7b8590;margin-bottom:5px}.source,.translation{white-space:pre-wrap;overflow-wrap:anywhere;line-height:1.6;user-select:text}
    .source{font-size:13px;color:#66717d}.translated{margin-top:10px}.translated .label{color:#36745a}.translation{font-size:15px;color:#20252b}.pending{color:#99a1a8}.failed{color:#ae402d}
    @media(min-width:640px){.pair{display:grid;grid-template-columns:minmax(0,1fr) minmax(0,1fr);gap:18px}.translated{margin-top:0;border-left:1px solid #e3e7ea;padding-left:18px}}
    </style><header><strong>对照译文</strong><span id="target"></span><button id="retry" title="重试未完成段落" aria-label="重试未完成段落" onclick="send('retry')" hidden>↻</button><button id="copy" title="复制译文" aria-label="复制译文" onclick="send('copy')" disabled>⧉</button><button title="关闭翻译" aria-label="关闭翻译" onclick="send('close')">×</button></header>
    <div id="status" role="status">正在识别截图…</div><main id="rows"></main>
    <script>
    var pinned=0;
    function send(action,id){webkit.messageHandlers.shotTranslation.postMessage({action:action,id:id||0});}
    function highlight(id){document.querySelectorAll('.row').forEach(function(r){r.classList.toggle('active',Number(r.dataset.id)===id);r.classList.toggle('pinned',Number(r.dataset.id)===pinned);r.querySelector('button').setAttribute('aria-pressed',String(Number(r.dataset.id)===pinned));});}
    function pin(id,reveal){pinned=pinned===id?0:id;highlight(pinned);send('locate',pinned);if(reveal){var r=document.getElementById('row-'+id);if(r)r.scrollIntoView({block:'nearest'});}}
    function render(data){
      document.getElementById('status').textContent=data.status;document.getElementById('target').textContent='→ '+data.target;
      document.getElementById('copy').disabled=!data.canCopy;document.getElementById('retry').hidden=!data.canRetry;
      data.rows.forEach(function(item){
        var row=document.getElementById('row-'+item.id);
        if(!row){row=document.createElement('section');row.className='row';row.id='row-'+item.id;row.dataset.id=item.id;
          row.innerHTML='<button class="number" type="button" aria-pressed="false"></button><div class="pair"><div><div class="label">原文</div><div class="source"></div></div><div class="translated"><div class="label">译文</div><div class="translation"></div></div></div>';
          var button=row.querySelector('button');button.textContent=String(item.id).padStart(2,'0');button.title='定位原文 '+item.id;button.setAttribute('aria-label',button.title);
          row.querySelector('.source').textContent=item.source;
          row.onmouseenter=function(){highlight(item.id);send('hover',item.id);};row.onmouseleave=function(){highlight(pinned);send('hover',pinned);};
          row.onclick=function(e){var selection=window.getSelection();if(e.target.closest('button')||!selection||selection.isCollapsed)pin(item.id,false);};document.getElementById('rows').appendChild(row);
        }
        var cell=row.querySelector('.translation');cell.textContent=item.translation||(item.failed?'此段未完成':'等待翻译…');cell.classList.toggle('pending',!item.translation&&!item.failed);cell.classList.toggle('failed',item.failed);
      });
    }
    </script></html>
    """
}
