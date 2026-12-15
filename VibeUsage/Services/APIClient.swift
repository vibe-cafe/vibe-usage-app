import Foundation

/// Authenticated usage client for vibefriends.com or the configured server.
/// Requests follow the system route, pinned, and are held while that route
/// cannot be followed (`ServerTransport.pinned`, #146).
struct APIClient: Sendable {
    let server: UsageServer
    let apiKey: String
    let transport: ServerTransport

    init(server: UsageServer, apiKey: String, transport: ServerTransport = .pinned) {
        self.server = server
        self.apiKey = apiKey
        self.transport = transport
    }

    /// Tests: a session of their own.
    init(server: UsageServer, apiKey: String, session: URLSession) {
        self.init(server: server, apiKey: apiKey, transport: .session(session))
    }

    /// Fetch usage buckets for the dashboard.
    func fetchUsage(range: UsageQueryRange) async throws -> UsageResponse {
        try await get("api/usage", range: range)
    }

    /// `hourly` defaults to the range's own granularity; the new panel asks
    /// for hours on a single custom day.
    func fetchActivity(range: UsageQueryRange, filters: FilterState, hourly: Bool? = nil) async throws -> UsageActivity {
        try await get("api/usage/activity", range: range, parameters: filters.activityQueryItems + [
            URLQueryItem(name: "granularity", value: (hourly ?? range.isHourly) ? "hour" : "day"),
        ])
    }

    private func get<Response: Decodable>(
        _ path: String, range: UsageQueryRange, parameters: [URLQueryItem] = []
    ) async throws -> Response {
        guard let endpoint = server.url(for: path),
              var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw APIError.invalidURL
        }
        var queryItems = (components.queryItems ?? []) + range.queryItems
        queryItems.append(URLQueryItem(name: "tz", value: range.timeZone.identifier))
        components.queryItems = queryItems + parameters
        // URLSearchParams decodes a literal plus as a space in a project or host name.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { throw APIError.invalidURL }

        debugLog("[APIClient] GET \(path)")

        var request = URLRequest(url: url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 30

        let (data, response) = try await transport.send(request)

        guard let httpResponse = response as? HTTPURLResponse else {
            debugLog("[APIClient] ERROR: invalid response type")
            throw APIError.invalidResponse
        }

        debugLog("[APIClient] Status: \(httpResponse.statusCode), bytes: \(data.count)")

        switch httpResponse.statusCode {
        case 200:
            let decoder = JSONDecoder()
            return try decoder.decode(Response.self, from: data)
        case 401:
            throw APIError.unauthorized
        default:
            throw APIError.httpError(httpResponse.statusCode)
        }
    }

    /// Validate API key by fetching usage data (GET /api/usage?days=1)
    /// Returns the response data if valid, so we can use it immediately.
    func validateKeyAndFetch() async throws -> UsageResponse {
        // Reuse fetchUsage — 401 means invalid key
        return try await fetchUsage(range: .days(1))
    }

    enum APIError: LocalizedError {
        case invalidURL
        case invalidResponse
        case unauthorized
        case httpError(Int)

        var errorDescription: String? {
            switch self {
            case .invalidURL: "URL 无效"
            case .invalidResponse: "服务器响应异常"
            case .unauthorized: "API Key 无效"
            case .httpError(let code): "HTTP 错误 \(code)"
            }
        }
    }
}

enum UsageQueryRange: Sendable, Hashable {
    case days(Int)
    case from(Date)
    case custom(DateInterval, timeZone: TimeZone)

    static func custom(from: Date, to: Date, timeZone: TimeZone = .current) -> Self {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let days = DateInterval(
            start: calendar.startOfDay(for: from),
            end: calendar.dateInterval(of: .day, for: to)!.end
        )
        return .custom(days, timeZone: timeZone)
    }

    var timeZone: TimeZone {
        if case .custom(_, let zone) = self { return zone }
        return .current
    }

    var isHourly: Bool {
        switch self {
        case .from, .days(1): true
        default: false
        }
    }

    /// A custom range of exactly one local day (the new panel draws it by the hour).
    var isSingleCustomDay: Bool {
        guard case .custom(let days, let zone) = self else { return false }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar.dateInterval(of: .day, for: days.start) == days
    }

    /// Mirrors the inclusive lower bound parsed by the usage routes.
    func start(at now: Date) -> Date {
        switch self {
        case .from(let date): return date
        case .custom(let days, _): return days.start
        case .days(1): return now.addingTimeInterval(-86_400)
        case .days(let count):
            let calendar = Calendar.current
            return calendar.date(byAdding: .day, value: 1 - count, to: calendar.startOfDay(for: now)) ?? now
        }
    }

    var queryItems: [URLQueryItem] {
        switch self {
        case .days(let days):
            [URLQueryItem(name: "days", value: String(days))]
        case .from(let from):
            [URLQueryItem(name: "from", value: Self.isoString(from))]
        case .custom(let days, _):
            // Both endpoints include `to` and parse it with millisecond precision.
            [
                URLQueryItem(name: "from", value: Self.isoString(days.start)),
                URLQueryItem(name: "to", value: Self.isoString(days.end.addingTimeInterval(-0.001))),
            ]
        }
    }

    private static func isoString(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}

// MARK: - Device authorization flow (unauthenticated)

struct DeviceCodeResponse: Decodable, Sendable {
    let deviceCode: String
    let userCode: String
    let verificationUri: String
    let verificationUriComplete: String
    let expiresIn: Int
    let interval: Int
}

struct DevicePollResponse: Decodable, Sendable {
    let apiKey: String?
    let apiUrl: String?
    let error: String?

    func linkedServer(fallingBackTo requestedServer: UsageServer) -> UsageServer {
        guard let apiUrl, !apiUrl.isEmpty else { return requestedServer }
        return UsageServer(apiUrl)
    }
}

enum DeviceFlowError: LocalizedError {
    case denied
    case expired
    case network(String)
    case server(String)

    var errorDescription: String? {
        switch self {
        case .denied: "你拒绝了链接请求。"
        case .expired: "验证码已过期，请重新登录。"
        case .network(let msg): "网络错误：\(msg)"
        case .server(let msg): "服务端错误：\(msg)"
        }
    }
}

func requestDeviceCode(
    server: UsageServer, clientName: String, hostname: String?, transport: ServerTransport = .pinned
) async throws -> DeviceCodeResponse {
    guard let url = server.url(for: "api/usage/device/code") else {
        throw APIClient.APIError.invalidURL
    }
    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.timeoutInterval = 15
    var body: [String: String] = ["clientName": clientName]
    if let hostname { body["hostname"] = hostname }
    req.httpBody = try JSONSerialization.data(withJSONObject: body)

    let (data, response) = try await transport.send(req)
    guard let http = response as? HTTPURLResponse else {
        throw APIClient.APIError.invalidResponse
    }
    guard http.statusCode == 200 else {
        throw APIClient.APIError.httpError(http.statusCode)
    }
    return try JSONDecoder().decode(DeviceCodeResponse.self, from: data)
}

func pollDeviceCode(
    server: UsageServer, deviceCode: String, transport: ServerTransport = .pinned
) async throws -> DevicePollResponse {
    guard let url = server.url(for: "api/usage/device/poll") else {
        throw APIClient.APIError.invalidURL
    }
    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.timeoutInterval = 15
    req.httpBody = try JSONSerialization.data(withJSONObject: ["deviceCode": deviceCode])

    let (data, response) = try await transport.send(req)
    guard let http = response as? HTTPURLResponse else {
        throw APIClient.APIError.invalidResponse
    }
    // 200 covers success + pending/denied/expired (RFC 8628 style).
    // 410 is "already delivered, never replay".
    if http.statusCode == 200 || http.statusCode == 410 {
        return try JSONDecoder().decode(DevicePollResponse.self, from: data)
    }
    throw APIClient.APIError.httpError(http.statusCode)
}
