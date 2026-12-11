# CodeStats.macos

macOS (Nextpad++) port of the **Code::Stats** plugin for Notepad++.

[Code::Stats](https://codestats.net) is a free, gamified stats-tracking service
for programmers. This plugin tracks your editing activity per programming
language, accumulates "XP" per language, and periodically sends a *pulse* to the
Code::Stats API so your profile levels up as you write code in Nextpad++.

The original plugin is written in C#/.NET by **p0358**
(<https://github.com/p0358/notepadpp-CodeStats>, BSD 3-Clause), itself based on
notepadpp-WakaTime. This is a faithful reimplementation in C++/Objective-C++;
the **feature and behaviour are ported, not the .NET code** (the original is not
compiled).

## What it does

- **Counts XP per language.** Once Nextpad++ has finished loading
  (`NPPN_READY`), every character you type counts as **1 XP** (Scintilla
  `SCN_CHARADDED`), and every user-initiated delete counts as **1 XP**
  (`SCN_MODIFIED` with `SC_PERFORMED_USER | SC_MOD_DELETETEXT`). Activity during
  startup file-loading is *not* counted — exactly like the original.
- **Maps the current language to a Code::Stats language name** using the bundled
  `extension_mapping.json` (by file extension) and/or the editor's lexer
  language (canonical Notepad++ `L_*` ids via `NPPM_GETCURRENTLANGTYPE`). You
  can also supply a custom mapping. The detection order is configurable.
- **Sends pulses** to `https://codestats.net/api/my/pulses` with header
  `X-API-Token`, JSON body `{"coded_at": …, "xps": [{"language": …, "xp": …}, …]}`.
  A pulse is sent at most every 10 seconds, after a short idle, batching all the
  XP accumulated meanwhile (same cadence/debounce as the original).
- **Survives restarts.** Unsent pulses are dumped to disk on shutdown and
  restored on the next launch, so no XP is lost if the network was down.

## Setup

1. Open **Plugins → Code::Stats → Code::Stats settings**.
2. Paste your API token from <https://codestats.net/my/machines> and click
   **Save**. (On first run, the settings window opens automatically if no token
   is set.)
3. Just keep editing — your XP is tracked and pulsed automatically. Check
   <https://codestats.net> to see your stats.

## Settings

The settings dialog (a native AppKit panel) edits the same `CodeStats.ini` keys
as the Windows plugin, stored in the Nextpad++ plugins config directory:

- **API token** — your machine token (`X-API-Token`).
- **API URL** — only change this to target another Code::Stats instance (beta /
  private). Clear it and Save to restore the default.
- **Proxy** — optional `host:port`.
- **Send anonymous usage statistics** — opt-out; off disables the one-time
  per-launch usage ping.
- **Language detection** — toggle extension mapping / lexer language / custom
  mapping and set which has priority.

A custom mapping can be placed at
`…/plugins/Config/CodeStatsCustomExtensionMapping.json` (a flat JSON object of
`"extension": "Code::Stats language name"`).

## macOS notes / differences from Windows

- The live status-bar counter **is** ported: `✎C::S <n> | <language>` appears
  in the host's middle status-bar field, updated on every counted keystroke,
  on language change and on tab switch. One difference: Windows appends the
  editor's document-type description (`NPPM_GETLANGUAGEDESC`), which this host
  does not implement — the macOS build appends the **Code::Stats language the
  XP is credited to** instead (arguably more informative). The counter is also
  available via **Plugins → Code::Stats → Show status** and in the settings
  window title.
- The original fetched an updated `extension_mapping.json` and ran a plugin
  self-update version check over the network on each launch. These are
  non-essential and are omitted; the bundled `extension_mapping.json` is used
  (byte-identical to the Windows resource) and plugin updates come through
  Plugins Admin.
- Transport is `NSURLSession` (replacing .NET `HttpClient`/`WebClient`).
- `toolbar.png` / `toolbar_dark.png` are 60×60 with a transparent background
  (generated from the bundled Code::Stats logo), so the host's optional
  toolbar-icon colorization tints the glyph correctly.

## Building

```sh
cmake -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build -j
cmake --install build      # installs into the Nextpad++ plugins dir
```

Produces a universal (`arm64` + `x86_64`) `CodeStats.dylib`. Ship it together
with `toolbar.png` / `toolbar_dark.png` (at the plugin root) and
`resources/extension_mapping.json`.

## License

BSD 3-Clause (same as the original). See `LICENSE`. The Code::Stats logo is
CC BY-NC 4.0 © Mikko Ahlroth. Original authors are credited in
`resources/AUTHORS`.
