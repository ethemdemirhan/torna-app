/// Closed vocabularies. Every text value in a log line comes from one of these enums,
/// so a file name, path or document text has no way into the log.

public enum LogLevel: String, Sendable, Codable, CaseIterable, Comparable {
    case debug = "DEBUG", info = "INFO", warn = "WARN", error = "ERROR"

    private var rank: Int {
        switch self {
        case .debug: 0
        case .info: 1
        case .warn: 2
        case .error: 3
        }
    }

    public static func < (left: LogLevel, right: LogLevel) -> Bool { left.rank < right.rank }
}

public enum LogComponent: String, Sendable, Codable, CaseIterable {
    case app = "App"
    case wheel = "App.Wheel"
    case jobRunner = "Core.JobRunner"
    case serviceClient = "ServiceBridge.Client"
    case intake = "Converters.Intake"
    case image = "Converters.Image"
    case document = "Converters.Document"
    case pdf = "Converters.PDF"
    case media = "Converters.Media"
    case clipboard = "App.Clipboard"
    case library = "App.Library"
    case fileActions = "App.FileActions"
    case archive = "Converters.Archive"
    case serviceOutput = "Converters.Output"
    case fileAccess = "Security.FileAccess"
    case validation = "Security.Validation"
    case folderAccess = "Security.FolderAccess"
    case fileCommit = "Security.FileCommit"
    case observability = "Observability"

    /// Components allowed to report from inside the conversion service.
    public var runsInService: Bool { [.intake, .image, .document, .pdf, .media, .archive, .serviceOutput, .validation].contains(self) }
}

public enum LogStep: String, Sendable, Codable, CaseIterable {
    case inputScan = "input.scan"
    case inputOpen = "input.open"
    case serviceRequest = "xpc.request"
    case inputSnapshot = "input.snapshot"
    case inputValidate = "input.validate"
    case convert
    case outputVerify = "output.verify"
    case outputAuthorize = "output.authorize"
    case outputCommit = "output.commit"
    case actionPerform = "action.perform"
    case fileMove = "file.move"
    case previewRender = "preview.render"
    case toolApply = "tool.apply"

    var message: String {
        switch self {
        case .inputScan: "Dropped folders were searched for files"
        case .inputOpen: "Source file was opened read-only"
        case .serviceRequest: "Service request finished"
        case .inputSnapshot: "Service took a private copy of the source"
        case .inputValidate: "File content was checked against the declared type"
        case .convert: "Content was converted to the output format"
        case .outputVerify: "Output was reopened and checked"
        case .outputAuthorize: "Permission to write to a destination folder was checked"
        case .outputCommit: "Output was placed in the destination folder"
        case .actionPerform: "File action was handed to the system"
        case .fileMove: "File was moved to the destination folder"
        case .previewRender: "Preview picture was drawn"
        case .toolApply: "Tool was applied to a private copy of the source"
        }
    }
}

public enum LogOutcome: String, Sendable, Codable, CaseIterable {
    case ok, rejected, failed, cancelled
}

/// What the Actions wheel offers.
public enum FileAction: String, Sendable, Codable, CaseIterable {
    case airDrop = "airdrop", shelf, copy, move
    case copyPath = "copy_path"
    case terminal
}

/// What the Tools wheel offers. Tools never change the original file.
public enum Tool: String, Sendable, Codable, CaseIterable {
    case compress, metadata, edit, crop, annotate, frame, collage, redact
    case imagesToPDF = "images_to_pdf"
    case merge, split, organize
    case trim, speed, join, snapshot, mute, normalize, channels
    case audioToVideo = "audio_to_video"
    case extractArchive = "extract_archive"
    case readQR = "read_qr"
}

public enum WheelKind: String, Sendable, Codable, CaseIterable { case convert, tools, actions }

/// First format group. Raw values are the canonical file extensions.
public enum FileFormat: String, Sendable, Codable, CaseIterable {
    case jpg, png, heic, tiff, bmp, pdf, docx, txt, md, mov, mp4, wav, m4a, aiff, zip
    case webp, avif, gif, svg
    case mp3, flac, ogg, opus
    case xlsx, xls, ods, csv, tsv, srt, vtt
    case rtf, rtfd, html, epub, pages, pptx, ppt
    case mkv, webm, avi
    case tar, gz

    /// A GZ file that this app writes always holds a TAR file.
    public var fileExtension: String { self == .gz ? "tar.gz" : rawValue }

    /// `lowercased()` ignores the user's locale, so "TIFF" also works under Turkish rules.
    public init?(fileExtension: String) {
        switch fileExtension.lowercased() {
        case "jpeg": self = .jpg
        case "tif": self = .tiff
        case "aif": self = .aiff
        case "markdown": self = .md
        case "oga": self = .ogg
        case "tab": self = .tsv
        case "htm", "xhtml": self = .html
        case "tgz": self = .gz
        case let other: self.init(rawValue: other)
        }
    }
}

public enum EventName: String, Sendable, Codable, CaseIterable {
    case appStarted = "app.started"
    case languageChanged = "settings.language_changed"
    case historyChanged = "settings.history_changed"
    case logPolicyChanged = "settings.log_changed"
    case loginItemChanged = "settings.login_item_changed"
    case loginItemFailed = "settings.login_item_failed"
    case wheelOpened = "wheel.opened"
    case wheelDismissed = "wheel.dismissed"
    case pasteRejected = "paste.rejected"
    case operationStarted = "operation.started"
    case operationFinished = "operation.finished"
    case conversionStarted = "conversion.started"
    case conversionCompleted = "conversion.completed"
    case conversionFailed = "conversion.failed"
    case conversionCancelled = "conversion.cancelled"
    case actionStarted = "action.started"
    case actionCompleted = "action.completed"
    case actionFailed = "action.failed"
    case actionCancelled = "action.cancelled"
    case toolStarted = "tool.started"
    case toolCompleted = "tool.completed"
    case toolFailed = "tool.failed"
    case toolCancelled = "tool.cancelled"
    case previewStarted = "preview.started"
    case previewCompleted = "preview.completed"
    case previewFailed = "preview.failed"
    case previewCancelled = "preview.cancelled"
    case libraryReadFailed = "library.read_failed"
    case libraryWriteFailed = "library.write_failed"
    case stepFinished = "step.finished"
    case staleFilesRemoved = "storage.stale_files_removed"
    case staleFilesFailed = "storage.stale_files_failed"
    case serviceEventRejected = "service.event_rejected"
    case recordsDropped = "log.records_dropped"

    public var level: LogLevel {
        switch self {
        case .conversionFailed, .actionFailed, .toolFailed, .previewFailed: .error
        case .libraryReadFailed, .libraryWriteFailed, .loginItemFailed, .recordsDropped, .serviceEventRejected, .staleFilesFailed: .warn
        default: .info
        }
    }

    public var isTerminal: Bool {
        [".completed", ".failed", ".cancelled"].contains { rawValue.hasSuffix($0) }
    }

    var message: String {
        switch self {
        case .appStarted: "Application started"
        case .languageChanged: "Interface language was changed"
        case .historyChanged: "History was switched on or off"
        case .logPolicyChanged: "Size or storage time of the log was changed"
        case .loginItemChanged: "Opening at login was switched on or off"
        case .loginItemFailed: "The system did not change whether the application opens at login"
        case .wheelOpened: "Wheel was opened"
        case .wheelDismissed: "Wheel was closed without a choice"
        case .pasteRejected: "Clipboard content was not accepted"
        case .operationStarted: "User operation started"
        case .operationFinished: "User operation finished"
        case .conversionStarted: "File conversion started"
        case .conversionCompleted: "File conversion completed"
        case .conversionFailed: "File conversion failed"
        case .conversionCancelled: "File conversion was cancelled"
        case .actionStarted: "File action started"
        case .actionCompleted: "File action completed"
        case .actionFailed: "File action failed"
        case .actionCancelled: "File action was cancelled"
        case .toolStarted: "Tool run started"
        case .toolCompleted: "Tool run completed"
        case .toolFailed: "Tool run failed"
        case .toolCancelled: "Tool run was cancelled"
        case .previewStarted: "Preview started"
        case .previewCompleted: "Preview completed"
        case .previewFailed: "Preview failed"
        case .previewCancelled: "Preview was cancelled"
        case .libraryReadFailed: "History could not be read and starts empty"
        case .libraryWriteFailed: "History could not be saved"
        case .stepFinished: "Step finished"
        case .staleFilesRemoved: "Temporary files left by an earlier run were removed"
        case .staleFilesFailed: "Temporary files left by an earlier run could not be removed"
        case .serviceEventRejected: "A log event from the service was rejected because it was not valid for this job"
        case .recordsDropped: "Earlier log records could not be written and were dropped"
        }
    }
}

/// Permanent and unique. Never reuse or rename a published code.
public enum ErrorCode: String, Sendable, Codable, CaseIterable {
    case inputOpenFailed = "INPUT_OPEN_FAILED"
    case inputSymlinkRejected = "INPUT_SYMLINK_REJECTED"
    case inputNotRegularFile = "INPUT_NOT_REGULAR_FILE"
    case inputEmpty = "INPUT_EMPTY"
    case inputTooLarge = "INPUT_TOO_LARGE"
    case inputTypeUnsupported = "INPUT_TYPE_UNSUPPORTED"
    case inputTypeMismatch = "INPUT_TYPE_MISMATCH"
    case inputTooManyFiles = "INPUT_TOO_MANY_FILES"
    case inputTooManyPixels = "INPUT_TOO_MANY_PIXELS"
    case inputDamaged = "INPUT_DAMAGED"
    case inputTooManyPages = "INPUT_TOO_MANY_PAGES"
    case inputTooLong = "INPUT_TOO_LONG"
    case inputArchiveUnsafe = "INPUT_ARCHIVE_UNSAFE"
    case inputEncodingUnsupported = "INPUT_ENCODING_UNSUPPORTED"
    case inputProtected = "INPUT_PROTECTED"
    case inputExternalReference = "INPUT_EXTERNAL_REFERENCE"
    case inputNoText = "INPUT_NO_TEXT"
    case inputNoAudio = "INPUT_NO_AUDIO"
    case inputCodecUnsupported = "INPUT_CODEC_UNSUPPORTED"
    case pdfPasswordRequired = "PDF_PASSWORD_REQUIRED"
    case pasteConcealed = "PASTE_CONCEALED"
    case pasteEmpty = "PASTE_EMPTY"
    case conversionUnsupported = "CONVERSION_UNSUPPORTED"
    case conversionFailed = "CONVERSION_FAILED"
    case outputInvalid = "OUTPUT_INVALID"
    case inputSnapshotFailed = "INPUT_SNAPSHOT_FAILED"
    case tempFolderFailed = "TEMP_FOLDER_FAILED"
    case diskFull = "DISK_FULL"
    case outputFolderDenied = "OUTPUT_FOLDER_DENIED"
    case outputNameUnavailable = "OUTPUT_NAME_UNAVAILABLE"
    case outputWriteFailed = "OUTPUT_WRITE_FAILED"
    case outputTooLarge = "OUTPUT_TOO_LARGE"
    case outputQuarantineMissing = "OUTPUT_QUARANTINE_MISSING"
    case moveDestinationInvalid = "MOVE_DESTINATION_INVALID"
    case moveFolderUnsupported = "MOVE_FOLDER_UNSUPPORTED"
    case moveSourceChanged = "MOVE_SOURCE_CHANGED"
    case moveSourceDenied = "MOVE_SOURCE_DENIED"
    case clipboardWriteFailed = "CLIPBOARD_WRITE_FAILED"
    case airDropFailed = "AIRDROP_FAILED"
    case terminalFailed = "TERMINAL_FAILED"
    case previewUnavailable = "PREVIEW_UNAVAILABLE"
    case toolPlanInvalid = "TOOL_PLAN_INVALID"
    case pdfPasswordWrong = "PDF_PASSWORD_WRONG"
    case pageOutOfRange = "PAGE_OUT_OF_RANGE"
    case timeOutOfRange = "TIME_OUT_OF_RANGE"
    case metadataUnsupported = "METADATA_UNSUPPORTED"
    case qrNotFound = "QR_NOT_FOUND"
    case compressionNoGain = "COMPRESSION_NO_GAIN"
    case compressionTargetUnreachable = "COMPRESSION_TARGET_UNREACHABLE"
    case serviceCrashed = "SERVICE_CRASHED"
    case serviceTimeout = "SERVICE_TIMEOUT"
    case serviceProtocolError = "SERVICE_PROTOCOL_ERROR"
    case internalError = "INTERNAL_ERROR"

    /// The input was refused on purpose, as opposed to something breaking.
    public var isRejection: Bool {
        switch self {
        case .inputSymlinkRejected, .inputNotRegularFile, .inputEmpty, .inputTooLarge,
             .inputTypeUnsupported, .inputTypeMismatch,
             .inputTooManyFiles, .inputTooManyPixels, .inputDamaged, .conversionUnsupported,
             .inputTooManyPages, .inputTooLong, .inputArchiveUnsafe, .inputEncodingUnsupported, .inputProtected,
             .inputExternalReference, .inputNoText, .inputNoAudio, .inputCodecUnsupported, .pdfPasswordRequired, .pasteConcealed, .pasteEmpty,
             .moveDestinationInvalid, .moveFolderUnsupported, .previewUnavailable,
             .compressionNoGain, .compressionTargetUnreachable,
             .pdfPasswordWrong, .pageOutOfRange, .timeOutOfRange, .metadataUnsupported, .qrNotFound: true
        default: false
        }
    }

    var message: String {
        switch self {
        case .inputOpenFailed: "Source file could not be opened for reading"
        case .inputSymlinkRejected: "Source was rejected because it is a symbolic link"
        case .inputNotRegularFile: "Source was rejected because it is not a regular file"
        case .inputEmpty: "Source was rejected because it is empty"
        case .inputTooLarge: "Source was rejected because it exceeds the size limit for its type"
        case .inputTypeUnsupported: "Source was rejected because its type is not supported"
        case .inputTypeMismatch: "Source was rejected because its content does not match its extension"
        case .inputTooManyFiles: "Source was rejected because the operation has too many files"
        case .inputTooManyPixels: "Source was rejected because the image has too many pixels"
        case .inputDamaged: "Source was rejected because its content is damaged or incomplete"
        case .inputTooManyPages: "Source was rejected because it has too many pages"
        case .inputTooLong: "Source was rejected because its playing time exceeds the limit"
        case .inputArchiveUnsafe: "Source was rejected because its internal archive or XML has an unsafe structure"
        case .inputEncodingUnsupported: "Source was rejected because its text is neither UTF-8 nor UTF-16"
        case .inputProtected: "Source was rejected because it is encrypted or copying is not allowed"
        case .inputExternalReference: "Source was rejected because its content is stored in another file"
        case .inputNoText: "Source was rejected because no text was found in it"
        case .inputNoAudio: "Source was rejected because it has no audio"
        case .inputCodecUnsupported: "Source was rejected because its picture or sound uses a codec that macOS cannot decode"
        case .pdfPasswordRequired: "PDF could not be opened because it is password protected"
        case .pasteConcealed: "Clipboard content is marked as confidential or temporary by its app"
        case .pasteEmpty: "Clipboard has no files, image or text"
        case .conversionUnsupported: "This combination of input and output format is not supported"
        case .conversionFailed: "The converter could not produce the output"
        case .outputInvalid: "Output was discarded because it could not be reopened correctly"
        case .inputSnapshotFailed: "Service could not copy the source into its private folder"
        case .tempFolderFailed: "Private temporary folder could not be created"
        case .diskFull: "There is not enough free disk space to finish"
        case .outputFolderDenied: "Writing to the destination folder is not permitted"
        case .outputNameUnavailable: "No free file name was found in the destination folder"
        case .outputWriteFailed: "Output could not be written to the destination folder"
        case .outputTooLarge: "Output exceeded the size limit"
        case .outputQuarantineMissing: "Output was discarded because the quarantine mark of the source could not be kept"
        case .moveDestinationInvalid: "File is already in the chosen folder, or a folder was moved into itself"
        case .moveFolderUnsupported: "Folders can only be moved within the same volume"
        case .moveSourceChanged: "Source changed while it was moved, so it was left in place"
        case .moveSourceDenied: "Source could not be removed from its folder, so it was left in place"
        case .clipboardWriteFailed: "The system did not accept the content for the clipboard"
        case .airDropFailed: "AirDrop is not available or did not send the files"
        case .terminalFailed: "The folder could not be opened in Terminal"
        case .previewUnavailable: "This file type has no preview or the file is too large for one"
        case .compressionNoGain: "The compressed file would not be smaller than the source"
        case .compressionTargetUnreachable: "The requested file size is too small for this content"
        case .pdfPasswordWrong: "PDF could not be opened because the password is wrong"
        case .pageOutOfRange: "The document does not have all of the requested pages"
        case .timeOutOfRange: "The recording does not have the requested time"
        case .metadataUnsupported: "This file type cannot hold the requested description"
        case .qrNotFound: "No QR code was found in the picture"
        case .toolPlanInvalid: "The settings of the tool are outside the allowed limits"
        case .serviceCrashed: "Conversion service stopped before it finished"
        case .serviceTimeout: "Conversion service did not finish within the time limit"
        case .serviceProtocolError: "Conversion service sent or received an invalid message"
        case .internalError: "An unexpected internal error stopped the job"
        }
    }
}

/// The only error type that crosses module borders. Carries no system error text.
public struct CodedError: Error, Hashable, Sendable {
    public let code: ErrorCode
    public init(_ code: ErrorCode) { self.code = code }
}

/// What the user should know about a finished conversion.
public enum ConversionNotice: Hashable, Sendable, Codable {
    case containsLocation, transparencyFilled, onlyFirstImage
    /// The output format cannot hold the camera or document details of the source.
    case metadataDropped
    case imagesDropped(Int)
    /// Notes, comments, text boxes, headers, footers or raw HTML.
    case contentDropped
    case textRecognized
    /// PDF pages became plain paragraphs.
    case layoutSimplified
    case videoReencoded
    /// Tags, permissions or dates of a file moved to a volume that cannot hold them.
    case attributesDropped
    /// The result of a tool on a protected PDF opens without a password.
    case passwordRemoved
    case bookmarksDropped
    /// Subtitles and additional sound or picture tracks.
    case tracksDropped
    /// Surround sound became stereo.
    case soundReduced
    /// Formulas became values. Colors, number formats and merged cells of a table are gone.
    case cellsSimplified
    /// Texts that a spreadsheet would run as a formula start with an apostrophe.
    case formulasGuarded
    /// Only the preview that another program stored inside the file was used.
    case previewOnly
    /// Scanned or turned PDF pages lie on their slides as pictures.
    case pagesAsPictures(Int)
    /// A GIF has no sound, fewer pictures and a smaller size than the movie.
    case animationReduced
    /// Links and devices inside an archive could point anywhere.
    case linksDropped(Int)
}
