import AppKit

@MainActor
func verifyPlayer(window: NSWindow, playback: Playback, interface: WebPlayer) {
    Task { @MainActor in
        setbuf(stdout, nil)
        @MainActor func check(_ label: String, _ script: String) async -> Bool {
            for _ in 0..<64 {
                if await interface.inspect(script) == true { print("PASS", label); return true }
                try? await Task.sleep(for: .milliseconds(35))
            }
            print("FAIL", label)
            return false
        }
        @MainActor func layout(_ label: String, split: Bool, width: Int) async -> Bool {
            await check(label, """
                (() => {
                  const stage = document.querySelector('.stage.ready');
                  const row = document.querySelector('.deck-row'), slider = row?.querySelector('.timeline [data-slot=slider]');
                  const play = row?.querySelector('.deck-play'), actions = row?.querySelector('.deck-actions');
                  if (!stage || !slider || !play || !actions) return false;
                  const sr = stage.getBoundingClientRect(), pr = play.getBoundingClientRect();
                  const ar = actions.getBoundingClientRect(), tr = slider.getBoundingClientRect();
                  const middle = r => (r.top + r.bottom) / 2;
                  const fit = ar.right <= sr.right && pr.left >= sr.left &&
                    tr.left >= sr.left && tr.right <= sr.right && tr.width >= 76 &&
                    Math.abs(middle(pr) - middle(ar)) < 1;
                  return innerWidth === \(width) && fit && (\(split)
                    ? sr.width <= 350 && tr.bottom <= pr.top
                    : sr.width > 350 && Math.abs(middle(pr)-middle(tr)) < 1);
                })()
            """)
        }
        playback.preferences.autoplay = false
        guard let fixture = ProcessInfo.processInfo.environment["FRAME_FIXTURE"] else { exit(2) }
        playback.add([URL(fileURLWithPath: fixture)])
        interface.showPlayer()
        window.setContentSize(NSSize(width: 1100, height: 700))
        guard await check("playing fixture loaded", "!!document.querySelector('.stage.ready .resize-right')") else { exit(2) }
        let wide = await layout("1100 px window, standard video: single row", split:false, width:1100)
        _ = await interface.inspect("document.querySelector('.stage').style.setProperty('--video-width','330px');true")
        let resized = await layout("same 1100 px window, 330 px video: split rows", split:true, width:1100)
        _ = await interface.inspect("document.querySelector('.stage').style.removeProperty('--video-width');true")
        let restored = await layout("restore video width in the same window: single row", split:false, width:1100)
        window.setContentSize(NSSize(width: 350, height: 550))
        let narrow = await layout("350 px window: split rows, no clipping", split:true, width:350)
        window.setContentSize(NSSize(width: 620, height: 550))
        let medium = await layout("620 px window: single row returns", split:false, width:620)
        exit(wide && resized && restored && narrow && medium ? 0 : 1)
    }
}
