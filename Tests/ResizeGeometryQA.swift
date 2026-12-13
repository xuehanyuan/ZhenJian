import AppKit
import AVFoundation
import VLCKit

@MainActor
func verifyPlayer(window: NSWindow, playback: Playback, interface: WebPlayer) {
    Task { @MainActor in
        setbuf(stdout, nil)
        let env = ProcessInfo.processInfo.environment
        guard let fixture = env["FRAME_FIXTURE"] else { exit(2) }
        let isCompatibility = URL(fileURLWithPath: fixture).pathExtension == "mkv"
        playback.preferences.autoplay = true
        playback.preferences.volume = 0
        playback.add([URL(fileURLWithPath: fixture)])
        interface.showPlayer()
        @MainActor func surface(_ node: NSView) -> NSView? {
            if node.layer is AVPlayerLayer || node is VLCVideoView { return node }
            for child in node.subviews {
                if let match = surface(child) { return match }
            }
            return nil
        }
        @MainActor func check(_ name: String, _ condition: () async -> Bool) async -> Bool {
            for _ in 0..<80 {
                if await condition() { print("PASS", name); return true }
                try? await Task.sleep(for: .milliseconds(30))
            }
            print("FAIL", name)
            return false
        }
        @MainActor func aligned(_ name: String) async -> Bool {
            await check(name) {
                guard let surface = surface(interface), let clip = surface.superview,
                      (surface is VLCVideoView) == isCompatibility,
                      !clip.isHidden, surface.frame == clip.bounds else { return false }
                let f = clip.frame
                return await interface.inspect("""
                  (() => {
                    const s = document.querySelector('.stage.ready')?.getBoundingClientRect();
                    const near = (x,y) => Math.abs(x-y) <= .51;
                    return !!s && near(s.x,\(f.minX)) && near(s.y,\(Double(interface.bounds.height) - f.maxY))
                        && near(s.width,\(f.width)) && near(s.height,\(f.height));
                  })()
                """) == true
            }
        }
        let first = await aligned("initial \(isCompatibility ? "VLC" : "AVPlayer") surface alignment")
        window.setContentSize(NSSize(width: 405, height: 510))
        let narrow = await aligned("native video aligns after narrowing window")
        window.setContentSize(NSSize(width: 1100, height: 700))
        let wide = await aligned("native video aligns after widening window")
        _ = await interface.inspect("""
          (() => {
            const stage = document.querySelector('.stage'), h = document.querySelector('.resize-right');
            h.setPointerCapture = () => {}; h.hasPointerCapture = () => true;
            const p = (type,x) => h.dispatchEvent(new PointerEvent(type,{pointerId:1,clientX:x,button:0,bubbles:true,cancelable:true}));
            window.originalWidth = stage.offsetWidth;
            p('pointerdown',0); p('pointermove',-140);
            window.finishResizeTest = () => { p('pointermove',0); p('pointerup',0); };
            return true;
          })()
        """)
        let dragged = await check("drag updates before release") {
            await interface.inspect("document.querySelector('.stage').offsetWidth < window.originalWidth - 100") == true
        }
        let dragAligned = await aligned("native video aligns during stage drag")
        _ = await interface.inspect("window.finishResizeTest(); true")
        let returned = await check("returning pointer to start restores width") {
            await interface.inspect("Math.abs(document.querySelector('.stage').offsetWidth - window.originalWidth) <= 1") == true
        }
        let finish = await aligned("native video aligns after release")
        _ = await interface.inspect("""
            document.querySelector('.resize-right').dispatchEvent(new KeyboardEvent('keydown',{key:'ArrowLeft',bubbles:true,cancelable:true}));
            true
        """)
        let key = await check("keyboard resizing remains available") {
            await interface.inspect("document.querySelector('.stage').offsetWidth <= window.originalWidth-15") == true
        }
        let keyAligned = await aligned("native video aligns after keyboard resize")
        exit(first && narrow && wide && dragged && dragAligned && returned && finish && key && keyAligned ? 0 : 1)
    }
}
