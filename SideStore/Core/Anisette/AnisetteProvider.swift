//
//  AnisetteProvider.swift
//  SideStore
//
//  Created by Magesh K on 8/9/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import SideSign


// Junior IPAS: login used to spin forever when an anisette server or Apple
// hung without answering (no timeout anywhere in the sign-in path).
// Race the work against a deadline and surface OperationError.timedOut so
// the UI stops loading and the user can retry.
enum JuniorTimeout {
    private final class OnceBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false
        private var continuation: CheckedContinuation<T, Error>?

        func set(_ continuation: CheckedContinuation<T, Error>) {
            lock.lock(); self.continuation = continuation; lock.unlock()
        }

        func finish(_ result: Result<T, Error>) {
            lock.lock()
            guard !finished, let continuation else { lock.unlock(); return }
            finished = true
            lock.unlock()
            continuation.resume(with: result)
        }
    }

    static func run<T>(seconds: TimeInterval, _ work: @escaping () async throws -> T) async throws -> T {
        let box = OnceBox<T>()
        return try await withCheckedThrowingContinuation { continuation in
            box.set(continuation)
            Task {
                do { box.finish(.success(try await work())) }
                catch { box.finish(.failure(error)) }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                box.finish(.failure(OperationError.timedOut))
            }
        }
    }
}

enum AnisetteProvider {
    static func fetch(handler: AnisetteServerHandler? = nil) async throws -> ALTAnisetteData {
        // 45s cap: a dead anisette server must fail, not hang sign-in forever.
        return try await JuniorTimeout.run(seconds: 45) {
            try await fetchInternal(handler: handler)
        }
    }

    private static func fetchInternal(handler: AnisetteServerHandler? = nil) async throws -> ALTAnisetteData {
        if UserDefaults.standard.useOnDeviceAnisette {
            debugLog("[AnisetteProvider] Fetching anisette via On-Device Anisette (ODA)...")
            do {
                return try await OnDeviceAnisetteManager.shared.fetchAnisetteData()
            } catch {
                // ADI -45063 (pending session) etc: fall back to remote servers with rotation.
                debugLog("[AnisetteProvider] On-device Anisette failed (\(error)); falling back to remote Anisette servers.")
                UserDefaults.standard.useOnDeviceAnisette = false
                if UserDefaults.standard.menuAnisetteURL.isEmpty {
                    UserDefaults.standard.menuAnisetteURL = "https://new.ani.sidestore.io"
                }
                return try await fetchRemote(handler: handler)
            }
        } else {
            debugLog("[AnisetteProvider] Fetching anisette via remote server...")
            return try await fetchRemote(handler: handler)
        }
    }

    private static func fetchRemote(handler: AnisetteServerHandler? = nil) async throws -> ALTAnisetteData {
        let serverUrlStrings = await AnisetteServersManager.shared.getActiveServerURLs()
        let servers = serverUrlStrings.compactMap { URL(string: $0) }
        guard !servers.isEmpty else {
            throw AnisetteError.noServersConfigured
        }

        let lastServer = UserDefaults.standard.menuAnisetteURL
        let startIndex = servers.firstIndex(where: { $0.absoluteString == lastServer }) ?? 0

        let provider = SideSign.AnisetteDataManager.shared
        let existingBlob = AnisetteConfigManager.shared.anisetteAdiBlob.flatMap { Data(base64Encoded: $0) }
        let identifier = await AnisetteConfigManager.shared.resolveDeviceIdentifier()
        let headers = await AnisetteConfigManager.shared.makeRequestHeaders()

        let (anisetteData, newAdiBlob) = try await provider.fetchAnisetteDataWithFailover(
            servers: UserDefaults.standard.disableAnisetteRotation ? [servers[startIndex]] : servers,
            startIndex: startIndex,
            identifier: identifier,
            existingAdiBlob: existingBlob,
            headers: headers,
            onError: { error in
                if let anisetteError = error as? SideSign.AnisetteError,
                   case .outdatedV1Server(let serverURL, _) = anisetteError {
                    if UserDefaults.standard.defaultServerURL == serverURL.absoluteString {
                        return true
                    }
                    if let handler = handler {
                        let shouldContinue = try await handler.warnOutdatedAnisetteServer()
                        if shouldContinue {
                            UserDefaults.standard.defaultServerURL = serverURL.absoluteString
                        }
                        return shouldContinue
                    }
                }
                return false
            },
            onSuccess: { successfulServer in
                UserDefaults.standard.menuAnisetteURL = successfulServer.absoluteString
                debugLog("[AnisetteProvider] Successfully fetched Anisette data from \(successfulServer.absoluteString)")
            }
        )

        if let freshBlob = newAdiBlob {
            AnisetteConfigManager.shared.anisetteAdiBlob = freshBlob.base64EncodedString()
        }

        return anisetteData
    }
}
