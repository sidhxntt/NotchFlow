// Words shared by the Help page and its structured data. One place, so the
// visible answers and the FAQPage data can never drift apart.
export const SITE_URL = 'https://sidhxntt.github.io/NotchFlow/'
export const REPO = 'https://github.com/sidhxntt/notchflow'
export const installCommand = 'curl -fsSL https://raw.githubusercontent.com/sidhxntt/notchflow/main/install.sh | bash'

export const requirements = [
  'macOS 14 Sonoma or later',
  'Apple-silicon Mac',
  'A hardware notch is optional',
  'Signed and notarized by Apple',
]

export const faqs = [
  ['What is NotchFlow?', 'A macOS app that turns the notch into a small command bar for AI, notes, reminders, files, media and coding agents.'],
  ['Is it like Dynamic Island for the Mac?', 'In spirit, yes. Live activity sits beside the notch, and it opens into a full panel when you hover or press your shortcut.'],
  ['Does NotchFlow need a hardware notch?', 'No. On Macs without one, and on external displays, it draws its own.'],
  ['Do I need an account or an API key?', 'No account. Bring an API key, a local model or a CLI you already use. Notes, files and media need no key.'],
  ['How much does NotchFlow cost?', '$9.99 USD, paid once, after a free seven-day trial. The license includes every feature and all future updates, activates on one Mac, and has a 14-day refund. AI providers you connect bill you separately.'],
  ['What happens after the seven-day trial?', 'It asks for a license key. Your notes, history and settings stay put. One payment, updates included.'],
  ['Where does my data go?', 'Your chats, notes and files stay on your Mac, and requests go straight to the provider you choose. NotchFlow has no account and no server of its own; the app only calls out for updates, license checks, model lists, weather and currency rates.'],
  ['Can I use local models?', 'Yes. Any OpenAI-compatible endpoint works: Ollama, LM Studio, vLLM or your own.'],
  ['Which utilities are built in?', 'Pomodoro, Quick note, Reminder, Calculator, Converter, Power, Devices, Clipboard and Shortcuts. Hide any you don’t use in Settings.'],
  ['What do file conversions need?', 'Nothing else. Images, video, audio, documents and data files convert on your Mac, inside NotchFlow. Nothing is uploaded, and results are saved beside the original.'],
  ['Which agents show up in the Agent tab?', 'Codex and Claude Code sessions appear on their own, even ones started in Terminal. Tasks can also run on Grok or PI.'],
  ['Will an agent ever act without me?', 'Codex and Claude Code send their permission requests to the notch, where you approve or deny them. If you put Claude Code in auto mode or Codex on auto-review, NotchFlow lets their own reviewer decide (Settings → Agent → Respect auto mode). Grok and PI run without asking, so point them at a folder you trust.'],
  ['What is the difference between Generic and Agentic mode?', 'Generic is media, files, notes and utilities, with no AI. Agentic adds chat and agents. Switching keeps everything.'],
  ['Why does NotchFlow ask for permissions?', 'Only when a feature needs one, the first time you use it: Automation for Notes, Music and Spotify, Reminders for reminders, and Calendar and Location in Utilities.'],
  ['Is it on the Mac App Store?', 'No. It’s a signed, notarized direct download that updates itself.'],
  ['How do I uninstall it?', 'First, while it is still installed, choose Remove terminal hooks in Settings → Agent (Settings → Global in Generic mode), so Codex and Claude Code stop calling it. Then quit it and drag it from Applications to the Trash. Its Keychain items, Application Support folder and preferences stay until you remove them: the uninstall script in the README removes them, and the privacy policy lists each one.'],
]
