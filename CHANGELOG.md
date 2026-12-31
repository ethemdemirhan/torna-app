# Changelog

All notable changes are listed here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow [Semantic Versioning](https://semver.org).

## [0.1.5] - 2026-12-31

### Changed

- **Quit** in the Dock closes the windows and removes the Dock icon, but the app stays in the menu bar. **Quit** in the app's menus still ends it

## [0.1.4] - 2026-12-27

### Added

- Every column of the log can be sorted

### Changed

- The log opens with the newest event on top

## [0.1.3] - 2026-12-27

### Fixed

- The list covered part of the question for access to a folder, so a conversion could seem to wait for nothing

## [0.1.2] - 2026-12-27

### Changed

- When a scanned PDF waits for the text recognition of macOS, the list says so

### Fixed

- The wheel opened empty and filled only after the pointer moved

## [0.1.1] - 2026-12-26

### Changed

- Shift, Command and Control open no wheel while files are dragged off the shelf. **Convert…** and **Tools…** stay in the menu of a right click

### Fixed

- On macOS 27.3 the conversion of a movie that cannot be decoded never ended. It now ends with an error

## [0.1.0] - 2026-12-24

First public version.

### Added

- Wheel that opens while files are dragged: Shift converts, Command opens tools, Control runs file actions
- Conversion of pictures, documents, tables, subtitles, sound, movies and archives
- 22 tools, with a preview and undo where a result is edited
- Shelf whose files can be converted together, history of the last 50 operations, and pasting with Command+V
- Separate sandboxed service for everything that reads the content of a file
- Local log without file names, paths or content, and an export for support
- English and Turkish interface, keyboard and VoiceOver support
