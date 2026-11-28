import Foundation

public struct ScreenshotRequest: Codable, Equatable, Sendable {
    public var app: String?
    public var maxDimension: Int
    public var quality: Double
    public var includeBase64: Bool
    public var diffCrop: Bool?
    public var region: ScreenRect?

    public init(
        app: String? = nil,
        maxDimension: Int = 1280,
        quality: Double = 0.78,
        includeBase64: Bool = false,
        diffCrop: Bool? = nil,
        region: ScreenRect? = nil
    ) {
        self.app = app
        self.maxDimension = maxDimension
        self.quality = quality
        self.includeBase64 = includeBase64
        self.diffCrop = diffCrop
        self.region = region
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.app = try c.decodeIfPresent(String.self, forKey: .app)
        self.maxDimension = try c.decodeIfPresent(Int.self, forKey: .maxDimension) ?? 1280
        self.quality = try c.decodeIfPresent(Double.self, forKey: .quality) ?? 0.78
        self.includeBase64 = try c.decodeIfPresent(Bool.self, forKey: .includeBase64) ?? false
        self.diffCrop = try c.decodeIfPresent(Bool.self, forKey: .diffCrop)
        self.region = try c.decodeIfPresent(ScreenRect.self, forKey: .region)
    }
}

public struct ScreenshotResult: Codable, Equatable, Sendable {
    public var path: String
    public var mimeType: String
    public var width: Int
    public var height: Int
    public var byteCount: Int
    public var latencyMs: Double
    public var base64Data: String?
    /// Browser screenshots only: true when the image doesn't show all of it. An element bigger than the tab's
    /// viewport shows the part on screen, from its top-left corner; a full page stops at 16384 CSS px (or 40
    /// captures, or 12 s). Absent otherwise.
    public var truncated: Bool?

    public init(
        path: String,
        mimeType: String = "image/jpeg",
        width: Int,
        height: Int,
        byteCount: Int,
        latencyMs: Double,
        base64Data: String? = nil,
        truncated: Bool? = nil
    ) {
        self.path = path
        self.mimeType = mimeType
        self.width = width
        self.height = height
        self.byteCount = byteCount
        self.latencyMs = latencyMs
        self.base64Data = base64Data
        self.truncated = truncated
    }

    /// The line the MCP tool and the CLI print for a truncated browser screenshot of an element or a full page.
    public static func truncatedNote(element: Bool) -> String {
        element
            ? "Truncated: the element doesn't fit in the tab's viewport, so the image shows only the part on screen, from its top-left corner."
            : "Truncated: the page is longer than a full-page screenshot covers (16384 CSS px, 40 captures or 12 s), so the image shows only its top part."
    }
}

public struct VisionStatus: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var state: String
    public var modelId: String
    public var backend: String
    public var ocrAvailable: Bool
    public var runtimeInstalled: Bool
    public var modelDownloaded: Bool
    public var workerRunning: Bool
    public var installProgress: String?
    public var lastError: String?

    public init(
        enabled: Bool = true,
        state: String = "ready",
        modelId: String = "apple-vision-ocr",
        backend: String = "apple-vision-ocr",
        ocrAvailable: Bool = true,
        runtimeInstalled: Bool = false,
        modelDownloaded: Bool = false,
        workerRunning: Bool = false,
        installProgress: String? = nil,
        lastError: String? = nil
    ) {
        self.enabled = enabled
        self.state = state
        self.modelId = modelId
        self.backend = backend
        self.ocrAvailable = ocrAvailable
        self.runtimeInstalled = runtimeInstalled
        self.modelDownloaded = modelDownloaded
        self.workerRunning = workerRunning
        self.installProgress = installProgress
        self.lastError = lastError
    }
}

public struct VisionQueryParams: Codable, Equatable, Sendable {
    public var mode: String
    public var query: String?
    public var profile: String?
    public var tabId: Int?
    public var app: String?
    public var imagePath: String?
    public var selector: String?
    public var elementId: String?

    public init(
        mode: String = "ask",
        query: String? = nil,
        profile: String? = nil,
        tabId: Int? = nil,
        app: String? = nil,
        imagePath: String? = nil,
        selector: String? = nil,
        elementId: String? = nil
    ) {
        self.mode = mode
        self.query = query
        self.profile = profile
        self.tabId = tabId
        self.app = app
        self.imagePath = imagePath
        self.selector = selector
        self.elementId = elementId
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.mode = try c.decodeIfPresent(String.self, forKey: .mode) ?? "ask"
        self.query = try c.decodeIfPresent(String.self, forKey: .query)
        self.profile = try c.decodeIfPresent(String.self, forKey: .profile)
        self.tabId = try c.decodeIfPresent(Int.self, forKey: .tabId)
        self.app = try c.decodeIfPresent(String.self, forKey: .app)
        self.imagePath = try c.decodeIfPresent(String.self, forKey: .imagePath)
        self.selector = try c.decodeIfPresent(String.self, forKey: .selector)
        self.elementId = try c.decodeIfPresent(String.self, forKey: .elementId)
    }
}

public struct VisionDetection: Codable, Equatable, Sendable {
    public var label: String
    public var x: Double
    public var y: Double
    public var frame: ScreenRect?
    public var confidence: Double
    public var source: String

    public init(
        label: String,
        x: Double,
        y: Double,
        frame: ScreenRect? = nil,
        confidence: Double = 1.0,
        source: String
    ) {
        self.label = label
        self.x = x
        self.y = y
        self.frame = frame
        self.confidence = confidence
        self.source = source
    }
}

public struct VisionQueryResult: Codable, Equatable, Sendable {
    public var mode: String
    public var backend: String
    public var modelId: String?
    public var latencyMs: Double
    public var answer: String
    public var verified: Bool?
    public var x: Double?
    public var y: Double?
    public var frame: ScreenRect?
    public var blockingDetected: Bool
    public var detections: [VisionDetection]
    public var imagePath: String?

    public init(
        mode: String,
        backend: String,
        modelId: String? = nil,
        latencyMs: Double,
        answer: String,
        verified: Bool? = nil,
        x: Double? = nil,
        y: Double? = nil,
        frame: ScreenRect? = nil,
        blockingDetected: Bool = false,
        detections: [VisionDetection] = [],
        imagePath: String? = nil
    ) {
        self.mode = mode
        self.backend = backend
        self.modelId = modelId
        self.latencyMs = latencyMs
        self.answer = answer
        self.verified = verified
        self.x = x
        self.y = y
        self.frame = frame
        self.blockingDetected = blockingDetected
        self.detections = detections
        self.imagePath = imagePath
    }
}
