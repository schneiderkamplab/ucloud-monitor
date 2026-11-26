import Foundation

// MARK: - API models (subset of `frontend-web/webclient/app/UCloud/index.ts`)

struct Job: Codable {
    let id: String
    let owner: JobOwner?
    let specification: JobSpec?
    let status: JobStatus?
    let updates: [JobUpdate]?
}

struct JobUpdate: Codable {
    let status: String?
}

struct JobOwner: Codable {
    let createdBy: String?
    let project: String?
}

struct JobSpec: Codable {
    let name: String?
    let application: AppRef?
    let product: ProductRef?
}

struct AppRef: Codable {
    let name: String?
    let version: String?
}

struct ProductRef: Codable {
    let id: String?
    let category: String?
    let provider: String?
}

struct JobStatus: Codable {
    let state: String?
    let startedAt: Double?
    let expiresAt: Double?
    let resolvedApplication: ResolvedApplication?
    let resolvedSupport: ResolvedSupport?
}

struct ResolvedApplication: Codable {
    let metadata: AppMetadata?
    let invocation: AppInvocation?
}

struct AppMetadata: Codable {
    let title: String?
    let flavorName: String?
}

struct AppInvocation: Codable {
    let applicationType: String?
}

struct ResolvedSupport: Codable {
    let support: SupportBuckets?
}

struct SupportBuckets: Codable {
    let docker: SupportFlags?
    let native: SupportFlags?
    let virtualMachine: SupportFlags?
}

struct SupportFlags: Codable {
    let utilization: Bool?
}

/// `jobs.retrieveUtilization` response. `gpu`/`gpuMemory` are not sent by the
/// backend today; they are decoded so the UI picks them up automatically if
/// the API grows them.
struct Utilization: Codable {
    let capacity: CpuAndMemory?
    let usedCapacity: CpuAndMemory?
    let queueStatus: QueueStatus?
}

struct CpuAndMemory: Codable {
    let cpu: Double?
    let memory: Double?
    let gpu: Double?
    let gpuMemory: Double?
}

struct QueueStatus: Codable {
    let running: Int?
    let pending: Int?
}

struct UCloudProject: Codable, Identifiable {
    let id: String
    let specification: ProjectSpecification?

    var title: String? { specification?.title }
}

struct ProjectSpecification: Codable {
    let title: String?
}

struct UCloudApiError: Error, LocalizedError {
    let status: Int
    let message: String

    var errorDescription: String? { message }
}

// MARK: - Client

/// Mirrors the auth flow of `provider-integration/shared/pkg/rpc/client.go`:
/// `POST {base}/auth/refresh` with the refresh token as bearer, then
/// `Authorization: Bearer <accessToken>` on API calls.
final class ApiClient {
    private var accessToken: String?
    private var accessExpiry: Date = .distantPast

    func currentToken(base: String, refreshToken: String) async throws -> String {
        if let token = accessToken, Date() < accessExpiry { return token }
        return try await refresh(base: base, refreshToken: refreshToken)
    }

    func forceRefresh(base: String, refreshToken: String) async throws -> String {
        accessToken = nil
        return try await refresh(base: base, refreshToken: refreshToken)
    }

    private func refresh(base: String, refreshToken: String) async throws -> String {
        guard let url = URL(string: base + "/auth/refresh") else {
            throw UCloudApiError(status: 0, message: "Invalid environment URL: \(base)")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(refreshToken)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await URLSession.shared.data(for: request)
        let http = try httpStatus(response, data: data)
        struct RefreshResponse: Codable { let accessToken: String }
        let decoded = try JSONDecoder().decode(RefreshResponse.self, from: data)
        guard !decoded.accessToken.isEmpty else {
            throw UCloudApiError(status: http.statusCode, message: "Refresh response contained no access token")
        }
        accessToken = decoded.accessToken
        accessExpiry = jwtExpiry(decoded.accessToken) ?? Date().addingTimeInterval(55 * 60)
        return decoded.accessToken
    }

    func browseProjects(base: String, token: String) async throws -> [UCloudProject] {
        var components = URLComponents(string: base + "/api/projects/v2/browse")!
        components.queryItems = [
            URLQueryItem(name: "itemsPerPage", value: "100"),
            URLQueryItem(name: "includeMembers", value: "false"),
        ]
        var request = URLRequest(url: components.url!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await URLSession.shared.data(for: request)
        _ = try httpStatus(response, data: data)
        struct PageV2: Codable { let items: [UCloudProject] }
        return try JSONDecoder().decode(PageV2.self, from: data).items
            .sorted { ($0.title ?? "") < ($1.title ?? "") }
    }

    func browseJobs(base: String, token: String, state: String, project: String?) async throws -> [Job] {
        var components = URLComponents(string: base + "/api/jobs/browse")!
        components.queryItems = [
            URLQueryItem(name: "itemsPerPage", value: "50"),
            URLQueryItem(name: "filterState", value: state),
            URLQueryItem(name: "includeApplication", value: "true"),
            URLQueryItem(name: "includeSupport", value: "true"),
            // Carries the job's status messages, which include the SSH
            // endpoint announcement ("SSH: Connected! Available at: …").
            URLQueryItem(name: "includeUpdates", value: "true"),
            URLQueryItem(name: "consistency", value: "PREFER"),
        ]
        var request = URLRequest(url: components.url!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let project = project {
            request.setValue(project, forHTTPHeaderField: "Project")
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        _ = try httpStatus(response, data: data)
        struct PageV2: Codable { let items: [Job] }
        return try JSONDecoder().decode(PageV2.self, from: data).items
    }

    func retrieveUtilization(base: String, token: String, jobId: String, project: String?) async throws -> Utilization {
        var components = URLComponents(string: base + "/api/jobs/retrieveUtilization")!
        components.queryItems = [URLQueryItem(name: "jobId", value: jobId)]
        var request = URLRequest(url: components.url!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let project = project {
            request.setValue(project, forHTTPHeaderField: "Project")
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        _ = try httpStatus(response, data: data)
        return try JSONDecoder().decode(Utilization.self, from: data)
    }

    /// `POST /api/jobs/terminate` — the wire format of the CLI's
    /// `JobsTerminate.Invoke(BulkRequestOf(FindByStringId{...}))`: a bare
    /// bulk body of ids (no `type` discriminators).
    func terminateJob(base: String, token: String, jobId: String, project: String?) async throws {
        var request = URLRequest(url: URL(string: base + "/api/jobs/terminate")!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let project = project {
            request.setValue(project, forHTTPHeaderField: "Project")
        }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Bulk: Codable { let items: [Item] }
        struct Item: Codable { let id: String }
        request.httpBody = try JSONEncoder().encode(Bulk(items: [Item(id: jobId)]))

        let (data, response) = try await URLSession.shared.data(for: request)
        _ = try httpStatus(response, data: data)
    }

    /// `POST /api/jobs/extend` — the wire format of the CLI's `JobsExtend`
    /// and the web client's +1/+8/+24 buttons: a bare bulk of
    /// `{jobId, requestedTime}` items, the time as `{hours, minutes, seconds}`.
    func extendJob(base: String, token: String, jobId: String, hours: Int, project: String?) async throws {
        var request = URLRequest(url: URL(string: base + "/api/jobs/extend")!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let project = project {
            request.setValue(project, forHTTPHeaderField: "Project")
        }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        struct Bulk: Codable { let items: [Item] }
        struct Item: Codable {
            let jobId: String
            let requestedTime: RequestedTime
        }
        struct RequestedTime: Codable {
            let hours: Int
            let minutes: Int
            let seconds: Int
        }
        request.httpBody = try JSONEncoder().encode(
            Bulk(items: [Item(jobId: jobId,
                              requestedTime: RequestedTime(hours: hours, minutes: 0, seconds: 0))]))

        let (data, response) = try await URLSession.shared.data(for: request)
        _ = try httpStatus(response, data: data)
    }

    private func httpStatus(_ response: URLResponse, data: Data) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else {
            throw UCloudApiError(status: 0, message: "Unexpected response")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw UCloudApiError(status: http.statusCode, message: errorReason(data) ?? "HTTP \(http.statusCode)")
        }
        return http
    }

    private func errorReason(_ data: Data) -> String? {
        struct Why: Codable { let why: String? }
        if let why = try? JSONDecoder().decode(Why.self, from: data).why { return why }
        return nil
    }

    private func jwtExpiry(_ jwt: String) -> Date? {
        let parts = jwt.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var payload = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while payload.count % 4 != 0 { payload += "=" }
        guard let data = Data(base64Encoded: payload) else { return nil }
        struct Claims: Codable { let exp: Double? }
        guard let exp = (try? JSONDecoder().decode(Claims.self, from: data))?.exp else { return nil }
        return Date(timeIntervalSince1970: exp - 60)
    }
}
