# Ideas for OCR, 22 December 2026

New functions and better old ones, best first, from reading the app and the decisions about it; no complaints were
gathered for this one. Three are drafted, each on its own branch from main `79a5969`.

OCR reads the characters well; what a person still does by hand comes after the paste: taking out line breaks, putting
back indentation. So the first ideas are about the shape of the text, decided from the picture and never by a setting.

## Drafted

1. **A wrapped paragraph is copied as one paragraph** (`draft/paragraphs`). Line breaks the page put in go; the ones of a
   list, a poem, an address or code stay.
   - Helps: everyone who copies prose from a picture, a PDF or a video, at nearly every use.
   - Costs: one new file, about 130 lines; no control.
   - Could go wrong: a list in lower case that fills its width is joined; a balanced headline stays broken. In doubt
     the break stays. Scripts that count lines from `ocr-cli` see fewer.
2. **Code and terminal text keep their columns** (`draft/code`). Indentation, aligned tables and blank lines come back
   wherever the font has one width.
   - Helps: people who copy code or terminal output from a video, a call or a screenshot, often several times a day;
     Python and YAML mean nothing without it.
   - Costs: one new file, about 105 lines; no control.
   - Could go wrong: it rests on how exactly Vision places single words, which has to be seen on a Mac. Where it isn't
     sure, the text comes as it does today.
3. **A selection with no text says so** (`draft/no-text-sound`). The Mac's alert sound, so an old clipboard isn't pasted
   by mistake.
   - Helps: everyone, now and then.
   - Costs: a few lines; no control.
   - Could go wrong: a sound in a quiet room; it follows the system's alert volume.

Drafts 1 and 2 change the same lines of `textFor`. Taken together, the columns are asked first and the paragraphs get
what is left: `inColumns(…) ?? paragraphs(…)`.

## Next

4. **Tables and side-by-side values row by row, as in Pixlift.** Pixlift has read tables this way since 0.6, with tabs between
   the cells; OCR still reads them column by column.
   - Helps: whoever copies a table, a receipt or a form; it pastes into a spreadsheet as it is.
   - Costs: the code exists and is measured; it is a port, and one more part to keep in step. macOS 26 and later only.
   - Could go wrong: little that Pixlift hasn't met already.
5. **Pictures and scans from Finder: «Copy Text» in the right-click menu.** The system's own Services menu, on a picture or
   a PDF without text.
   - Helps: people with scans and saved screenshots, weekly; today only `ocr-cli` reads a file.
   - Costs: an entry in Info.plist and about 40 lines; nothing in the window. macOS shows it under Services, where it can
     also be given a key.
   - Could go wrong: a PDF of 300 pages needs a limit or a way to stop.
6. **⌘V waits for the text.** Pasting in the half second before the text is ready gives the new text, not the old clipboard:
   the clipboard gets a promise at once and the text when asked.
   - Helps: quick hands, daily. No other app is known to me to do it.
   - Costs: about 50 lines, and the old contents must come back when nothing was read.
   - Could go wrong: clipboard managers ask at once and would wait too; and contents that can't be put back whole are
     lost. Not to be built before that is solved.
7. **A link broken over two lines comes back whole.** The same for a long file path or a key in a narrow window.
   - Helps: people who copy addresses from videos and slides, weekly.
   - Costs: about 40 lines beside draft 1: the line is full, and the next goes on without a space.
   - Could go wrong: a wrong join gives a wrong address, so only where the line is full to the last character.
8. **Rotated text.** A page photographed sideways, a label along a chart: when almost nothing is read, the picture is tried
   turned by 90° each way, and the best reading wins.
   - Helps: rarely, but then there is no other way.
   - Costs: about 30 lines, and up to two more readings only when the first found next to nothing.
   - Could go wrong: noise read out of a picture without text; it must beat the straight reading clearly.
9. **`ocr-cli --json`: every line with its place.** For scripts and agents that have to click or crop what they read.
   - Helps: a few people, much.
   - Costs: about 30 lines in the command line.
   - Could go wrong: a format to be kept.
10. **`ocr-cli -`: a picture from a pipe.** `pngpaste - | ocr-cli -`.
    - Helps: the same few.
    - Costs: about 10 lines.
    - Could go wrong: nothing much.

## Left out

- **A switch «keep line breaks».** Others have it. The picture tells which breaks matter, and a switch is wrong half the time.
- **A history of what was read, a window with the text to correct, translation, reading aloud.** Other apps' work: a
  clipboard manager's, an editor's, the system's.
- **A choice of language.** Vision finds it line by line, and with that on a list changes nothing (measured).
- **A thumbnail or a banner after every reading.** It worked, and the text is where it should be; only a failure needs a sign.
