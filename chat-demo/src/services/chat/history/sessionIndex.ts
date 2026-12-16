import { fail } from './errors.js'
import type { SessionIndexEntry } from './format.js'
import { readSessionIndexEntry } from './schema.js'
import type { ArchiveEntry } from './zipReader.js'

/**
 * Bound index decoding to the current object and UTF-8 chunk. Split only at top-level
 * object boundaries. JSON.parse validates each item, including escaped strings,
 * and the outer state machine enforces array delimiters and a single document.
 */
export const visitIndex = async (entry: ArchiveEntry, visit: (row: SessionIndexEntry) => void) => {
  const decoder = new TextDecoder('utf-8', { fatal: true })
  const invalid = () => fail('backupInvalidJson')
  let state: 'start' | 'first' | 'object' | 'comma' | 'end' = 'start'
  let depth = 0
  let quoted = false
  let escaped = false
  let prefix = ''
  const scan = (chunk: string) => {
    let from = 0
    for (let i = 0; i < chunk.length; i++) {
      const c = chunk[i]
      if (depth) {
        if (quoted) {
          if (escaped) {
            escaped = false
          } else if (c === '\\') {
            escaped = true
          } else if (c === '"') {
            quoted = false
          }
        } else if (c === '"') {
          quoted = true
        } else if (c === '{') {
          depth++
        } else if (c === '}' && --depth === 0) {
          let parsed: unknown
          try {
            parsed = JSON.parse(prefix + chunk.slice(from, i + 1))
          } catch {
            return invalid()
          }
          prefix = ''
          visit(readSessionIndexEntry(parsed))
          state = 'comma'
        }
        continue
      }
      if (c === ' ' || c === '\t' || c === '\r' || c === '\n') {
        continue
      }
      if (state === 'start' && c === '[') {
        state = 'first'
      } else if ((state === 'first' || state === 'comma') && c === ']') {
        state = 'end'
      } else if (state === 'comma' && c === ',') {
        state = 'object'
      } else if ((state === 'first' || state === 'object') && c === '{') {
        from = i
        depth = 1
      } else {
        return invalid()
      }
    }
    if (depth) {
      prefix += chunk.slice(from)
    }
  }

  for await (const chunk of entry.stream) {
    scan(decoder.decode(chunk, { stream: true }))
  }
  scan(decoder.decode())
  // TS cannot narrow a primitive mutated inside scan.
  const complete = () => state === 'end' && depth === 0
  if (!complete()) {
    invalid()
  }
}
