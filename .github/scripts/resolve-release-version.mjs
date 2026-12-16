import { appendFileSync, readFileSync } from 'node:fs'
import { pathToFileURL } from 'node:url'

// Android, HarmonyOS and iOS all use the repository's numeric X.Y.Z tags.
// Bound each field to the existing decimal versionCode layout. No unchecked
// ref, input or package metadata is ever appended to an Actions output file.
export function parseVersion(value) {
  if (typeof value !== 'string' || !/^(0|[1-9]\d{0,3})\.(0|[1-9]\d?)\.(0|[1-9]\d{0,3})$/.test(value)) {
    throw new Error('Expected a numeric X.Y.Z release version.')
  }
  const [major, minor, patch] = value.split('.').map(Number)
  const code = major * 1_000_000 + minor * 10_000 + patch
  if (code < 1 || code > 2_100_000_000) throw new Error('Release versionCode is out of range.')
  return { name: value, code }
}

export function resolveReleaseVersion({ ref, packageVersion, build, releaseTag = '' }) {
  const tagged = ref.startsWith('refs/tags/')
  if (tagged && !ref.startsWith('refs/tags/v')) throw new Error('Expected a vX.Y.Z tag.')
  const { name, code } = parseVersion(tagged ? ref.slice('refs/tags/v'.length) : packageVersion)
  if (!/^[1-9]\d{0,17}$/.test(build)) throw new Error('Invalid Actions run number.')
  const tag = 'v' + name
  if (releaseTag && releaseTag !== tag) throw new Error('Select a ref matching the requested release tag.')
  return { name, code, build, tag }
}

export function writeVersion(env) {
  if (!env.GITHUB_OUTPUT) throw new Error('Missing Actions output file.')
  const result = resolveReleaseVersion({
    ref: env.GITHUB_REF || '',
    packageVersion: JSON.parse(readFileSync('chat-demo/package.json', 'utf8')).version,
    build: env.GITHUB_RUN_NUMBER,
    releaseTag: env.NUWA_RELEASE_TAG || '',
  })
  appendFileSync(env.GITHUB_OUTPUT, Object.entries(result).map(([key, value]) => key + '=' + value + '\n').join(''))
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) writeVersion(process.env)
