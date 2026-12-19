// Build-time only: renders the page to HTML so crawlers, link previews and the
// first paint get the real content instead of an empty <div id="root">.
import { createElement } from 'react'
import { renderToString } from 'react-dom/server'
import App from './App.jsx'

export function render() {
  return renderToString(createElement(App))
}
