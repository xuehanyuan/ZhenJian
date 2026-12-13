type Cue = {start: number; end: number; text: string; latestEnd: number}
const timing = /^(\d+):([0-5]\d):([0-5]\d)[,.](\d{3})\s*-->\s*(\d+):([0-5]\d):([0-5]\d)[,.](\d{3})(?:\s+.*)?$/

export function parseSubtitles(source: string): Cue[] {
  const cues = source.replace(/^\uFEFF/, '').replace(/\r\n?/g, '\n').trim().split(/\n(?:[ \t]*\n)+/).flatMap(block => {
    const lines = block.split('\n')
    if (/^\d+$/.test(lines[0].trim())) lines.shift()
    const times = timing.exec(lines.shift()?.trim() ?? '')
    if (!times) return []
    const seconds = (i: number) => Number(times[i]) * 3600 + Number(times[i + 1]) * 60 +
      Number(times[i + 2]) + Number(times[i + 3]) / 1000
    const start = seconds(1), end = seconds(5)
    const text = lines.join('\n').replace(/<\/?(?:b|i|u|font)(?:\s[^>]*)?>/gi, '').trim()
    return Number.isFinite(end) && end > start && text ? [{start, end, text, latestEnd: end}] : []
  }).sort((a, b) => a.start - b.start)
  for (let i = 1; i < cues.length; i++) cues[i].latestEnd = Math.max(cues[i - 1].latestEnd, cues[i].end)
  return cues
}

export function subtitleText(cues: ReturnType<typeof parseSubtitles>, elapsed: number, delay: number): string {
  const time = elapsed - delay
  let low = 0, high = cues.length
  while (low < high) {
    const middle = (low + high) >>> 1
    if (cues[middle].start <= time) low = middle + 1
    else high = middle
  }
  const active: string[] = []
  for (let i = low - 1; i >= 0 && cues[i].latestEnd > time; i--) {
    if (cues[i].end > time) active.push(cues[i].text)
  }
  return active.reverse().join('\n')
}
