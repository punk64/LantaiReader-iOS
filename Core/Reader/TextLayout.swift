import Foundation

struct TextLayout: Codable, Equatable {
    var font = 18.0
    var spacing = 1.85
    var width = 38.0
    var family = 0
    var theme = 0
    var gap = 1
    var indent = true
    var original = false
    var reverse = false
    var taps = true
    var columns = 0

    private var sortedEncoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return encoder
    }

    var script: String {
        guard let bytes = try? sortedEncoder.encode(self) else { return "{}" }
        return String(decoding: bytes, as: UTF8.self)
    }

    static let javascript = #"""
        function stylesFor(doc,n) {
            const scope='main[data-chapter="'+n+'"]';
            const rules=[];
            for(const style of doc.querySelectorAll('style')) {
                const sheet=new CSSStyleSheet();
                try { sheet.replaceSync(style.textContent); } catch { continue; }
                for(const rule of sheet.cssRules) {
                    if(rule.type===CSSRule.FONT_FACE_RULE) {
                        const src=rule.style.getPropertyValue('src');
                        if(/^url\(["']?data:font\/(woff2?|ttf|otf);base64,[a-z0-9+/=]+["']?\)(\s+format\(["']?[a-z0-9-]+["']?\))?$/i.test(src)) {
                            rules.push(rule.cssText);
                        }
                        continue;
                    }
                    if(rule.type!==CSSRule.STYLE_RULE) continue;
                    const declaration=safeStyle(rule.style);
                    for(const raw of rule.selectorText.split(',')) {
                        const selector=raw.trim().replace(/^(?:html\s+)?body(?:\s+|$)/,'');
                        if(!/^[\w.# >+~-]{0,120}$/.test(selector) || /^[>+~]/.test(selector)) continue;
                        const scoped=selector.replace(/#([a-zA-Z0-9_-]+)/g,'[data-anchor="$1"]');
                        rules.push(scope+' '+scoped+'{'+declaration+'}');
                    }
                }
            }
            return rules;
        }
        function applyBookStyles() {
            const blocks=[...document.querySelectorAll('body > main')];
            const css=layout.original?blocks.flatMap(b=>b.chapterStyles).join('\n'):'';
            if(author.textContent!==css) author.textContent=css;
            for(const block of blocks) {
                if(block.showOriginal===layout.original) continue;
                block.showOriginal=layout.original;
                for(const element of block.querySelectorAll('[data-book-style]')) {
                    element.style.cssText=layout.original?element.dataset.bookStyle:'';
                }
            }
        }
        function safeStyle(input) {
            const clean = document.createElement('span').style;
            for(const key of input) {
                if(!/^(font(-family|-style|-size|-weight)?|color|background-color|text-(align|indent|decoration)|line-height|letter-spacing|margin-(top|bottom)|white-space)$/.test(key)) continue;
                const value=input.getPropertyValue(key);
                if(!/url\s*\(/i.test(value)) clean.setProperty(key,value);
            }
            return clean.cssText;
        }
        const author = document.createElement('style');
        document.head.append(author);
        let offset = initialOffset, layout, lastQuery='', lastHit=-1, hingeGap = 0;
        let nodes=[], textLength=0;
        function indexText() {
            const walker=document.createTreeWalker(main,NodeFilter.SHOW_TEXT);
            for(let n=walker.nextNode();n;n=walker.nextNode()) {
                if(n.length) nodes.push({n,start:textLength,end:textLength+n.length});
                textLength+=n.length;
            }
        }
        function textRange(start,end) {
            const a=nodes.find(x=>x.end>start), b=nodes.find(x=>x.end>=end);
            if(!a || !b || start<0 || end<=start) return null;
            const range=document.createRange();
            range.setStart(a.n,start-a.start);
            range.setEnd(b.n,end-b.start);
            return range;
        }
        function capture() {
            for(const y of [12,28,48,88,150]) {
                const x=Math.max(20,main.getBoundingClientRect().left+24);
                const caret=document.caretRangeFromPoint(x,y);
                const item=nodes.find(x=>x.n===caret?.startContainer);
                if(!item) continue;
                const at=Math.max(item.start,Math.min(item.end-1,item.start+caret.startOffset));
                // A caret between paragraphs can point at the preceding, off-screen line.
                const box=textRange(at,at+1)?.getClientRects()[0];
                if(box && box.bottom>12 && box.top<innerHeight) return at;
            }
            return null;
        }
        function place(at) {
            const range=textRange(at,at+1);
            const box=range?.getClientRects()[0];
            if(!box) return false;
            if(layout.columns) {
                const x=box.left+main.scrollLeft-main.getBoundingClientRect().left;
                main.scrollLeft=Math.floor(x/main.clientWidth)*main.clientWidth;
            } else {
                scrollBy(0,box.top-12);
            }
            return true;
        }
        function applyLayout(next) {
            if(JSON.stringify(layout)===JSON.stringify(next)) return;
            if(windowLoaded) {
                pendingLanding=null;
                landingLocked=navigator.maxTouchPoints>0;
            }
            layout=next;
            const body=document.body.style;
            body.fontSize=next.font+'px';
            body.lineHeight=String(next.spacing);
            body.maxWidth=next.width+'em';
            body.fontFamily=['Georgia,serif','system-ui','ui-rounded','monospace'][next.family];
            body.background=['','#fff','#dbe8d6','#121313'][next.theme];
            body.color=['','#20201c','#20201c','#e9e5db'][next.theme];
            main.style.setProperty('--gap',[0.3,0.9,1.5][next.gap]+'em');
            main.style.setProperty('--indent',next.indent?'2em':'0');
            main.style.columnCount=next.columns || 'auto';
            main.style.columnGap=(next.columns === 2 && hingeGap > 0) ? hingeGap + 'px' : '0px';
            main.style.columnFill='auto';
            main.style.height=next.columns?'calc(100dvh - 34px)':'auto';
            main.style.overflow=next.columns?'hidden':'visible';
            configureWindow();
            restore();
            if(continuous && windowLoaded) send({warm:true});
            const page=main, anchor=offset, y=distance();
            document.fonts.ready.then(()=>{
                if(layout===next && main===page && offset===anchor && distance()===y) restore();
            });
        }
        function setHingeGap(px) {
            const next = Math.max(0, Number(px) || 0);
            if(hingeGap === next) return;
            hingeGap = next;
            if(layout) {
                main.style.columnGap=(layout.columns === 2 && hingeGap > 0) ? hingeGap + 'px' : '0px';
                restore();
            }
        }
        function jumpFragment(name) {
            const targets=[...main.querySelectorAll('[data-anchor]')].filter(el=>el.dataset.anchor===name);
            if(targets.length!==1) return false;
            const el=targets[0];
            const node=nodes.find(item=>el.contains(item.n) ||
                Boolean(el.compareDocumentPosition(item.n)&Node.DOCUMENT_POSITION_FOLLOWING));
            if(node && place(node.start)) {
                report(node.start);
                return true;
            }
            el.scrollIntoView({block:'start',inline:'start'});
            report(capture());
            return true;
        }
        function findText(query,exact=null) {
            if(!query) return false;
            const text=main.textContent;
            if(exact!==null && !text.startsWith(query,exact)) return false;
            let at=exact??text.indexOf(query,lastQuery===query?lastHit+1:0);
            if(at<0 && exact===null) at=text.indexOf(query);
            if(at<0) return false;
            lastHit=at;
            lastQuery=query;
            const range=textRange(at,at+query.length);
            if(!range || !place(at)) return false;
            if(CSS.highlights) CSS.highlights.set('found',new Highlight(range));
            report(at);
            return true;
        }
        function distance() {
            return layout.columns?main.scrollLeft:scrollY;
        }
        function report(at) {
            pendingLanding=null;
            offset=at;
            restoredY=distance();
            ratio=localRatio();
            send({ratio,offset});
        }
        function stepColumn(step) {
            if(!layout.columns || !getSelection().isCollapsed || ![1,-1].includes(step)) return false;
            if(step>0?distance()>=height()-1:distance()<=1) return false;
            main.scrollLeft+=step*main.clientWidth;
            report(capture());
            return true;
        }
        let edge=0, startY=0, startX=null, suppress=false;
        document.addEventListener('touchstart',event=>{
            pendingLanding=null;
            suppress=!getSelection().isCollapsed;
            edge=layout.columns || event.touches.length!==1 ? 0 : distance()>=height()-1?1:distance()<=1?-1:0;
            startY=event.touches[0].clientY;
            startX=layout.columns && event.touches.length===1 ? event.touches[0].clientX : null;
        },{passive:true});
        document.addEventListener('touchend',event=>{
            if(!suppress && getSelection().isCollapsed && edge && event.changedTouches.length===1
                && (startY-event.changedTouches[0].clientY)*edge>80) send({turn:edge});
            if(!suppress && startX!==null && event.changedTouches.length===1 && getSelection().isCollapsed) {
                const dx=startX-event.changedTouches[0].clientX;
                const dy=startY-event.changedTouches[0].clientY;
                if(Math.abs(dx)>Math.max(48,Math.abs(dy))) {
                    const step=Math.sign(dx)*(layout.reverse?-1:1);
                    if(!stepColumn(step)) send({turn:step});
                    suppress=true;
                }
            }
            startX=null;
            edge=0;
        },{passive:true});
        document.addEventListener('click',event=>{
            if(suppress) {suppress=false;return;}
            if(!getSelection().isCollapsed || event.target.closest('a')) return;
            const side=event.clientX/innerWidth;
            if(side>0.3 && side<0.7) {send({turn:0});return;}
            if(!layout.taps) return;
            const step=(side<0.5?-1:1)*(layout.columns && layout.reverse?-1:1);
            if(step>0?distance()>=height()-1:distance()<=1) {send({turn:step});return;}
            if(layout.columns) {
                stepColumn(step);
            } else scrollBy(0,step*(innerHeight-36));
        });
        """#
}

enum ChapterLink {
    static func fragment(_ link: String) -> String? {
        guard let hash = link.firstIndex(of: "#"),
            let name = String(link[link.index(after: hash)...]).removingPercentEncoding,
            !name.isEmpty else { return nil }
        return name
    }

    static func target(_ href: String, current: String, entries: [String]) -> Int? {
        let raw = String(href.prefix { $0 != "#" })
        guard !raw.isEmpty, let path = raw.removingPercentEncoding,
            !path.contains(":"), !path.hasPrefix("/"), !path.contains("\\")
        else { return nil }
        var parts = current.split(separator: "/").dropLast().map(String.init)
        for part in path.split(separator: "/") where part != "." {
            if part == ".." {
                guard parts.popLast() != nil else { return nil }
            } else {
                parts.append(String(part))
            }
        }
        let name = parts.joined(separator: "/")
        let matches = entries.indices.filter { (entries[$0].removingPercentEncoding ?? entries[$0]) == name }
        guard matches.count == 1, let index = matches.first else { return nil }
        return index + 1
    }
}
