---
name: ocr
description: "Extracts text (or QR code payloads) from local image files offline using Apple Vision via ocr-cli. Use when running offline OCR on screenshots, scans, or images on a Mac with OCR installed, or customizing OCR."
license: MIT
compatibility: "Apple silicon Mac with OCR installed (brew install geragarazagh/tap/ocr or /Applications/OCR.app)."
---

# OCR

Runs Apple Vision offline text and QR-code recognition on local image files via `ocr-cli` (no Screen Recording permission needed for local files).

## Locate the CLI

Check in order; use the first that exits 0. Use `--help`, never `--version`, and read the app's version from its Info.plist before running its binary: OCR before 0.5 has no command line at all, so it takes every flag (`--help` and `--version` alike) as a plain start and opens its window instead of failing.

```sh
ocr-cli --help
defaults read /Applications/OCR.app/Contents/Info CFBundleShortVersionString
/Applications/OCR.app/Contents/MacOS/OCR --help
```

`ocr-cli` exists only in versions that have the command line, so it is safe to try first. Run the third line only if the second prints 0.5 or newer; if it prints an older version, tell the user once to update OCR (Check for Updates… in its window, shown when the app is opened again, or `brew upgrade --cask geragarazagh/tap/ocr`) and stop. If none works, tell the user how to install it (`brew install geragarazagh/tap/ocr`) and stop.

## Common tasks

1. **Extract text from image files** (`-q` omits timing lines on stderr):
   ```sh
   ocr-cli -q screenshot.png
   ocr-cli -q page1.png page2.png
   ```
   Several files: each text starts with `==> PATH <==`; exit 1 if any file fails. An image with no text but a QR or barcode gives its payload. A TIFF gives all its pages, a blank line between them.
   The text is not line for line as in the picture: a wrapped paragraph comes as one line, its page hyphens taken out (in doubt a line break stays, so not every line break is the author's; a compound cut at its own hyphen may lose the hyphen, most of all in a language macOS has no dictionary for); code, terminal text and tables in a font of one width keep their columns by spaces.
   The app binary itself takes the same arguments: `/Applications/OCR.app/Contents/MacOS/OCR -q screenshot.png`.
2. **Run Vision self-test** (when it fails, Vision's model cache is deleted and rebuilt, up to 3 tries, which can take minutes; exit 1 if it still fails):
   ```sh
   ocr-cli --selftest
   ```
3. **Check status**:
   ```sh
   ocr-cli status --json
   ```
   `screenAccess` is this terminal's Screen Recording grant, not OCR's own.

## Rebuilding from source

Clone `https://github.com/geragarazagh/ocr`, read `AGENTS.md`, edit `main.swift`, and run `./build` (requires only Xcode Command Line Tools for ad-hoc builds).
