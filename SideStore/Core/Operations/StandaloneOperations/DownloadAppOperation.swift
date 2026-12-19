//
//  DownloadAppOperation.swift
//  AltStore
//
//  Created by Riley Testut on 6/10/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

import Foundation
import Network
import UniformTypeIdentifiers
import SideSign

final class DownloadAppOperation: BasePipelineOperation<InstallAppOperationContext, ALTApplication>, @unchecked Sendable {
    private(set) var app: AppProtocol

    private let appName: String
    private let bundleIdentifier: String
    private var sourceURL: URL?
    private let destinationURL: URL

    private let session = URLSession(configuration: .default)
    private let temporaryDirectory = FileManager.default.uniqueTemporaryURL()
    private var activeDownloadTask: URLSessionDownloadTask?
    // Junior IPAS (build 21): cache/resume/pre-checagens, sem tocar login/tunel.
    private var expectedSize: Int64 = 0
    private var downloadedFromCache = false

    override func cancel() {
        super.cancel()
        if let task = self.activeDownloadTask, let url = task.originalRequest?.url {
            let resumeURL = Self.resumeDataURL(for: url)
            task.cancel(byProducingResumeData: { data in
                if let data { try? data.write(to: resumeURL, options: .atomic) }
            })
        } else {
            self.activeDownloadTask?.cancel()
        }
    }

    private static var cacheDirectory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("JuniorIPASDownloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func cacheKey(for url: URL, bundleIdentifier: String, expectedSize: Int64) -> String {
        var hash: UInt64 = 5381
        for byte in url.absoluteString.utf8 { hash = hash &* 33 &+ UInt64(byte) }
        let safeBundle = bundleIdentifier.replacingOccurrences(of: "/", with: "_")
        return "\(safeBundle)-\(expectedSize)-\(String(hash, radix: 16))"
    }

    private static func resumeDataURL(for url: URL) -> URL {
        // Chave so pela URL: o cancel() nao conhece o tamanho esperado.
        var hash: UInt64 = 5381
        for byte in url.absoluteString.utf8 { hash = hash &* 33 &+ UInt64(byte) }
        return cacheDirectory.appendingPathComponent("resume-\(String(hash, radix: 16)).data")
    }

    // Resume velho guarda o redirect assinado do GitHub ja expirado:
    // reusar gera HTTP 618/403 em toda tentativa. So retoma se recente.
    private static func freshResumeData(for url: URL) -> Data? {
        let resumeURL = resumeDataURL(for: url)
        guard let data = try? Data(contentsOf: resumeURL), !data.isEmpty else { return nil }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: resumeURL.path),
           let modified = attrs[.modificationDate] as? Date,
           Date().timeIntervalSince(modified) > 30 * 60 {
            try? FileManager.default.removeItem(at: resumeURL)
            return nil
        }
        return data
    }

    init(app: AppProtocol, destinationURL: URL, context: InstallAppOperationContext) throws {
        self.app = app

        self.appName = app.name
        self.bundleIdentifier = context.bundleIdentifier
        self.sourceURL = app.url
        self.destinationURL = destinationURL

        try super.init(context: context)
    }

    override func execute(parentProgress: Progress?) async throws -> ALTApplication {
        let startTime = CFAbsoluteTimeGetCurrent()
        debugLog("[DownloadAppOperation] execute() started")
        defer {
            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            debugLog("[DownloadAppOperation] execute() took: \(String(format: "%.3fs", elapsed))")
        }
        try await super.executePreconditionCheck(parentProgress: parentProgress)
        
        defer {
            if FileManager.default.fileExists(atPath: self.temporaryDirectory.path) {
                do {
                    try FileManager.default.removeItem(at: self.temporaryDirectory)
                } catch {
                    debugLog("[DownloadAppOperation] Failed to remove DownloadAppOperation temporary directory: \(self.temporaryDirectory). \(error)")
                }
            }
        }
        
        if self.isCancelled { throw OperationError.cancelled }
        if let error = self.context.error { throw error }
        
        debugLog("[DownloadAppOperation] Downloading App: \(self.bundleIdentifier)")

        do {
            var appVersion: AppVersion?

            if let version = app as? AppVersion {
                appVersion = version
            } else if let storeApp = app as? StoreApp {
                guard let latestVersion = storeApp.latestAvailableVersion else {
                    throw OperationError.missingUpdate(appName: self.appName)
                }

                // Attempt to download latest _available_ version, and fall back to older versions if necessary.
                appVersion = latestVersion
            }

            if let appVersion {
                self.expectedSize = appVersion.size
                try self.verify(appVersion)
                
                // set release Track for install/update
                if let track = appVersion.releaseTrack {
                    self.context.releaseTrack = track
                }
            }

            return try await self.download(appVersion ?? app)
            
        } catch let error as VerificationError where error.code == .iOSVersionNotSupported {
            let handler = self.context.handler.unsupportedVersionHandler
            guard let storeApp = app.storeApp,
                  let latestSupportedVersion = storeApp.latestSupportedVersion,
                  case let version = latestSupportedVersion.version,
                  version != storeApp.installedApp?.version
            else {
                throw error
            }

            if let installedApp = storeApp.installedApp {
                // guard !installedApp.matches(latestSupportedVersion) else { return self.finish(.failure(error)) }
                guard installedApp.hasUpdate else {
                    throw error
                }
            }

            let localizedVersion = latestSupportedVersion.localizedVersion
            let shouldDownload = try await handler.resolveUnsupportediOSVersion(
                errorDescription: error.localizedDescription,
                appName: self.appName,
                compatibleVersion: localizedVersion
            )

            if shouldDownload {
                return try await self.download(latestSupportedVersion)
            } else {
                throw OperationError.cancelled
            }
        }
    }

    private func verify(_ version: AppVersion) throws {
        if let minOSVersion = version.minOSVersion, !ProcessInfo.processInfo.isOperatingSystemAtLeast(minOSVersion) {
            throw VerificationError.iOSVersionNotSupported(app: version, requiredOSVersion: minOSVersion)
        } else if let maxOSVersion = version.maxOSVersion, ProcessInfo.processInfo.operatingSystemVersion > maxOSVersion {
            throw VerificationError.iOSVersionNotSupported(app: version, requiredOSVersion: maxOSVersion)
        }
    }
    
    private func download(@Managed _ app: AppProtocol) async throws -> ALTApplication {
        guard let sourceURL = self.sourceURL else {
            throw OperationError.invalidParameters("Missing download URL for '\(self.appName)'.")
        }
        if let appVersion = app as? AppVersion {
            // All downloads go through this path, and `app` is
            // always an AppVersion if downloading from a source,
            // so context.appVersion != nil means downloading from source.
            self.context.appVersion = appVersion
        }
        
        let appBundle = try await downloadIPA(from: sourceURL)
        
        if self.context.bundleIdentifier == StoreApp.dolphinAppID, self.context.bundleIdentifier != appBundle.bundleIdentifier {
            // Manually update the app's bundle identifier to match the one specified in the source.
            // This allows people who previously installed the app to still update and refresh normally.
            try? appBundle.updateInfoPlist(with: [kCFBundleIdentifierKey as String: StoreApp.dolphinAppID])
        }
        
        let dependencies = try await self.downloadDependencies(for: appBundle)
        if !dependencies.isEmpty {
            self.debugLog("[DownloadAppOperation] Downloaded \(dependencies.count) dependencies for \(appBundle.name): \(dependencies.map(\.lastPathComponent))")
        }
        
        debugLog("[DownloadAppOperation] Moving extracted bundle from \(appBundle.fileURL.path) to destination \(self.destinationURL.path)")
        CacheManager.shared.protectFromPurge(appBundle.fileURL)
        CacheManager.shared.protectFromPurge(self.destinationURL)
        try FileManager.default.createDirectory(at: self.destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: nil)
        try FileManager.default.moveItem(at: appBundle.fileURL, to: self.destinationURL, shouldReplace: true)
        debugLog("[DownloadAppOperation] Moving bundle to destination succeeded")
        
        guard let movedAppBundle = ALTApplication(fileURL: self.destinationURL) else {
            throw OperationError.missingAppBundle(reason: "Could not load moved app bundle at '\(self.destinationURL.lastPathComponent)'")
        }
        self.setProgress(100)
        return movedAppBundle
    }
    
    func downloadIPA(from sourceURL: URL) async throws -> ALTApplication {
        let fileURL: URL
        
        if sourceURL.isFileURL {
            fileURL = sourceURL
            self.setProgress(75)
        } else {
            // Regular app
            fileURL = try await downloadFile(from: sourceURL)
        }
        
        defer {
            if !sourceURL.isFileURL && !self.downloadedFromCache && FileManager.default.fileExists(atPath: fileURL.path) {
                try? FileManager.default.removeItem(at: fileURL)
            }
        }
        
        // Proteger da limpeza agressiva durante toda a instalacao: apagar
        // temporario/IPA no meio gerava NSCocoaErrorDomain 260.
        CacheManager.shared.protectFromPurge(fileURL)
        CacheManager.shared.protectFromPurge(self.temporaryDirectory)
        CacheManager.shared.protectFromPurge(self.context.temporaryDirectory)

        guard FileManager.default.fileExists(atPath: fileURL.path),
              let resourceValues = try? fileURL.resourceValues(forKeys: [.isDirectoryKey]) else {
            throw OperationError.missingAppBundle(reason: "Arquivo do IPA nao encontrado: '\(fileURL.lastPathComponent)'. Selecione o arquivo de novo nos Arquivos e tente outra vez.")
        }
        
        try FileManager.default.createDirectory(at: self.temporaryDirectory, withIntermediateDirectories: true, attributes: nil)
        
        let appBundleURL: URL
        
        if resourceValues.isDirectory == true {
            // Directory, so assuming this is .app bundle.
            guard ALTApplication(fileURL: fileURL) != nil else {
                throw OperationError.missingAppBundle(reason: "Directory at '\(fileURL.lastPathComponent)' is not a valid bundle directory")
            }
            
            appBundleURL = self.temporaryDirectory.appendingPathComponent(fileURL.lastPathComponent)
            try FileManager.default.copyItem(at: fileURL, to: appBundleURL)
        } else {
            // File, so assuming this is a .ipa file.
            // Junior IPAS: extracao em streaming ZIP64. O unzip antigo
            // carregava cada arquivo inteiro na memoria e o iOS matava
            // o app (crash sem erro) em IPA grande, ex. 3,58 GB.
            if let ipaSize = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize,
               ipaSize > 700_000_000,
               let free = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
               free < Int64(ipaSize) * 2 + 500_000_000 {
                throw OperationError.invalidParameters("Espaço livre insuficiente para instalar este IPA grande (precisa de ~\(ByteCountFormatter.string(fromByteCount: Int64(ipaSize) * 2 + 500_000_000, countStyle: .file)) livres). Libere espaço e tente de novo.")
            }
            appBundleURL = try JuniorStreamingUnzip.unzipAppBundle(at: fileURL, to: self.temporaryDirectory) { fraction in
                self.setProgress(75 + Int64(fraction * 24))
            }
            
            // Use context's temporaryDirectory to ensure .ipa isn't deleted before we're done installing.
            try FileManager.default.createDirectory(at: self.context.temporaryDirectory, withIntermediateDirectories: true, attributes: nil)
            let ipaURL = self.context.temporaryDirectory.appendingPathComponent("App.ipa")
            if FileManager.default.fileExists(atPath: ipaURL.path) {
                try? FileManager.default.removeItem(at: ipaURL)
            }
            // Hard link: sem duplicar IPA grande no disco; fallback copia.
            do { try FileManager.default.linkItem(at: fileURL, to: ipaURL) }
            catch { try FileManager.default.copyItem(at: fileURL, to: ipaURL) }
            
            self.context.ipaURL = ipaURL
        }
        
        guard let appBundle = ALTApplication(fileURL: appBundleURL) else {
            throw OperationError.missingAppBundle(reason: "Could not load unzipped app bundle at '\(appBundleURL.lastPathComponent)'")
        }

        // perform cleanup of the temp files (cache do Junior IPAS fica p/ retry nao re-baixar)
        if !sourceURL.isFileURL && !self.downloadedFromCache && FileManager.default.fileExists(atPath: fileURL.path) {
            verboseLog("[DownloadAppOperation] Removing downloaded temp file at: \(fileURL.path)")
            do {
                try FileManager.default.removeItem(at: fileURL)
            } catch {
                verboseLog("[DownloadAppOperation] Removing downloaded temp error: \(error)")
            }
        }

        return appBundle
    }
    
    func downloadFile(from downloadURL: URL) async throws -> URL {
        debugLog("[JuniorIPAS] Download iniciado: \(downloadURL)")
        try await self.precheckDownload(expectedSize: self.expectedSize)

        let key = Self.cacheKey(for: downloadURL, bundleIdentifier: self.bundleIdentifier, expectedSize: self.expectedSize)
        let cacheURL = Self.cacheDirectory.appendingPathComponent(key + ".ipa")
        if let attrs = try? FileManager.default.attributesOfItem(atPath: cacheURL.path),
           let cachedSize = attrs[.size] as? Int64, cachedSize > 1_000_000,
           self.expectedSize <= 0 || cachedSize == self.expectedSize {
            debugLog("[JuniorIPAS] IPA ja em cache (\(ByteCountFormatter.string(fromByteCount: cachedSize, countStyle: .file))), sem re-baixar.")
            self.downloadedFromCache = true
            self.setProgress(75)
            return cacheURL
        }

        // Rede instavel (-1005 conexao perdida / -1001 timeout, print
        // 2026-12-19): 3 tentativas com espera curta nao bastavam e o
        // erro cru em ingles subia pro usuario. Agora sao 6 tentativas
        // com backoff crescente, esperando a rede voltar entre elas e
        // retomando do resume salvo (nao re-baixa do zero).
        let maxAttempts = 6
        var lastError: Error?
        for attempt in 1...maxAttempts {
            if self.isCancelled { throw OperationError.cancelled }
            do {
                let fileURL = try await self.downloadOnce(from: downloadURL, cacheURL: cacheURL)
                self.downloadedFromCache = true
                self.pruneDownloadCache(keeping: cacheURL)
                self.setProgress(75)
                return fileURL
            } catch {
                lastError = error
                let nsError = error as NSError
                var isInvalidResponse = false
                if let operationError = error as? OperationError, case .invalidResponse = operationError {
                    isInvalidResponse = true
                }
                // HTTP >= 400 (ex.: 618 do redirect assinado expirado) tambem
                // tenta de novo, mas SEM o resume envenenado: pedido fresco
                // gera um redirect novo do GitHub.
                if isInvalidResponse {
                    try? FileManager.default.removeItem(at: Self.resumeDataURL(for: downloadURL))
                }
                var isNoConnection = false
                if let operationError = error as? OperationError, case .noConnection = operationError {
                    isNoConnection = true
                }
                let transientCodes: Set<Int> = [NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost,
                                                NSURLErrorNotConnectedToInternet, NSURLErrorCannotConnectToHost,
                                                NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed,
                                                NSURLErrorInternationalRoamingOff, NSURLErrorDataNotAllowed,
                                                NSURLErrorCallIsActive]
                let retryable = isInvalidResponse || isNoConnection
                    || (nsError.domain == NSURLErrorDomain && transientCodes.contains(nsError.code))
                debugLog("[JuniorIPAS] Download tentativa \(attempt)/\(maxAttempts) falhou (codigo \(nsError.code)): \(error.localizedDescription)")
                guard retryable, attempt < maxAttempts else { break }
                if self.isCancelled { throw OperationError.cancelled }
                // Backoff crescente (3, 6, 12, 20, 30s) + espera a rede
                // voltar de verdade antes de gastar a proxima tentativa.
                let delays: [UInt64] = [3, 6, 12, 20, 30]
                let delay = delays[min(attempt - 1, delays.count - 1)]
                debugLog("[JuniorIPAS] Tentando de novo em \(delay)s (tentativa \(attempt + 1)/\(maxAttempts))...")
                try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
                if self.isCancelled { throw OperationError.cancelled }
                await self.waitForNetwork(timeout: 45)
            }
        }
        if let lastError {
            let nsError = lastError as NSError
            if nsError.domain == NSURLErrorDomain {
                throw OperationError.noConnection(reason: "A rede caiu durante o download (erro \(nsError.code)) e não voltou a tempo, mesmo tentando \(maxAttempts) vezes. Confira o Wi-Fi, aproxime do roteador e tente de novo — o download retoma de onde parou.")
            }
            throw lastError
        }
        throw OperationError.noConnection(reason: "Não foi possível baixar o IPA. Verifique a internet e tente de novo.")
    }

    // Espera a rede ficar utilizavel (path satisfied) ate o prazo.
    // Se nao voltar, retorna mesmo assim e a proxima tentativa decide.
    private func waitForNetwork(timeout: TimeInterval) async {
        let monitor = NWPathMonitor()
        monitor.start(queue: DispatchQueue.global(qos: .utility))
        defer { monitor.cancel() }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if self.isCancelled { return }
            if monitor.currentPath.status == .satisfied { return }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        debugLog("[JuniorIPAS] Rede ainda nao voltou apos \(Int(timeout))s; tentando mesmo assim.")
    }

    private func downloadOnce(from downloadURL: URL, cacheURL: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let delegate = DownloadProgressDelegate(progress: self.progress) { result in
                continuation.resume(with: result)
            }
            delegate.cacheURL = cacheURL
            delegate.resumeDataURL = Self.resumeDataURL(for: downloadURL)
            // Identificador unico por tentativa: reusar o mesmo ID de sessao
            // background de uma tentativa anterior (task zumbi registrada no
            // sistema) fazia o download novo travar sem progresso (ex.: 30%).
            let config = URLSessionConfiguration.background(withIdentifier: "com.junioripas.download." + UUID().uuidString)
            // waitsForConnectivity: queda curta de rede pausa e retoma
            // sozinho em vez de morrer com -1005 na hora; o watchdog de
            // 45s sem bytes continua impedindo espera infinita.
            config.waitsForConnectivity = true
            config.timeoutIntervalForRequest = 60
            config.timeoutIntervalForResource = 60 * 60
            config.httpMaximumConnectionsPerHost = 6
            config.allowsCellularAccess = true
            config.networkServiceType = .responsiveData
            let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
            let task: URLSessionDownloadTask
            if let resumeData = Self.freshResumeData(for: downloadURL) {
                debugLog("[JuniorIPAS] Retomando download de onde parou.")
                task = session.downloadTask(withResumeData: resumeData)
            } else {
                var request = URLRequest(url: downloadURL)
                request.cachePolicy = .reloadIgnoringLocalCacheData
                task = session.downloadTask(with: request)
            }
            delegate.task = task
            self.activeDownloadTask = task
            task.resume()
        }
    }

    // Pre-checagens claras (so leitura; nao altera login nem LocalDevVPN/tunel).
    private func precheckDownload(expectedSize: Int64) async throws {
        let path = await withCheckedContinuation { (continuation: CheckedContinuation<NWPath, Never>) in
            let monitor = NWPathMonitor()
            var resumed = false
            monitor.pathUpdateHandler = { path in
                guard !resumed else { return }
                resumed = true
                monitor.cancel()
                continuation.resume(returning: path)
            }
            monitor.start(queue: DispatchQueue.global(qos: .utility))
        }
        guard path.status == .satisfied else {
            throw OperationError.noConnection(reason: "Sem internet para baixar. Conecte no Wi-Fi e tente de novo.")
        }
        let viaWiFi = path.usesInterfaceType(.wifi)
        var installedCount = 0
        let context = DatabaseManager.shared.viewContext
        context.performAndWait {
            installedCount = (try? context.count(for: InstalledApp.fetchRequest())) ?? 0
        }
        debugLog("[JuniorIPAS] Pre-checagem: internet \(viaWiFi ? "Wi-Fi" : "celular/outra"), apps instalados \(installedCount) (limite conta gratuita: 3 slots / 10 App IDs por semana).")
        if expectedSize > 0,
           let free = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
           free < expectedSize * 3 + 500_000_000 {
            throw OperationError.invalidParameters("Espaço livre insuficiente para baixar e instalar (precisa de ~\(ByteCountFormatter.string(fromByteCount: expectedSize * 3 + 500_000_000, countStyle: .file))). Libere espaço e tente de novo.")
        }
    }

    private func pruneDownloadCache(keeping keepURL: URL) {
        let dir = Self.cacheDirectory
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]) else { return }
        let ipas = files.filter { $0.pathExtension == "ipa" && $0 != keepURL }
            .sorted { (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast > (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast }
        for old in ipas.dropFirst(2) { try? FileManager.default.removeItem(at: old) }
    }
    
    
    private func downloadDependencies(for appBundle: ALTApplication) async throws -> Set<URL> {
        guard FileManager.default.fileExists(atPath: appBundle.bundle.altstorePlistURL.path) else {
            return []
        }
        
        let data = try Data(contentsOf: appBundle.bundle.altstorePlistURL)
        let altstorePlist = try PropertyListDecoder().decode(AltStorePlist.self, from: data)
                    
        var dependencyURLs = Set<URL>()
        
        for dependency in altstorePlist.dependencies {
            let fileURL = try await self.download(dependency, for: appBundle)
            dependencyURLs.insert(fileURL)
        }
        
        return dependencyURLs
    }
    
    private func download(_ dependency: Dependency, for appBundle: ALTApplication) async throws -> URL {
        do {
            let (fileURL, _) = try await self.session.download(from: dependency.downloadURL)
            defer { try? FileManager.default.removeItem(at: fileURL) }
            
            let path = dependency.path ?? dependency.preferredFilename
            let destinationURL = appBundle.fileURL.appendingPathComponent(path)
            
            let directoryURL = destinationURL.deletingLastPathComponent()
            if !FileManager.default.fileExists(atPath: directoryURL.path) {
                try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            }
            
            try FileManager.default.copyItem(at: fileURL, to: destinationURL, shouldReplace: true)
            return destinationURL
        } catch let error as NSError {
            let localizedFailure = String(format: NSLocalizedString("The dependency '%@' could not be downloaded.", comment: ""), dependency.preferredFilename)
            throw error.withLocalizedFailure(localizedFailure)
        }
    }
}


extension DownloadAppOperation {
    struct AltStorePlist: Decodable {
        private enum CodingKeys: String, CodingKey {
            case dependencies = "ALTDependencies"
        }

        var dependencies: [Dependency]
    }
    
    struct Dependency: Decodable {
        var downloadURL: URL
        var path: String?
        
        var preferredFilename: String {
            let preferredFilename = self.path.map { ($0 as NSString).lastPathComponent } ?? self.downloadURL.lastPathComponent
            return preferredFilename
        }
        
        init(from decoder: Decoder) throws {
            enum CodingKeys: String, CodingKey {
                case downloadURL
                case path
            }
            
            let container = try decoder.container(keyedBy: CodingKeys.self)
            
            let urlString = try container.decode(String.self, forKey: .downloadURL)
            let path = try container.decodeIfPresent(String.self, forKey: .path)
            
            guard let downloadURL = URL(string: urlString) else {
                throw DecodingError.dataCorruptedError(forKey: .downloadURL, in: container, debugDescription: "downloadURL is not a valid URL.")
            }
            
            self.downloadURL = downloadURL
            self.path = path
        }
    }
}

private final class DownloadProgressDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let progress: Progress
    weak var task: URLSessionDownloadTask?
    var cacheURL: URL?
    var resumeDataURL: URL?
    private var startTime = CFAbsoluteTimeGetCurrent()
    private var startBytes: Int64 = -1
    private var lastLoggedPercent: Int = -1
    private var lastLogTime: CFAbsoluteTime = 0
    private var continuation: ((Result<URL, Error>) -> Void)?
    private var hasResumed = false
    private let lock = NSLock()
    // Watchdog anti-trava: sem bytes novos por 45s = cancela e o retry
    // do downloadFile tenta de novo (manual e auto). Antes, rede parada
    // no meio deixava "Baixando X%" pra sempre (timeout era 1h).
    private var lastActivityTime = CFAbsoluteTimeGetCurrent()
    private var lastTotalBytes: Int64 = -1
    private var watchdog: DispatchSourceTimer?
    
    init(progress: Progress, completion: @escaping (Result<URL, Error>) -> Void) {
        self.progress = progress
        self.continuation = completion
        super.init()
        self.startWatchdog()
    }

    private func startWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let done = self.hasResumed
            let idle = CFAbsoluteTimeGetCurrent() - self.lastActivityTime
            self.lock.unlock()
            guard !done, idle > 45 else { return }
            debugLog("[JuniorIPAS] Download sem progresso ha \(Int(idle))s; cancelando para tentar de novo.")
            // Cancela PRODUZINDO resume: o cancel() puro descartava o
            // progresso e a proxima tentativa re-baixava do zero.
            if let task = self.task {
                task.cancel(byProducingResumeData: { [weak self] data in
                    if let data, let resumeDataURL = self?.resumeDataURL {
                        try? data.write(to: resumeDataURL, options: .atomic)
                    }
                    self?.finish(with: .failure(OperationError.noConnection(reason: "Download travou sem progresso. Tentando de novo...")))
                })
            } else {
                self.finish(with: .failure(OperationError.noConnection(reason: "Download travou sem progresso. Tentando de novo...")))
            }
        }
        timer.resume()
        self.watchdog = timer
    }
    
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten != self.lastTotalBytes {
            self.lastTotalBytes = totalBytesWritten
            self.lock.lock()
            self.lastActivityTime = CFAbsoluteTimeGetCurrent()
            self.lock.unlock()
        }
        if totalBytesExpectedToWrite > 0 {
            let fraction = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
            self.progress.completedUnitCount = Int64(fraction * 75.0)
            let percent = Int(fraction * 100.0)
            let now = CFAbsoluteTimeGetCurrent()
            if percent != self.lastLoggedPercent && (now - self.lastLogTime >= 0.3 || percent == 100) {
                self.lastLoggedPercent = percent
                self.lastLogTime = now
                if self.startBytes < 0 { self.startBytes = totalBytesWritten; self.startTime = now }
                let elapsed = max(0.1, now - self.startTime)
                let speed = Double(totalBytesWritten - self.startBytes) / elapsed
                let remaining = speed > 0 ? Double(totalBytesExpectedToWrite - totalBytesWritten) / speed : 0
                debugLog("[JuniorIPAS] Baixando \(percent)% (\(ByteCountFormatter.string(fromByteCount: totalBytesWritten, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: totalBytesExpectedToWrite, countStyle: .file))) a \(ByteCountFormatter.string(fromByteCount: Int64(speed), countStyle: .file))/s, faltam ~\(Int(remaining))s")
            }
        } else {
            let mbWritten = Double(totalBytesWritten) / (1024.0 * 1024.0)
            let estimatedFraction = min(0.95, mbWritten / 100.0)
            self.progress.completedUnitCount = Int64(estimatedFraction * 75.0)
            let percent = Int(estimatedFraction * 100.0)
            let now = CFAbsoluteTimeGetCurrent()
            if percent != self.lastLoggedPercent && (now - self.lastLogTime >= 0.3 || percent == 100) {
                self.lastLoggedPercent = percent
                self.lastLogTime = now
                debugLog("[DownloadAppOperation] Download transfer: \(percent)% (\(ByteCountFormatter.string(fromByteCount: totalBytesWritten, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: totalBytesExpectedToWrite, countStyle: .file)))")
            }
        }
    }
    
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        defer { session.finishTasksAndInvalidate() }
        if let resp = downloadTask.response as? HTTPURLResponse {
            debugLog("[DownloadAppOperation] downloadFile: completed with status \(resp.statusCode) at \(location.path)")
            if resp.statusCode >= 400 {
                // Apaga o resume: ele aponta pro redirect assinado expirado
                // e repetiria o mesmo HTTP (618/403) em toda tentativa.
                if let resumeDataURL { try? FileManager.default.removeItem(at: resumeDataURL) }
                let reason = resp.statusCode == 404 ? "IPA não encontrado no servidor (404). A source pode estar desatualizada." : "Servidor recusou o download (HTTP \(resp.statusCode)). Tente de novo em instantes."
                finish(with: .failure(OperationError.invalidResponse(reason: reason)))
                return
            }
        }
        let tempDestination = self.cacheURL ?? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".tmp")
        if FileManager.default.fileExists(atPath: tempDestination.path) { try? FileManager.default.removeItem(at: tempDestination) }
        if let resumeDataURL { try? FileManager.default.removeItem(at: resumeDataURL) }
        do {
            try FileManager.default.moveItem(at: location, to: tempDestination)
            finish(with: .success(tempDestination))
        } catch {
            finish(with: .failure(error))
        }
    }
    
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = error {
            let statusCode = (task.response as? HTTPURLResponse)?.statusCode ?? 0
            if statusCode >= 400 {
                if let resumeDataURL { try? FileManager.default.removeItem(at: resumeDataURL) }
            } else if let resumeData = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data, let resumeDataURL {
                try? resumeData.write(to: resumeDataURL, options: .atomic)
                debugLog("[JuniorIPAS] Download interrompido; progresso salvo para retomar.")
            }
            session.invalidateAndCancel()
            finish(with: .failure(error))
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        NotificationCenter.default.post(name: Notification.Name("JuniorIPASBackgroundDownloadFinished"), object: nil)
    }
    
    private func finish(with result: Result<URL, Error>) {
        lock.lock()
        defer { lock.unlock() }
        guard !hasResumed else { return }
        hasResumed = true
        watchdog?.cancel()
        watchdog = nil
        continuation?(result)
        continuation = nil
    }
}
