import AVFoundation
import CoreGraphics
import Foundation

/// Geometry and frame rendering shared by the video encoder and the GIF maker.
enum VideoFrames {
    /// The track rendered upright, at `size`, at a steady rate and in standard
    /// dynamic range, whatever the source's rotation, pixel shape or colour.
    static func composedOutput(for video: MediaInput.Video, size: CGSize, frameRate: Double, duration: Double,
                               pixelFormat: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        -> AVAssetReaderVideoCompositionOutput {
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: video.track)
        layer.setTransform(uprightTransform(video, size: size), at: .zero)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: duration + 1, preferredTimescale: 600))
        instruction.layerInstructions = [layer]

        let composition = AVMutableVideoComposition()
        composition.renderSize = size
        composition.frameDuration = CMTime(value: 1000, timescale: CMTimeScale((frameRate * 1000).rounded()))
        composition.instructions = [instruction]
        composition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        composition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        composition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2

        let output = AVAssetReaderVideoCompositionOutput(videoTracks: [video.track], videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
        ])
        output.videoComposition = composition
        return output
    }

    /// From the track's own space to a canvas of `size`, the right way up.
    /// Phones rotate by a transform whose offset puts the picture anywhere, so
    /// the offset is worked out again from where the picture actually lands.
    private static func uprightTransform(_ video: MediaInput.Video, size: CGSize) -> CGAffineTransform {
        let isTurned = abs(video.transform.b) > 0.5
        let natural = isTurned
            ? CGSize(width: video.displaySize.height, height: video.displaySize.width)
            : video.displaySize
        let landed = CGRect(origin: .zero, size: natural).applying(video.transform).standardized
        return video.transform
            .concatenating(CGAffineTransform(translationX: -landed.minX, y: -landed.minY))
            .concatenating(CGAffineTransform(scaleX: size.width / landed.width, y: size.height / landed.height))
    }

    /// The same turn for frames of a new size, with the offset that puts the
    /// turned picture back at the origin.
    static func turn(_ transform: CGAffineTransform, for size: CGSize) -> CGAffineTransform {
        guard !transform.isIdentity else { return .identity }
        let turn = CGAffineTransform(a: transform.a, b: transform.b, c: transform.c, d: transform.d, tx: 0, ty: 0)
        let landed = CGRect(origin: .zero, size: size).applying(turn).standardized
        return turn.concatenating(CGAffineTransform(translationX: -landed.minX, y: -landed.minY))
    }
}
