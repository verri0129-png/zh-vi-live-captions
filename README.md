# zh-vi-live-captions

**Live floating Chinese ⇄ Vietnamese captions for macOS.** Speak Chinese, and your Vietnamese colleagues read it as you talk (and the other way round).

![demo](docs/demo.gif)

*Demo rendered off-screen with made-up sentences, using the app's real caption layout code.*

[繁體中文說明在下面](#繁體中文)

## What it is for

**1. Small meetings around one computer.** A few people sit down together and read the same screen. When the Chinese speaker talks, the Vietnamese team leaders and staff read the Vietnamese translation as it appears; when a Vietnamese colleague speaks, the Chinese speaker reads the Chinese translation the same way.

**2. Presentations in a meeting room.** The caption bar floats over the slides on the projected screen, so each Vietnamese supervisor in the room can follow the slides and read the live translation at the same time; when one of them speaks Vietnamese, the Chinese presenter reads it in Chinese on that screen.

It translates in both directions. The Chinese block shows what was said in Chinese plus the Chinese translation of what was said in Vietnamese; the Vietnamese block shows what was said in Vietnamese plus the Vietnamese translation of what was said in Chinese. Original and translated text have different colours.

How the bar behaves on screen:

- It sits along the bottom of the main display, stays above ordinary windows, and lets mouse clicks pass through, so you keep driving your slides. It covers the bottom strip of whatever is behind it.
- It asks macOS to appear on every Space, including full-screen ones. The author has used it in real meetings over a full-screen PowerPoint slideshow. It was not re-tested for this public release, and other presentation software has not been tried.
- It does not let you choose a screen. It is placed once, when the app starts, on the screen macOS reports as main at that moment (normally the one you are working on). With a projector, mirror the displays first and then open the app.

**About the engine.** Soniox, still the default, is a paid API the author used as a stopgap for the first few real meetings. The goal is to move recognition and translation to free, open models as far as possible. The local Qwen3-ASR engine is a start; its translation still calls a hosted API.

This is a personal, non-commercial project. Development is paused while I look for better models.

## Features

- Two-way Chinese / Vietnamese captions in a click-through bar at the bottom of the main screen: a Chinese block and a Vietnamese block, two lines each, with original and translated text in different colours.
- Stable word-by-word layout: text grows to the right, line breaks freeze once set, and whole lines scroll up smoothly.
- Vietnamese lines break at spaces, and a syllable still being typed out is held back until it is complete.
- Mute the microphone, and choose a pickup distance (far = no filtering, the default / medium / near / very near).
- Soniox engine only: auto-stop after 10 idle minutes, to avoid paying for silence.
- Simplified → Traditional Chinese conversion (OpenCC dictionaries), plus editable correction and glossary files.
- Your own translation prompt (`translate_prompt.txt`) and your own glossary. This public version ships only a basic demo prompt and a basic way of passing the glossary to the translator; the author's own tuned version is not included.

The menu bar item is **字**; the app UI is in Traditional Chinese: 開始字幕 start (⌘S), 停止字幕 stop (⌘.), 靜音麥克風 mute (⌘M), 引擎 engine, 翻譯模型 translation model, 收音距離 pickup distance.

## Engines (choose from the menu while stopped)

| Engine (menu) | Speech recognition | Translation | Config needed |
|---|---|---|---|
| Soniox v6 (default) | Soniox (paid API) | Soniox | `soniox.env` |
| MAI | MAI-Transcribe on Azure | DeepSeek V4-Flash or Qwen-MT Flash | `mai-transcribe.env` + translator key |
| GPT live transcribe | Azure OpenAI | same as above | `mai-transcribe.env` + translator key |
| Qwen3-ASR 1.7B (local) | your own local server | same as above | local server + translator key |

These four are what is built in. The menu also offers exactly two translation models for the last three engines. Adding another engine or translation model means changing code (the `CaptionEngine` / `MTTranslator` protocols and the lists in `Sources/main.swift`).

## Roadmap

**Open models.** For the goal described under About the engine, the work includes replacing the hosted translation call in the local Qwen3-ASR engine with an open-weight model, ideally one running on your own Mac.

**More languages.** The first version focuses on Chinese and Vietnamese. Other languages are on the roadmap. Work to be done:

- Soniox session settings: `language_hints` and the translation pair (`Sources/Engines.swift`).
- Language detection: Han characters are treated as Chinese and Latin letters as Vietnamese, plus a Vietnamese-letter check on translations (`Engines.swift`, `MAIEngine.swift`, `LocalASREngine.swift`).
- Translation prompt and language parameters (`MAIEngine.swift`, `MTTranslator.swift`, `Glossary.swift`).
- Text handling: Simplified → Traditional conversion (`S2T.swift`), space-based line breaking for the second column (`CaptionFlow.swift`, `main.swift`), sentence splitting for the local engine (`LocalASREngine.swift`).
- Glossary format and tools (`zh_to_vi` / `vi_to_zh`), the two fixed columns, caption sharing fields and the Chinese-only UI.

## Build and run

Requires macOS and the Xcode Command Line Tools (`xcode-select --install`).

```bash
./build.sh                          # builds MeetingCaptionSoniox.app (ad-hoc signed)
open MeetingCaptionSoniox.app       # then use the "字" menu; allow microphone access
```

`./build.sh --install` only updates an existing copy in `/Applications`. Because of ad-hoc signing, macOS may ask for microphone permission again after a rebuild.

### API keys

Put `KEY=VALUE` files in `~/.config/zh-vi-captions/`. Never commit them.

| File | Keys |
|---|---|
| `soniox.env` | `SONIOX_API_KEY` |
| `mai-transcribe.env` | `MAI_ENDPOINT`, `MAI_KEY`, `MAI_DEPLOYMENT`; optional `OAI_DEPLOYMENT` |
| `deepinfra.env` | `DEEPINFRA_API_KEY`; optional `DEEPINFRA_MODEL` (only the models listed in the menu are accepted) |
| `dashscope.env` | `DASHSCOPE_API_KEY` (Qwen-MT Flash) |
| `caption-share.env` | optional `CAPTION_SHARE_URL`, `CAPTION_SHARE_TOKEN` (pushes captions to a web endpoint; the receiver is not included) |
| `caption-idle-min.txt` | Soniox idle auto-stop in minutes; `0` disables |

### Dictionaries and glossary

Everything in `data/` is **fake demo data**; replace it with your own.

```bash
D="$HOME/Library/Application Support/MeetingCaption"
mkdir -p "$D/opencc"
cp tools/opencc/*.txt "$D/opencc/"     # without this, Chinese stays Simplified
cp data/corrections.txt data/vi_corrections.txt data/mt_terms.json data/translate_prompt.txt soniox_context.json "$D/"
```

`translate_prompt.txt` is the translation prompt for the DeepSeek option; edit it as you like (`{target}` becomes the target language). Qwen-MT takes no prompt, only the glossary.

Soniox does not send the glossary by default. Create an empty file `soniox_context_on` in that folder to enable it.

After editing `data/glossary.json`, regenerate the context file and copy it again:

```bash
node tools/gen_soniox_context.js
cp soniox_context.json "$D/"
```

### Local Qwen3-ASR server (not included)

The app connects to `ws://127.0.0.1:8791/asr`; you provide the server.

1. Client sends `{"type":"config","sample_rate":24000,"language":null,"context":"","chunk_sec":0.5}`, then binary PCM (s16le, 24 kHz, mono), then the text `end`.
2. Server replies with JSON of type `ready` (`model`, `loaded_ms`), `partial` (`text`), `final` (`text`, `language`) or `error` (`message`), and closes after `final`.

Environment variables: `QWEN_GATE_DB` (silence gate, default -46), `QWEN_TEST_PCM` (feed a raw PCM file instead of the microphone).

## Privacy

- Audio and text go to whichever cloud services the selected engine uses.
- The app writes logs locally: `~/Library/Logs/MeetingCaptionSoniox.log` and `~/Library/Logs/MeetingCaptionSoniox-shots/` (caption state kept 8 hours, plus the latest 40 panel images). The log can contain fragments of recognised text. The MAI and GPT engines also write a per-sentence transcript `audit-YYYYMMDD.jsonl` in the shots folder, which is not deleted automatically. Delete these if your meetings are sensitive, and tell participants.

## Developer tools

- `tools/mai-probe/` — run the real MAI pipeline from an audio file:
  `swiftc -O -o /tmp/mai-probe tools/mai-probe/main.swift Sources/{MAIEngine,Engines,CaptionFlow,Glossary,S2T,MTTranslator,IdleWatchdog}.swift -framework AppKit -framework AVFoundation`
- `tools/render_demo.swift` — re-render the demo images:
  `swiftc -o /tmp/render-demo tools/render_demo.swift Sources/CaptionFlow.swift Sources/CaptionColumnView.swift -framework AppKit && /tmp/render-demo docs`

## License

MIT ([LICENSE](LICENSE)). The OpenCC dictionaries in `tools/opencc/` are Apache-2.0 ([details](tools/opencc/README.md)).

---

## 繁體中文

**macOS 即時懸浮中越翻譯字幕。** 你說中文，越南同事邊聽邊看到越南文；反向也可以。

**兩個主要用途**

**1. 幾個人的小型會議，看同一台電腦。** 大家看同一個螢幕：中文講者說話時，越南同事邊聽邊讀越南文翻譯；越南同事說越南文時，中文講者同樣邊聽邊讀中文翻譯。

**2. 會議室簡報。** 字幕列浮在投影的簡報畫面上，台下的越南主管邊看簡報邊讀即時翻譯；他們用越南文發言時，中文講者在同一畫面讀中文翻譯。

翻譯是雙向的。中文區顯示中文原話，以及越南文發言的中文譯文；越南文區顯示越南文原話，以及中文發言的越南文譯文。原文和譯文用不同顏色。

字幕列在畫面上的行為：

- 固定在主螢幕最下方，浮在一般視窗之上，滑鼠點擊會穿過去，照常操作簡報；它會蓋住底下那一條畫面。
- 有向 macOS 要求在所有桌面（含全螢幕）都顯示。作者在實際會議裡，用 PowerPoint 全螢幕放映時用過；這次公開版沒有重新測一次；其他簡報軟體沒試過。
- 不能指定螢幕。位置只在 App 啟動時決定一次，放在 macOS 當下認定的主螢幕（通常是你正在操作的那個）；接投影機請先設成鏡像輸出，再開 App。

**關於引擎**：Soniox（目前仍是預設）是作者前幾次實際開會時暫時用的付費 API；目標是把辨識和翻譯盡量換成免費、開源的模型。本機 Qwen3-ASR 引擎是起步，它的翻譯仍呼叫雲端 API。

**功能**：雙向中越字幕（中文區與越南文區各兩行，原文與譯文用顏色區分）、逐字穩定排版（斷行點凍結、整行上推）、越南文在空白處換行、麥克風靜音與收音距離、閒置 10 分鐘自動停止（只有 Soniox 引擎）、簡轉繁與可自訂的修正表／詞庫／翻譯提示詞。公開版附的是基本示範提示詞與基本的詞庫帶入，作者自己調過的版本不在裡面。

**引擎（停止時可從選單切換）**：Soniox v6（預設，付費 API）、MAI、GPT live transcribe、本機 Qwen3-ASR 1.7B（服務要自己架，本 repo 不含）。內建就這四種，後三種的翻譯模型也只有選單上兩個；要再加別的得改程式。

**Roadmap**

**開源模型**：為了達成「關於引擎」的目標，要做的工作包括把本機 Qwen3-ASR 引擎呼叫雲端 API 的翻譯換成開源模型，最好能在自己的 Mac 上跑。

**更多語言**：第一版先做中文與越南文，其他語言在 roadmap 上。要做的工作：

- Soniox 的語言設定（`Engines.swift`）。
- 語言判斷（目前漢字視為中文、拉丁字母視為越南文）。
- 翻譯提示詞與語言參數。
- 簡轉繁、依空白斷行、本機引擎的切句。
- 詞庫格式（`zh_to_vi`／`vi_to_zh`）、固定的兩欄、字幕分享欄位與中文介面。

**編譯與執行**

```bash
./build.sh
open MeetingCaptionSoniox.app
```

選單列點「字」→「開始字幕」。金鑰放 `~/.config/zh-vi-captions/`，檔名與詞庫安裝方式見上面英文段。`data/` 內全是**假的示範資料**。

**隱私提醒**：聲音與文字會送到所選引擎的雲端服務；本機也會寫 log（MAI 類引擎含逐句原文與譯文），敏感會議請事後刪除並事先告知與會者。

**授權**：MIT；`tools/opencc/` 的字典為 OpenCC 的 Apache-2.0。
