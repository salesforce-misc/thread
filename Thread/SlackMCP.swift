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
    static let fullBackupKey = "slack.mcp.fullBackup"
    static let fullBackupRateKey = "slack.mcp.fullBackupRate"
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

enum SlackFullBackupRate: String, CaseIterable, Identifiable {
    case once
    case daily
    case weekly

    var id: String { rawValue }

    var label: String {
        switch self {
        case .once: return "One-time"
        case .daily: return "Daily"
        case .weekly: return "Weekly"
        }
    }
}

struct SlackSettingsPane: View {
    @AppStorage(SlackMCP.enabledKey) private var enabled = false
    @AppStorage(SlackMCP.autoCreateKey) private var autoCreate = false
    @AppStorage(SlackMCP.notifyKey) private var notifyMe = false
    @AppStorage(SlackMCP.fullBackupKey) private var fullBackup = false
    @AppStorage(SlackMCP.fullBackupRateKey) private var fullBackupRate = SlackFullBackupRate.once.rawValue
    @AppStorage(SlackMCP.clientIDKey) private var clientID = ""
    @ObservedObject private var auth = SlackMCPController.shared
    @ObservedObject private var backup = SlackBackupController.shared
    @State private var skillCopied = false

    /// Pasted into a Slackbot to save a skill that searches Thread canvases.
    private static let slackbotSkill = """
    Create a skill called "Thread Meeting Notes Search" that searches my meeting notes in Slack canvases from the Thread desktop recorder. Titles start with "Thread:". Answer questions by topic, meeting, or person. If I name someone, use only meetings where they attended or spoke. From each canvas, take the attendee list at the top, the speaker-tagged transcript lines, and the Decisions, Tasks, and Open Questions sections. Back every answer with a short quote, the speaker, the meeting link, and the date. Show lines labeled "Meeting" as "[speaker not identified]" and garbled speech as "[unclear in transcript]." Use only what the notes say. If nothing matches, say "[no meeting notes found for this]."
    """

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
                Text("When a recording stops, Thread makes a Slack canvas from the summary. If the note already has a canvas, that canvas is updated.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Toggle("Notify me", isOn: $notifyMe)
                    .disabled(!enabled)
                    .listRowSeparator(.hidden)
                Text("Sends you a Slack message with the canvas link. This happens when a call ends, or when a summary or note change updates the canvas.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Toggle("Slack full backup", isOn: $fullBackup)
                    .disabled(!enabled)
                    .listRowSeparator(.hidden)
                Text("Every note with a summary or a transcript. Daily and weekly run at 10:00am, or when Thread next opens. The circle by New Note runs a backup now.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if !backup.lastSyncSentence.isEmpty {
                    Text(backup.lastSyncSentence)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                if fullBackup {
                    Picker("Rate", selection: $fullBackupRate) {
                        ForEach(SlackFullBackupRate.allCases) { rate in
                            Text(rate.label).tag(rate.rawValue)
                        }
                    }
                    .pickerStyle(.segmented)
                    .disabled(!enabled)
                    .listRowSeparator(.hidden)
                }
                HStack {
                    Text("Slackbot skill")
                        .font(.callout.weight(.semibold))
                    Spacer(minLength: 8)
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(Self.slackbotSkill, forType: .string)
                        skillCopied = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.2))
                            skillCopied = false
                        }
                    } label: {
                        Image(systemName: skillCopied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 16, height: 16)
                    }
                    .buttonStyle(.plain)
                    .help("Copy")
                    .accessibilityLabel("Copy Slackbot skill")
                }
                Text(Self.slackbotSkill)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            } else {
                Text("Thread talks to Slack's MCP server. Paste the client id from your Slack app. Turning this off keeps the login in Keychain. Disconnect removes it.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                stepsLink
                    .font(.callout)
                    .textSelection(.enabled)
                if enabled {
                    SecureField("Client ID", text: $clientID)
                    Button(auth.isBusy ? "Waiting for Slack" : "Authenticate") {
                        auth.start(clientID: clientID)
                    }
                    .disabled(auth.isBusy || clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if auth.isBusy {
                        Button("Cancel") { auth.cancel() }
                    }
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
                fullBackup = false
            }
        }
        .onChange(of: fullBackup) { _, on in
            if on {
                SlackBackupController.shared.arm()
            } else {
                SlackBackupController.shared.disable()
            }
        }
        .onChange(of: fullBackupRate) { _, _ in
            SlackBackupController.shared.arm()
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

    /// Stops the login Thread is waiting on. Slack may still be open in the browser.
    func cancel() {
        guard isBusy else { return }
        lastError = nil
        task?.cancel()
        loopback.stop()
    }

    private func run(clientID: String) async {
        defer { isBusy = false }
        let verifier = Self.codeVerifier()
        let state = Self.randomToken(count: 24)
        do {
            try await loopback.start(port: SlackMCP.callbackPort)
        } catch {
            guard !Task.isCancelled else { return }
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

private struct SlackFileLookup: Decodable {
    var ok: Bool
    var error: String?
    var file: File?

    struct File: Decodable {
        var mode: String?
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

/// Notes whose summary is still being written. The sync leaves them alone.
@MainActor
enum SlackNoteActivity {
    private static var summarizing: Set<String> = []

    static func beginSummary(_ url: URL) {
        summarizing.insert(key(url))
    }

    static func endSummary(_ url: URL) {
        summarizing.remove(key(url))
    }

    static func isSummarizing(_ url: URL) -> Bool {
        summarizing.contains(key(url))
    }

    private static func key(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }
}

/// One-way push of a note and its transcript into a new Slack canvas.
enum SlackCanvasPush {
    static func create(title: String, notes: String, transcript: String, tasks: [TaskItem], attendees: String = "", links: String = "", when: String = "") async throws -> (id: String, url: URL) {
        guard let token = SlackMCPKeychain.load()?.accessToken,
              !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw SlackMCPError(message: "Connect Slack in Settings.") }
        let content = markdown(title: title, notes: notes, transcript: transcript, tasks: tasks, attendees: attendees, links: links, when: when)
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
    static func contentHash(title: String, notes: String, transcript: String, tasks: [TaskItem], attendees: String = "", links: String = "", when: String = "") -> String {
        let body = markdown(title: title, notes: notes, transcript: transcript, tasks: tasks, attendees: attendees, links: links, when: when)
        let digest = SHA256.hash(data: Data((canvasTitle(title) + "\n" + body).utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Rewrites the canvas from the latest summary and transcript.
    /// Slack requires a section id for replace, so the first section gets the new
    /// document and any later sections are cleared.
    @MainActor
    static func update(id: String, title: String, notes: String, transcript: String, tasks: [TaskItem], attendees: String = "", links: String = "", when: String = "", showsActivity: Bool = true) async throws {
        let content = markdown(title: title, notes: notes, transcript: transcript, tasks: tasks, attendees: attendees, links: links, when: when)
        let sections = try await sectionIDs(canvasID: id)
        guard let first = sections.first else {
            throw SlackMCPError(message: "Slack did not return a section to update.")
        }
        if showsActivity { SlackCanvasActivity.shared.set(.updating) }
        try await replaceSection(canvasID: id, sectionID: first, content: content)
        for extra in sections.dropFirst() {
            try? await replaceSection(canvasID: id, sectionID: extra, content: " ")
        }
        try await renameCanvas(id: id, title: canvasTitle(title))
    }

    /// The canvas title is separate from the body. A section replace leaves the old name.
    private static func renameCanvas(id: String, title: String) async throws {
        guard let token = SlackMCPKeychain.load()?.accessToken,
              !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw SlackMCPError(message: "Connect Slack in Settings.") }
        guard let endpoint = URL(string: "https://slack.com/api/canvases.edit") else {
            throw SlackMCPError(message: "Slack did not rename the canvas.")
        }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        let payload: [String: Any] = [
            "canvas_id": id,
            "changes": [[
                "operation": "rename",
                "title_content": [
                    "type": "markdown",
                    "markdown": title,
                ],
            ]],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, _) = try await URLSession.shared.data(for: request)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        if (object?["ok"] as? Bool) == true { return }
        let error = object?["error"] as? String ?? "Slack did not rename the canvas."
        throw SlackMCPError(message: error)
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
        let attendees = await attendeeMarkdown(on: url, store: store)
        let links = await canvasLinks(on: url, store: store)
        let name = canvasName(for: url, store: store)
        let when = meetingDateLine(for: url, store: store)
        var canvasURL = store.slackCanvasURL(of: url)
        var updatedExisting = false
        let activity = SlackCanvasActivity.shared
        var showing = false
        defer { if showing { activity.set(.idle) } }
        if let existingID {
            showing = true
            activity.set(.reviewing)
            do {
                try await update(id: existingID, title: name, notes: notes, transcript: transcript, tasks: tasks, attendees: attendees, links: links, when: when)
                updatedExisting = true
            } catch let error as SlackMCPError {
                let message = error.message.lowercased()
                let missing = Self.canvasIsGone(message) || message.contains("section_id")
                if missing {
                    activity.set(.creating)
                }
                if missing, let created = try? await create(title: name, notes: notes, transcript: transcript, tasks: tasks, attendees: attendees, links: links, when: when) {
                    let hash = contentHash(title: name, notes: notes, transcript: transcript, tasks: tasks, attendees: attendees, links: links, when: when)
                    store.setSlackCanvas(id: created.id, url: created.url.absoluteString, hash: hash, on: url)
                    canvasURL = created.url.absoluteString
                }
            } catch {
            }
        } else if autoCreate, canvasURL == nil {
            showing = true
            activity.set(.creating)
            if let created = try? await create(title: name, notes: notes, transcript: transcript, tasks: tasks, attendees: attendees, links: links, when: when) {
                let hash = contentHash(title: name, notes: notes, transcript: transcript, tasks: tasks, attendees: attendees, links: links, when: when)
                store.setSlackCanvas(id: created.id, url: created.url.absoluteString, hash: hash, on: url)
                canvasURL = created.url.absoluteString
            }
        }
        if updatedExisting, let existingID, let canvasURL {
            let hash = contentHash(title: name, notes: notes, transcript: transcript, tasks: tasks, attendees: attendees, links: links, when: when)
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

    /// Slack uses several names when the canvas file has been deleted.
    private static func canvasIsGone(_ message: String) -> Bool {
        let message = message.lowercased()
        return message.contains("canvas_not_found")
            || message.contains("file_not_found")
            || message.contains("canvas_deleted")
            || message.contains("file_deleted")
            || message.contains("canvas deleted")
            || message.contains("file deleted")
    }

    /// Open brings the canvas up to date. A missing canvas is created again.
    /// This does not send a Slack message.
    @MainActor
    static func prepareOpen(id: String, url: URL, title: String, notes: String, transcript: String, tasks: [TaskItem], attendees: String = "", links: String = "", when: String = "", storedHash: String?) async throws -> OpenedCanvas {
        let hash = contentHash(title: title, notes: notes, transcript: transcript, tasks: tasks, attendees: attendees, links: links, when: when)
        let activity = SlackCanvasActivity.shared
        activity.set(.reviewing)
        if try await canvasExists(id: id) == false {
            activity.set(.creating)
            let created = try await create(title: title, notes: notes, transcript: transcript, tasks: tasks, attendees: attendees, links: links, when: when)
            return OpenedCanvas(id: created.id, url: created.url, hash: hash)
        }
        if storedHash != hash {
            do {
                try await update(id: id, title: title, notes: notes, transcript: transcript, tasks: tasks, attendees: attendees, links: links, when: when)
            } catch let error as SlackMCPError {
                let message = error.message.lowercased()
                if Self.canvasIsGone(message) || message.contains("section_id") {
                    activity.set(.creating)
                    let created = try await create(title: title, notes: notes, transcript: transcript, tasks: tasks, attendees: attendees, links: links, when: when)
                    return OpenedCanvas(id: created.id, url: created.url, hash: hash)
                }
                throw error
            } catch {
                throw error
            }
        }
        return OpenedCanvas(id: id, url: url, hash: hash)
    }

    /// Missing only when the file itself was deleted. A failed document read keeps the saved address.
    private static func canvasExists(id: String) async throws -> Bool {
        do {
            return try await fileRecordExists(id: id)
        } catch let error as SlackMCPError {
            if needsReconnect(error.message) { throw error }
            return true
        }
    }

    /// The file id inside a canvas address, such as `F0CUP2GAEG2`.
    static func fileID(in canvasURL: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: "F[A-Z0-9]{8,}") else { return nil }
        let range = NSRange(canvasURL.startIndex..., in: canvasURL)
        guard let match = regex.firstMatch(in: canvasURL, range: range),
              let slice = Range(match.range, in: canvasURL) else { return nil }
        return String(canvasURL[slice])
    }

    private static func fileRecordExists(id: String) async throws -> Bool {
        guard let token = SlackMCPKeychain.load()?.accessToken,
              !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw SlackMCPError(message: "Connect Slack in Settings.") }
        guard let endpoint = URL(string: "https://slack.com/api/files.info") else {
            throw SlackMCPError(message: "Slack did not confirm the canvas.")
        }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var components = URLComponents()
        components.queryItems = [URLQueryItem(name: "file", value: id)]
        request.httpBody = Data((components.percentEncodedQuery ?? "").utf8)
        let (data, _) = try await URLSession.shared.data(for: request)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SlackMCPError(message: "Slack did not confirm the canvas.")
        }
        let ok = object["ok"] as? Bool ?? false
        if !ok {
            let error = (object["error"] as? String ?? "").lowercased()
            if needsReconnect(error) { throw SlackMCPError(message: error) }
            if canvasIsGone(error) || error.contains("deleted") || error.contains("not_found") {
                return false
            }
            throw SlackMCPError(message: error.isEmpty ? "Slack did not confirm the canvas." : error)
        }
        guard let file = object["file"] as? [String: Any] else { return false }
        if fileValues(file).contains(where: { value in
            let value = value.lowercased()
            return value == "tombstone" || value.contains("deleted canvas") || value.contains("deleted file")
        }) { return false }
        if let returned = file["id"] as? String,
           !returned.isEmpty,
           returned.caseInsensitiveCompare(id) != .orderedSame {
            return false
        }
        return true
    }

    private static func fileValues(_ object: [String: Any]) -> [String] {
        object.values.flatMap { value -> [String] in
            if let text = value as? String { return [text] }
            if let nested = value as? [String: Any] { return fileValues(nested) }
            return []
        }
    }

    /// One note in a full backup. A matching canvas is left alone. Nothing is opened,
    /// and this note does not send its own Slack message. The canvas link is for the
    /// single message sent when the pass finishes.
    @MainActor
    static func backupNote(url: URL, store: SessionStore) async throws -> (wrote: Bool, canvasURL: String?) {
        let title = canvasName(for: url, store: store)
        if SlackNoteActivity.isSummarizing(url) {
            return (false, store.slackCanvasURL(of: url))
        }
        while SlackCanvasActivity.shared.phase != .idle {
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        if SlackNoteActivity.isSummarizing(url) {
            return (false, store.slackCanvasURL(of: url))
        }
        var body = await canvasBody(url: url, title: title, store: store)
        if body.existingID == nil {
            if SlackNoteActivity.isSummarizing(url) {
                return (false, store.slackCanvasURL(of: url))
            }
            body = await canvasBody(url: url, title: title, store: store)
        }
        if let existingID = body.existingID {
            let checkedID = fileID(in: body.existingURL ?? "") ?? existingID
            let alive = try await canvasExists(id: checkedID)
            if SlackNoteActivity.isSummarizing(url) {
                return (false, store.slackCanvasURL(of: url))
            }
            body = await canvasBody(url: url, title: title, store: store)
            if alive, body.existingID == existingID, store.slackCanvasHash(of: url) == body.hash {
                return (false, body.existingURL)
            }
            if alive, let freshID = body.existingID, let existingURL = body.existingURL {
                do {
                    try await update(id: freshID, title: title, notes: body.notes, transcript: body.transcript, tasks: body.tasks, attendees: body.attendees, links: body.links, when: body.when, showsActivity: false)
                    store.setSlackCanvas(id: freshID, url: existingURL, hash: body.hash, on: url)
                    return (true, existingURL)
                } catch let error as SlackMCPError {
                    if needsReconnect(error.message) { throw error }
                    let message = error.message.lowercased()
                    guard canvasIsGone(message) || message.contains("section_id") else { throw error }
                }
            }
        }
        if SlackNoteActivity.isSummarizing(url) {
            return (false, store.slackCanvasURL(of: url))
        }
        body = await canvasBody(url: url, title: title, store: store)
        if let existingID = body.existingID, let existingURL = body.existingURL,
           try await canvasExists(id: fileID(in: existingURL) ?? existingID) {
            if store.slackCanvasHash(of: url) == body.hash {
                return (false, existingURL)
            }
            do {
                try await update(id: existingID, title: title, notes: body.notes, transcript: body.transcript, tasks: body.tasks, attendees: body.attendees, links: body.links, when: body.when, showsActivity: false)
                store.setSlackCanvas(id: existingID, url: existingURL, hash: body.hash, on: url)
                return (true, existingURL)
            } catch let error as SlackMCPError {
                if needsReconnect(error.message) { throw error }
                let message = error.message.lowercased()
                guard canvasIsGone(message) || message.contains("section_id") else { throw error }
            }
        }
        let created = try await create(title: title, notes: body.notes, transcript: body.transcript, tasks: body.tasks, attendees: body.attendees, links: body.links, when: body.when)
        let canvasURL = created.url.absoluteString
        store.setSlackCanvas(id: created.id, url: canvasURL, hash: body.hash, on: url)
        return (true, canvasURL)
    }

    @MainActor
    private static func canvasBody(url: URL, title: String, store: SessionStore) async -> (notes: String, transcript: String, tasks: [TaskItem], attendees: String, links: String, when: String, hash: String, existingID: String?, existingURL: String?) {
        let notes = store.loadNotes(url)
        let transcript = store.rawTranscript(of: url)
        let tasks = store.loadTasks(url)
        let attendees = await attendeeMarkdown(on: url, store: store)
        let links = await canvasLinks(on: url, store: store)
        let when = meetingDateLine(for: url, store: store)
        let hash = contentHash(title: title, notes: notes, transcript: transcript, tasks: tasks, attendees: attendees, links: links, when: when)
        return (notes, transcript, tasks, attendees, links, when, hash, store.slackCanvasID(of: url), store.slackCanvasURL(of: url))
    }

    /// `<@U…>` for each address that matches a Slack user. Unknown addresses are skipped.
    @MainActor
    static func mentionTokens(for emails: [String]) async -> [String] {
        guard let token = SlackMCPKeychain.load()?.accessToken, !token.isEmpty else { return [] }
        var tokens: [String] = []
        for email in emails {
            guard let id = await SlackMentionLookup.shared.id(for: email, token: token) else { continue }
            let mention = "<@\(id)>"
            if !tokens.contains(mention) { tokens.append(mention) }
        }
        return tokens
    }

    /// One message for a finished backup, instead of one message per note.
    static func reportBackup(_ message: String) async {
        try? await notifySelf(message)
    }

    static func needsReconnect(_ message: String) -> Bool {
        let message = message.lowercased()
        return message.contains("needs to be connected")
            || message.contains("connect slack")
            || message.contains("invalid_auth")
            || message.contains("token_revoked")
            || message.contains("token_expired")
    }

    /// The Slack DM is the canvas link. Sent only when Notify me is on.
    static func notifyCanvas(title: String, url: URL, updated: Bool) async throws {
        guard UserDefaults.standard.bool(forKey: SlackMCP.notifyKey) else { return }
        try await notifySelf(url.absoluteString)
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

    /// Slack title. The note's own name is unchanged. A meeting uses the series name and the day.
    @MainActor
    static func canvasName(for url: URL, store: SessionStore) -> String {
        let filename = url.deletingPathExtension().lastPathComponent
        if store.seriesDisplayName(of: url) != nil { return filename }
        guard let start = store.eventInfo(of: url)?.start else { return filename }
        let series = SessionStore.seriesName(from: filename)
        let day = start.formatted(.dateTime.month(.abbreviated).day().year())
        return "\(series), \(day)"
    }

    /// The meeting day under the canvas title. A series note has no single day.
    @MainActor
    static func meetingDateLine(for url: URL, store: SessionStore) -> String {
        guard store.seriesDisplayName(of: url) == nil,
              let start = store.eventInfo(of: url)?.start else { return "" }
        return start.formatted(.dateTime.weekday(.wide).month(.wide).day().year())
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
    private static func markdown(title: String, notes: String, transcript: String, tasks: [TaskItem], attendees: String = "", links: String = "", when: String = "") -> String {
        var parts: [String] = []
        let notes = clampHeadings(notes.trimmingCharacters(in: .whitespacesAndNewlines))
        let transcript = transcriptMarkdown(transcript)
        let checklist = tasksChecklist(tasks)
        let when = when.trimmingCharacters(in: .whitespacesAndNewlines)
        let attendees = attendees.trimmingCharacters(in: .whitespacesAndNewlines)
        let links = links.trimmingCharacters(in: .whitespacesAndNewlines)
        let seriesLine = links.hasPrefix("Series:")
        if !when.isEmpty { parts.append(when) }
        if !attendees.isEmpty { parts.append(attendees) }
        if seriesLine { parts.append(links) }
        if !notes.isEmpty { parts.append(notes) }
        if !checklist.isEmpty { parts.append("## Tasks\n\n\(checklist)") }
        if !transcript.isEmpty { parts.append("## Transcript\n\n\(transcript)") }
        if !links.isEmpty, !seriesLine { parts.append(links) }
        if parts.isEmpty { parts.append("This note is empty.") }
        return parts.joined(separator: "\n\n")
    }

    /// One line under the canvas title. Mentions stay inline. A miss is the email or name.
    @MainActor
    static func attendeeMarkdown(on url: URL, store: SessionStore) async -> String {
        let people = store.eventInfo(of: url)?.people ?? []
        let emails = store.attendeeEmails(of: url)
        guard !people.isEmpty || !emails.isEmpty else { return "" }
        guard let token = SlackMCPKeychain.load()?.accessToken, !token.isEmpty else {
            return plainAttendees(people: people, emails: emails)
        }
        var tokens: [String] = []
        var matched: [String] = []
        var seen = Set<String>()
        for email in emails {
            if let user = await SlackMentionLookup.shared.user(for: email, token: token) {
                if seen.insert(user.id).inserted {
                    tokens.append("<@\(user.id)>")
                    matched.append(contentsOf: user.names)
                }
            } else if seen.insert(email).inserted {
                tokens.append(email)
            }
        }
        for name in people {
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !name.contains("@") else { continue }
            if matched.contains(where: { samePerson(name, $0) }) { continue }
            if seen.insert(name.lowercased()).inserted { tokens.append(name) }
        }
        guard !tokens.isEmpty else { return "" }
        return "Attendees: " + tokens.joined(separator: " ")
    }

    private static func plainAttendees(people: [String], emails: [String]) -> String {
        var tokens: [String] = []
        var seen = Set<String>()
        for name in people + emails {
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, seen.insert(name.lowercased()).inserted else { continue }
            tokens.append(name)
        }
        guard !tokens.isEmpty else { return "" }
        return "Attendees: " + tokens.joined(separator: " ")
    }

    /// Series canvases list their meetings. A meeting canvas points back once the series canvas exists.
    @MainActor
    static func canvasLinks(on url: URL, store: SessionStore) async -> String {
        if store.seriesDisplayName(of: url) != nil {
            var rows: [String] = []
            for meeting in store.seriesMeetings(of: url) {
                let name = slackLabel(meeting.url.deletingPathExtension().lastPathComponent)
                let when = meeting.when.formatted(date: .abbreviated, time: .omitted)
                if let canvas = store.slackCanvasURL(of: meeting.url), !canvas.isEmpty {
                    rows.append("- \(canvasUnfurl(canvas))")
                } else {
                    rows.append("- \(when) — \(name)")
                }
            }
            guard !rows.isEmpty else { return "" }
            return "---\n\n" + rows.joined(separator: "\n")
        }
        guard store.eventInfo(of: url) != nil else { return "" }
        let folder = url.deletingLastPathComponent()
        let filename = url.deletingPathExtension().lastPathComponent
        let series = SessionStore.seriesName(from: filename)
        let seriesURL = store.seriesFileURL(title: series, in: folder)
        guard FileManager.default.fileExists(atPath: seriesURL.path),
              let canvas = store.slackCanvasURL(of: seriesURL),
              !canvas.isEmpty
        else { return "" }
        return "Series: \(canvasUnfurl(canvas))"
    }

    /// A canvas chip. A pasted URL stays plain text inside a canvas.
    private static func canvasUnfurl(_ url: String) -> String {
        let safe = url
            .replacingOccurrences(of: "(", with: "%28")
            .replacingOccurrences(of: ")", with: "%29")
        return "![](\(safe))"
    }

    private static func slackLabel(_ text: String) -> String {
        text.replacingOccurrences(of: "|", with: " ")
            .replacingOccurrences(of: "<", with: "")
            .replacingOccurrences(of: ">", with: "")
            .replacingOccurrences(of: "\n", with: " ")
    }

    private static func samePerson(_ calendar: String, _ slack: String) -> Bool {
        let calendar = calendar.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let slack = slack.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !calendar.isEmpty, !slack.isEmpty else { return false }
        return calendar == slack
            || calendar.hasPrefix(slack + " ")
            || calendar.hasPrefix(slack + "(")
            || slack.hasPrefix(calendar + " ")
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

/// Walks every note that has a summary or a transcript. A click runs it now.
/// Daily and weekly check at 10:00am local time, or on the next open after that.
@MainActor
final class SlackBackupController: ObservableObject {
    static let shared = SlackBackupController()

    @Published private(set) var running = false
    @Published private(set) var index = 0
    @Published private(set) var total = 0
    @Published private(set) var currentTitle = ""
    @Published private(set) var summary = ""
    /// "Last sync at 1:28 PM, Dec 21 had 12 notes." Empty until a pass lists notes.
    @Published private(set) var lastSyncSentence = ""

    private static let lastRunKey = "slack.mcp.fullBackupLastRun"
    private static let lastSummaryKey = "slack.mcp.fullBackupLastSummary"
    private static let lastCountKey = "slack.mcp.fullBackupLastCount"
    private static let lastSentenceKey = "slack.mcp.fullBackupSentence"
    private static let hour = 10

    private weak var store: SessionStore?
    private var task: Task<Void, Never>?
    private var alarm: Task<Void, Never>?
    private var wakeObserver: NSObjectProtocol?
    /// A pass stopped from Settings does not count as today's run.
    private var stampWhenStopped = true

    private init() {
        summary = UserDefaults.standard.string(forKey: Self.lastSummaryKey) ?? ""
        lastSyncSentence = UserDefaults.standard.string(forKey: Self.lastSentenceKey) ?? ""
    }

    func bind(_ store: SessionStore) {
        self.store = store
        guard wakeObserver == nil else { return }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.consider()
            }
        }
    }

    /// The circle, and a daily or weekly check that is already due.
    func toggle() {
        if running {
            stop()
        } else {
            begin(manual: true)
        }
    }

    func arm() {
        consider()
    }

    /// Full backup was turned off. Leave the last finish time where it is.
    func disable() {
        alarm?.cancel()
        alarm = nil
        guard running else { return }
        stampWhenStopped = false
        task?.cancel()
    }

    var callout: String {
        if running {
            let title = currentTitle.isEmpty ? "Notes" : currentTitle
            return "Backing up \(index) of \(total)\n\(title)\nClick to stop"
        }
        if summary.isEmpty { return "Back up every note" }
        return "Back up every note\n\(summary)"
    }

    private func stop() {
        stampWhenStopped = true
        task?.cancel()
    }

    private func begin(manual: Bool) {
        guard !running, let store else { return }
        guard UserDefaults.standard.bool(forKey: SlackMCP.fullBackupKey) else { return }
        guard SlackMCPKeychain.load()?.accessToken != nil else { return }
        if !manual, !isDue(Date()) { return }
        stampWhenStopped = true
        running = true
        index = 0
        total = 0
        currentTitle = ""
        task = Task { [weak self] in
            await self?.run(store: store)
        }
    }

    private struct SyncOutcome {
        var lines: [(title: String, note: URL, url: String, emails: [String])]
        var reconnect: Bool
        var finished: Int
    }

    private enum NoteResult: Sendable {
        case wrote(title: String, note: URL, canvas: String, emails: [String])
        case skipped(title: String)
        case reconnect
        case failed
        case cancelled
    }

    /// Five notes at a time. A note that matches its canvas finishes and frees the slot.
    private static func syncNotes(
        _ notes: [URL],
        store: SessionStore,
        startingAt: Int,
        progress: @escaping @MainActor (Int, String) -> Void
    ) async -> SyncOutcome {
        let width = min(5, notes.count)
        var lines: [(title: String, note: URL, url: String, emails: [String])] = []
        var reconnect = false
        var done = 0
        await withTaskGroup(of: NoteResult.self) { group in
            var cursor = 0
            var stop = false
            func enqueue() {
                guard !stop, !Task.isCancelled, cursor < notes.count else { return }
                let url = notes[cursor]
                cursor += 1
                group.addTask { @MainActor in
                    await oneNote(url, store: store)
                }
            }
            for _ in 0..<width { enqueue() }
            while let result = await group.next() {
                done += 1
                let index = startingAt + done
                switch result {
                case .wrote(let title, let note, let canvas, let emails):
                    lines.append((title, note, canvas, emails))
                    await progress(index, title)
                case .skipped(let title):
                    await progress(index, title)
                case .reconnect:
                    reconnect = true
                    stop = true
                    await progress(index, "")
                case .failed, .cancelled:
                    await progress(index, "")
                }
                enqueue()
            }
        }
        return SyncOutcome(lines: lines, reconnect: reconnect, finished: done)
    }

    @MainActor
    private static func oneNote(_ url: URL, store: SessionStore) async -> NoteResult {
        let title = url.deletingPathExtension().lastPathComponent
        if Task.isCancelled { return .cancelled }
        if SlackNoteActivity.isSummarizing(url) { return .skipped(title: title) }
        do {
            let result = try await SlackCanvasPush.backupNote(url: url, store: store)
            if result.wrote, let canvas = result.canvasURL, !canvas.isEmpty {
                return .wrote(title: title, note: url, canvas: canvas, emails: store.attendeeEmails(of: url))
            }
            return .skipped(title: title)
        } catch is CancellationError {
            return .cancelled
        } catch let error as SlackMCPError where SlackCanvasPush.needsReconnect(error.message) {
            return .reconnect
        } catch {
            return .failed
        }
    }

    private func run(store: SessionStore) async {
        let notes = store.allSessionURLs().filter { url in
            let notes = store.loadNotes(url).trimmingCharacters(in: .whitespacesAndNewlines)
            let transcript = store.rawTranscript(of: url).trimmingCharacters(in: .whitespacesAndNewlines)
            return !notes.isEmpty || !transcript.isEmpty
        }
        let series = notes.filter { store.seriesDisplayName(of: $0) != nil }
        let meetings = notes.filter { store.seriesDisplayName(of: $0) == nil }
        total = notes.count + series.count
        var lines: [(title: String, note: URL, url: String, emails: [String])] = []
        var reconnect = false
        var completed = 0
        let report: @MainActor (Int, String) -> Void = { [weak self] done, title in
            self?.index = done
            self?.currentTitle = title
        }
        let seriesPass = await Self.syncNotes(series, store: store, startingAt: completed, progress: report)
        lines.append(contentsOf: seriesPass.lines)
        reconnect = seriesPass.reconnect
        completed += seriesPass.finished
        if !reconnect, !Task.isCancelled {
            let meetingPass = await Self.syncNotes(meetings, store: store, startingAt: completed, progress: report)
            lines.append(contentsOf: meetingPass.lines)
            reconnect = meetingPass.reconnect
            completed += meetingPass.finished
        }
        if !reconnect, !Task.isCancelled {
            let linked = await Self.syncNotes(series, store: store, startingAt: completed, progress: report)
            lines.append(contentsOf: linked.lines)
            reconnect = linked.reconnect
        }
        var seen = Set<String>()
        lines = lines.filter { seen.insert($0.url).inserted }
        let cancelled = Task.isCancelled
        let stamp = stampWhenStopped
        stampWhenStopped = true
        running = false
        currentTitle = ""
        task = nil
        guard stamp else { return }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastRunKey)
        if reconnect && lines.isEmpty {
            summary = "Slack needs to be connected again."
            UserDefaults.standard.set(summary, forKey: Self.lastSummaryKey)
            await SlackCanvasPush.reportBackup(summary)
            consider()
            return
        }
        guard !lines.isEmpty else {
            if notes.isEmpty { summary = "Nothing to back up" }
            consider()
            return
        }
        let when = Date()
        let sentence = Self.syncSentence(at: when, count: lines.count)
        if !reconnect {
            lastSyncSentence = sentence
            summary = sentence
            UserDefaults.standard.set(sentence, forKey: Self.lastSummaryKey)
            UserDefaults.standard.set(sentence, forKey: Self.lastSentenceKey)
            UserDefaults.standard.set(lines.count, forKey: Self.lastCountKey)
        } else {
            summary = "Slack needs to be connected again."
            UserDefaults.standard.set(summary, forKey: Self.lastSummaryKey)
        }
        let head = reconnect ? "Slack needs to be connected again." : sentence
        await SlackCanvasPush.reportBackup(Self.message(head: head, lines: lines.map { ($0.note, $0.url) }, store: store, stopped: cancelled && !reconnect))
        consider()
    }

    private func consider() {
        alarm?.cancel()
        alarm = nil
        guard UserDefaults.standard.bool(forKey: SlackMCP.fullBackupKey) else { return }
        guard SlackMCPKeychain.load() != nil else { return }
        let rate = SlackFullBackupRate(rawValue: UserDefaults.standard.string(forKey: SlackMCP.fullBackupRateKey) ?? "") ?? .once
        guard rate == .daily || rate == .weekly else { return }
        guard !running else { return }
        let now = Date()
        guard let today = Self.ten(on: now) else { return }
        if now < today {
            schedule(at: today)
            return
        }
        if isDue(now) {
            begin(manual: false)
        } else {
            schedule(at: Self.nextTen(after: now, includingToday: false))
        }
    }

    private func isDue(_ now: Date) -> Bool {
        let rate = SlackFullBackupRate(rawValue: UserDefaults.standard.string(forKey: SlackMCP.fullBackupRateKey) ?? "") ?? .once
        let stored = UserDefaults.standard.double(forKey: Self.lastRunKey)
        guard stored > 0 else { return rate == .daily || rate == .weekly }
        let last = Date(timeIntervalSince1970: stored)
        switch rate {
        case .once:
            return false
        case .daily:
            return !Calendar.current.isDate(last, inSameDayAs: now)
        case .weekly:
            return now.timeIntervalSince(last) >= 7 * 24 * 60 * 60
        }
    }

    private func schedule(at date: Date) {
        alarm?.cancel()
        let delay = date.timeIntervalSinceNow
        guard delay > 0 else { return }
        alarm = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.consider() }
        }
    }

    private static func ten(on day: Date) -> Date? {
        Calendar.current.date(bySettingHour: hour, minute: 0, second: 0, of: day)
    }

    private static func nextTen(after now: Date, includingToday: Bool) -> Date {
        if includingToday, let today = ten(on: now), now < today { return today }
        let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: now) ?? now.addingTimeInterval(86_400)
        return ten(on: tomorrow) ?? tomorrow
    }

    /// Settings and the hover callout. "Last sync at 1:28 PM, Dec 21 had 12 notes."
    private static func syncSentence(at date: Date, count: Int) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        let day = date.formatted(.dateTime.month(.abbreviated).day())
        let notes = count == 1 ? "1 note" : "\(count) notes"
        return "Last sync at \(time), \(day) had \(notes)."
    }

    /// One Slack message. A series canvas, then each of its meetings on a quoted line.
    private static func message(head: String, lines: [(note: URL, canvas: String)], store: SessionStore, stopped: Bool) -> String {
        var rows = [stopped ? "Stopped. \(head)" : head, ""]
        var used = rows.joined(separator: "\n").utf8.count
        var shown = 0
        var order: [URL] = []
        var seriesCanvas: [URL: String] = [:]
        var meetings: [URL: [String]] = [:]
        var loose: [String] = []
        for line in lines {
            if store.seriesDisplayName(of: line.note) != nil {
                if seriesCanvas[line.note] == nil, meetings[line.note] == nil { order.append(line.note) }
                seriesCanvas[line.note] = line.canvas
                continue
            }
            let filename = line.note.deletingPathExtension().lastPathComponent
            let series = SessionStore.seriesName(from: filename)
            let seriesURL = store.seriesFileURL(title: series, in: line.note.deletingLastPathComponent())
            if store.eventInfo(of: line.note) != nil,
               FileManager.default.fileExists(atPath: seriesURL.path),
               let parent = store.slackCanvasURL(of: seriesURL), !parent.isEmpty {
                if seriesCanvas[seriesURL] == nil, meetings[seriesURL] == nil { order.append(seriesURL) }
                seriesCanvas[seriesURL] = parent
                meetings[seriesURL, default: []].append(line.canvas)
                continue
            }
            loose.append(line.canvas)
        }
        func append(_ row: String) -> Bool {
            if used + row.utf8.count > 3500 { return false }
            rows.append(row)
            used += row.utf8.count + 1
            shown += 1
            return true
        }
        for key in order {
            if let canvas = seriesCanvas[key] {
                guard append(canvas) else {
                    rows.append("and \(lines.count - shown) more")
                    return rows.joined(separator: "\n")
                }
                rows.append("")
                used += 1
            }
            for canvas in meetings[key] ?? [] {
                guard append(canvas) else {
                    rows.append("and \(lines.count - shown) more")
                    return rows.joined(separator: "\n")
                }
                rows.append("")
                used += 1
            }
            if !(meetings[key] ?? []).isEmpty {
                rows.append("")
                used += 1
            }
        }
        for canvas in loose {
            guard append(canvas) else {
                rows.append("and \(lines.count - shown) more")
                return rows.joined(separator: "\n")
            }
            rows.append("")
            used += 1
        }
        return rows.joined(separator: "\n")
    }
}

/// Email to Slack user id for the life of this launch. A miss is remembered too.
private actor SlackMentionLookup {
    static let shared = SlackMentionLookup()
    private var people: [String: SlackMatchedUser] = [:]

    func id(for email: String, token: String) async -> String? {
        await user(for: email, token: token)?.id
    }

    func user(for email: String, token: String) async -> SlackMatchedUser? {
        let email = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard email.contains("@") else { return nil }
        if let cached = people[email] {
            return cached.id.isEmpty ? nil : cached
        }
        let found = await Self.lookup(email: email, token: token) ?? SlackMatchedUser(id: "", names: [])
        people[email] = found
        return found.id.isEmpty ? nil : found
    }

    private static func lookup(email: String, token: String) async -> SlackMatchedUser? {
        guard let url = URL(string: "https://slack.com/api/users.lookupByEmail") else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var components = URLComponents()
        components.queryItems = [URLQueryItem(name: "email", value: email)]
        request.httpBody = Data((components.percentEncodedQuery ?? "").utf8)
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let decoded = try? JSONDecoder().decode(SlackEmailLookup.self, from: data),
              decoded.ok,
              let user = decoded.user,
              !user.id.isEmpty
        else { return nil }
        return SlackMatchedUser(id: user.id, names: user.names)
    }
}

private struct SlackMatchedUser {
    var id: String
    var names: [String]
}

private struct SlackEmailLookup: Decodable {
    var ok: Bool
    var user: User?
    struct User: Decodable {
        var id: String
        var realName: String?
        var profile: Profile?
        struct Profile: Decodable {
            var realName: String?
            var displayName: String?
            enum CodingKeys: String, CodingKey {
                case realName = "real_name"
                case displayName = "display_name"
            }
        }
        enum CodingKeys: String, CodingKey {
            case id
            case realName = "real_name"
            case profile
        }
        var names: [String] {
            [realName, profile?.realName, profile?.displayName]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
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
