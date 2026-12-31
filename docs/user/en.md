# User guide

## Installation

1. Open the disk image (`.dmg`) and drag the app to **Applications**. Any other folder works too, for example one in your home folder.
2. Open the app. The first time, macOS says that it could not verify it: allow it in **System Settings → Privacy & Security → Open Anyway**. An icon appears in the menu bar. The app stays there when you close its window or choose **Quit** in the Dock. To end it, choose **Quit** in the menu of that icon.
3. For another language: **Settings → General → Language**.

To remove it, quit the app and move it to the Trash. Settings, history and log stay in the app's own folder in `~/Library/Containers`.

## Converting

1. Start dragging files or a folder in Finder.
2. Hold **Shift** while you drag. A wheel opens around the pointer.
3. Drop on a format. To change your mind, drop on **Cancel** in the middle.

The result is saved next to the original. The first time, the app asks for access to that folder. If a file with the same name exists, the new name gets a number.

| Key | Wheel |
|---|---|
| Shift | Convert |
| Control | File action: AirDrop, Shelf, Copy, Copy Path, Terminal, Move |
| Command | Tool: Crop, Compress, Merge, Split, Redact, Trim and more |

It also works without dragging: **File → Choose Files…**, or paste files, a picture or text into the main window with Command+V. The wheel works with the arrow keys and VoiceOver too.

## Formats

| Kind | Reads | Writes |
|---|---|---|
| Picture | JPG, PNG, HEIC, TIFF, BMP, WEBP, AVIF, GIF, SVG | JPG, PNG, HEIC, TIFF, BMP, WEBP, AVIF, PDF |
| Document | PDF, DOCX, TXT, MD, RTF, RTFD, HTML, EPUB, PAGES, PPTX, PPT | PDF, DOCX, TXT, MD, RTF, HTML, EPUB; from PDF also XLSX and PPTX |
| Table | XLSX, XLS, ODS, CSV, TSV | XLSX, ODS, CSV, TSV, PDF |
| Subtitles | SRT, VTT | SRT, VTT |
| Sound | WAV, M4A, AIFF, MP3, FLAC, OGG, OPUS | the same (OGG holds Opus) |
| Movie | MOV, MP4, MKV, WEBM, AVI | MOV, MP4, MKV, GIF, M4A, MP3 |
| Archive | ZIP, TAR, GZ | ZIP, TAR, GZ |

The wheel shows only what is possible for the files you chose. When something could not be carried over, such as a footnote, a formula or a second sound track, the result says so.

## Good to know

- **From PDF to Office:** Text and basic structure are transferred, not the layout. Scanned pages and pages without a table can become pictures.
- **PAGES:** Only the preview inside the file is used. Sometimes that is just the first page.
- **Redact:** Use **Solid black** for secrets. Blurred or pixelated areas can sometimes be recovered. The file name stays the same.
- **Location:** The app tells you when a photo contains its location. The **Metadata** tool removes it.
- **Shelf:** Keeps files at hand for a while. They stay where they are, and the shelf empties when you quit. Collect files from several folders, then drag them out together. Shift, Command and Control open no wheel for files dragged off the shelf. To convert or edit them, right-click and choose **Convert…** or **Tools…** Results are saved next to their originals and also appear on the shelf, so you can drag them on to the folder you want.
- **AirDrop:** macOS does the transfer. The app itself cannot connect to a network.

## Settings

- **General:** language, appearance, open at login, history, age and size of the log
- **Results:** folder for results, folder for pasted content, quality per format
- **Wheel:** keys, wheel size, the slices you want to see

## Troubleshooting

| Problem | What to do |
|---|---|
| The wheel does not open | Start dragging first, then press the key. Hold only one key. The app has to be running in the menu bar. In Settings → Wheel the key must not be **Off** |
| Dropping with Command moved the file | Finder uses Command to move. Drop the file on the wheel, not beside it |
| "Damaged" or "type does not match" | The content does not match the extension, or a part is missing. Get the file again |
| It asks for the folder again | The folder may have moved, or the disk changed. Allow it once more |
| PDF with a password | You are asked for it, and it is not stored. The new file opens without a password |
| MKV or WEBM does not convert | This Mac may not support the codec, for example VP8, or AV1 without hardware support |
| The first scanned PDF takes a minute or more | macOS prepares its text recognition for the app once, and possibly again after an update. Later scans take seconds |
| A conversion waited for a long time | The service is stopped when a file is too heavy or damaged, and you see an error. The next file is not affected but may start a few seconds later |
| It does not open at login | Allow it in System Settings → General → Login Items |
| macOS refuses to open the app | The app is not notarized by Apple. If you downloaded it from the project's GitHub page, choose **System Settings → Privacy & Security → Open Anyway** |

When you ask for help, send the **Error code** and the **Trace ID** from the error window. The file from **Window → Show Log → Export Diagnostics…** contains no file names, paths or content, and you see all of it before you save.
