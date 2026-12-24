import AVFoundation
import FileSecurity
import Foundation
import Observability
import ToolPlan

/// Descriptions of movies and sounds. Picture and sound are copied without compressing them again.
enum MediaMetadata {
    static func isLocation(_ item: AVMetadataItem) -> Bool {
        item.commonKey == .commonKeyLocation || item.identifier == .quickTimeMetadataLocationISO6709
            || item.identifier?.rawValue.lowercased().contains("location") == true
    }

    /// The same text is often stored under several names.
    private static func keys(_ field: MetadataField) -> Set<AVMetadataKey> {
        switch field {
        case .title: [.commonKeyTitle]
        case .author: [.commonKeyAuthor, .commonKeyArtist, .commonKeyCreator, .commonKeyContributor]
        case .description: [.commonKeyDescription]
        case .copyright: [.commonKeyCopyrights]
        case .keywords: [.commonKeySubject]
        }
    }

    private static func identifier(_ field: MetadataField, _ format: FileFormat) -> AVMetadataIdentifier? {
        switch (field, format == .mov) {
        case (.title, true): .quickTimeMetadataTitle
        case (.author, true): .quickTimeMetadataAuthor
        case (.description, true): .quickTimeMetadataDescription
        case (.copyright, true): .quickTimeMetadataCopyright
        case (.keywords, true): .quickTimeMetadataKeywords
        case (.title, false): .iTunesMetadataSongName
        case (.author, false): .iTunesMetadataArtist
        case (.description, false): .iTunesMetadataDescription
        case (.copyright, false): .iTunesMetadataCopyright
        case (.keywords, false): nil
        }
    }

    static func read(_ job: ToolJob) async throws -> ToolReport {
        let info = try await MediaTools.open(try job.first(), job)
        var entries: [ToolReport.Entry] = []
        var fields: [MetadataField: String] = [:]
        for item in info.metadata {
            let value = try await text(item)
            // A cover picture has a name but no text.
            entries.append(.init(name: name(item), value: String((value ?? "–").prefix(ToolPlan.maximumTextLength))))
            for field in MetadataField.allCases where fields[field] == nil && item.commonKey.map(keys(field).contains) == true {
                fields[field] = value.map { String($0.prefix(ToolPlan.maximumTextLength)) }
            }
        }
        return ToolReport(entries: entries, fields: fields, hasLocation: info.hasLocation)
    }

    private static func text(_ item: AVMetadataItem) async throws -> String? {
        do { return try await item.load(.stringValue) } catch is CancellationError { throw CancellationError() } catch {
            return nil // One unreadable entry must not hide the others.
        }
    }

    private static func name(_ item: AVMetadataItem) -> String {
        if let key = item.commonKey?.rawValue { return key }
        let raw = item.identifier?.rawValue ?? "?"
        return String((raw.split(separator: "/").last.map(String.init)?.removingPercentEncoding ?? raw).prefix(200))
    }

    static func write(_ job: ToolJob, _ change: MetadataChange) async throws -> Conversion {
        let input = try job.first()
        let info = try await MediaTools.open(input, job)
        guard let type = MediaConverter.fileType(job.output) else { throw CodedError(.conversionUnsupported) }
        var items = change.removesAll ? [] : info.metadata
        if change.removesLocation { items.removeAll(where: isLocation) }
        for (field, value) in change.values {
            guard let identifier = identifier(field, job.output) else { throw CodedError(.metadataUnsupported) }
            items.removeAll { $0.commonKey.map(keys(field).contains) == true }
            guard !value.isEmpty else { continue }
            let item = AVMutableMetadataItem()
            item.identifier = identifier
            item.value = value as NSString
            item.dataType = kCMMetadataBaseDataType_UTF8 as String
            item.extendedLanguageTag = "und"
            items.append(item)
        }
        // A new timeline has none of the descriptions that belong to single tracks, or the recorded path of a journey.
        let timeline = try MediaTools.timeline([.init(info: info, span: nil)])
        guard try await MediaConverter.export(
            timeline, preset: AVAssetExportPresetPassthrough, to: type, at: job.outputURL(), metadata: items, progress: job.progress)
        else { throw CodedError(.conversionFailed) }
        var notices = MediaTools.droppedTracks(info)
        if try await MediaInfo(MediaConverter.asset(job.outputURL()), failure: .outputInvalid).hasLocation { notices.append(.containsLocation) }
        return Conversion(outputs: [job.outputURL()], notices: notices)
    }

    static func verify(_ conversion: Conversion, for job: ToolJob, _ change: MetadataChange) async throws {
        guard let output = conversion.outputs.first else { throw CodedError(.outputInvalid) }
        let result = try await read(ToolJob(
            plan: .readMetadata, inputs: [.init(url: output, format: job.output)], output: job.output, folder: job.folder, limits: job.limits))
        let hasTexts = change.values.allSatisfy { field, value in
            (result.fields[field] ?? "") == value.trimmingCharacters(in: .newlines) || (result.fields[field] ?? "") == value
        }
        let isClean = !change.removesAll || change.values.contains { !$0.value.isEmpty } || result.entries.isEmpty
        guard hasTexts, isClean, !(change.removesAll || change.removesLocation) || !result.hasLocation
        else { throw CodedError(.outputInvalid) }
    }
}
