# Muninn

A native macOS menu-bar dictionary and Anki exporter. Look up a word from any app, see a translation and explanation in context, save it, and export it to Anki.

Inspired by [Lookupper for Windows](https://lookupper.com/).

## How it works

Press **⌘D** (configurable) while reading. Muninn grabs the word under your cursor or selection, pops a floating card next to the pointer, and fills in pronunciation, definitions, and — if you turn it on — a translation and a short contextual explanation from an AI of your choice.

If the text isn’t copyable (a game, an image, a scanned PDF), it falls back to on-device **Vision OCR**. From the menu bar you can also scan the whole screen and click the word you want.

**⌘S** on the card saves the word to your collection, with optional screenshot and source app. Export the collection as an Anki `.apkg`, a `.tsv` import file, a CSV, or push notes through AnkiConnect.

## Capture

- Selected text and surrounding sentence via Accessibility, with a clipboard fallback for browsers and Electron apps
- Cursor OCR when nothing is selected
- Full-screen clickable OCR overlay
- Optional screenshot of the area around the cursor (for Anki cards)

Capture mode is set in **Settings**: Auto (selection → OCR), selection only, or OCR only.

## Dictionary

Lookups are progressive so the card appears immediately:

1. Offline **macOS Dictionary Services** and lemmatization (`NaturalLanguage`)
2. Optional online EN→EN from the [Free Dictionary API](https://dictionaryapi.dev/) and Wiktionary
3. Optional **AI translation** from any OpenAI-compatible endpoint (OpenAI, Gemini, DeepSeek, or local Ollama): a short translation into a language you choose, plus a one-sentence contextual explanation. The prompt is fully customizable in Settings.

Tap the speaker on the card to hear the word (`AVSpeechSynthesizer`).

## AI translation

Enable the AI in **Settings → AI Translation & Context API**. Set the word language and the language to translate into, then pick an endpoint and model:

- **OpenAI**, **Gemini**, **DeepSeek**, or **Local Ollama** (quick-fill buttons)
- Any other OpenAI-compatible chat completions endpoint

The prompt is editable. Placeholders are filled in at lookup time:

| Placeholder | Replaced with |
| --- | --- |
| `{{word}}` | the captured token |
| `{{context}}` | the surrounding sentence |
| `{{contextClause}}` | the context sentence or a default notice |
| `{{targetLanguage}}` | word language (e.g. English) |
| `{{nativeLanguage}}` | language to translate into (e.g. Chinese, Japanese) |

Use **Reset** to restore the default prompt. The card shows the translation first, then the contextual explanation.

The AI returns JSON with `partOfSpeech`, `phonetic`, `translation`, and `explanation`. Truncated or malformed JSON is repaired or parsed field-by-field so the card never shows raw JSON.

## Collection and Anki

Saved words live locally in `~/Library/Application Support/Muninn/`. The collection window supports search, All / Unexported / Exported filters, date groups, screenshot previews, and editing of every card field.

Export formats:

| Format | Use |
| --- | --- |
| **Anki Deck Package (`.apkg`)** | Double-click to import. Includes card templates and screenshots. Front is the word, context, and screenshot; back leads with the translation. |
| **Anki Text Import (`.tsv`)** | Anki 2.1.54+ headers (`#separator:tab`, `#html:true`, `#deck`) |
| **CSV** | Spreadsheets, Notion, Quizlet |
| **AnkiConnect** | Push notes to a running Anki desktop at `http://127.0.0.1:8765` |

Already-imported Anki notes keep their old template until you re-export or update the Back template in Anki.

## Requirements

- macOS 13 Ventura or later
- Xcode Command Line Tools (`xcode-select --install`)
- No CocoaPods or third-party Swift packages

## Build

```bash
git clone https://github.com/leuas/Muninn.git
cd Muninn
chmod +x build_app.sh
./build_app.sh
open build/Muninn.app
```

Install to Applications:

```bash
cp -R build/Muninn.app /Applications/
```

The app is a menu-bar extra (no Dock icon).

## Permissions

Grant these in **System Settings → Privacy & Security**, or from **Muninn → Settings**:

1. **Accessibility** — read selected text and context from other apps (needed for ⌘D)
2. **Screen Recording** — cursor OCR, full-screen OCR, and card screenshots

