import { useEffect, useState, useSyncExternalStore } from 'react'
import Askel from './components/Askel.tsx'

// Absolute, from the site's base path (`/` locally, `/NotchFlow/` on Pages), so
// the links and the pictures hold at any URL the page is opened from.
const baseAsset = (path) => `${import.meta.env.BASE_URL}${path}`
const picture = (name) => baseAsset(`design/websites/askel/${name}.webp`)
const RELEASES = 'https://github.com/sidhxntt/notchflow/releases/latest'

// The release asset carries its version in its name, so the newest DMG is
// looked up once; until then (or if GitHub is unreachable) the button goes to
// the release page.
let dmgLookup
function useLatestDmg() {
  const [href, setHref] = useState(RELEASES)
  useEffect(() => {
    dmgLookup ??= fetch('https://api.github.com/repos/sidhxntt/notchflow/releases/latest')
      .then((r) => (r.ok ? r.json() : null))
      .then((release) => release?.assets?.find((a) => a.name.endsWith('.dmg'))?.browser_download_url ?? RELEASES)
      .catch(() => RELEASES)
    let live = true
    dmgLookup.then((url) => { if (live) setHref(url) })
    return () => { live = false }
  }, [])
  return href
}

// A live media query. The server snapshot is `false`, so the pre-rendered HTML
// and the first client render agree; React re-renders with the real value after.
function useMediaQuery(query) {
  return useSyncExternalStore(
    (onChange) => {
      const list = window.matchMedia(query)
      list.addEventListener('change', onChange)
      return () => list.removeEventListener('change', onChange)
    },
    () => window.matchMedia(query).matches,
    () => false,
  )
}

// Must match licensing.checkoutURL in NotchFlow/Resources/input.json.
const CHECKOUT = 'https://checkout.dodopayments.com/buy/pdt_0NuQTKOVcQFHbRncthOEd'

// The whole page is one component. On a Mac its button downloads the newest
// DMG; on a phone, where there is nothing to install, it sends the link on to
// the Mac instead (the share sheet, or the clipboard). The second button leads
// to How it works.
export default function App() {
  const href = useLatestDmg()
  const narrow = useMediaQuery('(max-width: 640px)')
  const [copied, setCopied] = useState(false)
  const sendLink = async () => {
    const url = window.location.href.split('#')[0]
    try {
      if (navigator.share) await navigator.share({ title: 'NotchFlow for macOS', url })
      else { await navigator.clipboard.writeText(url); setCopied(true) }
    } catch { /* share sheet dismissed */ }
  }
  const sendLabel = copied ? 'Link copied' : 'Send to your Mac'
  return <main>
    <Askel
      flow
      tour={false}
      sound={false}
      logo={baseAsset('icon.png')}
      links={{
        privacy: baseAsset('privacy/'), help: baseAsset('help/'), changelog: baseAsset('changelog/'),
        pricing: baseAsset('pricing/'), terms: baseAsset('terms/'), acceptableUse: baseAsset('acceptable-use/'),
      }}
      hills={picture('hills')}
      front={picture('front')}
      ridge={picture('ridge')}
      skies={[picture('sky-1'), picture('sky-2'), picture('sky-3')]}
      film={baseAsset('launch-film.mp4')}
      poster={baseAsset('launch-film-poster.jpg')}
      cta={narrow ? sendLabel : 'Download for macOS'}
      navCta={narrow ? sendLabel : 'Download'}
      buy={{ label: 'Buy a license, $9.99', nav: 'Buy for $9.99', href: CHECKOUT }}
      onCta={(which) => {
        if (which !== 'start') document.getElementById('how')?.scrollIntoView()
        else if (narrow) sendLink()
        else window.location.assign(href)
      }}
    />
  </main>
}
