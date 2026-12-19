//
//  CacheManager.swift
//  SideStore
//
//  Created by Magesh K on 28/06/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation

public final class CacheManager {
    public static let shared = CacheManager()

    private init() {}

    // Junior IPAS: arquivos em uso (IPA importado aguardando confirmacao,
    // extracao/instalacao em andamento) NUNCA podem ser apagados pela
    // limpeza. Apagar o temporario no meio gerava NSCocoaErrorDomain 260
    // (arquivo nao encontrado) ao instalar IPA grande, ex. CarParking.
    // Protecao com validade: depois dela a limpeza volta a apagar.
    private let protectedLock = NSLock()
    private var protectedPaths: [String: Date] = [:]

    public func protectFromPurge(_ url: URL, for duration: TimeInterval = 2 * 60 * 60) {
        protectedLock.lock()
        defer { protectedLock.unlock() }
        protectedPaths[url.standardizedFileURL.path] = Date().addingTimeInterval(duration)
    }

    public func isProtectedFromPurge(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        protectedLock.lock()
        defer { protectedLock.unlock() }
        let now = Date()
        protectedPaths = protectedPaths.filter { $0.value > now }
        return protectedPaths.keys.contains { protected in
            path == protected
                || path.hasPrefix(protected + "/")
                || protected.hasPrefix(path + "/")
        }
    }
    
    // MARK: - Directory Locations
    
    public var internalAppsDirectory: URL {
        return InstalledApp.appsDirectoryURL.appendingPathComponent("Payloads")
    }
    
    public var resignedAppsDirectory: URL {
        let documentsURL = FileManager.default.documentsDirectory
        return documentsURL.appendingPathComponent("ResignedApps")
    }
    
    // MARK: - App Fetching
    
    public func fetchInternalApps() -> [URL] {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: internalAppsDirectory.path) else {
            return []
        }
        guard let shaDirectories = try? fileManager.contentsOfDirectory(
            at: internalAppsDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        
        return shaDirectories.filter { url in
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                return false
            }
            let appURL = url.appendingPathComponent("App.app")
            return fileManager.fileExists(atPath: appURL.path)
        }
    }
    
    public func fetchResignedApps() -> [URL] {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: resignedAppsDirectory.path) else {
            return []
        }
        guard let urls = try? fileManager.contentsOfDirectory(at: resignedAppsDirectory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
            return []
        }
        return urls
    }
    
    // MARK: - Size Calculations & Formatting
    
    public func calculateSize(of url: URL) -> Int64 {
        guard let resourceValues = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey]) else { return 0 }
        
        if resourceValues.isDirectory == true {
            return getDirectorySize(at: url)
        }
        
        return Int64(resourceValues.fileSize ?? 0)
    }
    
    public func calculateCacheSize() -> Int64 {
        var totalSize: Int64 = 0
        let fileManager = FileManager.default
        
        // 1. Nuke cache size
        if let cachesDirectory = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let nukeCacheURL = cachesDirectory.appendingPathComponent("io.sidestore.Nuke")
            totalSize += getDirectorySize(at: nukeCacheURL)
        }
        
        // 2. Temporary directory size
        totalSize += getDirectorySize(at: fileManager.temporaryDirectory)

        // 2b. Resigned IPAs/apps + stray .ipa files (nunca guardar IPA apos uso)
        totalSize += getDirectorySize(at: resignedAppsDirectory)
        if let appDirs = try? fileManager.contentsOfDirectory(at: InstalledApp.appsDirectoryURL, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
            for dir in appDirs where dir.lastPathComponent != "Payloads" {
                if let files = try? fileManager.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) {
                    for file in files where file.pathExtension.lowercased() == "ipa" {
                        totalSize += calculateSize(of: file)
                    }
                }
            }
        }
        
        // 3. Uninstalled app backup directories size
        if let backupsDirectory = fileManager.appBackupsDirectory,
           let fileURLs = try? fileManager.contentsOfDirectory(at: backupsDirectory, includingPropertiesForKeys: [.isDirectoryKey, .nameKey], options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]) {
            
            // Get installed app bundle IDs
            let context = DatabaseManager.shared.viewContext
            let installedAppBundleIDs = Set(InstalledApp.all(in: context).map { $0.bundleIdentifier })
            
            for backupDirectory in fileURLs {
                if let resourceValues = try? backupDirectory.resourceValues(forKeys: [.isDirectoryKey, .nameKey]),
                   let isDirectory = resourceValues.isDirectory,
                   let bundleID = resourceValues.name {
                    if isDirectory && !installedAppBundleIDs.contains(bundleID) && !AppManager.shared.isActivelyManagingApp(withBundleID: bundleID) {
                        totalSize += getDirectorySize(at: backupDirectory)
                    }
                }
            }
        }
        
        return totalSize
    }
    
    public func formattedCacheSize() -> String {
        let size = calculateCacheSize()
        guard size > 0 else { return "0 KB" }
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useAll]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: size)
    }
    
    public func formattedCacheSize(completion: @escaping (String) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let size = self.calculateCacheSize()
            let result: String
            if size <= 0 {
                result = "0 KB"
            } else {
                let formatter = ByteCountFormatter()
                formatter.allowedUnits = [.useAll]
                formatter.countStyle = .file
                result = formatter.string(fromByteCount: size)
            }
            completion(result)
        }
    }
    
    // Junior IPAS: limpeza agressiva segura. Apaga sempre IPA/temporarios/
    // resignados e payloads de versoes antigas. Mantem SO o bundle atual de
    // cada app instalado (necessario p/ renovar), certificado/perfis e
    // backup de app instalado. Chamar so sem operacao em andamento.
    public func purgeDisposableCaches(activeSignatures: Set<String>, activeBundleIDs: Set<String>, isActivelyManaging: (String) -> Bool, shouldProceed: () -> Bool = { true }) {
        // Re-checar na hora de apagar: entre agendar a limpeza e ela rodar
        // o usuario pode ter comecado uma instalacao (corrida = erro 260).
        guard shouldProceed() else {
            debugLog("[CacheManager] Limpeza adiada: operacao em andamento.")
            return
        }
        let fm = FileManager.default
        func wipeContents(of dir: URL, skipRecent: Bool = false) {
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: []) else { return }
            for item in items {
                if isProtectedFromPurge(item) { continue }
                // Temporario recem-criado/escrito pode ser instalacao em
                // curso ou IPA importado aguardando confirmacao: nao apagar.
                if skipRecent,
                   let modified = try? item.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                   Date().timeIntervalSince(modified) < 15 * 60 {
                    continue
                }
                try? fm.removeItem(at: item)
            }
        }
        // Temporarios (downloads/extracoes) e resignados: nunca guardar,
        // mas nunca apagar o que esta em uso agora.
        guard shouldProceed() else { return }
        wipeContents(of: fm.temporaryDirectory, skipRecent: true)
        wipeContents(of: resignedAppsDirectory)
        // Cache de imagens + downloads/resume do Junior IPAS (resume velho
        // com redirect assinado expirado causava HTTP 618 repetido).
        if let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
            try? fm.removeItem(at: caches.appendingPathComponent("io.sidestore.Nuke"))
            wipeContents(of: caches.appendingPathComponent("JuniorIPASDownloads", isDirectory: true), skipRecent: true)
        }
        URLCache.shared.removeAllCachedResponses()
        // Payloads de versoes antigas (assinatura fora dos apps atuais).
        let payloads = InstalledApp.appsDirectoryURL.appendingPathComponent("Payloads")
        if let dirs = try? fm.contentsOfDirectory(at: payloads, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
            for dir in dirs where !activeSignatures.contains(dir.lastPathComponent) {
                try? fm.removeItem(at: dir)
            }
        }
        // Pastas de apps nao instalados + qualquer .ipa guardado.
        if let dirs = try? fm.contentsOfDirectory(at: InstalledApp.appsDirectoryURL, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
            for dir in dirs where dir.lastPathComponent != "Payloads" {
                if !activeBundleIDs.contains(dir.lastPathComponent) && !isActivelyManaging(dir.lastPathComponent) {
                    try? fm.removeItem(at: dir)
                } else if let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                    for file in files where file.pathExtension.lowercased() == "ipa" {
                        try? fm.removeItem(at: file)
                    }
                }
            }
        }
        // Backups de apps nao instalados.
        if let backups = fm.appBackupsDirectory,
           let dirs = try? fm.contentsOfDirectory(at: backups, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
            for dir in dirs where !activeBundleIDs.contains(dir.lastPathComponent) && !isActivelyManaging(dir.lastPathComponent) {
                try? fm.removeItem(at: dir)
            }
        }
        debugLog("[CacheManager] Limpeza agressiva concluida (IPA/temporarios/payloads antigos).")
    }

    public func delete(at url: URL) throws {
        try FileManager.default.removeItem(at: url)
    }
    
    private func getDirectorySize(at url: URL) -> Int64 {
        var size: Int64 = 0
        let fileManager = FileManager.default
        guard let enumerator = fileManager.enumerator(at: url,
                                                     includingPropertiesForKeys: [.fileSizeKey],
                                                     options: []) else { return 0 }
        for case let fileURL as URL in enumerator {
            if let fileSize = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                size += Int64(fileSize)
            }
        }
        return size
    }
}
