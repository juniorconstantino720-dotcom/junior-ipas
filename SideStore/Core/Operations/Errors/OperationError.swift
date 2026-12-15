//
//  OperationError.swift
//  SideStore
//
//  Created by Magesh K on 3/9/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation

public enum OperationError: LocalizedError, CustomNSError, Sendable, Equatable {
    case noInstalledApps
    case noSources
    case notAuthenticated
    case timedOut
    case unableToConnectSideJIT
    case unableToRespondSideJITDevice
    case unknownResult

    case cacheClearError(errors: [String])
    case certificateExpired(appName: String)
    case certificateRevoked(appName: String)
    case customCertificateExpired(appName: String, activeTeam: String)
    case customCertificateRevoked(appName: String, activeTeam: String)
    case forbidden(failureReason: String, file: String = #fileID, line: UInt = #line)
    case invalidApp(reason: String)
    case invalidPairingFile(reason: String)
    case invalidParameters(String)
    case invalidResponse(reason: String)
    case invalidVPN(reason: String)
    case minimuxerNotStarted(reason: String)
    case missingAppBundle(reason: String)
    case missingAppGroup(name: String)
    case missingInfoPlist(reason: String)
    case missingProvisioningProfile(reason: String)
    case missingUpdate(appName: String)
    case noConnection(reason: String)
    case noDevice(reason: String)
    case noVPN(reason: String)
    case notReachable(reason: String)
    case openAppFailed(name: String)
    case pairingNotComplete(reason: String)
    case pledgeInactive(appName: String)
    case SideJITIssue(error: String)
    case unknownUDID(reason: String)

    public static var cancelled: CancellationError { CancellationError() }

    public var rawDescription: String {
        switch self {
        case .noInstalledApps:
            return "There are no active sideloaded apps to refresh."
        case .noSources:
            return "Não há fontes no Junior IPAS."
        case .notAuthenticated:
            return "Você não está conectado com seu Apple ID."
        case .timedOut:
            return "A operação demorou demais e foi cancelada."
        case .unableToConnectSideJIT:
            return "Unable to connect to SideJITServer. Please check that you are on the same Wi-Fi of and your Firewall has been set correctly on your server."
        case .unableToRespondSideJITDevice:
            return "SideJITServer is unable to connect to your iDevice. Please make sure you have paired your iDevice by running 'SideJITServer -y', or try refreshing SideJITServer from Settings."
        case .unknownResult:
            return "The operation returned an unknown result."

        case .cacheClearError(let errors):
            return "An error occurred while clearing the cache: \(errors.joined(separator: "\n"))"
        case .certificateExpired(let appName):
            return "The signing certificate used to install “\(appName)” has expired. Please re-sign or reinstall the app."
        case .certificateRevoked(let appName):
            return "The signing certificate used to install “\(appName)” was revoked on the Apple Developer portal. Please re-sign or reinstall the app."
        case .customCertificateExpired(_, let activeTeam):
            return "Your active custom/third-party signing certificate (Team: \(activeTeam)) has expired.\n\nIf you did not intend to use a custom certificate, please reset it in Settings -> Advanced -> Certificates."
        case .customCertificateRevoked(_, let activeTeam):
            return "Your active custom/third-party signing certificate (Team: \(activeTeam)) was revoked on the Developer Portal.\n\nIf you did not intend to use a custom certificate, please reset it in Settings -> Advanced -> Certificates."
        case .forbidden(let reason, _, _):
            return reason
        case .invalidApp(let reason):
            return "The app is in an invalid format: \(reason)"
        case .invalidPairingFile(let reason):
            return "O arquivo de pareamento atual é inválido. Motivo: \(reason)\n\nImporte um arquivo de pareamento válido em Configurações avançadas. Se continuar, gere um novo pareamento."
        case .invalidParameters(let msg):
            return "Invalid parameters: \n\(msg)"
        case .invalidResponse(let reason):
            return "Invalid server response: \(reason)"
        case .invalidVPN(let reason):
            return "Erro de conexão VPN:\n\(reason)\n\nDeixe o Wi-Fi ligado e o LocalDevVPN conectado, depois toque em Testar e reconectar em Configuração de conexão."
        case .minimuxerNotStarted(let reason):
            return "A conexão com o aparelho ainda não iniciou: \(reason)\n\nConfira o pareamento, o Wi-Fi e o LocalDevVPN, e use Testar e reconectar em Configuração de conexão."
        case .missingAppBundle(let reason):
            return "The app bundle could not be found: \(reason)"
        case .missingAppGroup(let name):
            return "Não foi possível acessar o grupo compartilhado “\(name)” do Junior IPAS."
        case .missingInfoPlist(let reason):
            return "The app's Info.plist could not be found: \(reason)"
        case .missingProvisioningProfile(let reason):
            return "A provisioning profile for the app could not be found: \(reason)"
        case .missingUpdate(let appName):
            return "No supported update could be found for “\(appName)”."
        case .noConnection(let reason):
            return "Erro de rede:\n\(reason)\n\nConecte no Wi-Fi (dados móveis sozinhos não bastam) e tente de novo."
        case .noDevice(let reason):
            return "O Junior IPAS não conseguiu falar com o aparelho:\n\(reason)\n\nConfira Wi-Fi + LocalDevVPN e toque em Testar e reconectar em Configurações → Configuração de conexão."
        case .noVPN(let reason):
            return "Erro de conexão VPN:\n\(reason)\n\nDeixe o Wi-Fi ligado e o LocalDevVPN conectado, depois toque em Testar e reconectar em Configuração de conexão."
        case .notReachable(let reason):
            return reason.isEmpty ? "Aparelho inacessível no IP/endereço configurado. Confira Wi-Fi + LocalDevVPN e use Testar e reconectar." : reason
        case .openAppFailed(let name):
            return "O Junior IPAS não teve permissão para abrir \(name)."
        case .pairingNotComplete(let reason):
            return "Pareamento necessário: \(reason)\n\nSem um arquivo de pareamento válido, o Junior IPAS não conecta no aparelho. Importe um pareamento válido em Configurações avançadas."
        case .pledgeInactive(let appName):
            return "Your pledge is no longer active. Please renew it to continue using \(appName) normally."
        case .SideJITIssue(let error):
            return "An error occurred while using SideJIT: \(error)"
        case .unknownUDID(let reason):
            return "O Junior IPAS não conseguiu identificar o aparelho (UDID): \(reason)\n\nConfira Wi-Fi + LocalDevVPN, use Testar e reconectar e, se continuar, importe um novo arquivo de pareamento."
        }
    }

    public var errorDescription: String? {
        return self.failureReason
    }

    public var failureReason: String? {
        return NSLocalizedString(self.rawDescription, comment: "")
    }

    public var recoverySuggestion: String? {
        switch self {
        case .invalidPairingFile:
            return NSLocalizedString("Importe um arquivo de pareamento válido.", comment: "")
        case .invalidVPN, .noVPN:
            return NSLocalizedString("Deixe o Wi-Fi ligado e o LocalDevVPN conectado.", comment: "")
        case .noConnection:
            return NSLocalizedString("Conecte em uma rede Wi-Fi.", comment: "")
        default:
            return nil
        }
    }
}
