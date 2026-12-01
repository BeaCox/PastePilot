import Foundation

public protocol PastePilotLogging: Sendable {
    func log(_ message: String)
}

public struct NSLogPastePilotLogger: PastePilotLogging {
    public init() {}

    public func log(_ message: String) {
        NSLog("%@", message)
    }
}
