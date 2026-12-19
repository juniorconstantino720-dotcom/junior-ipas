//
//  DeveloperPortalProxy.swift
//  SideStore
//
//  Created by Magesh K on 2026-06-29.
//  Copyright © 2026 SideStore. All rights reserved.
//

@preconcurrency import UIKit
import SideSign

public class DeveloperPortalProxy {
    public static let shared: DeveloperPortalProxy = DeveloperPortalProxyWithAuth()
    
    public static var currentDeviceType: ALTDeviceType {
        #if os(tvOS)
        return .tv
        #elseif os(visionOS)
        return .vision
        #elseif os(watchOS)
        return .watch
        #else
        return UIDevice.current.userInterfaceIdiom == .pad ? .ipad : .iphone
        #endif
    }
    
    fileprivate init() {}
    
    private func getSession() async throws -> ALTAppleAPISession {
        try await AuthManager.shared.getAuthenticatedSession()
    }

    private func getTeam(_ team: ALTTeam? = nil) async throws -> ALTTeam {
        if let team { return team }
        return try await AuthManager.shared.getAuthenticatedTeam()
    }
    

    // Junior IPAS: on an expired Apple session, refresh it silently with the
    // stored credentials and retry the portal call once (session/team are
    // re-fetched inside the closure, so the retry uses the new token).
    fileprivate func performWithSessionRefresh<T>(_ work: () async throws -> T) async throws -> T {
        do {
            return try await work()
        } catch {
            guard AuthManager.isSessionExpired(error) else {
                throw error
            }
            debugLog("[DeveloperPortalProxy] Session expired; refreshing silently and retrying once.")
            try await AuthManager.shared.refreshSessionSilently()
            return try await work()
        }
    }

    public func fetchTeams(for account: ALTAccount) async throws -> [ALTTeam] {
        return try await self.performWithSessionRefresh {
            let session = try await self.getSession()
            return try await ALTAppleAPI.shared.fetchTeams(for: account, session: session)
        }
    }
    
    public func fetchCertificates(team: ALTTeam? = nil) async throws -> [ALTX509Certificate] {
        return try await self.performWithSessionRefresh {
            let session = try await self.getSession()
            let team = try await self.getTeam(team)
            return try await ALTAppleAPI.shared.fetchCertificates(for: team, session: session)
        }
    }
    
    @discardableResult
    public func createCertificate(machineName: String, type: CertificateType = .development, team: ALTTeam? = nil) async throws -> ALTCertificate {
        return try await self.performWithSessionRefresh {
            let session = try await self.getSession()
            let team = try await self.getTeam(team)
            return try await ALTAppleAPI.shared.addCertificate(machineName: machineName, type: type, to: team, session: session)
        }
    }
    
    @discardableResult
    public func revokeCertificate(_ certificate: ALTX509Certificate, team: ALTTeam? = nil) async throws -> Bool {
        return try await self.performWithSessionRefresh {
            let session = try await self.getSession()
            let team = try await self.getTeam(team)
            return try await ALTAppleAPI.shared.revokeCertificate(certificate, for: team, session: session)
        }
    }
    
    public func fetchDevices(for team: ALTTeam? = nil, types: ALTDeviceType = .all) async throws -> [ALTDevice] {
        return try await self.performWithSessionRefresh {
            let session = try await self.getSession()
            let team = try await self.getTeam(team)
            return try await ALTAppleAPI.shared.fetchDevices(for: team, types: types, session: session)
        }
    }
    
    @discardableResult
    public func registerDevice(name: String, identifier: String, type: ALTDeviceType = DeveloperPortalProxy.currentDeviceType, team: ALTTeam? = nil) async throws -> ALTDevice {
        return try await self.performWithSessionRefresh {
            let session = try await self.getSession()
            let team = try await self.getTeam(team)
            return try await ALTAppleAPI.shared.registerDevice(name: name, identifier: identifier, type: type, team: team, session: session)
        }
    }

    @discardableResult
    public func updateDevice(_ device: ALTDevice, team: ALTTeam? = nil) async throws -> ALTDevice {
        return try await self.performWithSessionRefresh {
            let session = try await self.getSession()
            let team = try await self.getTeam(team)
            return try await ALTAppleAPI.shared.updateDevice(device, team: team, session: session)
        }
    }

    @discardableResult
    public func disableDevice(_ device: ALTDevice, team: ALTTeam? = nil) async throws -> ALTDevice {
        return try await self.performWithSessionRefresh {
            let session = try await self.getSession()
            let team = try await self.getTeam(team)
            return try await ALTAppleAPI.shared.disableDevice(device, team: team, session: session)
        }
    }

    @discardableResult
    public func deleteDevice(_ device: ALTDevice, team: ALTTeam? = nil) async throws -> Bool {
        return try await self.performWithSessionRefresh {
            let session = try await self.getSession()
            let team = try await self.getTeam(team)
            return try await ALTAppleAPI.shared.deleteDevice(device, team: team, session: session)
        }
    }

    public func fetchAppIDs(team: ALTTeam? = nil) async throws -> [ALTAppID] {
        return try await self.performWithSessionRefresh {
            let session = try await self.getSession()
            let team = try await self.getTeam(team)
            return try await ALTAppleAPI.shared.fetchAppIDs(for: team, session: session)
        }
    }

    public func fetchAppIDs(for team: ALTTeam) async throws -> [ALTAppID] {
        try await self.fetchAppIDs(team: team)
    }

    @discardableResult
    public func addAppID(name: String, bundleIdentifier: String, team: ALTTeam? = nil) async throws -> ALTAppID {
        return try await self.performWithSessionRefresh {
            let session = try await self.getSession()
            let team = try await self.getTeam(team)
            return try await ALTAppleAPI.shared.addAppID(withName: name, bundleIdentifier: bundleIdentifier, team: team, session: session)
        }
    }

    @discardableResult
    public func updateAppID(_ appID: ALTAppID, team: ALTTeam? = nil) async throws -> ALTAppID {
        return try await self.performWithSessionRefresh {
            let session = try await self.getSession()
            let team = try await self.getTeam(team)
            return try await ALTAppleAPI.shared.updateAppID(appID, team: team, session: session)
        }
    }

    @discardableResult
    public func deleteAppID(_ appID: ALTAppID, team: ALTTeam? = nil) async throws -> Bool {
        return try await self.performWithSessionRefresh {
            let session = try await self.getSession()
            let team = try await self.getTeam(team)
            return try await ALTAppleAPI.shared.deleteAppID(appID, for: team, session: session)
        }
    }

    @discardableResult
    public func deleteAppID(_ appID: ALTAppID, for team: ALTTeam) async throws -> Bool {
        try await self.deleteAppID(appID, team: team)
    }

    public func fetchAppGroups(team: ALTTeam? = nil) async throws -> [ALTAppGroup] {
        return try await self.performWithSessionRefresh {
            let session = try await self.getSession()
            let team = try await self.getTeam(team)
            return try await ALTAppleAPI.shared.fetchAppGroups(for: team, session: session)
        }
    }

    public func fetchAppGroups(for team: ALTTeam) async throws -> [ALTAppGroup] {
        try await self.fetchAppGroups(team: team)
    }

    @discardableResult
    public func addAppGroup(name: String, groupIdentifier: String, team: ALTTeam? = nil) async throws -> ALTAppGroup {
        return try await self.performWithSessionRefresh {
            let session = try await self.getSession()
            let team = try await self.getTeam(team)
            return try await ALTAppleAPI.shared.addAppGroup(name: name, groupIdentifier: groupIdentifier, team: team, session: session)
        }
    }

    @discardableResult
    public func updateAppGroup(_ group: ALTAppGroup, team: ALTTeam? = nil) async throws -> ALTAppGroup {
        return try await self.performWithSessionRefresh {
            let session = try await self.getSession()
            let team = try await self.getTeam(team)
            return try await ALTAppleAPI.shared.updateAppGroup(group, team: team, session: session)
        }
    }

    @discardableResult
    public func assignAppID(_ appID: ALTAppID, to groups: [ALTAppGroup], team: ALTTeam? = nil) async throws -> ALTAppID {
        return try await self.performWithSessionRefresh {
            let session = try await self.getSession()
            let team = try await self.getTeam(team)
            return try await ALTAppleAPI.shared.assign(appID, to: groups, team: team, session: session)
        }
    }

    @discardableResult
    public func assign(_ appID: ALTAppID, to groups: [ALTAppGroup], team: ALTTeam? = nil) async throws -> ALTAppID {
        try await self.assignAppID(appID, to: groups, team: team)
    }

    @discardableResult
    public func deleteAppGroup(_ group: ALTAppGroup, team: ALTTeam? = nil) async throws -> Bool {
        return try await self.performWithSessionRefresh {
            let session = try await self.getSession()
            let team = try await self.getTeam(team)
            return try await ALTAppleAPI.shared.deleteAppGroup(group, team: team, session: session)
        }
    }

    public func listProvisioningProfiles(includeTeamProfiles: Bool = true, team: ALTTeam? = nil) async throws -> [ALTListedProvisioningProfile] {
        return try await self.performWithSessionRefresh {
            let session = try await self.getSession()
            let team = try await self.getTeam(team)
            return try await ALTAppleAPI.shared.listProvisioningProfiles(includeTeamProfiles: includeTeamProfiles, for: team, session: session)
        }
    }

    public func downloadProvisioningProfile(for appID: ALTAppID, isTeamProfile: Bool = true, deviceType: ALTDeviceType = DeveloperPortalProxy.currentDeviceType, team: ALTTeam? = nil) async throws -> ALTProvisioningProfile {
        return try await self.performWithSessionRefresh {
            let session = try await self.getSession()
            let team = try await self.getTeam(team)
            return try await ALTAppleAPI.shared.downloadProvisioningProfile(for: appID, isTeamProfile: isTeamProfile, deviceType: deviceType, team: team, session: session)
        }
    }

    public func downloadProvisioningProfile(for appID: ALTAppID, isTeamProfile: Bool = true, type: ALTProfileType, team: ALTTeam? = nil) async throws -> ALTProvisioningProfile {
        return try await self.performWithSessionRefresh {
            let session = try await self.getSession()
            let team = try await self.getTeam(team)
            return try await ALTAppleAPI.shared.downloadProvisioningProfile(for: appID, isTeamProfile: isTeamProfile, type: type, team: team, session: session)
        }
    }

    public func downloadProvisioningProfile(profileID: String, team: ALTTeam? = nil) async throws -> ALTProvisioningProfile {
        return try await self.performWithSessionRefresh {
            let session = try await self.getSession()
            let team = try await self.getTeam(team)
            return try await ALTAppleAPI.shared.downloadProvisioningProfile(profileID: profileID, team: team, session: session)
        }
    }

    public func createProvisioningProfile(name: String, appID: ALTAppID, certificateIDs: [String], deviceIDs: [String], team: ALTTeam? = nil) async throws -> ALTProvisioningProfile {
        return try await self.performWithSessionRefresh {
            let session = try await self.getSession()
            let team = try await self.getTeam(team)
            #if os(tvOS)
            let subPlatform: String? = "tvOS"
            #else
            let subPlatform: String? = nil
            #endif
            return try await ALTAppleAPI.shared.createProvisioningProfile(name: name, appID: appID, certificateIDs: certificateIDs, deviceIDs: deviceIDs, subPlatform: subPlatform, team: team, session: session)
        }
    }

    public func createProvisioningProfile(name: String, appID: ALTAppID, certificateIDs: [String], deviceIDs: [String] = [], type: ALTProfileType, team: ALTTeam? = nil) async throws -> ALTProvisioningProfile {
        return try await self.performWithSessionRefresh {
            let session = try await self.getSession()
            let team = try await self.getTeam(team)
            return try await ALTAppleAPI.shared.createProvisioningProfile(name: name, appID: appID, certificateIDs: certificateIDs, deviceIDs: deviceIDs, type: type, team: team, session: session)
        }
    }

    public func updateProvisioningProfile(profileID: String, name: String, appIDId: String, certificateIDs: [String], deviceIDs: [String], team: ALTTeam? = nil) async throws -> ALTProvisioningProfile {
        return try await self.performWithSessionRefresh {
            let session = try await self.getSession()
            let team = try await self.getTeam(team)
            #if os(tvOS)
            let subPlatform: String? = "tvOS"
            #else
            let subPlatform: String? = nil
            #endif
            return try await ALTAppleAPI.shared.updateProvisioningProfile(profileID: profileID, name: name, appIDId: appIDId, certificateIDs: certificateIDs, deviceIDs: deviceIDs, subPlatform: subPlatform, team: team, session: session)
        }
    }

    public func updateProvisioningProfile(profileID: String, name: String, appIDId: String, certificateIDs: [String], deviceIDs: [String] = [], type: ALTProfileType, team: ALTTeam? = nil) async throws -> ALTProvisioningProfile {
        return try await self.performWithSessionRefresh {
            let session = try await self.getSession()
            let team = try await self.getTeam(team)
            return try await ALTAppleAPI.shared.updateProvisioningProfile(profileID: profileID, name: name, appIDId: appIDId, certificateIDs: certificateIDs, deviceIDs: deviceIDs, type: type, team: team, session: session)
        }
    }

    @discardableResult
    public func deleteProvisioningProfile(profileID: String, team: ALTTeam? = nil) async throws -> Bool {
        return try await self.performWithSessionRefresh {
            let session = try await self.getSession()
            let team = try await self.getTeam(team)
            return try await ALTAppleAPI.shared.deleteProvisioningProfile(profileID: profileID, team: team, session: session)
        }
    }
}

class DeveloperPortalProxyWithAuth: DeveloperPortalProxy {
    fileprivate override init() {
        super.init()
    }

    func fetchAccount(session: ALTAppleAPISession) async throws -> ALTAccount {
        return try await self.performWithSessionRefresh {
            try await ALTAppleAPI.shared.fetchAccount(session: session)
        }
    }

    func signIn(appleID: String, 
                password: String, 
                anisetteData: ALTAnisetteData, 
                xcodeVersion: String, 
                machinePassword: String? = nil,
                accountRepairHandler: DeveloperPortal.AccountRepairHandler = DeveloperPortal.defaultAccountRepairHandler,
                verificationHandler: DeveloperPortal.VerificationHandler?) async throws -> (ALTAccount, ALTAppleAPISession) 
    {
        let authSession = try await ALTAppleAPI.shared.authenticate(
            appleID: appleID,
            password: password,
            anisetteData: anisetteData,
            xcodeVersion: xcodeVersion,
            machinePassword: machinePassword,
            accountRepairHandler: accountRepairHandler,
            verificationHandler: verificationHandler
        )
        return (authSession.account, authSession.session)
    }
}
