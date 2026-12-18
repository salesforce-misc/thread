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
import Foundation

/// A browser AppleScript that failed, or whose helper process quit.
struct BrowserScriptFailure: Error {
    var code: Int
    var message: String
}

/// Runs AppleScript in a second copy of this app, with no window.
/// A crash in Apple's scripting code quits that copy. This process keeps recording.
final class BrowserScriptHost: @unchecked Sendable {
    static let shared = BrowserScriptHost()
    static let launchArgument = "--browser-tabs"

    private let lock = NSLock()
    private var process: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var pipeIgnored = false
    private let replyLimit = 15.0
    private let frameLimit = 2_000_000

    private init() {}

    /// The second process. Reads one script at a time and writes the reply.
    static func serve() -> Never {
        NSApplication.shared.setActivationPolicy(.prohibited)
        signal(SIGPIPE, SIG_IGN)
        let input = FileHandle.standardInput
        let output = FileHandle.standardOutput
        let limit = 2_000_000
        while true {
            guard let header = readExact(input, 4),
                  let count = length(of: header),
                  count > 0, count <= limit,
                  let source = readExact(input, count),
                  let text = String(data: source, encoding: .utf8) else {
                exit(0)
            }
            var errorInfo: NSDictionary?
            let result = NSAppleScript(source: text)?.executeAndReturnError(&errorInfo)
            if let errorInfo {
                let code = errorInfo["NSAppleScriptErrorNumber"] as? Int ?? 1
                let message = errorInfo["NSAppleScriptErrorMessage"] as? String ?? ""
                let body = "\(code)\t\(message)"
                guard writeFrame(status: 1, body: Data(body.utf8), to: output, limit: limit) else { exit(0) }
            } else {
                let body = Data((result?.stringValue ?? "").utf8)
                guard writeFrame(status: 0, body: body, to: output, limit: limit) else { exit(0) }
            }
        }
    }

    func run(_ source: String) -> Result<String, BrowserScriptFailure> {
        lock.lock()
        defer { lock.unlock() }
        guard let sourceData = source.data(using: .utf8), sourceData.count <= frameLimit else {
            return .failure(BrowserScriptFailure(code: 1, message: "Browser script is empty"))
        }
        do {
            try ensure()
            guard let input, let output else {
                return .failure(BrowserScriptFailure(code: 1, message: "Browser helper is not running"))
            }
            var header = UInt32(sourceData.count).bigEndian
            try input.write(contentsOf: Data(bytes: &header, count: 4))
            try input.write(contentsOf: sourceData)
            let flag = KillFlag()
            let pid = process?.processIdentifier ?? 0
            let wait = DispatchWorkItem {
                guard !flag.cancelled, pid > 0 else { return }
                kill(pid, SIGKILL)
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + replyLimit, execute: wait)
            let reply = readReply(output)
            flag.cancel()
            wait.cancel()
            if reply == nil {
                stopLocked()
                NSLog("[tabs] browser helper quit")
                return .failure(BrowserScriptFailure(code: 1, message: "Browser helper quit"))
            }
            return reply!
        } catch {
            stopLocked()
            NSLog("[tabs] browser helper quit")
            return .failure(BrowserScriptFailure(code: 1, message: "Browser helper quit"))
        }
    }

    func stop() {
        lock.lock()
        stopLocked()
        lock.unlock()
    }

    private func ensure() throws {
        if !pipeIgnored {
            signal(SIGPIPE, SIG_IGN)
            pipeIgnored = true
        }
        if let process, process.isRunning { return }
        stopLocked()
        guard let url = Bundle.main.executableURL else {
            throw BrowserScriptFailure(code: 1, message: "Browser helper is missing")
        }
        let process = Process()
        process.executableURL = url
        process.arguments = [Self.launchArgument]
        let inPipe = Pipe()
        let outPipe = Pipe()
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = Pipe()
        try process.run()
        self.process = process
        input = inPipe.fileHandleForWriting
        output = outPipe.fileHandleForReading
    }

    private func stopLocked() {
        if let process, process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
        }
        process = nil
        input = nil
        output = nil
    }

    private func readReply(_ handle: FileHandle) -> Result<String, BrowserScriptFailure>? {
        guard let statusData = Self.readExact(handle, 8), statusData.count == 8 else { return nil }
        let status = Self.length(of: Data(statusData.prefix(4))) ?? 1
        guard let count = Self.length(of: Data(statusData.suffix(4))),
              count <= frameLimit,
              let body = Self.readExact(handle, count),
              let text = String(data: body, encoding: .utf8) else { return nil }
        if status == 0 {
            return .success(text)
        }
        let parts = text.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
        let code = Int(parts.first ?? "") ?? 1
        let message = parts.count > 1 ? String(parts[1]) : text
        return .failure(BrowserScriptFailure(code: code, message: message))
    }

    private static func readExact(_ handle: FileHandle, _ count: Int) -> Data? {
        if count == 0 { return Data() }
        var data = Data()
        data.reserveCapacity(count)
        while data.count < count {
            do {
                guard let piece = try handle.read(upToCount: count - data.count), !piece.isEmpty else {
                    return nil
                }
                data.append(piece)
            } catch {
                return nil
            }
        }
        return data
    }

    private static func length(of data: Data) -> Int? {
        guard data.count == 4 else { return nil }
        let value = data.withUnsafeBytes { $0.load(as: UInt32.self) }
        return Int(UInt32(bigEndian: value))
    }

    private static func writeFrame(status: UInt32, body: Data, to handle: FileHandle, limit: Int) -> Bool {
        let body = body.count <= limit ? body : Data(body.prefix(limit))
        var statusBE = status.bigEndian
        var countBE = UInt32(body.count).bigEndian
        var frame = Data()
        frame.append(Data(bytes: &statusBE, count: 4))
        frame.append(Data(bytes: &countBE, count: 4))
        frame.append(body)
        do {
            try handle.write(contentsOf: frame)
            return true
        } catch {
            return false
        }
    }
}

private final class KillFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var didCancel = false
    var cancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return didCancel
    }
    func cancel() {
        lock.lock()
        didCancel = true
        lock.unlock()
    }
}
