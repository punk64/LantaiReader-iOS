import Foundation

// Keep one sanitized neighbour on each side. Only the active section owns anchors,
// speech offsets and annotation ranges. Pagination continues to use one chapter.
enum ChapterWindow {
    static let javascript = #"""
        let continuous = false, windowLoaded = false, pendingLanding = null;
        let landingLocked = false;
        function hasFollowingChapter() {
            return chapterCount===null ? Boolean(main.nextElementSibling?.matches('main')) : currentChapter<chapterCount;
        }
        function chapterTop() {
            return main.getBoundingClientRect().top + scrollY;
        }
        function configureWindow() {
            continuous = !layout.columns;
            applyBookStyles();
            for (const block of document.querySelectorAll('body > main')) {
                block.hidden = !continuous && block !== main;
                block.inert = block !== main;
                block.style.setProperty('--gap',main.style.getPropertyValue('--gap'));
                block.style.setProperty('--indent',main.style.getPropertyValue('--indent'));
            }
        }
        function retainPosition(change) {
            const top = main.getBoundingClientRect().top;
            change();
            // Use an absolute offset. WebKit can also compensate for the prepended height.
            scrollTo(0,chapterTop()-top);
            restoredY=distance();
        }
        async function addChapter(source,n,here) {
            if (!continuous || here!==currentChapter || Math.abs(n-here)!==1) return false;
            const doc = document.implementation.createHTMLDocument('');
            doc.documentElement.innerHTML=source;
            const block=document.createElement('main');
            block.dataset.chapter=n;
            block.chapterStyles=stylesFor(doc,n);
            remainingNodes=120000;
            try {
                for (const child of doc.body.childNodes) copy(child,block);
            } catch { return false; }
            try {
                await Promise.all([...block.querySelectorAll('img')].map(image=>image.decode()));
            } catch { return false; }
            if (!continuous || here!==currentChapter || !block.hasChildNodes()) return false;
            if (document.querySelector('main[data-chapter="'+n+'"]')) return true;
            // The first layout may clamp a restoration while its trailing neighbour is loading.
            const landing=n>here && pendingLanding?.chapter===here &&
                Math.abs(distance()-pendingLanding.y)<1 ? pendingLanding : null;
            const originalTop=main.getBoundingClientRect().top;
            retainPosition(()=>{
                if(n>here) main.after(block);
                else main.before(block);
                configureWindow();
            });
            if(n<here && landingLocked) {
                const active=main;
                // The native scroll view can compensate for the prepended height again after layout.
                // Keep the already placed text at the same viewport coordinate until interaction.
                const align=()=>{
                    if(!landingLocked || main!==active || !continuous) return;
                    scrollTo(0,chapterTop()-originalTop);
                    restoredY=distance();
                };
                align();
                requestAnimationFrame(()=>requestAnimationFrame(align));
            }
            if(landing && pendingLanding===landing) {
                pendingLanding=null;
                offset=landing.offset;
                ratio=landing.ratio;
                restore();
                if(offset===null) offset=capture();
                send({landed:here,offset});
            }
            if(layout.original && !landing) {
                const active=main;
                const anchor=offset, y=distance();
                await document.fonts.ready;
                if(active===main && offset===anchor && layout.original && distance()===y) restore();
            }
            return true;
        }
        function switchChapter() {
            if (!continuous || !getSelection().isCollapsed) return false;
            const prev=main.previousElementSibling, next=main.nextElementSibling;
            const top=main.getBoundingClientRect().top;
            const atBottom=scrollY+innerHeight>=document.documentElement.scrollHeight-1;
            const target=top>32 && scrollY<restoredY && prev?.matches('main') ? prev :
                next?.matches('main') && (next.getBoundingClientRect().top<=16 ||
                    (atBottom && scrollY>restoredY && top<0)) ? next : null;
            if (!target) return false;
            pendingLanding=null;
            main=target;
            currentChapter=Number(main.dataset.chapter);
            retainPosition(()=>{
                for (const block of document.querySelectorAll('body > main')) {
                    if(Math.abs(Number(block.dataset.chapter)-currentChapter)>1) block.remove();
                }
                configureWindow();
            });
            nodes=[];
            textLength=0;
            lastQuery='';
            lastHit=-1;
            indexText();
            CSS.highlights?.clear();
            offset=capture();
            ratio=localRatio();
            send({chapter:currentChapter,text:main.textContent,offset,ratio});
            return true;
        }
        function localSpan() {
            // A non-final chapter remains active until the next top reaches the reading edge.
            if (hasFollowingChapter()) return main.offsetHeight;
            return Math.max(0,main.offsetHeight - innerHeight + 32);
        }
        function localRatio() {
            if (layout.columns) return height()?distance()/height():0;
            const span=localSpan();
            if (!span || !height()) return 0;
            const local=scrollY-chapterTop()+16;
            if (local<=0.5) return 0;
            if (hasFollowingChapter()) return Math.min(0.999999,local/span);
            if (local>=span-1 || scrollY>=height()-1) return 1;
            return Math.max(0,Math.min(1,local/span));
        }
        """#
}
