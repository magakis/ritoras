import Foundation

/// Wire format for shipping log entries from the keyboard to the container
/// app's FileLogger via LocalhostServer's POST /logs endpoint.
public struct LogShipmentEntry: Codable {
    public let level: String          // "debug" | "info" | "warn" | "error"
    public let component: String      // LogComponent raw value (e.g., "Keyboard")
    public let message: String
    public let payload: [String: String]?  // stringified values (Any → String)
    public let timestamp: Date
    // Keep the legacy ISO-8601 timestamp for older receivers, which cannot
    // decode fractional seconds with their existing date strategy.
    private let eventTimeSinceReferenceDate: Double?
    private let session: [String: String]?

    var eventTimestamp: Date {
        eventTimeSinceReferenceDate.map { Date(timeIntervalSinceReferenceDate: $0) } ?? timestamp
    }

    var sessionMetadata: LogSessionMetadata? {
        session.flatMap { LogSessionMetadata(fields: $0) }
    }

    public init(level: LogLevel, component: LogComponent, message: String, payload: [String: Any]?) {
        self.init(level: level, component: component, message: message, payload: payload,
                  session: nil, eventTimestamp: Date())
    }

    init(level: LogLevel, component: LogComponent, message: String, payload: [String: Any]?,
         session: LogSessionMetadata?, eventTimestamp: Date) {
        self.level = level.rawValue
        self.component = component.rawValue
        self.message = message
        if let payload = payload {
            // Stringify all values — keeps wire format Codable-simple.
            self.payload = payload.mapValues { String(describing: $0) }
        } else {
            self.payload = nil
        }
        self.timestamp = eventTimestamp
        self.eventTimeSinceReferenceDate = eventTimestamp.timeIntervalSinceReferenceDate
        self.session = session?.fields
    }

    private enum CodingKeys: String, CodingKey {
        case level, component, message, payload, timestamp, eventTimeSinceReferenceDate, session
    }

    /// Attribution is optional; a malformed extension must not reject the log.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        level = try container.decode(String.self, forKey: .level)
        component = try container.decode(String.self, forKey: .component)
        message = try container.decode(String.self, forKey: .message)
        payload = try container.decodeIfPresent([String: String].self, forKey: .payload)
        timestamp = try container.decode(Date.self, forKey: .timestamp)
        if let seconds = try? container.decodeIfPresent(Double.self, forKey: .eventTimeSinceReferenceDate),
           Int64(exactly: (Date(timeIntervalSinceReferenceDate: seconds)
               .timeIntervalSince1970 * 1e9).rounded(.towardZero)) != nil {
            eventTimeSinceReferenceDate = seconds
        } else {
            eventTimeSinceReferenceDate = nil
        }
        if let fields = try? container.decodeIfPresent([String: String].self, forKey: .session),
           LogSessionMetadata(fields: fields) != nil {
            session = fields
        } else {
            session = nil
        }
    }
}
