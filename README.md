# Muninn

**English** | [简体中文](readme_cn.md)

**Point at any word on your Mac, press `⌘D`, and turn it into an Anki flashcard with context and a highlighted screenshot.**

`macOS 13+` · `Native Swift` · `Zero Dependencies` · [MIT License](https://www.google.com/search?q=LICENSE)

Muninn is a lightweight, native macOS menu-bar dictionary, on-device OCR reader, and Anki exporter — inspired by [Lookupper for Windows](https://lookupper.com/) and named after Odin's raven of memory.

## Demo

Press `⌘D` on any word, anywhere on screen — definitions appear cleanly, and a single `⌘S` saves the card with its highlighted screenshot:

<p align="center">
  <img src="docs/demo-lookup.gif" alt="Lookup popup for the word grind, showing definitions and a Saved to Collection confirmation" />
</p>

Can't point at a single word? Brush over any text on screen — a phrase or a whole sentence — and Muninn reads it with on-device OCR, explains its meaning in context, and saves it to your collection:

<p align="center">
  <img src="docs/demo-brush-phrase.gif" alt="Brushing over the phrase topped her wish with a cherry to get its in-context meaning, saved to the collection automatically" />
</p>

Brush several passages in a row, review them in the tray, then save them together as one card:

<p align="center">
  <img src="docs/demo-brush-multi.gif" alt="Brushing two passages, reviewing them in the Look-up mode tray, pressing Save, and getting the in-context meaning saved to the collection" />
</p>

Review and edit every saved word, its context sentence, and its highlighted screenshot in one place — then export to Anki:

<p align="center">
  <img src="docs/demo-collection.gif" alt="Word Collection window with the Anki card preview for shakeout" />
</p>

Cards can hold several screenshots. Drag to reposition each one, zoom, trim its edges with the sliders, and choose a stacked or side-by-side layout before applying:

<p align="center">
  <img src="docs/demo-edit-screenshots.png" width="80%" alt="Edit Screenshots dialog with three stacked screenshots, drag-and-zoom controls, edge-trim sliders, and Stacked / Side by Side layout toggle" />
</p>

Quick lookup, full-screen clickable OCR, the collection, and settings are one click away in the menu bar:

<p align="center">
  <img src="docs/demo-menu.gif" width="46%" alt="Muninn menu bar panel" />
</p>

## Why Muninn?

- **Works everywhere on screen**: Reads selected text via macOS Accessibility (with a non-destructive clipboard fallback for browsers and Electron apps) and seamlessly falls back to on-device **Apple Vision OCR** for games, images, videos, and scanned PDFs.
- **Full-screen clickable OCR**: Press `⌘D` on empty space (or click **Scan Screen**) to freeze the screen and click any detected word — or brush across a phrase or sentence.
- **Brush phrases & sentences — even across subtitle frames**: Hold `⌃⌥` and hold `D` — a brush follows your pointer. Let go of `D` to pause, move to the next line, and hold `D` again to keep going. Releasing `⌃⌥` adds what you brushed to the current card and keeps look-up mode on — a glowing outline around the screen and a clip tray at the top, with nothing covering the video: you can still use the mouse and `Space` to play it, then brush the next subtitle frame too. Press `Return` (or `Enter`) to finish: everything you brushed is translated as one sentence (punctuation intact), saved as one card with the frames' screenshots stacked, and shown in the result popup, and look-up mode ends; `Esc` discards it instead. The brush shortcut is customizable; sentence translation uses the AI provider from Settings.
- **Built for real reading**: Automatically stitches **hyphenated line breaks** (e.g. `bar-` + `coded` → `barcoded`, `fault-` + `tolerant` → `fault-tolerant`), filters out sidebars to capture clean single-column context, and tightly crops card screenshots around the sentence with the target word highlighted.
- **Fast, non-flickering lookups**: Caches looked-up words in memory, fetches structured EN→EN definitions from [Free Dictionary API](https://dictionaryapi.dev/) and [Wiktionary](https://www.wiktionary.org/) (with offline **macOS Dictionary** fallback), and streams optional **BYOK AI** contextual translations in parallel.
- **First-class Anki workflow**: Save words with `⌘S`, review and edit every field in the collection window, and export directly to `.apkg` (with light/dark `Muninn v2` card templates, sentence word highlighting, and embedded screenshots), `.tsv`, `.csv`, or **AnkiConnect**.
- **Native & private**: Pure Swift/AppKit/SwiftUI (~4 MB app bundle), zero third-party packages, no telemetry, and all saved words and screenshots stay locally in `~/Library/Application Support/Muninn/`.

## Quick Start

### Option 1: Download Pre-built App (Recommended)

1. Download `Muninn.zip` from the [latest GitHub release](https://github.com/leuas/Muninn/releases/latest).
2. Unzip and drag **Muninn.app** into `/Applications/`.
3. Because the app is ad-hoc signed (not notarized with a paid Apple Developer account), clear the quarantine attribute once before opening:

```bash
xattr -cr /Applications/Muninn.app
open /Applications/Muninn.app
```

### Option 2: Build from Source

Requires **macOS 13 (Ventura) or later** and **Xcode Command Line Tools** (`xcode-select --install`). No full Xcode app, CocoaPods, or third-party Swift packages needed.

```bash
git clone https://github.com/leuas/Muninn.git
cd Muninn
chmod +x build_app.sh
./build_app.sh
open build/Muninn.app
```

Install into `/Applications/`:

```bash
cp -R build/Muninn.app /Applications/
```

## Permissions

Grant these in **System Settings → Privacy & Security** (or directly via **Muninn → Settings**):

1. **Accessibility** — Reads selected text and surrounding context sentences when you press `⌘D`.
2. **Screen Recording** — Enables cursor OCR, full-screen clickable OCR, and highlighted card screenshots.

## Usage

| Shortcut / Action | What it does |
| :--- | :--- |
| **`⌘D`** *(customizable)* | Look up the selected word or the word under your cursor. If no word is under the cursor, opens the full-screen clickable OCR overlay. |
| **Hold `⌃⌥` + hold `D`** *(customizable)* | Brush: while `D` is held, the brush paints wherever the pointer moves. Let go of `D` to pause and move elsewhere, hold it again to add more. Release `⌃⌥` to add the brushed words to the current card (look-up mode: a glowing outline around the screen and a clip tray; the mouse and `Space` still reach your apps), then brush more frames if you like. |
| **`Return` / `Enter`** *(look-up mode)* | Finish the session: translate every brushed clip as one phrase, save one card with their screenshots stacked, show the result popup, and leave look-up mode. While Muninn's own popup, Collection, or Settings window is in use, `Return` and `Esc` work there as usual and your clips are kept. |
| **`⌘S`** *(in popup)* | Save the current word, context sentence, AI translation, and highlighted screenshot to your collection. |
| **`Esc`** | Dismiss the popup, OCR overlay, or brush. In look-up mode, discard the clips. |
| **Menu Bar Icon** | Quick manual lookup, trigger **Scan Full Screen**, open **Word Collection & Export**, or open **Settings**. |

Capture mode can be switched in **Settings**: **Auto (Selection → Cursor OCR)**, **Selected Text Only**, or **Cursor OCR Only**.

Open **Settings → About Muninn** to check the installed version and build number, see the author, or visit the GitHub repository.

### OCR and corrections

- Choose **Settings → On-Device Text Recognition (OCR) → OCR Language** separately from the AI translation languages. Check **Active OCR** for the languages that Vision actually supports. If Accurate fails, restart normally to try the next compatible model. **Retest Accurate OCR on next launch** starts over with revision 3 instead.
- Cursor OCR starts with a 160 pt band and widens to 640 pt on the same frame for misses, large text and broken lines. Fast OCR skips the inverted pass on dense pages but retains it for sparse text and subtitles.
- Use **Correct OCR…** in the popup to change the recognized text and its context, then **Apply & Look Up**. This keeps the screenshot and, if this lookup just saved a card, updates that card instead of creating another. The search bar starts a separate query.
- Return in brush mode and `⌘S` in the popup save the text without waiting for translation. Images are encoded in the background; dictionary and AI results update the corresponding card even if you start another lookup. Quitting waits for saved images, not network requests.

For reproducible local speed and accuracy measurements see [the OCR benchmark](Benchmarks/README.md).

## AI Context Translation (Optional)

Muninn works offline out of the box, or you can plug in your own API key in **Settings → AI Translation & Context API** for context-aware explanations and translations into any language. The key is stored in your macOS login keychain (after installing a new build, macOS may ask once to let Muninn read it — choose **Always Allow**):

- **One-click presets**: **OpenAI** (`gpt-4o-mini`), **Gemini** (`gemini-2.5-flash`), **DeepSeek** (`deepseek-chat`), and **Local Ollama** (`llama3.2`), or any OpenAI-compatible chat completions endpoint.
- **Built-in connection tester**: Click **Test API Connection** to verify your key and model immediately.
- **Customizable prompt**: Edit the prompt template freely using placeholders:

| Placeholder | Replaced with |
| :--- | :--- |
| `{{word}}` | The looked-up word |
| `{{context}}` | The captured surrounding sentence |
| `{{contextClause}}` | The context sentence (or a fallback note if none) |
| `{{targetLanguage}}` | Source word language (e.g. `English`) |
| `{{nativeLanguage}}` | Translation language (e.g. `Chinese`, `Japanese`) |

Use **Reset** anytime to restore the default prompt.

## Anki Export

Open **Word Collection** from the menu bar to search, filter (**All / Unexported / Exported**), preview highlighted screenshots, edit any card field, and export. **Edit** on a screenshot lets you drag and scroll/pinch to zoom each picture separately, trim its edges, and — for cards brushed across several frames — choose **Stacked** or **Side by Side**; Anki gets the combined image:

| Format | Best for |
| :--- | :--- |
| **Anki Deck Package (`.apkg`)** | Double-click to import straight into Anki. Includes the `Muninn v2` card template (light & dark mode), highlighted target word in the sentence, and embedded screenshots. |
| **Anki Text Import (`.tsv`)** | Plain-text `File → Import` with Anki 2.1.54+ headers (`#separator:tab`, `#html:true`, `#deck`). |
| **CSV (`.csv`)** | Spreadsheets, Notion, or Quizlet. |
| **AnkiConnect** | One-click sync directly into a running Anki Desktop (`http://127.0.0.1:8765`). |


## Q&A

### Is it another AI slop?

Yes.

### Why does this project exist?

Because Lookupper's mac version is kinda ..... out-of-date.


### How do I know if it's safe to use?

Just throw this project to AI, I'm pretty sure it would tell you the answer.


## License

MIT — see [LICENSE](https://www.google.com/search?q=LICENSE).
