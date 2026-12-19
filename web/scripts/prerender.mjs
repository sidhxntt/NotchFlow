// After `vite build` (the browser bundle) and `vite build --ssr` (a Node copy of
// the app), this writes the rendered page into dist/index.html, so the shipped
// HTML is complete without JavaScript.
import { readdir, readFile, rm, writeFile } from 'node:fs/promises'
import { resolve } from 'node:path'
import { pathToFileURL } from 'node:url'

const dist = resolve('dist')
const ssrDir = resolve('dist-ssr')
const { render } = await import(pathToFileURL(resolve(ssrDir, 'entry-server.js')).href)

const page = resolve(dist, 'index.html')
let html = await readFile(page, 'utf8')

const marker = '<div id="root"></div>'
if (!html.includes(marker)) throw new Error('prerender: <div id="root"></div> not found in dist/index.html')
// A function, so `$` sequences in the rendered page are never read as replacement patterns.
html = html.replace(marker, () => `<div id="root">${render()}</div>`)

// Preload the headline's font (Inter Tight, Latin) so the largest text on the first
// screen doesn't wait for the stylesheet to discover it.
const fonts = (await readdir(resolve(dist, 'assets'))).filter((f) => /^inter-tight-latin-wght-normal-.*\.woff2$/.test(f))
// Same base path Vite gave the bundle (`/` locally, `/NotchFlow/` on Pages).
const base = html.match(/src="([^"]*)assets\/[^"]+\.js"/)?.[1] ?? './'
const preload = fonts.map((f) => `<link rel="preload" href="${base}assets/${f}" as="font" type="font/woff2" crossorigin />`).join('\n    ')
if (preload) html = html.replace('<meta name="viewport"', `${preload}\n    <meta name="viewport"`)

await writeFile(page, html)
await rm(ssrDir, { recursive: true, force: true })
console.log(`prerender: wrote ${page} (${Math.round(html.length / 1024)} KB)`)
