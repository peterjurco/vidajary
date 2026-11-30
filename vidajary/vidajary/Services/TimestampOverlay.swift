import AVFoundation
import QuartzCore
import UIKit

/// A span of the composition timeline during which one timestamp string is shown.
struct TimestampSegment: Equatable {
    let start: Double   // seconds on the composition timeline
    let end: Double
    let text: String
}

enum TimestampOverlay {

    /// Builds the segments for one clip placed at `timelineStart` on the composition.
    /// The displayed time advances with playback, starting at the moment the visible
    /// part of the clip was recorded (`recordedAt + trimStart`).
    static func segments(
        format: TimestampFormat,
        wallClockStart: Date,
        timelineStart: Double,
        duration: Double
    ) -> [TimestampSegment] {
        guard duration > 0 else { return [] }
        var result: [TimestampSegment] = []
        var t = 0.0
        while t < duration {
            let date = wallClockStart.addingTimeInterval(t)
            let next = min(duration, nextTick(after: date, format: format).timeIntervalSince(wallClockStart))
            // Guard against a non-advancing boundary (shouldn't happen, but never loop forever).
            let end = next > t ? next : duration
            result.append(TimestampSegment(start: timelineStart + t, end: timelineStart + end, text: format.string(from: date)))
            t = end
        }
        return result
    }

    /// Joins adjacent segments that show the same text so the overlay doesn't flicker
    /// at clip boundaries and fewer layers are needed.
    static func merged(_ segments: [TimestampSegment]) -> [TimestampSegment] {
        var out: [TimestampSegment] = []
        for s in segments {
            if let last = out.last, last.text == s.text, abs(last.end - s.start) < 0.001 {
                out[out.count - 1] = TimestampSegment(start: last.start, end: s.end, text: s.text)
            } else {
                out.append(s)
            }
        }
        return out
    }

    static func text(at seconds: Double, in segments: [TimestampSegment]) -> String? {
        segments.first { seconds >= $0.start && seconds < $0.end }?.text
    }

    private static func nextTick(after date: Date, format: TimestampFormat) -> Date {
        let calendar = Calendar.current
        switch format.tickInterval {
        case 1:
            return Date(timeIntervalSinceReferenceDate: floor(date.timeIntervalSinceReferenceDate) + 1)
        case 60:
            let start = calendar.dateInterval(of: .minute, for: date)?.start ?? date
            return start.addingTimeInterval(60)
        default:
            let start = calendar.startOfDay(for: date)
            return calendar.date(byAdding: .day, value: 1, to: start) ?? date.addingTimeInterval(86_400)
        }
    }

    // MARK: - Export

    /// Returns a copy of `videoComposition` with the timestamp burned in via Core Animation.
    /// Only for export: AVPlayerItem rejects compositions with an animation tool.
    static func exportComposition(
        from videoComposition: AVMutableVideoComposition,
        segments: [TimestampSegment],
        position: TimestampPosition
    ) -> AVMutableVideoComposition {
        guard !segments.isEmpty,
              let copy = videoComposition.mutableCopy() as? AVMutableVideoComposition
        else { return videoComposition }

        let size = copy.renderSize
        let frame = CGRect(origin: .zero, size: size)

        let parentLayer = CALayer()
        parentLayer.frame = frame
        let videoLayer = CALayer()
        videoLayer.frame = frame
        parentLayer.addSublayer(videoLayer)

        let fontSize = TimestampStyle.fontSize(for: size)
        let margin = TimestampStyle.margin(for: size)
        let font = UIFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .semibold)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: UIColor.white
        ]

        for segment in segments {
            let attributed = NSAttributedString(string: segment.text, attributes: attributes)
            let textSize = attributed.boundingRect(
                with: CGSize(width: size.width, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin],
                context: nil
            ).integral.size

            // Core Animation tool uses a bottom-left origin.
            let x = position.isLeading ? margin : size.width - margin - textSize.width
            let y = position.isTop ? size.height - margin - textSize.height : margin

            let textLayer = CATextLayer()
            textLayer.string = attributed
            textLayer.frame = CGRect(x: x, y: y, width: textSize.width, height: textSize.height)
            textLayer.alignmentMode = position.isLeading ? .left : .right
            textLayer.contentsScale = 1
            textLayer.shadowColor = UIColor.black.cgColor
            textLayer.shadowOpacity = 0.75
            textLayer.shadowRadius = fontSize * 0.12
            textLayer.shadowOffset = CGSize(width: 0, height: -fontSize * 0.04)
            textLayer.opacity = 0

            // Visible only during the segment; outside it the model opacity (0) applies.
            let anim = CABasicAnimation(keyPath: "opacity")
            anim.fromValue = 1
            anim.toValue = 1
            anim.beginTime = segment.start <= 0 ? AVCoreAnimationBeginTimeAtZero : segment.start
            anim.duration = segment.end - segment.start
            anim.fillMode = .removed
            anim.isRemovedOnCompletion = false
            textLayer.add(anim, forKey: "visibility")

            parentLayer.addSublayer(textLayer)
        }

        copy.animationTool = AVVideoCompositionCoreAnimationTool(
            postProcessingAsVideoLayer: videoLayer,
            in: parentLayer
        )
        return copy
    }
}
