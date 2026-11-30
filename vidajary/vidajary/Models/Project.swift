//
//  Project.swift
//  vidajary
//

import Foundation
import SwiftData

@Model
final class Project {
    var id: UUID
    var name: String
    var createdAt: Date
    var lastRecordedAt: Date?
    var saveClipsToLibrary: Bool
    var musicFilename: String?
    var musicVolume: Float = 1.0
    var videoVolume: Float = 1.0
    var outputOrientationRaw: String = OutputOrientation.auto.rawValue
    var timestampFormatRaw: String? = nil   // nil = no project-wide timestamp
    var timestampPositionRaw: String = TimestampPosition.bottomRight.rawValue
    @Relationship(deleteRule: .cascade, inverse: \Clip.project) var clips: [Clip]

    init(name: String) {
        self.id = UUID()
        self.name = name
        self.createdAt = Date()
        self.saveClipsToLibrary = false
        self.musicFilename = nil
        self.musicVolume = 1.0
        self.videoVolume = 1.0
        self.clips = []
    }

    var outputOrientation: OutputOrientation {
        get { OutputOrientation(rawValue: outputOrientationRaw) ?? .auto }
        set { outputOrientationRaw = newValue.rawValue }
    }

    /// Project-wide timestamp format applied to every clip that doesn't override it.
    var timestampFormat: TimestampFormat? {
        get { timestampFormatRaw.flatMap(TimestampFormat.init(rawValue:)) }
        set { timestampFormatRaw = newValue?.rawValue }
    }

    var timestampPosition: TimestampPosition {
        get { TimestampPosition(rawValue: timestampPositionRaw) ?? .bottomRight }
        set { timestampPositionRaw = newValue.rawValue }
    }

    var totalDuration: TimeInterval {
        clips.reduce(0) { $0 + $1.effectiveDuration }
    }
}

/// Orientation of the composed/exported video.
/// `.auto` follows the first clip; the others force the frame regardless of clip order.
enum OutputOrientation: String, CaseIterable, Identifiable {
    case auto, landscape, portrait

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return "Auto (first clip)"
        case .landscape: return "Landscape"
        case .portrait: return "Portrait"
        }
    }

    var systemImage: String {
        switch self {
        case .auto: return "wand.and.stars"
        case .landscape: return "rectangle"
        case .portrait: return "rectangle.portrait"
        }
    }

    /// Adjusts a size derived from the first clip so it matches this orientation.
    func apply(to size: CGSize) -> CGSize {
        let isLandscape = size.width >= size.height
        switch self {
        case .auto: return size
        case .landscape: return isLandscape ? size : CGSize(width: size.height, height: size.width)
        case .portrait: return isLandscape ? CGSize(width: size.height, height: size.width) : size
        }
    }
}
