import AgentGlanceCore
import Foundation

/// Asks OpenAI for the user's Codex Cloud tasks with Codex's own login, read fresh for every
/// request (Codex renews it in place) and never kept.
actor CodexCloudClient: CloudListing {
    private let session = TokenRedirectGuard.session()

    func forget() {}

    func list() async -> Result<[CloudSession], CloudProblem> {
        let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/auth.json")
        guard let auth = try? Data(contentsOf: file), let login = CodexLogin.headers(authFile: auth) else {
            return .failure(CloudProblem(message: "Codex Cloud: Codex isn't signed in with ChatGPT"))
        }
        var request = URLRequest(url: CodexCloud.url)
        request.httpMethod = "POST"
        request.httpBody = CodexCloud.requestBody
        for (name, value) in login { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue("codex", forHTTPHeaderField: "X-OpenAI-Product-Sku")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else {
            return .failure(CloudProblem(message: "Codex Cloud: offline"))
        }
        switch http.statusCode {
        case 200:
            guard let rows = CodexCloud.parse(data) else {
                return .failure(CloudProblem(message: "Codex Cloud: unrecognized response", status: 200))
            }
            return .success(rows)
        case 401, 403:
            return .failure(CloudProblem(message: "Codex Cloud: login refused (open the ChatGPT app)", status: http.statusCode))
        case 429:
            let after = http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
            return .failure(CloudProblem(message: "Codex Cloud: rate limited, retrying", status: 429, retryAfter: after))
        default:
            return .failure(CloudProblem(message: "Codex Cloud: HTTP \(http.statusCode)", status: http.statusCode))
        }
    }
}
