/** Restore the current Android listing from its annotated tag without uploading another APK. */
import { execFileSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { pathToFileURL } from 'node:url'
import { parseVersion } from './resolve-release-version.mjs'

function requireMatch(condition) {
  if (!condition) throw new Error('Release identity or changelog did not match.')
}

export function getNotes(tag, dir = '.') {
  requireMatch(/^v[0-9]+\.[0-9]+\.[0-9]+$/.test(tag))
  const { name, code } = parseVersion(tag.slice(1))
  const ref = 'refs/tags/' + tag
  const git = (...args) => execFileSync('git', args, {
    cwd: dir, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'],
    env: { PATH: process.env.PATH, SystemRoot: process.env.SystemRoot },
  }).trim()
  requireMatch(git('cat-file', '-t', ref) === 'tag')
  git('merge-base', '--is-ancestor', ref + '^{commit}', 'HEAD')
  const notes = git('for-each-ref', '--format=%(contents:body)', ref)
  const subject = git('show', '-s', '--format=%s', ref + '^{commit}')
  requireMatch(notes && notes.length <= 4000 && subject && !notes.includes('-----BEGIN PGP SIGNATURE-----'))
  return { name, code, notes, subject }
}

export async function restoreNotes({ tag, release, origin, token, request = fetch, dir }) {
  const url = new URL(origin)
  requireMatch(url.protocol === 'https:' && !url.username && !url.password && !url.search && !url.hash)
  requireMatch(token?.trim() && release.tagName === tag && !release.isDraft && !release.isPrerelease)
  const { name, code, notes, subject } = getNotes(tag, dir)
  const file = 'Nuwa-' + tag + '.apk'
  const assets = release.assets.filter(item => item.name === file)
  requireMatch(assets.length === 1 && assets[0].state === 'uploaded' && /^sha256:[a-f0-9]{64}$/.test(assets[0].digest))
  const asset = assets[0]
  const api = url.href.replace(/\/+$/, '') + '/api'
  const send = async (path, options) => {
    const result = await request(api + path, {
      ...options, redirect: 'error', signal: AbortSignal.timeout(30000),
    })
    requireMatch(result.ok)
    return result.json()
  }
  const check = item => {
    requireMatch(item?.platform === 'android' && item.version === name && item.versionCode === code)
    requireMatch(item.fileName === file && item.fileSize === asset.size && 'sha256:' + item.sha256 === asset.digest)
    requireMatch(item.published === true && item.isLatest === true && /^[a-f0-9-]{36}$/.test(item.id))
    return item
  }
  const latest = async () => check((await send('/releases', { headers: { 'Cache-Control': 'no-cache' } })).latest.android)
  const current = await latest()
  if (current.changelog === notes) return false
  // Never replace notes that a maintainer has edited in the Portal.
  requireMatch(current.changelog === subject)
  const { release: saved } = await send('/admin/releases/' + current.id, {
    method: 'PATCH',
    headers: { Authorization: 'Bearer ' + token, 'Content-Type': 'application/json' },
    body: JSON.stringify({ changelog: notes }),
  })
  requireMatch(check(saved).id === current.id && saved.changelog === notes)
  const visible = await latest()
  requireMatch(visible.id === current.id && visible.changelog === notes)
  return true
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try {
    requireMatch(process.env.GITHUB_EVENT_NAME === 'workflow_dispatch' && process.env.GITHUB_REF === 'refs/heads/main')
    const changed = await restoreNotes({
      tag: process.env.NOTES_TAG,
      release: JSON.parse(readFileSync(process.argv[2], 'utf8')),
      origin: process.env.NUWA_PORTAL_URL,
      token: process.env.NUWA_PORTAL_TOKEN,
    })
    console.log(changed ? 'Portal changelog restored and verified.' : 'Portal changelog already matches.')
  } catch {
    console.error('::error::Cannot restore the Portal changelog. Check the annotated tag, current listing and APK digest.')
    process.exitCode = 1
  }
}
