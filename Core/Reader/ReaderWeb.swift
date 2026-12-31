import Foundation
import CryptoKit
import WebKit

@MainActor
final class ReaderWeb: NSObject, WKURLSchemeHandler, WKScriptMessageHandlerWithReply, WKNavigationDelegate {
    private let url: URL
    private let html: String
    var onViewport: (String) -> Void = { _ in }
    var onScroll: (Double) -> Void = { _ in }
    private(set) var offset: Int?
    var onLink: (String) -> Void = { _ in }
    var onTurn: (Int) -> Void = { _ in }
    private(set) var selectionStart: Int?
    private(set) var content = ""
    var onBounds: (SelectionBounds?) -> Void = { _ in }
    var onSelection: (String) -> Void = { _ in }
    private(set) var before = ""
    private(set) var after = ""
    var onText: (String) -> Void = { _ in }
    var onFailure: () -> Void = {}
    var active: () -> Bool = { true }
    weak var web: WKWebView?
    private var alive = true
    private(set) var currentChapter: Int
    var neighbor: ((Int) async throws -> Chapter)?
    var onCross: (Int, Double) -> Void = { _, _ in }
    private var neighbors = Set<Int>()
    private var windowTask: Task<Void, Never>?

    init(bookID: String, chapter: Chapter, fraction: Double, fontSize: Double,
         offset: Int? = nil, layout: TextLayout? = nil, context: LocatorText? = nil, chapterCount: Int? = nil) {
        self.offset = offset
        currentChapter = chapter.chapter
        let options = layout ?? TextLayout(font: fontSize)
        url = URL(string: "lantai-reader://reader/\(bookID)/\(chapter.chapter)/\(UUID().uuidString)")!
        let source = Data(chapter.html.utf8).base64EncodedString()
        let palette = Annotation.palette.enumerated().map { index, color in
            "::highlight(mark\(index)){background:\(color)66}"
        }.joined(separator: "\n")
        var observeViewport = ""
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["M6_RUN"] != nil {
            observeViewport = """
                let settled;
                function updateViewport() {
                    clearTimeout(settled);
                    send({viewport:''});
                    settled=setTimeout(()=>{
                        for(const p of main.querySelectorAll('p')) {
                            const box=p.getBoundingClientRect();
                            if(box.bottom<=12 || box.top>=innerHeight || box.right<=0 || box.left>=innerWidth) continue;
                            const line=p.textContent.trim();
                            if(!line.startsWith('标记 ')) continue;
                            send({viewport:line.slice(0,72)});
                            return;
                        }
                        send({viewport:''});
                    },240);
                }
                addEventListener('scroll',updateViewport);
                addEventListener('resize',updateViewport);
                updateViewport();
                """
        }
        #endif
        html = """
            <!doctype html><html><head><meta charset="utf-8">
            <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'nonce-reader'; style-src 'unsafe-inline'; img-src data:; font-src data:; base-uri 'none'; form-action 'none'">
            <meta name="viewport" content="width=device-width, initial-scale=1">
            <style>
            html{overflow-anchor:none}
            main{display:flow-root}main[hidden]{display:none}
            body{margin:16px auto;padding:0 16px;max-width:38em;background:#f2eee3;color:#20201c;
                 font:\(fontSize)px/1.85 Georgia,serif;overflow-wrap:anywhere}
            \(palette)
            ::highlight(found){background:#ffb355;color:#121313}
            p{margin:var(--gap) 0;text-indent:var(--indent)}img{max-width:100%;height:auto}
            @media(prefers-color-scheme:dark){body{background:#121313;color:#e9e5db}}
            ::highlight(marked){background:#ffe78d;color:#20201c}
            ::highlight(underlined){text-decoration:underline 2px #C9A24B}
            ::highlight(spoken){background:#C9A24B;color:#121313}
            </style></head><body><main></main><script nonce="reader">
            const send = data => webkit.messageHandlers.reader.postMessage(data);
            const sourceDocument = document.implementation.createHTMLDocument("");
            sourceDocument.documentElement.innerHTML = new TextDecoder().decode(Uint8Array.from(atob('\(source)'), c=>c.charCodeAt(0)));
            const initialOffset = \(offset.map(String.init) ?? "null");
            \(TextLayout.javascript)
            const allowed = new Set('p div h1 h2 h3 h4 h5 h6 b i em strong blockquote ruby rt br hr ul li ol span pre code img section sup sub'.split(' '));
            let remainingNodes=120000;
            function copy(node,parent,depth=0) {
                if(depth>256 || --remainingNodes<0) {
                    throw new Error('Chapter limit');
                }
                if(node.nodeType===3) {
                    parent.append(document.createTextNode(node.textContent));
                    return;
                }
                if(node.nodeType!==1 || ['head','title','script','style','iframe','object','template','link','meta'].includes(node.localName)) return;
                let to = parent;
                if(node.localName==='image') {
                    const src = node.getAttribute('xlink:href') || node.getAttribute('href') || '';
                    if(/^data:image\\/(png|jpeg|gif|webp|avif);base64,/i.test(src)) {
                        const image = document.createElement('img');
                        image.src = src;
                        parent.append(image);
                    }
                    return;
                }
                if(node.localName==='a') {
                    const href=node.getAttribute('href')||'';
                    to=document.createElement('span');
                    if(node.id || node.name) to.dataset.anchor=node.id || node.name;
                    parent.append(to);
                    if(href && !href.includes(':') && !href.startsWith('/')) {
                        to.setAttribute('role','link');
                        to.style.textDecoration='underline';
                        to.addEventListener('click',e=>{
                            e.stopPropagation();
                            if(href.startsWith('#')) {
                                try { jumpFragment(decodeURIComponent(href.slice(1))); } catch {}
                            } else send({link:href});
                        });
                    }
                }
                if(allowed.has(node.localName)) {
                    to = document.createElement(node.localName);
                    if(node.localName==='img') {
                        const src = node.getAttribute('src') || '';
                        if(!/^data:image\\/(png|jpeg|gif|webp|avif);base64,/i.test(src)) return;
                        to.src = src;
                    }
                    if(node.id) to.dataset.anchor=node.id;
                    to.className = node.getAttribute('class') || '';
                    if(node.hasAttribute('style')) to.dataset.bookStyle=safeStyle(node.style);
                    parent.append(to);
                }
                for(const child of node.childNodes) copy(child,to,depth+1);
                if(['p','br','h1','h2','h3'].includes(node.localName)) to.append(document.createTextNode('\\n'));
            }
            let main = document.querySelector('main');
            let currentChapter = \(chapter.chapter);
            const chapterCount = \(chapterCount.map(String.init) ?? "null");
            main.dataset.chapter=currentChapter;
            main.chapterStyles=stylesFor(sourceDocument,currentChapter);
            \(ChapterWindow.javascript)
            try {
                for(const child of sourceDocument.body.childNodes) copy(child,main);
            } catch(error) {
                send({error:true});
                throw error;
            }
            indexText();
            const height = () => layout.columns ? Math.max(0,main.scrollWidth-main.clientWidth) : Math.max(0,document.documentElement.scrollHeight-innerHeight);
            let ratio = \(fraction);
            let restoredY = null;
            function restore() {
                // A quote at the first character must not shift a chapter-start restoration
                // down to the first line's text inset and publish a synthetic scroll.
                if(offset===null || (offset===0 && ratio===0) || !place(offset)) {
                    if(layout.columns) main.scrollLeft=ratio*height();
                    else scrollTo(0,chapterTop()-16+ratio*localSpan());
                }
                restoredY=distance();

            }
            function spokenRange(start,end) {
                if (!CSS.highlights) return false;
                CSS.highlights.delete('spoken');
                if (start >= end) return false;
                const walker = document.createTreeWalker(main,NodeFilter.SHOW_TEXT);
                const range = document.createRange();
                let offset = 0;
                for(let node = walker.nextNode(); node; node = walker.nextNode()) {
                    let limit = offset + node.length;
                    if(start >= offset && start < limit) range.setStart(node,start-offset);
                    if(end <= limit) {
                        range.setEnd(node,end-offset);
                        CSS.highlights.set('spoken',new Highlight(range));
                        const bounds = range.getBoundingClientRect();
                        if(layout.columns) place(start);
                        else if(bounds.bottom > innerHeight || bounds.top < 0) scrollBy(0,bounds.top-innerHeight/3);
                        restoredY=distance();
                        return true;
                    }
                    offset = limit;
                }
                return false;
            }
            function locate(note) {
                const text=main.textContent, quote=note.textHighlight;
                if(!quote) return null;
                const before=note.textBefore||'', after=note.textAfter||'';
                let start=-1;
                for(let i=text.indexOf(quote); i>=0; i=text.indexOf(quote,i+1)) {
                    if(!text.slice(Math.max(0,i-before.length),i).endsWith(before) ||
                       !text.startsWith(after,i+quote.length)) continue;
                    if(start!==-1) return null;
                    start=i;
                }
                if(start<0) return null;
                const walker=document.createTreeWalker(main,NodeFilter.SHOW_TEXT);
                const range=document.createRange();
                let offset=0;
                for(let node=walker.nextNode();node;node=walker.nextNode()) {
                    const end=offset+node.length;
                    if(start>=offset && start<end) range.setStart(node,start-offset);
                    if(start+quote.length<=end) {
                        range.setEnd(node,start+quote.length-offset);
                        return range;
                    }
                    offset=end;
                }
                return null;
            }
            function paint(notes,focus) {
                if(!CSS.highlights) return false;
                const marked=new Highlight(), underlined=new Highlight();
                const colors=\(Annotation.palette);
                const groups=colors.map(()=>new Highlight());
                let found=!focus;
                for(const note of notes) {
                    const range=locate(note);
                    if(!range) continue;
                    const index=colors.indexOf((note.color || '').toUpperCase());
                    (note.marker==='UNDERLINE'?underlined:index<0?marked:groups[index]).add(range);
                    if(focus && note.id===focus) {
                        found=true;
                        if(layout.columns) {
                            const node=nodes.find(item=>item.n===range.startContainer);
                            if(node && place(node.start+range.startOffset)) report(node.start+range.startOffset);
                        } else {
                            landingLocked=false;
                            scrollBy(0,range.getBoundingClientRect().top-innerHeight/3);
                        }
                    }
                }
                groups.forEach((group,i)=>CSS.highlights.set('mark'+i,group));
                CSS.highlights.set('marked',marked);
                CSS.highlights.set('underlined',underlined);
                return found;
            }
            function resizeFont(size) {
                applyLayout({...layout,font:size});
            }
            const quote=\(context?.script ?? "null");
            if(quote) {
                const range=locate({textBefore:quote.before,textHighlight:quote.highlight,textAfter:quote.after});
                const start=range && nodes.find(item=>item.n===range.startContainer);
                offset=start?start.start+range.startOffset:null;
            }
            applyLayout(\(options.script));
            addEventListener('load',async ()=>{
                await document.fonts.ready;
                restore();
                if([...document.images].some(img=>!img.naturalWidth)) send({error:true});
                if(!layout.columns && (chapterCount===null || currentChapter<chapterCount)) {
                    pendingLanding={chapter:currentChapter,offset,ratio,y:distance()};
                }
                if(offset===null) offset=capture();
                windowLoaded=true;
                \(observeViewport)
                send({text:main.textContent,offset});
                let viewportWidth=innerWidth;
                addEventListener('resize',()=>{
                    // A status update can change only the viewport height during a drag.
                    if(innerWidth===viewportWidth && !layout.columns) return;
                    viewportWidth=innerWidth;
                    landingLocked=navigator.maxTouchPoints>0;
                    restore();
                    if(pendingLanding && pendingLanding.chapter===currentChapter) {
                        pendingLanding={...pendingLanding,y:distance()};
                    }
                });
                // WKWebView can reset scrollY after adding a preceding chapter during navigation.
                // Until the first interaction keep the requested chapter at the reading edge.
                landingLocked=navigator.maxTouchPoints>0;
                for(const event of ['touchstart','pointerdown','wheel','keydown']) {
                    addEventListener(event,()=>{landingLocked=false},{capture:true,passive:true});
                }
                addEventListener('scroll',()=>{
                    if(layout.columns || !height() || Math.abs(distance()-restoredY)<1) return;
                    const previous=main.previousElementSibling;
                    if(landingLocked && previous?.matches('main')) {
                        const shift=Math.abs(distance()-restoredY);
                        const extent=chapterTop()-previous.getBoundingClientRect().top-scrollY;
                        if(main.getBoundingClientRect().top>32 || Math.abs(shift-extent)<2) {
                            scrollTo(0,restoredY);
                            return;
                        }
                    }
                    // Opening a quotation or reflowing the same paragraph can move the
                    // native scroll view. Keep the server anchor until actual navigation.
                    if(landingLocked) return;
                    if(switchChapter()) return;
                    report(capture());
                });
                function selectionBounds() {
                    const selection=getSelection();
                    if(!selection.rangeCount || selection.isCollapsed) return;
                    const range=selection.getRangeAt(0);
                    if(!main.contains(range.commonAncestorContainer)) return;
                    // DOM order identifies the spoken start even when later columns begin higher.
                    const lines=Array.from(range.getClientRects()).filter(r=>r.width>0 && r.height>0);
                    const visible=lines.filter(r=>r.right>0 && r.left<innerWidth && r.bottom>0 && r.top<innerHeight);
                    if(!visible.length) return send({top:-1,bottom:-1});
                    const top=visible.reduce((y,r)=>Math.min(y,r.top),innerHeight);
                    const bottom=visible.reduce((y,r)=>Math.max(y,r.bottom),0);
                    const anchor=visible[0]===lines[0] ? lines[0].top/innerHeight : null;
                    send({top:top/innerHeight,bottom:bottom/innerHeight,anchor});
                }
                addEventListener('scroll',selectionBounds);
                addEventListener('resize',selectionBounds);
                document.addEventListener('selectionchange',()=>{
                    const selection=getSelection();
                    if(!selection.rangeCount || selection.isCollapsed) return send({selection:''});
                    const range=selection.getRangeAt(0);
                    if(!main.contains(range.commonAncestorContainer)) return send({selection:''});
                    const prefix=document.createRange();
                    prefix.selectNodeContents(main);
                    prefix.setEnd(range.startContainer,range.startOffset);
                    const start=prefix.toString().length;
                    const end=start+range.toString().length;
                    send({start,end});
                    selectionBounds();
                });
            });
            </script></body></html>
            """
    }

    func clearSelection(_ confirmed: @escaping () -> Void = {}) {
        guard let web, alive, active() else { return }
        let page = currentChapter
        web.evaluateJavaScript("""
            (() => {
                const selection = getSelection();
                selection.removeAllRanges();
                return selection.rangeCount === 0 && selection.toString() === "";
            })()
            """) { [weak self] result, error in
                guard let self, self.alive, self.active(), self.currentChapter == page else { return }
                guard error == nil, result as? Bool == true else {
                    self.onFailure()
                    return
                }
                self.selectionStart = nil
                self.before = ""
                self.after = ""
                self.onBounds(nil)
                self.onSelection("")
                confirmed()
            }
    }

    func makeView(frame: CGRect = CGRect(x: 0, y: 0, width: 390, height: 844)) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(self, forURLScheme: "lantai-reader")
        config.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: "reader")
        let view = WKWebView(frame: frame, configuration: config)
        web = view
        view.navigationDelegate = self
        view.load(URLRequest(url: url))
        return view
    }

    func visibleOffset() async throws -> Int {
        guard alive, active(), let web else { throw CancellationError() }
        let page = currentChapter
        let result = try await web.evaluateJavaScript("capture() ?? 0")
        guard alive, active(), page == currentChapter, let value = result as? Int,
            (0..<content.utf16.count).contains(value) else { throw CancellationError() }
        return value
    }

    func find(_ query: String) async throws -> Bool {
        guard alive, active(), let web, !query.isEmpty else { throw CancellationError() }
        let found = try await web.callAsyncJavaScript("return findText(query)",
            arguments: ["query": query], in: nil, contentWorld: .page)
        guard alive, active() else { throw CancellationError() }
        return found as? Bool == true
    }

    func jump(fragment: String) async throws -> Bool {
        guard alive, active(), let web, !fragment.isEmpty else { throw CancellationError() }
        let page = currentChapter
        let result = try await web.callAsyncJavaScript("return currentChapter===page && jumpFragment(name)",
            arguments: ["page": page, "name": fragment], in: nil, contentWorld: .page)
        guard alive, active(), currentChapter == page else { throw CancellationError() }
        return result as? Bool == true
    }

    func locate(_ hit: ChapterHit) async throws -> Bool {
        guard alive, active(), let web, currentChapter == hit.id, hit.matches(content) else { return false }
        let placed = try await web.callAsyncJavaScript(
            "return currentChapter===chapter && findText(query,at)",
            arguments: ["chapter": hit.id, "query": hit.query, "at": hit.offset],
            in: nil, contentWorld: .page)
        guard alive, active(), currentChapter == hit.id else { throw CancellationError() }
        return placed as? Bool == true
    }

    func paint(_ notes: [Annotation], focus: String?) async throws -> Bool {
        guard let web, alive, active() else { throw CancellationError() }
        let items = try JSONSerialization.jsonObject(with: JSONEncoder().encode(notes))
        let value = try await web.callAsyncJavaScript("return paint(items,focus)",
            arguments: ["items": items, "focus": focus ?? ""], in: nil, contentWorld: .page)
        guard alive, active() else { throw CancellationError() }
        return value as? Bool == true
    }

    func warmWindow() {
        guard let neighbor, let web, active(), alive else { return }
        windowTask?.cancel()
        let here = currentChapter
        neighbors = neighbors.filter { abs($0 - here) <= 1 }
        neighbors.insert(here)
        windowTask = Task { [weak self, weak web] in
            for n in [here + 1, here - 1] where n > 0 {
                guard let self, let web, alive, active(), currentChapter == here,
                    !Task.isCancelled else { return }
                if neighbors.contains(n) { continue }
                do {
                    let chapter = try await neighbor(n)
                    guard chapter.chapter == n, alive, active(), currentChapter == here,
                        !Task.isCancelled else { return }
                    let result = try await web.callAsyncJavaScript(
                        "return await addChapter(source,n,here)",
                        arguments: ["source": chapter.html, "n": n, "here": here],
                        in: nil, contentWorld: .page)
                    if result as? Bool == true, currentChapter == here {
                        neighbors.insert(n)
                    }
                } catch {
                    // Explicit page turns still fetch and expose errors through the normal retry UI.
                    continue
                }
            }
        }
    }

    func close() {
        windowTask?.cancel()
        neighbor = nil
        onCross = { _, _ in }
        alive = false
        onText = { _ in }
        onBounds = { _ in }
        onSelection = { _ in }
        onFailure = {}
        onViewport = { _ in }
        onScroll = { _ in }
        onTurn = { _ in }
        onLink = { _ in }
        active = { false }
        web?.stopLoading()
        web?.configuration.userContentController.removeScriptMessageHandler(
            forName: "reader", contentWorld: .page)
    }

    func webView(
        _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        decisionHandler(
            navigationAction.request.url == url && navigationAction.targetFrame?.isMainFrame == true
                ? .allow : .cancel)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { onFailure() }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard alive, active(), task.request.url == url, task.request.httpMethod == "GET" else {
            task.didFailWithError(Failure.denied)
            return
        }
        let data = Data(html.utf8)
        task.didReceive(
            URLResponse(
                url: url, mimeType: "text/html", expectedContentLength: data.count, textEncodingName: "utf-8")
        )
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}

    func userContentController(
        _ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
        replyHandler: @escaping (Any?, String?) -> Void
    ) {
        guard alive, active(), message.frameInfo.isMainFrame, message.frameInfo.request.url == url,
            message.webView === web, let body = message.body as? [String: Any]
        else {
            replyHandler(nil, "Invalid reader")
            return
        }
        if let n = body["chapter"] as? Int, let text = body["text"] as? String,
            let ratio = body["ratio"] as? Double, (0...1).contains(ratio),
            neighbors.contains(n), abs(n - currentChapter) == 1
        {
            currentChapter = n
            content = text
            offset = body["offset"] as? Int
            selectionStart = nil
            onBounds(nil)
            onSelection("")
            onCross(n, ratio)
            warmWindow()
        } else if let page = body["landed"] as? Int, page == currentChapter {
            offset = body["offset"] as? Int
        } else if body["warm"] as? Bool == true {
            warmWindow()
        } else if body["chapter"] != nil {
            replyHandler(nil, "Unexpected chapter")
            return
        } else if let ratio = body["ratio"] as? Double, (0...1).contains(ratio) {
            offset = body["offset"] as? Int
            onScroll(ratio)
        } else if let marker = body["viewport"] as? String {
            onViewport(marker)
        } else if let link = body["link"] as? String, link.utf8.count <= 1024 {
            onLink(link)
        } else if let step = body["turn"] as? Int, (-1...1).contains(step) {
            onTurn(step)
        } else if let top = body["top"] as? Double, let bottom = body["bottom"] as? Double,
            top.isFinite, bottom.isFinite, bottom >= top
        {
            let anchor = (body["anchor"] as? Double).flatMap { (0...1).contains($0) ? $0 : nil }
            onBounds(bottom < 0 || top > 1 ? nil : SelectionBounds(top: top, bottom: bottom, anchor: anchor))
        } else if let start = body["start"] as? Int, let end = body["end"] as? Int,
            start >= 0, end > start, end <= content.utf16.count,
            let range = Range(NSRange(location: start, length: end - start), in: content)
        {
            selectionStart = start
            before = String(content[..<range.lowerBound].suffix(40))
            after = String(content[range.upperBound...].prefix(40))
            onSelection(String(content[range]))
        } else if body["selection"] as? String == "" {
            selectionStart = nil
            before = ""
            after = ""
            onBounds(nil)
            onSelection("")
        } else if let text = body["text"] as? String {
            content = text
            offset = body["offset"] as? Int
            onText(text)
            warmWindow()
        } else if body["error"] as? Bool == true {
            onFailure()
        } else {
            replyHandler(nil, "Unsupported")
            return
        }
        replyHandler(true, nil)
    }
}

extension ReaderWeb {
    static func searchableText(_ chapter: Chapter) async throws -> String {
        let host = ReaderWeb(bookID: "search", chapter: chapter, fraction: 0, fontSize: 18)
        var loaded: String?
        var failed = false
        host.onText = { loaded = $0 }
        host.onFailure = { failed = true }
        let view = host.makeView()
        defer {
            host.close()
            withExtendedLifetime(view) {}
        }
        for _ in 0..<200 {
            try Task.checkCancellation()
            if let loaded { return loaded }
            if failed { throw Failure.invalid }
            try await Task.sleep(for: .milliseconds(40))
        }
        throw Failure.offline
    }
}

struct ChapterHit: Equatable {
    let id: Int
    let offset: Int
    let query, excerpt: String
    private let digest: Data

    init?(chapter: Int, text: String, query: String) {
        guard let hit = Self.batch(chapter: chapter, text: text, query: query, limit: 1).first else {
            return nil
        }
        self = hit
    }

    private init(chapter: Int, offset: Int, query: String, excerpt: String, digest: Data) {
        id = chapter
        self.offset = offset
        self.query = query
        self.excerpt = excerpt
        self.digest = digest
    }

    func matches(_ text: String) -> Bool {
        digest == Data(SHA256.hash(data: Data(text.utf8)))
    }

    static func batch(chapter: Int, text: String, query: String, from offset: Int = 0,
                      limit: Int = 100) -> [ChapterHit] {
        let source = text as NSString
        guard !query.isEmpty, limit > 0, (0..<source.length).contains(offset) else { return [] }
        let digest = Data(SHA256.hash(data: Data(text.utf8)))
        var hits = [ChapterHit]()
        var start = offset
        while start < source.length && hits.count < limit {
            let search = NSRange(location: start, length: source.length - start)
            let range = source.range(of: query, options: .literal, range: search)
            guard range.location != NSNotFound, range.length > 0 else { break }
            start = NSMaxRange(range)
            guard let span = Range(range, in: text) else { continue }
            let excerpt = String(text[..<span.lowerBound].suffix(18)) + String(text[span].prefix(80))
                + String(text[span.upperBound...].prefix(24))
            hits.append(ChapterHit(chapter: chapter, offset: range.location, query: query,
                                   excerpt: excerpt, digest: digest))
        }
        return hits
    }
}
