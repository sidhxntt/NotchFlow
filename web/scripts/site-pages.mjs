// The site's secondary pages (Privacy, Help, Changelog) are plain HTML files
// that Vite builds next to the landing page. This plugin fills in the parts
// they share or generate, wherever a page says `<!--site:name-->`:
//
//   nav, footer   the same header and footer on every page
//   changelog     the repository's CHANGELOG.md, rendered, so the page can
//                 never fall behind the file the releases are written from
//   faq           the questions in site-content.mjs
//   faq-jsonld    those same questions as FAQPage structured data
import { readFileSync } from 'node:fs'
import { dirname, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { REPO, SITE_URL, faqs, installCommand, requirements } from './site-content.mjs'

const here = dirname(fileURLToPath(import.meta.url))
const CHANGELOG = resolve(here, '../../CHANGELOG.md')

const esc = (s) => s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;')
// Inline Markdown the changelog uses: `code` and [text](url). Escaped first, so
// nothing in the file can become markup of its own.
const inline = (s) => esc(s)
  .replace(/`([^`]+)`/g, '<code>$1</code>')
  .replace(/\[([^\]]+)\]\((https?:[^)\s]+)\)/g, '<a href="$2">$1</a>')

const longDate = (iso) => {
  const d = new Date(`${iso}T00:00:00Z`)
  return Number.isNaN(d.getTime()) ? iso : d.toLocaleDateString('en-GB', { day: 'numeric', month: 'long', year: 'numeric', timeZone: 'UTC' })
}

// Keep a Changelog layout: `## [version] - date`, `### Group`, `- item`.
// Anything before the first release (the title, the intro, the generator note) is skipped.
export function parseChangelog(md) {
  const releases = []
  let release = null
  let group = null
  for (const raw of md.split('\n')) {
    const line = raw.trim()
    let m
    if ((m = line.match(/^## \[?([^\]\s]+)\]?(?:\s+-\s+(.+))?$/))) {
      release = { version: m[1], date: m[2] ?? '', groups: [] }
      releases.push(release)
      group = null
    } else if (release && (m = line.match(/^### (.+)$/))) {
      group = { title: m[1], items: [] }
      release.groups.push(group)
    } else if (release && (m = line.match(/^[-*] (.+)$/))) {
      if (!group) { group = { title: '', items: [] }; release.groups.push(group) }
      group.items.push(m[1])
    } else if (group?.items.length && line && !/^[#>]/.test(line)) {
      // A wrapped line continues the item above it.
      group.items[group.items.length - 1] += ` ${line}`
    }
  }
  return releases
}

export function renderChangelog(md) {
  const releases = parseChangelog(md)
  if (!releases.length) return '<p>No releases are listed yet.</p>'
  return releases.map((r, i) => `
      <article class="release" id="v${esc(r.version.replace(/\./g, '-'))}">
        <header class="release-head">
          <h2>${esc(r.version)}${i === 0 ? ' <span class="chip">Latest</span>' : ''}</h2>
          ${r.date ? `<time datetime="${esc(r.date)}">${esc(longDate(r.date))}</time>` : ''}
        </header>${r.groups.map((g) => `
        <section class="release-group">
          ${g.title ? `<h3>${esc(g.title)}</h3>` : ''}
          <ul>${g.items.map((item) => `
            <li>${inline(item)}</li>`).join('')}
          </ul>
        </section>`).join('')}
      </article>`).join('\n')
}

const pages = [
  ['pricing', 'Pricing'], ['help', 'Help'], ['changelog', 'Changelog'],
  ['terms', 'Terms'], ['acceptable-use', 'Acceptable Use'], ['privacy', 'Privacy'],
]

// Every secondary page sits one folder below the site root, so `../` reaches
// the landing page at any base path (`/` locally, `/NotchFlow/` on Pages).
function nav(current) {
  const link = (slug, label) => `<a href="../${slug}/"${slug === current ? ' aria-current="page"' : ''}>${label}</a>`
  return `<header class="nav">
      <a class="brand" href="../" aria-label="NotchFlow, home"><img src="/icon.png" alt="" /><b>NotchFlow</b></a>
      <nav class="nav-links" aria-label="Main">
        <a href="../#how">How it works</a>
        <a href="../#features">Features</a>
        <a href="../#agents">Agents</a>
        ${link('pricing', 'Pricing')}
        ${link('changelog', 'Changelog')}
        ${link('help', 'Help')}
      </nav>
      <div class="nav-right">
        ${link('privacy', 'Privacy').replace('<a ', '<a class="nav-text" ')}
        <a class="pill pill-o nav-wide" href="${REPO}" target="_blank" rel="noreferrer">GitHub</a>
        <a class="pill pill-w nav-wide" href="${REPO}/releases/latest">Download</a>
        <a class="pill pill-w nav-narrow" href="../">Back to NotchFlow</a>
      </div>
    </header>`
}

function footer(current) {
  return `<footer class="foot">
      <a class="brand" href="../"><img src="/icon.png" alt="" /><b>NotchFlow</b></a>
      <span>&copy; 2026 NotchFlow. A signed, notarized direct download for macOS.</span>
      <nav class="foot-links" aria-label="Footer">
        ${pages.map(([slug, label]) => `<a href="../${slug}/"${slug === current ? ' aria-current="page"' : ''}>${label}</a>`).join('\n        ')}
        <a href="${REPO}" target="_blank" rel="noreferrer">GitHub</a>
      </nav>
    </footer>`
}

const faqHtml = () => faqs.map(([q, a], i) => `
        <details class="faq"${i === 0 ? ' open' : ''}>
          <summary>${esc(q)}</summary>
          <p>${esc(a)}</p>
        </details>`).join('')

const faqJsonLd = () => {
  const data = {
    '@context': 'https://schema.org',
    '@type': 'FAQPage',
    '@id': `${SITE_URL}help/#faq`,
    mainEntity: faqs.map(([question, answer]) => ({
      '@type': 'Question',
      name: question,
      acceptedAnswer: { '@type': 'Answer', text: answer },
    })),
  }
  // `<` is escaped so no answer text can ever close the script element early.
  return `<script type="application/ld+json">${JSON.stringify(data).replace(/</g, '\\u003c')}</script>`
}

const parts = {
  nav,
  footer,
  changelog: () => renderChangelog(readFileSync(CHANGELOG, 'utf8')),
  faq: faqHtml,
  'faq-jsonld': faqJsonLd,
  'install-command': () => esc(installCommand),
  requirements: () => requirements.map((r) => `<li>${esc(r)}</li>`).join(''),
  repo: () => REPO,
}

export function sitePages() {
  return {
    name: 'site-pages',
    transformIndexHtml: {
      order: 'pre',
      handler(html, ctx) {
        if (!html.includes('<!--site:')) return html
        const current = pages.find(([slug]) => ctx.path.includes(`/${slug}/`))?.[0] ?? ''
        return html.replace(/<!--site:([a-z-]+)-->/g, (whole, key) => {
          if (!parts[key]) throw new Error(`site-pages: unknown part "${key}" in ${ctx.path}`)
          return parts[key](current)
        })
      },
    },
  }
}
