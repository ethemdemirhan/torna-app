import Observability

/// Which tool works on which files. The wheel offers these and the service checks every request against them.
public enum ToolCatalog {
    private static let images: Set<FileFormat> = [.jpg, .png, .heic, .tiff, .bmp, .webp, .avif]
    public static let video: Set<FileFormat> = [.mov, .mp4]
    public static let sound: Set<FileFormat> = [.wav, .m4a, .aiff]
    public static let media = video.union(sound)
    /// Every joined file is an open descriptor in both processes, and macOS allows 256 of them.
    public static let maximumJoined = 100

    public static func inputs(for tool: Tool) -> Set<FileFormat> {
        switch tool {
        case .edit, .annotate, .frame, .collage: images
        case .imagesToPDF, .readQR: images.union([.gif])
        case .crop: images.union(video)
        case .redact: images.union(media)
        case .compress: images.union([.pdf]).union(media)
        // WAV and AIFF have no fields that AVFoundation can write, BMP and WEBP none that ImageIO can write.
        case .metadata: images.subtracting([.bmp, .webp]).union([.pdf, .m4a]).union(video)
        case .merge, .organize: [.pdf]
        case .split: video.union([.pdf])
        case .extractArchive: [.zip, .tar, .gz]
        case .trim: media
        case .speed, .join, .snapshot, .mute: video
        case .normalize, .channels, .audioToVideo: sound
        }
    }

    /// Some tools do the same for pictures, documents and movies, but with different settings.
    public static func accepts(_ plan: ToolPlan, _ format: FileFormat) -> Bool {
        let isOfKind = switch plan {
        case .redact, .split: !media.contains(format)
        case .redactMedia, .splitMedia, .inspectMedia: media.contains(format)
        default: true
        }
        return isOfKind && inputs(for: plan.tool).contains(format)
    }

    /// Editors need one file, because areas and page numbers fit no other file.
    public static func counts(for tool: Tool) -> ClosedRange<Int> {
        switch tool {
        case .metadata, .crop, .annotate, .redact, .split, .organize, .readQR, .trim, .snapshot: 1...1
        case .collage, .merge, .join: 2...maximumJoined
        case .imagesToPDF: 1...maximumJoined
        case .compress, .edit, .frame, .extractArchive, .speed, .mute, .normalize, .channels, .audioToVideo: 1...500
        }
    }

    public static func output(for tool: Tool, from input: FileFormat) -> FileFormat {
        switch tool {
        case .compress: sound.contains(input) ? .m4a : [.pdf, .heic, .webp, .avif, .mov, .mp4].contains(input) ? input : .jpg
        case .snapshot: .png
        case .audioToVideo: .mp4
        case .collage: .jpg
        case .imagesToPDF: .pdf
        default: input
        }
    }

    public static func tools(for files: [FileFormat?]) -> [Tool] {
        Tool.allCases.filter { tool in
            let inputs = inputs(for: tool)
            return counts(for: tool).contains(files.count) && files.allSatisfy { $0.map(inputs.contains) ?? false }
        }
    }
}
