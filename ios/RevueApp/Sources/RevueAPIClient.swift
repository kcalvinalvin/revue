import Foundation
import RevueCore

struct RevueAPIError: LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
}

final class RevueAPIClient: Sendable {
    static let defaultServerURL = "https://nixos.capybara-banana.ts.net:9443"
    static let serverURLDefaultsKey = "revue.serverURL"

    let baseURLString: String

    init(baseURLString: String? = nil) {
        let stored = UserDefaults.standard.string(forKey: Self.serverURLDefaultsKey)
        let chosen = (baseURLString ?? stored ?? Self.defaultServerURL)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.baseURLString = chosen.isEmpty ? Self.defaultServerURL : chosen
    }

    private func makeURL(_ path: String, query: [URLQueryItem] = []) throws -> URL {
        guard var comps = URLComponents(string: baseURLString + path) else {
            throw RevueAPIError(message: "Invalid server URL: \(baseURLString)")
        }
        if !query.isEmpty {
            comps.queryItems = query
        }
        guard let url = comps.url else {
            throw RevueAPIError(message: "Could not build URL for \(path)")
        }
        return url
    }

    private func decode<T: Decodable>(_ type: T.Type, from request: URLRequest) async throws -> T {
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw RevueAPIError(message: "Invalid HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw RevueAPIError(message: "HTTP \(http.statusCode): \(body)")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    func fetchTunables() async throws -> Tunables {
        let req = URLRequest(url: try makeURL("/v1/tunables"), timeoutInterval: 10)
        return try await decode(Tunables.self, from: req)
    }

    func listReviews() async throws -> [ReviewSummary] {
        let req = URLRequest(url: try makeURL("/v1/reviews"), timeoutInterval: 15)
        let resp = try await decode(ReviewListResponse.self, from: req)
        return resp.reviews
    }

    func loadReview(id: String) async throws -> ReviewDetail {
        let req = URLRequest(url: try makeURL("/v1/reviews/\(id)"), timeoutInterval: 30)
        return try await decode(ReviewDetail.self, from: req)
    }

    func listCompareTargets(reviewId: String) async throws -> CompareTargetsResponse {
        let req = URLRequest(url: try makeURL("/v1/reviews/\(reviewId)/compare-targets"), timeoutInterval: 20)
        return try await decode(CompareTargetsResponse.self, from: req)
    }

    func compareReview(reviewId: String, against: String, direct: Bool = false) async throws -> ReviewCompareResponse {
        var query = [URLQueryItem(name: "against", value: against)]
        if direct {
            query.append(URLQueryItem(name: "direct", value: "true"))
        }
        let url = try makeURL("/v1/reviews/\(reviewId)/compare", query: query)
        let req = URLRequest(url: url, timeoutInterval: 45)
        return try await decode(ReviewCompareResponse.self, from: req)
    }

    func readFile(reviewId: String, sha: String, path: String) async throws -> FileContent {
        let url = try makeURL("/v1/reviews/\(reviewId)/file", query: [
            URLQueryItem(name: "sha", value: sha),
            URLQueryItem(name: "path", value: path),
        ])
        let req = URLRequest(url: url, timeoutInterval: 20)
        return try await decode(FileContent.self, from: req)
    }

    func askPeek(reviewId: String, sha: String, path: String, line: Int, character: Int) async throws -> PeekResponse {
        var req = URLRequest(url: try makeURL("/v1/reviews/\(reviewId)/ask"), timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct AskBody: Encodable {
            let kind: String
            let sha: String
            let path: String
            let line: Int
            let character: Int
        }
        req.httpBody = try JSONEncoder().encode(AskBody(kind: "peek", sha: sha, path: path, line: line, character: character))
        return try await decode(PeekResponse.self, from: req)
    }

    func askReferences(reviewId: String, sha: String, path: String, line: Int, character: Int, changedFiles: [String]) async throws -> ReferencesResponse {
        var req = URLRequest(url: try makeURL("/v1/reviews/\(reviewId)/ask"), timeoutInterval: 25)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct RefsBody: Encodable {
            let kind: String
            let sha: String
            let path: String
            let line: Int
            let character: Int
            let changedFiles: [String]
        }
        req.httpBody = try JSONEncoder().encode(RefsBody(kind: "references", sha: sha, path: path, line: line, character: character, changedFiles: changedFiles))
        return try await decode(ReferencesResponse.self, from: req)
    }

    func decide(reviewId: String, opId: String, sha: String, decision: String) async throws {
        var req = URLRequest(url: try makeURL("/v1/reviews/\(reviewId)/decide"), timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct DecideBody: Encodable {
            let opId: String
            let sha: String
            let decision: String
        }
        req.httpBody = try JSONEncoder().encode(DecideBody(opId: opId, sha: sha, decision: decision))
        let (_, response) = try await URLSession.shared.data(for: req)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw RevueAPIError(message: "Decide failed with HTTP \(http.statusCode)")
        }
    }

    func push(reviewId: String, expectedHeadSha: String) async throws -> String {
        var req = URLRequest(url: try makeURL("/v1/reviews/\(reviewId)/push"), timeoutInterval: 45)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct PushBody: Encodable {
            let expectedHeadSha: String
        }
        req.httpBody = try JSONEncoder().encode(PushBody(expectedHeadSha: expectedHeadSha))
        struct PushResp: Decodable {
            let status: String
            let output: String?
        }
        let resp = try await decode(PushResp.self, from: req)
        return resp.output ?? resp.status
    }
}
