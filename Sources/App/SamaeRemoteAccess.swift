// SPDX-License-Identifier: GPL-3.0-only
//
//  SamaeRemoteAccess.swift
//  Token-gated TCP shell server embedded in Samae so the device can be
//  reached from a laptop over usbmux (no open LAN listener needed).
//
//  Protocol on port 4444:
//    first line "AUTH <token>" -> authenticated interactive /bin/sh
//    anything else             -> connection closed
//
//  The server also plays a looping silent tone while backgrounded so iOS
//  keeps the process (and the listener) alive; the audio background mode is
//  already declared in Info.plist.

import AVFoundation
import Darwin
import Foundation

@MainActor
final class SamaeRemoteAccess: NSObject, AVAudioPlayerDelegate {
    static let shared = SamaeRemoteAccess()
    static let port: UInt16 = 4444
    private static let tokenFile = "samae_remote_access_token.txt"

    private var listenFd: Int32 = -1
    private var acceptThread: Thread?
    private var keepAlivePlayer: AVAudioPlayer?
    private var observers: [NSObjectProtocol] = []
    private var running = false
    private var accessToken = ""

    private override init() {
        super.init()
    }

    func bootstrap() {
        guard !running else { return }
        running = true
        accessToken = Self.loadOrCreateToken()
        guard !accessToken.isEmpty else {
            SamaeLog.shared.append("[remote] could not create access token")
            return
        }
        startServer()
        installKeepAliveObservers()
        SamaeLog.shared.append("[remote] authenticated shell server starting on port \(Self.port)")
    }

    // MARK: - Server

    private func startServer() {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            SamaeLog.shared.append("[remote] socket() failed errno=\(errno)")
            return
        }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = INADDR_ANY
        addr.sin_port = Self.port.bigEndian
        let bindResult = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0, listen(fd, 4) == 0 else {
            SamaeLog.shared.append("[remote] bind/listen failed errno=\(errno)")
            close(fd)
            return
        }
        listenFd = fd
        let thread = Thread {
            Self.acceptLoop(fd: fd, token: self.accessToken)
        }
        thread?.name = "samae-remote-accept"
        thread?.stackSize = 256 * 1024
        thread?.start()
        acceptThread = thread
    }

    private static func loadOrCreateToken() -> String {
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(tokenFile)
        if let saved = try? String(contentsOf: url, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
           saved.count >= 32 {
            return saved
        }
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "") +
            UUID().uuidString.replacingOccurrences(of: "-", with: "")
        do {
            try (token + "\n").write(to: url, atomically: true, encoding: .utf8)
            return token
        } catch {
            SamaeLog.shared.append("[remote] token write failed: \(error.localizedDescription)")
            return ""
        }
    }

    nonisolated private static func acceptLoop(fd listenFd: Int32, token: String) {
        while true {
            let client = accept(listenFd, nil, nil)
            guard client >= 0 else {
                if errno == EINTR { continue }
                return
            }
            Self.handleConnection(fd: client, token: token)
        }
    }

    nonisolated private static func handleConnection(fd: Int32, token: String) {
        // Ignore SIGPIPE on writes so a closed peer cannot kill the process.
        signal(SIGPIPE, SIG_IGN)
        var one: Int32 = 1
        _ = setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))

        let tokenLine = readLine(fd: fd)
        guard tokenLine == "AUTH \(token)" else {
            close(fd)
            return
        }
        do {
            let argv: [UnsafeMutablePointer<CChar>?] = [
                strdup("/bin/sh"), strdup("-i"), nil
            ]
            var pid: pid_t = 0
            var actions = posix_spawn_file_actions_t()
            posix_spawn_file_actions_init(&actions)
            posix_spawn_file_actions_dup2(&actions, fd, 0)
            posix_spawn_file_actions_dup2(&actions, fd, 1)
            posix_spawn_file_actions_dup2(&actions, fd, 2)
            let rc = posix_spawn(&pid, "/bin/sh", &actions, nil, argv, nil)
            posix_spawn_file_actions_destroy(&actions)
            argv.forEach { if let p = $0 { free(p) } }
            if rc == 0 {
                waitpid(pid, nil, 0)
            } else {
                let msg = "spawn failed rc=\(rc) errno=\(errno)\n".data(using: .utf8) ?? Data()
                _ = msg.withUnsafeBytes { ptr in
                    write(fd, ptr.baseAddress, ptr.count)
                }
            }
        }
        close(fd)
    }

    nonisolated private static func readLine(fd: Int32) -> String {
        var buffer: [UInt8] = []
        var byte: UInt8 = 0
        while buffer.count < 4096 {
            let n = read(fd, &byte, 1)
            guard n == 1 else { break }
            if byte == 0x0A { break }
            if byte != 0x0D { buffer.append(byte) }
        }
        return String(decoding: buffer, as: UTF8.self)
    }

    // MARK: - Keep alive

    private func installKeepAliveObservers() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil, queue: .main
        ) { [weak self] _ in self?.startKeepAlive() })
        observers.append(center.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil, queue: .main
        ) { [weak self] _ in self?.stopKeepAlive() })
    }

    private func startKeepAlive() {
        guard keepAlivePlayer == nil,
              let url = Bundle.main.url(
                  forResource: "AirBeepStartSilence",
                  withExtension: "caf"
              ) ?? Bundle.main.url(
                  forResource: "AirBeepStartSilence",
                  withExtension: "m4a"
              ) else { return }
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.numberOfLoops = -1
            player.volume = 0.0001
            player.delegate = self
            player.play()
            keepAlivePlayer = player
        } catch {
            SamaeLog.shared.append("[remote] keep-alive audio failed: \(error.localizedDescription)")
        }
    }

    private func stopKeepAlive() {
        keepAlivePlayer?.stop()
        keepAlivePlayer = nil
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        // numberOfLoops = -1 handles looping; this is a safety net.
        if keepAlivePlayer === player, flag { player.play() }
    }
}
