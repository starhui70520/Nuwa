// Run from brand/ with Node.js and sharp (npm install --no-save --package-lock=false sharp@0.34.5).
// The applications consume the checked-in assets and do not depend on this exporter.
const fs = require('node:fs')
const path = require('node:path')
const sharp = require('sharp')

const source = fs.readFileSync(path.join(__dirname, 'nuwa.svg'), 'utf8')
const background = source.match(/<rect id="background"[^>]*fill="(#[\da-f]+)"\/>/i)
const profile = source.match(/<path id="profile"[^>]* d="([^"]+)"/)[1].trim()
const [x, y, side] = source.match(/viewBox="([^"]+)"/)[1].split(' ').map(Number)
const app = path.resolve(__dirname, '../android-native/app/src/main')
const outline = profile.replace(/\s+/g, ' ')
const android = ['android-native', 'chat-demo/android']
const ios = 'ios/Nuwa/Assets.xcassets'
const capacitor = 'chat-demo/ios/App/App/Assets.xcassets'
const harmony = 'harmony/entry/src/main/resources/base/media'

function save(data, ...targets) {
  for (const target of targets) {
    const file = path.join(__dirname, '..', target)
    fs.mkdirSync(path.dirname(file), { recursive: true })
    fs.writeFileSync(file, data)
  }
}

function updateWelcome() {
  // The chat greeting and About page use Compose's PathParser to render the same outline.
  const file = path.join(app, 'java/com/rankchord/nuwa/nativeapp/ui/screens/NuwaWelcomeProfile.kt')
  const previous = fs.readFileSync(file, 'utf8')
  const start = previous.indexOf('private const val ProfileOutline =')
  const end = previous.indexOf('private val profileShape =', start)
  if (start < 0 || end < 0) throw Error('Cannot locate the Nuwa welcome profile')
  const lines = []
  for (const part of outline.split(/ (?=M)/)) {
    let line = ''
    for (const word of part.split(' ')) {
      if (line && line.length + word.length > 99) {
        lines.push(line)
        line = ''
      }
      line += (line ? ' ' : '') + word
    }
    if (line) lines.push(line)
  }
  const eol = previous.includes('\r\n') ? '\r\n' : '\n'
  const code = 'private const val ProfileOutline =' + eol + '    "' + lines.join(' " +' + eol + '    "') + '"' + eol + eol
  const next = previous.slice(0, start) + code + previous.slice(end)
  if (previous !== next) fs.writeFileSync(file, next)
}

// Render the white foreground separately so adaptive masks can move it over the blue layer.
function render(foreground = false, scale = 1) {
  const inset = side * (1 / scale - 1) / 2
  const svg = source.replace(background[0], foreground ? '' : background[0])
    .replace(/viewBox="[^"]+"/, `viewBox="${x-inset} ${y-inset} ${side+2*inset} ${side+2*inset}"`)
  return sharp(Buffer.from(svg), { density: 144 }).png().toBuffer()
}

async function exportIcons() {
  const full = await render()
  const layer = await render(true, 66 / 108)
  const round = await sharp(await render(true, 0.92)).flatten({ background: background[1] }).png().toBuffer()
  const png = size => sharp(full).resize(size).removeAlpha().png().toBuffer()
  const masked = async (size, radius) => {
    const mask = Buffer.from(`<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024"><rect width="1024" height="1024" rx="${1024*radius}"/></svg>`)
    const tile = await sharp(radius === 0.5 ? round : full).resize(1024)
      .composite([{ input: mask, blend: 'dest-in' }]).png().toBuffer()
    return sharp(tile).resize(size).png().toBuffer()
  }
  save(await png(1024), 'android-native/app/src/main/res/drawable-nodpi/nuwa_logo.png',
    `${ios}/AppIcon.appiconset/AppIcon-1024.png`, `${ios}/NuwaLogo.imageset/logo.png`,
    `${capacitor}/AppIcon.appiconset/AppIcon-512@2x.png`, `${harmony}/native_welcome_logo.png`,
    'chat-demo/src/assets/logo.png', 'portal/public/logo.png')
  save(await png(192), 'harmony/AppScope/resources/base/media/app_icon.png', `${harmony}/icon.png`)
  save(await masked(240, 0.225), `${ios}/LaunchLogo.imageset/LaunchLogo.png`)

  const blue = `<svg xmlns="http://www.w3.org/2000/svg" viewBox="-40 -36 1328 1328" width="512" height="512">
  <title>Nuwa</title>
  <defs>
    <linearGradient id="nuwa-blue" gradientUnits="userSpaceOnUse" x1="160" y1="140" x2="800" y2="1090">
      <stop offset="0" stop-color="#85CEFF"/>
      <stop offset="0.55" stop-color="#51A6F8"/>
      <stop offset="1" stop-color="#438AF1"/>
    </linearGradient>
  </defs>
  <path fill-rule="evenodd" fill="url(#nuwa-blue)" d="${outline}"/>
</svg>`
  save(await sharp(Buffer.from(blue)).png().toBuffer(), 'android-native/app/src/main/res/drawable-nodpi/nuwa_launch_blue.png')
  updateWelcome()

  const saveAndroid = (file, data) => save(data, ...android.map(root => `${root}/app/src/main/res/${file}`))
  saveAndroid('values/ic_launcher_background.xml', `<?xml version="1.0" encoding="utf-8"?>
<resources>
    <color name="ic_launcher_background">${background[1]}</color>
</resources>
`)
  saveAndroid('drawable/ic_stat_nuwa.xml', `<?xml version="1.0" encoding="utf-8"?>
<vector xmlns:android="http://schemas.android.com/apk/res/android"
    android:width="24dp" android:height="24dp"
    android:viewportWidth="${side}" android:viewportHeight="${side}">
    <group android:translateX="${-x}" android:translateY="${-y}">
        <path android:fillColor="#FFFFFF" android:fillType="evenOdd"
            android:pathData="${profile.replace(/\s+/g, ' ')}" />
    </group>
</vector>
`)
  const splash = async (width, height, size) => sharp({
    create: { width, height, channels: 3, background: 'white' },
  }).composite([{ input: await masked(size, 0.225) }]).removeAlpha().png().toBuffer()
  const densities = [
    ['mdpi', 1, 480, 320], ['hdpi', 1.5, 800, 480], ['xhdpi', 2, 1280, 720],
    ['xxhdpi', 3, 1600, 960], ['xxxhdpi', 4, 1920, 1280],
  ]
  for (const [bucket, ratio, width, height] of densities) {
    const dir = `mipmap-${bucket}`
    saveAndroid(`${dir}/ic_launcher.png`, await png(48 * ratio))
    saveAndroid(`${dir}/ic_launcher_round.png`, await masked(48 * ratio, 0.5))
    saveAndroid(`${dir}/ic_launcher_foreground.png`, await sharp(layer).resize(108 * ratio).png().toBuffer())
    const res = 'chat-demo/android/app/src/main/res'
    const landscape = await splash(width, height, 80 * ratio)
    save(landscape, `${res}/drawable-land-${bucket}/splash.png`)
    if (ratio === 1) save(landscape, `${res}/drawable/splash.png`)
    save(await splash(height, width, 80 * ratio), `${res}/drawable-port-${bucket}/splash.png`)
  }
  save(await splash(2732, 2732, 300), ...['', '-1', '-2'].map(suffix =>
    `${capacitor}/Splash.imageset/splash-2732x2732${suffix}.png`))

  // Windows ICO with independent PNG frames for the title bar, taskbar and Explorer.
  const sizes = [16, 24, 32, 48, 64, 128, 256]
  const frames = await Promise.all(sizes.map(size => masked(size, 0.225)))
  const index = Buffer.alloc(6 + sizes.length * 16)
  index.writeUInt16LE(1, 2)
  index.writeUInt16LE(sizes.length, 4)
  let offset = index.length
  frames.forEach((frame, i) => {
    const entry = 6 + i * 16
    index[entry] = index[entry + 1] = sizes[i] % 256
    index.writeUInt16LE(1, entry + 4)
    index.writeUInt16LE(32, entry + 6)
    index.writeUInt32LE(frame.length, entry + 8)
    index.writeUInt32LE(offset, entry + 12)
    offset += frame.length
  })
  save(Buffer.concat([index, ...frames]), 'desktop-qt/resources/nuwa.ico')
}

exportIcons().catch(error => { console.error(error); process.exitCode = 1 })
