//
//  AppManager.swift
//  AltStore
//
//  Created by Riley Testut on 5/29/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

import Foundation
import CoreData
@preconcurrency import UIKit
import SideSign
import UserNotifications
import MobileCoreServices
import Intents
import Combine
import UniformTypeIdentifiers

extension AppManager
{
    static let didFetchSourceNotification = Notification.Name("io.sidestore.AppManager.didFetchSource")
    // Junior IPAS: auto-update comecou/terminou (UI mostra progresso).
    static let autoUpdateDidChangeNotification = Notification.Name("com.junioripas.AppManager.autoUpdateDidChange")
    static let didAddSourceNotification = Notification.Name("io.sidestore.AppManager.didAddSource")
    static let didRemoveSourceNotification = Notification.Name("io.sidestore.AppManager.didRemoveSource")
    static let willInstallAppFromNewSourceNotification = Notification.Name("io.sidestore.AppManager.willInstallAppFromNewSource")
    
    static let expirationWarningNotificationID = "sidestore-expiration-warning"
    static let enableJITResultNotificationID = "sidestore-enable-jit"
}

final class AppManager: ObservableObject, @unchecked Sendable
{
    static let shared = AppManager()

    lazy var pipelineRunner: PipelineRunner = {
        PipelineRunner(
            progress: self, 
            context: self, 
            logger: self, 
            defaultEntitlements: OperationEntitlements.defaultAdditionalEntitlements
        )
    }()

    @Published
    private(set) var updateSourcesResult: Result<Void, Error>? // nil == loading
    
    @Published private var installationProgress = [String: Progress]()
    @Published private var refreshProgress = [String: Progress]()
    private var cancellables: Set<AnyCancellable> = []
    
    private let progressLock = NSLock()
    
    private init() {
        /// Every time refreshProgress is changed, update all InstalledApps in memory
        /// so that app.isRefreshing == refreshProgress.keys.contains(app.bundleID)
        ///
        self.$refreshProgress
            .receive(on: RunLoop.main)
            .map(\.keys)
            .flatMap { (bundleIDs) in
                DatabaseManager.shared.viewContext.registeredObjects.publisher
                    .compactMap { $0 as? InstalledApp }
                    .map { ($0, bundleIDs.contains($0.bundleIdentifier)) }
            }
            .sink { (installedApp, isRefreshing) in
                if installedApp.isRefreshing != isRefreshing {
                    installedApp.isRefreshing = isRefreshing
                }
            }
            .store(in: &self.cancellables)
    }

    func reconcileInstalledApps() async {
        guard !self.isActivelyManagingAnyApp else {
            debugLog("[AppManager] Skipping reconcileInstalledApps: operations in progress")
            return
        }

        let dbBackgroundContext = DatabaseManager.shared.persistentContainer.newBackgroundContext()

        do {
            let (activeBundleIDs, activeSignatures, altStoreApp) = try await dbBackgroundContext.perform {
                let installedApps = InstalledApp.all(in: dbBackgroundContext)
                var altStore: InstalledApp?

                #if !targetEnvironment(simulator)
                let legacyApps = Set(UserDefaults.standard.legacySideloadedApps ?? [])

                for app in installedApps {
                    if app.bundleIdentifier == StoreApp.altstoreAppID {
                        altStore = app
                        continue
                    }

                    guard app.isActive, !self.isActivelyManagingApp(withBundleID: app.bundleIdentifier) else { continue }

                    let isDeclared = UTType(app.installedAppUTI)?.isDeclared ?? false
                    guard !isDeclared, !legacyApps.contains(app.bundleIdentifier) else { continue }

                    CacheResignedMetadataOperation.clearCustomizations(for: app)
                    dbBackgroundContext.delete(app)
                    if var patched = UserDefaults.standard.patchedApps {
                        patched.removeAll { $0 == app.bundleIdentifier }
                        UserDefaults.standard.patchedApps = patched
                    }
                }

                if dbBackgroundContext.hasChanges {
                    try dbBackgroundContext.save()
                }
                #else
                altStore = installedApps.first { $0.bundleIdentifier == StoreApp.altstoreAppID }
                #endif

                let active = installedApps.filter { !$0.isDeleted }
                let ids = Set(active.flatMap { [$0.bundleIdentifier, $0.resignedBundleIdentifier] })
                let sigs = Set(active.compactMap(\.appBundleFingerprint))

                return (ids, sigs, altStore)
            }

            await scheduleExpirationWarning(for: altStoreApp, in: dbBackgroundContext)

            CacheAppOperation.pruneUnusedCaches(activeSignatures: activeSignatures, activeBundleIDs: activeBundleIDs) { [weak self] in
                self?.isActivelyManagingApp(withBundleID: $0) ?? false
            }
            // Junior IPAS: nao guardar IPA/cache apos uso (18 GB acumulados).
            CacheManager.shared.purgeDisposableCaches(activeSignatures: activeSignatures, activeBundleIDs: activeBundleIDs, isActivelyManaging: { [weak self] in
                self?.isActivelyManagingApp(withBundleID: $0) ?? false
            }, shouldProceed: { [weak self] in
                // Instalacao pode ter comecado durante o reconcile: nao
                // apagar temporario em uso (erro 260 arquivo nao encontrado).
                !(self?.isActivelyManagingAnyApp ?? true)
            })
        } catch {
            debugLog("[AppManager] Error reconciling installed apps: \(error)")
        }
    }

    private func scheduleExpirationWarning(for altStoreApp: InstalledApp?, in context: NSManagedObjectContext) async {
        #if !targetEnvironment(simulator)
        guard let altStoreApp else { return }
        do {
            let opContext = StandaloneOperationContext(steps: .scheduleExpirationWarningNotification, dbBackgroundContext: context)
            let op = try ScheduleExpirationWarningNotificationOperation(installedApp: altStoreApp, context: opContext)
            try await op.execute()
        } catch {
            debugLog("[AppManager] Failed to schedule expiration notification: \(error)")
        }
        #endif
    }
    


    func appsToDeactivate(for installedApp: InstalledApp) -> [InstalledApp]? {
        guard !UserDefaults.standard.isAppLimitDisabled,
              let activeAppsLimit = UserDefaults.standard.activeAppsLimit
        else { return nil }

        let activeApps = InstalledApp.fetchActiveApps(in: DatabaseManager.shared.viewContext)
            .filter { $0.resignedBundleIdentifier != installedApp.resignedBundleIdentifier }
            .filter { ($0.team?.type ?? .unknown) == .free }
            .sorted { ($0.name, $0.refreshedDate) < ($1.name, $1.refreshedDate) }

        let activeAppsCount = activeApps.map(\.requiredActiveSlots).reduce(0, +)
        let availableActiveApps = max(activeAppsLimit - activeAppsCount, 0)

        guard installedApp.requiredActiveSlots > availableActiveApps else { return nil }
        return activeApps.filter { $0.bundleIdentifier != StoreApp.altstoreAppID }
    }
    
    // Junior IPAS: limpeza ao abrir e apos instalar/atualizar/renovar.
    // So roda sem operacao em andamento p/ nao apagar download em curso.
    func purgeDisposableCachesIfIdle() {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, !self.isActivelyManagingAnyApp else { return }
            let context = DatabaseManager.shared.persistentContainer.newBackgroundContext()
            context.perform {
                let apps = InstalledApp.all(in: context)
                CacheManager.shared.purgeDisposableCaches(
                    activeSignatures: Set(apps.compactMap(\.appBundleFingerprint)),
                    activeBundleIDs: Set(apps.flatMap { [$0.bundleIdentifier, $0.resignedBundleIdentifier] }),
                    isActivelyManaging: { [weak self] in self?.isActivelyManagingApp(withBundleID: $0) ?? false },
                    shouldProceed: { [weak self] in !(self?.isActivelyManagingAnyApp ?? true) }
                )
            }
        }
    }

    func clearAppCache(completion: @escaping (Result<Void, Error>) -> Void)
    {
        Task.detached {
            do {
                let dbBackgroundContext = DatabaseManager.shared.persistentContainer.newBackgroundContext()
                let context = StandaloneOperationContext(steps: .clearAppCache, dbBackgroundContext: dbBackgroundContext)
                try await ClearAppCacheOperation(context: context).execute()
                completion(.success(()))
            } catch {
                completion(.failure(error))
            }
        }
    }


    // Junior IPAS: buscar atualizacao PELO BUNDLE. App instalado/resignado
    // tem bundle com sufixo do time (com.nexusstrike.game.77CPSXB87F) e a
    // source usa o bundle base (com.nexusstrike.game). Se o vinculo
    // installedApp->storeApp se perder (instalou por URL/link, source
    // recriada), hasUpdate fica false para sempre e nada aparece no
    // Atualizar. Revincular pelo bundle base apos cada fetch e no auto.
    static func baseBundleIdentifier(_ identifier: String) -> String
    {
        let parts = identifier.split(separator: ".")
        guard parts.count > 2, let last = parts.last, last.count == 10,
              last.allSatisfy({ $0.isUppercase || $0.isNumber }) else { return identifier }
        return parts.dropLast().joined(separator: ".")
    }

    static func relinkInstalledAppsByBundle(in context: NSManagedObjectContext)
    {
        let installedApps = (try? context.fetch(InstalledApp.fetchRequest())) ?? []
        let storeApps = (try? context.fetch(StoreApp.fetchRequest())) ?? []
        guard !installedApps.isEmpty, !storeApps.isEmpty else { return }

        var storeAppByBaseBundle: [String: StoreApp] = [:]
        for storeApp in storeApps
        {
            let key = baseBundleIdentifier(storeApp.bundleIdentifier)
            if let existing = storeAppByBaseBundle[key]
            {
                // Prefere a source que tem versao suportada p/ mostrar update.
                if existing.latestSupportedVersion == nil, storeApp.latestSupportedVersion != nil
                {
                    storeAppByBaseBundle[key] = storeApp
                }
            }
            else
            {
                storeAppByBaseBundle[key] = storeApp
            }
        }

        for app in installedApps
        {
            let candidates = [baseBundleIdentifier(app.bundleIdentifier),
                              baseBundleIdentifier(app.resignedBundleIdentifier)]
            guard let match = candidates.compactMap({ storeAppByBaseBundle[$0] }).first else { continue }
            if app.storeApp?.objectID != match.objectID
            {
                debugLog("[JuniorIPAS][Bundle] Revinculando \(app.name): \(app.bundleIdentifier) / \(app.resignedBundleIdentifier) -> source \(match.bundleIdentifier)")
                app.storeApp = match
            }
        }
    }

    func fetchSource(sourceURL: URL, managedObjectContext: NSManagedObjectContext) async throws -> Source
    {
        try await withCheckedThrowingContinuation { continuation in
            do {
                try fetchSource(sourceURL: sourceURL, managedObjectContext: managedObjectContext) { result in
                    continuation.resume(with: result)
                }
            }catch {
                continuation.resume(throwing: error)
            }
        }
    }
    
    func fetchSources() async throws -> (Set<Source>, NSManagedObjectContext)
    {
        try await withCheckedThrowingContinuation { continuation in
            fetchSources { result in
                continuation.resume(with: result)
            }
        }
    }
    
    func add(@AsyncManaged _ source: Source,
             message: String? = NSLocalizedString("Make sure to only add sources that you trust.", comment: ""),
             presentingViewController: UIViewController) async throws
    {
        let (sourceName, sourceURL) = await $source.perform { ($0.name, $0.sourceURL) }
        
        let context = DatabaseManager.shared.persistentContainer.newBackgroundContext()
        async let fetchedSource = try await self.fetchSource(sourceURL: sourceURL, managedObjectContext: context) // Fetch source async while showing alert.

        let title = String(format: NSLocalizedString("Would you like to add the source “%@”?", comment: ""), sourceName)
        let action = await UIAlertAction(title: NSLocalizedString("Add Source", comment: ""), style: .default)
        try await presentingViewController.presentConfirmationAlert(title: title, message: message ?? "", primaryAction: action)

        // Wait for fetch to finish before saving context to make
        // sure there isn't already a source with this identifier.
        let sourceExists = try await fetchedSource.isAdded()
        
        // This is just a sanity check, so pass nil for existingSource to keep code simple.
        guard !sourceExists else { throw SourceError.duplicate(source, existingSource: nil) }
        
        try await context.performAsync {
            try context.save()
        }
        
        NotificationCenter.default.post(name: AppManager.didAddSourceNotification, object: source)
    }
    
    func remove(@AsyncManaged _ source: Source, presentingViewController: UIViewController) async throws
    {
        let (sourceName, sourceID) = await $source.perform { ($0.name, $0.identifier) }
        guard sourceID != Source.altStoreIdentifier else {
            throw OperationError.forbidden(failureReason: NSLocalizedString("The default Junior IPAS source cannot be removed.", comment: ""))
        }
        
        let title = String(format: NSLocalizedString("Are you sure you want to remove the source “%@”?", comment: ""), sourceName)
        let message = NSLocalizedString("Any apps you've installed from this source will remain, but they'll no longer receive any app updates.", comment: "")
        let action = await UIAlertAction(title: NSLocalizedString("Remove Source", comment: ""), style: .destructive)
        try await presentingViewController.presentConfirmationAlert(title: title, message: message, primaryAction: action)
        
        let context = DatabaseManager.shared.persistentContainer.newBackgroundContext()
        try await context.performAsync {
            let predicate = NSPredicate(format: "%K == %@", #keyPath(Source.identifier), sourceID)
            guard let source = Source.first(satisfying: predicate, in: context) else { return } // Doesn't exist == success.
            
            context.delete(source)
            try context.save()
        }
        
        NotificationCenter.default.post(name: AppManager.didRemoveSourceNotification, object: source)
    }
    
    @discardableResult
    func fetchSource(sourceURL: URL,
                     managedObjectContext: NSManagedObjectContext,
                     completionHandler: @escaping (Result<Source, Error>) -> Void) throws -> FetchSourceOperation
    {
        let context = StandaloneOperationContext(steps: [], dbBackgroundContext: managedObjectContext)
        let fetchSourceOperation = try FetchSourceOperation(sourceURL: sourceURL, context: context)
        Task.detached {
            do {
                let source = try await fetchSourceOperation.execute()
                completionHandler(.success(source))
            } catch {
                completionHandler(.failure(error))
            }
        }
        return fetchSourceOperation
    }
    
    func fetchSources(completionHandler: @escaping (Result<(Set<Source>, NSManagedObjectContext), FetchSourcesError>) -> Void)
    {
        Task.detached(priority: .utility) {
            let managedObjectContext = DatabaseManager.shared.persistentContainer.newBackgroundContext()
            
            var sourceData = [(objectID: NSManagedObjectID, sourceURL: URL)]()
            
            managedObjectContext.performAndWait {
                let sources = Source.all(in: managedObjectContext)
                sourceData = sources.map { ($0.objectID, $0.sourceURL) }
            }
            
            guard !sourceData.isEmpty else {
                completionHandler(.failure(.init(OperationError.noSources)))
                return
            }
            
            var taskResults = [(NSManagedObjectID, Result<NSManagedObjectID, Error>)]()
            
            await withTaskGroup(of: (NSManagedObjectID, Result<NSManagedObjectID, Error>).self) { taskGroup in
                for data in sourceData {
                    taskGroup.addTask {
                        do {
                            let context = StandaloneOperationContext(steps: [], dbBackgroundContext: managedObjectContext)
                            let fetchSourceOperation = try FetchSourceOperation(sourceURL: data.sourceURL, context: context)
                            let fetchedSource = try await fetchSourceOperation.execute()
                            return (data.objectID, .success(fetchedSource.objectID)) // objectID is thread-safe
                        } catch {
                            return (data.objectID, .failure(error))
                        }
                    }
                }
                for await result in taskGroup {
                    taskResults.append(result)
                }
            }
            
            
            await managedObjectContext.perform {
                var fetchedSources = Set<Source>()
                var errors = [Source: Error]()
                
                for (objectID, result) in taskResults {
                    let source = managedObjectContext.object(with: objectID) as! Source
                    switch result {
                    case .success(let fetchedObjectID):
                        fetchedSources.insert(managedObjectContext.object(with: fetchedObjectID) as! Source)
                    case .failure(let nsError as NSError):
                        let title = String(format: NSLocalizedString("Unable to Refresh “%@” Source", comment: ""), source.name)
                        let error = nsError.withLocalizedTitle(title)
                        errors[source] = error
                        source.error = error.sanitizedForSerialization()
                    }
                }
                
                // Revincula instalados as sources pelo bundle base antes de
                // salvar: update aparece direto no botao Atualizar.
                Self.relinkInstalledAppsByBundle(in: managedObjectContext)

                do {
                    if managedObjectContext.hasChanges {
                        try managedObjectContext.save()
                    }
                } catch {
                    debugLog("Failed to save managedObjectContext in fetchSources: \(error.localizedDescription)")
                }
                
                if !errors.isEmpty {
                    let sourcesSet = Set(sourceData.compactMap { managedObjectContext.object(with: $0.objectID) as? Source })
                    completionHandler(.failure(.init(sources: sourcesSet, errors: errors, context: managedObjectContext)))
                } else {
                    completionHandler(.success((fetchedSources, managedObjectContext)))
                }
                // Junior IPAS experimental: fontes novas = atualiza sozinho.
                self.autoUpdateAppsIfEnabled()
                NotificationCenter.default.post(name: AppManager.didFetchSourceNotification, object: self)
            }
        }
    }
    
    func syncAppIDs(completionHandler: @escaping (Result<Void, Error>) -> Void)
    {
        guard AuthManager.shared.isAuthenticated else {
            debugLog("[AppManager] syncAppIDs: User is unauthenticated. Skipping syncAppIDs.")
            completionHandler(.failure(OperationError.notAuthenticated))
            return
        }
        
        Task.detached(priority: .utility) {
            do {
                let managedObjectContext = self.getValidDbContext()
                let context = StandaloneOperationContext(steps: .syncAppIDs, dbBackgroundContext: managedObjectContext)
                try await AuthManager.shared.getAuthenticatedSession()
                
                let syncAppIDsOperation = try SyncAppIDsOperation(context: context)
                try await syncAppIDsOperation.execute()
                completionHandler(.success(()))
            } catch {
                completionHandler(.failure(error))
            }
        }
    }
    
    @discardableResult
    func updateKnownSources(completionHandler: @escaping (Result<([KnownSource], [KnownSource]), Error>) -> Void) -> UpdateKnownSourcesOperation
    {
        let updateKnownSourcesOperation = UpdateKnownSourcesOperation()
        Task.detached(priority: .utility) {
            do {
                let result = try await updateKnownSourcesOperation.execute()
                completionHandler(.success(result))
            } catch {
                completionHandler(.failure(error))
            }
        }
        return updateKnownSourcesOperation
    }
    
    func updateAllSources(completion: @escaping (Result<Void, Error>) -> Void)
    {
        self.updateSourcesResult = nil
        
        self.fetchSources() { (result) in
            do
            {
                // Check if the result is failure and rethrow
                if case .failure(let error) = result {
                    throw error  // Rethrow the error
                }
                
                do
                {
                    let (_, context) = try result.get()
                    try context.save()
                    
                    DispatchQueue.main.async {
                        self.updateSourcesResult = .success(())
                        completion(.success(()))
                    }
                }
                catch let error as AppManager.FetchSourcesError
                {
                    try error.managedObjectContext?.save()
                    throw error
                }
                catch let mergeError as MergeError
                {
                    guard let sourceID = mergeError.sourceID else { throw mergeError }
                    
                    let sanitizedError = (mergeError as NSError).sanitizedForSerialization()
                    DatabaseManager.shared.persistentContainer.performBackgroundTask { context in
                        do
                        {
                            guard let source = Source.first(satisfying: NSPredicate(format: "%K == %@", #keyPath(Source.identifier), sourceID), in: context) else { return }
                            
                            source.error = sanitizedError
                            try context.save()
                        }
                        catch
                        {
                            debugLog("Failed to assign error \(sanitizedError.localizedErrorCode) to source \(sourceID). \(error.localizedDescription)")
                        }
                    }
                    
                    throw mergeError
                }
            }
            catch var error as NSError
            {
                if error.localizedTitle == nil
                {
                    error = error.withLocalizedTitle(NSLocalizedString("Unable to Refresh Store", comment: ""))
                }
                
                DispatchQueue.main.async {
                    self.updateSourcesResult = .failure(error)
                    completion(.failure(error))
                }
            }
        }
    }

    @discardableResult
    func install(_ target: InstallTarget,
                 presentingViewController: UIViewController? = nil,
                 dbBackgroundContext: NSManagedObjectContext? = nil,
                 context: StandaloneOperationContext? = nil,
                 completionHandler: @escaping (Result<InstalledApp, Error>) -> Void) -> RefreshGroup
    {
        debugLog("[AppManager] install() called for target: \(target)")
        let pipelineHandler = self.makePipelineHandler(presentingViewController: presentingViewController)
        let dbContext = self.getValidDbContext(dbBackgroundContext ?? context?.dbBackgroundContext)

        let app = self.resolveApp(for: target)
        return self.pipelineRunner.performSingleOperation(
            .install(app),
            handler: pipelineHandler,
            dbContext: dbContext,
            completionHandler: { result in
                if case .success(let installedApp) = result,
                   UserDefaults.standard.isAutoLaunchAppAfterInstallEnabled,
                   installedApp.bundleIdentifier != StoreApp.altstoreAppID {
                    Task { @MainActor in
                        UIApplication.shared.open(installedApp.openAppURL)
                    }
                }
                self.purgeDisposableCachesIfIdle()
                completionHandler(result)
            }
        )
    }

    private func resolveApp(for target: InstallTarget) -> AppProtocol {
        switch target {
        case .app(let app):
            return app
        case .url(let url):
            if url.isFileURL,
               let packageType = PackageType(url: url),
               let (bundleID, appName) = try? Self.readAppMetadata(from: url, packageType: packageType) {
                return AnyApp(name: appName, bundleIdentifier: bundleID, url: url, storeApp: nil)
            }
            let name = url.deletingPathExtension().lastPathComponent
            return AnyApp(name: name, bundleIdentifier: name, url: url, storeApp: nil)
        }
    }

    private static func readAppMetadata(from url: URL, packageType: PackageType) throws -> (bundleIdentifier: String, name: String) {
        switch packageType {
        case .ipa:
            let reader = try Archive.Reader.open(at: url)
            try reader.goToFirstFile()
            var plistData: Data?
            repeat {
                let filename = try reader.currentFilename()
                let components = filename.components(separatedBy: "/")
                if components.count == 3 && components[0] == "Payload" && components[1].hasSuffix(".app") && components[2] == "Info.plist" {
                    plistData = try reader.readCurrentFile()
                    break
                }
            } while reader.goToNextFile()

            guard let data = plistData else {
                throw OperationError.invalidApp(reason: "Archive missing valid Payload/*.app/Info.plist")
            }
            let parser = try InfoPlistParser(data: data)
            guard let bundleIdentifier = parser.bundleIdentifier, !bundleIdentifier.isEmpty else {
                throw OperationError.invalidApp(reason: "Archive missing valid bundle identifier in Info.plist")
            }
            let appName = parser.displayName ?? parser.bundleName ?? url.deletingPathExtension().lastPathComponent
            return (bundleIdentifier, appName)

        case .app:
            let parser = try InfoPlistParser(bundleURL: url)
            guard let bundleIdentifier = parser.bundleIdentifier, !bundleIdentifier.isEmpty else {
                throw OperationError.invalidApp(reason: "Invalid Info.plist in app directory")
            }
            let appName = parser.displayName ?? parser.bundleName ?? url.lastPathComponent
            return (bundleIdentifier, appName)
        }
    }
    
    @discardableResult
    func update(_ installedApp: InstalledApp,
                to version: AppVersion? = nil,
                presentingViewController: UIViewController? = nil,
                autoApprovePrompts: Bool = false,
                completionHandler: @escaping (Result<InstalledApp, Error>) -> Void) -> Progress
    {
        debugLog("[AppManager] update() called for app: \(installedApp.bundleIdentifier)")
        guard let appVersion = version ?? installedApp.storeApp?.latestSupportedVersion else {
            completionHandler(.failure(OperationError.missingUpdate(appName: installedApp.name)))
            return Progress.discreteProgress(totalUnitCount: 1)
        }
        guard appVersion as AnyObject !== installedApp else {
            completionHandler(.failure(OperationError.invalidParameters("Make sure we never accidentally 'update' to already installed app.")))
            return Progress.discreteProgress(totalUnitCount: 1)
        }
        let pipelineHandler = self.makePipelineHandler(presentingViewController: presentingViewController, autoApprovePrompts: autoApprovePrompts)
        let dbContext = self.getValidDbContext()
        let group = self.pipelineRunner.performSingleOperation(
            .update(appVersion, customBundleIdentifier: installedApp.customBundleIdentifier), 
            handler: pipelineHandler, 
            dbContext: dbContext, 
            completionHandler: { [weak self] result in
                self?.purgeDisposableCachesIfIdle()
                completionHandler(result)
            }
        )
        return group.progress
    }
    
    @discardableResult
    func refresh(_ installedApps: [InstalledApp],
                 presentingViewController: UIViewController?,
                 dbContext: NSManagedObjectContext? = nil,
                 group: RefreshGroup? = nil) -> RefreshGroup
    {
        debugLog("[AppManager] refresh() called for apps: \(installedApps.map { $0.bundleIdentifier })")
        let pipelineHandler = self.makePipelineHandler(presentingViewController: presentingViewController)
        
        let actualGroup: RefreshGroup
        if let group = group {
            actualGroup = group
        } else {
            let context = self.getValidDbContext(dbContext)
            actualGroup = RefreshGroup(dbContext: context)
        }
        
        actualGroup.activeTask = Task.detached {
            do {
                try await self.pipelineRunner.perform(installedApps.map { .refresh($0) }, handler: pipelineHandler, group: actualGroup)
                self.purgeDisposableCachesIfIdle()
            } catch {
                self.purgeDisposableCachesIfIdle()
                actualGroup.error = error
                let results = Dictionary(uniqueKeysWithValues: installedApps.map { ($0.bundleIdentifier, Result<InstalledApp, Error>.failure(error)) })
                actualGroup.completionHandler?(results)
            }
        }
        
        return actualGroup
    }
    
    func activate(_ installedApp: InstalledApp, presentingViewController: UIViewController?, completionHandler: @escaping (Result<InstalledApp, Error>) -> Void)
    {
        debugLog("[AppManager] activate() called for app: \(installedApp.bundleIdentifier)")
        let pipelineHandler = self.makePipelineHandler(presentingViewController: presentingViewController)
        let dbContext = self.getValidDbContext()
        self.pipelineRunner.performSingleOperation(.activate(installedApp), handler: pipelineHandler, dbContext: dbContext, completionHandler: completionHandler)
    }
    
    func deactivate(_ installedApp: InstalledApp, presentingViewController: UIViewController?, completionHandler: @escaping (Result<InstalledApp, Error>) -> Void)
    {
        debugLog("[AppManager] deactivate() called for app: \(installedApp.bundleIdentifier)")
        let pipelineHandler = self.makePipelineHandler(presentingViewController: presentingViewController)
        let dbContext = self.getValidDbContext()
        self.pipelineRunner.performSingleOperation(.deactivate(installedApp), handler: pipelineHandler, dbContext: dbContext, completionHandler: completionHandler)
    }
    
    func deleteApp(_ installedApp: InstalledApp, presentingViewController: UIViewController?, completionHandler: @escaping (Result<InstalledApp, Error>) -> Void)
    {
        debugLog("[AppManager] deleteApp() called for app: \(installedApp.bundleIdentifier)")
        let pipelineHandler = self.makePipelineHandler(presentingViewController: presentingViewController)
        let dbContext = self.getValidDbContext()
        self.pipelineRunner.performSingleOperation(.deleteApp(installedApp), handler: pipelineHandler, dbContext: dbContext, completionHandler: completionHandler)
    }
    
    @discardableResult
    func reinstall(_ installedApp: InstalledApp,
                  presentingViewController: UIViewController?,
                  completionHandler: @escaping (Result<InstalledApp, Error>) -> Void) -> RefreshGroup
    {
        debugLog("[AppManager] reinstall() called for app: \(installedApp.bundleIdentifier)")
        let pipelineHandler = self.makePipelineHandler(presentingViewController: presentingViewController)
        let dbContext = self.getValidDbContext()
        return self.pipelineRunner.performSingleOperation(.reinstall(installedApp), handler: pipelineHandler, dbContext: dbContext, completionHandler: completionHandler)
    }
    
    @discardableResult
    func resign(_ installedApp: InstalledApp,
                alternateIconMode: AlternateIconMode = .preserve,
                presentingViewController: UIViewController?,
                completionHandler: @escaping (Result<InstalledApp, Error>) -> Void) -> RefreshGroup
    {
        debugLog("[AppManager] resign() called for app: \(installedApp.bundleIdentifier)")
        let pipelineHandler = self.makePipelineHandler(presentingViewController: presentingViewController)
        let dbContext = self.getValidDbContext()
        return self.pipelineRunner.performSingleOperation(.resign(installedApp, alternateIconMode: alternateIconMode), handler: pipelineHandler, dbContext: dbContext, completionHandler: completionHandler)
    }
    
    func backup(_ installedApp: InstalledApp, presentingViewController: UIViewController?, completionHandler: @escaping (Result<InstalledApp, Error>) -> Void)
    {
        debugLog("[AppManager] backup() called for app: \(installedApp.bundleIdentifier)")
        let pipelineHandler = self.makePipelineHandler(presentingViewController: presentingViewController)
        let dbContext = self.getValidDbContext()
        self.pipelineRunner.performSingleOperation(.backup(installedApp), handler: pipelineHandler, dbContext: dbContext, completionHandler: completionHandler)
    }
    
    func restore(_ installedApp: InstalledApp, presentingViewController: UIViewController?, completionHandler: @escaping (Result<InstalledApp, Error>) -> Void)
    {
        debugLog("[AppManager] restore() called for app: \(installedApp.bundleIdentifier)")
        let pipelineHandler = self.makePipelineHandler(presentingViewController: presentingViewController)
        let dbContext = self.getValidDbContext()
        self.pipelineRunner.performSingleOperation(.restore(installedApp), handler: pipelineHandler, dbContext: dbContext, completionHandler: completionHandler)
    }
    
    func removeApp(_ installedApp: InstalledApp, presentingViewController: UIViewController? = nil, completionHandler: @escaping (Result<Void, Error>) -> Void)
    {
        debugLog("[AppManager] removeApp() called for app: \(installedApp.bundleIdentifier)")
        let pipelineHandler = self.makePipelineHandler(presentingViewController: presentingViewController)
        let dbContext = self.getValidDbContext()
        self.pipelineRunner.performVoidOperation(.removeApp(installedApp), handler: pipelineHandler, dbContext: dbContext, completionHandler: completionHandler)
    }
    
    func removeDeactivatedApp(_ installedApp: InstalledApp, completionHandler: @escaping (Result<Void, Error>) -> Void)
    {
        self.removeApp(installedApp, completionHandler: completionHandler)
    }
    
    func enableJIT(for installedApp: InstalledApp, completionHandler: @escaping (Result<Void, Error>) -> Void)
    {
        Task.detached {
            debugLog("[AppManager] enableJIT() called for app: \(installedApp.bundleIdentifier)")
            let dbBackgroundContext = DatabaseManager.shared.persistentContainer.newBackgroundContext()
            let context = StandaloneOperationContext(steps: .enableJIT, dbBackgroundContext: dbBackgroundContext)
            do {
                let enableJITOperation = try EnableJITOperation(installedApp: installedApp, context: context)
                do {
                    _ = try await enableJITOperation.execute()
                    completionHandler(.success(()))
                } catch {
                    var appName: String = ""
                    installedApp.managedObjectContext?.performAndWait {
                        appName = installedApp.name
                    }
                    if appName.isEmpty { appName = installedApp.name }
                    let localizedTitle = String(format: NSLocalizedString("Failed to Enable JIT for %@", comment: ""), appName)
                    let mappedError = (error as NSError).withLocalizedTitle(localizedTitle)
                    self.log(error, operation: .enableJIT, app: installedApp)
                    completionHandler(.failure(mappedError))
                }
            } catch {
                completionHandler(.failure(error))
            }
        }
    }

    // MARK: - Junior IPAS: atualizacao automatica (experimental)
    private static var isAutoUpdating = false
    private static let autoUpdateLock = NSLock()
    // Ultimo estado do auto-update, para a UI nao dizer "atualizando"
    // quando na verdade esta em cooldown/erro/ja rodando.
    private static var _autoUpdateStatusText: String?
    static var autoUpdateStatusText: String? {
        get { autoUpdateLock.withLock { _autoUpdateStatusText } }
        set { autoUpdateLock.withLock { _autoUpdateStatusText = newValue } }
    }
    // Apps com auto-update em andamento: botao mostra Preparando/Baixando na hora.
    private static var _autoUpdatingBundleIDs: Set<String> = []
    static func isAutoUpdatingApp(bundleIdentifier: String) -> Bool {
        autoUpdateLock.withLock { _autoUpdatingBundleIDs.contains(bundleIdentifier) }
    }
    private static func setAutoUpdatingApp(bundleIdentifier: String, active: Bool) {
        autoUpdateLock.withLock {
            if active { _autoUpdatingBundleIDs.insert(bundleIdentifier) } else { _autoUpdatingBundleIDs.remove(bundleIdentifier) }
        }
    }

    // Retries agendados por versao (erro transitorio): teto p/ nao loopar.
    private static var _autoUpdateScheduledRetries: [String: Int] = [:]
    private static func nextScheduledRetryCount(for key: String) -> Int {
        autoUpdateLock.withLock {
            let count = (_autoUpdateScheduledRetries[key] ?? 0) + 1
            _autoUpdateScheduledRetries[key] = count
            return count
        }
    }
    private static func clearScheduledRetries(for key: String) {
        autoUpdateLock.withLock { _autoUpdateScheduledRetries[key] = nil }
    }

    // Erro que costuma sumir sozinho (tunel/Wi-Fi subindo na abertura,
    // colisao com outra operacao, rede): nao grava cooldown de falha.
    private static func isTransientAutoUpdateError(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut, .cannotConnectToHost, .networkConnectionLost,
                 .notConnectedToInternet, .dnsLookupFailed, .cannotFindHost:
                return true
            default:
                return false
            }
        }
        guard let opError = error as? OperationError else { return false }
        switch opError {
        case .noConnection, .noDevice, .noVPN, .notReachable,
             .minimuxerNotStarted, .unknownUDID, .timedOut, .invalidResponse:
            return true
        default:
            return false
        }
    }

    // Espera o minimuxer/tunel ficar pronto antes de tentar: na abertura
    // o auto disparava antes do LocalDevVPN subir, falhava rapido e
    // entrava em cooldown, enquanto o manual (segundos depois) funcionava.
    // Nao altera login nem VPN: so consulta/restart ja existentes.
    private static func waitForAutoUpdateTunnel(timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if case .success = await isMinimuxerReady() { return true }
            if Date() >= deadline { return false }
            _ = await AppBootManager.shared.restartMinimuxerIfNeeded()
            if case .success = await isMinimuxerReady() { return true }
            if Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: 5_000_000_000)
        }
    }

    private static func isSelfApp(_ bundleIdentifier: String) -> Bool {
        let base = baseBundleIdentifier(bundleIdentifier)
        return base == StoreApp.altstoreAppID || base == "com.junioripas.app"
    }

    func autoUpdateAppsIfEnabled(presentingViewController: UIViewController? = nil, announceStatus: Bool = false)
    {
        let enabled = UserDefaults.standard.isAutoUpdateExperimentalEnabled
        debugLog("[JuniorIPAS][Auto] Check chamado: switch=\(enabled), jaRodando=\(Self.isAutoUpdating)")
        guard enabled else { return }
        Self.autoUpdateLock.lock()
        if Self.isAutoUpdating {
            Self.autoUpdateLock.unlock()
            if announceStatus, let presenter = presentingViewController {
                Task { @MainActor in
                    ToastView(text: "Auto-update já está rodando", detailText: Self.autoUpdateStatusText ?? "Progresso no botão UPDATE.").show(in: presenter)
                }
            }
            return
        }
        Self.isAutoUpdating = true
        Self.autoUpdateLock.unlock()

        // MainActor + viewContext: mesmos objetos do botao UPDATE manual,
        // sem acessar CoreData fora da fila do contexto.
        Task { @MainActor in
            defer {
                Self.autoUpdateLock.lock()
                Self.isAutoUpdating = false
                Self.autoUpdateLock.unlock()
            }
            let context = DatabaseManager.shared.viewContext
            // CAUSA RAIZ (build 21): hasUpdate e propriedade computada, mas o
            // predicate de supportedUpdatesFetchRequest consulta a coluna
            // gravada no CoreData (default NO, nunca escrita) -> fetch sempre
            // vazio, auto nunca comecava, enquanto o botao (computado) acendia.
            // Buscar todos e filtrar pelo hasUpdate computado, igual a UI.
            Self.relinkInstalledAppsByBundle(in: context)
            if context.hasChanges { try? context.save() }
            let allApps = (try? context.fetch(InstalledApp.fetchRequest())) ?? []
            let updates = allApps.filter { $0.hasUpdate }
            debugLog("[JuniorIPAS] Auto-update check: \(allApps.count) apps, \(updates.count) com atualizacao (hasUpdate computado).")
            let failureDates = UserDefaults.standard.autoUpdateFailureDates
            var pending: [(app: InstalledApp, key: String)] = []
            var cooldownRemaining: TimeInterval = 0
            for app in updates
            {
                guard let latest = app.storeApp?.latestSupportedVersion, latest.isSupported else { continue }
                let key = "\(app.bundleIdentifier)-\(latest.version)-\(latest.buildVersion ?? "")"
                // Proprio Junior IPAS entra tambem (pedido Gilson: os dois),
                // mas uma vez por versao: marca tentada antes de instalar
                // (o app e substituido/reinicia no meio) p/ nunca loopar.
                let isSelf = Self.isSelfApp(app.bundleIdentifier)
                if isSelf && UserDefaults.standard.autoUpdateAttemptedVersions.contains(key) {
                    debugLog("[JuniorIPAS][Auto] Junior IPAS \(key) ja tentado; nao repete.")
                    continue
                }
                // Falha nao bloqueia p/ sempre: cooldown curto de 60s e
                // retenta no proximo fetch/abertura/pull-to-refresh.
                if let failedAt = failureDates[key] {
                    let remaining = 60 - Date().timeIntervalSince(failedAt)
                    // Abrir My Apps/pull (announceStatus) ignora o cooldown:
                    // o usuario esta presente e o tunel pode ja ter subido;
                    // antes o auto so dizia "tenta de novo em Xs" e o manual
                    // funcionava na hora (print 17/12).
                    if remaining > 0 && !announceStatus {
                        debugLog("[JuniorIPAS][Auto] \(app.name): cooldown de \(Int(remaining))s apos falha anterior.")
                        cooldownRemaining = max(cooldownRemaining, remaining); continue
                    }
                }
                if let stale = self.installationProgress(for: app) {
                    // Progresso cancelado/concluido nao bloqueia o auto.
                    if stale.isCancelled || stale.fractionCompleted >= 1.0 {
                        self.clearInstallationProgress(bundleIdentifier: app.bundleIdentifier)
                    } else {
                        cooldownRemaining = max(cooldownRemaining, 1)
                        continue
                    }
                }
                pending.append((app, key))
            }
            // Junior IPAS por ultimo: instalar por cima reinicia o app,
            // entao os outros terminam antes.
            pending.sort { a, b in
                let aSelf = Self.isSelfApp(a.app.bundleIdentifier)
                let bSelf = Self.isSelfApp(b.app.bundleIdentifier)
                return !aSelf && bSelf
            }
            debugLog("[JuniorIPAS][Auto] Decisao: \(pending.count) pendente(s), cooldown=\(Int(cooldownRemaining))s.")
            if pending.isEmpty {
                if cooldownRemaining > 0 {
                    Self.autoUpdateStatusText = "Auto-update tenta de novo em \(Int(cooldownRemaining.rounded()))s (falhou antes ou já está instalando)."
                } else {
                    Self.autoUpdateStatusText = nil
                }
                if announceStatus, cooldownRemaining > 0, let presenter = presentingViewController ?? Self.topViewController() {
                    ToastView(text: "Auto-update em espera", detailText: Self.autoUpdateStatusText).show(in: presenter)
                }
                if cooldownRemaining > 0 {
                    let presenter = presentingViewController
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: UInt64((cooldownRemaining + 5) * 1_000_000_000))
                        self.autoUpdateAppsIfEnabled(presentingViewController: presenter)
                    }
                }
                return
            }
            if !(await Self.waitForAutoUpdateTunnel(timeout: 45)) {
                Self.autoUpdateStatusText = "Aguardando Wi-Fi/LocalDevVPN para atualizar sozinho…"
                debugLog("[JuniorIPAS][Auto] Tunel nao pronto em 45s; retry agendado, sem gravar falha.")
                let presenter = presentingViewController
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 30_000_000_000)
                    self.autoUpdateAppsIfEnabled(presentingViewController: presenter)
                }
                return
            }
            for item in pending
            {
                guard UserDefaults.standard.isAutoUpdateExperimentalEnabled else { break }
                // Presenter real: prompt de autenticacao nao falha em silencio.
                let presenter = presentingViewController ?? Self.topViewController()
                if let presenter
                {
                    let toast = ToastView(text: "Atualizando \(item.app.name) sozinho…", detailText: "Progresso no botão UPDATE. Não feche o Junior IPAS.")
                    toast.preferredDuration = 12
                    toast.show(in: presenter)
                }
                if Self.isSelfApp(item.app.bundleIdentifier) {
                    var attempted = UserDefaults.standard.autoUpdateAttemptedVersions
                    if !attempted.contains(item.key) { attempted.append(item.key) }
                    UserDefaults.standard.autoUpdateAttemptedVersions = Array(attempted.suffix(50))
                    if let presenter = presentingViewController ?? Self.topViewController() {
                        let toast = ToastView(text: "Junior IPAS se atualizando sozinho…", detailText: "Ele vai reiniciar ao terminar. Reabra o app depois.")
                        toast.preferredDuration = 12
                        toast.show(in: presenter)
                    }
                }
                Self.autoUpdateStatusText = "Preparando \(item.app.name)…"
                Self.setAutoUpdatingApp(bundleIdentifier: item.app.bundleIdentifier, active: true)
                NotificationCenter.default.post(name: AppManager.autoUpdateDidChangeNotification, object: self)
                debugLog("[JuniorIPAS] Auto-update: \(item.app.name) (\(item.key))")
                var result: Result<InstalledApp, Error> = .failure(OperationError.cancelled)
                var attempt = 0
                while true {
                attempt += 1
                let presenter = presentingViewController ?? Self.topViewController()
                result = await withCheckedContinuation { continuation in
                    let resumeGuard = AutoUpdateResumeGuard()
                    let progress = self.update(item.app, presentingViewController: presenter, autoApprovePrompts: true) { result in
                        if resumeGuard.tryResume() { continuation.resume(returning: result) }
                    }
                    // Watchdog anti-trava rapido: avisa com 45s sem progresso;
                    // cancela com 90s se nunca comecou (fracao ~0) ou 240s
                    // travado no meio, devolvendo erro visivel p/ retry.
                    // Download lento com progresso avancando nao e cancelado.
                    let appName = item.app.name
                    Task.detached {
                        var lastFraction = -1.0
                        var stalledSeconds = 0
                        var warned = false
                        while !resumeGuard.isResumed
                        {
                            try? await Task.sleep(nanoseconds: 10_000_000_000)
                            if resumeGuard.isResumed { return }
                            let fraction = progress.fractionCompleted
                            if fraction != lastFraction
                            {
                                lastFraction = fraction
                                stalledSeconds = 0
                                continue
                            }
                            stalledSeconds += 10
                            if stalledSeconds >= 45 && !warned
                            {
                                warned = true
                                await MainActor.run {
                                    if let top = AppManager.topViewController()
                                    {
                                        ToastView(text: "Auto-update demorando: \(appName)", detailText: "Sem progresso há 45s. Se travar, erro aparece aqui e tenta de novo.").show(in: top)
                                    }
                                }
                            }
                            // NUNCA cancelar por falta de fracao: download de
                            // 250MB + resign/send podem ficar minutos sem a
                            // fracao mudar e o watchdog matava o auto (manual
                            // nao tem watchdog e funciona). So avisa.
                            _ = fraction
                        }
                    }
                }
                if case .success = result { break }
                if case .failure(let attemptError) = result,
                   attempt < 3,
                   Self.isTransientAutoUpdateError(attemptError),
                   UserDefaults.standard.isAutoUpdateExperimentalEnabled {
                    debugLog("[JuniorIPAS][Auto] Tentativa \(attempt) falhou (transitorio): \(attemptError). Retentando em 15s.")
                    Self.autoUpdateStatusText = "Auto-update tentando de novo: \(item.app.name)…"
                    NotificationCenter.default.post(name: AppManager.autoUpdateDidChangeNotification, object: self)
                    try? await Task.sleep(nanoseconds: 15_000_000_000)
                    _ = await Self.waitForAutoUpdateTunnel(timeout: 30)
                    continue
                }
                break
                }
                Self.setAutoUpdatingApp(bundleIdentifier: item.app.bundleIdentifier, active: false)
                NotificationCenter.default.post(name: AppManager.autoUpdateDidChangeNotification, object: self)
                switch result
                {
                case .success:
                    var failures = UserDefaults.standard.autoUpdateFailureDates
                    failures[item.key] = nil
                    UserDefaults.standard.autoUpdateFailureDates = failures
                    if !Self.isSelfApp(item.app.bundleIdentifier) {
                        UserDefaults.standard.autoUpdateAttemptedVersions = UserDefaults.standard.autoUpdateAttemptedVersions.filter { $0 != item.key }
                    }
                    Self.clearScheduledRetries(for: item.key)
                    Self.autoUpdateStatusText = nil
                    debugLog("[JuniorIPAS][Auto] OK: \(item.app.name) atualizado sozinho.")
                    Self.postAutoUpdateNotification(title: "\(item.app.name) atualizado sozinho", body: "Atualização instalada pelo Junior IPAS.")
                    if let presenter = presentingViewController ?? Self.topViewController()
                    {
                        ToastView(text: "\(item.app.name) atualizado sozinho", detailText: nil).show(in: presenter)
                    }
                case .failure(let error):
                    if Self.isTransientAutoUpdateError(error) {
                        // Transitorio/colisao: sem cooldown de falha; retry
                        // agendado com teto (manual nao fica bloqueado).
                        let retryCount = Self.nextScheduledRetryCount(for: item.key)
                        Self.autoUpdateStatusText = "Auto-update aguardando conexão: \(item.app.name)"
                        debugLog("[JuniorIPAS][Auto] Falha transitoria \(item.app.name): \(error). Retry agendado #\(retryCount).")
                        if retryCount <= 5 {
                            let presenter = presentingViewController
                            Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 45_000_000_000)
                                self.autoUpdateAppsIfEnabled(presentingViewController: presenter)
                            }
                        }
                        continue
                    }
                    var failures = UserDefaults.standard.autoUpdateFailureDates
                    failures[item.key] = Date()
                    UserDefaults.standard.autoUpdateFailureDates = failures
                    Self.autoUpdateStatusText = "Auto-update falhou: \(error.localizedDescription)"
                    debugLog("[JuniorIPAS][Auto] FALHOU \(item.app.name): \(error)")
                    Self.postAutoUpdateNotification(title: "Auto-update falhou: \(item.app.name)", body: error.localizedDescription)
                    if let presenter = presentingViewController ?? Self.topViewController()
                    {
                        ToastView(text: "Auto-update falhou: \(item.app.name)", detailText: "Tenta de novo em 1 min ou toque em UPDATE. Toque aqui p/ ver o log. \(error.localizedDescription)", opensLog: true).show(in: presenter)
                    }
                }
            }
        }
    }


    // MARK: - Junior IPAS: renovar sempre
    private static var isAutoRenewWaiting = false

    func autoRenewAppsIfEnabled(presentingViewController: UIViewController? = nil, announceStatus: Bool = false)
    {
        guard UserDefaults.standard.isAutoRenewAlwaysEnabled else { return }
        Self.autoUpdateLock.lock()
        if Self.isAutoUpdating {
            // Nao colide com auto-update/manual automatizado: espera e
            // retenta (uma espera por vez), sequencial pelo mesmo lock.
            if Self.isAutoRenewWaiting { Self.autoUpdateLock.unlock(); return }
            Self.isAutoRenewWaiting = true
            Self.autoUpdateLock.unlock()
            let presenter = presentingViewController
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                Self.autoUpdateLock.lock(); Self.isAutoRenewWaiting = false; Self.autoUpdateLock.unlock()
                self.autoRenewAppsIfEnabled(presentingViewController: presenter, announceStatus: announceStatus)
            }
            return
        }
        Self.isAutoUpdating = true
        Self.autoUpdateLock.unlock()

        Task { @MainActor in
            defer {
                Self.autoUpdateLock.lock(); Self.isAutoUpdating = false; Self.autoUpdateLock.unlock()
            }
            let context = DatabaseManager.shared.viewContext
            let limit = Date().addingTimeInterval(6 * 24 * 60 * 60)
            let failureDates = UserDefaults.standard.autoRenewFailureDates
            // fetchAppsForRefreshingAll: ativos, Junior IPAS por ultimo.
            let apps = InstalledApp.fetchAppsForRefreshingAll(in: context).filter { app in
                guard app.expirationDate <= limit else { return false }
                if !announceStatus, let failedAt = failureDates[app.bundleIdentifier],
                   Date().timeIntervalSince(failedAt) < 60 * 60 { return false }
                return true
            }
            debugLog("[JuniorIPAS][Renovar] \(apps.count) app(s) vencendo em 6 dias ou menos.")
            guard !apps.isEmpty else {
                if announceStatus, let presenter = presentingViewController ?? Self.topViewController() {
                    ToastView(text: "Renovar sempre ligado", detailText: "Nenhum app vencendo em 6 dias ou menos.").show(in: presenter)
                }
                return
            }
            if !(await Self.waitForAutoUpdateTunnel(timeout: 45)) {
                if let presenter = presentingViewController ?? Self.topViewController() {
                    ToastView(text: "Renovar sempre aguardando conexão", detailText: "Liga Wi-Fi + LocalDevVPN que renovo sozinho.").show(in: presenter)
                }
                let presenter = presentingViewController
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 60_000_000_000)
                    self.autoRenewAppsIfEnabled(presentingViewController: presenter)
                }
                return
            }
            for app in apps
            {
                guard UserDefaults.standard.isAutoRenewAlwaysEnabled else { break }
                if let presenter = presentingViewController ?? Self.topViewController() {
                    let toast = ToastView(text: "Renovando \(app.name)…", detailText: "Progresso no app. Volta para +7 dias.")
                    toast.preferredDuration = 12
                    toast.show(in: presenter)
                }
                NotificationCenter.default.post(name: AppManager.autoUpdateDidChangeNotification, object: self)
                let presenter = presentingViewController ?? Self.topViewController()
                let result: Result<InstalledApp, Error> = await withCheckedContinuation { continuation in
                    let resumeGuard = AutoUpdateResumeGuard()
                    let group = self.refresh([app], presentingViewController: presenter)
                    group.completionHandler = { results in
                        if resumeGuard.tryResume() {
                            continuation.resume(returning: results[app.bundleIdentifier] ?? .failure(OperationError.cancelled))
                        }
                    }
                }
                NotificationCenter.default.post(name: AppManager.autoUpdateDidChangeNotification, object: self)
                switch result
                {
                case .success:
                    var failures = UserDefaults.standard.autoRenewFailureDates
                    failures[app.bundleIdentifier] = nil
                    UserDefaults.standard.autoRenewFailureDates = failures
                    debugLog("[JuniorIPAS][Renovar] OK: \(app.name) renovado.")
                    if let presenter = presentingViewController ?? Self.topViewController() {
                        ToastView(text: "\(app.name) renovado", detailText: "Assinatura renovada por +7 dias.").show(in: presenter)
                    }
                case .failure(let error):
                    var failures = UserDefaults.standard.autoRenewFailureDates
                    failures[app.bundleIdentifier] = Date()
                    UserDefaults.standard.autoRenewFailureDates = failures
                    debugLog("[JuniorIPAS][Renovar] FALHOU \(app.name): \(error)")
                    if let presenter = presentingViewController ?? Self.topViewController() {
                        ToastView(text: "Falha ao renovar \(app.name)", detailText: "\(error.localizedDescription) Tenta de novo em 1h ou toque nos dias.", opensLog: true).show(in: presenter)
                    }
                }
            }
        }
    }

    private static func postAutoUpdateNotification(title: String, body: String)
    {
        #if !os(tvOS)
        guard UIApplication.shared.applicationState != .active else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: "junioripas-autoupdate-\(UUID().uuidString)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
        #endif
    }

    fileprivate final class AutoUpdateResumeGuard: @unchecked Sendable
    {
        private let lock = NSLock()
        private var resumed = false
        var isResumed: Bool { self.lock.withLock { self.resumed } }
        func tryResume() -> Bool
        {
            self.lock.withLock {
                if self.resumed { return false }
                self.resumed = true
                return true
            }
        }
    }

    @MainActor
    fileprivate static func topViewController() -> UIViewController?
    {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap { $0.windows }.first { $0.isKeyWindow } ?? scenes.first?.windows.first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        if let tabBarController = top as? UITabBarController { top = tabBarController.selectedViewController }
        if let navigationController = top as? UINavigationController { top = navigationController.visibleViewController }
        while let presented = top?.presentedViewController { top = presented }
        return top
    }

    @discardableResult
    func backgroundRefresh(_ installedApps: [InstalledApp],
                           presentsNotifications: Bool = false,
                           completionHandler: @escaping (Result<[String: Result<InstalledApp, Error>], Error>) -> Void) throws -> BackgroundRefreshAppsOperation
    {
        let dbBackgroundContext = DatabaseManager.shared.persistentContainer.newBackgroundContext()
        let context = StandaloneOperationContext(steps: .backgroundRefreshApps, dbBackgroundContext: dbBackgroundContext)
        let backgroundRefreshAppsOperation = try BackgroundRefreshAppsOperation(installedApps: installedApps, context: context)
        Task.detached {
            do {
                backgroundRefreshAppsOperation.presentsFinishedNotification = presentsNotifications
                
                let result = try await backgroundRefreshAppsOperation.execute()
                completionHandler(.success(result))
            } catch {
                completionHandler(.failure(error))
            }
        }
        return backgroundRefreshAppsOperation
    }
}

enum PackageType: String, CaseIterable, Sendable {
    case ipa
    case app

    init?(url: URL) {
        self.init(rawValue: url.pathExtension.lowercased())
    }
}

extension AppManager {
    enum InstallTarget: @unchecked Sendable, CustomStringConvertible {
        case url(URL)
        case app(AppProtocol)

        var description: String {
            switch self {
            case .url(let url): return "url(\(url.lastPathComponent))"
            case .app(let app): return "app(\(app.bundleIdentifier))"
            }
        }
    }
}
typealias InstallTarget = AppManager.InstallTarget

// MARK: - PipelineRunner Protocol Conformances
extension AppManager: PipelineProgress, PipelineExecutionContext, PipelineErrorLogger {
    
    private func makePipelineHandler(presentingViewController: UIViewController?, autoApprovePrompts: Bool = false) -> PipelineExecutionHandler {
        return PipelineHandler(
            isResignActive: presentingViewController is ResignAltStoreViewController,
            autoApprovePrompts: autoApprovePrompts,
            presenterProvider: { [weak presentingViewController] in
                // Topo da hierarquia: apresentar de um VC que ja apresenta
                // outro falha em silencio e trava o pipeline p/ sempre.
                var top = presentingViewController
                while let presented = top?.presentedViewController { top = presented }
                return top
            }
        )
    }

    private func getValidDbContext(_ context: NSManagedObjectContext? = nil) -> NSManagedObjectContext {
        context ?? DatabaseManager.shared.persistentContainer.newBackgroundContext()
    }


    

    func installationProgress(for app: AppProtocol) -> Progress?
    {
        return self.progressLock.withLock {
            self.installationProgress[app.bundleIdentifier]
        }
    }
    
    func clearInstallationProgress(bundleIdentifier: String)
    {
        self.progressLock.withLock {
            self.installationProgress[bundleIdentifier] = nil
        }
    }

    func refreshProgress(for app: AppProtocol) -> Progress?
    {
        return self.progressLock.withLock {
            let bundleID = app.bundleIdentifier
            
            guard let progress = self.refreshProgress[bundleID] ?? self.installationProgress[bundleID] else {
                return nil
            }
            
            guard !progress.isCancelled else {
                self.refreshProgress[bundleID] = nil
                self.installationProgress[bundleID] = nil
                return nil
            }
            
            return progress
        }
    }
    
    func isActivelyManagingApp(withBundleID bundleID: String) -> Bool
    {
        let isActivelyManaging = self.installationProgress.keys.contains(bundleID) || self.refreshProgress.keys.contains(bundleID)
        return isActivelyManaging
    }
    
    var isActivelyManagingAnyApp: Bool
    {
        return self.progressLock.withLock {
            !self.installationProgress.isEmpty || !self.refreshProgress.isEmpty
        }
    }
    
    func progress(for operation: AppOperation) -> Progress?
    {
        // Access outside critical section to avoid deadlock due to `bundleIdentifier` potentially calling performAndWait() on main thread.
        let bundleID = operation.bundleIdentifier
        
        return self.progressLock.withLock {
            switch operation
            {
            case .install, .update, .reinstall: 
                return self.installationProgress[bundleID]
            case .refresh, .activate, .deactivate, .deleteApp, .backup, .restore, .resign, .removeApp, .removeDeactivatedApp: 
                return self.refreshProgress[bundleID]
            }
        }
    }
    
    func set(_ progress: Progress?, for operation: AppOperation)
    {
        // Access outside critical section to avoid deadlock due to `bundleIdentifier` potentially calling performAndWait() on main thread.
        let bundleID = operation.bundleIdentifier
        let operationName = String(describing: operation.loggedErrorOperation)

        self.progressLock.withLock {
            switch operation
            {
            case .install, .update, .reinstall: 
                self.installationProgress[bundleID] = progress
            case .refresh, .activate, .deactivate, .deleteApp, .backup, .restore, .resign, .removeApp, .removeDeactivatedApp: 
                self.refreshProgress[bundleID] = progress
            }
            debugLog("[AppManager] setProgress: \(progress.map { "\($0)" } ?? "nil") for operation: .\(operationName), totalUnitCount: \(progress?.totalUnitCount ?? 0)")
        }
    }
    
    func getMappedError(for operation: AppOperation, error: Error) -> Error {
        var appName: String!
        if let app = operation.app as? (NSManagedObject & AppProtocol) {
            if let context = app.managedObjectContext {
                context.performAndWait {
                    appName = app.name
                }
            } else {
                appName = NSLocalizedString("Unknown App", comment: "")
            }
        } else {
            appName = operation.app.name
        }

        let localizedTitle: String
        switch operation
        {
            case .install:    localizedTitle = String(format: NSLocalizedString("Failed to Install %@",        comment: ""), appName)
            case .reinstall:  localizedTitle = String(format: NSLocalizedString("Failed to Reinstall %@",      comment: ""), appName)
            case .refresh:    localizedTitle = String(format: NSLocalizedString("Failed to Refresh %@",        comment: ""), appName)
            case .update:     localizedTitle = String(format: NSLocalizedString("Failed to Update %@",         comment: ""), appName)
            case .activate:   localizedTitle = String(format: NSLocalizedString("Failed to Activate %@",       comment: ""), appName)
            case .deactivate: localizedTitle = String(format: NSLocalizedString("Failed to Deactivate %@",     comment: ""), appName)
            case .deleteApp:  localizedTitle = String(format: NSLocalizedString("Failed to Deactivate %@",     comment: ""), appName)
            case .backup:     localizedTitle = String(format: NSLocalizedString("Failed to Backup %@",         comment: ""), appName)
            case .restore:    localizedTitle = String(format: NSLocalizedString("Failed to Restore %@ Backup", comment: ""), appName)
            case .resign:     localizedTitle = String(format: NSLocalizedString("Failed to Resign %@",         comment: ""), appName)
            case .removeApp, .removeDeactivatedApp: localizedTitle = String(format: NSLocalizedString("Failed to Remove %@", comment: ""), appName)
        }
        
        let nsError = error as NSError
        let mappedError = nsError.withLocalizedTitle(localizedTitle)
        return mappedError
    }
    
    func log(_ error: Error, operation: LoggedError.Operation, app: AppProtocol)
    {
        switch error
        {
            case is CancellationError: return // Don't log CancellationErrors
            case let nsError as NSError where nsError.domain == CancellationError()._domain: return
            default: break
        }

        // Sanitize NSError on same thread before performing background task.
        let sanitizedError = (error as NSError).sanitizedForSerialization()

        DatabaseManager.shared.persistentContainer.performBackgroundTask { context in
            var app = app
            if let managedApp = app as? NSManagedObject, let tempApp = context.object(with: managedApp.objectID) as? AppProtocol
            {
                app = tempApp
            }

            do
            {
                let loggedError = LoggedError(error: sanitizedError, app: app, operation: operation, context: context)
                debugLog("""
                [AppManager] log() error: \(sanitizedError)
                  • app            : \(app.bundleIdentifier)
                  • operation      : \(operation)
                  • loggedErrorID  : \(loggedError.objectID)
                """)
                if context.hasChanges {
                    try context.save()
                }
            }
            catch let saveError
            {
                debugLog("[Junior IPAS] Failed to log error \(sanitizedError.domain) code \(sanitizedError.code) for \(app.bundleIdentifier): \(saveError)")
            }
        }
    }

}


