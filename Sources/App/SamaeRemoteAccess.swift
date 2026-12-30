// SPDX-License-Identifier: GPL-3.0-only
//
//  SamaeRemoteAccess.swift
//  Token-gated TCP shell server embedded in Samae so the device can be
//  reached from a laptop over usbmux (no open LAN listener needed).
//
//  Protocol on port 4444:
//    first line "NOLAN"        -> interactive /bin/sh until the peer closes
//    first line "CMD <cmd>\n"  -> run `<cmd>` via /bin/sh -c, reply with
//                                 stdout+stderr, then close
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
    static let token = "NOLAN"
    static let port: UInt16 = 4444

    private var listenFd: Int32 = -1
    private var acceptThread: Thread?
    private var keepAlivePlayer: AVAudioPlayer?
    private var observers: [NSObjectProtocol] = []
    private var running = false

    private override init() {
        super.init()
    }

    func bootstrap() {
        guard !running else { return }
        running = true
        startServer()
        installKeepAliveObservers()
        SamaeLog.shared.append("[remote] shell server starting on port \(Self.port)")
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
        let thread = Thread { [weak self] in self?.acceptLoop() }
        thread?.name = "samae-remote-accept"
        thread?.stackSize = 256 * 1024
        thread?.start()
        acceptThread = thread
    }

    nonisolated private func acceptLoop() {
        while true {
            let client = accept(listenFd, nil, nil)
            guard client >= 0 else {
                if errno == EINTR { continue }
                return
            }
            Self.handleConnection(fd: client)
        }
    }

    nonisolated private static func handleConnection(fd: Int32) {
        // Ignore SIGPIPE on writes so a closed peer cannot kill the process.
        signal(SIGPIPE, SIG_IGN)
        var one: Int32 = 1
        _ = setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))

        let tokenLine = readLine(fd: fd)
        if tokenLine == Self.token {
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
        } else if tokenLine.hasPrefix("CMD ") {
            let command = String(tokenLine.dropFirst(4))
            let output = Self.runCommand(command)
            _ = output.withUnsafeBytes { ptr in
                write(fd, ptr.baseAddress, ptr.count)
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

    nonisolated private static func runCommand(_ command: String) -> Data {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("samae-remote-\(UUID().uuidString).out")
        guard let handle = fopen(tmp.path, "w+") else {
            return Data("open failed errno=\(errno)\n".utf8)
        }
        let fileNo = fileno(handle)
        let argv: [UnsafeMutablePointer<CChar>?] = [
            strdup("/bin/sh"), strdup("-c"), strdup(command), nil
        ]
        var pid: pid_t = 0
        var actions = posix_spawn_file_actions_t()
        posix_spawn_file_actions_init(&actions)
        posix_spawn_file_actions_adddup2(&actions, fileNo, 1)
        posix_spawn_file_actions_adddup2(&actions, fileNo, 2)
        let rc = posix_spawn(&pid, "/bin/sh", &actions, nil, argv, nil)
        posix_spawn_file_actions_destroy(&actions)
        argv.forEach { if let p = $0 { free(p) } }
        guard rc == 0 else {
            fclose(handle)
            try? FileManager.default.removeItem(at: tmp)
            return Data("spawn failed rc=\(rc) errno=\(errno)\n".utf8)
        }
        waitpid(pid, nil, 0)
        fflush(handle)
        let size = lseek(fileNo, 0, SEEK_END)
        lseek(fileNo, 0, SEEK_SET)
        var data = Data()
        if size > 0 {
            var buffer = [UInt8](repeating: 0, count: Int(size))
            _ = buffer.withUnsafeMutableBytes { ptr in
                read(fileNo, ptr.bindMemory(to: UInt8.self).baseAddress, Int(size))
            }
            data.append(contentsOf: buffer)
        } else {
            data.append(contentsOf: Data("(no output)\n".utf8))
        }
        fclose(handle)
        try? FileManager.default.removeItem(at: tmp)
        return data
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
