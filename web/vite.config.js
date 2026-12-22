import { resolve } from 'node:path'
import react from '@vitejs/plugin-react'
import { defineConfig } from 'vite'
import { sitePages } from './scripts/site-pages.mjs'

// The reading pages beside the landing page. Each is `<name>/index.html`, built
// by Vite like the landing page, so they share its fonts and base path.
const pages = ['privacy', 'help', 'changelog', 'pricing', 'terms', 'acceptable-use']

// https://vite.dev/config/
// GitHub Pages serves `<name>/index.html` at `/<name>/`. Vite's dev and preview
// servers answer `/<name>` (no slash) with the landing page instead, and the
// pages' relative links (`../`, `../help/`) would then resolve one level too
// high. Send those URLs to the one real address, as Pages does.
function pageRoutes() {
  const route = (req, res, next) => {
    const [path, query = ''] = (req.url ?? '').split('?')
    const page = pages.find((name) => path === `/${name}` || path.startsWith(`/${name}/`))
    // `/privacy`, and any stacked `/privacy/privacy/…` left behind by an old
    // relative link, go to the page itself; its own files pass through.
    const stacked = page && path !== `/${page}/` && path !== `/${page}/index.html` && !/\.[a-z0-9]+$/i.test(path)
    if (page && (path === `/${page}` || stacked)) {
      res.statusCode = 302
      res.setHeader('Location', `/${page}/` + (query ? `?${query}` : ''))
      res.end()
      return
    }
    next()
  }
  return {
    name: 'page-routes',
    configureServer(server) { server.middlewares.use(route) },
    configurePreviewServer(server) { server.middlewares.use(route) },
  }
}

export default defineConfig({
  plugins: [react(), sitePages(), pageRoutes()],
  // Project Pages is served at /NotchFlow/, while local Vite development
  // remains available at the root URL used by `npm run dev`.
  base: process.env.GITHUB_ACTIONS ? '/NotchFlow/' : '/',
  build: {
    rollupOptions: {
      input: {
        main: resolve(import.meta.dirname, 'index.html'),
        ...Object.fromEntries(pages.map((name) => [name, resolve(import.meta.dirname, name, 'index.html')])),
      },
    },
  },
})
