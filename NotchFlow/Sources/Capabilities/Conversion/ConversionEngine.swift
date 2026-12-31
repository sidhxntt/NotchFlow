import Foundation

/// Hands an action to the converter that does it. Every converter reads
/// `input`, writes `output` (which does not exist yet) and nothing else, and
/// throws a `ConversionError` when it cannot.
enum ConversionEngine {
    /// Returns a note for the row when the result leaves something out.
    static func run(_ action: FileConversionAction, input: URL, output: URL, job: ConversionJob) throws -> String? {
        let source = input.pathExtension.lowercased()
        switch action.tool {
        case .convert:
            if let format = DocumentConverter.Format(fileExtension: source) {
                try DocumentConverter.convert(input, from: format, to: action.argument, output: output, job: job)
            } else if FileConversionCatalog.dataTargets[source] != nil {
                return try DataConverter.convert(input, from: source, to: action.argument, output: output, job: job)
            } else {
                try convertMedia(input, to: action.argument, output: output, job: job)
            }
        case .image:
            try ImageConverter.convert(input, to: action.argument, output: output, job: job)
        case .bg:
            try BackgroundRemover.remove(from: input, background: action.argument, output: output, job: job)
        case .compress:
            let preset = CompressionPreset.named(action.argument)
            if FileConversionCatalog.compressImageSources.contains(source) {
                try ImageConverter.compress(input, preset: preset, output: output, job: job)
            } else {
                try MediaTranscoder.compress(input, preset: preset, output: output, job: job)
            }
        }
        return nil
    }

    private static func convertMedia(_ input: URL, to target: String, output: URL, job: ConversionJob) throws {
        switch target {
        case "mp4": try MediaTranscoder.convertToMP4(input, output: output, job: job)
        case "gif": try GIFConverter.convert(input, output: output, job: job)
        case "mp3": try AudioFileConverter.convertToMP3(input, output: output, job: job)
        case "m4a": try MediaTranscoder.convertToM4A(input, output: output, job: job)
        case "wav": try AudioFileConverter.convertToWAV(input, output: output, job: job)
        default: throw ConversionError.failed("Can't convert this file to \(target)")
        }
    }
}
