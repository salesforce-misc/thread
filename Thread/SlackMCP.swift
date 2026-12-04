/*
 * Copyright (c) 2026, Salesforce, Inc.
 * SPDX-License-Identifier: Apache-2.0
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

import AppKit
import CryptoKit
import Network
import SwiftUI

/// Slack's hosted MCP server, with the client id supplied in
/// Settings. The redirect matches the Claude Code callback that Slack apps
/// register for port 3118.
enum SlackMCP {
    static let enabledKey = "slack.mcp.enabled"
    static let autoCreateKey = "slack.mcp.autoCreate"
    static let notifyKey = "slack.mcp.notify"
    static let clientIDKey = "slack.mcp.clientID"
    static let redirectURI = "http://localhost:3118/callback"
    static let authorizeEndpoint = URL(string: "https://slack.com/oauth/v2_user/authorize")!
    static let tokenEndpoint = URL(string: "https://slack.com/api/oauth.v2.user.access")!
    static let authTestEndpoint = URL(string: "https://slack.com/api/auth.test")!
    static let resource = "https://mcp.slack.com"
    static let callbackPort: UInt16 = 3118

    /// Scopes the MCP server publishes. A harness asks for this list.
    static let scopes = [
        "canvases:read", "canvases:write",
        "channels:history", "channels:read", "channels:write",
        "chat:write", "emoji:read",
        "files:read", "files:write",
        "groups:history", "groups:read", "groups:write",
        "im:history", "im:read", "im:write",
        "lists:read", "lists:write",
        "mpim:history", "mpim:read", "mpim:write",
        "reactions:read", "reactions:write",
        "search:read.files", "search:read.im", "search:read.mpim",
        "search:read.private", "search:read.public", "search:read.users",
        "users:read", "users:read.email",
    ]
}

struct SlackSettingsPane: View {
    @AppStorage(SlackMCP.enabledKey) private var enabled = false
    @AppStorage(SlackMCP.autoCreateKey) private var autoCreate = false
    @AppStorage(SlackMCP.notifyKey) private var notifyMe = false
    @AppStorage(SlackMCP.clientIDKey) private var clientID = ""
    @ObservedObject private var auth = SlackMCPController.shared

    var body: some View {
        Section("Slack Canvas") {
            Toggle("Enable Integration", isOn: $enabled)
                .listRowSeparator(.hidden)
            Text("Thread sends a note to Slack as a canvas: the summary, the tasks as a checklist, and the transcript. This is one way. Edits in Slack do not come back to Thread.")
                .font(.callout)
                .foregroundStyle(.secondary)
            if auth.connectedLabel != nil {
                SecureField("Client ID", text: $clientID)
                if let connected = auth.connectedLabel {
                    Label(connected, systemImage: "checkmark.circle.fill")
                }
                Button(auth.isDisconnecting ? "Disconnecting…" : "Disconnect") {
                    auth.disconnect()
                }
                .disabled(auth.isBusy || auth.isDisconnecting)
                Toggle("Auto-create canvas", isOn: $autoCreate)
                    .disabled(!enabled)
                    .listRowSeparator(.hidden)
                Text("When a new recording stops, Thread makes a Slack canvas from the summary. If the note already has a canvas, that canvas is updated.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Toggle("Notify me", isOn: $notifyMe)
                    .disabled(!enabled)
                    .listRowSeparator(.hidden)
                Text("Sends you a Slack message with the canvas link. This happens when a call ends, or when a summary or note change updates the canvas.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                Text("Thread talks to Slack's MCP server. Paste the client id from your Slack app. Turning this off keeps the login in Keychain. Disconnect removes it.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                stepsLink
                    .font(.callout)
                    .textSelection(.enabled)
                if enabled {
                    SecureField("Client ID", text: $clientID)
                    Button(auth.isBusy ? "Waiting for Slack…" : "Authenticate") {
                        auth.start(clientID: clientID)
                    }
                    .disabled(auth.isBusy || clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            if let error = auth.lastError {
                Text(error)
                    .foregroundStyle(.red)
            }
        }
        .onChange(of: enabled) { _, on in
            if !on {
                autoCreate = false
                notifyMe = false
            }
        }
    }

    /// The harness guide and the redirect Thread is listening on, on one line.
    private var stepsLink: Text {
        var lead = AttributedString("Use ")
        lead.foregroundColor = .secondary
        var steps = AttributedString("these steps")
        steps.link = URL(string: "https://docs.slack.dev/ai/slack-mcp-server/connect-to-harnesses")
        steps.underlineStyle = .single
        steps.foregroundColor = Color(nsColor: .linkColor)
        var tail = AttributedString(" for this connection to get the details we need. Add this redirect on the Slack app: \(SlackMCP.redirectURI)")
        tail.foregroundColor = .secondary
        return Text(lead + steps + tail)
    }
}

@MainActor
final class SlackMCPController: ObservableObject {
    static let shared = SlackMCPController()

    @Published private(set) var isBusy = false
    @Published private(set) var isDisconnecting = false
    @Published private(set) var connectedLabel: String?
    @Published private(set) var lastError: String?

    private var task: Task<Void, Never>?
    private let loopback = SlackLoopback()

    private init() {
        reload()
    }

    func reload() {
        guard let session = SlackMCPKeychain.load() else {
            connectedLabel = nil
            return
        }
        connectedLabel = session.label
        Task { [weak self] in
            await self?.useFullName(session)
        }
    }

    /// Slack's login name is the handle. The profile carries the full name.
    private func useFullName(_ session: SlackMCPSession) async {
        guard let name = await Self.fullName(token: session.accessToken),
              name != session.user
        else { return }
        var updated = session
        updated.user = name
        SlackMCPKeychain.save(updated)
        connectedLabel = updated.label
    }

    /// The refresh token was rejected. The checkmark has to come down.
    func noteExpiredLogin() {
        connectedLabel = nil
        lastError = "Slack needs to be connected again."
    }

    /// Drops the login on this Mac and asks Slack to revoke the token.
    func disconnect() {
        guard !isBusy, !isDisconnecting else { return }
        let token = SlackMCPKeychain.load()?.accessToken
        SlackMCPKeychain.delete()
        connectedLabel = nil
        lastError = nil
        guard let token, !token.isEmpty else { return }
        isDisconnecting = true
        Task { [weak self] in
            defer { self?.isDisconnecting = false }
            do {
                try await Self.revoke(token)
            } catch {
                self?.lastError = error.localizedDescription
            }
        }
    }

    func start(clientID: String) {
        let id = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, !isBusy else { return }
        lastError = nil
        isBusy = true
        task?.cancel()
        loopback.stop()
        task = Task { [weak self] in
            await self?.run(clientID: id)
        }
    }

    private func run(clientID: String) async {
        defer { isBusy = false }
        let verifier = Self.codeVerifier()
        let state = Self.randomToken(count: 24)
        do {
            try await loopback.start(port: SlackMCP.callbackPort)
        } catch {
            lastError = "Port \(SlackMCP.callbackPort) is already in use."
            return
        }
        guard let url = Self.authorizeURL(clientID: clientID, verifier: verifier, state: state) else {
            loopback.stop()
            lastError = "Could not open Slack."
            return
        }
        NSWorkspace.shared.open(url)
        let outcome = await loopback.wait(timeout: .seconds(180))
        guard !Task.isCancelled else { return }
        switch outcome {
        case .failure:
            lastError = "Slack did not finish the login."
        case .success(let components):
            await finish(components, clientID: clientID, verifier: verifier, state: state)
        }
    }

    private func finish(_ components: URLComponents, clientID: String, verifier: String, state: String) async {
        let items = components.queryItems ?? []
        func value(_ name: String) -> String? {
            items.first { $0.name == name }?.value
        }
        if value("state") != state {
            lastError = "Slack returned a login Thread did not start."
            return
        }
        if let error = value("error"), !error.isEmpty {
            let detail = value("error_description")
            lastError = detail?.isEmpty == false ? detail! : error
            return
        }
        guard let code = value("code"), !code.isEmpty else {
            lastError = "Slack did not return a login code."
            return
        }
        do {
            let token = try await Self.exchange(code: code, clientID: clientID, verifier: verifier)
            let who = try await Self.identify(token: token.accessToken)
            let name = await Self.fullName(token: token.accessToken) ?? who.user
            let session = SlackMCPSession(
                accessToken: token.accessToken,
                refreshToken: token.refreshToken,
                expiresAt: token.expiresAt,
                team: who.team,
                user: name
            )
            SlackMCPKeychain.save(session)
            connectedLabel = session.label
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    private static func authorizeURL(clientID: String, verifier: String, state: String) -> URL? {
        var components = URLComponents(url: SlackMCP.authorizeEndpoint, resolvingAgainstBaseURL: false)
        components?.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: SlackMCP.redirectURI),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: codeChallenge(verifier)),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "scope", value: SlackMCP.scopes.joined(separator: " ")),
            URLQueryItem(name: "resource", value: SlackMCP.resource),
        ]
        return components?.url
    }

    private static func exchange(code: String, clientID: String, verifier: String) async throws -> (accessToken: String, refreshToken: String?, expiresAt: Date?) {
        var request = URLRequest(url: SlackMCP.tokenEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = form([
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": SlackMCP.redirectURI,
            "client_id": clientID,
            "code_verifier": verifier,
        ])
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw SlackMCPError(message: "Slack refused the login (\(http.statusCode)).")
        }
        let decoded = try JSONDecoder().decode(SlackTokenResponse.self, from: data)
        if decoded.ok == false {
            throw SlackMCPError(message: decoded.error ?? "Slack refused the login.")
        }
        guard let accessToken = decoded.accessToken, !accessToken.isEmpty else {
            throw SlackMCPError(message: decoded.error ?? "Slack did not return a token.")
        }
        return (accessToken, decoded.refreshToken, decoded.expiresAt)
    }

    private static func revoke(_ token: String) async throws {
        var request = URLRequest(url: URL(string: "https://slack.com/api/auth.revoke")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = form(["token": token])
        let (data, _) = try await URLSession.shared.data(for: request)
        let decoded = try JSONDecoder().decode(SlackAuthTest.self, from: data)
        if decoded.ok { return }
        if decoded.error == "invalid_auth" || decoded.error == "token_revoked" { return }
        throw SlackMCPError(message: "Disconnected on this Mac. Slack did not revoke the login.")
    }

    private static func identify(token: String) async throws -> (team: String?, user: String?) {
        var request = URLRequest(url: SlackMCP.authTestEndpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, _) = try await URLSession.shared.data(for: request)
        let decoded = try JSONDecoder().decode(SlackAuthTest.self, from: data)
        guard decoded.ok else {
            throw SlackMCPError(message: decoded.error ?? "Slack did not accept the login.")
        }
        return (decoded.team, decoded.user)
    }

    /// `users.info` returns `real_name`. `auth.test` only returns the handle.
    private static func fullName(token: String) async -> String? {
        guard let userID = await userID(token: token) else { return nil }
        var request = URLRequest(url: URL(string: "https://slack.com/api/users.info")!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = form(["token": token, "user": userID])
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let decoded = try? JSONDecoder().decode(SlackUserInfo.self, from: data),
              decoded.ok
        else { return nil }
        let name = decoded.user?.profile?.realNameNormalized
            ?? decoded.user?.realName
            ?? decoded.user?.profile?.realName
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func userID(token: String) async -> String? {
        var request = URLRequest(url: SlackMCP.authTestEndpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let decoded = try? JSONDecoder().decode(SlackAuthTest.self, from: data),
              decoded.ok
        else { return nil }
        return decoded.userID
    }

    private static func form(_ fields: [String: String]) -> Data {
        var components = URLComponents()
        components.queryItems = fields.map { URLQueryItem(name: $0.key, value: $0.value) }
        return Data((components.percentEncodedQuery ?? "").utf8)
    }

    private static func codeVerifier() -> String {
        randomToken(count: 64)
    }

    private static func codeChallenge(_ verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return Data(digest).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func randomToken(count: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

private struct SlackTokenResponse: Decodable {
    var ok: Bool?
    var error: String?
    var accessToken: String?
    var refreshToken: String?
    var expiresIn: Int?

    enum CodingKeys: String, CodingKey {
        case ok, error
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case expiresIn = "expires_in"
    }

    var expiresAt: Date? {
        guard let expiresIn, expiresIn > 0 else { return nil }
        return Date().addingTimeInterval(TimeInterval(expiresIn))
    }
}

private struct SlackAuthTest: Decodable {
    var ok: Bool
    var error: String?
    var team: String?
    var user: String?
    var userID: String?

    enum CodingKeys: String, CodingKey {
        case ok, error, team, user
        case userID = "user_id"
    }
}

private struct SlackUserInfo: Decodable {
    var ok: Bool
    var user: SlackUser?

    struct SlackUser: Decodable {
        var realName: String?
        var profile: Profile?

        enum CodingKeys: String, CodingKey {
            case profile
            case realName = "real_name"
        }
    }

    struct Profile: Decodable {
        var realName: String?
        var realNameNormalized: String?

        enum CodingKeys: String, CodingKey {
            case realName = "real_name"
            case realNameNormalized = "real_name_normalized"
        }
    }
}

struct SlackMCPError: LocalizedError {
    var message: String
    var errorDescription: String? { message }
}

private struct SlackMCPSession: Codable {
    var accessToken: String
    var refreshToken: String?
    /// When the access token stops working. Nil for a login saved before refresh existed.
    var expiresAt: Date?
    var team: String?
    var user: String?

    var label: String {
        switch (user, team) {
        case let (user?, team?):
            return "Connected as \(user) in \(team)"
        case let (user?, nil):
            return "Connected as \(user)"
        case let (nil, team?):
            return "Connected to \(team)"
        default:
            return "Connected"
        }
    }
}

private enum SlackMCPKeychain {
    private static var service: String {
        (Bundle.main.bundleIdentifier ?? "com.thread.app.dev") + ".slackmcp"
    }

    static func load() -> SlackMCPSession? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "session",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data
        else { return nil }
        return try? JSONDecoder().decode(SlackMCPSession.self, from: data)
    }

    static func save(_ session: SlackMCPSession) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "session",
        ]
        guard let data = try? JSONEncoder().encode(session) else { return }
        let updated = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if updated == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
            SecItemAdd(add as CFDictionary, nil)
        }
    }

    static func delete() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "session",
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// One localhost listener for Slack's browser redirect.
private final class SlackLoopback: @unchecked Sendable {
    private let lock = NSLock()
    private var listener: NWListener?
    private var waiter: CheckedContinuation<URLComponents, Error>?
    private var pending: Result<URLComponents, Error>?

    func start(port: UInt16) async throws {
        stop()
        // stop() records a cancellation for whoever was waiting. A new login
        // is not that waiter, so drop it or wait() returns before the browser does.
        lock.lock()
        pending = nil
        lock.unlock()
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw SlackMCPError(message: "Port \(port) is already in use.")
        }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters, on: nwPort)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            self?.receive(connection)
        }
        try await withCheckedThrowingContinuation { (ready: CheckedContinuation<Void, Error>) in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    ready.resume()
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    ready.resume(throwing: error)
                case .cancelled:
                    listener.stateUpdateHandler = nil
                    ready.resume(throwing: CancellationError())
                default:
                    break
                }
            }
            listener.start(queue: .global(qos: .userInitiated))
        }
    }

    func wait(timeout: Duration) async -> Result<URLComponents, Error> {
        await withTaskGroup(of: Result<URLComponents, Error>.self) { group in
            group.addTask { [self] in
                do {
                    let value = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URLComponents, Error>) in
                        self.lock.lock()
                        if let pending = self.pending {
                            self.pending = nil
                            self.lock.unlock()
                            cont.resume(with: pending)
                            return
                        }
                        self.waiter = cont
                        self.lock.unlock()
                    }
                    return .success(value)
                } catch {
                    return .failure(error)
                }
            }
            group.addTask { [self] in
                do {
                    try await Task.sleep(for: timeout)
                } catch {
                    return .failure(CancellationError())
                }
                self.finish(.failure(CancellationError()))
                return .failure(CancellationError())
            }
            let first = await group.next() ?? .failure(CancellationError())
            group.cancelAll()
            stop()
            return first
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        finish(.failure(CancellationError()))
    }

    private func receive(_ connection: NWConnection) {
        connection.start(queue: .global(qos: .userInitiated))
        read(connection, buffer: Data())
    }

    private func read(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var next = buffer
            if let data { next.append(data) }
            if let headerEnd = next.range(of: Data("\r\n\r\n".utf8)) {
                let head = next.subdata(in: next.startIndex..<headerEnd.lowerBound)
                let line = String(data: head, encoding: .utf8)?
                    .split(separator: "\r\n", maxSplits: 1)
                    .first
                    .map(String.init) ?? ""
                self.reply(connection, requestLine: line)
                return
            }
            if isComplete || error != nil {
                connection.cancel()
                return
            }
            if next.count > 16384 {
                connection.cancel()
                return
            }
            self.read(connection, buffer: next)
        }
    }

    private func reply(_ connection: NWConnection, requestLine: String) {
        let parts = requestLine.split(separator: " ")
        let target = parts.count >= 2 ? String(parts[1]) : "/"
        let components = URLComponents(string: "http://localhost" + target)
        let page: String
        if let components, components.path == "/callback" || components.path.hasPrefix("/callback/") {
            page = "<!doctype html><meta charset=\"utf-8\"><title>Thread</title><p>Slack is connected. You can close this window.</p>"
            finish(.success(components))
        } else {
            page = "<!doctype html><meta charset=\"utf-8\"><title>Thread</title><p>Nothing here.</p>"
        }
        var response = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nConnection: close\r\n"
        response += "Content-Length: \(page.utf8.count)\r\n\r\n\(page)"
        connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func finish(_ result: Result<URLComponents, Error>) {
        lock.lock()
        if let waiter {
            self.waiter = nil
            lock.unlock()
            waiter.resume(with: result)
            return
        }
        if pending == nil { pending = result }
        lock.unlock()
    }
}

/// Words on the Slack pill while a canvas is checked or written. No ellipsis.
@MainActor
final class SlackCanvasActivity: ObservableObject {
    static let shared = SlackCanvasActivity()

    enum Phase {
        case idle, reviewing, updating, creating
    }

    @Published private(set) var phase: Phase = .idle

    var label: String {
        switch phase {
        case .idle: return ""
        case .reviewing: return "Reviewing"
        case .updating: return "Updating"
        case .creating: return "Creating"
        }
    }

    func set(_ phase: Phase) {
        self.phase = phase
    }
}

/// One-way push of a note and its transcript into a new Slack canvas.
enum SlackCanvasPush {
    static func create(title: String, notes: String, transcript: String, tasks: [TaskItem]) async throws -> (id: String, url: URL) {
        guard let token = SlackMCPKeychain.load()?.accessToken,
              !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw SlackMCPError(message: "Connect Slack in Settings.") }
        let content = markdown(title: title, notes: notes, transcript: transcript, tasks: tasks)
        let session = try await SlackMCPHTTP.openSession(token: token)
        let result = try await SlackMCPHTTP.call(
            token: token,
            session: session,
            name: "slack_create_canvas",
            arguments: ["title": canvasTitle(title), "content": content]
        )
        guard let link = SlackMCPHTTP.canvasLink(in: result) else {
            throw SlackMCPError(message: "Slack did not return a canvas link.")
        }
        return link
    }

    /// Same bytes Thread writes into the canvas. Open compares this with the last push.
    static func contentHash(title: String, notes: String, transcript: String, tasks: [TaskItem]) -> String {
        let digest = SHA256.hash(data: Data(markdown(title: title, notes: notes, transcript: transcript, tasks: tasks).utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Rewrites the canvas from the latest summary and transcript.
    /// Slack requires a section id for replace, so the first section gets the new
    /// document and any later sections are cleared.
    @MainActor
    static func update(id: String, title: String, notes: String, transcript: String, tasks: [TaskItem]) async throws {
        let content = markdown(title: title, notes: notes, transcript: transcript, tasks: tasks)
        let sections = try await sectionIDs(canvasID: id)
        guard let first = sections.first else {
            throw SlackMCPError(message: "Slack did not return a section to update.")
        }
        SlackCanvasActivity.shared.set(.updating)
        try await replaceSection(canvasID: id, sectionID: first, content: content)
        for extra in sections.dropFirst() {
            try? await replaceSection(canvasID: id, sectionID: extra, content: " ")
        }
    }

    private static func replaceSection(canvasID: String, sectionID: String, content: String) async throws {
        guard let token = SlackMCPKeychain.load()?.accessToken,
              !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw SlackMCPError(message: "Connect Slack in Settings.") }
        let session = try await SlackMCPHTTP.openSession(token: token)
        _ = try await SlackMCPHTTP.call(
            token: token,
            session: session,
            name: "slack_update_canvas",
            arguments: [
                "canvas_id": canvasID,
                "action": "replace",
                "section_id": sectionID,
                "content": content,
            ]
        )
    }

    /// Section ids in the order Slack listed them. `canvas_not_found` is thrown through.
    private static func sectionIDs(canvasID: String) async throws -> [String] {
        guard let token = SlackMCPKeychain.load()?.accessToken,
              !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw SlackMCPError(message: "Connect Slack in Settings.") }
        let session = try await SlackMCPHTTP.openSession(token: token)
        let result = try await SlackMCPHTTP.call(
            token: token,
            session: session,
            name: "slack_read_canvas",
            arguments: ["canvas_id": canvasID]
        )
        let blob = SlackMCPHTTP.resultText(result)
        return SlackMCPHTTP.sectionIDs(in: blob)
    }

    /// After a summary is saved. A new canvas is only made for a new note.
    /// A note that already has a canvas gets that canvas replaced with the new summary.
    @MainActor
    static func followUp(url: URL, title: String, summary: String, store: SessionStore, allowCreate: Bool) async {
        guard UserDefaults.standard.bool(forKey: SlackMCP.enabledKey) else { return }
        guard SlackMCPKeychain.load()?.accessToken != nil else { return }
        let autoCreate = allowCreate && UserDefaults.standard.bool(forKey: SlackMCP.autoCreateKey)
        let notify = UserDefaults.standard.bool(forKey: SlackMCP.notifyKey)
        let existingID = store.slackCanvasID(of: url)
        guard autoCreate || notify || existingID != nil else { return }

        let notes = store.loadNotes(url)
        let transcript = store.rawTranscript(of: url)
        let tasks = store.loadTasks(url)
        var canvasURL = store.slackCanvasURL(of: url)
        var updatedExisting = false
        let activity = SlackCanvasActivity.shared
        var showing = false
        defer { if showing { activity.set(.idle) } }
        if let existingID {
            showing = true
            activity.set(.reviewing)
            do {
                try await update(id: existingID, title: title, notes: notes, transcript: transcript, tasks: tasks)
                updatedExisting = true
            } catch let error as SlackMCPError {
                let message = error.message.lowercased()
                let missing = Self.canvasIsGone(message) || message.contains("section_id")
                if missing {
                    activity.set(.creating)
                }
                if missing, let created = try? await create(title: title, notes: notes, transcript: transcript, tasks: tasks) {
                    let hash = contentHash(title: title, notes: notes, transcript: transcript, tasks: tasks)
                    store.setSlackCanvas(id: created.id, url: created.url.absoluteString, hash: hash, on: url)
                    canvasURL = created.url.absoluteString
                }
            } catch {
            }
        } else if autoCreate, canvasURL == nil {
            showing = true
            activity.set(.creating)
            if let created = try? await create(title: title, notes: notes, transcript: transcript, tasks: tasks) {
                let hash = contentHash(title: title, notes: notes, transcript: transcript, tasks: tasks)
                store.setSlackCanvas(id: created.id, url: created.url.absoluteString, hash: hash, on: url)
                canvasURL = created.url.absoluteString
            }
        }
        if updatedExisting, let existingID, let canvasURL {
            let hash = contentHash(title: title, notes: notes, transcript: transcript, tasks: tasks)
            store.setSlackCanvas(id: existingID, url: canvasURL, hash: hash, on: url)
        }
        guard notify, let canvasURL, let link = URL(string: canvasURL) else { return }
        try? await notifyCanvas(title: title, url: link, updated: updatedExisting)
    }

    struct OpenedCanvas {
        var id: String
        var url: URL
        var hash: String
    }

    /// Slack uses both names when the canvas file has been deleted.
    private static func canvasIsGone(_ message: String) -> Bool {
        let message = message.lowercased()
        return message.contains("canvas_not_found") || message.contains("file_not_found")
    }

    /// Open brings the canvas up to date. A missing canvas is created again.
    /// This does not send a Slack message.
    @MainActor
    static func prepareOpen(id: String, url: URL, title: String, notes: String, transcript: String, tasks: [TaskItem], storedHash: String?) async throws -> OpenedCanvas {
        let hash = contentHash(title: title, notes: notes, transcript: transcript, tasks: tasks)
        let activity = SlackCanvasActivity.shared
        activity.set(.reviewing)
        if try await canvasExists(id: id) == false {
            activity.set(.creating)
            let created = try await create(title: title, notes: notes, transcript: transcript, tasks: tasks)
            return OpenedCanvas(id: created.id, url: created.url, hash: hash)
        }
        if storedHash != hash {
            do {
                try await update(id: id, title: title, notes: notes, transcript: transcript, tasks: tasks)
            } catch let error as SlackMCPError {
                let message = error.message.lowercased()
                if Self.canvasIsGone(message) || message.contains("section_id") {
                    activity.set(.creating)
                    let created = try await create(title: title, notes: notes, transcript: transcript, tasks: tasks)
                    return OpenedCanvas(id: created.id, url: created.url, hash: hash)
                }
                throw error
            } catch {
                throw error
            }
        }
        return OpenedCanvas(id: id, url: url, hash: hash)
    }

    private static func canvasExists(id: String) async throws -> Bool {
        guard let token = SlackMCPKeychain.load()?.accessToken,
              !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw SlackMCPError(message: "Connect Slack in Settings.") }
        let session = try await SlackMCPHTTP.openSession(token: token)
        do {
            _ = try await SlackMCPHTTP.call(
                token: token,
                session: session,
                name: "slack_read_canvas",
                arguments: ["canvas_id": id]
            )
            return true
        } catch let error as SlackMCPError {
            if Self.canvasIsGone(error.message) {
                return false
            }
            throw error
        }
    }

    /// The Slack DM is the canvas link. Sent only when Notify me is on.
    static func notifyCanvas(title: String, url: URL, updated: Bool) async throws {
        guard UserDefaults.standard.bool(forKey: SlackMCP.notifyKey) else { return }
        let verb = updated ? "Canvas updated" : "Canvas created"
        try await notifySelf("\(verb): Thread: \(title)\n\(url.absoluteString)")
    }

    /// DM the signed-in user. Slack accepts that user's id as the channel.
    private static func notifySelf(_ message: String) async throws {
        guard let token = SlackMCPKeychain.load()?.accessToken, !token.isEmpty else { return }
        guard let userID = await selfUserID(token: token) else {
            throw SlackMCPError(message: "Slack did not identify you.")
        }
        let session = try await SlackMCPHTTP.openSession(token: token)
        _ = try await SlackMCPHTTP.call(
            token: token,
            session: session,
            name: "slack_send_message",
            arguments: ["channel_id": userID, "message": message]
        )
    }

    private static func selfUserID(token: String) async -> String? {
        var request = URLRequest(url: SlackMCP.authTestEndpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let decoded = try? JSONDecoder().decode(SlackAuthTest.self, from: data),
              decoded.ok
        else { return nil }
        return decoded.userID
    }

    /// Slack title. The note's own name is unchanged.
    private static func canvasTitle(_ title: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "Thread" }
        if trimmed.hasPrefix("Thread: ") { return trimmed }
        return "Thread: \(trimmed)"
    }

    /// Canvas markdown. The title is sent separately, so it stays out of the body.
    /// The transcript is rewritten so a turn is one name and its words. The file's
    /// segment comments and the doubled You/Meeting label stay out.
    private static func markdown(title: String, notes: String, transcript: String, tasks: [TaskItem]) -> String {
        var parts: [String] = []
        let heading = canvasTitle(title)
        if !heading.isEmpty { parts.append("# \(heading)") }
        let notes = clampHeadings(notes.trimmingCharacters(in: .whitespacesAndNewlines))
        let transcript = transcriptMarkdown(transcript)
        let checklist = tasksChecklist(tasks)
        if !notes.isEmpty { parts.append(notes) }
        if !checklist.isEmpty { parts.append("## Tasks\n\n\(checklist)") }
        if !transcript.isEmpty { parts.append("## Transcript\n\n\(transcript)") }
        if parts.isEmpty { parts.append("This note is empty.") }
        return parts.joined(separator: "\n\n")
    }

    /// Slack canvas checklists use the same marks as the note.
    private static func tasksChecklist(_ tasks: [TaskItem]) -> String {
        tasks.compactMap { task in
            let text = task.text
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return "- [\(task.done ? "x" : " ")] \(text)"
        }.joined(separator: "\n")
    }

    /// `**You** · 3:37 PM` plus `James Barker: …` becomes one line pair.
    private static func transcriptMarkdown(_ raw: String) -> String {
        let lines = raw.components(separatedBy: "\n")
        var blocks: [String] = []
        var index = 0
        while index < lines.count {
            let line = lines[index].trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("<!-- thread:segment") {
                if let label = segmentRangeLabel(line) {
                    blocks.append("```\n\(label)\n```")
                }
                index += 1
                continue
            }
            if line.isEmpty || line.hasPrefix("<!--") {
                index += 1
                continue
            }
            guard let header = speakerHeader(line) else {
                index += 1
                continue
            }
            index += 1
            var body: [String] = []
            while index < lines.count {
                let next = lines[index].trimmingCharacters(in: .whitespaces)
                if next.hasPrefix("<!--") || speakerHeader(next) != nil { break }
                if !next.isEmpty { body.append(next) }
                index += 1
            }
            let (name, spoken) = splitSpokenName(body.joined(separator: " "))
            let text = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
            let speaker = name ?? header.role
            blocks.append("**\(speaker)** · \(header.time)\n\(text)")
        }
        return blocks.joined(separator: "\n\n")
    }

    /// Same label as the divider in the Thread transcript.
    private static func segmentRangeLabel(_ line: String) -> String? {
        let inner = line
            .replacingOccurrences(of: "<!-- thread:segment", with: "")
            .replacingOccurrences(of: "-->", with: "")
            .trimmingCharacters(in: .whitespaces)
        let tokens = inner.split(separator: " ").map(String.init)
        let parser = ISO8601DateFormatter()
        guard let start = tokens.first.flatMap({ parser.date(from: $0) }) else { return nil }
        let end = tokens.dropFirst().first.flatMap { parser.date(from: String($0)) }
        let day = start.formatted(.dateTime.month(.abbreviated).day().year())
        let startTime = start.formatted(date: .omitted, time: .shortened)
        if let end {
            return "\(day) · \(startTime) – \(end.formatted(date: .omitted, time: .shortened))"
        }
        return "\(day) · \(startTime)"
    }

    private static func speakerHeader(_ line: String) -> (role: String, time: String)? {
        guard line.hasPrefix("**"),
              let close = line.range(of: "**", range: line.index(line.startIndex, offsetBy: 2)..<line.endIndex)
        else { return nil }
        let role = String(line[line.index(line.startIndex, offsetBy: 2)..<close.lowerBound])
        let rest = line[close.upperBound...].trimmingCharacters(in: .whitespaces)
        guard rest.hasPrefix("·") else { return nil }
        let time = rest.dropFirst().trimmingCharacters(in: .whitespaces)
        guard !role.isEmpty, !time.isEmpty else { return nil }
        return (role, time)
    }

    /// Pulls `James Barker: hello` into a name and the words. Leaves other colons alone.
    private static func splitSpokenName(_ text: String) -> (name: String?, text: String) {
        guard let range = text.range(of: ": ") else { return (nil, text) }
        let name = String(text[..<range.lowerBound])
        let rest = String(text[range.upperBound...])
        let tokens = name.split(separator: " ").map(String.init)
        guard (2...3).contains(tokens.count), !rest.isEmpty else { return (nil, text) }
        for token in tokens {
            guard let first = token.first, first.isUppercase else { return (nil, text) }
            if token.contains(where: { !($0.isLetter || $0 == "-" || $0 == "." || $0 == "'") }) {
                return (nil, text)
            }
        }
        return (name, rest)
    }

    /// Canvas allows headings only through `###`.
    private static func clampHeadings(_ text: String) -> String {
        text.components(separatedBy: "\n").map { line in
            let trimmed = line.drop { $0 == " " || $0 == "\t" }
            guard trimmed.hasPrefix("####") else { return line }
            let hashes = trimmed.prefix { $0 == "#" }
            let rest = trimmed.dropFirst(hashes.count)
            return String(line.prefix(line.count - trimmed.count)) + "###" + rest
        }.joined(separator: "\n")
    }
}

/// One refresh at a time. Slack invalidates the refresh token as soon as it is used.
private enum SlackTokenRefresh {
    private static let lock = NSLock()
    private static var inFlight: Task<String, Error>?

    static func renew() async throws -> String {
        lock.lock()
        if let inFlight {
            lock.unlock()
            return try await inFlight.value
        }
        let task = Task { try await exchange() }
        inFlight = task
        lock.unlock()
        do {
            let token = try await task.value
            lock.lock()
            inFlight = nil
            lock.unlock()
            return token
        } catch {
            lock.lock()
            inFlight = nil
            lock.unlock()
            throw error
        }
    }

    private static func exchange() async throws -> String {
        guard var session = SlackMCPKeychain.load(),
              let refresh = session.refreshToken?.trimmingCharacters(in: .whitespacesAndNewlines),
              !refresh.isEmpty
        else { throw SlackMCPError(message: "Connect Slack in Settings.") }
        let clientID = UserDefaults.standard.string(forKey: SlackMCP.clientIDKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !clientID.isEmpty else {
            throw SlackMCPError(message: "Connect Slack in Settings.")
        }
        var request = URLRequest(url: SlackMCP.tokenEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var components = URLComponents()
        components.queryItems = [
            URLQueryItem(name: "grant_type", value: "refresh_token"),
            URLQueryItem(name: "refresh_token", value: refresh),
            URLQueryItem(name: "client_id", value: clientID),
        ]
        request.httpBody = Data((components.percentEncodedQuery ?? "").utf8)
        let (data, response) = try await URLSession.shared.data(for: request)
        let decoded = try? JSONDecoder().decode(SlackTokenResponse.self, from: data)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            if Self.rejected(decoded?.error) { Self.dropLogin() }
            throw SlackMCPError(message: "Connect Slack in Settings.")
        }
        guard let decoded, decoded.ok != false, let access = decoded.accessToken, !access.isEmpty else {
            if Self.rejected(decoded?.error) { Self.dropLogin() }
            throw SlackMCPError(message: Self.rejected(decoded?.error) ? "Slack needs to be connected again." : (decoded?.error ?? "Connect Slack in Settings."))
        }
        session.accessToken = access
        if let next = decoded.refreshToken, !next.isEmpty {
            session.refreshToken = next
        }
        session.expiresAt = decoded.expiresAt
        SlackMCPKeychain.save(session)
        return access
    }

    private static func rejected(_ error: String?) -> Bool {
        error == "invalid_grant"
            || error == "invalid_refresh_token"
            || error == "invalid_auth"
            || error == "token_revoked"
            || error == "token_expired"
    }

    private static func dropLogin() {
        SlackMCPKeychain.delete()
        Task { @MainActor in
            SlackMCPController.shared.noteExpiredLogin()
        }
    }
}

private enum SlackMCPHTTP {
    private static let endpoint = URL(string: "https://mcp.slack.com/mcp")!

    static func openSession(token: String) async throws -> String? {
        let body: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": [
                "protocolVersion": "2025-03-26",
                "capabilities": [:],
                "clientInfo": ["name": "Thread", "version": "1.0"],
            ],
        ]
        let response = try await post(token: token, session: nil, body: body)
        let session = response.session
        let notice: [String: Any] = ["jsonrpc": "2.0", "method": "notifications/initialized"]
        _ = try? await post(token: token, session: session, body: notice)
        return session
    }

    static func call(token: String, session: String?, name: String, arguments: [String: String]) async throws -> [String: Any] {
        let body: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/call",
            "params": [
                "name": name,
                "arguments": arguments,
            ],
        ]
        let response = try await post(token: token, session: session, body: body)
        if let error = response.object["error"] as? [String: Any] {
            let message = error["message"] as? String ?? "Slack could not create the canvas."
            throw SlackMCPError(message: message)
        }
        guard let result = response.object["result"] as? [String: Any] else {
            throw SlackMCPError(message: "Slack could not create the canvas.")
        }
        if result["isError"] as? Bool == true {
            throw SlackMCPError(message: text(in: result) ?? "Slack could not create the canvas.")
        }
        return result
    }

    static func resultText(_ result: [String: Any]) -> String {
        var parts = [text(in: result) ?? ""]
        if let structured = result["structuredContent"],
           JSONSerialization.isValidJSONObject(structured),
           let data = try? JSONSerialization.data(withJSONObject: structured),
           let json = String(data: data, encoding: .utf8) {
            parts.append(json)
        }
        return parts.joined(separator: "\n")
    }

    /// Section ids in the order they appear. Slack uses values like `temp:C:abc123`.
    static func sectionIDs(in text: String) -> [String] {
        let pattern = "temp:C:[A-Za-z0-9]+"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        var seen = Set<String>()
        var ids: [String] = []
        for match in regex.matches(in: text, range: range) {
            guard let slice = Range(match.range, in: text) else { continue }
            let id = String(text[slice])
            if seen.insert(id).inserted { ids.append(id) }
        }
        return ids
    }

    static func canvasLink(in result: [String: Any]) -> (id: String, url: URL)? {
        if let structured = result["structuredContent"] as? [String: Any],
           let link = link(in: structured) {
            return link
        }
        let blob = text(in: result) ?? ""
        if let data = blob.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let link = link(in: object) {
            return link
        }
        let url = firstURL(in: blob)
        let id = firstCanvasID(in: blob) ?? url.flatMap { $0.lastPathComponent }
        guard let id, !id.isEmpty, let url else { return nil }
        return (id, url)
    }

    private static func link(in object: [String: Any]) -> (id: String, url: URL)? {
        let id = (object["canvas_id"] as? String) ?? (object["canvasId"] as? String)
        let raw = (object["canvas_url"] as? String) ?? (object["canvasUrl"] as? String) ?? (object["url"] as? String)
        guard let raw, let url = URL(string: raw), let id, !id.isEmpty else { return nil }
        return (id, url)
    }

    private static func text(in result: [String: Any]) -> String? {
        guard let content = result["content"] as? [[String: Any]] else { return nil }
        let lines = content.compactMap { $0["text"] as? String }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    private static func firstURL(in text: String) -> URL? {
        let pattern = "https://[^\\s\"'<>]+"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              let slice = Range(match.range, in: text)
        else { return nil }
        return URL(string: String(text[slice]))
    }

    private static func firstCanvasID(in text: String) -> String? {
        let pattern = "\\bF[A-Z0-9]{8,}\\b"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              let slice = Range(match.range, in: text)
        else { return nil }
        return String(text[slice])
    }

    private struct Response {
        var session: String?
        var object: [String: Any]
    }

    private static func post(token: String, session: String?, body: [String: Any], renewed: Bool = false) async throws -> Response {
        var bearer = token
        if !renewed,
           let session = SlackMCPKeychain.load(),
           session.accessToken == token,
           let expiry = session.expiresAt,
           expiry.timeIntervalSinceNow < 120,
           session.refreshToken != nil {
            bearer = try await SlackTokenRefresh.renew()
        }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("2025-03-26", forHTTPHeaderField: "MCP-Protocol-Version")
        if let session, !session.isEmpty {
            request.setValue(session, forHTTPHeaderField: "Mcp-Session-Id")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw SlackMCPError(message: "Slack could not create the canvas.")
        }
        if http.statusCode == 401, !renewed {
            let fresh = try await SlackTokenRefresh.renew()
            return try await post(token: fresh, session: nil, body: body, renewed: true)
        }
        if http.statusCode == 401 {
            throw SlackMCPError(message: "Connect Slack in Settings.")
        }
        if !(200..<300).contains(http.statusCode) {
            throw SlackMCPError(message: "Slack could not create the canvas (\(http.statusCode)).")
        }
        let object = jsonObject(from: data) ?? [:]
        return Response(session: http.value(forHTTPHeaderField: "Mcp-Session-Id"), object: object)
    }

    private static func jsonObject(from data: Data) -> [String: Any]? {
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return object
        }
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let payloads = text.components(separatedBy: "\n").compactMap { line -> String? in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("data:") else { return nil }
            let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
            return payload == "[DONE]" ? nil : payload
        }
        for payload in payloads.reversed() {
            if let data = payload.data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return object
            }
        }
        return nil
    }
}
