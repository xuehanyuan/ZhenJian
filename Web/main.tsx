import { memo, useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState, useSyncExternalStore } from 'react'
import { flushSync } from 'react-dom'
import { createRoot } from 'react-dom/client'
import { Check, Trash2, ChevronLeft, ChevronRight, Ellipsis, Film, FolderOpen, ImagePlus, ListVideo, Maximize, Minus, Plus, Pause, Pencil, Play, Search, Settings2, Sparkles, Star, Volume2, VolumeX, X } from 'lucide-react'
import {
  Button, Input, Slider, Switch, Tabs, TabsContent, TabsList, TabsTrigger,
  Dialog, DialogContent, DialogTitle, Popover, PopoverAnchor, PopoverContent, PopoverTrigger,
  DropdownMenu, DropdownMenuCheckboxItem, DropdownMenuContent, DropdownMenuItem, DropdownMenuLabel,
  DropdownMenuRadioGroup, DropdownMenuRadioItem, DropdownMenuSeparator, DropdownMenuTrigger,
  ContextMenu, ContextMenuCheckboxItem, ContextMenuContent, ContextMenuItem, ContextMenuSeparator, ContextMenuTrigger
} from './controls'
import { parseSubtitles, subtitleText } from './subtitles'
import { QueueRows, visibleRows } from './QueueRows'
import './styles.css'

type Album = {name: string; indices: number[]}
type State = {
  albums: Album[]; albumRevision: number
  phase: number; index: number; title: string; queue: string[]; library: string[]; duration: number; aspect: number
  queueVersion: number; queueFavorites: boolean[]
  photos: boolean[]; favoritePhotos: boolean[]
  libraryVersion: number; libraryFavorites: boolean[]; backgroundPlayback: boolean
  subtitleMediaKey: string
  thumbnailQueue: boolean; queuePreviews: {cover: number | null; format: string}[]
  playing: boolean; volume: number; fullscreen: boolean; speed: number; framing: number
  backdrop: string; opacity: number; picture: boolean; pictureError: string; importing: boolean; themeColor: string
  readonly glowEnabled: boolean; readonly glowStrength: number
  roundedVideo: boolean; sharpness: boolean; videoFilter: string; usesCompatibilityVideo: boolean; enhancementStatus: string
  defaultSpeed: number; defaultFraming: number; defaultVolume: number; autoplay: boolean; continuous: boolean; adaptiveVolume: boolean
  showsMediaInfo: boolean; mediaInfo: string[]
  canRelocate: boolean; libraryLocationRevision: number
  favorites: string[]; favorited: boolean; resume: { title: string; time: number; coverIndex?: number } | null; libraryError: string
}
type Message = { action: string; value?: unknown }
declare global {
  interface Window {
    frameInitialState?: Partial<State>
    frameCoverDuration: (index: number, duration: number, revision: number) => void
    webkit?: {messageHandlers: {player: {postMessage: (message: Message) => void}}}
    frameState: (state: Partial<State>) => void
    frameTime: (time: number, seekID?: number) => void
    frameLoadSubtitles: (file: {key: string; name?: string; text?: string; error?: string}) => void
    frameWindowResizing?: boolean
    frameWindowPointerOutside?: boolean
    framePreferences: () => void
    framePlayer: () => void
  }
}

const initial: State = {
  albums: [], albumRevision: 0,
  phase: 0, index: -1, title: '', queue: [], library: [], duration: 0, aspect: 0, playing: false,
  queueVersion: 0, queueFavorites: [], libraryVersion: 0, libraryFavorites: [], photos: [], favoritePhotos: [], backgroundPlayback: false,
  subtitleMediaKey: '',
  thumbnailQueue: false, queuePreviews: [],
  volume: 1, fullscreen: false, speed: 1, framing: 0, backdrop: 'charcoal', opacity: 0.78,
  glowEnabled: true, glowStrength: 1,
  picture: false, pictureError: '', importing: false, defaultSpeed: 1, defaultFraming: 0, themeColor: '#E2AC63',
  roundedVideo: false, sharpness: false, videoFilter: 'original', usesCompatibilityVideo: false, enhancementStatus: '',
  showsMediaInfo: false, mediaInfo: [],
  canRelocate: false, libraryLocationRevision: 0,
  defaultVolume: 1, autoplay: true, continuous: true, adaptiveVolume: false, favorites: [], favorited: false, resume: null, libraryError: ''
}
let progress = { elapsed: 0, seekID: 0 }
const coverDurations = new Map<number, number>()
let coverRevision = 0
const durationListeners = new Set<() => void>()
const watchCoverDuration = (listener: () => void) => {
  durationListeners.add(listener)
  return () => { durationListeners.delete(listener) }
}
window.frameCoverDuration = (index, duration, revision) => {
  if (revision !== coverRevision) return
  if (coverDurations.get(index) === duration) return
  coverDurations.set(index, duration)
  durationListeners.forEach(listener => listener())
}
let lastSeek = 0
const timeListeners = new Set<() => void>()
const watchTime = (callback: () => void) => {
  timeListeners.add(callback)
  return () => { timeListeners.delete(callback) }
}
let deckIdle = false
const deckTimeListeners = new Set<() => void>()
const watchDeckTime = (callback: () => void) => {
  deckTimeListeners.add(callback)
  return () => { deckTimeListeners.delete(callback) }
}
const setDeckIdle = (idle: boolean) => {
  if (deckIdle === idle) return
  deckIdle = idle
  if (!idle) deckTimeListeners.forEach(refresh => refresh())
}
window.frameTime = (time, seekID = progress.seekID) => {
  progress = { elapsed: time, seekID: Math.max(progress.seekID, seekID) }
  timeListeners.forEach((refresh) => refresh())
  if (!deckIdle) deckTimeListeners.forEach(refresh => refresh())
}

const send = (action: string, value?: unknown) => window.webkit?.messageHandlers.player.postMessage({action, value})
const speedOptions: [string, string][] = [0.5, 0.75, 1, 1.25, 1.5, 2].map(speed => [String(speed), speed + '×'])
const frameOptions: [string, string][] = ['自动适配', '铺满画面', '完整画面'].map((name, index) => [String(index), name])
const backgrounds: [string, string][] = [['charcoal', '炭灰'], ['black', '墨黑'], ['slate', '岩灰']]

function timestamp(value: number) {
  const seconds = Math.floor(Math.max(0, value))
  const minutes = Math.floor(seconds / 60) % 60
  const hours = Math.floor(seconds / 3600)
  const rest = String(minutes).padStart(2, '0') + ':' + String(seconds % 60).padStart(2, '0')
  return hours ? hours + ':' + rest : rest
}

const Timeline = memo(function Timeline({ duration, inactive }: {duration: number; inactive: boolean}) {
  const time = useSyncExternalStore(watchDeckTime, () => progress)
  const [draft, setDraft] = useState<{value: number; seekID?: number}>()
  const dragging = useRef(false)
  const value = draft && (draft.seekID === undefined || draft.seekID > time.seekID) ? draft.value : time.elapsed
  return <div className="timeline" onPointerDownCapture={event => { dragging.current = event.button === 0 && !inactive }}
    onPointerUpCapture={() => { dragging.current = false }}
    onPointerCancel={() => { dragging.current = false; setDraft(undefined) }}>
    <Slider min={0} max={Math.max(0.1, duration)} step={0.1} value={[Math.min(duration, value)]}
      label="播放进度" disabled={inactive}
      onValueChange={([value]) => { if (dragging.current) setDraft({value}) }}
      onValueCommit={([value]) => {
        const seekID = ++lastSeek
        setDraft({value, seekID})
        send('seekTimeline', {time: value, id: seekID})
      }} />
    <span className="playback-time">{timestamp(value)} / {timestamp(duration)}</span>
  </div>
})

const PlaybackReadout = memo(function PlaybackReadout({ playing, duration }: {playing: boolean; duration: number}) {
  const elapsed = useSyncExternalStore(watchDeckTime, () => timestamp(progress.elapsed))
  const [peek, setPeek] = useState(true)
  useEffect(() => {
    setPeek(true)
    const timer = window.setTimeout(() => setPeek(false), 1400)
    return () => window.clearTimeout(timer)
  }, [playing])
  return <span className="readout-top" data-peek={peek} aria-hidden="true">
    {playing ? elapsed + ' / ' + timestamp(duration) : '暂停'}
  </span>
})

type SubtitleTrack = {key: string; name: string; cues: ReturnType<typeof parseSubtitles>; visible: boolean; delay: number}

const SubtitleOverlay = memo(function SubtitleOverlay({track}: {track: SubtitleTrack}) {
  const text = useSyncExternalStore(watchTime, () => subtitleText(track.cues, progress.elapsed, track.delay))
  return text ? <div className="video-subtitles"><span>{text}</span></div> : null
})

function Choices({ title, value, options, choose }: {
  title: string; value: string; options: [string, string][]; choose: (value: string) => void
}) {
  return <div className="setting-row">
    <span>{title}</span>
    <Tabs value={value} onValueChange={choose} aria-label={title}>
      <TabsList aria-label={title}>{options.map(([key, name]) => <TabsTrigger value={key} key={key}>{name}</TabsTrigger>)}</TabsList>
    </Tabs>
  </div>
}

const themePresets = [initial.themeColor, '#22B342', '#EF4444', '#F59E0B', '#3B82F6', '#8B5CF6']

function ThemeColorPicker({ value }: {value: string}) {
  const commit = (input: string) => {
    const hex = input.trim().replace(/^#/, '')
    const expanded = /^[0-9a-f]{3}$/i.test(hex) ? [...hex].map(c => c + c).join('') : hex
    if (!/^[0-9a-f]{6}$/i.test(expanded)) return value
    const color = '#' + expanded.toUpperCase()
    if (color !== value) send('themeColor', color)
    return color
  }
  return <div className="theme-picker">
    <div className="theme-presets">
      {themePresets.map(color => <button key={color} type="button" aria-label={color} aria-pressed={color === value}
        className="theme-swatch"
        onClick={() => commit(color)}>
        <span style={{backgroundColor: color}} />
      </button>)}
    </div>
    <label className="custom-color">
      <input type="color" value={value} aria-label="自定义主题色"
        onChange={event => commit(event.target.value)} />
      <span style={{backgroundColor: value}} />
    </label>
    <Input key={value} defaultValue={value} aria-label="主题色 HEX"
      onBlur={event => { event.currentTarget.value = commit(event.currentTarget.value) }}
      onKeyDown={event => {
        if (event.key !== 'Enter') return
        event.preventDefault()
        event.currentTarget.value = commit(event.currentTarget.value)
      }}
      className="theme-hex" spellCheck={false} />
  </div>
}

function Preferences({ state, close }: {state: State; close: () => void}) {
  const glowPercent = Math.round(state.glowStrength * 100)
  return <section className="settings">
    <header className="settings-heading"><h1>设置</h1><Button variant="ghost" size="icon-sm" aria-label="返回播放器" onClick={close}><X /></Button></header>
    <Tabs defaultValue="appearance" className="settings-tabs">
      <TabsList aria-label="设置分类">
        <TabsTrigger value="appearance">外观</TabsTrigger>
        <TabsTrigger value="background">背景</TabsTrigger>
        <TabsTrigger value="playback">播放</TabsTrigger>
      </TabsList>
      <TabsContent value="appearance" className="settings-group">
        <Choices title="播放列表样式" value={state.thumbnailQueue ? 'thumbnail' : 'compact'}
          options={[[ 'compact', '紧凑' ], [ 'thumbnail', '缩略图' ]]} choose={value => send('thumbnailQueue', value === 'thumbnail')} />
        <div className="setting-row theme-color-row"><span>主题色</span><ThemeColorPicker value={state.themeColor} /></div>
        <div className="setting-row"><span>播放器圆角</span><Switch aria-label="播放器圆角" checked={state.roundedVideo}
          onCheckedChange={value => send('roundedVideo', value)} /></div>
      </TabsContent>
      <TabsContent value="background" className="settings-group">
        <Choices title="背景颜色" value={state.picture ? '' : state.backdrop} options={backgrounds} choose={value => send('backdrop', value)} />
        <div className="setting-row"><span>背景图片</span><div className="actions">
          {state.picture && <Button variant="ghost" size="sm" onClick={() => send('clearPicture')}>移除</Button>}
          <Button variant="outline" size="sm" disabled={state.importing} onClick={() => send('picture')}><ImagePlus />选择图片</Button>
        </div></div>
        {state.pictureError && <p role="alert">{state.pictureError}</p>}
        <div className="setting-row"><span>背景不透明度</span><div className="value-slider">
          <Slider min={58} max={100} step={1} value={[Math.round(state.opacity * 100)]} label="背景不透明度"
            onValueChange={([value]) => send('opacity', value / 100)} /><output>{Math.round(state.opacity * 100)}%</output>
        </div></div>
        <div className="setting-row"><span>背景光晕</span><Switch aria-label="背景光晕" checked={state.glowEnabled}
          onCheckedChange={value => send('glowEnabled', value)} /></div>
        <div className="setting-row"><span>光晕反差</span><div className="value-slider">
          <Slider min={0} max={150} step={1} value={[glowPercent]} disabled={!state.glowEnabled}
            label="光晕反差" suffix="%"
            onValueChange={([value]) => send('glowStrength', value / 100)} /><output>{glowPercent}%</output>
        </div></div>
      </TabsContent>
      <TabsContent value="playback" className="settings-group">
        <Choices title="默认倍速" value={String(state.defaultSpeed)} options={speedOptions} choose={value => send('defaultSpeed', Number(value))} />
        <Choices title="画面比例" value={String(state.defaultFraming)} options={frameOptions} choose={value => send('defaultFraming', Number(value))} />
        <div className="setting-row"><span>默认音量</span><div className="value-slider">
          <Slider value={[Math.round(state.defaultVolume * 100)]} label="默认音量"
            onValueChange={([value]) => send('defaultVolume', value / 100)} /><output>{Math.round(state.defaultVolume * 100)}%</output>
        </div></div>
        <div className="setting-row"><span>自适应音量</span><Switch aria-label="自适应音量" checked={state.adaptiveVolume} onCheckedChange={value => send('adaptiveVolume', value)} /></div>
        <div className="setting-row"><span>打开后自动播放</span><Switch aria-label="打开后自动播放" checked={state.autoplay} onCheckedChange={value => send('autoplay', value)} /></div>
        <div className="setting-row"><span>后台播放<small>返回媒体库或关闭窗口时继续播放</small></span><Switch aria-label="后台播放" checked={state.backgroundPlayback} onCheckedChange={value => send('backgroundPlayback', value)} /></div>
        <div className="setting-row"><span>连续播放</span><Switch aria-label="连续播放" checked={state.continuous} onCheckedChange={value => send('continuous', value)} /></div>
      </TabsContent>
    </Tabs>
  </section>
}

function AlbumDuration({index}: {index: number}) {
  const seconds = useSyncExternalStore(watchCoverDuration, () => coverDurations.get(index))
  return <span className="album-duration"><Play fill="currentColor" />{seconds ? timestamp(seconds) : ''}</span>
}

const VideoCard = memo(function VideoCard({ title, index, locationRevision, row, version, saved, count, columns, photo, wide, view }: {
  wide: boolean
  columns: number; photo: boolean; view: (index: number) => void
  version: number; saved: boolean; count: number
  readonly title: string; readonly index: number; readonly locationRevision: number; readonly row?: number
}) {
  const [failed, setFailed] = useState(false)
  return <VideoMenu name={title} {...{index, version, saved, count}}>
    <button type="button" className="video-card" title={title} onClick={() => view(index)}
    data-library-row={row} style={row === undefined ? undefined : {gridRow: Math.floor(row / columns) + 1, gridColumn: row % columns + 1}}
    onPointerEnter={() => !photo && send('anticipate', index)} onPointerLeave={() => send('anticipate')}
    onFocus={() => !photo && send('anticipate', index)} onBlur={() => send('anticipate')}>
    <span className="video-card-art" aria-hidden="true">
      {failed ? <ImagePlus /> : (wide ? [0, 1, 2] : [0]).map(panel =>
        <img key={panel} src={'./covers/' + index + '.jpg?v=' + locationRevision} alt="" loading="lazy"
          decoding="async" onError={() => setFailed(true)} />)}
    </span>
    {saved && <Star className="album-star" fill="currentColor" />}
    {!photo && <AlbumDuration index={index} />}
    <span className="video-card-title"><span>{title}</span></span>
  </button></VideoMenu>
})

function LibraryNotice({state}: {state: State}) {
  if (!state.libraryError) return null
  return <div className="library-error" role="alert">
    <span>{state.libraryError}</span>
    {state.canRelocate && <Button variant="outline" size="sm" onClick={() => send('relocateVideo')}>重新定位</Button>}
    <Button variant="ghost" size="icon-sm" aria-label="关闭提示" onClick={() => send('clearLibraryError')}><X /></Button>
  </div>
}

function matchingVideos(names: readonly string[], search: string, localized = false) {
  const results: {name: string; index: number}[] = []
  names.forEach((name, index) => {
    if (!search || (localized ? name.toLocaleLowerCase() : name.toLowerCase()).includes(search)) results.push({ name, index })
  })
  return results
}

const libraryWindowThreshold = 40
const libraryOverscan = 3

function Home({ state, query, setQuery, showFavorites, view, filter, setFilter }: {
  filter: string; setFilter: (value: string) => void
  view: (index: number, album?: Album) => void
  state: State; query: string; setQuery: (query: string) => void; showFavorites: () => void
}) {
  const search = query.trim().toLocaleLowerCase()
  const background = state.backgroundPlayback && state.phase === 2
  const wide = filter === '视频'
  const [albumName, setAlbumName] = useState('')
  const album = state.albums.find(a => a.name === albumName)
  const [edit, setEdit] = useState<{name: string; selected: Set<number>; version: number; revision: number}>()
  const [deleting, setDeleting] = useState(false)
  const browsing = filter === '相簿' && !album && !edit
  const albumTitle = edit ? undefined : album?.name
  const beginEdit = () => {
    setQuery('')
    setEdit({name: album?.name ?? '', selected: new Set(album?.indices), version: state.libraryVersion, revision: state.albumRevision})
  }
  const conflict = edit && (edit.version !== state.libraryVersion || edit.revision !== state.albumRevision)
  const duplicate = edit && state.albums.some(a => a !== album && a.name === edit.name.trim().normalize())
  const cover = (index: number) => './covers/' + index + '.jpg?v=' + state.libraryLocationRevision
  const [columns, setColumns] = useState(1)
  const [density, setDensity] = useState(1)
  const matches = useMemo(() => {
    if (browsing) return []
    if (album && !edit) return album.indices.map(index => ({index, name: state.library[index]}))
      .filter(item => !search || item.name.toLocaleLowerCase().includes(search))
    const items = matchingVideos(state.library, search, true)
    if (edit) return items
    return filter === '全部' ? items : items.filter(({index}) => state.photos[index] === (filter === '照片'))
  }, [state.library, state.photos, search, filter, album, browsing, !!edit])
  const count = matches.length
  const windowed = count > libraryWindowThreshold
  const hasResume = !!state.resume
  const home = useRef<HTMLElement>(null)
  const cards = useRef<HTMLDivElement>(null)
  const [range, setRange] = useState({ start: 0, end: libraryOverscan + 1 })
  const [focusedRow, setFocusedRow] = useState<number>()

  useLayoutEffect(() => {
    if (!albumTitle) return
    const title = home.current?.querySelector('h1')
    const context = document.createElement('canvas').getContext('2d')
    if (!title || !context) return
    context.font = getComputedStyle(title).font
    const capHeight = context.measureText('H').actualBoundingBoxAscent
    const { actualBoundingBoxAscent, actualBoundingBoxDescent } = context.measureText(albumTitle)
    const offset = Math.round((actualBoundingBoxAscent - actualBoundingBoxDescent - capHeight) / 2)
    if (!offset) return
    title.style.translate = `0 ${offset}px`
    return () => { title.style.translate = '' }
  }, [albumTitle])

  useLayoutEffect(() => {
    const scroller = home.current
    const grid = cards.current
    if (!windowed || !scroller || !grid) return
    let frame = 0
    const update = () => {
      frame = 0
      const style = getComputedStyle(grid)
      const tile = style.getPropertyValue('--tile').trim()
      const gap = Number.parseFloat(style.columnGap)
      const minimum = Number.parseFloat(tile) * (tile.endsWith('%') ? grid.clientWidth / 100 : 1)
      const cols = wide ? 1 : Math.max(1, Math.floor((grid.clientWidth + gap) / (minimum + gap)))
      setColumns(cols)
      const height = wide ? grid.firstElementChild!.getBoundingClientRect().height : (grid.clientWidth - (cols - 1) * gap) / cols
      grid.style.gridAutoRows = height + 'px'
      const stride = height + Number.parseFloat(style.rowGap)
      const top = scroller.getBoundingClientRect().top - grid.getBoundingClientRect().top
      const start = Math.max(0, Math.floor(top / stride) - libraryOverscan) * cols
      const end = Math.min(count, (Math.ceil((top + scroller.clientHeight) / stride) + libraryOverscan) * cols)
      setRange(previous => previous.start === start && previous.end === end ? previous : { start, end })
    }
    const schedule = () => { if (!frame) frame = requestAnimationFrame(update) }
    const resize = new ResizeObserver(schedule)
    resize.observe(scroller)
    resize.observe(grid)
    scroller.addEventListener('scroll', schedule, { passive: true })
    update()
    return () => {
      scroller.removeEventListener('scroll', schedule)
      resize.disconnect()
      cancelAnimationFrame(frame)
    }
  }, [windowed, wide, count, density, hasResume, state.libraryError, state.canRelocate, state.libraryLocationRevision, matches])

  const focusNextCard = (event: React.KeyboardEvent<HTMLDivElement>) => {
    if (event.key !== 'Tab' || event.metaKey || event.ctrlKey || !(event.target instanceof HTMLButtonElement)) return
    const row = Number(event.target.dataset.libraryRow) + (event.shiftKey ? -1 : 1)
    if (row < 0 || row >= count) return
    const grid = event.currentTarget
    const selector = `[data-library-row="${row}"]`
    if (grid.querySelector(selector)) return
    event.preventDefault()
    flushSync(() => setFocusedRow(row))
    grid.querySelector<HTMLButtonElement>(selector)?.focus()
  }

  const openItem = useCallback((index: number) => {
    if (state.photos[index]) view(index, album)
    else send('playLibrary', album ? {index, album: album.name} : index)
  }, [view, album, state.photos])
  const renderCard = ({name, index}: (typeof matches)[number], row?: number) => edit ?
    <Button key={index} variant="ghost" className="video-card album-pick" title={name} aria-label={name}
      aria-pressed={edit.selected.has(index)} data-library-row={row}
      style={row === undefined ? undefined : {gridRow: Math.floor(row / columns) + 1, gridColumn: row % columns + 1}}
      onClick={() => {
        const selected = new Set(edit.selected)
        if (!selected.delete(index)) selected.add(index)
        setEdit({...edit, selected})
      }}>
      <span className="video-card-art"><img src={cover(index)} alt="" loading="lazy" /></span>
      <span className="album-check">{edit.selected.has(index) && <Check />}</span>
      {!state.photos[index] && <AlbumDuration index={index} />}
    </Button> :
    <VideoCard key={index + ':' + state.libraryLocationRevision} title={name} index={index}
      wide={wide} photo={state.photos[index]} view={openItem} columns={columns}
      version={state.libraryVersion} saved={state.libraryFavorites[index]} count={state.library.length}
      locationRevision={state.libraryLocationRevision} row={row} />

  const detail = !!album && !edit
  const zoom = <div className="tile-zoom" role="group" aria-label="缩略图大小">
    <Button variant="ghost" size="icon-sm" aria-label="缩小缩略图" disabled={density === 0} onClick={() => setDensity(density - 1)}><Minus /></Button>
      <Button variant="ghost" size="icon-sm" aria-label="放大缩略图" disabled={density === 2} onClick={() => setDensity(density + 1)}><Plus /></Button>
  </div>
  return <main ref={home} className="video-home" data-density={density} data-wide={wide} data-detail={detail}>
    <header className="home-heading">
      {detail && <Button variant="ghost" size="icon-sm" aria-label="返回相簿" onClick={() => { setAlbumName(''); setQuery('') }}><ChevronLeft /></Button>}
      <h1 title={album?.name}>{edit ? '选择媒体' : album?.name || '媒体库'}</h1>
      {detail && <span className="album-count">{count} 项</span>}
      {filter !== '相簿' && (background ? <div className="resume-link background-controls">
        <Button variant="ghost" size="icon-sm" aria-label={state.playing ? '暂停后台播放' : '继续后台播放'} onClick={() => send('toggle')}>
          {state.playing ? <Pause fill="currentColor" /> : <Play fill="currentColor" />}
        </Button>
        <Button variant="ghost" title={state.title + ' · 返回播放器'} aria-label="返回播放器" onClick={() => window.framePlayer()}>
          {state.playing ? '播放中' : '已暂停'}<strong>{state.title}</strong><ChevronRight />
        </Button>
      </div> : state.resume &&
        <Button variant="ghost" className="resume-link" onClick={() => send('resume')}
          title={state.resume.title + ' · ' + timestamp(state.resume.time)}>
          <Play fill="currentColor" />继续观看<strong>{state.resume.title}</strong><time>{timestamp(state.resume.time)}</time>
        </Button>)}
      <label className="search home-search"><Search /><Input type="search" aria-label="搜索媒体" placeholder="搜索"
        value={query} onChange={event => setQuery(event.target.value)} /></label>
      {detail && zoom}
      <Button variant="ghost" size="icon-navbar" aria-label="收藏" title="收藏" onClick={showFavorites}><Star /></Button>
      {detail && <DropdownMenu>
        <DropdownMenuTrigger asChild><Button variant="ghost" size="icon-navbar" aria-label="相簿操作"><Ellipsis /></Button></DropdownMenuTrigger>
        <DropdownMenuContent align="end">
          <DropdownMenuItem onSelect={beginEdit}><Pencil />编辑相簿</DropdownMenuItem>
          <DropdownMenuSeparator />
          <DropdownMenuItem data-danger="" onSelect={() => setDeleting(true)}><Trash2 />删除相簿</DropdownMenuItem>
        </DropdownMenuContent>
      </DropdownMenu>}
    </header>

    <LibraryNotice state={state} />
    {!detail && <div className="album-filter">
      {edit ? <>
        <Input value={edit.name} autoFocus maxLength={60} placeholder="相簿名称" aria-label="相簿名称" onChange={e => setEdit({...edit, name: e.target.value})} />
        <Button variant="ghost" onClick={() => { setEdit(undefined); setQuery('') }}>取消</Button>
        <Button variant="emphasis" disabled={!edit.name.trim() || !!duplicate || !!conflict} onClick={() => {
          const name = edit.name.trim().normalize()
          send('saveAlbum', {name, old: album?.name ?? null, version: edit.version, revision: edit.revision, indices: [...edit.selected]})
          setAlbumName(name); setEdit(undefined); setQuery('')
        }}>完成 ({edit.selected.size})</Button>
      </> : <Tabs value={filter} onValueChange={kind => { setFilter(kind); setQuery(''); if (home.current) home.current.scrollTop = 0 }}>
        <TabsList aria-label="媒体类型">{['全部', '照片', '视频', '相簿'].map(kind =>
          <TabsTrigger key={kind} value={kind}>{kind}</TabsTrigger>)}</TabsList>
      </Tabs>}
      {browsing ? <Button variant="ghost" aria-label="新建相簿" onClick={beginEdit}><Plus />新建</Button> : !edit && <>
      <span>{count} 项</span>
      {!wide && zoom}</>}
    </div>}
    {(duplicate || conflict) && <p role="alert">{conflict ? '媒体库已更新，请取消后重新编辑' : '相簿名称已存在'}</p>}
    {deleting && album && <Dialog open onOpenChange={setDeleting}><DialogContent aria-describedby={undefined} closeLabel="关闭">
      <DialogTitle>删除相簿？</DialogTitle><p>照片和视频仍会保留在媒体库中。</p>
      <footer><Button variant="outline" onClick={() => setDeleting(false)}>取消</Button>
        <Button variant="destructive" onClick={() => {
          send('deleteAlbum', {name: album.name, version: state.libraryVersion, revision: state.albumRevision})
          setDeleting(false); setAlbumName(''); setQuery('')
        }}>删除相簿</Button></footer>
    </DialogContent></Dialog>}
    {browsing ? <div className="album-list">{state.albums.filter(a => a.name.toLocaleLowerCase().includes(search)).map(a =>
      <Button variant="ghost" className="album-cover" title={a.name + " · " + a.indices.length + " 项"} key={a.name} onClick={() => { setAlbumName(a.name); setQuery('') }}>
        <span>{a.indices.length ? <img src={cover(a.indices[0])} alt="" loading="lazy" /> : <ImagePlus />}</span>
        <strong>{a.name}</strong>
      </Button>)}
      {!state.albums.length && <Button variant="outline" className="album-new" onClick={beginEdit}><Plus />新建相簿</Button>}
      {!!state.albums.length && !state.albums.some(a => a.name.toLocaleLowerCase().includes(search)) && <p>没有匹配的相簿</p>}
    </div> : windowed ? <div ref={cards} className="video-cards video-cards-window"
      onFocus={event => {
        if (event.target instanceof HTMLButtonElement) setFocusedRow(Number(event.target.dataset.libraryRow))
      }} onKeyDown={focusNextCard}>{visibleRows(count, range, focusedRow).map(row => renderCard(matches[row], row))}</div>
      : count ? <div className="video-cards">{matches.map(match => renderCard(match))}</div>
      : <div className="home-empty">{album && !edit && !search ? <Button variant="outline" onClick={beginEdit}><Plus />添加到相簿</Button> : state.library.length ? <p role="status">没有匹配的媒体</p> :
        <Button variant="outline" onClick={() => send('import')}><FolderOpen />添加照片和视频</Button>}</div>}
  </main>
}

function QueuePreview({ cover, duration, locationRevision }: {cover: number | null; duration?: number; locationRevision: number}) {
  const cached = useSyncExternalStore(watchCoverDuration, () => cover === null ? undefined : coverDurations.get(cover))
  const seconds = duration || cached
  return <span className="queue-preview" aria-hidden="true">
    <Film strokeWidth={1.4} />
    {cover !== null && <img src={'./covers/' + cover + '.jpg?v=' + locationRevision} alt="" loading="lazy" decoding="async"
      onError={event => { event.currentTarget.hidden = true }} />}
    {!!seconds && <time>{timestamp(seconds)}</time>}
  </span>
}

const QueueRow = memo(function QueueRow({ name, index, version, current, saved, preview, duration, remove, count, locationRevision }: {
  name: string; index: number; version: number; current: boolean; saved: boolean; count: number
  locationRevision: number
  preview?: {cover: number | null; format: string}; duration?: number
  remove: (row: {index: number; version: number}) => void
}) {
  return <VideoMenu {...{name, index, version, saved, count, remove}}>
        <Button variant="ghost" className={'queue-item' + (preview ? ' queue-item-preview' : '')} data-current={current} aria-current={current ? 'true' : undefined}
          title={name} onClick={() => send('select', index)}>
          {preview ? <>
            <QueuePreview key={preview.cover + ':' + locationRevision} cover={preview.cover} duration={duration} locationRevision={locationRevision} />
            <span className="queue-preview-details">
              <strong>{name}</strong>
              {(current || preview.format) && <span className="queue-preview-meta">
                {current && <span className="queue-now-playing"><Play strokeWidth={1.6} aria-hidden="true" />当前视频</span>}
                {preview.format && <span>{preview.format}</span>}
              </span>}
            </span>
          </> : <>{current ? <Play strokeWidth={1.6} /> : <Film strokeWidth={1.6} />}<span>{name}</span></>}
        </Button>
  </VideoMenu>
})

function VideoMenu({name, index, version, saved, count, remove, children}: {
  name: string; index: number; version: number; saved: boolean; count: number
  remove?: (row: {index: number; version: number}) => void
  children: React.ReactElement
}) {
  const [newName, setNewName] = useState<string>()
  const library = !remove
  const row = {index, version, library}
  return <>
    <ContextMenu>
      <ContextMenuTrigger asChild>
        {children}
      </ContextMenuTrigger>
      <ContextMenuContent data-queue-overlay="">
        <ContextMenuItem onSelect={() => setNewName(name)}><Pencil />重命名</ContextMenuItem>
        <ContextMenuItem onSelect={() => send('favoriteQueue', row)}><Star />{saved ? '取消收藏' : '加入收藏'}</ContextMenuItem>
        <ContextMenuItem onSelect={() => send('revealQueue', row)}><FolderOpen />在 Finder 中显示</ContextMenuItem>
        <ContextMenuSeparator />
        <ContextMenuItem disabled={index === 0} onSelect={() => send('moveQueue', {library, from: index, to: index - 1, version})}>上移</ContextMenuItem>
        <ContextMenuItem disabled={index === count - 1} onSelect={() => send('moveQueue', {library, from: index, to: index + 1, version})}>下移</ContextMenuItem>
        <ContextMenuSeparator />
        <ContextMenuItem data-danger="" onSelect={() => remove ? remove(row) : send('removeQueue', row)}><X />{library ? '移出媒体库' : '移出播放列表'}</ContextMenuItem>
      </ContextMenuContent>
    </ContextMenu>
    {newName !== undefined && <Dialog open onOpenChange={open => { if (!open) setNewName(undefined) }}>
      <DialogContent data-queue-overlay="" aria-describedby={undefined}>
        <DialogTitle>重命名</DialogTitle>
        <form onSubmit={event => {
          event.preventDefault()
          if (!newName.trim()) return
          send('renameQueue', {...row, name: newName})
          setNewName(undefined)
        }}>
          <Input aria-label="媒体名称" value={newName} onChange={event => setNewName(event.target.value)}
            onFocus={event => event.currentTarget.select()} maxLength={180} />
          <footer>
            <Button variant="outline" type="button" onClick={() => setNewName(undefined)}>取消</Button>
            <Button variant="emphasis" type="submit" disabled={!newName.trim()}>保存</Button>
          </footer>
        </form>
      </DialogContent>
    </Dialog>}
  </>
}

type VideoSize = { width?: string; height?: string }
type PlayerPosition = { x: number; y: number }

function snapPosition(offset: number, room: number, previous: number) {
  if (room < 12) return 0
  const clamped = Math.max(0, Math.min(offset, room))
  const nearest = Math.round(clamped / room * 2) / 2
  const target = nearest * room
  const distance = Math.abs(clamped - target)
  const snapDistance = previous === nearest ? 22 : 13
  if (distance <= Math.min(snapDistance, room / 5)) return nearest
  const attraction = Math.max(0, 1 - distance / Math.min(34, room / 4))
  return (clamped + (target - clamped) * attraction ** 1.4) / room
}

function VideoMove({ position, update, toggle }: {
  position: React.RefObject<PlayerPosition>
  update: () => void
  toggle: () => void
}) {
  const drag = useRef<{ x: number; y: number; left: number; top: number; width: number; height: number; moved: boolean } | null>(null)
  return <div className="stage-click"
    onPointerDown={event => {
      if (event.button !== 0) return
      drag.current = null
      const stage = event.currentTarget.parentElement!
      const area = stage.parentElement!
      const width = area.clientWidth - stage.offsetWidth
      const height = area.clientHeight - stage.offsetHeight
      if (width < 12 && height < 12) return
      drag.current = { x: event.clientX, y: event.clientY, left: position.current.x * width,
        top: position.current.y * height, width, height, moved: false }
      event.currentTarget.setPointerCapture(event.pointerId)
    }}
    onPointerMove={event => {
      const start = drag.current
      if (!start || !event.currentTarget.hasPointerCapture(event.pointerId)) return
      const dx = event.clientX - start.x
      const dy = event.clientY - start.y
      if (!start.moved && Math.hypot(dx, dy) < 5) return
      start.moved = true
      event.currentTarget.setAttribute('data-moving', '')
      const {x, y} = position.current
      const nextX = snapPosition(start.left + dx, start.width, x)
      const nextY = snapPosition(start.top + dy, start.height, y)
      if (nextX === x && nextY === y) return
      position.current = {x: nextX, y: nextY}
      update()
    }}
    onPointerCancel={event => { drag.current = null; event.currentTarget.removeAttribute('data-moving') }}
    onLostPointerCapture={event => event.currentTarget.removeAttribute('data-moving')}
    onClick={() => {
      if (!drag.current?.moved) toggle()
      drag.current = null
    }} />
}

function VideoResize({ stage, size }: {
  stage: React.RefObject<HTMLElement | null>
  size: React.RefObject<VideoSize>
}) {
  const drag = useRef<{ x: number; y: number; width: number; height: number; maxWidth: number; maxHeight: number } | null>(null)
  const pending = useRef<{node: HTMLElement; start: NonNullable<typeof drag.current>; dx: number; dy: number; edge: string} | null>(null)
  const frameRequest = useRef(0)
  useLayoutEffect(() => () => {
    cancelAnimationFrame(frameRequest.current)
    pending.current = null
    frameRequest.current = 0
    stage.current?.removeAttribute('data-resizing')
  }, [stage])
  const measure = (node: HTMLElement, x: number, y: number) => {
    const frame = node.getBoundingClientRect()
    const parent = node.parentElement
    const maxWidth = parent ? parent.clientWidth - parseFloat(getComputedStyle(parent).paddingRight) : frame.width
    const top = parent?.getBoundingClientRect().top ?? frame.top
    const maxHeight = matchMedia('(max-width: 715px)').matches
      ? parseFloat(getComputedStyle(node).maxHeight)
      : Math.max(190, innerHeight - Math.max(0, top) - 10)
    return {x, y, width: frame.width, height: frame.height, maxWidth, maxHeight}
  }
  const resize = (node: HTMLElement, start: ReturnType<typeof measure>, dx: number, dy: number, edge: string) => {
    const width = Math.min(start.maxWidth, Math.max(330, start.width + dx))
    const height = Math.min(start.maxHeight, Math.max(190, start.height + dy))
    if (edge !== 'bottom' && start.maxWidth > 0 && (dx || size.current.width != null)) {
      const value = 100 * width / start.maxWidth + '%'
      if (value !== size.current.width) {
        size.current.width = value
        node.style.setProperty('--video-width', value)
      }
    }
    if (edge !== 'right' && (dy || size.current.height != null)) {
      const value = height + 'px'
      if (value !== size.current.height) {
        size.current.height = value
        node.style.setProperty('--video-height', value)
      }
    }
  }
  const flush = () => {
    frameRequest.current = 0
    const input = pending.current
    pending.current = null
    if (input && input.node === stage.current) resize(input.node, input.start, input.dx, input.dy, input.edge)
  }
  const reset = () => {
    size.current = {}
    stage.current?.style.removeProperty('--video-width')
    stage.current?.style.removeProperty('--video-height')
  }
  const finish = () => {
    cancelAnimationFrame(frameRequest.current)
    flush()
    drag.current = null
    stage.current?.removeAttribute('data-resizing')
  }
  return ([
    ['right', '调整视频宽度'],
    ['bottom', '调整视频高度'],
    ['corner', '调整视频宽度和高度']
  ] as const).map(([edge, label]) =>
    <button key={edge} type="button" className={'stage-resize resize-' + edge} aria-label={label}
      onPointerDown={event => {
        if (event.button !== 0 || !stage.current || drag.current) return
        event.preventDefault()
        if (edge !== 'right' && matchMedia('(max-width: 715px)').matches) {
          const cinema = stage.current.closest('.cinema')
          const focused = document.activeElement
          if (focused instanceof HTMLElement && !stage.current.contains(focused)) focused.blur()
          if (cinema) cinema.scrollTop = 0
        }
        event.currentTarget.setPointerCapture(event.pointerId)
        drag.current = measure(stage.current, event.clientX, event.clientY)
        stage.current.setAttribute('data-resizing', '')
      }}
      onPointerMove={event => {
        const start = drag.current
        if (start && stage.current && event.currentTarget.hasPointerCapture(event.pointerId)) {
          pending.current = {node: stage.current, start, dx: event.clientX - start.x, dy: event.clientY - start.y, edge}
          if (!frameRequest.current) frameRequest.current = requestAnimationFrame(flush)
        }
      }}
      onPointerUp={event => {
        const start = drag.current
        const node = stage.current
        if (start && node && event.currentTarget.hasPointerCapture(event.pointerId)) {
          pending.current = {node, start, dx: event.clientX - start.x, dy: event.clientY - start.y, edge}
        }
        finish()
      }} onPointerCancel={finish} onLostPointerCapture={finish} onDoubleClick={reset}
      onKeyDown={event => {
        const node = stage.current
        if (!node) return
        const dx = event.key === 'ArrowLeft' ? -16 : event.key === 'ArrowRight' ? 16 : 0
        const dy = event.key === 'ArrowUp' ? -16 : event.key === 'ArrowDown' ? 16 : 0
        if (dx || dy) {
          event.preventDefault()
          if ((dx && edge !== 'bottom') || (dy && edge !== 'right')) {
            resize(node, measure(node, 0, 0), dx, dy, dx ? 'right' : 'bottom')
          }
        } else if (event.key === 'Home') {
          event.preventDefault()
          reset()
        }
      }}
    />
  )
}

function ScrollIndicator() {
  const indicator = useRef<HTMLDivElement>(null)
  useEffect(() => {
    const thumb = indicator.current
    if (!thumb) return
    let frame = 0
    let hideTimer = 0
    let scroller: HTMLElement | undefined
    const hide = () => thumb.removeAttribute('data-scrolling')
    const position = () => {
      frame = 0
      if (!scroller?.isConnected || scroller.scrollHeight <= scroller.clientHeight) {
        hide()
        return
      }
      const bounds = scroller.getBoundingClientRect()
      const top = Math.max(52, bounds.top) + 3
      const track = Math.min(innerHeight, bounds.bottom) - top - 3
      if (track <= 18) { hide(); return }
      const height = Math.max(18, track * scroller.clientHeight / scroller.scrollHeight)
      const progress = Math.max(0, Math.min(1, scroller.scrollTop / (scroller.scrollHeight - scroller.clientHeight)))
      thumb.style.height = height + 'px'
      const rightInset = scroller.matches('.queue-items') ? 4 : 7
      thumb.style.transform = 'translate3d(' + (bounds.right - rightInset) + 'px,' + (top + (track - height) * progress) + 'px,0)'
      thumb.setAttribute('data-scrolling', '')
      clearTimeout(hideTimer)
      hideTimer = window.setTimeout(hide, 480)
    }
    const onScroll = (event: Event) => {
      const target = event.target
      if (!(target instanceof HTMLElement) || !target.matches('.cinema, .video-home, .queue-items')) return
      scroller = target
      if (!frame) frame = requestAnimationFrame(position)
    }
    document.addEventListener('scroll', onScroll, {capture: true, passive: true})
    window.addEventListener('resize', hide)
    return () => {
      document.removeEventListener('scroll', onScroll, true)
      window.removeEventListener('resize', hide)
      cancelAnimationFrame(frame)
      clearTimeout(hideTimer)
    }
  }, [])
  return <div className="scroll-indicator" ref={indicator} aria-hidden="true" />
}

function QueueResize({ cinema, width, close }: {
  cinema: React.RefObject<HTMLElement | null>; width: React.RefObject<number>; close: () => void
}) {
  const drag = useRef<{pointerId: number; x: number; latestX: number; percent: number; viewport: number} | null>(null)
  const frameRequest = useRef(0)
  const handle = useRef<HTMLDivElement>(null)
  useLayoutEffect(() => {
    handle.current?.setAttribute('aria-valuenow', String(Math.round(width.current)))
    return () => cancelAnimationFrame(frameRequest.current)
  }, [width])
  const setWidth = (percent: number) => {
    const next = Math.max(20, Math.min(40, percent))
    if (next === width.current) return
    if (Math.round(next) !== Math.round(width.current)) {
      handle.current?.setAttribute('aria-valuenow', String(Math.round(next)))
    }
    width.current = next
    cinema.current?.style.setProperty('--queue-width', next + 'vw')
    cinema.current?.querySelector<HTMLElement>('.queue')?.style.setProperty('--queue-width', next + 'vw')
  }
  const clearDrag = () => {
    drag.current = null
    handle.current?.removeAttribute('data-resizing')
  }
  const flush = () => {
    frameRequest.current = 0
    const start = drag.current
    if (!start) return
    const delta = start.x - start.latestX
    setWidth(start.percent + 100 * delta / start.viewport)
    if (delta <= (20 - start.percent) * start.viewport / 100 - 24) {
      clearDrag()
      close()
    }
  }
  const finish = (pointerId: number, clientX?: number) => {
    const start = drag.current
    if (!start || start.pointerId !== pointerId) return
    if (clientX !== undefined) start.latestX = clientX
    cancelAnimationFrame(frameRequest.current)
    flush()
    if (drag.current) clearDrag()
  }
  return <div ref={handle} className="queue-resize" role="separator" tabIndex={0}
    aria-label="播放列表宽度" aria-orientation="vertical" aria-controls="player-queue"
    aria-valuemin={20} aria-valuemax={40}
    onPointerDown={event => {
      if (event.button !== 0 || drag.current) return
      event.preventDefault()
      drag.current = {pointerId: event.pointerId, x: event.clientX, latestX: event.clientX,
        percent: width.current, viewport: window.innerWidth}
      event.currentTarget.setPointerCapture(event.pointerId)
      event.currentTarget.setAttribute('data-resizing', '')
    }}
    onPointerMove={event => {
      const start = drag.current
      if (!start || start.pointerId !== event.pointerId) return
      start.latestX = event.clientX
      if (!frameRequest.current) frameRequest.current = requestAnimationFrame(flush)
    }}
    onPointerUp={event => finish(event.pointerId, event.clientX)}
    onPointerCancel={event => finish(event.pointerId)}
    onLostPointerCapture={event => finish(event.pointerId)}
    onKeyDown={event => {
      const targets: Record<string, number> = {
        ArrowLeft: width.current + 2, ArrowRight: width.current - 2, Home: 20, End: 40
      }
      const target = targets[event.key]
      if (typeof target !== 'number') return
      event.preventDefault()
      setWidth(target)
    }} />
}

function PhotoViewer({state, index, favorites, album, close}: {state: State; index: number; favorites: boolean; album?: Album; close: () => void}) {
  const [current, setCurrent] = useState(index)
  const [failed, setFailed] = useState(false)
  const photos = useMemo(() => {
    if (favorites) return state.favoritePhotos
    if (!album) return state.photos
    const members = new Set(album.indices)
    return state.photos.map((isPhoto, i) => isPhoto && members.has(i))
  }, [favorites, album, state.photos, state.favoritePhotos])
  const name = (favorites ? state.favorites : state.library)[current]
  const nearby = [current]
  for (let i = 0; i < 3; i++) {
    const left = nearby[0] > 0 ? photos.lastIndexOf(true, nearby[0] - 1) : -1
    const right = photos.indexOf(true, nearby[nearby.length - 1] + 1)
    if (left >= 0) nearby.unshift(left)
    if (right >= 0) nearby.push(right)
  }
  const previous = photos.lastIndexOf(true, current - 1)
  const next = photos.indexOf(true, current + 1)
  const go = (to: number) => { if (to >= 0 && to !== current) { setFailed(false); setCurrent(to) } }
  return <Dialog open onOpenChange={open => { if (!open) close() }}>
    <DialogContent className="album-viewer" closeLabel="关闭照片" aria-describedby={undefined} onKeyDown={e => {
      if (e.key === 'ArrowLeft' && current > 0) go(previous)
      if (e.key === 'ArrowRight') go(next)
    }}>
      <DialogTitle>{name}</DialogTitle>
      {failed ? <p>无法读取图片，请检查原文件</p> : <img key={current} alt={name} onError={() => setFailed(true)}
        src={'./' + (favorites ? 'favorite-photos' : 'photos') + '/' + current + '.jpg?v=' + state.libraryLocationRevision} />}
      <div className="album-strip"><Button variant="ghost" size="icon-sm" aria-label="上一张" disabled={!current || previous < 0} onClick={() => go(previous)}><ChevronLeft /></Button>
        {!favorites && nearby.map(i => <Button key={i} variant="ghost" size="icon-sm" aria-label={state.library[i]} aria-pressed={i === current} onClick={() => go(i)}>
          <img src={'./covers/' + i + '.jpg?v=' + state.libraryLocationRevision} alt="" />
        </Button>)}
        <Button variant="ghost" size="icon-sm" aria-label="下一张" disabled={next < 0} onClick={() => go(next)}><ChevronRight /></Button></div>
    </DialogContent>
  </Dialog>
}

function App() {
  const [photo, setPhoto] = useState<{index: number; favorites: boolean; album?: Album}>()
  const viewPhoto = useCallback((index: number, album?: Album) => setPhoto({index, favorites: false, album}), [])
  const [state, setState] = useState(() => ({...initial, ...window.frameInitialState}))
  const [page, setPage] = useState<'home' | 'player'>('home')
  const [settings, setSettings] = useState(false)
  const [windowed, setWindowed] = useState(false)
  const [queueOpen, setQueueOpen] = useState(true)
  const queueWidth = useRef(23)
  const cinema = useRef<HTMLElement | null>(null)
  const bindCinema = useCallback((node: HTMLElement | null) => {
    cinema.current = node
    node?.style.setProperty('--queue-width', queueWidth.current + 'vw')
  }, [])
  const bindQueue = useCallback((node: HTMLElement | null) => {
    node?.style.setProperty('--queue-width', queueWidth.current + 'vw')
  }, [])
  const [collection, setCollection] = useState('queue')
  const [quick, setQuick] = useState(false)
  const [volumeOpen, setVolumeOpen] = useState(false)
  const [qualityOpen, setQualityOpen] = useState(false)
  const [stageMenuOpen, setStageMenuOpen] = useState(false)
  const [subtitleTrack, setSubtitleTrack] = useState<SubtitleTrack | null>(null)
  const [subtitleError, setSubtitleError] = useState<{key: string; message: string} | null>(null)
  const subtitles = subtitleTrack?.key === state.subtitleMediaKey ? subtitleTrack : null
  const subtitleMessage = subtitleError?.key === state.subtitleMediaKey ? subtitleError.message : ''
  const changeSubtitles = (change: Partial<Pick<SubtitleTrack, 'visible' | 'delay'>>) => {
    setSubtitleTrack(track => track?.key === state.subtitleMediaKey ? {...track, ...change} : track)
  }
  const [compactControls, setCompactControls] = useState(false)
  const [query, setQuery] = useState('')
  const [filter, setFilter] = useState('全部')
  const [homeQuery, setHomeQuery] = useState('')
  const matchingQueue = useMemo(() => matchingVideos(state.queue, query.toLowerCase()), [state.queue, query])
  const queueItems = useRef<HTMLDivElement>(null)
  const fullscreenQueueTop = useRef(0)
  const [dismissQueueOverlay, setDismissQueueOverlay] = useState(false)
  const queueRemoval = useRef<{version: number; top: number} | null>(null)
  const removeQueueRow = useCallback((row: {index: number; version: number}) => {
    const list = queueItems.current
    if (list) queueRemoval.current = {version: row.version, top: list.scrollTop}
    send('removeQueue', row)
  }, [])
  useLayoutEffect(() => {
    const removal = queueRemoval.current
    if (!removal || removal.version === state.queueVersion) return
    queueRemoval.current = null
    // A new queue version remounts all rows. Restore the viewport before paint.
    if (queueItems.current) queueItems.current.scrollTop = removal.top
  }, [state.queueVersion])
  const shell = useRef<HTMLDivElement>(null)
  const stage = useRef<HTMLElement | null>(null)
  const controls = useRef<HTMLDivElement>(null)
  const compactMode = useRef(false)
  const stageOffsets = useRef(new WeakMap<HTMLElement, {x: number; y: number}>())
  const videoSize = useRef<VideoSize>({})
  // A single writer owns these properties. React must not restore a stale
  // render's dimensions when it commits a compact-control update mid-gesture.
  const bindStage = useCallback((node: HTMLElement | null) => {
    stage.current = node
    if (node && videoSize.current.width) node.style.setProperty('--video-width', videoSize.current.width)
    if (node && videoSize.current.height) node.style.setProperty('--video-height', videoSize.current.height)
  }, [])
  const playerPosition = useRef<PlayerPosition>({x: 0, y: 0})
  const updatePosition = useRef(() => {})
  const expanded = state.fullscreen || windowed
  const windowedSelected = windowed && !state.fullscreen
  const inPlayer = (page === 'player' && !settings) || state.fullscreen
  const atHome = page === 'home' && !settings && !expanded
  useEffect(() => {
    const root = shell.current
    if (!root || !inPlayer || state.phase !== 2 || state.libraryError) return
    const idleAfter = 2800
    const pointers = new Set<number>()
    let deadline = 0
    let timer = 0
    const check = () => {
      timer = 0
      const remaining = deadline - performance.now()
      if (remaining > 0) {
        timer = window.setTimeout(check, remaining)
        return
      }
      const focused = document.activeElement
      if (quick || volumeOpen || qualityOpen || stageMenuOpen || window.frameWindowResizing || pointers.size || (focused instanceof HTMLElement && (focused.isContentEditable ||
          focused.matches('input,textarea,select,[role=textbox]'))) ||
          document.querySelector('[role=dialog][data-state=open], [role=menu][data-state=open], dialog[open]')) {
        activity()
        return
      }
      root.setAttribute('data-player-idle', '')
      setDeckIdle(true)
    }
    const activity = () => {
      if (root.hasAttribute('data-player-idle')) root.removeAttribute('data-player-idle')
      setDeckIdle(root.hasAttribute('data-pointer-outside-player'))
      deadline = performance.now() + idleAfter
      if (!timer) timer = window.setTimeout(check, idleAfter)
    }
    const start = (event: PointerEvent) => { pointers.add(event.pointerId); activity() }
    const end = (event: PointerEvent) => { pointers.delete(event.pointerId); activity() }
    const blur = () => { pointers.clear(); activity() }
    const move = (event: PointerEvent) => {
      root.toggleAttribute('data-pointer-in-window-controls',
        event.clientX >= 0 && event.clientX <= 100 && event.clientY >= 0 && event.clientY <= 42)
      activity()
    }
    const syncPointerBoundary = () => {
      const outside = windowed && !state.fullscreen && window.frameWindowPointerOutside === true
      root.toggleAttribute('data-pointer-outside-player', outside)
      if (outside) {
        pointers.clear()
        if (quick) setQuick(false)
        if (volumeOpen) setVolumeOpen(false)
        if (qualityOpen) setQualityOpen(false)
      }
      activity()
    }
    window.addEventListener('frame-window-pointer-boundary', syncPointerBoundary)
    window.addEventListener('pointermove', move, {capture: true, passive: true})
    window.addEventListener('pointerdown', start, {capture: true, passive: true})
    window.addEventListener('pointerup', end, {capture: true, passive: true})
    window.addEventListener('pointercancel', end, {capture: true, passive: true})
    window.addEventListener('wheel', activity, {capture: true, passive: true})
    window.addEventListener('keydown', activity, true)
    window.addEventListener('resize', activity)
    window.addEventListener('frame-window-resize', activity)
    window.addEventListener('blur', blur)
    syncPointerBoundary()
    return () => {
      window.clearTimeout(timer)
      root.removeAttribute('data-player-idle')
      setDeckIdle(false)
      root.removeAttribute('data-pointer-in-window-controls')
      root.removeAttribute('data-pointer-outside-player')
      window.removeEventListener('frame-window-pointer-boundary', syncPointerBoundary)
      window.removeEventListener('pointermove', move, true)
      window.removeEventListener('pointerdown', start, true)
      window.removeEventListener('pointerup', end, true)
      window.removeEventListener('pointercancel', end, true)
      window.removeEventListener('wheel', activity, true)
      window.removeEventListener('keydown', activity, true)
      window.removeEventListener('resize', activity)
      window.removeEventListener('frame-window-resize', activity)
      window.removeEventListener('blur', blur)
    }
  }, [inPlayer, state.phase, windowed, state.fullscreen, quick, volumeOpen, qualityOpen, stageMenuOpen, state.libraryError])
  useEffect(() => { setVolumeOpen(false) }, [inPlayer, state.index, quick])
  useLayoutEffect(() => {
    delete window.frameInitialState
    window.frameState = patch => {
      if (patch.libraryLocationRevision !== undefined && patch.libraryLocationRevision !== coverRevision) {
        coverRevision = patch.libraryLocationRevision
        coverDurations.clear()
      }
      setState(previous => ({...previous, ...patch}))
    }
    window.frameLoadSubtitles = ({key, name, text, error}) => {
      const cues = text ? parseSubtitles(text) : []
      if (!name || !cues.length) {
        setSubtitleError({key, message: error || '没有找到可用的字幕。请选择有效的 .srt 文件。'})
        return
      }
      setSubtitleError(null)
      setSubtitleTrack({key, name, cues, visible: true, delay: 0})
    }
    window.framePreferences = () => { setQuick(false); setWindowed(false); setSettings(true) }
    window.framePlayer = () => { setQuick(false); setQuery(''); setSettings(false); setPage('player') }
    send('ready')
  }, [])
  useLayoutEffect(() => { send('homeVisible', atHome) }, [atHome])
  useLayoutEffect(() => {
    const color = state.themeColor
    const rgb = [1, 3, 5].map(index => parseInt(color.slice(index, index + 2), 16) / 255)
    const linear = rgb.map(value => value <= 0.04045 ? value / 12.92 : ((value + 0.055) / 1.055) ** 2.4)
    const luminance = 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
    const style = document.documentElement.style
    style.setProperty('--primary', color)
    style.setProperty('--primary-foreground', luminance > 0.179 ? '#000' : '#fff')
  }, [state.themeColor])

  useLayoutEffect(() => {
    if (!inPlayer || state.phase !== 2 || quick || volumeOpen || qualityOpen) return
    const handleSpace = (event: KeyboardEvent) => {
      if ((event.code !== 'Space' && event.key !== ' ') || event.isComposing ||
          event.metaKey || event.altKey || event.ctrlKey || event.shiftKey) return
      const target = event.target
      if ((target instanceof HTMLElement && (target.isContentEditable || target.closest('input,textarea,select,[role=textbox]'))) ||
          document.querySelector('[role=dialog][data-state=open], [role=menu][data-state=open], dialog[open]')) return
      event.preventDefault()
      event.stopPropagation()
      if (event.repeat) return
      send('toggle')
    }
    window.addEventListener('keydown', handleSpace, true)
    return () => window.removeEventListener('keydown', handleSpace, true)
  }, [inPlayer, state.phase, quick, volumeOpen, qualityOpen])

  useEffect(() => {
    const handle = (event: KeyboardEvent) => {
      if (quick || volumeOpen) return
      if (event.key === 'Escape' && windowed) { setWindowed(false); return }
      if (event.defaultPrevented || event.metaKey || event.altKey || event.ctrlKey) return
      if (event.target instanceof HTMLElement && event.target.closest('input,textarea,[contenteditable],[role=slider],[role=tab],[role=menu],[role=dialog]')) return
      if (inPlayer && state.phase === 2 && (event.key === 'ArrowUp' || event.key === 'ArrowDown')) {
        event.preventDefault()
        send('adjustVolume', event.key === 'ArrowUp' ? 0.10 : -0.10)
        return
      }
      if (event.target instanceof HTMLElement && event.target.closest('button')) return
      if (event.key === 'Escape') { setQuick(false); setSettings(false); return }
      if (!inPlayer || state.phase !== 2) return
      if (event.key === 'ArrowLeft' || event.key === 'ArrowRight') {
        event.preventDefault()
        send('seek', progress.elapsed + (event.key === 'ArrowLeft' ? -5 : 5))
      }
    }
    document.addEventListener('keydown', handle)
    return () => document.removeEventListener('keydown', handle)
  }, [inPlayer, state.phase, windowed, quick, volumeOpen])

  useLayoutEffect(() => {
    const node = stage.current
    if (!node || !inPlayer || state.index < 0) { send('surface', null); return }
    const areaNode = node.parentElement!
    let request = 0
    let last = ''
    const round = (value: number) => Math.round(value * 2) / 2
    let lastRadius: number | undefined
    const sendRect = () => {
      // Read the layout before writing translate/attributes so WebKit needn't lay
      // out the tree again in order to position the native video.
      const bounds = node.getBoundingClientRect()
      const roomX = expanded ? 0 : areaNode.clientWidth - node.offsetWidth
      const roomY = expanded ? 0 : areaNode.clientHeight - node.offsetHeight
      const movable = roomX >= 12 || roomY >= 12
      const x = roomX >= 12 ? round(roomX * playerPosition.current.x) : 0
      const y = roomY >= 12 ? round(roomY * playerPosition.current.y) : 0
      const offset = stageOffsets.current.get(node)
      const dx = x - (offset?.x ?? 0)
      const dy = y - (offset?.y ?? 0)
      // The radius is token-based and does not depend on the stage or viewport size.
      lastRadius ??= parseFloat(getComputedStyle(node).borderTopLeftRadius) || 0
      if (dx || dy) {
        node.style.translate = x + 'px ' + y + 'px'
        stageOffsets.current.set(node, {x, y})
      }
      if (node.hasAttribute('data-movable') !== movable) node.toggleAttribute('data-movable', movable)
      const compact = bounds.width <= (compactMode.current ? 388 : 380)
      if (compact !== compactMode.current) {
        compactMode.current = compact
        setCompactControls(compact)
      }
      const area = [round(bounds.x + dx), round(bounds.y + dy), round(bounds.width), round(bounds.height),
        round(lastRadius), Number(expanded)]
      const signature = area.join(',')
      if (signature !== last) { last = signature; send('surface', area) }
    }
    const schedule = () => {
      if (request) return
      request = requestAnimationFrame(() => { request = 0; sendRect() })
    }
    // During viewport resize or a stage drag, ResizeObserver runs after
    // layout and reports all of these boxes in a single callback.
    const observer = new ResizeObserver(() => {
      cancelAnimationFrame(request)
      request = 0
      sendRect()
    })
    observer.observe(node)
    observer.observe(areaNode)
    observer.observe(document.documentElement)
    updatePosition.current = schedule
    document.addEventListener('scroll', schedule, true)
    sendRect()
    return () => {
      observer.disconnect()
      updatePosition.current = () => {}
      document.removeEventListener('scroll', schedule, true)
      cancelAnimationFrame(request)
    }
  }, [inPlayer, state.index < 0, state.roundedVideo, expanded, queueOpen, collection, state.queue.length, state.favorites.length])

  const hasMedia = state.index >= 0
  const queueOpenWithContent = (hasMedia || collection === 'favorites') && queueOpen
  const showQueue = queueOpenWithContent && !expanded
  const mountQueue = queueOpenWithContent && (!expanded || !dismissQueueOverlay)
  useLayoutEffect(() => {
    if (expanded && document.querySelector('[data-queue-overlay][data-state=open]')) setDismissQueueOverlay(true)
    if (!expanded) setDismissQueueOverlay(false)
  }, [expanded])
  useLayoutEffect(() => {
    if (showQueue && queueItems.current) queueItems.current.scrollTop = fullscreenQueueTop.current
    if (!queueOpenWithContent) fullscreenQueueTop.current = 0
  }, [showQueue, queueOpenWithContent])
  const toggle = () => send('toggle')
  const showFavorites = () => {
    setPage('player')
    setCollection('favorites')
    setQueueOpen(true)
    setQuery('')
  }
  const changeDisplay = (mode: string) => {
    if (showQueue && queueItems.current && mode !== 'normal') fullscreenQueueTop.current = queueItems.current.scrollTop
    setQuick(false)
    setWindowed(mode === 'windowed')
    if (state.fullscreen !== (mode === 'system')) send('fullscreen')
  }
  return <div ref={shell} className={'shell' + (expanded ? ' fullscreen' : '')}
    data-windowed-fullscreen={windowed && !state.fullscreen} style={{'--surface-opacity': state.opacity} as React.CSSProperties}>
    {!expanded && <>
      <header className="toolbar">
        <Button variant="ghost" className="brand" aria-label="返回媒体库" onClick={() => {
          setPage('home'); setSettings(false); setQuick(false)
          if (inPlayer) send('returnToLibrary')
        }}><Film />帧间</Button>
        <div className="window-grip" aria-hidden="true" />
        <div className="toolbar-actions">
          <Button variant="ghost" size="icon-navbar" aria-label="播放列表" aria-pressed={showQueue && inPlayer && collection === 'queue'} disabled={!hasMedia} onClick={() => {
            setQuick(false); setCollection('queue'); setSettings(false); setPage('player')
            setQueueOpen(!inPlayer || collection !== 'queue' || !queueOpen)
          }}><ListVideo /></Button>
          <Button variant="ghost" size="icon-navbar" aria-label="设置" aria-pressed={settings} onClick={() => { setQuick(false); setSettings(!settings) }}><Settings2 /></Button>
          <Button variant="ghost" size="icon-navbar" onClick={() => send(atHome ? 'import' : 'open')}
            aria-label={atHome ? '添加照片和视频' : '打开视频'}><FolderOpen /></Button>
        </div>
      </header>
    </>}
    {atHome ? <Home filter={filter} setFilter={setFilter} state={state} view={viewPhoto} query={homeQuery} setQuery={setHomeQuery} showFavorites={showFavorites} />
    : inPlayer ? <main ref={bindCinema} className={'cinema' + (showQueue ? ' queue-open' : '') + (!hasMedia ? ' empty' : '')}>
      <div className="feature">
        {!expanded && hasMedia && <header className="feature-heading">
          <h1 title={state.title}>{state.title}</h1>
          <Button variant="ghost" size="icon" data-favorite={state.favorited} aria-pressed={state.favorited}
            aria-label={state.favorited ? '取消收藏当前视频' : '收藏当前视频'}
            title={state.favorited ? '取消收藏' : '收藏视频'} disabled={state.phase !== 2} onClick={() => send('favorite')}><Star /></Button>
        </header>}
        <div className={'stage-area' + (hasMedia && !expanded ? ' movable-area' : '')}>
        <ContextMenu modal={false} onOpenChange={setStageMenuOpen}>
        <ContextMenuTrigger asChild disabled={state.phase !== 2}>
        <section className={'stage' + (hasMedia && !expanded ? ' adjustable' : '') + (state.phase === 1 || state.phase === 2 ? ' ready' : '') + (state.roundedVideo && !expanded ? ' rounded-video' : '')}
          ref={bindStage} aria-label="视频画面" tabIndex={state.phase === 2 ? 0 : undefined}>
          {state.phase === 0 && <div className="cover-title">
            <h1>帧间</h1>
            <div className="cover-actions">
              <Button variant="emphasis" size="lg" onClick={() => send('open')}><FolderOpen />打开视频</Button>
              <Button variant="secondary" size="lg" className="cover-secondary" onClick={showFavorites}><Star />收藏</Button>
            </div>
            {state.resume && <Button variant="secondary" size="lg" className="resume cover-secondary"
              title={state.resume.title} onClick={() => send('resume')}><Play /><span>继续观看 · {state.resume.title}</span><time>{timestamp(state.resume.time)}</time></Button>}
          </div>}
          {state.phase === 3 && <div className="cover-title"><h1>无法播放</h1><Button variant="emphasis" onClick={() => send('open')}>打开其他视频</Button></div>}
          {state.phase === 2 && <>
            <VideoMove position={playerPosition} update={() => updatePosition.current()} toggle={toggle} />
            {subtitles?.visible && <SubtitleOverlay track={subtitles} />}
            {state.showsMediaInfo && state.mediaInfo.length > 0 && <aside className="media-info" aria-label="统计信息">
              {state.mediaInfo.map(line => <span key={line}>{line}</span>)}
            </aside>}
            <PlaybackReadout playing={state.playing} duration={state.duration} />
          </>}
          {hasMedia && <Popover open={quick} onOpenChange={setQuick}>
          <div className={'deck' + ((state.phase === 2 && !state.playing) || quick || qualityOpen || volumeOpen || stageMenuOpen ? ' visible' : '')}>
            <div className="deck-surface">
            <div ref={controls} className="deck-row" data-compact={compactControls}>
              <Button className="deck-play" variant="ghost" size="icon-navbar" aria-label={state.playing ? '暂停' : '播放'} onClick={toggle} disabled={state.phase !== 2}>{state.playing ? <Pause /> : <Play />}</Button>
              <Timeline key={state.index} duration={state.duration} inactive={state.phase !== 2} />
              <div className="deck-actions">
              <Popover open={volumeOpen && state.phase === 2 && !quick} onOpenChange={setVolumeOpen}>
                <PopoverTrigger asChild>
                  <Button variant="ghost" size="icon-navbar" aria-label="音量" title="音量" disabled={state.phase !== 2}>
                    {state.volume === 0 ? <VolumeX /> : <Volume2 />}
                  </Button>
                </PopoverTrigger>
                <PopoverContent className="volume-popover" side="top" sideOffset={8} collisionPadding={8} aria-label="音量"
                  onOpenAutoFocus={event => {
                    const thumb = event.currentTarget instanceof HTMLElement
                      ? event.currentTarget.querySelector<HTMLElement>('[role="slider"]') : null
                    if (thumb) { event.preventDefault(); thumb.focus() }
                  }}>
                  <output aria-hidden="true">{Math.round(state.volume * 100)}%</output>
                  <Slider orientation="vertical" value={[Math.round(state.volume * 100)]}
                    onValueChange={([value]) => send('volume', value / 100)} label="音量"
                    suffix="%" />
                  <Button variant="ghost" size="icon-navbar" aria-label={state.volume === 0 ? '取消静音' : '静音'}
                    title={state.volume === 0 ? '取消静音' : '静音'} onClick={() => send('mute')}>
                    {state.volume === 0 ? <VolumeX /> : <Volume2 />}
                  </Button>
                </PopoverContent>
              </Popover>
              <DropdownMenu open={qualityOpen && inPlayer} onOpenChange={setQualityOpen}>
                {compactControls
                  ? <PopoverAnchor asChild><DropdownMenuTrigger asChild><Button variant="ghost" size="icon-navbar"
                      aria-label="更多" title="更多"><Ellipsis /></Button></DropdownMenuTrigger></PopoverAnchor>
                  : <DropdownMenuTrigger asChild><Button variant="ghost" size="icon-navbar"
                      aria-label="画质" title="画质" disabled={state.phase !== 2}><Sparkles /></Button></DropdownMenuTrigger>}
                <DropdownMenuContent align="end" side="top" sideOffset={8}
                  onCloseAutoFocus={event => { if (quick) event.preventDefault() }}>
                  {compactControls && <>
                    <DropdownMenuItem onSelect={() => setQuick(true)}><Settings2 />播放设置</DropdownMenuItem>
                    <DropdownMenuSeparator />
                  </>}
                  <DropdownMenuCheckboxItem checked={state.sharpness && !state.usesCompatibilityVideo} disabled={state.phase !== 2 || state.usesCompatibilityVideo}
                    onCheckedChange={value => send('sharpness', value)}>{state.usesCompatibilityVideo ? '超清模式（兼容播放不支持）' : state.enhancementStatus ? `超清模式（${state.enhancementStatus}）` : '超清模式'}</DropdownMenuCheckboxItem>
                  <DropdownMenuSeparator />
                  <DropdownMenuLabel>滤镜</DropdownMenuLabel>
                  <DropdownMenuRadioGroup value={state.videoFilter} onValueChange={value => send('videoFilter', value)}>
                    {([['original', '原色'], ['warm', '暖调'], ['cool', '冷调'], ['mono', '黑白']]).map(([value, label]) =>
                      <DropdownMenuRadioItem key={value} value={value} disabled={state.phase !== 2}>{label}</DropdownMenuRadioItem>)}
                  </DropdownMenuRadioGroup>
                </DropdownMenuContent>
              </DropdownMenu>
              {!compactControls && <PopoverTrigger asChild>
                <Button variant="ghost" size="icon-navbar" aria-label="播放设置" title="播放设置"><Settings2 /></Button>
              </PopoverTrigger>}
              <div className="fullscreen-switch" data-system-selected={state.fullscreen}>
                <Button variant="ghost" size="icon-navbar" aria-label={windowedSelected ? '退出全屏' : '窗口化全屏'}
                  aria-pressed={windowedSelected} title={windowedSelected ? '退出全屏' : '窗口化全屏'}
                  onClick={() => changeDisplay(windowedSelected ? 'normal' : 'windowed')}>
                  <svg aria-hidden="true" viewBox="0 0 24 24" fill="none"
                    stroke="currentColor" strokeWidth="1.8" strokeLinecap="round" strokeLinejoin="round">
                    <path d="M7 3H3v4m14-4h4v4m0 10v4h-4M3 17v4h4" />
                    <rect x="6.5" y="6" width="11" height="12" rx="1.3" />
                  </svg>
                </Button>
                <div className="fullscreen-option">
                  <Button variant="ghost" size="icon-navbar" aria-pressed={state.fullscreen}
                    aria-label={state.fullscreen ? '退出系统全屏' : '系统全屏'}
                    title={state.fullscreen ? '退出系统全屏' : '系统全屏'}
                    onClick={() => changeDisplay(state.fullscreen ? 'normal' : 'system')}>
                    <Maximize />
                  </Button>
                </div>
              </div>
              </div>
            </div>
            </div>
          </div>
          <PopoverContent className="quick-settings" aria-labelledby="quick-title" side="top" align="end"
            sideOffset={8} collisionPadding={12} hideWhenDetached
            onFocusOutside={event => {
              if (compactControls && event.target instanceof Element && event.target.closest('[aria-label="更多"]')) event.preventDefault()
            }}
            onCloseAutoFocus={event => {
              if (!compactControls) return
              event.preventDefault()
              if (document.activeElement === document.body) controls.current?.querySelector<HTMLButtonElement>('[aria-label="更多"]')?.focus()
            }}>
            <header className="quick-heading">
              <h2 id="quick-title">播放设置</h2>
              <Button variant="ghost" size="icon-navbar" aria-label="关闭播放设置" onClick={() => setQuick(false)}><X /></Button>
            </header>
            <Choices title="显示" value={state.fullscreen ? 'system' : windowed ? 'windowed' : 'normal'}
              options={[['windowed', '窗口化全屏'], ['system', '系统全屏']]} choose={changeDisplay} />
            <Choices title="倍速" value={String(state.speed)} options={speedOptions} choose={value => send('speed', Number(value))} />
            <Choices title="比例" value={String(state.framing)} options={frameOptions} choose={value => send('framing', Number(value))} />
            <div className="subtitle-settings">
              <div className="subtitle-actions">
                <span>字幕</span>
                {subtitles && <Switch checked={subtitles.visible} aria-label="显示字幕"
                  onCheckedChange={visible => changeSubtitles({visible})} disabled={state.phase !== 2} />}
                <Button variant="secondary" size="sm" disabled={state.phase !== 2}
                  onClick={() => send('openSubtitles')}>{subtitles ? '更换 .srt' : '加载 .srt'}</Button>
              </div>
              {subtitles && <>
                <div className="subtitle-name" title={subtitles.name}>{subtitles.name}</div>
                <div className="subtitle-actions">
                  <Button variant="ghost" size="sm" aria-label="字幕提前 0.5 秒"
                    disabled={subtitles.delay <= -30 || state.phase !== 2}
                    onClick={() => changeSubtitles({delay: subtitles.delay - 0.5})}>提前</Button>
                  <output aria-label="字幕时间偏移">{subtitles.delay > 0 ? '+' : ''}{subtitles.delay.toFixed(1)} 秒</output>
                  <Button variant="ghost" size="sm" aria-label="字幕延后 0.5 秒"
                    disabled={subtitles.delay >= 30 || state.phase !== 2}
                    onClick={() => changeSubtitles({delay: subtitles.delay + 0.5})}>延后</Button>
                </div>
              </>}
              {subtitleMessage && <div role="status">{subtitleMessage}</div>}
            </div>
          </PopoverContent>
          </Popover>}
          {state.phase === 2 && !expanded && <VideoResize stage={stage} size={videoSize} />}
        </section>
        </ContextMenuTrigger>
        <ContextMenuContent>
          <ContextMenuCheckboxItem checked={state.showsMediaInfo}
            onCheckedChange={value => send('showsMediaInfo', value)}>统计信息</ContextMenuCheckboxItem>
        </ContextMenuContent>
        </ContextMenu>
        </div>
        {!showQueue && <LibraryNotice state={state} />}
        {hasMedia && !expanded && <nav className="adjacent" aria-label="相邻视频">
          <Button variant="ghost" onClick={() => send('select', state.index - 1)} disabled={state.index < 1} aria-label="上一个">
            <ChevronLeft /><span><b>上一个</b>{state.queue[state.index - 1] && <span title={state.queue[state.index - 1]}>{state.queue[state.index - 1]}</span>}</span>
          </Button>
          <Button variant="ghost" onClick={() => send('select', state.index + 1)} disabled={state.index + 1 >= state.queue.length} aria-label="下一个">
            <span><b>下一个</b>{state.queue[state.index + 1] && <span title={state.queue[state.index + 1]}>{state.queue[state.index + 1]}</span>}</span><ChevronRight />
          </Button>
        </nav>}
      </div>
      {mountQueue && <aside ref={bindQueue} id="player-queue" className="queue" aria-label="播放列表与收藏" hidden={!showQueue}>
        <QueueResize cinema={cinema} width={queueWidth} close={() => setQueueOpen(false)} />
        <Tabs value={collection} onValueChange={value => { setCollection(value); setQuery(''); if (state.libraryError) send('clearLibraryError') }} className="library-tabs">
          <div className="queue-heading">
            <TabsList aria-label="视频库"><TabsTrigger value="queue">播放列表</TabsTrigger><TabsTrigger value="favorites">收藏</TabsTrigger></TabsList>
            <div className="queue-actions">
              <Button variant="ghost" size="icon-sm" aria-label="添加视频" onClick={() => send('open')}><FolderOpen /></Button>
              <Button variant="ghost" size="icon-sm" aria-label="关闭侧边栏" onClick={() => setQueueOpen(false)}><X /></Button>
            </div>
          </div>
          <LibraryNotice state={state} />
          <TabsContent value="queue" className="library-content">
            <label className="search"><Search /><Input aria-label="搜索播放列表" placeholder="搜索" value={query} onChange={event => setQuery(event.target.value)} /></label>
            <div ref={queueItems} className="queue-items" onScroll={event => {
              if (showQueue) fullscreenQueueTop.current = event.currentTarget.scrollTop
            }}><QueueRows entries={matchingQueue} compact={!state.thumbnailQueue} version={state.queueVersion} move={(from, to, version) => send('moveQueue', {from, to, version})} renderRow={({name, index}) =>
              <QueueRow key={state.queueVersion + ':' + index} name={name} index={index} version={state.queueVersion} count={state.queue.length} remove={removeQueueRow}
                locationRevision={state.libraryLocationRevision}
                current={index === state.index} saved={state.queueFavorites[index]}
                preview={state.thumbnailQueue ? state.queuePreviews[index] : undefined}
                duration={state.thumbnailQueue && index === state.index ? state.duration : undefined} />} /></div>
          </TabsContent>
          <TabsContent value="favorites" className="library-content">
            {state.favorites.length === 0 && <div className="no-favorites">暂无收藏</div>}
            <div className="queue-items"><div className="queue-rows">{state.favorites.map((name, index) => <div className="favorite-item" key={index}>
              <Button variant="ghost" className="queue-item" title={name} onClick={() => state.favoritePhotos[index] ? setPhoto({index, favorites: true}) : send('openFavorite', index)}><Star /><span>{name}</span></Button>
              <Button variant="ghost" size="icon-sm" aria-label={'取消收藏 ' + name} title="取消收藏" onClick={() => send('removeFavorite', index)}><X /></Button>
            </div>)}</div></div>
          </TabsContent>
        </Tabs>
      </aside>}
    </main> : <Preferences state={state} close={() => setSettings(false)} />}
    {photo && <PhotoViewer state={state} {...photo} close={() => setPhoto(undefined)} />}
    {!settings && !expanded && <ScrollIndicator />}
  </div>
}

const root = document.getElementById('root')
if (root) createRoot(root).render(<App />)
