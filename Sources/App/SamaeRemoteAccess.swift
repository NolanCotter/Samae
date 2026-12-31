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
import Foundation

@MainActor
final class SamaeRemoteAccess {
    static let shared = SamaeRemoteAccess()
    static let port: UInt16 = 4444
    private static let tokenFile = "samae_remote_access_token.txt"

    private var keepAlivePlayer: AVAudioPlayer?
    private var observers: [NSObjectProtocol] = []
    private var running = false
    private var accessToken = ""

    private init() {}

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
        let result = accessToken.withCString {
            SamaeRemoteServerStart($0, Self.port)
        }
        guard result == 0 else {
            SamaeLog.shared.append("[remote] server failed to start (errno=\(result))")
            return
        }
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

    // MARK: - Keep alive

    private func installKeepAliveObservers() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.startKeepAlive() }
        })
        observers.append(center.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.stopKeepAlive() }
        })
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
}
