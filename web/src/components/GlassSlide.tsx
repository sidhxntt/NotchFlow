"use client";
// Construct Design · glass-slide. Its motion is tuned by hand: leave the physics. https://www.tobiadonadon.com/projects/construct/design?block=glass-slide

/**
 * GLASS SLIDE
 *
 * A small card of glass that says one thing at a time. On the left a
 * black tile with a white mark; on the right a number, one short line, a
 * thin line that fills while the slide is on, and two round keys. When the
 * line is full the next slide comes: the mark leaves smaller and turned as
 * the next one lands, the words roll up, the number changes. Point at the
 * card and it waits for you. The keys, the arrow keys or a swipe move it.
 *
 * Use it in the corner of a hero for three beliefs, three features or three
 * quotes, where a carousel would be too much.
 *
 * One file, React only. Paste it anywhere in a React 18+ project.
 *
 * In this project the glass is light (pale sky, dark ink) to match the site, it takes the page's font, and
 * the tile can show a short figure in place of a drawn mark.
 *
 *   <GlassSlide />
 *   <GlassSlide slides={["Fast to learn.", "Hard to break.", "Yours to keep."]} interval={4000} onChange={(i) => track(i)} />
 *
 * Props
 *   slides    the lines, one a slide (the tile's mark changes with them)   three
 *   marks     short text for the tile, one a slide, in place of the
 *             drawn marks (a figure, a letter)                    none
 *   tone      the tint of the glass                               "#e3e9ee"
 *   interval  ms a slide stays                                    3400
 *   autoplay  moves on by itself (it waits under the pointer)     true
 *   sound     a tick when you change the slide                    true
 *   onChange  called with the index of the slide on show
 *
 * Keyboard: Tab to a key; Arrow Left and Right change the slide from anywhere in the card.
 * Reduced motion: the slides swap without travelling, the line shows the place instead of the time, nothing moves by itself.
 */

import { useCallback, useEffect, useRef, useState, type CSSProperties, type KeyboardEvent as RKeyboardEvent, type PointerEvent as RPointerEvent } from "react";

type Props = {
  slides?: string[];
  marks?: string[];
  tone?: string;
  interval?: number;
  autoplay?: boolean;
  sound?: boolean;
  onChange?: (index: number) => void;
};

const SLIDES = ["Built to be used.", "Cut until it is clear.", "Made to be kept."];
/* three drawn marks; a slide takes the one at its index, round and round */
const MARKS = [
  <path key="0" fillRule="evenodd" d="M12 1.5a10.5 10.5 0 1 0 0 21 10.5 10.5 0 0 0 0-21ZM5 8.9h14a1.9 1.9 0 0 1 0 3.8h-3.7l-1.3 1.7h-4l-1.3-1.7H5a1.9 1.9 0 0 1 0-3.8Z" />,
  <path key="1" d="M3 21V11.5L11.5 3H21v6h-7l-5 5v7H3Zm15.5 0a3 3 0 1 1 0-6 3 3 0 0 1 0 6Z" />,
  <path key="2" fillRule="evenodd" d="M3 21.5V11a9 9 0 0 1 18 0v10.5H3Zm6 0h6V11.5a3 3 0 0 0-6 0v10Z" />,
];

function Stack({ items, at }: { items: string[]; at: number }) {
  const n = Math.max(1, items.length);
  const out = (at - 1 + n) % n;
  return (
    <span className="gsl-stack">
      {items.map((s, i) => (
        <span key={i} className={i === at ? "gsl-on" : i === out && n > 1 ? "gsl-out" : "gsl-wait"} aria-hidden={i !== at}>
          {s}
        </span>
      ))}
    </span>
  );
}

export default function GlassSlide({ slides = SLIDES, marks, tone = "#e3e9ee", interval = 3400, autoplay = true, sound = true, onChange }: Props) {
  const root = useRef<HTMLDivElement>(null);
  const n = Math.max(1, slides.length);
  const [turn, setTurn] = useState(0);
  const [auto, setAuto] = useState(false);
  const at = ((turn % n) + n) % n;
  const live = useRef({ sound, onChange });
  live.current = { sound, onChange };
  const swipe = useRef<number | null>(null);
  const fig = (i: number) => (marks && marks.length ? marks[i % marks.length] : "");

  const audio = useRef<AudioContext | null>(null);
  const tick = useCallback(() => {
    if (!live.current.sound) return;
    try {
      if (document.documentElement.dataset.cdMute === "1") return;
      const ua = (navigator as Navigator & { userActivation?: { hasBeenActive: boolean } }).userActivation;
      if (ua && !ua.hasBeenActive) return;
      const AC = window.AudioContext ?? (window as unknown as { webkitAudioContext?: typeof AudioContext }).webkitAudioContext;
      if (!AC) return;
      const ctx = (audio.current ??= new AC());
      if (ctx.state === "suspended") void ctx.resume();
      const o = ctx.createOscillator(), g = ctx.createGain(), t = ctx.currentTime;
      o.type = "triangle"; o.frequency.setValueAtTime(1700, t); o.frequency.exponentialRampToValueAtTime(900, t + 0.04);
      g.gain.setValueAtTime(0.0001, t); g.gain.exponentialRampToValueAtTime(0.045, t + 0.004); g.gain.exponentialRampToValueAtTime(0.0001, t + 0.045);
      o.connect(g); g.connect(ctx.destination); o.start(t); o.stop(t + 0.055);
    } catch {
      /* sound is a nicety; never let it break the block */
    }
  }, []);
  useEffect(() => () => { void audio.current?.close(); }, []);

  useEffect(() => { live.current.onChange?.(at); }, [at]);

  /* it moves on by itself only where motion is welcome and while it is on screen (the line is the clock: when its
     animation ends, the next slide comes; under the pointer the animation is paused, so the card waits) */
  useEffect(() => {
    const el = root.current;
    if (!autoplay || !el || n < 2) { setAuto(false); return; }
    const reduced = window.matchMedia("(prefers-reduced-motion: reduce)");
    let seen = true;
    const sync = () => setAuto(seen && !reduced.matches);
    const io = new IntersectionObserver(([e]) => { seen = e.isIntersecting; sync(); });
    io.observe(el);
    reduced.addEventListener?.("change", sync);
    sync();
    return () => { io.disconnect(); reduced.removeEventListener?.("change", sync); };
  }, [autoplay, n]);

  const go = (d: number) => { setTurn((v) => v + d); tick(); };
  const onKey = (e: RKeyboardEvent) => {
    if (e.key === "ArrowRight") { e.preventDefault(); go(1); }
    if (e.key === "ArrowLeft") { e.preventDefault(); go(-1); }
  };
  const down = (e: RPointerEvent) => { if (e.pointerType !== "mouse") swipe.current = e.clientX; };
  const up = (e: RPointerEvent) => {
    if (swipe.current === null) return;
    const dx = e.clientX - swipe.current;
    swipe.current = null;
    if (Math.abs(dx) > 36) go(dx < 0 ? 1 : -1);
  };

  return (
    <div
      ref={root}
      className={`gsl-root${auto ? " gsl-auto" : ""}`}
      style={{ "--gsl-tone": tone, "--gsl-ms": `${Math.max(1200, interval)}ms`, "--gsl-p": ((at + 1) / n).toFixed(3) } as CSSProperties}
      role="group"
      aria-roledescription="carousel"
      aria-label={`Slide ${at + 1} of ${n}: ${fig(at) ? `${fig(at)} ` : ""}${slides[at] ?? ""}`}
      onKeyDown={onKey}
      onPointerDown={down}
      onPointerUp={up}
      onPointerCancel={() => { swipe.current = null; }}
    >
      <style>{css}</style>
      <span className="gsl-tile" aria-hidden="true">
        {slides.map((_, i) => {
          const state = i === at ? "gsl-on" : i === (at - 1 + n) % n && n > 1 ? "gsl-out" : "gsl-wait";
          return fig(i) ? (
            <b key={i} className={`gsl-fig ${state}`}>{fig(i)}</b>
          ) : (
            <svg key={i} viewBox="0 0 24 24" fill="currentColor" className={state}>{MARKS[i % MARKS.length]}</svg>
          );
        })}
      </span>
      <div className="gsl-text">
        <span className="gsl-n" aria-hidden="true"><Stack items={slides.map((_, i) => String(i + 1).padStart(2, "0"))} at={at} /></span>
        <p className="gsl-h" aria-live="polite">{fig(at) ? <span className="gsl-sr">{fig(at)} </span> : null}<Stack items={slides} at={at} /></p>
        <div className="gsl-foot">
          <span className="gsl-bar" aria-hidden="true"><i key={turn} onAnimationEnd={() => setTurn((v) => v + 1)} /></span>
          <button type="button" aria-label="Previous slide" onClick={() => go(-1)}>
            <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true"><path d="M13.5 8h-11M6.5 4l-4 4 4 4" /></svg>
          </button>
          <button type="button" aria-label="Next slide" onClick={() => go(1)}>
            <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true"><path d="M2.5 8h11M9.5 4l4 4-4 4" /></svg>
          </button>
        </div>
      </div>
    </div>
  );
}

const css = `
.gsl-root{box-sizing:border-box;position:relative;display:flex;gap:17px;width:min(100%,370px);height:180px;padding:9px;font-size:16px;line-height:1.2;border-radius:29px;overflow:hidden;isolation:isolate;color:#141414;font-family:inherit;-webkit-font-smoothing:antialiased;touch-action:pan-y;
  background:linear-gradient(135deg,color-mix(in srgb,var(--gsl-tone,#e3e9ee) 45%,#fff) 0%,var(--gsl-tone,#e3e9ee) 46%,color-mix(in srgb,var(--gsl-tone,#e3e9ee) 82%,#8ea4b9) 100%);
  box-shadow:inset 0 0 0 1px rgba(255,255,255,.7),inset 0 1.5px 0 rgba(255,255,255,.95),inset 0 -14px 24px -16px rgba(40,56,72,.16),0 0 0 1px rgba(40,56,72,.06),0 1px 2px rgba(40,56,72,.1),0 26px 40px -26px rgba(40,56,72,.45)}
.gsl-root *,.gsl-root *::before,.gsl-root *::after{box-sizing:border-box}
/* a sheen that crosses the glass each time a slide lands */
.gsl-root::after{content:"";position:absolute;inset:0;pointer-events:none;background:linear-gradient(105deg,rgba(255,255,255,0) 32%,rgba(255,255,255,.6) 48%,rgba(255,255,255,0) 62%);transform:translateX(-100%)}
.gsl-tile{display:block;position:relative;flex:none;height:100%;aspect-ratio:1/1.07;border-radius:21px;background:#141414;color:#fff;overflow:hidden;box-shadow:0 12px 22px -12px rgba(20,30,40,.5),inset 0 1px 0 rgba(255,255,255,.12)}
.gsl-tile svg{display:block;max-width:none;position:absolute;left:50%;top:50%;width:38px;height:38px;margin:-19px 0 0 -19px;transition:transform .75s cubic-bezier(.3,1.25,.4,1),opacity .4s ease}
.gsl-tile .gsl-fig{position:absolute;inset:0;display:grid;place-items:center;font-size:76px;font-weight:500;line-height:1;letter-spacing:-.06em;font-variant-numeric:tabular-nums;transition:transform .75s cubic-bezier(.3,1.25,.4,1),opacity .4s ease}
.gsl-sr{position:absolute;width:1px;height:1px;overflow:hidden;clip-path:inset(50%);white-space:nowrap}
.gsl-tile .gsl-out{opacity:0;transform:scale(.6) rotate(-24deg)}
.gsl-tile .gsl-wait{opacity:0;transform:scale(1.5) rotate(18deg);transition:none}
.gsl-text{flex:1;min-width:0;display:flex;flex-direction:column;padding:9px 8px 6px 0}
.gsl-n{display:block;font-size:10px;font-weight:500;opacity:.6;font-variant-numeric:tabular-nums;letter-spacing:.02em;line-height:1.2}
.gsl-h{margin:11px 0 0;padding:0;font-size:25px;font-weight:500;line-height:1.02;letter-spacing:-.045em;text-wrap:balance}
.gsl-stack{display:grid}
.gsl-stack>span{display:block;grid-area:1/1;transition:transform .62s cubic-bezier(.3,1.25,.4,1),opacity .36s ease}
.gsl-stack>.gsl-out{opacity:0;transform:translateY(-55%)}
.gsl-stack>.gsl-wait{opacity:0;transform:translateY(55%);transition:none}
.gsl-foot{margin-top:auto;display:flex;align-items:center;gap:6px}
.gsl-bar{display:block;flex:1;height:2px;margin-right:16px;border-radius:2px;background:rgba(20,20,20,.14);overflow:hidden}
.gsl-bar i{display:block;width:100%;height:100%;background:#141414;transform-origin:0 50%;transform:scaleX(var(--gsl-p))}
.gsl-auto .gsl-bar i{animation:gsl-fill var(--gsl-ms,3400ms) linear both}
.gsl-auto:hover .gsl-bar i,.gsl-auto:focus-within .gsl-bar i{animation-play-state:paused}
@keyframes gsl-fill{0%{transform:scaleX(0)}100%{transform:scaleX(1)}}
.gsl-foot button{flex:none;width:26px;height:26px;border:0;margin:0;padding:0;font:inherit;-webkit-appearance:none;appearance:none;border-radius:50%;background:rgba(255,255,255,.75);color:#141414;display:grid;position:relative;place-items:center;cursor:pointer;-webkit-tap-highlight-color:transparent;
  transition:transform .22s cubic-bezier(.3,1.5,.5,1),background-color .2s}
.gsl-foot button::before{content:"";position:absolute;inset:-9px}
.gsl-foot button:hover{background:#fff}
.gsl-foot button:active{transform:scale(.88)}
.gsl-foot button:focus-visible{outline:2px solid #141414;outline-offset:2px}
.gsl-foot svg{display:block;max-width:none;width:12px;height:12px}
@media (prefers-reduced-motion:reduce){
  .gsl-tile svg,.gsl-tile .gsl-fig,.gsl-stack>span,.gsl-foot button{transition:none}
}
`;
