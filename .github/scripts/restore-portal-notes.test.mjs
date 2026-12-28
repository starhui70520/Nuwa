import test from 'node:test'
import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { mkdtempSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { getNotes, restoreNotes } from './restore-portal-notes.mjs'

const tag = 'v0.6.0'
const text = '更新图片选择\n\n保留草稿'
const subject = 'Track mobile regression'
const origin = 'https://portal.invalid'
const fileName = 'Nuwa-v0.6.0.apk'
const sha256 = 'a'.repeat(64)
const fileSize = 1234
const release = { tagName: tag, isDraft: false, isPrerelease: false,
  assets: [{ name: fileName, digest: 'sha256:' + sha256, size: fileSize, state: 'uploaded' }] }

function fixture(t) {
  const dir = mkdtempSync(join(tmpdir(), 'nuwa-portal-test-'))
  t.after(() => rmSync(dir, { recursive: true, force: true }))
  const git = (...args) => execFileSync('git', ['-c', 'user.email=ci@example.invalid', '-c', 'user.name=CI',
    '-c', 'commit.gpgsign=false', '-c', 'tag.gpgsign=false', ...args], { cwd: dir, stdio: 'pipe' })
  git('init')
  git('commit', '--allow-empty', '-m', subject)
  git('tag', '-a', tag, '-m', 'Nuwa 0.6.0', '-m', text)
  git('tag', 'v0.5.2')
  const listing = { id: 'a60fffb0-3f80-418d-9166-fe51f9fae224', platform: 'android', version: '0.6.0',
    versionCode: 60000, published: true, isLatest: true, changelog: subject, fileName, fileSize, sha256 }
  const calls = []
  const request = async (url, options) => {
    assert.equal(options.redirect, 'error')
    calls.push(options.method ?? 'GET')
    if (!options.method) {
      assert.equal(url, origin + '/api/releases')
      assert(!options.headers.Authorization)
      return Response.json({ latest: { android: listing } })
    }
    assert.equal(url, origin + '/api/admin/releases/' + listing.id)
    assert.equal(options.method, 'PATCH')
    assert.equal(options.headers.Authorization, 'Bearer fixture')
    assert.deepEqual(JSON.parse(options.body), { changelog: text })
    listing.changelog = text
    return Response.json({ release: listing })
  }
  return { listing, calls, options: { tag, release, origin, token: 'fixture', request, dir } }
}

test('only a tag annotation can replace the checkout commit subject, without a second upload', async t => {
  const { listing, calls, options } = fixture(t)
  assert.deepEqual(getNotes(tag, options.dir), { name: '0.6.0', code: 60000, subject, notes: text })
  assert.equal(await restoreNotes(options), true)
  assert.equal(listing.changelog, text)
  assert.deepEqual(calls, ['GET', 'PATCH', 'GET'])
  assert.equal(await restoreNotes(options), false)
  assert.deepEqual(calls, ['GET', 'PATCH', 'GET', 'GET'])
})

test('never change individual edits or the wrong APK', async t => {
  const { listing, calls, options } = fixture(t)
  const clean = { ...listing }
  for (const patch of [{ sha256: 'b'.repeat(64) }, { fileSize: 123 }, { versionCode: 50002 },
    { isLatest: false }, { published: false }, { id: '../another' }, { changelog: 'Maintainer notes' }]) {
    Object.assign(listing, clean, patch)
    await assert.rejects(restoreNotes(options))
  }
  assert(calls.every(c => c === 'GET'))
})

test('rejecting insecure destinations, lightweight tags or unreleased assets makes no HTTP calls', async t => {
  const { calls, options } = fixture(t)
  assert.throws(() => getNotes('v0.5.2', options.dir))
  for (const patch of [{ tag: '../v0.6.0' }, { origin: 'http://portal.invalid' }, { token: '' },
    { release: { ...release, isDraft: true } }, { release: { ...release, assets: [] } },
    { release: { ...release, assets: [...release.assets, ...release.assets] } }]) {
    await assert.rejects(restoreNotes({ ...options, ...patch }))
  }
  assert.deepEqual(calls, [])
})
