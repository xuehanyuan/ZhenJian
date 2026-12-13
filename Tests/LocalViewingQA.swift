import AppKit

@MainActor
func verifyPlayer(window: NSWindow, playback: Playback, interface: WebPlayer) {
    Task { @MainActor in
        setbuf(stdout, nil)
        let fixtures = URL(fileURLWithPath: ProcessInfo.processInfo.environment["FRAME_FIXTURES"]!, isDirectory: true)
        let a = fixtures.appendingPathComponent("A.mp4")
        let b = fixtures.appendingPathComponent("B.mkv")
        let renamed = fixtures.appendingPathComponent("A-moved.mp4")
        let invalid = fixtures.appendingPathComponent("not-video.txt")
        let preferences = playback.preferences
        preferences.autoplay = false
        preferences.continuous = false
        window.setContentSize(NSSize(width: 1100, height: 700))

        @MainActor func wait(_ label: String, _ predicate: () async -> Bool) async {
            for _ in 0..<120 {
                if await predicate() { print("PASS", label); return }
                try? await Task.sleep(for: .milliseconds(35))
            }
            print("FAIL", label, playback.clock.elapsed)
            exit(1)
        }
        @MainActor func js(_ body: String) async -> Bool {
            await interface.inspect(body) == true
        }
        @MainActor func click(_ selector: String) async -> Bool {
            await js("(() => { const x = document.querySelector('\(selector)'); x?.click(); return !!x })()")
        }
        @MainActor func at(_ url: URL, near seconds: Double) -> Bool {
            playback.current == url && playback.phase == .ready &&
                abs(playback.clock.elapsed - seconds) < 0.20 && !playback.playing
        }

        guard playback.add([a, b]) else { exit(2) }
        interface.showPlayer()
        await wait("MP4 paused and ready") {
            guard at(a, near: 0) else { return false }
            return await js("!!document.querySelector('.stage.ready')")
        }
        playback.seek(3)
        preferences.renameVideo(a, to: "Relocate QA")
        preferences.toggleFavorite(a.path)

        // Verify the real WebKit controls and media clock. The file-picker selection
        // is injected at its boundary so the test never needs desktop permissions.
        let key = String(a.hashValue)
        _ = await js("""
            window.frameLoadSubtitles({key:'\(key)',name:'local.srt',
              text:'1\\n00:00:02,750 --> 00:00:03,500\\n测试字幕'}); true
        """)
        await wait("local SRT appears at player time") {
            await js("document.querySelector('.video-subtitles')?.textContent === '测试字幕'")
        }
        _ = await js("""
          (()=>{const b=document.querySelector('button[aria-label="播放设置"]');
            b?.click(); return !!b})()
        """)
        await wait("subtitle settings visible") {
            await js("!!document.querySelector('.subtitle-settings [role=switch]')")
        }
        _ = await click(".subtitle-settings [role=switch]")
        await wait("subtitle switch hides text") { await js("!document.querySelector('.video-subtitles')") }
        _ = await click(".subtitle-settings [role=switch]")
        _ = await js("""
            [...document.querySelectorAll('.subtitle-settings button')].find(x=>x.textContent==='延后')?.click(); true
        """)
        await wait("subtitle delay moves cue later") {
            await js("document.querySelector('.subtitle-settings output')?.textContent.includes('+0.5') && !document.querySelector('.video-subtitles')")
        }
        playback.seek(3.35)
        await wait("delayed cue displays after a seek") {
            await js("document.querySelector('.video-subtitles')?.textContent === '测试字幕'")
        }
        playback.play(b)
        await wait("VLC video is paused and does not show A subtitles") {
            guard at(b, near: 0) else { return false }
            return await js("!document.querySelector('.video-subtitles')")
        }
        playback.seek(5)
        playback.play(a)
        await wait("A restores its position without auto-playing") { at(a, near: 3.35) }
        playback.play(b)
        await wait("B restores its different position without auto-playing") { at(b, near: 5) }

        let oldStore = UserDefaults(suiteName: "local.redscreen.resume.qa.\(UUID().uuidString)")!
        let legacy = Preferences.ResumePoint(path: "/fixture/legacy.mp4", time: 12)
        oldStore.set(try? JSONEncoder().encode(legacy), forKey: "resumePoint")
        let migrated = Preferences(store: oldStore)
        guard migrated.resumeTime(for: legacy.path) == 12 else { print("FAIL migration"); exit(1) }
        migrated.saveResume(path: "/fixture/second.mp4", time: 18, duration: 50)
        let reopened = Preferences(store: oldStore)
        guard reopened.resumeTime(for: legacy.path) == 12,
              reopened.resumeTime(for: "/fixture/second.mp4") == 18 else { print("FAIL persistence"); exit(1) }
        print("PASS legacy migration and two positions survive preferences reopen")

        try? FileManager.default.moveItem(at: a, to: renamed)
        _ = await js("document.querySelector('button[aria-label=返回媒体库]')?.click(); true")
        await wait("home shows library cards") { await js("!!document.querySelector('.video-card')") }
        _ = await js("document.querySelector('.video-card[title=\"Relocate QA\"]')?.click();true")
        await wait("missing card offers relocation") {
            await js("[...document.querySelectorAll('.library-error button')].some(x=>x.textContent==='重新定位')")
        }
        interface.testRelocatePendingVideo(to: invalid)
        await wait("invalid replacement leaves library, favorite and position unchanged") {
            guard preferences.library.contains(a.path), preferences.favorites.contains(a.path),
                  abs((preferences.resumeTime(for: a.path) ?? 0) - 3.35) < 0.21 else { return false }
            return await js("document.querySelector('.library-error')?.textContent.includes('无法打开所选文件')")
        }
        interface.testRelocatePendingVideo(to: renamed)
        await wait("relocated file opens at saved position and keeps title/favorite") {
            at(renamed, near: 3.35) && preferences.library.contains(renamed.path) &&
                !preferences.library.contains(a.path) && preferences.favorites.contains(renamed.path) &&
                !preferences.favorites.contains(a.path) && preferences.videoName(renamed) == "Relocate QA" &&
                preferences.resumeTime(for: a.path) == nil && !playback.queue.contains(a)
        }
        preferences.backgroundPlayback = true
        playback.toggle()
        await wait("playing before going home") { playback.playing && playback.clock.elapsed > 3.5 }
        _ = await click(".brand")
        let started = playback.clock.elapsed
        await wait("background playback advances on home") {
            guard playback.clock.elapsed > started + 0.2 else { return false }
            return await js("!!document.querySelector('[aria-label=暂停后台播放]')")
        }
        interface.showPlayer()
        await wait("player visible before closing") { await js("!!document.querySelector('.stage.ready')") }
        let beforeClose = playback.clock.elapsed
        window.standardWindowButton(.closeButton)?.performClick(nil)
        await wait("hidden window playback advances two seconds") {
            !window.isVisible && playback.playing && playback.clock.elapsed > beforeClose + 2
        }
        _ = NSApp.delegate?.applicationShouldHandleReopen?(NSApp, hasVisibleWindows: false)
        await wait("reopen restores window") { window.isVisible }
        _ = await click(".brand")
        await wait("home controls restored") { await js("!!document.querySelector('[aria-label=暂停后台播放]')") }
        _ = await click("[aria-label=暂停后台播放]")
        await wait("paused controls stay inside header") {
            guard !playback.playing else { return false }
            return await js("!!document.querySelector('.home-heading [aria-label=继续后台播放]') && !document.querySelector('.home-resume')")
        }
        window.setContentSize(NSSize(width: 350, height: 600))
        await wait("compact paused header fits narrow window") {
            await js("innerWidth <= 350 && document.querySelector('.home-heading').scrollWidth <= document.querySelector('.home-heading').clientWidth && document.querySelector('.background-controls').scrollWidth <= document.querySelector('.background-controls').clientWidth")
        }
        _ = await click(".background-controls [aria-label=返回播放器]")
        await wait("compact control returns to player") { await js("!!document.querySelector('.stage.ready')") }
        window.setContentSize(NSSize(width: 1100, height: 700))
        _ = await click(".brand")
        await wait("back to library") { await js("!!document.querySelector('.video-card')") }
        let first = preferences.library[0]
        _ = await js("document.querySelector('.video-card').dispatchEvent(new MouseEvent('contextmenu',{bubbles:true,cancelable:true,button:2,clientX:120,clientY:230}))")
        await wait("card menu and first-row boundary") {
            await js("Array.from(document.querySelectorAll('[role=menuitem]'),i=>i.textContent).join('|').match(/^重命名[|](加入收藏|取消收藏)[|]在 Finder 中显示[|]上移[|]下移[|]移出媒体库$/)!=null && document.querySelectorAll('[role=menuitem]')[3].getAttribute('aria-disabled')==='true'")
        }
        _ = await js("document.querySelectorAll('[role=menuitem]')[4].click()")
        await wait("move down preserves playing item") { preferences.library[1] == first && playback.current == renamed }
        let photo = URL(fileURLWithPath: "Resources/AppIcon.png")
        let second = fixtures.appendingPathComponent("Second.png")
        try? FileManager.default.copyItem(at: photo, to: second)
        guard playback.importVideos([photo, b, second, invalid]), !playback.canOpenVideo(photo),
              !preferences.library.contains(invalid.path) else { exit(1) }
        await wait("mixed album grid and image thumbnail") {
            await js("document.querySelectorAll('.video-card').length===4 && document.querySelector('.video-card[title=AppIcon] img')?.naturalWidth>0 && document.querySelectorAll('.video-card')[1].offsetLeft>document.querySelector('.video-card').offsetLeft")
        }
        _ = await js("window.originalWidth=document.querySelector('.video-card').offsetWidth;true")
        _ = await click("[aria-label=放大缩略图]")
        await wait("larger tiles") { await js("document.querySelector('.video-card').offsetWidth > window.originalWidth") }
        _ = await js("document.querySelector('.album-filter [role=tab]:nth-child(2)').dispatchEvent(new MouseEvent('mousedown',{bubbles:true,button:0}))")
        await wait("photo filter") { await js("document.querySelectorAll('.video-card').length===2 && !!document.querySelector('.video-card[title=Second]')") }
        _ = await click(".video-card[title=AppIcon]")
        await wait("large photo preview") { await js("document.querySelector('.album-viewer img')?.naturalWidth>640") }
        _ = await click("[aria-label=下一张]")
        await wait("next photo") { await js("document.querySelector('.album-viewer img')?.alt==='Second' && document.querySelector('.album-viewer img').naturalWidth>0") }
        _ = await click(".album-viewer [data-slot=dialog-close]")
        await wait("close photo") { await js("!document.querySelector('.album-viewer')") }
        _ = await js("document.querySelector('.album-filter [role=tab]:nth-child(4)').dispatchEvent(new MouseEvent('mousedown',{bubbles:true,button:0}))")
        await wait("album tab") { await js("!!document.querySelector('.album-list')") }
        _ = await click("[aria-label=新建相簿]")
        await wait("select media") { await js("document.querySelectorAll('.album-pick').length===4") }
        _ = await js("(()=>{const i=document.querySelector('[aria-label=相簿名称]');Object.getOwnPropertyDescriptor(HTMLInputElement.prototype,'value').set.call(i,'旅行');i.dispatchEvent(new Event('input',{bubbles:true}));return true})()")
        _ = await click(".album-pick[title=Second]")
        _ = await click(".album-pick:first-child")
        _ = await click(".album-filter button:last-child")
        await wait("mixed album saved") {
            guard preferences.albums["旅行"]?.count == 2 else { return false }
            return await js("document.querySelectorAll('.video-card').length===2 && document.querySelector('.home-heading h1').textContent==='旅行'")
        }
        _ = await js("document.querySelector('[aria-label=相簿操作]').dispatchEvent(new PointerEvent('pointerdown',{button:0,bubbles:true,pointerType:'mouse'}))")
        await wait("album actions grouped in menu") {
            await js("Array.from(document.querySelectorAll('[role=menuitem]'),x=>x.textContent).join('|')==='编辑相簿|删除相簿'")
        }
        _ = await js("document.dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',bubbles:true}))")
        await wait("album actions dismissed") { await js("!document.querySelector('[role=menuitem]')") }
        _ = await click(".video-card[title=Second]")
        await wait("album photo navigation stays in album") {
            await js("document.querySelector('[aria-label=上一张]')?.disabled && document.querySelector('[aria-label=下一张]')?.disabled")
        }
        _ = await click(".album-viewer [data-slot=dialog-close]")
        _ = await click("[aria-label=返回相簿]")
        await wait("album cover") { await js("!!document.querySelector('.album-cover')") }
        _ = await js("document.querySelector('.album-filter [role=tab]:nth-child(3)').dispatchEvent(new MouseEvent('mousedown',{bubbles:true,button:0}))")
        await wait("single-column video filter") {
            await js("document.querySelectorAll('.video-card').length===2 && !document.querySelector('.video-card[title=Second]') && document.querySelectorAll('.video-card')[1].offsetTop > document.querySelector('.video-card').offsetTop && document.querySelector('.video-card').offsetWidth > 900")
        }
        _ = await click(".video-card")
        await wait("video queue excludes photos") { playback.queue.count == 2 && !playback.queue.contains(photo) && !playback.queue.contains(second) }
        await wait("player opened after video filter") { await js("!!document.querySelector('.stage.ready')") }
        _ = await click(".brand")
        await wait("video tab preserved after playback") { await js("!!document.querySelector('.video-home[data-wide=true] .home-heading .background-controls')") }
        _ = await js("document.querySelector('.album-filter [role=tab]:nth-child(4)').dispatchEvent(new MouseEvent('mousedown',{bubbles:true,button:0}))")
        await wait("saved album listed") { await js("!!document.querySelector('.album-cover')") }
        _ = await click(".album-cover")
        await wait("album reopened") { await js("document.querySelectorAll('.video-card').length===2") }
        _ = await click(".video-card")
        await wait("album playback limited to one video") { playback.queue.map(\.path) == preferences.albums["旅行"]?.filter { $0 != second.path } && playback.queue.count == 1 }
        preferences.backgroundPlayback = false
        await wait("album video ready") { playback.phase == .ready }
        playback.seek(2)
        await wait("seek before resume") { abs(playback.clock.elapsed - 2) < 0.45 }
        _ = await click(".brand")
        await wait("album tab preserved") { await js("!!document.querySelector('.album-list')") }
        _ = await js("document.querySelector('.album-filter [role=tab]').dispatchEvent(new MouseEvent('mousedown',{bubbles:true,button:0}))")
        await wait("resume in header") { await js("!!document.querySelector('.home-heading .resume-link')") }
        let saved = preferences.resumePoint!
        _ = await click(".resume-link")
        await wait("resume opens saved position") {
            guard playback.current?.path == saved.path, playback.playing, abs(playback.clock.elapsed - saved.time) < 1 else { return false }
            return await js("!!document.querySelector('.stage.ready')")
        }
        print("PASS LocalViewingQA complete")
        exit(0)
    }
}
