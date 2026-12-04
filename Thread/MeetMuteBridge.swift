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

import Foundation
import Network

/// Listens on localhost for the Meet mute extension. The page's own
/// `data-is-muted` flag is not in the accessibility tree, so the extension
/// reads it and posts it here.
final class MeetMuteBridge: @unchecked Sendable {
    static let port: UInt16 = 17373
    static let token = "thread-meet-mute"

    private let queue = DispatchQueue(label: "com.thread.meet-mute-bridge")
    private var listener: NWListener?
    private let onMute: @Sendable (Bool) -> Void

    init(onMute: @escaping @Sendable (Bool) -> Void) {
        self.onMute = onMute
    }

    func start() {
        queue.async { [weak self] in
            self?.startOnQueue()
        }
    }

    private func startOnQueue() {
        guard listener == nil else { return }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: .ipv4(.loopback),
            port: .init(integerLiteral: Self.port)
        )
        guard let listener = try? NWListener(using: parameters) else { return }
        listener.newConnectionHandler = { [weak self] connection in
            self?.receive(connection)
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    private func receive(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, _, _ in
            if let data, let muted = self?.muted(in: data) {
                self?.onMute(muted)
                self?.respond(connection, status: "204 No Content")
            } else {
                self?.respond(connection, status: "403 Forbidden")
            }
        }
    }

    private func muted(in data: Data) -> Bool? {
        guard let text = String(data: data, encoding: .utf8),
              text.contains(Self.token) else { return nil }
        if text.contains("\"muted\":true") || text.contains("\"muted\": true") { return true }
        if text.contains("\"muted\":false") || text.contains("\"muted\": false") { return false }
        return nil
    }

    private func respond(_ connection: NWConnection, status: String) {
        let raw = "HTTP/1.1 \(status)\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"
        connection.send(content: Data(raw.utf8), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}
