import Foundation

/// Per-process opt-outs for isolated rollback. No flag may expand the
/// permitted input domain or authorize an action without a receipt.
enum ExecutionFeatures {
    private static func enabled(_ name:String) -> Bool {
        ProcessInfo.processInfo.environment["VOXSAIL_DISABLE_" + name] != "1"
    }
    static let scopedLookup = enabled("LOOKUP_SCOPE")
    static let regionReview = enabled("REGION_REVIEW")
    static let overlapReading = enabled("COMPARE_OVERLAP")
    static let prepareFields = enabled("FIELD_CONTINUITY")
    static let reconnectSpeech = enabled("SPEECH_REPAIR")
    static let compareLocally = enabled("LOCAL_COMPARISON")
    static let driveRanges = enabled("RANGE_DRIVE")
    static let preparePlans = enabled("SPEECH_PREVIEW")
}
