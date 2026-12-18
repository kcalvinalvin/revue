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

    /// Closes idle keep-alive sockets in `URLSession.shared` so requests issued immediately after
    /// iPadOS foreground resume open fresh TCP connections instead of stalling on suspended sockets.
    static func flushIdleConnections() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            URLSession.shared.flush {
                continuation.resume()
            }
        }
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

    func listReviewsWithQueue() async throws -> ReviewListResponse {
        let req = URLRequest(
            url: try makeURL("/v1/reviews"),
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 15
        )
        return try await decode(ReviewListResponse.self, from: req)
    }

    func listReviews() async throws -> [ReviewSummary] {
        try await listReviewsWithQueue().reviews
    }

    func putReviewQueue(
        _ state: ReviewQueueState,
        onlyIfUninitialized: Bool = false
    ) async throws -> ReviewQueuePutResponse {
        var req = URLRequest(url: try makeURL("/v1/reviews/queue"), timeoutInterval: 15)
        req.httpMethod = "PUT"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct PutQueueBody: Encodable {
            let orderedIds: [String]
            let pinnedIds: [String]
            let dismissedFromQueueIds: [String]
            let settledHeadById: [String: String]
            let onlyIfUninitialized: Bool
        }
        req.httpBody = try JSONEncoder().encode(PutQueueBody(
            orderedIds: state.orderedIDs,
            pinnedIds: state.pinnedIDs.sorted(),
            dismissedFromQueueIds: state.dismissedFromQueueIDs.sorted(),
            settledHeadById: state.settledHeadByID,
            onlyIfUninitialized: onlyIfUninitialized
        ))
        return try await decode(ReviewQueuePutResponse.self, from: req)
    }

    func applyReviewQueueAction(_ payload: ReviewQueueActionPayload) async throws -> ReviewQueueSnapshot {
        var req = URLRequest(url: try makeURL("/v1/reviews/queue/action"), timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(payload)
        let resp = try await decode(ReviewQueueActionResponse.self, from: req)
        return resp.queue
    }

    func loadReview(id: String) async throws -> ReviewDetail {
        let req = URLRequest(
            url: try makeURL("/v1/reviews/\(id)"),
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 30
        )
        return try await decode(ReviewDetail.self, from: req)
    }

    func listCompareTargets(reviewId: String) async throws -> CompareTargetsResponse {
        let req = URLRequest(
            url: try makeURL("/v1/reviews/\(reviewId)/compare-targets"),
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 20
        )
        return try await decode(CompareTargetsResponse.self, from: req)
    }

    func compareReview(reviewId: String, against: String, direct: Bool = false) async throws -> ReviewCompareResponse {
        var query = [URLQueryItem(name: "against", value: against)]
        if direct {
            query.append(URLQueryItem(name: "direct", value: "true"))
        }
        let url = try makeURL("/v1/reviews/\(reviewId)/compare", query: query)
        let req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 45)
        return try await decode(ReviewCompareResponse.self, from: req)
    }

    func readFile(
        reviewId: String,
        sha: String,
        path: String,
        startLine: Int? = nil,
        endLine: Int? = nil
    ) async throws -> FileContent {
        var query = [
            URLQueryItem(name: "sha", value: sha),
            URLQueryItem(name: "path", value: path),
        ]
        if let startLine, startLine >= 1 {
            query.append(URLQueryItem(name: "start", value: String(startLine)))
        }
        if let endLine, endLine >= 1 {
            query.append(URLQueryItem(name: "end", value: String(endLine)))
        }
        let url = try makeURL("/v1/reviews/\(reviewId)/file", query: query)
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

    func getPushStatus(
        reviewId: String,
        remote: String? = nil,
        remoteBranch: String? = nil,
        refresh: Bool = true
    ) async throws -> PushStatus {
        var query: [URLQueryItem] = [
            URLQueryItem(name: "refresh", value: refresh ? "true" : "false"),
        ]
        if let remote, !remote.isEmpty {
            query.append(URLQueryItem(name: "remote", value: remote))
        }
        if let remoteBranch, !remoteBranch.isEmpty {
            query.append(URLQueryItem(name: "remoteBranch", value: remoteBranch))
        }
        let req = URLRequest(
            url: try makeURL("/v1/reviews/\(reviewId)/push-status", query: query),
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 20
        )
        return try await decode(PushStatus.self, from: req)
    }

    func pushBranch(
        reviewId: String,
        expectedHeadSha: String,
        remote: String,
        remoteBranch: String,
        forceWithLease: Bool,
        expectedRemoteSha: String? = nil,
        setUpstream: Bool? = nil,
        approveAll: Bool = false,
        allowUnapproved: Bool = true,
        allowRejected: Bool = false
    ) async throws -> PushResult {
        var req = URLRequest(url: try makeURL("/v1/reviews/\(reviewId)/push"), timeoutInterval: 60)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct PushBranchBody: Encodable {
            let expectedHeadSha: String
            let remote: String
            let remoteBranch: String
            let forceWithLease: Bool
            let expectedRemoteSha: String?
            let setUpstream: Bool?
            let approveAll: Bool
            let allowUnapproved: Bool
            let allowRejected: Bool
        }
        req.httpBody = try JSONEncoder().encode(PushBranchBody(
            expectedHeadSha: expectedHeadSha,
            remote: remote,
            remoteBranch: remoteBranch,
            forceWithLease: forceWithLease,
            expectedRemoteSha: expectedRemoteSha,
            setUpstream: setUpstream,
            approveAll: approveAll,
            allowUnapproved: allowUnapproved,
            allowRejected: allowRejected
        ))
        return try await decode(PushResult.self, from: req)
    }

    func createPullRequest(
        reviewId: String,
        remote: String,
        remoteBranch: String,
        baseRepo: String,
        baseBranch: String,
        title: String,
        body: String,
        draft: Bool
    ) async throws -> PullRequestInfo {
        var req = URLRequest(url: try makeURL("/v1/reviews/\(reviewId)/pull-request"), timeoutInterval: 45)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct CreatePRBody: Encodable {
            let remote: String
            let remoteBranch: String
            let baseRepo: String
            let baseBranch: String
            let title: String
            let body: String
            let draft: Bool
        }
        req.httpBody = try JSONEncoder().encode(CreatePRBody(
            remote: remote,
            remoteBranch: remoteBranch,
            baseRepo: baseRepo,
            baseBranch: baseBranch,
            title: title,
            body: body,
            draft: draft
        ))
        return try await decode(PullRequestInfo.self, from: req)
    }

    func registerReview(
        repoPath: String,
        branch: String,
        baseRef: String? = nil,
        compareRef: String? = nil,
        enqueueAtTop: Bool = false
    ) async throws -> RegisteredReviewEntry {
        var req = URLRequest(url: try makeURL("/v1/reviews/register"), timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct RegisterBody: Encodable {
            let repoPath: String
            let branch: String
            let baseRef: String
            let compareRef: String?
            let enqueueAtTop: Bool?
        }
        let trimmedBase = baseRef?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedCompare = compareRef?.trimmingCharacters(in: .whitespacesAndNewlines)
        req.httpBody = try JSONEncoder().encode(RegisterBody(
            repoPath: repoPath,
            branch: branch,
            baseRef: trimmedBase,
            compareRef: (trimmedCompare?.isEmpty == false) ? trimmedCompare : nil,
            enqueueAtTop: enqueueAtTop ? true : nil
        ))
        return try await decode(RegisteredReviewEntry.self, from: req)
    }

    func unregisterReview(reviewId: String) async throws {
        var req = URLRequest(url: try makeURL("/v1/reviews/\(reviewId)"), timeoutInterval: 15)
        req.httpMethod = "DELETE"
        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw RevueAPIError(message: "Invalid HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            let msg = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw RevueAPIError(message: "Remove from Sent failed (HTTP \(http.statusCode)): \(msg)")
        }
    }

    // MARK: - Line Comments & Live Agent Commit Editing

    func listAgentBackends(refresh: Bool = false) async throws -> AgentBackendsResponse {
        var query: [URLQueryItem] = []
        if refresh {
            query.append(URLQueryItem(name: "refresh", value: "1"))
        }
        let req = URLRequest(url: try makeURL("/v1/agent/backends", query: query), timeoutInterval: refresh ? 15 : 10)
        return try await decode(AgentBackendsResponse.self, from: req)
    }

    func listComments(reviewId: String, commitSha: String? = nil) async throws -> [LineComment] {
        var query: [URLQueryItem] = []
        if let commitSha, !commitSha.isEmpty {
            query.append(URLQueryItem(name: "commitSha", value: commitSha))
        }
        let req = URLRequest(url: try makeURL("/v1/reviews/\(reviewId)/comments", query: query), timeoutInterval: 15)
        let resp = try await decode(LineCommentsResponse.self, from: req)
        return resp.comments
    }

    func createComment(
        reviewId: String,
        anchor: LineCommentAnchor,
        body: String
    ) async throws -> LineComment {
        var req = URLRequest(url: try makeURL("/v1/reviews/\(reviewId)/comments"), timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct CreateCommentBody: Encodable {
            let commitSha: String
            let filePath: String
            let line: Int
            let oldLine: Int?
            let newLine: Int?
            let side: String
            let lineText: String?
            let tokenText: String?
            let body: String
        }
        req.httpBody = try JSONEncoder().encode(CreateCommentBody(
            commitSha: anchor.commitSha,
            filePath: anchor.filePath,
            line: anchor.line,
            oldLine: anchor.oldLine,
            newLine: anchor.newLine,
            side: anchor.side,
            lineText: anchor.lineText,
            tokenText: anchor.tokenText,
            body: body
        ))
        return try await decode(LineComment.self, from: req)
    }

    func deleteComment(reviewId: String, commentId: String) async throws {
        var req = URLRequest(url: try makeURL("/v1/reviews/\(reviewId)/comments/\(commentId)"), timeoutInterval: 15)
        req.httpMethod = "DELETE"
        let (data, response) = try await URLSession.shared.data(for: req)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            let msg = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw RevueAPIError(message: "Delete comment failed (HTTP \(http.statusCode)): \(msg)")
        }
    }

    func listEditJobs(reviewId: String) async throws -> [AgentEditJob] {
        let req = URLRequest(url: try makeURL("/v1/reviews/\(reviewId)/edits"), timeoutInterval: 15)
        let resp = try await decode(AgentEditJobsResponse.self, from: req)
        return resp.jobs
    }

    func startInlineEdit(
        reviewId: String,
        expectedHeadSha: String,
        backend: String?,
        anchor: LineCommentAnchor,
        instruction: String,
        sourceQuestionId: String? = nil
    ) async throws -> AgentEditJob {
        var req = URLRequest(url: try makeURL("/v1/reviews/\(reviewId)/edits"), timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct InlineEditBody: Encodable {
            let commitSha: String
            let expectedHeadSha: String
            let backend: String?
            let sourceQuestionId: String?
            let filePath: String
            let line: Int
            let oldLine: Int?
            let newLine: Int?
            let side: String
            let lineText: String?
            let tokenText: String?
            let instruction: String
        }
        req.httpBody = try JSONEncoder().encode(InlineEditBody(
            commitSha: anchor.commitSha,
            expectedHeadSha: expectedHeadSha,
            backend: backend,
            sourceQuestionId: sourceQuestionId,
            filePath: anchor.isCommitLevel ? "" : anchor.filePath,
            line: anchor.isCommitLevel ? 0 : anchor.line,
            oldLine: anchor.oldLine,
            newLine: anchor.newLine,
            side: anchor.side,
            lineText: anchor.lineText,
            tokenText: anchor.tokenText,
            instruction: instruction
        ))
        return try await decode(AgentEditJob.self, from: req)
    }

    func startBatchEdit(
        reviewId: String,
        commitSha: String,
        expectedHeadSha: String,
        backend: String?,
        commentIds: [String]
    ) async throws -> AgentEditJob {
        var req = URLRequest(url: try makeURL("/v1/reviews/\(reviewId)/edits"), timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct BatchEditBody: Encodable {
            let commitSha: String
            let expectedHeadSha: String
            let backend: String?
            let commentIds: [String]
        }
        req.httpBody = try JSONEncoder().encode(BatchEditBody(
            commitSha: commitSha,
            expectedHeadSha: expectedHeadSha,
            backend: backend,
            commentIds: commentIds
        ))
        return try await decode(AgentEditJob.self, from: req)
    }

    func editCommitMessage(
        reviewId: String,
        commitSha: String,
        expectedHeadSha: String,
        message: String
    ) async throws -> AgentEditJob {
        var req = URLRequest(url: try makeURL("/v1/reviews/\(reviewId)/commit-message"), timeoutInterval: 30)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct EditCommitMessageBody: Encodable {
            let commitSha: String
            let expectedHeadSha: String
            let message: String
        }
        req.httpBody = try JSONEncoder().encode(EditCommitMessageBody(
            commitSha: commitSha,
            expectedHeadSha: expectedHeadSha,
            message: message
        ))
        return try await decode(AgentEditJob.self, from: req)
    }

    func getEditJob(reviewId: String, jobId: String) async throws -> AgentEditJob {
        let req = URLRequest(url: try makeURL("/v1/reviews/\(reviewId)/edits/\(jobId)"), timeoutInterval: 8)
        return try await decode(AgentEditJob.self, from: req)
    }

    func cancelEditJob(reviewId: String, jobId: String) async throws -> AgentEditJob {
        var req = URLRequest(url: try makeURL("/v1/reviews/\(reviewId)/edits/\(jobId)/cancel"), timeoutInterval: 15)
        req.httpMethod = "POST"
        return try await decode(AgentEditJob.self, from: req)
    }

    func revertEditJob(reviewId: String, jobId: String) async throws -> AgentEditJob {
        var req = URLRequest(url: try makeURL("/v1/reviews/\(reviewId)/edits/\(jobId)/revert"), timeoutInterval: 30)
        req.httpMethod = "POST"
        return try await decode(AgentEditJob.self, from: req)
    }

    func updateQueuedEdit(
        reviewId: String,
        jobId: String,
        instruction: String?,
        backend: String? = nil
    ) async throws -> AgentEditJob {
        var req = URLRequest(url: try makeURL("/v1/reviews/\(reviewId)/edits/\(jobId)"), timeoutInterval: 15)
        req.httpMethod = "PATCH"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct UpdateQueuedEditBody: Encodable {
            let instruction: String?
            let backend: String?
        }
        req.httpBody = try JSONEncoder().encode(UpdateQueuedEditBody(instruction: instruction, backend: backend))
        return try await decode(AgentEditJob.self, from: req)
    }

    func reorderQueuedEdits(
        reviewId: String,
        jobId: String,
        beforeJobId: String?
    ) async throws -> [AgentEditJob] {
        var req = URLRequest(url: try makeURL("/v1/reviews/\(reviewId)/edits/reorder"), timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct ReorderEditsBody: Encodable {
            let jobId: String
            let beforeJobId: String?
        }
        req.httpBody = try JSONEncoder().encode(ReorderEditsBody(jobId: jobId, beforeJobId: beforeJobId))
        let resp = try await decode(AgentEditJobsResponse.self, from: req)
        return resp.jobs
    }

    // MARK: - Read-Only AI Questions & Follow-Ups

    func listQuestions(reviewId: String, commitSha: String? = nil) async throws -> [AgentQuestion] {
        var query: [URLQueryItem] = []
        if let commitSha, !commitSha.isEmpty {
            query.append(URLQueryItem(name: "commitSha", value: commitSha))
        }
        let req = URLRequest(url: try makeURL("/v1/reviews/\(reviewId)/questions", query: query), timeoutInterval: 15)
        let resp = try await decode(AgentQuestionsResponse.self, from: req)
        return resp.questions
    }

    func startQuestion(
        reviewId: String,
        backend: String?,
        model: String? = nil,
        effort: String? = nil,
        anchor: LineCommentAnchor,
        question: String
    ) async throws -> AgentQuestion {
        var req = URLRequest(url: try makeURL("/v1/reviews/\(reviewId)/questions"), timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct StartQuestionBody: Encodable {
            let commitSha: String
            let backend: String?
            let model: String?
            let effort: String?
            let filePath: String?
            let line: Int?
            let oldLine: Int?
            let newLine: Int?
            let side: String
            let lineText: String?
            let tokenText: String?
            let question: String
        }
        let body = StartQuestionBody(
            commitSha: anchor.commitSha,
            backend: backend,
            model: model,
            effort: effort,
            filePath: anchor.isCommitLevel ? nil : anchor.filePath,
            line: anchor.isCommitLevel ? nil : anchor.line,
            oldLine: anchor.oldLine,
            newLine: anchor.newLine,
            side: anchor.side,
            lineText: anchor.lineText.isEmpty ? nil : anchor.lineText,
            tokenText: anchor.tokenText,
            question: question
        )
        req.httpBody = try JSONEncoder().encode(body)
        return try await decode(AgentQuestion.self, from: req)
    }

    func getQuestion(reviewId: String, questionId: String) async throws -> AgentQuestion {
        let req = URLRequest(url: try makeURL("/v1/reviews/\(reviewId)/questions/\(questionId)"), timeoutInterval: 8)
        return try await decode(AgentQuestion.self, from: req)
    }

    func askFollowUp(
        reviewId: String,
        questionId: String,
        backend: String?,
        model: String? = nil,
        effort: String? = nil,
        question: String
    ) async throws -> AgentQuestion {
        var req = URLRequest(url: try makeURL("/v1/reviews/\(reviewId)/questions/\(questionId)/followup"), timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct FollowUpBody: Encodable {
            let backend: String?
            let model: String?
            let effort: String?
            let question: String
        }
        req.httpBody = try JSONEncoder().encode(FollowUpBody(
            backend: backend,
            model: model,
            effort: effort,
            question: question
        ))
        return try await decode(AgentQuestion.self, from: req)
    }

    func fixFromQuestion(
        reviewId: String,
        questionId: String,
        commitSha: String? = nil,
        expectedHeadSha: String,
        backend: String?,
        instruction: String
    ) async throws -> AgentEditJob {
        var req = URLRequest(url: try makeURL("/v1/reviews/\(reviewId)/questions/\(questionId)/fix"), timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct FixFromQuestionBody: Encodable {
            let commitSha: String?
            let expectedHeadSha: String
            let backend: String?
            let instruction: String
        }
        req.httpBody = try JSONEncoder().encode(FixFromQuestionBody(
            commitSha: commitSha,
            expectedHeadSha: expectedHeadSha,
            backend: backend,
            instruction: instruction
        ))
        return try await decode(AgentEditJob.self, from: req)
    }

    func cancelQuestion(reviewId: String, questionId: String) async throws -> AgentQuestion {
        var req = URLRequest(url: try makeURL("/v1/reviews/\(reviewId)/questions/\(questionId)/cancel"), timeoutInterval: 15)
        req.httpMethod = "POST"
        return try await decode(AgentQuestion.self, from: req)
    }

    func updateQueuedQuestionTurn(
        reviewId: String,
        questionId: String,
        turnId: String,
        question: String?,
        backend: String? = nil,
        model: String? = nil,
        effort: String? = nil
    ) async throws -> AgentQuestion {
        var req = URLRequest(url: try makeURL("/v1/reviews/\(reviewId)/questions/\(questionId)/turns/\(turnId)"), timeoutInterval: 15)
        req.httpMethod = "PATCH"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct UpdateTurnBody: Encodable {
            let question: String?
            let backend: String?
            let model: String?
            let effort: String?
        }
        req.httpBody = try JSONEncoder().encode(UpdateTurnBody(
            question: question,
            backend: backend,
            model: model,
            effort: effort
        ))
        return try await decode(AgentQuestion.self, from: req)
    }

    func cancelQuestionTurn(
        reviewId: String,
        questionId: String,
        turnId: String
    ) async throws -> AgentQuestion {
        var req = URLRequest(url: try makeURL("/v1/reviews/\(reviewId)/questions/\(questionId)/turns/\(turnId)/cancel"), timeoutInterval: 15)
        req.httpMethod = "POST"
        return try await decode(AgentQuestion.self, from: req)
    }

    func reorderQuestionQueue(
        reviewId: String,
        questionId: String,
        itemKind: String,
        itemId: String,
        beforeKind: String?,
        beforeId: String?
    ) async throws -> ReorderQuestionQueueResponse {
        var req = URLRequest(url: try makeURL("/v1/reviews/\(reviewId)/questions/\(questionId)/queue/reorder"), timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct ReorderQuestionQueueBody: Encodable {
            let itemKind: String
            let itemId: String
            let beforeKind: String?
            let beforeId: String?
        }
        req.httpBody = try JSONEncoder().encode(ReorderQuestionQueueBody(
            itemKind: itemKind,
            itemId: itemId,
            beforeKind: beforeKind,
            beforeId: beforeId
        ))
        return try await decode(ReorderQuestionQueueResponse.self, from: req)
    }

    func deleteQuestion(reviewId: String, questionId: String) async throws {
        var req = URLRequest(url: try makeURL("/v1/reviews/\(reviewId)/questions/\(questionId)"), timeoutInterval: 15)
        req.httpMethod = "DELETE"
        let (data, response) = try await URLSession.shared.data(for: req)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            let msg = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw RevueAPIError(message: "Delete question failed (HTTP \(http.statusCode)): \(msg)")
        }
    }

    // MARK: - Repositories & Standalone Work Queue Sessions

    func listRepos() async throws -> [RepoInfo] {
        let req = URLRequest(url: try makeURL("/v1/repos"), timeoutInterval: 15)
        let resp = try await decode(RepoListResponse.self, from: req)
        return resp.repos
    }

    func listRepoRefs(repoPath: String) async throws -> RepoRefsResponse {
        let url = try makeURL("/v1/repos/refs", query: [URLQueryItem(name: "repoPath", value: repoPath)])
        let req = URLRequest(url: url, timeoutInterval: 15)
        return try await decode(RepoRefsResponse.self, from: req)
    }

    // MARK: - Workspace Filesystem & Directory Browser

    func listDirectory(path: String? = nil, showHidden: Bool = false) async throws -> DirectoryListing {
        var query: [URLQueryItem] = []
        if let path, !path.isEmpty {
            query.append(URLQueryItem(name: "path", value: path))
        }
        if showHidden {
            query.append(URLQueryItem(name: "showHidden", value: "true"))
        }
        let url = try makeURL("/v1/fs/list", query: query)
        let req = URLRequest(url: url, timeoutInterval: 20)
        return try await decode(DirectoryListing.self, from: req)
    }

    func readFSFile(
        path: String,
        startLine: Int? = nil,
        endLine: Int? = nil
    ) async throws -> FSFileContent {
        var query = [URLQueryItem(name: "path", value: path)]
        if let startLine, startLine >= 1 {
            query.append(URLQueryItem(name: "start", value: String(startLine)))
        }
        if let endLine, endLine >= 1 {
            query.append(URLQueryItem(name: "end", value: String(endLine)))
        }
        let url = try makeURL("/v1/fs/file", query: query)
        let req = URLRequest(url: url, timeoutInterval: 25)
        return try await decode(FSFileContent.self, from: req)
    }

    func readFSRawFile(path: String) async throws -> Data {
        let url = try makeURL("/v1/fs/raw", query: [URLQueryItem(name: "path", value: path)])
        let req = URLRequest(url: url, timeoutInterval: 30)
        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw RevueAPIError(message: "Invalid HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw RevueAPIError(message: "HTTP \(http.statusCode): \(body)")
        }
        return data
    }

    func searchFS(
        rootPath: String? = nil,
        query: String,
        showHidden: Bool = false,
        limit: Int = 80
    ) async throws -> FSSearchResponse {
        var items = [URLQueryItem(name: "q", value: query)]
        if let rootPath, !rootPath.isEmpty {
            items.append(URLQueryItem(name: "root", value: rootPath))
        }
        if showHidden {
            items.append(URLQueryItem(name: "showHidden", value: "true"))
        }
        if limit > 0 {
            items.append(URLQueryItem(name: "limit", value: String(limit)))
        }
        let url = try makeURL("/v1/fs/search", query: items)
        let req = URLRequest(url: url, timeoutInterval: 15)
        return try await decode(FSSearchResponse.self, from: req)
    }

    func listWorkSessions() async throws -> WorkSessionsResponse {
        let req = URLRequest(url: try makeURL("/v1/sessions"), timeoutInterval: 15)
        return try await decode(WorkSessionsResponse.self, from: req)
    }

    func getWorkSession(sessionId: String) async throws -> WorkSession {
        let req = URLRequest(url: try makeURL("/v1/sessions/\(sessionId)"), timeoutInterval: 15)
        return try await decode(WorkSession.self, from: req)
    }

    func createWorkSession(
        repoPath: String,
        title: String? = nil,
        prompt: String,
        baseRef: String? = nil,
        branch: String? = nil,
        workspaceMode: String = "worktree",
        backend: String? = nil,
        model: String? = nil,
        effort: String? = nil,
        startMode: String = "queue"
    ) async throws -> WorkSession {
        var req = URLRequest(url: try makeURL("/v1/sessions"), timeoutInterval: 25)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct CreateSessionBody: Encodable {
            let repoPath: String
            let title: String?
            let prompt: String
            let baseRef: String?
            let branch: String?
            let workspaceMode: String
            let backend: String?
            let model: String?
            let effort: String?
            let startMode: String
        }
        req.httpBody = try JSONEncoder().encode(CreateSessionBody(
            repoPath: repoPath,
            title: title,
            prompt: prompt,
            baseRef: baseRef,
            branch: branch,
            workspaceMode: workspaceMode,
            backend: backend,
            model: model,
            effort: effort,
            startMode: startMode
        ))
        return try await decode(WorkSession.self, from: req)
    }

    func setWorkQueuePaused(_ paused: Bool) async throws -> WorkSessionsResponse {
        var req = URLRequest(url: try makeURL("/v1/sessions/queue/pause"), timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct PauseBody: Encodable {
            let paused: Bool
        }
        req.httpBody = try JSONEncoder().encode(PauseBody(paused: paused))
        return try await decode(WorkSessionsResponse.self, from: req)
    }

    func reorderWorkSessions(sessionId: String, beforeSessionId: String?) async throws -> WorkSessionsResponse {
        var req = URLRequest(url: try makeURL("/v1/sessions/reorder"), timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct ReorderBody: Encodable {
            let sessionId: String
            let beforeSessionId: String?
        }
        req.httpBody = try JSONEncoder().encode(ReorderBody(sessionId: sessionId, beforeSessionId: beforeSessionId))
        return try await decode(WorkSessionsResponse.self, from: req)
    }

    func updateQueuedWorkSession(
        sessionId: String,
        title: String? = nil,
        prompt: String? = nil,
        repoPath: String? = nil,
        baseRef: String? = nil,
        branch: String? = nil,
        workspaceMode: String? = nil,
        backend: String? = nil,
        model: String? = nil,
        effort: String? = nil
    ) async throws -> WorkSession {
        var req = URLRequest(url: try makeURL("/v1/sessions/\(sessionId)"), timeoutInterval: 15)
        req.httpMethod = "PATCH"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct UpdateBody: Encodable {
            let title: String?
            let prompt: String?
            let repoPath: String?
            let baseRef: String?
            let branch: String?
            let workspaceMode: String?
            let backend: String?
            let model: String?
            let effort: String?
        }
        req.httpBody = try JSONEncoder().encode(UpdateBody(
            title: title,
            prompt: prompt,
            repoPath: repoPath,
            baseRef: baseRef,
            branch: branch,
            workspaceMode: workspaceMode,
            backend: backend,
            model: model,
            effort: effort
        ))
        return try await decode(WorkSession.self, from: req)
    }

    func startQueuedWorkSession(sessionId: String) async throws -> WorkSession {
        var req = URLRequest(url: try makeURL("/v1/sessions/\(sessionId)/start"), timeoutInterval: 20)
        req.httpMethod = "POST"
        return try await decode(WorkSession.self, from: req)
    }

    func cancelWorkSession(sessionId: String) async throws -> WorkSession {
        var req = URLRequest(url: try makeURL("/v1/sessions/\(sessionId)/cancel"), timeoutInterval: 15)
        req.httpMethod = "POST"
        return try await decode(WorkSession.self, from: req)
    }

    func setWorkSessionSettled(sessionId: String, settled: Bool) async throws -> WorkSession {
        var req = URLRequest(url: try makeURL("/v1/sessions/\(sessionId)/settle"), timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct SettleBody: Encodable {
            let settled: Bool
        }
        req.httpBody = try JSONEncoder().encode(SettleBody(settled: settled))
        return try await decode(WorkSession.self, from: req)
    }

    func deleteWorkSession(sessionId: String, removeWorktree: Bool = false) async throws {
        var query: [URLQueryItem] = []
        if removeWorktree {
            query.append(URLQueryItem(name: "removeWorktree", value: "true"))
        }
        var req = URLRequest(url: try makeURL("/v1/sessions/\(sessionId)", query: query), timeoutInterval: 20)
        req.httpMethod = "DELETE"
        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw RevueAPIError(message: "Invalid HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            let msg = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw RevueAPIError(message: "Delete session failed (HTTP \(http.statusCode)): \(msg)")
        }
    }

    func addWorkSessionTurn(
        sessionId: String,
        prompt: String,
        backend: String? = nil,
        model: String? = nil,
        effort: String? = nil
    ) async throws -> WorkSession {
        var req = URLRequest(url: try makeURL("/v1/sessions/\(sessionId)/turns"), timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct AddTurnBody: Encodable {
            let prompt: String
            let backend: String?
            let model: String?
            let effort: String?
        }
        req.httpBody = try JSONEncoder().encode(AddTurnBody(
            prompt: prompt,
            backend: backend,
            model: model,
            effort: effort
        ))
        return try await decode(WorkSession.self, from: req)
    }

    func updateQueuedWorkSessionTurn(
        sessionId: String,
        turnId: String,
        prompt: String? = nil,
        backend: String? = nil,
        model: String? = nil,
        effort: String? = nil
    ) async throws -> WorkSession {
        var req = URLRequest(url: try makeURL("/v1/sessions/\(sessionId)/turns/\(turnId)"), timeoutInterval: 15)
        req.httpMethod = "PATCH"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct UpdateTurnBody: Encodable {
            let prompt: String?
            let backend: String?
            let model: String?
            let effort: String?
        }
        req.httpBody = try JSONEncoder().encode(UpdateTurnBody(
            prompt: prompt,
            backend: backend,
            model: model,
            effort: effort
        ))
        return try await decode(WorkSession.self, from: req)
    }

    func cancelWorkSessionTurn(sessionId: String, turnId: String) async throws -> WorkSession {
        var req = URLRequest(url: try makeURL("/v1/sessions/\(sessionId)/turns/\(turnId)/cancel"), timeoutInterval: 15)
        req.httpMethod = "POST"
        return try await decode(WorkSession.self, from: req)
    }

    func reorderWorkSessionTurns(sessionId: String, turnId: String, beforeTurnId: String?) async throws -> WorkSession {
        var req = URLRequest(url: try makeURL("/v1/sessions/\(sessionId)/turns/reorder"), timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct ReorderTurnsBody: Encodable {
            let turnId: String
            let beforeTurnId: String?
        }
        req.httpBody = try JSONEncoder().encode(ReorderTurnsBody(turnId: turnId, beforeTurnId: beforeTurnId))
        return try await decode(WorkSession.self, from: req)
    }

    // MARK: - Server Speech-to-Text (Whisper)

    struct TranscribeResponse: Decodable, Sendable {
        let text: String
        let engine: String
        let model: String?
        let durationMs: Int64?
    }

    func transcribeAudio(
        audioData: Data,
        filename: String = "dictation.m4a",
        hints: [String] = [],
        language: String = "en"
    ) async throws -> TranscribeResponse {
        var req = URLRequest(url: try makeURL("/v1/transcribe"), timeoutInterval: 90)
        req.httpMethod = "POST"
        let boundary = "Boundary-\(UUID().uuidString)"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        func appendTextField(name: String, value: String) {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
            body.append(Data("\(value)\r\n".utf8))
        }

        if !language.isEmpty {
            appendTextField(name: "language", value: language)
        }
        if !hints.isEmpty,
           let encodedHints = try? JSONEncoder().encode(Array(hints.prefix(64))),
           let hintsJSON = String(data: encodedHints, encoding: .utf8) {
            appendTextField(name: "hints", value: hintsJSON)
        }

        let safeFilename = filename
            .replacingOccurrences(of: "\"", with: "")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
        let effectiveFilename = safeFilename.isEmpty ? "dictation.m4a" : safeFilename
        let mimeType = effectiveFilename.lowercased().hasSuffix(".wav") ? "audio/wav" : "audio/mp4"
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"\(effectiveFilename)\"\r\n".utf8))
        body.append(Data("Content-Type: \(mimeType)\r\n\r\n".utf8))
        body.append(audioData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        req.httpBody = body
        return try await decode(TranscribeResponse.self, from: req)
    }
}
