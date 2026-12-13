import { useLayoutEffect, useMemo, useRef, useState } from 'react'
import type { KeyboardEvent, PointerEvent, ReactNode } from 'react'
import { flushSync } from 'react-dom'
import { GripVertical } from 'lucide-react'

type QueueEntry = { readonly name: string; readonly index: number }

const rowHeight = 34
const overscan = 6
const windowThreshold = 60

// Keep keyboard entry points and the focused row mounted while scrolling.
export function visibleRows(count: number, { start, end }: { start: number; end: number }, focused?: number) {
  const rows = new Set([0, count - 1])
  if (focused !== undefined && focused < count) rows.add(focused)
  for (let row = start; row < Math.min(count, end); row++) rows.add(row)
  return [...rows].sort((a, b) => a - b)
}

function rowAt(offsets: readonly number[], position: number) {
  let low = 0
  let high = offsets.length - 1
  while (low < high) {
    const middle = Math.floor((low + high + 1) / 2)
    if (offsets[middle] <= position) low = middle
    else high = middle - 1
  }
  return Math.min(low, offsets.length - 2)
}

export function QueueRows({ entries, compact, version, move, renderRow }: {
  readonly entries: readonly QueueEntry[]
  readonly compact: boolean
  readonly version: number
  readonly move: (from: number, to: number, version: number) => void
  readonly renderRow: (entry: QueueEntry) => ReactNode
}) {
  const root = useRef<HTMLDivElement>(null)
  const [range, setRange] = useState({ start: 0, end: 20 })
  const [focusedRow, setFocusedRow] = useState<number>()
  const [viewportWidth, setViewportWidth] = useState(200)
  const [measurementRevision, setMeasurementRevision] = useState(0)
  const measurements = useMemo(() => new Map<number, number>(), [entries, compact])
  const windowed = entries.length > windowThreshold
  const gap = compact ? 3 : 8
  const offsets = useMemo(() => {
    if (!windowed) return []
    const ratio = viewportWidth <= 150 ? .36 : .40
    const estimate = compact ? rowHeight : Math.max(60, (ratio * viewportWidth - 3) * 9 / 16 + 8)
    const positions = [0]
    for (const entry of entries) positions.push(positions[positions.length - 1] + (measurements.get(entry.index) ?? estimate) + gap)
    return positions
  }, [entries, compact, gap, measurements, measurementRevision, viewportWidth, windowed])
  const currentOffsets = useRef(offsets)
  currentOffsets.current = offsets
  const scheduleRange = useRef(() => {})
  const resizingWidth = useRef(false)
  const previousOffsets = useRef<{ entries: readonly QueueEntry[]; offsets: readonly number[] } | undefined>(undefined)

  const orderedRows = windowed ? visibleRows(entries.length, range, focusedRow) : []
  const rowKeys = orderedRows.join(',')

  useLayoutEffect(() => {
    const viewport = root.current?.parentElement
    if (!windowed || !viewport) return
    let frame = 0
    let lastWidth = viewport.clientWidth
    let widthTimer = 0
    let lastWidthCommit = 0
    const commitWidth = () => {
      widthTimer = 0
      const width = viewport.clientWidth
      resizingWidth.current = false
      if (width > 0 && width !== lastWidth) {
        lastWidth = width
        lastWidthCommit = performance.now()
        measurements.clear()
        setViewportWidth(width)
      }
    }
    const update = () => {
      frame = 0
      const width = viewport.clientWidth
      if (!compact && width > 0 && width !== lastWidth) {
        resizingWidth.current = true
        if (!widthTimer) widthTimer = window.setTimeout(commitWidth, Math.max(0, 100 - (performance.now() - lastWidthCommit)))
      }
      const positions = currentOffsets.current
      const start = Math.max(0, rowAt(positions, viewport.scrollTop) - overscan)
      const end = Math.min(entries.length, rowAt(positions, viewport.scrollTop + viewport.clientHeight) + overscan + 1)
      setRange(previous => previous.start === start && previous.end === end ? previous : { start, end })
    }
    const schedule = () => { if (!frame) frame = requestAnimationFrame(update) }
    scheduleRange.current = schedule
    const observer = new ResizeObserver(schedule)
    observer.observe(viewport)
    viewport.addEventListener('scroll', schedule, { passive: true })
    if (!compact && lastWidth > 0) setViewportWidth(lastWidth)
    update()
    return () => {
      scheduleRange.current = () => {}
      observer.disconnect()
      viewport.removeEventListener('scroll', schedule)
      cancelAnimationFrame(frame)
      clearTimeout(widthTimer)
      resizingWidth.current = false
    }
  }, [compact, entries.length, measurements, windowed])

  useLayoutEffect(() => {
    const viewport = root.current?.parentElement
    if (!windowed || !viewport) { previousOffsets.current = undefined; return }
    const previous = previousOffsets.current
    const sameRows = previous && (previous.entries === entries ||
      (previous.entries.length === entries.length && previous.entries.every((entry, index) => entry.index === entries[index]?.index)))
    if (!compact && previous && sameRows) {
      const previousHeight = previous.offsets[previous.offsets.length - 1] - gap
      const atBottom = viewport.scrollTop + viewport.clientHeight >= previousHeight - 1
      const anchor = rowAt(previous.offsets, viewport.scrollTop)
      const delta = offsets[anchor] - previous.offsets[anchor]
      if (atBottom) viewport.scrollTop = viewport.scrollHeight - viewport.clientHeight
      else if (Math.abs(delta) > .5) viewport.scrollTop += delta
    }
    previousOffsets.current = { entries, offsets }
    scheduleRange.current()
  }, [compact, entries, gap, offsets, windowed])

  useLayoutEffect(() => {
    if (!windowed || compact || !root.current) return
    const observer = new ResizeObserver(changes => {
      if (resizingWidth.current || root.current?.parentElement?.clientWidth !== viewportWidth) return
      let changed = false
      for (const change of changes) {
        if (!(change.target instanceof HTMLElement)) continue
        const index = Number(change.target.dataset.queueEntry)
        const height = change.contentRect.height
        if (height > 0 && Math.abs((measurements.get(index) ?? 0) - height) > .5) {
          measurements.set(index, height)
          changed = true
        }
      }
      if (changed) setMeasurementRevision(previous => previous + 1)
    })
    root.current.querySelectorAll('.queue-virtual-row').forEach(row => observer.observe(row))
    return () => observer.disconnect()
  }, [compact, measurements, rowKeys, viewportWidth, windowed])

  const drag = useRef<{ pointer: number; source: number; version: number; row: HTMLElement; startX: number; startY: number; startScroll: number; x: number; y: number; active: boolean; destination: number | null; frame: number } | null>(null)
  const marker = useRef<HTMLDivElement>(null)
  useLayoutEffect(() => {
    const cancel = () => {
      const state = drag.current
      if (!state) return
      cancelAnimationFrame(state.frame)
      drag.current = null
      state.row.style.removeProperty('transform')
      state.row.removeAttribute('data-dragging')
      if (marker.current) marker.current.hidden = true
      if (root.current?.hasPointerCapture(state.pointer)) root.current.releasePointerCapture(state.pointer)
    }
    const keydown = (event: globalThis.KeyboardEvent) => { if (event.key === 'Escape') cancel() }
    document.addEventListener('keydown', keydown, true)
    return () => { document.removeEventListener('keydown', keydown, true); cancel() }
  }, [entries, version, compact])

  const updateDrag = () => {
    const state = drag.current
    const node = root.current
    const viewport = node?.parentElement
    if (!state || !node || !viewport) return
    state.frame = 0
    const bounds = viewport.getBoundingClientRect()
    const outside = state.x < bounds.left || state.x > bounds.right || state.y < bounds.top || state.y > bounds.bottom
    const scroll = state.y < bounds.top + 28 ? -10 : state.y > bounds.bottom - 28 ? 10 : 0
    if (scroll && !outside) viewport.scrollTop += scroll
    const position = state.y - node.getBoundingClientRect().top
    let target = 0
    let after = false
    let line = 0
    if (windowed) {
      target = Math.max(0, Math.min(entries.length - 1, rowAt(currentOffsets.current, position)))
      const start = currentOffsets.current[target]
      const end = currentOffsets.current[target + 1] - gap
      after = position > (start + end) / 2
      line = after ? end : start
    } else {
      const rows = node.querySelectorAll<HTMLElement>('[data-queue-row]')
      for (let i = 0; i < rows.length; i++) {
        const row = rows[i]
        target = i
        after = position > row.offsetTop + row.offsetHeight / 2
        line = after ? row.offsetTop + row.offsetHeight : row.offsetTop
        if (!after) break
      }
    }
    const targetIndex = entries[target]?.index
    state.destination = outside || targetIndex === undefined ? null : targetIndex + (after ? (state.source > targetIndex ? 1 : 0) : (state.source < targetIndex ? -1 : 0))
    const x = state.x - state.startX
    const y = state.y - state.startY + viewport.scrollTop - state.startScroll
    state.row.style.transform = `translate3d(${x}px, ${y}px, 0)`
    if (marker.current) {
      marker.current.hidden = outside || state.destination === state.source
      marker.current.style.transform = `translateY(${line}px)`
    }
    if (scroll && !outside) state.frame = requestAnimationFrame(updateDrag)
  }
  const pointerDown = (event: PointerEvent<HTMLDivElement>) => {
    const handle = event.target instanceof Element && event.target.closest('[data-queue-handle]')
    const row = handle && handle.closest<HTMLElement>('[data-queue-entry]')
    if (!row || event.button !== 0 || drag.current) return
    event.preventDefault()
    const source = Number(row.dataset.queueEntry)
    drag.current = { pointer: event.pointerId, source, version, row, startX: event.clientX, startY: event.clientY,
      startScroll: root.current?.parentElement?.scrollTop ?? 0, x: event.clientX, y: event.clientY, active: false, destination: null, frame: 0 }
    event.currentTarget.setPointerCapture(event.pointerId)
  }
  const pointerMove = (event: PointerEvent<HTMLDivElement>) => {
    const state = drag.current
    if (!state || state.pointer !== event.pointerId) return
    state.x = event.clientX
    state.y = event.clientY
    if (!state.active && Math.hypot(state.x - state.startX, state.y - state.startY) < 4) return
    state.active = true
    state.row.setAttribute('data-dragging', '')
    if (!state.frame) state.frame = requestAnimationFrame(updateDrag)
  }
  const pointerEnd = (event: PointerEvent<HTMLDivElement>, cancelled = false) => {
    const state = drag.current
    if (!state || state.pointer !== event.pointerId) return
    cancelAnimationFrame(state.frame)
    if (!cancelled && state.active) {
      state.x = event.clientX
      state.y = event.clientY
      updateDrag()
      cancelAnimationFrame(state.frame)
      if (state.destination !== null && state.destination !== state.source) move(state.source, state.destination, state.version)
    }
    drag.current = null
    state.row.style.removeProperty('transform')
    state.row.removeAttribute('data-dragging')
    if (marker.current) marker.current.hidden = true
  }
  const rowContent = (entry: QueueEntry, index: number) => <div className={windowed ? 'queue-virtual-row' : 'queue-row'} data-queue-row={index} data-queue-entry={entry.index} key={entry.index}
    style={windowed ? { top: offsets[index], height: compact ? rowHeight : undefined } : undefined}>
    {renderRow(entry)}<button type="button" className="queue-drag-handle" data-queue-handle="" aria-label={`拖动排序 ${entry.name}`} title="拖动排序" tabIndex={-1}><GripVertical aria-hidden="true" /></button>
  </div>

  const rememberRow = (target: EventTarget) => {
    if (!(target instanceof Element)) return
    const row = target.closest('[data-queue-row]')
    if (row instanceof HTMLElement && root.current?.contains(row)) setFocusedRow(Number(row.dataset.queueRow))
  }
  const focusNextRow = (event: KeyboardEvent<HTMLDivElement>) => {
    if (event.key !== 'Tab' || event.metaKey || event.ctrlKey || !(event.target instanceof HTMLButtonElement)) return
    const row = event.target.closest('[data-queue-row]')
    if (!(row instanceof HTMLElement)) return
    const next = Number(row.dataset.queueRow) + (event.shiftKey ? -1 : 1)
    if (next < 0 || next >= entries.length) return
    const selector = `[data-queue-row="${next}"] button`
    if (root.current?.querySelector(selector)) return
    event.preventDefault()
    flushSync(() => setFocusedRow(next))
    root.current?.querySelector<HTMLButtonElement>(selector)?.focus()
  }

  return <div ref={root} className={'queue-rows' + (!compact ? ' queue-rows-preview' : '') + (windowed ? ' queue-rows-window' : '')} style={windowed ? { height: offsets[entries.length] - gap } : undefined}
    onFocus={event => rememberRow(event.target)} onPointerDownCapture={event => { rememberRow(event.target); pointerDown(event) }}
    onPointerMove={pointerMove} onPointerUp={event => pointerEnd(event)} onPointerCancel={event => pointerEnd(event, true)}
    onLostPointerCapture={event => pointerEnd(event, true)} onKeyDown={focusNextRow}>
    {windowed ? orderedRows.map(index => rowContent(entries[index], index)) : entries.map(rowContent)}
    <div ref={marker} className="queue-drop-marker" hidden aria-hidden="true" />
  </div>
}
