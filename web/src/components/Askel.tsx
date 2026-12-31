"use client";
// Construct Design · askel. Its motion is tuned by hand: leave the physics. https://www.tobiadonadon.com/projects/construct/design?block=askel

/**
 * NOTCHFLOW · landing page, built on Construct Design's "Askel" (a hero and four sections)
 *
 * The layout, the type scale and the motion are Askel's, untouched. The words, the links and the logo are
 * NotchFlow's. Every figure in the agents band is a fact about the app; the app window, the three cards and
 * the dark panel are illustrations of what the notch does, with example projects and commands.
 *
 * Hero: the headline in white over the sky, the grey subline, the two buttons; then the dark window rises out
 * of the hills. Its sidebar, four stats, Sessions row and request list are live UI: tasks
 * finish, the stats count, the active session walks. Fog drifts across the hills; the sky, the far hills, the
 * window and the near hills move at four speeds as you scroll.
 * 1. How it works (#how) on warm paper: three tall cloudy-sky cards, one per job (ask, save, hand off); the
 *    answer types in, the saved items tick in one by one, and the cards drift at different speeds on scroll.
 * 2. Features (#features) on white: a numbered index of five features that walks itself (the file tray,
 *    Now Playing, calendar, Pomodoro and the utilities), beside a dark panel that shows an example of each.
 *    Under it, still on white (#monitor): Activity Monitor and Context Lens side by side, each a dark panel
 *    with an example shaped like the app's own two cards (CPU and memory; projects and their context).
 * 3. Agents (#agents), a card over the hills: "Many agents. One place to say yes." and three big figures that
 *    count up while the hills slide under them. Inside the card the hills thin out into the sky.
 * 4. The closing scene (#pricing) back in the misty hills: the tagline, a light glass card
 *    (src/components/GlassSlide.tsx) that turns through the three pricing facts, one button, and a footer.
 *
 * Fonts: Inter Tight. The host loads it (src/main.jsx imports the self-hosted @fontsource-variable package),
 * so this file makes no third-party request and falls back to Helvetica.
 *
 * React only, with one companion file (GlassSlide.tsx). Pictures are your own URLs (the hills in two
 * layers, three sky cards).
 *
 *   <Askel flow tour={false} logo="/icon.png" onCta={(which) => (which === "start" ? download() : null)} />
 *
 * Props
 *   brand      the name in the nav, the window and the footer            "NotchFlow"
 *   logo       an image for the mark (falls back to a drawn mark)        none
 *   headline   the hero headline, two lines                              ["The notch that", "does the most."]
 *   cta        the white button                                          "Download for macOS"
 *   navCta     the button in the nav                                     "Download"
 *   second     the outline button, which goes to How it works            "How it works"
 *   project    the project shown in the window, { name, line }           upload-service
 *   projects   the three sessions in the window                          upload-service, billing-api, docs-site
 *   features   the features index, each { title, text, view }            File tray, Now Playing, Calendar, ...
 *   stats      the agents band, each { value, suffix, label }            4, 1, 0
 *   closing    the closing headline, two lines                           ["A small notch", "does the most."]
 *   links      github, privacy, changelog, help                          the repository and the site's own pages
 *   hills      the hills photo (far layer)                               "/design/websites/askel/hills.webp"
 *   front      the near hills, transparent above the crest               "/design/websites/askel/front.webp"
 *   ridge      the low ridge in fog (agents band, closing)               "/design/websites/askel/ridge.webp"
 *   skies      the three cloud pictures in the cards                     sky-1, sky-2, sky-3
 *   film       a video the window's play button opens in a popup          none
 *   poster     the film's first picture                                  none
 *   accent     the link and bar colour                                   "#2f6fe0"
 *   fog        how much drifting mist (0 to 1)                           0.7
 *   pace       a speed multiplier for every loop and the tour            1
 *   autoplay   the window, the cards and the index                       true
 *   tour       the page scrolls itself inside its frame                  true
 *   flow       the page flows in your document instead of its box        false
 *   sound      a soft tick on clicks (only after a first click)          true
 *   onCta      called with "start" or "intro"                            none
 *
 * Keys: the index items are buttons, arrow keys move between them. Reduced motion: nothing plays or scrolls by
 * itself, every section shows finished.
 */
import { useCallback, useEffect, useRef, useState } from "react";
import type { CSSProperties, KeyboardEvent as ReactKeyboardEvent, ReactNode } from "react";
import GlassSlide from "./GlassSlide";

/* each feature names the drawing the dark panel shows for it */
type Drawing = "tray" | "playing" | "calendar" | "pomodoro" | "utilities";
type Step = { title: string; text: string; view?: Drawing };
type Stat = { value: number; decimals?: number; suffix?: string; label: string };
type Links = { github: string; privacy: string; changelog: string; help: string; pricing: string; terms: string; acceptableUse: string };

export type AskelProps = {
  brand?: string;
  logo?: string;
  headline?: string[];
  cta?: string;
  navCta?: string;
  second?: string;
  project?: { name: string; line: string };
  projects?: string[];
  features?: Step[];
  stats?: Stat[];
  closing?: string[];
  links?: Partial<Links>;
  hills?: string;
  front?: string;
  ridge?: string;
  skies?: string[];
  /** a video behind a play button on the window: it opens in a popup, plays with sound and closes back to the window */
  film?: string;
  poster?: string;
  accent?: string;
  fog?: number;
  pace?: number;
  autoplay?: boolean;
  tour?: boolean;
  flow?: boolean;
  sound?: boolean;
  onCta?: (which: "start" | "intro") => void;
  /** a link beside the closing button, e.g. the checkout */
  buy?: { label: string; href: string; /** a shorter label for the nav */ nav?: string };
};

/* ------------------------------------------------------------------ content */
const REPO = "https://github.com/sidhxntt/notchflow";
const LINKS: Links = {
  github: REPO, privacy: "privacy/", changelog: "changelog/", help: "help/",
  pricing: "pricing/", terms: "terms/", acceptableUse: "acceptable-use/",
};
const EXT = { target: "_blank", rel: "noreferrer" } as const;

/* the features index; every drawing is an example, with made-up files, shows and events */
const FEATURES: Step[] = [
  {
    title: "File tray",
    text: "Drop files, links or text on the notch. They wait there until you need them, and images, video and documents convert in place.",
    view: "tray",
  },
  { title: "Now Playing", text: "Music, Apple TV, YouTube Music or a browser tab, with artwork and controls.", view: "playing" },
  { title: "Calendar", text: "Your next events beside the notch, with one-click Join for calls.", view: "calendar" },
  {
    title: "Pomodoro",
    text: "A focus timer that runs around the notch\u2019s edge, and a streak of the days you showed up.",
    view: "pomodoro",
  },
  {
    title: "Utilities",
    text: "Calculator, Converter, Clipboard, Power, Devices and Shortcuts, one hover away. Hide the ones you don\u2019t use.",
    view: "utilities",
  },
];
const TRAY: [string, string, boolean][] = [
  ["launch-hero.heic", "HEIC", true],
  ["launch-detail.heic", "HEIC", true],
  ["pricing-2026.csv", "CSV", false],
  ["release-notes.md", "MD", false],
];
const EVENTS: [string, string, string, boolean][] = [
  ["10:30", "Design review", "#2f6fe0", true],
  ["13:00", "Lunch with the team", "#3ccf73", false],
  ["16:00", "Release check", "#e0b23a", true],
  ["19:00", "Gym", "#9a9a9a", false],
];
/* thirty days of focus rounds: 0 none, 1 some, 2 a full day */
const STREAK = [2, 2, 1, 0, 2, 2, 2, 1, 2, 0, 0, 2, 1, 2, 2, 2, 2, 1, 2, 0, 2, 2, 2, 1, 2, 2, 0, 2, 2, 1];
const UTILS: [string, string, string][] = [
  ["Calculator", "284.60 \u00d7 18% = 51.23", "calc"],
  ["Converter", "5 km = 3.11 mi", "conv"],
  ["Clipboard", "Your recent copies", "clip"],
  ["Power", "Keep awake, sleep display", "power"],
  ["Devices", "Battery levels", "dev"],
  ["Shortcuts", "Double-tap Option", "key"],
];
/* the agents band: each figure is a fact about the app */
/* activity monitor and context lens: example readings, laid out like the app's own cards */
const CPU_SYS = [5, 6, 5, 7, 6, 5, 6, 8, 7, 6, 5, 6, 9, 11, 8, 7, 6, 5, 6, 7, 6, 5, 7, 8, 6, 5, 6, 7, 9, 8, 6, 5, 6, 7, 6, 5, 6, 8, 7, 6];
const CPU_USER = [12, 14, 13, 18, 22, 17, 14, 13, 19, 27, 34, 26, 21, 24, 18, 15, 13, 12, 16, 21, 17, 14, 13, 15, 22, 31, 25, 18, 16, 14, 13, 17, 20, 16, 14, 13, 15, 18, 16, 15];
const MEM_PRESSURE = [38, 38, 39, 39, 40, 41, 41, 42, 42, 41, 41, 42, 44, 46, 47, 47, 46, 45, 45, 44, 44, 45, 46, 46, 47, 49, 50, 50, 49, 48, 48, 47, 47, 48, 48, 49, 49, 48, 48, 48];
const CPU_ROWS: [string, string, string?][] = [
  ["System", "6.18%", "#fa6661"],
  ["User", "14.52%", "#5ca8ff"],
  ["Idle", "79.30%"],
  ["Processes", "612"],
];
const MEM_ROWS: [string, string][] = [
  ["Physical", "16 GB"],
  ["Used", "11.2 GB"],
  ["Cached", "3.1 GB"],
  ["Compressed", "1.4 GB"],
  ["Swap", "512 MB"],
];
const AI_PROJECTS: [string, string, string, boolean][] = [
  ["upload-service", "Claude Code \u00b7 Codex", "3 sessions", true],
  ["billing-api", "Codex", "2 sessions", false],
  ["docs-site", "Claude Code", "1 session", false],
];
const AI_ROWS: [string, string][] = [
  ["Sessions", "3"],
  ["Context", "36,214 / 200,000"],
  ["Context remaining", "163,786"],
  ["Context used", "18%"],
];
const AI_USAGE: [string, string, string][] = [
  ["Last 5 hours", "428,310 tokens", "In 409,870 (incl. cache) \u00b7 Out 18,440"],
  ["Last 7 days", "1,102,640 tokens", "In 1,061,200 (incl. cache) \u00b7 Out 41,440"],
];

const STATS: Stat[] = [
  { value: 4, label: "agent CLIs to run tasks on: Codex, Claude Code, Grok and PI" },
  { value: 1, label: "place where Codex and Claude Code ask for permission: the notch" },
  { value: 0, label: "windows to switch to when one of them needs a yes" },
];
/* pricing: each figure is a fact about the app */
const PRICE: [string, string][] = [
  ["7", "days free, with every feature"],
  ["1", "payment, no subscription, updates included"],
  ["0", "accounts to create"],
];
/* the three jobs, one per sky card */
const JOBS = [
  { t: "Ask", s: "Type a question. The answer streams in under the prompt, from a model you choose." },
  { t: "Save", s: "Notes go to Apple Notes or Markdown. Anything with a time becomes a reminder." },
  { t: "Hand off", s: "Start Codex or Claude Code from the notch. Their permission requests come to you." },
];
/* examples for the illustrations: tasks, saved items, sessions, requests */
const RECENT = ["Fix the flaky upload test", "Round tax to two decimals", "Update the install guide", "Bump the SDK version"];
const SAVED: [string, string][] = [
  ["Ideas for the onboarding email", "Apple Notes"],
  ["Send the invoice, 17:00", "Reminders"],
  ["Call the dentist, Mon 09:00", "Reminders"],
  ["Launch copy, second draft", "Markdown"],
];
const ANSWER1 = "An 18% tip on 284.60 is 51.23. Split three ways, that is 111.94 each.";
const ANSWER3 = "In upload-service, Claude Code wants to run npm test -- upload.";
const REQUESTS: [string, string][] = [
  ["npm test -- upload", "Bash"],
  ["git push origin fix/rounding", "Bash"],
  ["npm install sharp", "Bash"],
  ["Edit README.md", "Edit"],
];
/* ------------------------------------------------------------------ helpers */
const clamp = (v: number, a = 0, b = 1) => Math.min(b, Math.max(a, v));
const easeOut = (t: number) => 1 - Math.pow(1 - t, 3);
const easeInOut = (t: number) => (t < 0.5 ? 4 * t * t * t : 1 - Math.pow(-2 * t + 2, 3) / 2);
const fmt = (v: number, d = 0) => v.toLocaleString("en-US", { minimumFractionDigits: d, maximumFractionDigits: d });
const reduce = () => typeof window !== "undefined" && window.matchMedia("(prefers-reduced-motion: reduce)").matches;

/* the mark: the app's own icon when one is given, else three rising steps and the point they reach */
function Mark({ className, src }: { className?: string; src?: string }) {
  if (src) return <img className={`${className ?? ""} ask-logo`} src={src} alt="" />;
  return (
    <svg className={className} viewBox="0 0 24 24" fill="none" aria-hidden="true">
      <path d="M3 20.5h5.2v-5.4h5.2V9.7h5.2" stroke="currentColor" strokeWidth="2.6" strokeLinecap="round" strokeLinejoin="round" />
      <circle cx="19.4" cy="4.6" r="2.3" fill="currentColor" />
    </svg>
  );
}
/* the project's tile in the window: a blue tile with a prompt on it */
function ProjectMark({ className }: { className?: string }) {
  return (
    <svg className={className} viewBox="0 0 20 20" aria-hidden="true">
      <rect width="20" height="20" rx="4.5" fill="#2f6fe0" />
      <path d="M5.6 6.6 8.9 10l-3.3 3.4M10.8 13.6h3.8" fill="none" stroke="#fff" strokeWidth="1.9" strokeLinecap="round" strokeLinejoin="round" />
    </svg>
  );
}
function Spark({ className }: { className?: string }) {
  return (
    <svg className={className} viewBox="0 0 24 24" aria-hidden="true">
      <path d="M12 1.5c.7 5.6 4.9 9.8 10.5 10.5-5.6.7-9.8 4.9-10.5 10.5-.7-5.6-4.9-9.8-10.5-10.5C7.1 11.3 11.3 7.1 12 1.5Z" fill="currentColor" />
    </svg>
  );
}
/* an invented assistant glyph: a speech loop with a dot */
function Assist({ className }: { className?: string }) {
  return (
    <svg className={className} viewBox="0 0 24 24" fill="none" aria-hidden="true">
      <path d="M12 3.2a8.6 8.6 0 0 1 0 17.2H4.4l1.7-3A8.6 8.6 0 0 1 12 3.2Z" stroke="currentColor" strokeWidth="1.6" strokeLinejoin="round" />
      <circle cx="12" cy="11.8" r="2.2" fill="currentColor" />
    </svg>
  );
}
const ICONS: Record<string, ReactNode> = {
  calc: (
    <>
      <rect x="5" y="2.5" width="14" height="19" rx="3" />
      <rect x="8" y="5.5" width="8" height="3.5" rx="1" />
      <path d="M8.5 13h.01M12 13h.01M15.5 13h.01M8.5 16.5h.01M12 16.5h.01M15.5 16.5h.01" strokeWidth="2.4" />
    </>
  ),
  conv: <path d="M4 8h14M14.5 4.5 18 8l-3.5 3.5M20 16H6M9.5 12.5 6 16l3.5 3.5" />,
  clip: (
    <>
      <rect x="5" y="4.5" width="14" height="16.5" rx="2.5" />
      <path d="M9 4.5v-.9c0-.6.5-1.1 1.1-1.1h3.8c.6 0 1.1.5 1.1 1.1v.9M9 11h6M9 15h4" />
    </>
  ),
  power: <path d="M12 3v8.5M7.1 6.2a7.5 7.5 0 1 0 9.8 0" />,
  dev: (
    <>
      <path d="M4.5 14v-2a7.5 7.5 0 0 1 15 0v2" />
      <rect x="3" y="13.5" width="4" height="6.5" rx="1.6" />
      <rect x="17" y="13.5" width="4" height="6.5" rx="1.6" />
    </>
  ),
  key: (
    <>
      <rect x="3" y="4.5" width="18" height="15" rx="3.5" />
      <path d="M7.5 9.5h2.6l3.8 5h2.6M13.6 9.5h2.9" />
    </>
  ),
};
/* what the dark panel draws for a feature. Sized in --v, so the same drawing serves the wide and the phone layout. */
function Drawing({ kind, on }: { kind: Drawing; on: boolean }) {
  const cls = `ask-pv${on ? " on" : ""}`;
  const j = (n: number) => ({ "--j": n }) as CSSProperties;
  if (kind === "tray")
    return (
      <div className={cls} role="img" aria-label="An example: four files in the tray, two photos selected, and a menu to convert them to PNG, JPEG or WebP">
        <div className="ask-tray">
          <ul>
            {TRAY.map(([name, ext, sel]) => (
              <li key={name} className={sel ? "on" : ""}>
                <span className="ask-thumb">{ext}</span>
                <b>{name}</b>
                {sel && (
                  <svg viewBox="0 0 16 16" fill="none" aria-hidden="true">
                    <path d="m3.5 8.4 3 3 6-6.6" stroke="currentColor" strokeWidth="1.8" strokeLinecap="round" strokeLinejoin="round" />
                  </svg>
                )}
              </li>
            ))}
          </ul>
          <div className="ask-tray-menu">
            <small>2 photos, convert to</small>
            <span className="on">PNG</span>
            <span>JPEG</span>
            <span>WebP</span>
          </div>
        </div>
      </div>
    );
  if (kind === "playing")
    return (
      <div className={cls} role="img" aria-label="An example: an episode playing from Apple TV, with its artwork, a progress bar at 18 minutes 42 and playback controls">
        <div className="ask-np" style={j(0)}>
          <span className="ask-np-art" />
          <div className="ask-np-meta">
            <small>Apple TV</small>
            <b>Episode 4: The Long Way Home</b>
            <em>Season 2</em>
          </div>
        </div>
        <span className="ask-np-bar" style={j(1)}>
          <i />
        </span>
        <div className="ask-np-times" style={j(1)}>
          <span>18:42</span>
          <span>-30:11</span>
        </div>
        <div className="ask-np-ctl" style={j(2)}>
          <svg viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
            <path d="M6 5.5h1.8v13H6zM20 5.8v12.4a.6.6 0 0 1-.94.5L9.4 12.5a.6.6 0 0 1 0-1l9.66-6.2a.6.6 0 0 1 .94.5Z" />
          </svg>
          <span>
            <svg viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
              <rect x="6.5" y="5" width="4" height="14" rx="1.2" />
              <rect x="13.5" y="5" width="4" height="14" rx="1.2" />
            </svg>
          </span>
          <svg viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
            <path d="M16.2 5.5H18v13h-1.8zM4 5.8v12.4a.6.6 0 0 0 .94.5l9.66-6.2a.6.6 0 0 0 0-1L4.94 5.3a.6.6 0 0 0-.94.5Z" />
          </svg>
        </div>
      </div>
    );
  if (kind === "calendar")
    return (
      <div className={cls} role="img" aria-label="An example: today's four events, the next one a call with a Join button">
        <p className="ask-cal-h" style={j(0)}>
          <b>Today</b>
          <span>Next in 12 minutes</span>
        </p>
        <ul className="ask-cal-l" style={j(1)}>
          {EVENTS.map(([time, name, colour, call], n) => (
            <li key={name} className={n === 0 ? "on" : ""} style={{ "--c": colour } as CSSProperties}>
              <time>{time}</time>
              <i />
              <b>{name}</b>
              {call && <span className="ask-join">Join</span>}
            </li>
          ))}
        </ul>
      </div>
    );
  if (kind === "pomodoro")
    return (
      <div className={cls} role="img" aria-label="An example: a focus timer at 24 minutes 10, drawn as a line running around the notch's edge, and a month of days with focus rounds">
        <div className="ask-pomo-n" style={j(0)}>
          <svg viewBox="0 0 300 62" aria-hidden="true">
            <path className="t" d="M0 5h300" />
            <path className="n" d="M62 5v31a16 16 0 0 0 16 16h144a16 16 0 0 0 16-16V5Z" />
            <path className="t" d="M62 5v31a16 16 0 0 0 16 16h144a16 16 0 0 0 16-16V5" />
            <path className="l" d="M62 5v31a16 16 0 0 0 16 16h144a16 16 0 0 0 16-16V5" pathLength={1} />
          </svg>
          <b>24:10</b>
        </div>
        <p className="ask-pomo-s" style={j(1)}>
          <b>Focus</b>
          <span>Round 2 of 4, then a 5 minute break</span>
        </p>
        <div className="ask-pomo-g" style={j(2)}>
          <small>The days you showed up</small>
          <span>
            {STREAK.map((s, n) => (
              <i key={n} className={s === 2 ? "b" : s === 1 ? "a" : ""} />
            ))}
          </span>
        </div>
      </div>
    );
  return (
    <div className={cls} role="img" aria-label="An example: six utilities, among them a calculator working out a tip and a converter turning kilometres into miles">
      <ul className="ask-util">
        {UTILS.map(([name, line, icon]) => (
          <li key={name}>
            <svg viewBox="0 0 24 24" aria-hidden="true">
              {ICONS[icon]}
            </svg>
            <b>{name}</b>
            <span>{line}</span>
          </li>
        ))}
      </ul>
    </div>
  );
}
/* a small stacked area chart, bottom band first; values are percentages of the chart's height */
function Area({ bands }: { bands: { values: number[]; color: string }[] }) {
  const n = bands[0]?.values.length ?? 0;
  const x = (i: number) => ((i / Math.max(1, n - 1)) * 100).toFixed(2);
  const y = (v: number) => (100 - Math.min(100, v)).toFixed(2);
  const tops = bands.map((_, b) => bands[0].values.map((__, i) => bands.slice(0, b + 1).reduce((sum, band) => sum + band.values[i], 0)));
  return (
    <svg className="ask-area" viewBox="0 0 100 100" preserveAspectRatio="none" aria-hidden="true">
      {bands.map((band, b) => {
        const top = tops[b], floor = b ? tops[b - 1] : top.map(() => 0);
        const line = top.map((v, i) => `${i ? "L" : "M"}${x(i)} ${y(v)}`).join("");
        const back = floor.map((v, i) => `L${x(i)} ${y(v)}`).reverse().join("");
        return (
          <g key={band.color}>
            <path d={`${line}${back}Z`} fill={band.color} opacity=".32" />
            <path d={line} fill="none" stroke={band.color} strokeWidth="1.4" vectorEffect="non-scaling-stroke" />
          </g>
        );
      })}
    </svg>
  );
}

function Typed({ text, start = 0, speed = 14 }: { text: string; start?: number; speed?: number }) {
  return (
    <>
      {[...text].map((ch, i) => (
        <span key={i} style={{ "--t": `${start + i * speed}ms` } as CSSProperties}>
          {ch}
        </span>
      ))}
    </>
  );
}

export default function Askel({
  brand = "NotchFlow",
  logo,
  headline = ["The notch that", "does the most."],
  cta = "Download for macOS",
  navCta = "Download",
  second = "How it works",
  project = { name: "upload-service", line: "Claude Code in ~/Code/upload-service" },
  projects = ["upload-service", "billing-api", "docs-site"],
  features: steps = FEATURES,
  stats = STATS,
  closing = ["A small notch", "does the most."],
  links,
  hills = "/design/websites/askel/hills.webp",
  front = "/design/websites/askel/front.webp",
  ridge = "/design/websites/askel/ridge.webp",
  skies = ["/design/websites/askel/sky-1.webp", "/design/websites/askel/sky-2.webp", "/design/websites/askel/sky-3.webp"],
  film,
  poster,
  accent = "#2f6fe0",
  fog = 0.7,
  pace = 1,
  autoplay = true,
  tour = true,
  flow = false,
  sound = true,
  onCta,
  buy,
}: AskelProps) {
  const rootRef = useRef<HTMLDivElement>(null);
  const scrollRef = useRef<HTMLDivElement>(null);
  const potRef = useRef<HTMLSpanElement>(null);
  const filmRef = useRef<HTMLVideoElement>(null);
  const dlgRef = useRef<HTMLDialogElement>(null);
  const statRefs = useRef<(HTMLSpanElement | null)[]>([]);
  const [armed, setArmed] = useState(false);
  const [done, setDone] = useState(2); // recent articles published so far (0..4)
  const [cluster, setCluster] = useState(0);
  const [ph, setPh] = useState(4); // answers: 0 reset, 1 assistant, 2 sources, 3 overview, 4 all shown
  const [step, setStep] = useState(0);
  const live = useRef({ autoplay, pace, sound });
  live.current = { autoplay, pace, sound };
  const vis = useRef({ hero: true, answers: false, how: false, band: false, end: false });
  const held = useRef({ hero: -1e9, answers: -1e9, how: -1e9 });
  const audio = useRef<AudioContext | null>(null);
  const k = Math.max(0.4, pace);
  const L: Links = { ...LINKS, ...links };

  /* a quiet triangle tick, never before the first gesture */
  const tick = useCallback((f = 1400) => {
    if (!live.current.sound || document.documentElement.dataset.cdMute === "1") return;
    try {
      const ua = (navigator as Navigator & { userActivation?: { hasBeenActive: boolean } }).userActivation;
      if (ua && !ua.hasBeenActive) return;
      const Ctx = window.AudioContext ?? (window as unknown as { webkitAudioContext?: typeof AudioContext }).webkitAudioContext;
      if (!Ctx) return;
      const ctx = audio.current ?? (audio.current = new Ctx());
      if (ctx.state === "suspended") void ctx.resume();
      const o = ctx.createOscillator(), g = ctx.createGain(), t = ctx.currentTime;
      o.type = "triangle";
      o.frequency.setValueAtTime(f, t);
      o.frequency.exponentialRampToValueAtTime(f * 0.55, t + 0.045);
      g.gain.setValueAtTime(0.0001, t);
      g.gain.exponentialRampToValueAtTime(0.05, t + 0.004);
      g.gain.exponentialRampToValueAtTime(0.0001, t + 0.05);
      o.connect(g).connect(ctx.destination);
      o.start(t);
      o.stop(t + 0.06);
    } catch {
      /* no sound, no problem */
    }
  }, []);
  useEffect(() => () => void audio.current?.close(), []);

  /* ---------------------------------------------------------- arm, reveal, visibility, one scroll loop */
  useEffect(() => {
    const root = rootRef.current, scroller = scrollRef.current;
    if (!root || !scroller) return;
    const reduced = reduce();
    const box = flow ? null : scroller;
    const sections = Array.from(root.querySelectorAll<HTMLElement>("[data-sec]"));
    const view = box ? box.getBoundingClientRect() : { top: 0, bottom: window.innerHeight };
    for (const s of sections) {
      const r = s.getBoundingClientRect();
      if (reduced || (r.top < view.bottom && r.bottom > view.top)) s.setAttribute("data-seen", "");
    }
    const ans = root.querySelector<HTMLElement>('[data-sec="answers"]');
    if (!reduced && ans && !ans.hasAttribute("data-seen")) setPh(0);
    if (!reduced) requestAnimationFrame(() => setArmed(true));
    const io = new IntersectionObserver(
      (list) => {
        for (const e of list) {
          const name = (e.target as HTMLElement).dataset.sec as keyof typeof vis.current;
          if (name in vis.current) vis.current[name] = e.isIntersecting;
          if (e.isIntersecting) e.target.setAttribute("data-seen", "");
        }
      },
      { root: box, threshold: 0.2 },
    );
    sections.forEach((s) => io.observe(s));

    // the one loop: lerp the scroll position, write one progress variable per section, count numbers
    let raf = 0, cur = -1, t0 = performance.now();
    const counted = new Set<number>();
    const countStart: Record<number, number> = {};
    const frame = (t: number) => {
      raf = 0;
      const y = box ? box.scrollTop : window.scrollY;
      const vh = box ? box.clientHeight : window.innerHeight;
      cur = cur < 0 || reduced ? y : cur + (y - cur) * 0.16;
      let busy = Math.abs(y - cur) > 0.4;
      for (const s of sections) {
        const top = s.offsetTop, h = s.offsetHeight;
        // the hero runs 0 to 1 as it leaves; the others 0 when their top meets the bottom of the view, 1 when their bottom meets the top
        const p = top < 4 ? clamp(cur / h) : reduced ? 0.5 : clamp((cur + vh - top) / (vh + h));
        s.style.setProperty("--p", p.toFixed(4));
      }
      // the window's potential searches roll up once, the band's numbers count when seen
      const roll = reduced ? 1 : clamp((t - t0) / 1800);
      if (potRef.current) potRef.current.textContent = fmt(Math.round(30_000 + 6_214 * easeOut(roll)));
      if (roll < 1) busy = true;
      if (vis.current.band || reduced) {
        stats.forEach((st, i) => {
          if (countStart[i] === undefined) countStart[i] = t + i * 180;
          const q = reduced ? 1 : clamp((t - countStart[i]) / 1600);
          const el = statRefs.current[i];
          if (el) el.textContent = fmt(st.value * easeOut(q), st.decimals ?? 0);
          if (q < 1) busy = true;
          else counted.add(i);
        });
      }
      if (busy) raf = requestAnimationFrame(frame);
    };
    const wake = () => {
      if (!raf) raf = requestAnimationFrame(frame);
    };
    const target: HTMLElement | Window = box ?? window;
    target.addEventListener("scroll", wake, { passive: true });
    window.addEventListener("resize", wake);
    const bandIo = new IntersectionObserver(([e]) => e.isIntersecting && wake(), { root: box, threshold: 0.2 });
    const band = root.querySelector<HTMLElement>('[data-sec="band"]');
    if (band) bandIo.observe(band);
    wake();
    return () => {
      io.disconnect();
      bandIo.disconnect();
      cancelAnimationFrame(raf);
      target.removeEventListener("scroll", wake);
      window.removeEventListener("resize", wake);
    };
  }, [flow, stats]);

  /* ---------------------------------------------------------- the window works: articles publish, clusters walk */
  useEffect(() => {
    if (!autoplay || reduce()) return;
    const id = window.setInterval(() => {
      if (!vis.current.hero || document.hidden || performance.now() - held.current.hero < 6000) return;
      setDone((d) => (d >= 4 ? 1 : d + 1));
      setCluster((c) => (c + 1) % 3);
    }, 2600 / k);
    return () => window.clearInterval(id);
  }, [autoplay, k]);

  /* ---------------------------------------------------------- the film: the window's play button opens it, closing returns to the window */
  const openFilm = () => {
    const d = dlgRef.current, v = filmRef.current;
    if (!d || !v || d.open) return;
    held.current.hero = performance.now();
    d.showModal();
    v.currentTime = 0;
    void v.play().catch(() => undefined); // the click is the gesture, so it plays with sound
  };
  const closeFilm = () => {
    const d = dlgRef.current;
    if (!d?.open || d.dataset.closing) return;
    filmRef.current?.pause();
    if (reduce()) return d.close();
    d.dataset.closing = "";
    window.setTimeout(() => {
      delete d.dataset.closing;
      d.close();
    }, 200);
  };

  /* ---------------------------------------------------------- the answers: assistant, sources, overview, hold */
  useEffect(() => {
    if (!autoplay || reduce()) return;
    const wait = [700, 2400, 2000, 2600, 5200][ph] ?? 1000;
    let id = 0;
    const go = () => {
      if (!vis.current.answers || document.hidden || performance.now() - held.current.answers < 6000) {
        id = window.setTimeout(go, 400);
        return;
      }
      setPh((p) => (p >= 4 ? 0 : p + 1));
    };
    id = window.setTimeout(go, wait / k);
    return () => window.clearTimeout(id);
  }, [ph, autoplay, k]);

  /* ---------------------------------------------------------- the index walks its steps */
  useEffect(() => {
    if (!autoplay || reduce()) return;
    const id = window.setInterval(() => {
      if (!vis.current.how || document.hidden || performance.now() - held.current.how < 6000) return;
      setStep((s) => (s + 1) % Math.max(1, steps.length));
    }, 3400 / k);
    return () => window.clearInterval(id);
  }, [autoplay, k, steps.length]);

  /* ---------------------------------------------------------- the tour: rest, glide to each [data-stop], back to the top */
  useEffect(() => {
    const root = rootRef.current, scroller = scrollRef.current;
    if (!tour || flow || !root || !scroller || reduce()) return;
    let stops = [0];
    const build = () => {
      const max = Math.max(0, scroller.scrollHeight - scroller.clientHeight);
      const list = [0];
      for (const el of Array.from(root.querySelectorAll<HTMLElement>("[data-stop]"))) {
        const y = Math.round(clamp(el.offsetTop - Number(el.dataset.stop || 0) * scroller.clientHeight, 0, max));
        if (y - list[list.length - 1] > scroller.clientHeight * 0.4) list.push(y);
      }
      stops = list;
    };
    build();
    const ro = new ResizeObserver(build);
    ro.observe(scroller);
    document.fonts?.ready.then(build).catch(() => undefined);
    const rest = (i: number, n: number) => (i === 0 ? 6200 : i === n - 1 ? 3800 : 4400) / Math.max(0.5, live.current.pace);
    let raf = 0, on = false, pauseUntil = 0, mode: "rest" | "move" = "rest", t0 = performance.now(), from = 0, to = 0, dur = 0, hold = rest(0, 2);
    const frame = (t: number) => {
      raf = 0;
      if (!on || document.hidden) return;
      if (t < pauseUntil) {
        raf = requestAnimationFrame(frame);
        return;
      }
      if (mode === "move") {
        const p = clamp((t - t0) / dur);
        scroller.scrollTop = from + (to - from) * easeInOut(p);
        if (p >= 1) {
          mode = "rest";
          t0 = t;
          const i = stops.indexOf(to);
          hold = rest(i < 0 ? 1 : i, stops.length);
        }
      } else if (t - t0 >= hold) {
        from = scroller.scrollTop;
        const next = stops.find((s) => s > from + 8);
        to = next ?? 0;
        dur = next === undefined ? 1700 : clamp(900 + Math.abs(to - from) * 0.45, 1100, 1600);
        mode = "move";
        t0 = t;
      }
      raf = requestAnimationFrame(frame);
    };
    const wake = () => {
      if (!raf && on && !document.hidden) {
        t0 = performance.now();
        raf = requestAnimationFrame(frame);
      }
    };
    const pause = () => {
      pauseUntil = performance.now() + 8000;
      mode = "rest";
      t0 = pauseUntil;
      hold = 900;
    };
    const kinds = ["wheel", "touchstart", "pointerdown", "keydown"];
    kinds.forEach((e) => root.addEventListener(e, pause, { passive: true }));
    const io = new IntersectionObserver(([e]) => {
      on = e.isIntersecting;
      if (on) wake();
    });
    io.observe(root);
    document.addEventListener("visibilitychange", wake);
    return () => {
      cancelAnimationFrame(raf);
      ro.disconnect();
      io.disconnect();
      document.removeEventListener("visibilitychange", wake);
      kinds.forEach((e) => root.removeEventListener(e, pause));
    };
  }, [tour, flow]);

  /* ---------------------------------------------------------- input */
  const press = (which: "start" | "intro") => {
    tick(1250);
    onCta?.(which);
  };
  const pickStep = (i: number) => {
    held.current.how = performance.now();
    setStep(((i % steps.length) + steps.length) % steps.length);
    tick(1100 + i * 160);
  };
  const stepKeys = (e: ReactKeyboardEvent) => {
    if (e.key === "ArrowDown" || e.key === "ArrowRight") {
      e.preventDefault();
      pickStep(step + 1);
    } else if (e.key === "ArrowUp" || e.key === "ArrowLeft") {
      e.preventDefault();
      pickStep(step - 1);
    }
  };
  const replayAnswers = () => {
    held.current.answers = performance.now() - 6000;
    setPh(0);
    tick(1300);
  };

  const statsWin = [
    { k: "Finished", v: String(11 + done), s: "Tasks done" },
    { k: "Agents", v: "4", s: "CLIs to run on" },
    { k: "Queued", v: String(4 - done), s: "Follow-ups" },
  ];
  const style = { "--ask-a": accent, "--ask-fog": clamp(fog), "--ask-k": k } as CSSProperties;

  return (
    <div ref={rootRef} id="top" className={`ask-root${flow ? " ask-flow" : ""}${armed ? " ask-armed" : ""}`} style={style}>
      <style>{CSS}</style>
      <div ref={scrollRef} className="ask-scroll" data-design-scroll="">
        {/* ============================================================ hero */}
        <section className="ask-hero" data-sec="hero" aria-label={`${brand}: ${headline.join(" ")}`}>
          <div className="ask-sky" aria-hidden="true" />
          <header className="ask-nav">
            <a className="ask-brand" href="#top" aria-label={brand}>
              <Mark className="ask-mark" src={logo} />
              <b>{brand}</b>
            </a>
            <nav className="ask-links" aria-label="Main">
              <a href="#how">How it works</a>
              <a href="#features">Features</a>
              <a href="#agents">Agents</a>
              <a href={L.pricing}>Pricing</a>
              <a href={L.changelog}>Changelog</a>
              <a href={L.help}>Help</a>
            </nav>
            <div className="ask-navend">
              {buy && (
                <a className="ask-pill ask-pill-g ask-navcta ask-navbuy" href={buy.href}>
                  {buy.nav ?? buy.label}
                </a>
              )}
              <button type="button" className="ask-pill ask-pill-w ask-navcta" onClick={() => press("start")}>
                {navCta}
              </button>
            </div>
          </header>

          <div className="ask-copy">
            <h1 className="ask-h1">
              {headline.map((l, i) => (
                <span key={i} className="ask-rv" style={{ "--d": i } as CSSProperties}>
                  {l}
                </span>
              ))}
            </h1>
            <p className="ask-sub ask-rv" style={{ "--d": 2 } as CSSProperties}>
              Type a question, a note or a task into your Mac&rsquo;s notch,{" "}
              <br className="ask-br" />
              and approve{" "}
              <span className="ask-nw">
                <Spark className="ask-subspark" /> your coding agents from it
              </span>
            </p>
            <div className="ask-ctas ask-rv" style={{ "--d": 3 } as CSSProperties}>
              <button type="button" className="ask-pill ask-pill-w" onClick={() => press("start")}>
                {cta}
              </button>
              <button type="button" className="ask-pill ask-pill-o" onClick={() => press("intro")}>
                {second}
              </button>
            </div>
          </div>

          <div className="ask-stage">
            <img className="ask-far" src={hills} alt="" width={2000} height={700} fetchPriority="high" decoding="async" />
            <div className="ask-fogs" aria-hidden="true">
              <i className="ask-fog ask-fog1" />
              <i className="ask-fog ask-fog2" />
            </div>
            {/* the app window */}
            <div
              className="ask-win"
              role={film ? undefined : "img"}
              aria-label={
                film
                  ? undefined
                  : `An illustration of ${brand}: three coding sessions in example projects, how full each context is, and four permission requests waiting in one list`
              }
              onPointerDown={() => (held.current.hero = performance.now())}
            >
              <div className="ask-chrome" aria-hidden={film ? true : undefined}>
                <span className="ask-dots">
                  <i />
                  <i />
                  <i />
                </span>
                <span className="ask-cbtn ask-cside" />
                <span className="ask-cbtn ask-cnav">
                  <svg viewBox="0 0 20 10" aria-hidden="true">
                    <path d="M6 2 3 5l3 3M14 2l3 3-3 3" fill="none" stroke="currentColor" strokeWidth="1.2" strokeLinecap="round" />
                  </svg>
                </span>
                <span className="ask-url">
                  <span>{brand} · Agent</span>
                </span>
                <span className="ask-cbtn ask-ctools">
                  <i />
                  <i />
                  <i />
                </span>
              </div>
              <div className="ask-body" aria-hidden={film ? true : undefined}>
                <aside className="ask-side">
                  <div className="ask-sidetop">
                    <Mark className="ask-smark" src={logo} />
                    <i className="ask-sq" />
                  </div>
                  <div className="ask-ws">
                    <ProjectMark className="ask-wsm" />
                    <span>{project.name}</span>
                    <i className="ask-chev" />
                  </div>
                  <ul className="ask-menu">
                    <li className="on">Agent</li>
                    <li>Chat</li>
                    <li>Utilities</li>
                  </ul>
                  <p className="ask-rlabel">Recent</p>
                  <ul className="ask-recent">
                    {RECENT.map((r, i) => (
                      <li key={r} className={i < done ? "ok" : i === done ? "wr" : ""}>
                        <b>{r}</b>
                        <small>
                          <i />
                          {i < done ? "Done" : i === done ? "Running" : "Queued"}
                        </small>
                      </li>
                    ))}
                  </ul>
                </aside>
                <div className="ask-main">
                  <div className="ask-client">
                    <ProjectMark className="ask-cm" />
                    <div>
                      <b>{project.name}</b>
                      <small>{project.line}</small>
                    </div>
                    <span className="ask-disc">
                      Agentic
                      <Spark className="ask-dspark" />
                    </span>
                  </div>
                  <div className="ask-stats">
                    {statsWin.map((s) => (
                      <div key={s.k}>
                        <small>{s.k}</small>
                        <b key={s.v} className="ask-flip">
                          {s.v}
                        </b>
                        <em>{s.s}</em>
                      </div>
                    ))}
                    <div>
                      <small>Context</small>
                      <b>
                        <span ref={potRef}>36,214</span>
                      </b>
                      <em>Tokens this session</em>
                    </div>
                  </div>
                  <p className="ask-clab">
                    Sessions <i />
                  </p>
                  <div className="ask-clus">
                    {projects.slice(0, 3).map((c, i) => (
                      <div key={c} className={i === cluster ? "on" : ""}>
                        <b>{c}</b>
                        <small>
                          <i />
                          {["Claude Code", "Codex", "Claude Code"][i]} <i />
                          {[18, 42, 9][i]}% context
                        </small>
                        <span className="ask-bar">
                          <i />
                        </span>
                      </div>
                    ))}
                  </div>
                  <p className="ask-clab">Waiting for you</p>
                  <ul className="ask-qs">
                    {REQUESTS.map(([command, tool], i) => (
                      <li key={command}>
                        <span>{command}</span>
                        <em>{tool}</em>
                        <b className={i < 2 ? "ok" : ""}>{i < 2 ? "Approved" : "Waiting"}</b>
                      </li>
                    ))}
                  </ul>
                </div>
              </div>
              {film && (
                <button type="button" className="ask-play" onClick={openFilm} aria-haspopup="dialog">
                  <span className="ask-playb">
                    <i className="ask-playi">
                      <svg viewBox="0 0 12 12" aria-hidden="true">
                        <path d="M3.5 2.2v7.6L10 6z" fill="currentColor" />
                      </svg>
                    </i>
                    Watch the film
                  </span>
                </button>
              )}
            </div>
            <img className="ask-near" src={front} alt="" width={2000} height={333} decoding="async" />
            <i className="ask-fog ask-fog3" aria-hidden="true" />
          </div>
        </section>

        {/* ============================================================ 1. how it works: three jobs */}
        <section id="how" className="ask-ans" data-sec="answers" data-stop="0" aria-label="How it works">
          <h2 className="ask-h2 ask-rv">
            One panel.
            <br />
            Three jobs.
          </h2>
          <p className="ask-lead ask-rv" style={{ "--d": 1 } as CSSProperties}>
            Hover the notch or press your shortcut, then type. The same small panel answers a question, files a note and
            starts a coding agent.
          </p>
          <div className={`ask-cards ask-ph${ph}`}>
            {JOBS.map((c, i) => (
              <figure key={c.t} className="ask-card ask-rv" style={{ "--d": i + 1, "--i": i } as CSSProperties}>
                <button type="button" className="ask-cimg" onClick={replayAnswers} aria-label={`Replay the example: ${c.t}`}>
                  <img src={skies[i] ?? skies[0]} alt="" width={656} height={820} loading="lazy" decoding="async" />
                  {i === 0 && (
                    <span className="ask-a1">
                      <Assist className="ask-aglyph" />
                      <span className="ask-type">
                        <Typed text={ANSWER1} />
                        <span className="ask-cite">your own model</span>
                      </span>
                    </span>
                  )}
                  {i === 1 && (
                    <span className="ask-a2">
                      <span className="ask-rev">
                        Saved from the notch · <b className="ask-srcn">{SAVED.length}</b>
                      </span>
                      <span className="ask-src">
                        {SAVED.map(([what, where], j) => (
                          <span key={what} style={{ "--j": j } as CSSProperties}>
                            <span>{what}</span>
                            <em>{where}</em>
                          </span>
                        ))}
                      </span>
                    </span>
                  )}
                  {i === 2 && (
                    <span className="ask-a3">
                      <span className="ask-ovh">
                        <Spark className="ask-ovs" />
                        Permission request
                      </span>
                      <span className="ask-type">
                        <Typed text={ANSWER3} speed={13} />
                        <span className="ask-link">
                          <svg viewBox="0 0 16 16" aria-hidden="true">
                            <path d="M4.6 5.2 7.4 8l-2.8 2.8M8.8 10.9h2.8" fill="none" stroke="currentColor" strokeWidth="1.4" strokeLinecap="round" strokeLinejoin="round" />
                          </svg>
                        </span>
                      </span>
                      <span className="ask-tip">
                        <b>Deny · Approve</b>
                        <em>answered from the notch</em>
                      </span>
                    </span>
                  )}
                </button>
                <figcaption>
                  <b>{c.t}</b>
                  <span>{c.s}</span>
                </figcaption>
              </figure>
            ))}
          </div>
          <p className="ask-note ask-rv">Generic mode needs no AI. Agentic mode adds chat and agents.</p>
        </section>

        {/* ============================================================ 2. features: an index that walks itself */}
        <section id="features" className="ask-how" data-sec="how" data-stop="0" aria-label={`Features of ${brand}`}>
          <div className="ask-howl">
            <p className="ask-kick ask-rv">Features in {brand}</p>
            <h2 className="ask-h2 ask-h2l ask-rv" style={{ "--d": 1 } as CSSProperties}>
              One notch. Everything in it.
            </h2>
            <ol className="ask-idx ask-rv" style={{ "--d": 2 } as CSSProperties} aria-label="Features">
              {steps.map((s, i) => (
                <li key={s.title}>
                  <button
                    type="button"
                    className={i === step ? "on" : ""}
                    aria-pressed={i === step}
                    onClick={() => pickStep(i)}
                    onKeyDown={stepKeys}
                  >
                    <span className="ask-num">0{i + 1}</span>
                    <span className="ask-st">{s.title}</span>
                    <span className="ask-sx">{s.text}</span>
                    <span className="ask-prog" aria-hidden="true">
                      <i />
                    </span>
                  </button>
                </li>
              ))}
            </ol>
          </div>
          <div className="ask-panel ask-rv" style={{ "--d": 2 } as CSSProperties} aria-live="polite">
            <div className="ask-ptop">
              <span className="ask-dots">
                <i />
                <i />
                <i />
              </span>
              <span>{steps[step]?.title ?? ""}</span>
              <span className="ask-live">example</span>
            </div>
            {steps.map((s, i) => (s.view ? <Drawing key={s.title} kind={s.view} on={i === step} /> : null))}
          </div>
        </section>

        {/* ============================================================ 2b. activity monitor and context lens, side by side */}
        <section id="monitor" className="ask-mon" data-sec="mon" data-stop="0" aria-label="Activity Monitor and Context Lens">
          <p className="ask-kick ask-rv">Also in the notch</p>
          <h2 className="ask-h2 ask-h2l ask-monh2 ask-rv" style={{ "--d": 1 } as CSSProperties}>
            Your Mac and your agents, at a glance.
          </h2>
          <div className="ask-mong">
            <article className="ask-monc ask-rv" style={{ "--d": 2 } as CSSProperties}>
              <div
                className="ask-monp"
                role="img"
                aria-label="An example: a CPU card with a chart of system and user load and four readings, beside a Memory card with a pressure chart and five readings"
              >
                <div className="ask-ptop">
                  <span className="ask-dots">
                    <i />
                    <i />
                    <i />
                  </span>
                  <span>Activity Monitor</span>
                  <span className="ask-live">example</span>
                </div>
                <div className="ask-mcards">
                  <div className="ask-mcard">
                    <p className="ask-mhead">CPU</p>
                    <Area
                      bands={[
                        { values: CPU_SYS, color: "#fa6661" },
                        { values: CPU_USER, color: "#5ca8ff" },
                      ]}
                    />
                    {CPU_ROWS.map(([name, value, ink]) => (
                      <p key={name} className="ask-mrow">
                        <span>
                          {ink && <i style={{ "--c": ink } as CSSProperties} />}
                          {name}
                        </span>
                        <b>{value}</b>
                      </p>
                    ))}
                    <p className="ask-mlink">
                      <svg viewBox="0 0 16 16" aria-hidden="true">
                        <path d="M6.5 3.5H4A1.5 1.5 0 0 0 2.5 5v7A1.5 1.5 0 0 0 4 13.5h7a1.5 1.5 0 0 0 1.5-1.5V9.5M9 2.5h4.5V7M13.5 2.5 7.5 8.5" />
                      </svg>
                      Go to Activity Monitor
                    </p>
                  </div>
                  <div className="ask-mcard">
                    <p className="ask-mhead">
                      Memory <em className="ok">Pressure: Normal</em>
                    </p>
                    <Area bands={[{ values: MEM_PRESSURE, color: "#54d178" }]} />
                    {MEM_ROWS.map(([name, value]) => (
                      <p key={name} className="ask-mrow">
                        <span>{name}</span>
                        <b>{value}</b>
                      </p>
                    ))}
                  </div>
                </div>
              </div>
              <h3 className="ask-mont">Activity Monitor</h3>
              <p className="ask-monx">
                CPU and memory, one click from the File tray. System and user load, memory pressure, and a shortcut to the
                full Activity Monitor when a glance isn{"\u2019"}t enough.
              </p>
            </article>
            <article className="ask-monc ask-rv" style={{ "--d": 3 } as CSSProperties}>
              <div
                className="ask-monp"
                role="img"
                aria-label="An example: a list of three projects with their agents and sessions, beside the selected project's usage: context used and remaining, and tokens over the last 5 hours and 7 days"
              >
                <div className="ask-ptop">
                  <span className="ask-dots">
                    <i />
                    <i />
                    <i />
                  </span>
                  <span>Context Lens</span>
                  <span className="ask-live">example</span>
                </div>
                <div className="ask-mcards ask-mcards-s">
                  <div className="ask-mcard">
                    <p className="ask-mhead">
                      AI activity <em>1,284,530 recorded tokens</em>
                    </p>
                    <ul className="ask-mproj">
                      {AI_PROJECTS.map(([name, agents, sessions, on]) => (
                        <li key={name} className={on ? "on" : ""}>
                          <svg viewBox="0 0 16 16" aria-hidden="true">
                            <path d="M1.5 4.2c0-.7.6-1.2 1.2-1.2h3l1.4 1.5h6.2c.7 0 1.2.5 1.2 1.2v6.1c0 .7-.5 1.2-1.2 1.2H2.7c-.6 0-1.2-.5-1.2-1.2V4.2Z" />
                          </svg>
                          <span>
                            <b>{name}</b>
                            <small>{agents}</small>
                          </span>
                          <em>{sessions}</em>
                        </li>
                      ))}
                    </ul>
                  </div>
                  <div className="ask-mcard">
                    <p className="ask-mhead">Usage</p>
                    <p className="ask-mname">{AI_PROJECTS[0][0]}</p>
                    <p className="ask-mpills">
                      <span>Codex</span>
                      <span className="on">Claude</span>
                      <span>Chat</span>
                    </p>
                    {AI_ROWS.map(([name, value]) => (
                      <p key={name} className="ask-mrow">
                        <span>{name}</span>
                        <b>{value}</b>
                      </p>
                    ))}
                    <i className="ask-msep" />
                    <p className="ask-mhead">Claude usage</p>
                    {AI_USAGE.map(([name, total, split]) => (
                      <div key={name} className="ask-muse">
                        <p className="ask-mrow">
                          <span>{name}</span>
                          <b>{total}</b>
                        </p>
                        <small>{split}</small>
                      </div>
                    ))}
                  </div>
                </div>
              </div>
              <h3 className="ask-mont">Context Lens</h3>
              <p className="ask-monx">
                See how full each agent{"\u2019"}s context is before it runs out. For every project: sessions, context used
                and remaining, and Codex or Claude usage over the last 5 hours and 7 days, read from the agents{"\u2019"} own
                records on your Mac.
              </p>
            </article>
          </div>
        </section>

        {/* ============================================================ 3. agents: one place to say yes */}
        <section id="agents" className="ask-band" data-sec="band" data-stop="0" aria-label="Agents">
          <div className="ask-bandbox">
          <div className="ask-sky ask-sky3" aria-hidden="true" />
          <i className="ask-fog ask-fog2" aria-hidden="true" />
          <img className="ask-bandimg" src={ridge} alt="" width={2000} height={273} loading="lazy" decoding="async" />
          <div className="ask-bandin">
            <p className="ask-kick ask-kick-w ask-rv">Agents</p>
            <h2 className="ask-h2 ask-h2w ask-rv" style={{ "--d": 1 } as CSSProperties}>
              Many agents.
              <br />
              One place to say yes.
            </h2>
            <div className="ask-nums">
              {stats.map((s, i) => (
                <div key={s.label} className="ask-numb ask-rv" style={{ "--d": i + 1 } as CSSProperties}>
                  <b>
                    <span ref={(el) => void (statRefs.current[i] = el)}>{fmt(s.value, s.decimals ?? 0)}</span>
                    {s.suffix}
                  </b>
                  <span>{s.label}</span>
                </div>
              ))}
            </div>
          </div>
          </div>
        </section>

        {/* ============================================================ 4. closing scene, with the pricing card under the tagline */}
        <section id="pricing" className="ask-end" data-sec="end" data-stop="0" aria-label={`Get ${brand}`}>
          <div className="ask-sky ask-sky2" aria-hidden="true" />
          <i className="ask-fog ask-fog1 ask-fogend" aria-hidden="true" />
          <div className="ask-endc">
            <h2 className="ask-h1 ask-endh ask-rv">
              {closing.map((l, i) => (
                <span key={i}>{l}</span>
              ))}
            </h2>
            <div className="ask-endcard ask-rv" style={{ "--d": 1 } as CSSProperties}>
              <GlassSlide marks={PRICE.map(([n]) => n)} slides={PRICE.map(([, label]) => label)} autoplay={autoplay} sound={sound} />
            </div>
            {/* the price in words, always visible: the slides above rotate */}
            <p className="ask-price ask-rv" style={{ "--d": 2 } as CSSProperties}>
              <b>$9.99 USD, paid once</b> after a free 7-day trial. All updates included, 1 Mac, 14-day refund.{" "}
              <a href={L.pricing}>See pricing</a>
            </p>
            <div className="ask-endctas ask-rv" style={{ "--d": 2 } as CSSProperties}>
              <button type="button" className="ask-pill ask-pill-w ask-pill-l" onClick={() => press("start")}>
                {cta}
              </button>
              {buy && (
                <a className="ask-pill ask-pill-o ask-pill-l" href={buy.href}>
                  {buy.label}
                </a>
              )}
            </div>
          </div>
          <img className="ask-endimg" src={ridge} alt="" width={2000} height={273} loading="lazy" decoding="async" />
          <footer className="ask-foot">
            <span>
              <Mark className="ask-fmark" src={logo} /> {brand}
            </span>
            <nav aria-label="Footer">
              <a href={L.pricing}>Pricing</a>
              <a href={L.help}>Help</a>
              <a href={L.changelog}>Changelog</a>
              <a href={L.terms}>Terms</a>
              <a href={L.acceptableUse}>Acceptable Use</a>
              <a href={L.privacy}>Privacy</a>
              <a href={L.github} {...EXT}>GitHub</a>
            </nav>
            <span className="ask-fcopy">&copy; 2026 {brand}</span>
          </footer>
        </section>
      </div>

      {/* the film pops up over the page; a click outside, Esc or the close button returns to the window */}
      {film && (
        <dialog
          ref={dlgRef}
          className="ask-dlg"
          aria-label={`${brand} launch film`}
          onCancel={(e) => {
            e.preventDefault();
            closeFilm();
          }}
          onClose={() => filmRef.current?.pause()}
          onClick={(e) => e.target === e.currentTarget && closeFilm()}
        >
          <div className="ask-dlgbox">
            <video ref={filmRef} src={film} poster={poster} controls playsInline preload="none" />
            <button type="button" className="ask-dlgx" onClick={closeFilm} aria-label="Close the film">
              <svg viewBox="0 0 14 14" aria-hidden="true">
                <path d="M3 3l8 8M11 3l-8 8" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" />
              </svg>
            </button>
          </div>
        </dialog>
      )}
    </div>
  );
}

/* ================================================================== styles */
const CSS = `
.ask-root{container:ask/inline-size;position:relative;overflow:hidden;width:100%;height:var(--design-h,100svh);isolation:isolate;
  --ask-paper:#f6f5f1;--ask-ink:#141414;--ask-ink2:#5f5f5c;--ask-ink3:#6b6b67;--ask-win:#161616;--ask-win2:#1d1d1d;--ask-line:rgba(255,255,255,.08);
  --ask-sans:"Inter Tight Variable","Inter Tight","Helvetica Neue",Arial,system-ui,sans-serif;
  font-family:var(--ask-sans);font-size:16px;line-height:1.35;color:var(--ask-ink);background:var(--ask-paper);-webkit-font-smoothing:antialiased;color-scheme:light}
.ask-root *,.ask-root *::before,.ask-root *::after{box-sizing:border-box}
.ask-root :where(button){font:inherit;color:inherit;letter-spacing:inherit;background:none;border:0;border-radius:0;margin:0;padding:0;cursor:pointer;-webkit-appearance:none;appearance:none;-webkit-tap-highlight-color:transparent;text-align:inherit}
.ask-root :where(p,h1,h2,ul,ol,li,figure){margin:0;padding:0;list-style:none}
.ask-root :where(h1,h2){font-size:inherit;font-weight:inherit}
.ask-root :where(svg,img){display:block;max-width:none}
.ask-root :where(a){color:inherit;text-decoration:none}
.ask-root :where(button,a,input):focus-visible{outline:2px solid var(--ask-a);outline-offset:3px;border-radius:8px}
.ask-scroll{position:absolute;inset:0;overflow-x:hidden;overflow-y:var(--design-scroll,auto);overscroll-behavior:var(--design-overscroll,contain);scrollbar-width:none}
.ask-scroll::-webkit-scrollbar{display:none}
.ask-flow{height:auto;overflow:visible}
.ask-flow .ask-scroll{position:static;overflow:visible}

/* reveals: content is there by default; once armed, unseen sections wait one step below */
.ask-rv{transition:opacity .8s cubic-bezier(.2,.8,.2,1),transform 1s cubic-bezier(.2,.8,.2,1);transition-delay:calc(var(--d,0)*90ms)}
.ask-armed [data-sec]:not([data-seen]) .ask-rv{opacity:0;transform:translateY(2cqi)}

.ask-pill{display:inline-flex;align-items:center;justify-content:center;height:max(30px,2.35cqi);padding:0 max(14px,1.35cqi);border-radius:99px;font-size:max(12px,.82cqi);font-weight:500;letter-spacing:-.01em;white-space:nowrap;transition:transform .2s cubic-bezier(.2,.8,.2,1),background-color .2s}
.ask-pill:active{transform:scale(.96)}
.ask-pill-w{background:#fff;color:#111;box-shadow:0 1px 2px rgba(20,30,40,.12)}
.ask-pill-w:hover{background:#f1f2f2}
.ask-pill-o{color:#33465a;box-shadow:inset 0 0 0 1px rgba(51,70,90,.6)}
.ask-pill-o:hover{color:#1d2a36;box-shadow:inset 0 0 0 1px rgba(29,42,54,.85)}

/* ================================================= hero */
.ask-hero{position:relative;height:76cqi;min-height:760px;overflow:hidden;--p:0}
.ask-sky{position:absolute;inset:-4cqi 0 0;pointer-events:none;
  background:radial-gradient(60% 34% at 94% 54%,rgba(236,237,233,.75),transparent 70%),
    linear-gradient(180deg,#5d7186 0%,#63778b 10%,#70869b 20%,#7d93a8 34%,#a4b5c4 40%,#c3cdd5 46%,#d4d9dc 51%,#dcdfdf 56%,#e1e2df 70%,#e3e3df 100%);
  transform:translate3d(0,calc(var(--p)*14cqi),0)}
.ask-nav{position:absolute;left:9.8cqi;right:9.8cqi;top:.9cqi;height:2.2cqi;min-height:30px;display:flex;align-items:center;justify-content:space-between;z-index:4}
.ask-brand{color:#fff;display:flex;align-items:center;gap:.4cqi}
.ask-brand b{font-weight:600;font-size:max(13px,1.02cqi);letter-spacing:-.02em;white-space:nowrap}
/* the app's icon as the mark: white on the sky and in the window, its own colours in the footer */
.ask-logo{aspect-ratio:1;object-fit:contain}
.ask-mark.ask-logo{width:max(30px,2.3cqi);height:auto;margin:-.5cqi -.3cqi -.5cqi -.6cqi;filter:brightness(0) invert(1)}
.ask-smark.ask-logo{width:calc(var(--u)*1.5);height:auto;margin:calc(var(--u)*-.3);filter:brightness(0) invert(1)}
.ask-fmark.ask-logo{width:max(22px,1.7cqi);height:auto;margin:-.4cqi -.3cqi -.4cqi -.5cqi}
.ask-mark{width:max(18px,1.45cqi);height:auto}
.ask-links{position:absolute;left:50%;transform:translateX(-50%);display:flex;gap:1.6cqi;font-size:max(12px,.76cqi);color:#fff}
.ask-links a{white-space:nowrap}
.ask-links a:hover{text-decoration:underline;text-underline-offset:.35em}
.ask-navcta{height:max(28px,2.15cqi);font-size:max(12px,.76cqi)}
.ask-navend{display:flex;align-items:center;gap:max(8px,.55cqi)}
/* frosted beside the white Download: dark ink on a light veil keeps it readable on the sky */
.ask-pill-g{background:rgba(255,255,255,.3);color:#1d2b3a;box-shadow:inset 0 0 0 1px rgba(255,255,255,.7);-webkit-backdrop-filter:blur(8px);backdrop-filter:blur(8px)}
.ask-pill-g:hover{background:rgba(255,255,255,.48)}
.ask-pill-g:focus-visible,.ask-navcta:focus-visible{outline:2px solid #fff;outline-offset:2px}
.ask-copy{position:absolute;left:0;right:0;top:10.4cqi;display:flex;flex-direction:column;align-items:center;z-index:3;text-align:center;
  transform:translate3d(0,calc(var(--p)*-6cqi),0);opacity:calc(1 - var(--p)*1.6)}
.ask-h1{display:flex;flex-direction:column;align-items:center;color:#fff;font-weight:500;font-size:7.15cqi;line-height:.9;letter-spacing:-.062em;text-shadow:0 .2cqi 2cqi rgba(70,90,110,.12)}
.ask-h1 span{display:block;padding:0 .06em}
.ask-search{position:relative;margin-top:1.95cqi;width:38.2cqi;height:3.65cqi;min-height:40px;border-radius:99px;display:flex;align-items:center;
  background:linear-gradient(180deg,rgba(255,255,255,.2),rgba(255,255,255,.12));box-shadow:inset 0 0 0 1px rgba(255,255,255,.28),0 .6cqi 2.4cqi rgba(60,80,100,.12);
  -webkit-backdrop-filter:blur(10px);backdrop-filter:blur(10px)}
.ask-typed{position:absolute;left:1.45cqi;right:4.6cqi;top:0;bottom:0;display:flex;align-items:center;font-size:max(12px,.86cqi);color:rgba(255,255,255,.9);white-space:nowrap;overflow:hidden;pointer-events:none;letter-spacing:-.005em}
.ask-caret{display:inline-block;width:1px;height:1.1em;background:rgba(255,255,255,.9);margin-left:1px;animation:ask-blink 1s steps(1) infinite}
@keyframes ask-blink{50%{opacity:0}}
.ask-input{position:absolute;inset:0;width:100%;padding:0 4.6cqi 0 1.45cqi;border:0;background:transparent;border-radius:99px;font:inherit;font-size:max(12px,.86cqi);color:#fff;outline:none;caret-color:#fff}
.ask-search[data-typing] .ask-typed{opacity:0}
.ask-go{position:absolute;right:.42cqi;top:50%;width:2.85cqi;height:2.85cqi;min-width:32px;min-height:32px;margin-top:max(-16px,-1.425cqi);border-radius:50%;background:#fff;color:#111;display:grid;place-items:center;box-shadow:0 1px 3px rgba(0,0,0,.14);transition:transform .2s}
.ask-go:hover{transform:scale(1.06)}
.ask-go svg{width:42%}
.ask-sub{margin-top:2.6cqi;font-size:max(13px,1.25cqi);line-height:1.5;color:#1d2a36;max-width:33cqi;letter-spacing:-.01em}
.ask-nw{white-space:nowrap;display:inline-flex;align-items:center;gap:.3cqi}
.ask-subspark{width:.95cqi;min-width:11px;color:#71849a}
.ask-ctas{margin-top:2.6cqi;display:flex;gap:.7cqi}
.ask-sub{max-width:none}

/* the stage: far hills, window, near hills, fog; all sized to the photo */
.ask-stage{position:absolute;left:0;width:100%;top:41cqi;aspect-ratio:1200/420;container-type:inline-size;z-index:2;--u:1cqi}
/* in flow the hero is at least a screen tall: keep the hills on its floor, or the window's foot shows under them */
.ask-flow .ask-stage{top:auto;bottom:0}
.ask-stage::after{content:"";position:absolute;left:0;right:0;bottom:0;height:30%;z-index:3;pointer-events:none;
  background:linear-gradient(180deg,rgba(246,245,241,0) 0%,rgba(246,245,241,.05) 12%,rgba(246,245,241,.16) 26%,rgba(246,245,241,.36) 42%,rgba(246,245,241,.62) 58%,rgba(246,245,241,.84) 74%,#f6f5f1 92%)}
.ask-far{position:absolute;left:0;top:0;width:100%;height:auto;transform:translate3d(0,calc(var(--p)*6cqi),0);
  -webkit-mask-image:linear-gradient(180deg,transparent 0,#000 8%);mask-image:linear-gradient(180deg,transparent 0,#000 8%)}
.ask-near{position:absolute;left:0;top:52.38%;width:100%;height:auto;
  -webkit-mask-image:linear-gradient(180deg,transparent 0,#000 9%);mask-image:linear-gradient(180deg,transparent 0,#000 9%)}
.ask-fogs{position:absolute;inset:0;pointer-events:none;transform:translate3d(0,calc(var(--p)*5cqi),0)}
.ask-fog{position:absolute;pointer-events:none;border-radius:50%;opacity:var(--ask-fog);will-change:transform}
.ask-fog1{left:-20%;top:4%;width:70%;height:30%;background:radial-gradient(closest-side,rgba(240,241,239,.85),rgba(240,241,239,0));animation:ask-drift 26s ease-in-out infinite alternate}
.ask-fog2{right:-24%;top:20%;width:66%;height:26%;background:radial-gradient(closest-side,rgba(236,238,236,.7),rgba(236,238,236,0));animation:ask-drift2 32s ease-in-out infinite alternate}
.ask-fog3{left:-10%;bottom:6%;width:120%;height:22%;background:radial-gradient(closest-side,rgba(244,244,241,.9),rgba(244,244,241,0));animation:ask-drift 22s ease-in-out infinite alternate-reverse}
@keyframes ask-drift{from{transform:translate3d(-6%,0,0)}to{transform:translate3d(10%,-6%,0)}}
@keyframes ask-drift2{from{transform:translate3d(6%,0,0)}to{transform:translate3d(-12%,4%,0)}}

/* the window rises out of the hills on load and settles back as you leave */
.ask-win{position:absolute;left:20.25%;width:59.5%;top:1.2%;height:112%;border-radius:calc(var(--u)*1.05);background:#0b0b0b;overflow:hidden;
  box-shadow:0 0 0 1px rgba(255,255,255,.06),0 2cqi 5cqi rgba(20,30,20,.35);display:flex;flex-direction:column;
  transform:translate3d(0,calc(var(--p)*-10cqi),0)}
.ask-armed .ask-win{animation:ask-rise 1.5s cubic-bezier(.2,.8,.2,1) .25s both}
@keyframes ask-rise{from{translate:0 5.5cqi}to{translate:0 0}}
.ask-chrome{flex:none;height:calc(var(--u)*2.5);display:flex;align-items:center;gap:calc(var(--u)*.7);padding:0 calc(var(--u)*.9);color:#9a9a9a}
.ask-dots{display:flex;gap:calc(var(--u)*.42)}
.ask-dots i{width:calc(var(--u)*.58);height:calc(var(--u)*.58);border-radius:50%;background:#ff5f57}
.ask-dots i:nth-child(2){background:#febc2e}
.ask-dots i:nth-child(3){background:#28c840}
.ask-cbtn{height:calc(var(--u)*1.5);border-radius:calc(var(--u)*.5);background:#1c1c1c;display:flex;align-items:center;justify-content:center}
.ask-cside{width:calc(var(--u)*2.6);margin-left:calc(var(--u)*.5)}
.ask-cnav{width:calc(var(--u)*3)}
.ask-cnav svg{width:60%}
.ask-url{flex:1;margin:0 calc(var(--u)*3.6);height:calc(var(--u)*1.6);border-radius:calc(var(--u)*.55);background:#1c1c1c;display:grid;place-items:center;font-size:calc(var(--u)*.6);color:#d6d6d6;letter-spacing:.01em}
.ask-ctools{width:calc(var(--u)*4.2);gap:calc(var(--u)*.7);background:none}
.ask-ctools i{width:calc(var(--u)*.7);height:calc(var(--u)*.7);border:1px solid #9a9a9a;border-radius:2px}
.ask-body{flex:1;display:flex;gap:calc(var(--u)*.6);padding:0 calc(var(--u)*.5) calc(var(--u)*.5)}
/* the play button over the window, centred on the part above the hills */
.ask-play{position:absolute;inset:calc(var(--u)*2.5) 0 0;z-index:5;display:flex;justify-content:center;align-items:flex-start;padding:calc(var(--u)*6.5) 0 0;border:0;background:rgba(8,8,8,0);font:inherit;cursor:pointer;transition:background .35s ease}
.ask-play:hover{background:rgba(8,8,8,.32)}
.ask-playb{display:inline-flex;align-items:center;gap:calc(var(--u)*.75);height:calc(var(--u)*3.6);padding:0 calc(var(--u)*1.6) 0 calc(var(--u)*.6);border-radius:999px;background:#fff;color:#111;
  font-size:max(13px,calc(var(--u)*1));font-weight:500;letter-spacing:-.01em;box-shadow:0 calc(var(--u)*.8) calc(var(--u)*2.4) rgba(0,0,0,.35);transition:transform .45s cubic-bezier(.2,.8,.2,1)}
.ask-play:hover .ask-playb{transform:scale(1.05)}
.ask-play:active .ask-playb{transform:scale(.97)}
.ask-play:focus-visible{outline:none}
.ask-play:focus-visible .ask-playb{outline:2px solid var(--ask-a);outline-offset:3px}
.ask-playi{display:grid;place-items:center;width:calc(var(--u)*2.4);height:calc(var(--u)*2.4);min-width:24px;min-height:24px;border-radius:50%;background:#111;color:#fff}
.ask-playi svg{width:42%;margin-left:8%}

/* the film's popup */
.ask-dlg{position:fixed;inset:0;width:100%;height:100%;max-width:none;max-height:none;margin:0;padding:clamp(16px,4vw,56px);border:0;background:transparent;overflow:hidden}
.ask-dlg[open]{display:grid;place-items:center}
.ask-dlg::backdrop{background:rgba(12,14,12,.8);-webkit-backdrop-filter:blur(10px);backdrop-filter:blur(10px)}
.ask-dlgbox{position:relative;width:min(100%,1280px,calc((100svh - 2 * clamp(16px,4vw,56px)) * 16 / 9));aspect-ratio:16/9;border-radius:14px;overflow:hidden;background:#000;box-shadow:0 30px 90px rgba(0,0,0,.55)}
.ask-dlgbox video{display:block;width:100%;height:100%;background:#000}
.ask-dlgx{position:absolute;top:12px;right:12px;display:grid;place-items:center;width:40px;height:40px;border:0;border-radius:50%;background:rgba(0,0,0,.55);color:#fff;cursor:pointer;-webkit-backdrop-filter:blur(6px);backdrop-filter:blur(6px);transition:background .2s ease}
.ask-dlgx:hover{background:rgba(0,0,0,.8)}
.ask-dlgx:focus-visible{outline:2px solid #fff;outline-offset:2px}
.ask-dlgx svg{width:14px}
.ask-dlg[open] .ask-dlgbox{animation:ask-pop .45s cubic-bezier(.2,.8,.2,1) both}
.ask-dlg[open]::backdrop{animation:ask-fade .3s ease both}
.ask-dlg[data-closing] .ask-dlgbox{animation:ask-unpop .2s ease-in both}
.ask-dlg[data-closing]::backdrop{animation:ask-fade .2s ease-in reverse both}
@keyframes ask-pop{from{opacity:0;transform:translateY(16px) scale(.94)}to{opacity:1;transform:none}}
@keyframes ask-unpop{to{opacity:0;transform:translateY(10px) scale(.96)}}
@keyframes ask-fade{from{opacity:0}to{opacity:1}}
:root:has(.ask-dlg[open]){overflow:hidden}
@media (max-width:640px){.ask-dlgx{top:8px;right:8px;width:34px;height:34px}.ask-dlgbox{border-radius:10px}}
.ask-side{width:calc(var(--u)*10);flex:none;padding:calc(var(--u)*.4) calc(var(--u)*.2);color:#cfcfcf;font-size:calc(var(--u)*.52)}
.ask-sidetop{display:flex;justify-content:space-between;align-items:center;padding:0 calc(var(--u)*.35);height:calc(var(--u)*1.6)}
.ask-smark{width:calc(var(--u)*.95);color:#fff}
.ask-sq{width:calc(var(--u)*.6);height:calc(var(--u)*.5);border:1px solid #6a6a6a;border-radius:2px}
.ask-ws{display:flex;align-items:center;gap:calc(var(--u)*.45);height:calc(var(--u)*1.7);padding:0 calc(var(--u)*.35);margin-top:calc(var(--u)*.3)}
.ask-wsm{width:calc(var(--u)*.95)}
.ask-ws span{flex:1}
.ask-chev{width:calc(var(--u)*.3);height:calc(var(--u)*.5);border-top:1px solid #777;border-bottom:1px solid #777}
.ask-menu{margin-top:calc(var(--u)*.3)}
.ask-menu li{height:calc(var(--u)*1.35);display:flex;align-items:center;padding:0 calc(var(--u)*.35);border-radius:calc(var(--u)*.3);color:#666}
.ask-menu li.on{background:#212121;color:#e6e6e6}
.ask-rlabel{margin:calc(var(--u)*1) 0 calc(var(--u)*.4);padding:0 calc(var(--u)*.35);font-size:calc(var(--u)*.45);color:#a8a8a8}
.ask-recent li{padding:calc(var(--u)*.28) calc(var(--u)*.35)}
.ask-recent b{display:block;font-weight:400;font-size:calc(var(--u)*.5);white-space:nowrap;overflow:hidden;text-overflow:ellipsis;color:#d8d8d8}
.ask-recent small{display:flex;align-items:center;gap:calc(var(--u)*.25);font-size:calc(var(--u)*.38);color:#6d6d6d;margin-top:calc(var(--u)*.1)}
.ask-recent small i{width:calc(var(--u)*.3);height:calc(var(--u)*.3);border-radius:50%;background:#e0b23a;transition:background-color .4s}
.ask-recent li.ok small i{background:#3ccf73}
.ask-recent li.wr small i{background:#7aa2ff;animation:ask-pulse 1s ease-in-out infinite}
@keyframes ask-pulse{50%{opacity:.25}}
.ask-main{flex:1;background:#191919;border-radius:calc(var(--u)*.6);padding:calc(var(--u)*1.75) calc(var(--u)*4.2) 0;color:#e8e8e8;overflow:hidden}
.ask-client{display:flex;align-items:center;gap:calc(var(--u)*.7)}
.ask-cm{width:calc(var(--u)*1.85)}
.ask-client b{display:block;font-weight:500;font-size:calc(var(--u)*.68)}
.ask-client small{display:block;font-size:calc(var(--u)*.5);color:#777;margin-top:calc(var(--u)*.08)}
.ask-client div{flex:1}
.ask-disc{display:flex;align-items:center;gap:calc(var(--u)*.3);height:calc(var(--u)*1.35);padding:0 calc(var(--u)*.7);border-radius:99px;background:#fff;color:#111;font-size:calc(var(--u)*.46);box-shadow:0 0 0 calc(var(--u)*.2) rgba(255,255,255,.12)}
.ask-dspark{width:calc(var(--u)*.55)}
.ask-stats{display:grid;grid-template-columns:repeat(4,1fr);margin-top:calc(var(--u)*1.6);border:1px solid var(--ask-line);border-radius:calc(var(--u)*.6);padding:calc(var(--u)*.8) 0;text-align:center}
.ask-stats small{display:block;font-size:calc(var(--u)*.36);letter-spacing:.08em;text-transform:uppercase;color:#6c6c6c}
.ask-stats b{display:block;font-weight:500;font-size:calc(var(--u)*.92);margin:calc(var(--u)*.35) 0 calc(var(--u)*.2);letter-spacing:-.01em;font-variant-numeric:tabular-nums}
.ask-stats em{display:block;font-style:normal;font-size:calc(var(--u)*.38);color:#6c6c6c}
.ask-flip{animation:ask-flip .6s cubic-bezier(.2,.8,.2,1)}
@keyframes ask-flip{from{opacity:.2;transform:translateY(30%)}to{opacity:1;transform:none}}
.ask-clab{display:flex;align-items:center;gap:calc(var(--u)*.3);margin-top:calc(var(--u)*1.75);font-size:calc(var(--u)*.6)}
.ask-clab i{width:calc(var(--u)*.55);height:calc(var(--u)*.55);border:1px solid #777;border-radius:50%}
.ask-clus{display:grid;grid-template-columns:repeat(3,1fr);gap:calc(var(--u)*.55);margin-top:calc(var(--u)*.85)}
.ask-clus>div{position:relative;background:#222;border-radius:calc(var(--u)*.55);padding:calc(var(--u)*.8) calc(var(--u)*.8) calc(var(--u)*3);box-shadow:inset 0 0 0 1px transparent;transition:background-color .5s,box-shadow .5s}
.ask-clus>div.on{background:#272727;box-shadow:inset 0 0 0 1px rgba(255,255,255,.16)}
.ask-clus b{display:block;font-weight:400;font-size:calc(var(--u)*.62)}
.ask-clus small{display:flex;align-items:center;gap:calc(var(--u)*.25);margin-top:calc(var(--u)*.45);font-size:calc(var(--u)*.4);color:#666;white-space:nowrap}
.ask-clus small i{width:calc(var(--u)*.4);height:calc(var(--u)*.4);border:1px solid #555;border-radius:50%;margin-left:calc(var(--u)*.3)}
.ask-clus small i:first-child{margin-left:0}
.ask-bar{position:absolute;left:calc(var(--u)*.8);right:calc(var(--u)*.8);top:calc(var(--u)*2.6);height:2px;border-radius:2px;background:#2e2e2e;overflow:hidden}
.ask-bar i{position:absolute;inset:0;background:var(--ask-a);transform-origin:left;transform:scaleX(.18);transition:transform 2.4s cubic-bezier(.3,.7,.2,1)}
.ask-clus>div.on .ask-bar i{transform:scaleX(.86)}
.ask-qs{margin-top:calc(var(--u)*.7);border-top:1px solid var(--ask-line)}
.ask-qs li{display:grid;grid-template-columns:1fr calc(var(--u)*4) calc(var(--u)*4);align-items:center;height:calc(var(--u)*1.9);border-bottom:1px solid var(--ask-line);font-size:calc(var(--u)*.52);color:#cfcfcf}
.ask-qs em{font-style:normal;color:#6c6c6c;font-size:calc(var(--u)*.44)}
.ask-qs b{justify-self:end;font-weight:400;font-size:calc(var(--u)*.4);padding:calc(var(--u)*.15) calc(var(--u)*.45);border-radius:99px;background:#262626;color:#a8a8a8}
.ask-qs b.ok{background:rgba(60,207,115,.12);color:#5fdc8d}

/* ================================================= 1. answers */
.ask-ans{position:relative;background:var(--ask-paper);padding:7.6cqi 8.33cqi 5cqi;text-align:center;--p:.5}
.ask-h2{font-weight:500;font-size:4.35cqi;line-height:1.02;letter-spacing:-.055em;color:#111}
.ask-lead{margin:2cqi auto 0;max-width:27cqi;font-size:max(13px,.98cqi);line-height:1.6;color:#5d5d5a}
.ask-cards{display:grid;grid-template-columns:repeat(3,1fr);gap:.62cqi;margin-top:3.8cqi;text-align:left}
.ask-card figcaption{margin-top:1.1cqi}
.ask-card figcaption b{display:block;font-weight:500;font-size:max(12px,.92cqi);color:#151515}
.ask-card figcaption span{display:block;margin-top:.25cqi;font-size:max(12px,.82cqi);line-height:1.45;color:#6b6b67;max-width:21cqi}
.ask-card{transform:translate3d(0,calc((var(--p) - .5)*(var(--i) - 1)*-3.4cqi),0)}
.ask-cimg{position:relative;display:block;width:100%;aspect-ratio:328/410;overflow:hidden;border-radius:.35cqi;background:#d9dfe3;cursor:pointer}
.ask-cimg img{position:absolute;left:0;top:-6%;width:100%;height:112%;object-fit:cover;transform:translate3d(0,calc((var(--p) - .5)*-5cqi),0)}
.ask-cimg>span{position:absolute;display:block;text-align:left}
.ask-type>span{opacity:1}
.ask-a1{left:12.8%;top:28.8%;width:110%;padding:2.2cqi 2.2cqi 2.1cqi;background:#fff;border-radius:2.4cqi;font-size:1.25cqi;line-height:1.7;color:#151515;letter-spacing:-.01em;box-shadow:0 .4cqi 2cqi rgba(40,60,80,.06)}
.ask-aglyph{width:1.75cqi;margin-bottom:1.1cqi;color:#111}
.ask-type{display:block;max-width:24cqi}
.ask-a1 .ask-type{max-width:20cqi}
.ask-a3 .ask-type{max-width:17.4cqi}
.ask-cite{display:inline-flex;align-items:center;gap:.3cqi;margin-left:.4cqi;padding:.1cqi .7cqi;border-radius:99px;background:#eef3fc;color:var(--ask-a);font-size:.95cqi;vertical-align:.1em}
.ask-cite em{font-style:normal;color:#8aa3cf}
.ask-a2{left:7.9%;top:34.5%;width:100%}
.ask-rev{display:block;font-size:.7cqi;color:rgba(255,255,255,.75);margin-bottom:.55cqi;letter-spacing:.01em}
.ask-src{display:block;background:#fff;border-radius:.6cqi .0 0 .6cqi;padding:.9cqi 1.3cqi;box-shadow:0 .4cqi 2cqi rgba(40,60,80,.08)}
.ask-src>span{display:flex;justify-content:space-between;gap:1cqi;font-size:.9cqi;line-height:2.1;color:#1a1a1a;white-space:nowrap}
.ask-src em{font-style:normal;color:var(--ask-a);width:6.2cqi;overflow:hidden}
.ask-a3{left:22%;top:24.6%;width:90%;padding:2cqi 2.4cqi 2.2cqi;background:#fff;border-radius:2.4cqi;font-size:1.32cqi;line-height:1.72;color:#161616;letter-spacing:-.01em}
.ask-ovh{display:flex;align-items:center;gap:1cqi;font-size:1.6cqi;letter-spacing:-.025em;margin-bottom:.9cqi}
.ask-ovs{width:2cqi;color:#6f9cf0}
.ask-link{display:inline-grid;place-items:center;width:2cqi;height:1.4cqi;border-radius:99px;background:#2a2a2a;color:#fff;vertical-align:-.15em;margin-left:.3cqi}
.ask-link svg{width:60%}
.ask-tip{position:absolute;left:20%;top:calc(100% - 1.3cqi);display:block;padding:.75cqi 1.4cqi .8cqi;background:#2d2f33;color:#fff;border-radius:.6cqi;font-size:.98cqi;line-height:1.45;white-space:nowrap;box-shadow:0 .6cqi 2cqi rgba(0,0,0,.18)}
.ask-tip b{display:block;font-weight:400}
.ask-tip em{display:block;font-style:normal;color:#9fc0ff}
/* the play: phase classes turn parts on; spans fade in on their own delays */
.ask-cards .ask-type>span:not(.ask-cite):not(.ask-link){transition:opacity .06s linear var(--t)}
.ask-ph0 .ask-type>span,.ask-ph0 .ask-src>span>*,.ask-ph0 .ask-tip{opacity:0;transition-delay:0s!important}
.ask-ph1 .ask-a3 .ask-type>span,.ask-ph2 .ask-a3 .ask-type>span,.ask-ph1 .ask-src>span>*,.ask-ph1 .ask-tip,.ask-ph2 .ask-tip{opacity:0;transition-delay:0s!important}
/* while an answer waits its turn, grey lines hold its place and breathe */
.ask-type,.ask-src>span{position:relative}
.ask-type::before{content:"";position:absolute;left:0;right:8%;top:.45em;height:4.3em;border-radius:.2em;opacity:0;transition:opacity .3s;pointer-events:none;
  background:repeating-linear-gradient(180deg,#eceef1 0 .75em,transparent .75em 1.7em)}
.ask-src>span::before{content:"";position:absolute;left:0;top:50%;width:58%;height:.6cqi;margin-top:-.3cqi;border-radius:99px;background:#eceef1;opacity:0;transition:opacity .3s}
.ask-ph0 .ask-type::before,.ask-ph1 .ask-a3 .ask-type::before,.ask-ph2 .ask-a3 .ask-type::before,.ask-ph0 .ask-src>span::before,.ask-ph1 .ask-src>span::before{opacity:1;animation:ask-breathe 1.4s ease-in-out infinite}
@keyframes ask-breathe{50%{opacity:.45}}
.ask-a1,.ask-a2,.ask-a3{transition:transform .9s cubic-bezier(.2,.8,.2,1)}
.ask-ph1 .ask-a1,.ask-ph2 .ask-a2,.ask-ph3 .ask-a3{transform:translateY(-.5cqi)}

.ask-cite,.ask-link{transition:opacity .3s 1.6s}
.ask-ph0 .ask-cite,.ask-ph0 .ask-link,.ask-ph1 .ask-a3 .ask-link,.ask-ph2 .ask-a3 .ask-link{opacity:0;transition-delay:0s}
.ask-src>span>*{transition:opacity .35s cubic-bezier(.2,.8,.2,1) calc(var(--j)*.38s + .2s)}
.ask-ph2 .ask-src>span::before{transition:opacity .2s calc(var(--j)*.38s + .2s)}
.ask-tip{transition:opacity .4s 1.7s,transform .5s cubic-bezier(.2,.8,.2,1) 1.7s}
.ask-ph0 .ask-tip,.ask-ph1 .ask-tip,.ask-ph2 .ask-tip{transform:translateY(.8cqi) scale(.96)}
.ask-note{margin-top:4.6cqi;font-size:max(12px,.82cqi);color:#6b6b67}

/* ================================================= 2. how it works */
.ask-how{position:relative;background:#fff;display:grid;grid-template-columns:1fr 1fr;gap:6cqi;padding:8cqi 8.33cqi;align-items:center;--p:.5}
.ask-kick{font-size:max(12px,.8cqi);color:#6b6b67;letter-spacing:.01em;display:flex;align-items:center;gap:.6cqi}
.ask-kick::before{content:"";width:.5cqi;height:.5cqi;min-width:6px;min-height:6px;border-radius:50%;background:var(--ask-a)}
.ask-kick-w{color:rgba(255,255,255,.75)}
.ask-h2l{margin-top:1.3cqi;font-size:3.5cqi;max-width:30cqi;text-wrap:balance}
.ask-idx{margin-top:3.2cqi;border-top:1px solid rgba(0,0,0,.09)}
.ask-idx li{border-bottom:1px solid rgba(0,0,0,.09)}
.ask-idx button{position:relative;display:grid;grid-template-columns:4cqi 1fr;align-items:baseline;width:100%;padding:1.25cqi 0}
.ask-num{font-size:max(12px,.78cqi);color:#6b6b67;font-variant-numeric:tabular-nums}
.ask-st{font-size:1.75cqi;letter-spacing:-.04em;color:#6b6b67;transition:color .4s}
.ask-sx{grid-column:2;font-size:max(12px,.92cqi);line-height:1.5;color:#6b6b67;max-height:0;opacity:0;overflow:hidden;transition:max-height .5s cubic-bezier(.2,.8,.2,1),opacity .4s,margin .5s}
.ask-idx button.on .ask-st,.ask-idx button:hover .ask-st{color:#111}
.ask-idx button.on .ask-sx{max-height:6cqi;opacity:1;margin-top:.5cqi}
.ask-prog{position:absolute;left:0;right:0;bottom:-1px;height:1px;overflow:hidden}
.ask-prog i{position:absolute;inset:0;background:#111;transform:scaleX(0);transform-origin:left}
.ask-idx button.on .ask-prog i{animation:ask-prog calc(3.4s / var(--ask-k)) linear both}
@keyframes ask-prog{to{transform:scaleX(1)}}
.ask-panel{position:relative;height:26cqi;border-radius:1.2cqi;background:var(--ask-win);color:#e6e6e6;overflow:hidden;padding:1.1cqi 1.6cqi;
  box-shadow:0 2.4cqi 5cqi rgba(20,30,40,.16);transform:translate3d(0,calc((var(--p) - .5)*-4cqi),0);--u:1cqi}
.ask-ptop{display:flex;align-items:center;gap:1cqi;font-size:max(11px,.82cqi);color:#bdbdbd;padding-bottom:1cqi;border-bottom:1px solid var(--ask-line)}
.ask-ptop .ask-dots{margin-right:.6cqi}
.ask-live{margin-left:auto;display:flex;align-items:center;gap:.4cqi;color:#9a9a9a;font-size:max(11px,.7cqi)}
.ask-live::before{content:"";width:6px;height:6px;border-radius:50%;background:#3ccf73;animation:ask-pulse 1.6s ease-in-out infinite}
.ask-pv{position:absolute;left:1.6cqi;right:1.6cqi;top:4.6cqi;bottom:1.6cqi;opacity:0;transform:translateY(1cqi);transition:opacity .45s,transform .6s cubic-bezier(.2,.8,.2,1);pointer-events:none}
.ask-pv.on{opacity:1;transform:none}
.ask-pv>*{transition:opacity .45s calc(var(--j,0)*.14s + .15s),transform .55s cubic-bezier(.2,.8,.2,1) calc(var(--j,0)*.14s + .15s)}
.ask-pv:not(.on)>*{opacity:0;transform:translateY(.8cqi)}
.ask-qrow{display:flex;justify-content:space-between;align-items:center;padding:1.15cqi 1.2cqi;margin-bottom:.6cqi;border-radius:.7cqi;background:#1f1f1f;font-size:1.05cqi}
.ask-qrow em{font-style:normal;color:#9a9a9a;font-size:.85cqi;font-variant-numeric:tabular-nums}
.ask-crow{display:grid;grid-template-columns:8cqi 1fr 4cqi;align-items:center;gap:1cqi;padding:.95cqi 0;border-bottom:1px solid var(--ask-line);font-size:1.02cqi}
.ask-crow>i{height:.55cqi;border-radius:99px;background:#262626;position:relative;overflow:hidden}
.ask-crow>i::after{content:"";position:absolute;inset:0;border-radius:inherit;background:var(--ask-a);transform-origin:left;transform:scaleX(var(--w));transition:transform 1s cubic-bezier(.2,.8,.2,1) calc(var(--j)*.12s + .3s)}
.ask-pv:not(.on) .ask-crow>i::after{transform:scaleX(0)}
.ask-crow em{font-style:normal;font-size:.8cqi;color:#8d8d8d;text-align:right}
.ask-draft-h{font-size:1.55cqi;letter-spacing:-.03em;margin:.6cqi 0 1.6cqi}
.ask-line{display:block;height:.62cqi;border-radius:99px;background:#2b2b2b;margin-bottom:1cqi;width:calc(var(--w)*100%);transform-origin:left}
.ask-pv.on .ask-line{animation:ask-write .7s cubic-bezier(.3,.7,.2,1) calc(var(--j)*.22s + .2s) both}
@keyframes ask-write{from{transform:scaleX(0)}to{transform:scaleX(1)}}
.ask-chip{display:inline-flex;align-items:center;gap:.5cqi;margin-top:1.2cqi;padding:.5cqi 1cqi;border-radius:99px;background:rgba(60,207,115,.12);color:#5fdc8d;font-size:.85cqi;--j:7}
.ask-cith{font-size:1cqi;color:#9a9a9a;margin-top:.4cqi}
.ask-cith b{display:block;font-weight:500;font-size:4.2cqi;letter-spacing:-.05em;color:#fff;margin-top:.3cqi}
.ask-spark{width:100%;height:9cqi;margin-top:1cqi;overflow:visible}
.ask-spark path{fill:none;stroke:var(--ask-a);stroke-width:2.4;stroke-dasharray:1 1;stroke-dashoffset:1;vector-effect:non-scaling-stroke}
.ask-pv.on .ask-spark path{animation:ask-draw 1.6s cubic-bezier(.3,.7,.2,1) .3s both}
@keyframes ask-draw{to{stroke-dashoffset:0}}
.ask-cits{display:flex;gap:1.6cqi;margin-top:1.4cqi;font-size:.85cqi;color:#8d8d8d;--j:3}

/* the feature drawings, sized in --v so one drawing serves both layouts */
.ask-pv{--v:1cqi}
.ask-pv [style*="--j"]{transition:opacity .45s calc(var(--j,0)*.14s + .15s),transform .55s cubic-bezier(.2,.8,.2,1) calc(var(--j,0)*.14s + .15s)}
/* file tray */
.ask-tray{display:flex;flex-wrap:wrap;align-items:flex-start;gap:calc(var(--v)*1) calc(var(--v)*1.2)}
.ask-tray ul{flex:1 1 calc(var(--v)*17);display:grid;gap:calc(var(--v)*.5)}
.ask-tray li{display:flex;align-items:center;gap:calc(var(--v)*.9);min-height:calc(var(--v)*3.1);padding:0 calc(var(--v)*.9) 0 calc(var(--v)*.45);border-radius:calc(var(--v)*.8);background:#1f1f1f;font-size:calc(var(--v)*.95);color:#d8d8d8}
.ask-tray li.on{background:#1e2533;color:#fff;box-shadow:inset 0 0 0 1px color-mix(in srgb,var(--ask-a) 75%,transparent)}
.ask-tray li b{flex:1;min-width:0;font-weight:400;overflow-wrap:anywhere}
.ask-tray li svg{flex:none;width:calc(var(--v)*1.1);color:#7aa2ff}
.ask-thumb{flex:none;display:grid;place-items:center;width:calc(var(--v)*2.2);height:calc(var(--v)*2.2);border-radius:calc(var(--v)*.5);background:#2c2c2c;font-size:calc(var(--v)*.56);letter-spacing:.04em;color:#bdbdbd}
.ask-tray li.on .ask-thumb{background:var(--ask-a);color:#fff}
.ask-tray-menu{flex:1 1 calc(var(--v)*9.5);display:flex;flex-wrap:wrap;align-content:flex-start;gap:calc(var(--v)*.5);padding:calc(var(--v)*.9);border-radius:calc(var(--v)*.8);background:#232323;box-shadow:0 calc(var(--v)*.6) calc(var(--v)*2) rgba(0,0,0,.35)}
.ask-tray-menu small{flex-basis:100%;font-size:calc(var(--v)*.8);color:#8d8d8d}
.ask-tray-menu span{display:inline-flex;align-items:center;height:calc(var(--v)*2);padding:0 calc(var(--v)*.9);border-radius:99px;font-size:calc(var(--v)*.85);color:#cfcfcf;box-shadow:inset 0 0 0 1px rgba(255,255,255,.14)}
.ask-tray-menu span.on{background:#fff;color:#111;box-shadow:none}
/* now playing */
.ask-np{display:flex;align-items:center;gap:calc(var(--v)*1.4)}
.ask-np-art{flex:none;position:relative;overflow:hidden;width:calc(var(--v)*7.4);height:calc(var(--v)*7.4);border-radius:calc(var(--v)*1.1);
  background:radial-gradient(60% 50% at 68% 30%,#ffe2ad,rgba(255,226,173,0) 70%),linear-gradient(165deg,#f39a63,#c2476a 55%,#3f2f73)}
.ask-np-art::before,.ask-np-art::after{content:"";position:absolute;border-radius:50%}
.ask-np-art::before{left:-30%;right:-10%;bottom:-34%;height:66%;background:#2a1f55;opacity:.85}
.ask-np-art::after{left:20%;right:-40%;bottom:-40%;height:62%;background:#17102e}
.ask-np-meta{min-width:0}
.ask-np-meta small{display:block;font-size:calc(var(--v)*.8);color:#8d8d8d}
.ask-np-meta b{display:block;margin-top:calc(var(--v)*.35);font-weight:500;font-size:calc(var(--v)*1.3);line-height:1.2;letter-spacing:-.02em;color:#fff}
.ask-np-meta em{display:block;margin-top:calc(var(--v)*.3);font-style:normal;font-size:calc(var(--v)*.9);color:#9a9a9a}
.ask-np-bar{display:block;position:relative;overflow:hidden;margin-top:calc(var(--v)*1.7);height:calc(var(--v)*.36);border-radius:99px;background:#2b2b2b}
.ask-np-bar i{position:absolute;inset:0;border-radius:inherit;background:#fff;transform-origin:left;transform:scaleX(.38);transition:transform 1.4s cubic-bezier(.2,.8,.2,1) .45s}
.ask-pv:not(.on) .ask-np-bar i{transform:scaleX(0);transition-delay:0s}
.ask-np-times{display:flex;justify-content:space-between;margin-top:calc(var(--v)*.5);font-size:calc(var(--v)*.78);color:#8d8d8d;font-variant-numeric:tabular-nums}
.ask-np-ctl{display:flex;justify-content:center;align-items:center;gap:calc(var(--v)*2.4);margin-top:calc(var(--v)*.8);color:#e6e6e6}
.ask-np-ctl svg{width:calc(var(--v)*1.7);height:calc(var(--v)*1.7)}
.ask-np-ctl span{display:grid;place-items:center;width:calc(var(--v)*3.6);height:calc(var(--v)*3.6);border-radius:50%;background:#fff;color:#111}
/* calendar */
.ask-cal-h{display:flex;justify-content:space-between;align-items:baseline;padding-bottom:calc(var(--v)*.8);font-size:calc(var(--v)*.85);color:#8d8d8d}
.ask-cal-h b{font-weight:500;font-size:calc(var(--v)*1.15);letter-spacing:-.02em;color:#fff}
.ask-cal-l{display:grid;gap:calc(var(--v)*.5)}
.ask-cal-l li{display:grid;grid-template-columns:calc(var(--v)*3.3) calc(var(--v)*.28) 1fr auto;align-items:center;gap:calc(var(--v)*.9);min-height:calc(var(--v)*3.3);padding:calc(var(--v)*.55) calc(var(--v)*.9);border-radius:calc(var(--v)*.8);background:#1f1f1f;font-size:calc(var(--v)*.98);color:#d8d8d8}
.ask-cal-l li.on{background:#272727;color:#fff;box-shadow:inset 0 0 0 1px rgba(255,255,255,.14)}
.ask-cal-l time{font-size:calc(var(--v)*.85);color:#9a9a9a;font-variant-numeric:tabular-nums}
.ask-cal-l i{align-self:stretch;border-radius:99px;background:var(--c,#555)}
.ask-cal-l b{min-width:0;font-weight:400}
.ask-join{display:inline-flex;align-items:center;height:calc(var(--v)*1.9);padding:0 calc(var(--v)*.95);border-radius:99px;background:#fff;color:#111;font-size:calc(var(--v)*.8);font-weight:500}
.ask-cal-l li:not(.on) .ask-join{background:none;color:#cfcfcf;box-shadow:inset 0 0 0 1px rgba(255,255,255,.2)}
/* pomodoro: the timer is a line running around the notch's edge */
.ask-pomo-n{position:relative}
.ask-pomo-n svg{width:100%;height:auto;overflow:visible}
.ask-pomo-n .t{fill:none;stroke:#333;stroke-width:1}
.ask-pomo-n .n{fill:#000}
.ask-pomo-n .l{fill:none;stroke:#7aa2ff;stroke-width:2;stroke-linecap:round;stroke-dasharray:1 1;stroke-dashoffset:.4}
.ask-pv.on .ask-pomo-n .l{animation:ask-lap 1.8s cubic-bezier(.3,.7,.2,1) .35s both}
@keyframes ask-lap{from{stroke-dashoffset:1}}
.ask-pomo-n b{position:absolute;left:0;right:0;top:46%;transform:translateY(-50%);text-align:center;font-weight:500;font-size:calc(var(--v)*1.9);line-height:1;letter-spacing:-.03em;color:#fff;font-variant-numeric:tabular-nums}
.ask-pomo-s{display:flex;justify-content:space-between;align-items:baseline;gap:calc(var(--v)*1);margin-top:calc(var(--v)*1.3);font-size:calc(var(--v)*.88);color:#9a9a9a}
.ask-pomo-s b{font-weight:500;font-size:calc(var(--v)*1.15);color:#fff}
.ask-pomo-g{margin-top:calc(var(--v)*1.4)}
.ask-pomo-g small{display:block;margin-bottom:calc(var(--v)*.6);font-size:calc(var(--v)*.8);color:#8d8d8d}
.ask-pomo-g span{display:grid;grid-template-columns:repeat(15,calc(var(--v)*.95));gap:calc(var(--v)*.45)}
.ask-pomo-g i{height:calc(var(--v)*.95);border-radius:calc(var(--v)*.25);background:#262626}
.ask-pomo-g i.a{background:color-mix(in srgb,var(--ask-a) 45%,#262626)}
.ask-pomo-g i.b{background:var(--ask-a)}
/* utilities */
.ask-util{display:grid;grid-template-columns:repeat(auto-fit,minmax(calc(var(--v)*10.4),1fr));gap:calc(var(--v)*.6)}
.ask-util li{display:flex;flex-direction:column;min-height:calc(var(--v)*5.7);padding:calc(var(--v)*.85) calc(var(--v)*.95);border-radius:calc(var(--v)*.8);background:#1f1f1f}
.ask-util svg{width:calc(var(--v)*1.5);height:calc(var(--v)*1.5);color:#9fc0ff;fill:none;stroke:currentColor;stroke-width:1.6;stroke-linecap:round;stroke-linejoin:round}
.ask-util b{margin-top:auto;padding-top:calc(var(--v)*.6);font-weight:500;font-size:calc(var(--v)*.98);color:#fff}
.ask-util span{margin-top:calc(var(--v)*.15);font-size:calc(var(--v)*.78);color:#8d8d8d;font-variant-numeric:tabular-nums}

/* ================================================= 2b. activity monitor and context lens */
.ask-mon{position:relative;background:#fff;padding:0 8.33cqi 8cqi;--p:.5}
.ask-monh2{max-width:38cqi}
.ask-mong{display:grid;grid-template-columns:1fr 1fr;gap:2.4cqi;margin-top:3.6cqi}
.ask-monc{display:flex;flex-direction:column;min-width:0}
.ask-monp{--v:1cqi;--u:1cqi;flex:1;display:flex;flex-direction:column;border-radius:1.2cqi;background:var(--ask-win);color:#e6e6e6;padding:1.1cqi 1.6cqi 1.6cqi;box-shadow:0 2.4cqi 5cqi rgba(20,30,40,.16)}
.ask-mcards{flex:1;display:grid;grid-template-columns:1fr 1fr;gap:calc(var(--v)*.8);margin-top:calc(var(--v)*1.2)}
.ask-mcard{min-width:0;display:flex;flex-direction:column;gap:calc(var(--v)*.6);padding:calc(var(--v)*1);border-radius:calc(var(--v)*.9);background:#1f1f1f}
.ask-mhead{display:flex;flex-wrap:wrap;justify-content:space-between;align-items:baseline;gap:0 calc(var(--v)*.6);font-size:max(10px,calc(var(--v)*.9));font-weight:500;color:#9a9a9a}
.ask-mhead em{font-style:normal;font-weight:400;font-size:max(9px,calc(var(--v)*.72));color:#9a9a9a}
.ask-mhead em.ok{color:#54d178}
.ask-area{display:block;flex:1 1 calc(var(--v)*4.4);width:100%;min-height:calc(var(--v)*4.4);border-radius:calc(var(--v)*.4);background:rgba(255,255,255,.035)}
.ask-mrow{display:flex;justify-content:space-between;align-items:baseline;gap:calc(var(--v)*.8);font-size:max(10px,calc(var(--v)*.84));color:#a8a8a8}
.ask-mrow b{font-weight:500;color:#f2f2f2;font-variant-numeric:tabular-nums;text-align:right}
.ask-mrow i{display:inline-block;width:calc(var(--v)*.56);height:calc(var(--v)*.56);margin-right:calc(var(--v)*.45);border-radius:calc(var(--v)*.14);background:var(--c)}
.ask-mlink{display:flex;align-items:center;gap:calc(var(--v)*.45);margin-top:auto;padding-top:calc(var(--v)*.3);font-size:max(10px,calc(var(--v)*.8));font-weight:500;color:#7fb0ff}
.ask-mlink svg{flex:none;width:calc(var(--v)*.95);height:calc(var(--v)*.95);fill:none;stroke:currentColor;stroke-width:1.5;stroke-linecap:round;stroke-linejoin:round}
.ask-mproj{display:grid;gap:calc(var(--v)*.4)}
.ask-mproj li{display:grid;grid-template-columns:auto 1fr auto;align-items:center;gap:calc(var(--v)*.6);padding:calc(var(--v)*.55) calc(var(--v)*.65);border-radius:calc(var(--v)*.7);background:rgba(255,255,255,.04)}
.ask-mproj li.on{background:rgba(63,128,255,.2)}
.ask-mproj svg{width:calc(var(--v)*1.15);height:calc(var(--v)*1.15);fill:#7a7a7a}
.ask-mproj li.on svg{fill:#7fb0ff}
.ask-mproj span{min-width:0;display:grid;gap:calc(var(--v)*.1)}
.ask-mproj b{font-weight:500;font-size:max(10px,calc(var(--v)*.86));color:#f2f2f2;overflow-wrap:anywhere}
.ask-mproj small,.ask-mproj em{font-style:normal;font-size:max(9px,calc(var(--v)*.74));color:#a8a8a8}
.ask-mname{font-weight:500;font-size:max(11px,calc(var(--v)*.98));color:#fff}
.ask-mpills{display:flex;flex-wrap:wrap;gap:calc(var(--v)*.4)}
.ask-mpills span{padding:calc(var(--v)*.25) calc(var(--v)*.7);border-radius:99px;background:rgba(255,255,255,.06);font-size:max(9px,calc(var(--v)*.76));font-weight:500;color:#a8a8a8}
.ask-mpills span.on{background:rgba(63,128,255,.26);color:#fff}
.ask-msep{display:block;height:1px;background:var(--ask-line)}
.ask-muse{display:grid;gap:calc(var(--v)*.15)}
.ask-muse small{font-size:max(9px,calc(var(--v)*.7));color:#9a9a9a;font-variant-numeric:tabular-nums}
.ask-mont{margin:2.2cqi 0 0;font-weight:500;font-size:1.75cqi;line-height:1.1;letter-spacing:-.035em;color:#111}
.ask-monx{margin:.7cqi 0 0;max-width:36cqi;font-size:max(13px,1.1cqi);line-height:1.45;color:#5d5d5a}
/* between phone and laptop the two panels stack, so each keeps room for its two cards */
@container ask (max-width: 900px){
  .ask-mong{grid-template-columns:1fr;gap:5cqi}
  .ask-monp{--v:1.75cqi;flex:none}
  .ask-mont{font-size:2.6cqi}
  .ask-monx{max-width:60cqi}
}

/* ================================================= 3. number band */
.ask-band{position:relative;background:var(--ask-paper);padding:6cqi 8.33cqi;--p:.5}
.ask-bandbox{position:relative;height:40cqi;border-radius:.5cqi;overflow:hidden;color:#fff;isolation:isolate}
.ask-sky3{inset:-10% 0 0;transform:translate3d(0,calc((var(--p) - .5)*6cqi),0);
  background:linear-gradient(180deg,#768da2 0%,#849aae 30%,#a3b4c4 55%,#b7c3cd 75%,#c9d1d6 100%)}
.ask-band .ask-fog2{top:30%;right:-20%;z-index:1}
/* inside the card the hills have no top edge: they thin out into the sky above them */
.ask-bandimg{position:absolute;left:-70%;width:240%;bottom:-7cqi;height:auto;z-index:1;transform:translate3d(0,calc((var(--p) - .5)*-7cqi),0) scale(calc(1.04 - var(--p)*.06));transform-origin:50% 100%;
  -webkit-mask-image:linear-gradient(180deg,transparent 0,rgba(0,0,0,.07) 11%,rgba(0,0,0,.22) 23%,rgba(0,0,0,.48) 36%,rgba(0,0,0,.8) 49%,#000 60%);mask-image:linear-gradient(180deg,transparent 0,rgba(0,0,0,.07) 11%,rgba(0,0,0,.22) 23%,rgba(0,0,0,.48) 36%,rgba(0,0,0,.8) 49%,#000 60%)}
.ask-bandbox::after{content:"";position:absolute;inset:0;z-index:1;background:linear-gradient(180deg,rgba(40,56,72,.18),rgba(40,56,72,0) 40%,rgba(12,22,8,.1) 62%,rgba(12,22,8,.34) 100%)}
.ask-bandin{position:relative;z-index:2;padding:4cqi 4cqi 0;height:100%;display:flex;flex-direction:column}
.ask-h2w{margin-top:1.4cqi;font-size:3.5cqi;color:#fff;text-shadow:0 .2cqi 2cqi rgba(40,56,72,.15)}
.ask-nums{display:grid;grid-template-columns:repeat(3,1fr);gap:3cqi;margin-top:auto;padding-bottom:4cqi}
.ask-numb{padding-top:1.4cqi}
.ask-numb b{display:block;font-weight:500;font-size:7.4cqi;line-height:1;letter-spacing:-.065em;font-variant-numeric:tabular-nums;text-shadow:0 .2cqi 2cqi rgba(10,20,10,.18)}
.ask-numb>span{display:block;margin-top:1cqi;font-size:max(12px,1.02cqi);line-height:1.45;color:rgba(255,255,255,.9);max-width:20cqi}

/* ================================================= 4. pricing */
/* ================================================= 4. closing scene */
.ask-end{position:relative;height:var(--design-h,900px);min-height:600px;overflow:hidden;background:linear-gradient(180deg,#f6f5f1 0%,#f6f5f1 40%,#f3f3f0 80%);--p:.5}
.ask-flow .ask-end{height:100svh;min-height:max(600px,60cqi)}
.ask-sky2{inset:0;transform:none;
  background:radial-gradient(60% 40% at 18% 70%,rgba(238,240,238,.8),transparent 70%),
    linear-gradient(180deg,#f6f5f1 0%,#eceeed 3%,#cfd8df 6%,#a4b5c4 10%,#7d93a8 15%,#768da2 24%,#7d93a8 36%,#a4b6c7 48%,#b6c3cf 62%,#d3d8db 74%,#e4e5e1 84%,#f3f3f0 100%)}
.ask-fogend{left:-30%;top:auto;bottom:16%;width:90%;height:24%}
.ask-endc{position:absolute;left:0;right:0;top:16%;display:flex;flex-direction:column;align-items:center;z-index:2}
/* the pricing card keeps its own proportions and is scaled whole to the room there is, so its lines wrap the same everywhere */
.ask-endctas{display:flex;flex-wrap:wrap;justify-content:center;gap:0 .7cqi}
/* a light veil: it sits over the hills on some screens */
.ask-endctas .ask-pill-o{color:#1d2b3a;background:rgba(255,255,255,.74);box-shadow:inset 0 0 0 1px rgba(29,43,58,.35)}
.ask-endctas .ask-pill-o:hover{background:rgba(255,255,255,.9);box-shadow:inset 0 0 0 1px rgba(29,43,58,.85)}
.ask-endcard{width:370px;margin-top:2.8cqi;zoom:1.15}
.ask-price{margin:1.6cqi auto 0;max-width:min(92%,44em);font-size:max(13px,.9cqi);line-height:1.5;color:#2f4257;text-align:center;text-wrap:balance}
.ask-price b{font-weight:600;color:#1d2b3a}
.ask-price a{color:#1d2b3a;text-decoration:underline;text-underline-offset:3px;white-space:nowrap}
@container ask (min-width: 1500px){.ask-endcard{zoom:1.4}}
@container ask (max-width: 640px){.ask-endcard{zoom:1}}
@container ask (max-width: 456px){.ask-endcard{zoom:.94}}
@container ask (max-width: 388px){.ask-endcard{zoom:.85}}
@container ask (max-width: 352px){.ask-endcard{zoom:.76}}
.ask-endh{font-size:6.6cqi}
.ask-endc .ask-search{margin-top:2.4cqi}
.ask-pill-l{margin-top:2.4cqi;height:max(36px,2.8cqi);padding:0 2cqi;font-size:max(13px,.95cqi)}
.ask-endimg{position:absolute;left:-30%;bottom:-2cqi;width:160%;height:auto;transform:translate3d(0,calc((.5 - var(--p))*12cqi),0);
  -webkit-mask-image:linear-gradient(180deg,transparent 0,rgba(0,0,0,.1) 10%,rgba(0,0,0,.34) 22%,rgba(0,0,0,.7) 36%,#000 52%);mask-image:linear-gradient(180deg,transparent 0,rgba(0,0,0,.1) 10%,rgba(0,0,0,.34) 22%,rgba(0,0,0,.7) 36%,#000 52%)}
.ask-foot{position:absolute;left:8.33cqi;right:8.33cqi;bottom:1.6cqi;display:flex;justify-content:space-between;align-items:center;z-index:3;font-size:max(12px,.78cqi);color:#52524f}
/* the paper rises behind the footer, so its links never sit on the hills */
.ask-foot::before{content:"";position:absolute;z-index:-1;inset:-3.4cqi -8.33cqi -1.6cqi;background:linear-gradient(180deg,rgba(243,243,240,0),#f3f3f0 62%);pointer-events:none}
.ask-foot span:first-child{display:flex;align-items:center;gap:.5cqi;color:#222;font-weight:500}
.ask-foot nav{display:flex;gap:1.8cqi}
.ask-foot a{transition:color .2s}
.ask-foot a:hover{color:#222}
.ask-fmark{width:max(14px,1.05cqi)}

/* ================================================= the phone, recomposed */
@container ask (max-width: 640px){
  .ask-hero{height:auto;min-height:0;padding-bottom:0}
  .ask-nav{left:5cqi;right:5cqi;top:4cqi;height:9cqi}
  .ask-mark{width:6.2cqi}
  .ask-mark.ask-logo{width:9.6cqi;margin:-2cqi -1.2cqi -2cqi -2.2cqi}
  .ask-brand{gap:1.4cqi}
  .ask-brand b{font-size:4.4cqi}
  .ask-links{display:none}
  .ask-navcta{height:8.6cqi;font-size:3.3cqi;padding:0 4cqi}
  .ask-navbuy{display:none}
  .ask-copy{position:relative;top:auto;padding-top:31cqi}
  .ask-flow .ask-hero{display:flex;flex-direction:column;min-height:100svh}
  .ask-flow .ask-stage{flex:none;margin-top:auto}
  .ask-flow .ask-copy{margin-bottom:6cqi}
  .ask-h1{font-size:14.6cqi;line-height:.92}
  .ask-search{width:88cqi;height:12.4cqi;margin-top:7cqi}
  .ask-typed{left:5cqi;right:13cqi;font-size:3.5cqi}
  .ask-input{padding:0 13cqi 0 5cqi;font-size:16px}
  .ask-go{width:9.6cqi;height:9.6cqi;right:1.4cqi;margin-top:-4.8cqi}
  .ask-sub{max-width:84cqi;font-size:4cqi;margin-top:6cqi}
  .ask-br{display:none}
  .ask-ctas{margin-top:6cqi;gap:2.4cqi}
  .ask-endctas{gap:0 2.4cqi}
  .ask-ctas .ask-pill{height:10.6cqi;font-size:3.6cqi;padding:0 5cqi}
  .ask-stage{position:relative;top:auto;left:-38cqi;width:176cqi;margin-top:6cqi;--u:1.42cqi}
  .ask-side{display:none}
  .ask-play{padding-top:calc(var(--u)*3)}
  .ask-main{padding:calc(var(--u)*1.2) calc(var(--u)*1.2) 0}
  .ask-url{margin:0 calc(var(--u)*1)}
  .ask-cside,.ask-cnav{display:none}
  .ask-stats{grid-template-columns:repeat(2,1fr);row-gap:calc(var(--u)*.6);margin-top:calc(var(--u)*1)}
  .ask-clab{margin-top:calc(var(--u)*1)}
  .ask-clus{grid-template-columns:repeat(2,1fr)}
  .ask-clus>div:nth-child(3){display:none}
  .ask-client small{white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
  .ask-ans{padding:16cqi 5cqi 12cqi}
  .ask-h2{font-size:10.4cqi}
  .ask-lead{max-width:88cqi;font-size:3.8cqi;margin-top:5cqi}
  .ask-cards{grid-template-columns:1fr;gap:9cqi;margin-top:10cqi}
  .ask-card{transform:none}
  .ask-cimg{border-radius:1.4cqi;aspect-ratio:328/330}
  .ask-card figcaption{margin-top:3cqi}
  .ask-card figcaption b{font-size:4cqi}
  .ask-card figcaption span{font-size:3.5cqi;max-width:none;margin-top:1cqi}
  .ask-a1{left:7%;top:20%;width:110%;padding:6cqi;border-radius:6cqi;font-size:4.3cqi}
  .ask-aglyph{width:6cqi;margin-bottom:3cqi}
  .ask-type,.ask-a1 .ask-type,.ask-a3 .ask-type{max-width:72cqi}
  .ask-cite{font-size:3.2cqi;padding:.3cqi 2cqi}
  .ask-a2{left:7%;top:22%}
  .ask-rev{font-size:2.8cqi;margin-bottom:2cqi}
  .ask-src{padding:3cqi 4cqi;border-radius:2cqi 0 0 2cqi}
  .ask-src>span{font-size:3.4cqi;gap:4cqi}
  .ask-src em{width:24cqi}
  .ask-a3{left:12%;top:14%;padding:6cqi;border-radius:6cqi;font-size:4.2cqi}
  .ask-ovh{font-size:5.2cqi;gap:3cqi;margin-bottom:3cqi}
  .ask-ovs{width:6cqi}
  .ask-link{width:6cqi;height:4.4cqi}
  .ask-tip{font-size:3.2cqi;padding:2.4cqi 4cqi;border-radius:2cqi;left:30%;top:calc(100% - 4cqi)}
  .ask-note{margin-top:12cqi;font-size:3.4cqi}
  .ask-how{grid-template-columns:1fr;gap:9cqi;padding:16cqi 5cqi}
  .ask-kick{font-size:3.4cqi;gap:2cqi}
  .ask-kick::before{width:2cqi;height:2cqi}
  .ask-h2l{font-size:9.4cqi;max-width:none;margin-top:4cqi}
  .ask-idx{margin-top:8cqi}
  .ask-idx button{grid-template-columns:12cqi 1fr;padding:4.4cqi 0}
  .ask-num{font-size:3.2cqi}
  .ask-st{font-size:6.4cqi}
  .ask-sx{font-size:3.6cqi}
  .ask-idx button.on .ask-sx{max-height:34cqi;margin-top:2cqi}
  .ask-panel{height:92cqi;border-radius:4cqi;padding:4cqi 5cqi;transform:none}
  .ask-ptop{font-size:3.4cqi;padding-bottom:3.6cqi;gap:3cqi}
  .ask-ptop .ask-dots{--u:3.4cqi}
  .ask-live{font-size:3cqi}
  .ask-pv{left:5cqi;right:5cqi;top:16cqi;bottom:5cqi;--v:3.3cqi}
  .ask-qrow{font-size:3.6cqi;padding:3.6cqi 4cqi;margin-bottom:2.2cqi;border-radius:2.4cqi}
  .ask-qrow em{font-size:3cqi}
  .ask-crow{grid-template-columns:26cqi 1fr 13cqi;font-size:3.6cqi;padding:3.4cqi 0;gap:3cqi}
  .ask-crow>i{height:2cqi}
  .ask-crow em{font-size:3cqi}
  .ask-draft-h{font-size:5.2cqi;margin:2cqi 0 5cqi}
  .ask-line{height:2.2cqi;margin-bottom:3.4cqi}
  .ask-chip{font-size:3.2cqi;padding:1.8cqi 3.6cqi;margin-top:3cqi}
  .ask-cith{font-size:3.6cqi}
  .ask-cith b{font-size:15cqi}
  .ask-spark{height:28cqi;margin-top:4cqi}
  .ask-cits{font-size:3cqi;gap:4cqi;margin-top:4cqi;flex-wrap:wrap}
  .ask-mon{padding:0 5cqi 16cqi}
  .ask-monh2{max-width:none}
  .ask-mong{gap:11cqi;margin-top:8cqi}
  .ask-monp{--v:2.9cqi;--u:3.3cqi;border-radius:4cqi;padding:4cqi 4cqi 4cqi}
  .ask-monp .ask-ptop{font-size:3.2cqi;gap:2.4cqi;padding-bottom:3.4cqi}
  .ask-monp .ask-live{font-size:2.8cqi;gap:1.2cqi}
  .ask-mont{margin-top:5.5cqi;font-size:6cqi}
  .ask-monx{margin-top:2cqi;max-width:none;font-size:3.9cqi}
  .ask-mcards-s{grid-template-columns:1fr}
  .ask-band{padding:4cqi 4cqi}
  .ask-bandbox{height:auto;border-radius:2cqi}
  .ask-sky3{background:linear-gradient(180deg,#768da2 0%,#849aae 40%,#9aaebf 70%,#a9b9c7 100%)}
  .ask-bandimg{left:-150%;width:400%;bottom:-14cqi}
  .ask-bandin{padding:10cqi 6cqi 0}
  .ask-nums{grid-template-columns:1fr;gap:7cqi;margin-top:8cqi;padding-bottom:12cqi}
  .ask-h2w{font-size:9cqi;margin-top:4cqi}
  .ask-numb{padding-top:4cqi}
  .ask-numb b{font-size:21cqi}
  .ask-numb>span{font-size:3.8cqi;max-width:none;margin-top:2.4cqi}
  .ask-flow .ask-end{min-height:max(600px,170cqi)}
  .ask-endc{top:13%}
  .ask-endcard{margin-top:8cqi}
  .ask-endh{font-size:14.6cqi}
  .ask-endc .ask-search{margin-top:7cqi}
  .ask-pill-l{height:11cqi;font-size:3.8cqi;padding:0 7cqi;margin-top:6cqi}
  .ask-endimg{left:-90%;width:280%;bottom:0}
  .ask-foot{left:5cqi;right:5cqi;bottom:4cqi;font-size:3cqi;flex-wrap:wrap;gap:1cqi 3cqi}
  .ask-foot::before{inset:-16cqi -8.33cqi -8cqi;background:linear-gradient(180deg,rgba(243,243,240,0),#f3f3f0 40%)}
  .ask-fcopy{display:none}
  .ask-foot nav{flex-wrap:wrap;gap:1.6cqi 4.4cqi}
  .ask-foot nav a{white-space:nowrap}
  .ask-fmark{width:4cqi}
  .ask-fmark.ask-logo{width:6.6cqi;margin:-1.2cqi -.8cqi -1.2cqi -1.6cqi}
}

@media (prefers-reduced-motion: reduce){
  .ask-root *,.ask-root *::before,.ask-root *::after,.ask-dlg::backdrop{animation:none!important;transition:none!important}
  .ask-fog{display:none}
}
`;
