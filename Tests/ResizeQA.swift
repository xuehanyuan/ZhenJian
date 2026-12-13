import AppKit
import AVFoundation
import QuartzCore

@MainActor
func verifyPlayer(window: NSWindow, playback: Playback, interface: WebPlayer) {
    Task { @MainActor in
        setbuf(stdout, nil)
        let env = ProcessInfo.processInfo.environment
        guard let fixture = env["FRAME_FIXTURE"] else { exit(2) }
        playback.preferences.autoplay = true
        playback.preferences.volume = 0
        playback.add([URL(fileURLWithPath: fixture)])
        interface.showPlayer()
        window.setContentSize(NSSize(width: 1100, height: 700))
        @MainActor func expect(_ name: String, _ script: String) async -> Bool {
            for _ in 0..<80 {
                if await interface.inspect(script) == true { print("PASS", name); return true }
                try? await Task.sleep(for: .milliseconds(25))
            }
            print("FAIL", name)
            return false
        }
        @MainActor func result(_ field: String) async -> Int {
            var v = 0
            for bit in 0..<25 {
                if await interface.inspect("((window.result?.\(field) || 0) & (1 << \(bit))) !== 0") == true { v |= 1 << bit }
            }
            return v
        }
        guard await expect("video ready", "!!document.querySelector('.stage.ready .resize-corner')") else { exit(2) }
        let elapsed = playback.clock.elapsed
        guard await interface.inspect("""
        (() => {
          const original = Element.prototype.getBoundingClientRect;
          const set = CSSStyleDeclaration.prototype.setProperty;
          window.startTrace = () => {
            window.result = {rect: 0, style: 0, count: 0, gap: 0, slow: 0, done: 0, changed: 0};
            const times = [];
            let last, r;
            function tick(t) {
              if (last !== undefined) times.push(t-last);
              last = t;
              r = requestAnimationFrame(tick);
            }
            r = requestAnimationFrame(tick);
            Element.prototype.getBoundingClientRect = function () {
              if (this.matches('.stage,.deck-actions,.time,.deck-row > button')) window.result.rect++;
              return original.call(this);
            };
            CSSStyleDeclaration.prototype.setProperty = function (name, ...values) {
              if (name.startsWith('--video-')) window.result.style++;
              return set.call(this, name, ...values);
            };
            window.endTrace = () => {
              cancelAnimationFrame(r);
              Element.prototype.getBoundingClientRect = original;
              CSSStyleDeclaration.prototype.setProperty = set;
              const sorted = times.slice().sort((a,b) => a-b);
              Object.assign(window.result, {done: 1, count: times.length,
                gap: Math.round(1000*(sorted[Math.floor(sorted.length*.95)] ?? 0)),
                slow: times.filter(ms => ms > 25).length});
            };
          };
          return true;
        })()
        """) == true else { exit(2) }
        _ = await interface.inspect("window.startTrace(); true")
        let start = CACurrentMediaTime()
        for i in 0..<220 {
            let w = 780.0 + 250.0 * sin(Double(i) * .pi / 60)
            let h = 570.0 + 85.0 * cos(Double(i) * .pi / 60)
            window.setContentSize(NSSize(width: w, height: h))
            try? await Task.sleep(for: .milliseconds(8))
        }
        let total = Int((CACurrentMediaTime() - start) * 1000)
        _ = await interface.inspect("window.endTrace(); true")
        let windowRect = await result("rect"), windowCount = await result("count"), windowGap = await result("gap"), windowSlow = await result("slow")
        print("METRIC window: elapsed_ms=\(total) rect_reads=\(windowRect) frames=\(windowCount) p95_gap_us=\(windowGap) slow_frames=\(windowSlow)")
        let playing = playback.clock.elapsed > elapsed
        print(playing ? "PASS" : "FAIL", "playback advances during window resize")
        window.setContentSize(NSSize(width: 1100, height: 700))
        guard await expect("restored window and two-column layout", "innerWidth === 1100 && document.querySelector('.stage')?.offsetWidth === 767") else { exit(2) }
        _ = await interface.inspect("""
        (() => {
          window.startTrace();
          const handle = document.querySelector('.resize-corner'), stage = document.querySelector('.stage');
          const start = stage.offsetWidth;
          handle.setPointerCapture = () => {};
          handle.hasPointerCapture = () => true;
          const event = (type,x,y) => handle.dispatchEvent(new PointerEvent(type,
            {pointerId:1, button:0, clientX:x, clientY:y, bubbles:true, cancelable:true}));
          event('pointerdown', 0, 0);
          let i = 0;
          const drive = () => {
            for (let j=0; j<3; j++) {
              const phase = (i*3+j)*Math.PI/140;
              event('pointermove', -20-280*(0.5+0.5*Math.sin(phase)), -20-120*(0.5+.5*Math.sin(phase)));
            }
            if (stage.offsetWidth < start-10) window.result.changed++;
            if (++i < 100) requestAnimationFrame(drive);
            else {
              event('pointermove', -220, -95);
              event('pointerup', -220, -95);
              window.expectedWidth = Math.max(Math.min(330, start), start - 220);
              requestAnimationFrame(() => {
                window.endTrace();
                window.result.stageStart = start;
                window.result.actual = stage.offsetWidth;
                window.result.expected = window.expectedWidth;
                window.result.flag = Number(stage.hasAttribute('data-resizing'));
              });
            }
          };
          requestAnimationFrame(drive);
          return true;
        })()
        """)
        let completed = await expect("video-resize drag completes", "window.result.done === 1")
        let dragRect = await result("rect"), dragStyle = await result("style"), dragCount = await result("count"), dragGap = await result("gap"), dragSlow = await result("slow"), dragChanged = await result("changed")
        print("METRIC video: style_writes=\(dragStyle) rect_reads=\(dragRect) frames=\(dragCount) p95_gap_us=\(dragGap) slow_frames=\(dragSlow) visibly_changed_samples=\(dragChanged)")
        let final = await expect("final pointer sample applied with no resize flag",
            "Math.abs(document.querySelector('.stage').offsetWidth - window.expectedWidth) <= 2 && !document.querySelector('.stage').hasAttribute('data-resizing')")
        if !final {
            let a = await result("stageStart"), b = await result("actual"), c = await result("expected"), d = await result("flag")
            print("DIAG start=\(a) actual=\(b) expected=\(c) flag=\(d)")
        }
        let narrow = await expect("330px player splits controls inside wide window", """
          (() => {
            const stage = document.querySelector('.stage');
            stage.style.setProperty('--video-width','330px');
            const row = document.querySelector('.deck-row');
            const play = row.querySelector('.deck-play').getBoundingClientRect();
            const timeline = row.querySelector('.timeline').getBoundingClientRect();
            return innerWidth === 1100 && stage.offsetWidth === 330 && timeline.bottom <= play.top;
          })()
        """)
        window.setContentSize(NSSize(width: 350, height: 550))
        let smallWindow = await expect("350px window splits controls without clipping", """
          (() => {
            const stage = document.querySelector('.stage').getBoundingClientRect();
            const play = document.querySelector('.deck-play').getBoundingClientRect();
            const timeline = document.querySelector('.timeline').getBoundingClientRect();
            const actions = document.querySelector('.deck-actions').getBoundingClientRect();
            return innerWidth === 350 && timeline.bottom <= play.top && actions.right <= stage.right && play.left >= stage.left;
          })()
        """)
        exit(playing && completed && final && narrow && smallWindow ? 0 : 1)
    }
}
