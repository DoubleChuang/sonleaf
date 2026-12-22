import Foundation

public struct SpeakerClipSample: Codable, Equatable, Identifiable, Sendable {
    public let startSec: Double
    public let endSec: Double
    public let startTimestamp: String
    public let sampleText: String

    public var id: String { "\(startSec)-\(endSec)" }

    public init(startSec: Double, endSec: Double, startTimestamp: String, sampleText: String) {
        self.startSec = startSec
        self.endSec = endSec
        self.startTimestamp = startTimestamp
        self.sampleText = sampleText
    }
}

public struct SpeakerProfileItem: Codable, Equatable, Identifiable, Sendable {
    public let speakerId: String
    public let displayLabel: String
    public let currentName: String
    public let suggestedName: String
    public let needsLabel: Bool
    public let status: String
    public let turnCount: Int
    public let totalDurationSeconds: Double
    public let sampleClips: [SpeakerClipSample]

    public var id: String { speakerId }

    public init(
        speakerId: String,
        displayLabel: String,
        currentName: String,
        suggestedName: String,
        needsLabel: Bool,
        status: String,
        turnCount: Int,
        totalDurationSeconds: Double,
        sampleClips: [SpeakerClipSample]
    ) {
        self.speakerId = speakerId
        self.displayLabel = displayLabel
        self.currentName = currentName
        self.suggestedName = suggestedName
        self.needsLabel = needsLabel
        self.status = status
        self.turnCount = turnCount
        self.totalDurationSeconds = totalDurationSeconds
        self.sampleClips = sampleClips
    }
}

public struct RecordingSpeakersResponse: Equatable, Sendable {
    public let status: String
    public let fileName: String?
    public let relativePath: String?
    public let sha256: String?
    public let obsidianPath: String?
    public let notionPageUrl: String?
    public let awaitingSpeakers: Bool
    public let speakers: [SpeakerProfileItem]
    public let knownSpeakers: [String]
    public let unconfirmedCount: Int
    public let message: String?

    public init(
        status: String,
        fileName: String?,
        relativePath: String?,
        sha256: String?,
        obsidianPath: String?,
        notionPageUrl: String?,
        awaitingSpeakers: Bool,
        speakers: [SpeakerProfileItem],
        knownSpeakers: [String],
        unconfirmedCount: Int,
        message: String?
    ) {
        self.status = status
        self.fileName = fileName
        self.relativePath = relativePath
        self.sha256 = sha256
        self.obsidianPath = obsidianPath
        self.notionPageUrl = notionPageUrl
        self.awaitingSpeakers = awaitingSpeakers
        self.speakers = speakers
        self.knownSpeakers = knownSpeakers
        self.unconfirmedCount = unconfirmedCount
        self.message = message
    }
}
