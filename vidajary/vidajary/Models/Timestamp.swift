//
//  Timestamp.swift
//  vidajary
//

import Foundation
import CoreGraphics

/// Predefined formats for the recording-time overlay burned into the video.
enum TimestampFormat: String, CaseIterable, Identifiable {
    case date
    case dateLong
    case dateTime
    case dateTimeSeconds
    case time
    case timeSeconds

    var id: String { rawValue }

    var label: String {
        switch self {
        case .date: return "Date"
        case .dateLong: return "Date (long)"
        case .dateTime: return "Date & Time"
        case .dateTimeSeconds: return "Date & Time (seconds)"
        case .time: return "Time"
        case .timeSeconds: return "Time (seconds)"
        }
    }

    func string(from date: Date) -> String {
        switch self {
        case .date:
            return date.formatted(.dateTime.day().month(.abbreviated).year())
        case .dateLong:
            return date.formatted(.dateTime.weekday(.wide).day().month(.wide).year())
        case .dateTime:
            return date.formatted(.dateTime.day().month(.abbreviated).year().hour().minute())
        case .dateTimeSeconds:
            return date.formatted(.dateTime.day().month(.abbreviated).year().hour().minute().second())
        case .time:
            return date.formatted(.dateTime.hour().minute())
        case .timeSeconds:
            return date.formatted(.dateTime.hour().minute().second())
        }
    }

    /// The smallest wall-clock unit this format displays, used to decide how often
    /// the overlay text needs to change while a clip plays.
    var tickInterval: TimeInterval {
        switch self {
        case .date, .dateLong: return 86_400
        case .dateTime, .time: return 60
        case .dateTimeSeconds, .timeSeconds: return 1
        }
    }
}

/// Per-clip timestamp setting. `.project` follows the project-wide setting.
enum ClipTimestampSetting: Hashable, Identifiable {
    case project
    case off
    case format(TimestampFormat)

    var id: String { rawValue }

    init(rawValue: String) {
        switch rawValue {
        case "", "project": self = .project
        case "off": self = .off
        default: self = TimestampFormat(rawValue: rawValue).map { .format($0) } ?? .project
        }
    }

    var rawValue: String {
        switch self {
        case .project: return "project"
        case .off: return "off"
        case .format(let f): return f.rawValue
        }
    }

    static var allCases: [ClipTimestampSetting] {
        [.project, .off] + TimestampFormat.allCases.map { .format($0) }
    }

    var label: String {
        switch self {
        case .project: return "Use Project Setting"
        case .off: return "Off"
        case .format(let f): return f.label
        }
    }

    /// The format to actually render for a clip, or nil for no timestamp.
    func resolved(projectFormat: TimestampFormat?) -> TimestampFormat? {
        switch self {
        case .project: return projectFormat
        case .off: return nil
        case .format(let f): return f
        }
    }
}

/// Corner of the frame the timestamp is drawn in.
enum TimestampPosition: String, CaseIterable, Identifiable {
    case bottomRight, bottomLeft, topRight, topLeft

    var id: String { rawValue }

    var label: String {
        switch self {
        case .bottomRight: return "Bottom Right"
        case .bottomLeft: return "Bottom Left"
        case .topRight: return "Top Right"
        case .topLeft: return "Top Left"
        }
    }

    var isTop: Bool { self == .topLeft || self == .topRight }
    var isLeading: Bool { self == .topLeft || self == .bottomLeft }
}

/// Layout constants shared by the export overlay and the SwiftUI preview overlay,
/// expressed relative to the video frame so both look identical.
enum TimestampStyle {
    /// Font size as a fraction of the frame's shorter side.
    static let fontScale: CGFloat = 0.045
    /// Margin from the frame edges as a fraction of the frame's shorter side.
    static let marginScale: CGFloat = 0.04

    static func fontSize(for renderSize: CGSize) -> CGFloat {
        max(10, min(renderSize.width, renderSize.height) * fontScale)
    }

    static func margin(for renderSize: CGSize) -> CGFloat {
        min(renderSize.width, renderSize.height) * marginScale
    }
}
