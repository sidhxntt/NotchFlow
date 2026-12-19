import { StrictMode } from 'react'
import { createRoot, hydrateRoot } from 'react-dom/client'
// Self-hosted variable fonts: bundled with the site, no third-party request.
import '@fontsource-variable/inter-tight/wght.css'
import './index.css'
import App from './App.jsx'

const root = document.getElementById('root')
const app = <StrictMode><App /></StrictMode>

// The production build ships the page pre-rendered (scripts/prerender.mjs), so
// React takes over that HTML; `npm run dev` serves an empty root and renders fresh.
if (root.firstElementChild) hydrateRoot(root, app)
else createRoot(root).render(app)
