# Logging

**English** · [Türkçe](tr/logging.md)

The log is in `~/Library/Containers/<bundle id>/Data/Library/Logs/Events/`, in files named `events-YYYY-MM-DD-NNN.jsonl`. The folder has mode `0700`, the files `0600`. A new file starts at 5 MB or on a new day (UTC), and files are kept for 14 days. Both can be changed in Settings. To see one operation: `scripts/trace.sh <traceId>`.

Every text value comes from a closed enum (`Vocabulary.swift`). There is no field that could hold a file name, a path or content. Adding a field is a privacy decision.

## Events

| Event | Level | Message | Notes |
|---|---|---|---|
| `app.started` | INFO | Application started |  |
| `settings.language_changed` | INFO | Interface language was changed |  |
| `settings.history_changed` | INFO | History was switched on or off |  |
| `settings.log_changed` | INFO | Size or storage time of the log was changed |  |
| `settings.login_item_changed` | INFO | Opening at login was switched on or off |  |
| `settings.login_item_failed` | WARN | The system did not change whether the application opens at login | Look at System Settings → General → Login Items |
| `wheel.opened` | INFO | Wheel was opened | The trace begins here. `wheel` names the wheel |
| `wheel.dismissed` | INFO | Wheel was closed without a choice |  |
| `paste.rejected` | INFO | Clipboard content was not accepted | `errorCode` gives the reason. Without a code the user did not choose a folder |
| `operation.started` | INFO | User operation started | `jobCount` is the number of files |
| `operation.finished` | INFO | User operation finished | The counts give the results. If `failedCount` is not zero, look at the result events of the jobs |
| `conversion.started` | INFO | File conversion started |  |
| `conversion.completed` | INFO | File conversion completed |  |
| `conversion.failed` | ERROR | File conversion failed | `errorCode` gives the reason |
| `conversion.cancelled` | INFO | File conversion was cancelled |  |
| `action.started` | INFO | File action started | `action` names the action |
| `action.completed` | INFO | File action completed | For AirDrop this only means that the files were handed to macOS, which gives the same answer when its window is cancelled |
| `action.failed` | ERROR | File action failed | `errorCode` gives the reason |
| `action.cancelled` | INFO | File action was cancelled |  |
| `tool.started` | INFO | Tool run started | `tool` names the tool |
| `tool.completed` | INFO | Tool run completed |  |
| `tool.failed` | ERROR | Tool run failed | `errorCode` gives the reason |
| `tool.cancelled` | INFO | Tool run was cancelled |  |
| `preview.started` | INFO | Preview started |  |
| `preview.completed` | INFO | Preview completed |  |
| `preview.failed` | ERROR | Preview failed | `errorCode` gives the reason |
| `preview.cancelled` | INFO | Preview was cancelled |  |
| `library.read_failed` | WARN | History could not be read and starts empty | The file may be damaged or come from an older version |
| `library.write_failed` | WARN | History could not be saved | Check disk space and the permissions of the container |
| `step.finished` | INFO | Step finished | Carries `step` and `outcome`. The first `rejected` or `failed` step is where the problem is |
| `storage.stale_files_removed` | INFO | Temporary files left by an earlier run were removed | If this is frequent, look for crashes |
| `storage.stale_files_failed` | WARN | Temporary files left by an earlier run could not be removed | Check the permissions of the container |
| `service.event_rejected` | WARN | A log event from the service was rejected because it was not valid for this job | The versions may differ, or the service may be compromised. Examine the file |
| `log.records_dropped` | WARN | Earlier log records could not be written and were dropped | `recordCount` is their number. Check disk space and folder permissions |

Every job ends with exactly one result event: `completed`, `failed` or `cancelled`.

## Steps

| Step | Where | Message |
|---|---|---|
| `input.scan` | App | Dropped folders were searched for files |
| `input.open` | App | Source file was opened read-only |
| `xpc.request` | App | Service request finished |
| `input.snapshot` | Service | Service took a private copy of the source |
| `input.validate` | Service | File content was checked against the declared type |
| `convert` | Service | Content was converted to the output format |
| `output.verify` | Service | Output was reopened and checked |
| `output.authorize` | App | Permission to write to a destination folder was checked |
| `output.commit` | App | Output was placed in the destination folder |
| `action.perform` | App | File action was handed to the system |
| `file.move` | App | File was moved to the destination folder |
| `preview.render` | Service | Preview picture was drawn |
| `tool.apply` | Service | Tool was applied to a private copy of the source |

`outcome` is `ok`, `rejected` (the input was refused on purpose), `failed` or `cancelled`.

## Error codes

Codes are permanent and are never used again for something else.

| Code | Message in the log | Text in the app |
|---|---|---|
| `INPUT_OPEN_FAILED` | Source file could not be opened for reading | The file could not be opened. Check that it still exists and that you can read it. |
| `INPUT_SYMLINK_REJECTED` | Source was rejected because it is a symbolic link | This is a symbolic link. Use the original file instead. |
| `INPUT_NOT_REGULAR_FILE` | Source was rejected because it is not a regular file | This item is not a regular file. |
| `INPUT_EMPTY` | Source was rejected because it is empty | The file is empty. |
| `INPUT_TOO_LARGE` | Source was rejected because it exceeds the size limit for its type | The file is over the size limit for its type. |
| `INPUT_TYPE_UNSUPPORTED` | Source was rejected because its type is not supported | This file type is not supported. |
| `INPUT_TYPE_MISMATCH` | Source was rejected because its content does not match its extension | The content of the file does not match its extension. |
| `INPUT_TOO_MANY_FILES` | Source was rejected because the operation has too many files | There are too many files. Select fewer files at once. |
| `INPUT_TOO_MANY_PIXELS` | Source was rejected because the image has too many pixels | The image has too many pixels. |
| `INPUT_DAMAGED` | Source was rejected because its content is damaged or incomplete | The file is damaged or incomplete. |
| `INPUT_TOO_MANY_PAGES` | Source was rejected because it has too many pages | The file has too many pages. |
| `INPUT_TOO_LONG` | Source was rejected because its playing time exceeds the limit | The recording is too long. |
| `INPUT_ARCHIVE_UNSAFE` | Source was rejected because its internal archive or XML has an unsafe structure | The file was refused because its internal structure is unsafe. |
| `INPUT_ENCODING_UNSUPPORTED` | Source was rejected because its text is neither UTF-8 nor UTF-16 | The text encoding is not supported. Save the file as UTF-8 and try again. |
| `INPUT_PROTECTED` | Source was rejected because it is encrypted or copying is not allowed | The file is protected against copying or encrypted. |
| `INPUT_EXTERNAL_REFERENCE` | Source was rejected because its content is stored in another file | This movie does not contain its own content but points to another file. Export it as a complete movie first. |
| `INPUT_NO_TEXT` | Source was rejected because no text was found in it | No text was found in the file. |
| `INPUT_NO_AUDIO` | Source was rejected because it has no audio | The video has no sound. |
| `INPUT_CODEC_UNSUPPORTED` | Source was rejected because its picture or sound uses a codec that macOS cannot decode | This Mac cannot read the video or audio format used inside the file. |
| `PDF_PASSWORD_REQUIRED` | PDF could not be opened because it is password protected | The PDF is protected with a password. |
| `PASTE_CONCEALED` | Clipboard content is marked as confidential or temporary by its app | The app that copied it marked it as confidential or temporary, for example a password. |
| `PASTE_EMPTY` | Clipboard has no files, image or text | The clipboard has no files, image or text. |
| `CONVERSION_UNSUPPORTED` | This combination of input and output format is not supported | This file cannot be converted to the chosen format. |
| `CONVERSION_FAILED` | The converter could not produce the output | The file could not be converted. |
| `OUTPUT_INVALID` | Output was discarded because it could not be reopened correctly | The result was discarded because it was not valid. |
| `INPUT_SNAPSHOT_FAILED` | Service could not copy the source into its private folder | The file could not be prepared for processing. |
| `TEMP_FOLDER_FAILED` | Private temporary folder could not be created | A temporary folder could not be created or cleaned up. |
| `DISK_FULL` | There is not enough free disk space to finish | There is not enough free disk space. |
| `OUTPUT_FOLDER_DENIED` | Writing to the destination folder is not permitted | The app is not allowed to write to this folder. |
| `OUTPUT_NAME_UNAVAILABLE` | No free file name was found in the destination folder | No free file name was found in the folder. |
| `OUTPUT_WRITE_FAILED` | Output could not be written to the destination folder | The result could not be written to the folder. |
| `OUTPUT_TOO_LARGE` | Output exceeded the size limit | The result is over the size limit. |
| `OUTPUT_QUARANTINE_MISSING` | Output was discarded because the quarantine mark of the source could not be kept | The result was discarded because its download security mark could not be kept. |
| `MOVE_DESTINATION_INVALID` | File is already in the chosen folder, or a folder was moved into itself | The item is already in this folder, or a folder cannot be moved into itself. |
| `MOVE_FOLDER_UNSUPPORTED` | Folders can only be moved within the same volume | Folders cannot be moved to another disk. Copy the folder in Finder instead. |
| `MOVE_SOURCE_CHANGED` | Source changed while it was moved, so it was left in place | The file changed while it was being moved, so it was left in place. |
| `MOVE_SOURCE_DENIED` | Source could not be removed from its folder, so it was left in place | The file could not be removed from its folder, so it was left in place. |
| `CLIPBOARD_WRITE_FAILED` | The system did not accept the content for the clipboard | The clipboard did not accept the content. Try again. |
| `AIRDROP_FAILED` | AirDrop is not available or did not send the files | AirDrop is not available or could not send the files. |
| `TERMINAL_FAILED` | The folder could not be opened in Terminal | The folder could not be opened in Terminal. |
| `PREVIEW_UNAVAILABLE` | This file type has no preview or the file is too large for one | There is no preview for this file. |
| `TOOL_PLAN_INVALID` | The settings of the tool are outside the allowed limits | These settings are outside the allowed range. |
| `PDF_PASSWORD_WRONG` | PDF could not be opened because the password is wrong | That password does not open this PDF. |
| `PAGE_OUT_OF_RANGE` | The document does not have all of the requested pages | The document does not have all of these pages. |
| `TIME_OUT_OF_RANGE` | The recording does not have the requested time | The recording does not have this time. |
| `METADATA_UNSUPPORTED` | This file type cannot hold the requested description | This file type cannot hold these details. |
| `QR_NOT_FOUND` | No QR code was found in the picture | No QR code was found in this picture. |
| `COMPRESSION_NO_GAIN` | The compressed file would not be smaller than the source | This file is already small. Compressing it would not save space. |
| `COMPRESSION_TARGET_UNREACHABLE` | The requested file size is too small for this content | The file cannot be made this small. Choose a larger target size. |
| `SERVICE_CRASHED` | Conversion service stopped before it finished | Processing stopped unexpectedly. The original file was not changed. |
| `SERVICE_TIMEOUT` | Conversion service did not finish within the time limit | Processing took too long and was stopped. |
| `SERVICE_PROTOCOL_ERROR` | Conversion service sent or received an invalid message | Parts of the app could not communicate. Try reopening the app. |
| `INTERNAL_ERROR` | An unexpected internal error stopped the job | An unexpected error occurred. The original file was not changed. |
