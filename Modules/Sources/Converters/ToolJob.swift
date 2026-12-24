import CoreGraphics
import FileSecurity
import Foundation
import ImageIO
import Observability
import ToolPlan

/// Everything about one tool request. All files are private copies inside `folder`.
struct ToolJob: Sendable {
    struct Input: Sendable {
        let url: URL
        let format: FileFormat
    }

    let plan: ToolPlan
    let inputs: [Input]
    let output: FileFormat
    let folder: URL
    let limits: Limits
    var password: String?
    var progress: @Sendable (Double) -> Void = { _ in }

    func outputURL(_ number: Int = 1) -> URL { folder.appending(path: "output-\(number).\(output.rawValue)") }

    func first() throws -> Input {
        guard let input = inputs.first else { throw CodedError(.internalError) }
        return input
    }

    func conversion(_ input: Input) -> ConversionJob {
        ConversionJob(input: input.url, inputFormat: input.format, output: output, folder: folder, limits: limits)
    }
}
