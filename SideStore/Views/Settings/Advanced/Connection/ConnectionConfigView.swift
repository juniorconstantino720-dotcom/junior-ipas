//
//  ConnectionConfigView.swift
//  SideStore
//
//  Created by Magesh K on 02/03/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import SwiftUI
import Combine
import Minimuxer
import Darwin

private typealias SButton = SwiftUI.Button

enum ActiveState: String {
    case yes = "Sim"
    case no = "Não"
}

struct AnimatedCheckmarkView: View {
    @State private var outerCircleTrim: CGFloat = 0.0
    @State private var checkmarkTrim: CGFloat = 0.0

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.green.opacity(0.2), lineWidth: 4)
                .frame(width: 70, height: 70)
            
            Circle()
                .trim(from: 0.0, to: outerCircleTrim)
                .stroke(Color.green, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .frame(width: 70, height: 70)
                .rotationEffect(.degrees(-90))
            
            Path { path in
                path.move(to: CGPoint(x: 21, y: 35))
                path.addLine(to: CGPoint(x: 30, y: 44))
                path.addLine(to: CGPoint(x: 49, y: 25))
            }
            .trim(from: 0.0, to: checkmarkTrim)
            .stroke(Color.green, style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
            .frame(width: 70, height: 70)
        }
        .onAppear {
            withAnimation(.easeIn(duration: 0.4)) {
                outerCircleTrim = 1.0
            }
            withAnimation(.easeIn(duration: 0.3).delay(0.4)) {
                checkmarkTrim = 1.0
            }
        }
    }
}

struct ConnectionConfigView: View {
    @Environment(\.presentationMode) var presentationMode
    @ObservedObject private var config = ConnectionConfig.shared
    @State private var draftUseLocalVPN: Bool = ConnectionConfig.shared.useLocalVPN
    @State private var draftOverrideTunnelPeerIp: String = ConnectionConfig.shared.overrideTunnelPeerIp
    @State private var draftRemoteServerIp: String = ConnectionConfig.shared.remoteServerIp
    @State private var draftRemotePairingPortOverride: String = ""
    @State private var draftWireGuardServerHost: String = ConnectionConfig.shared.wireguardServerHost
    @State private var draftWireGuardServerPort: String = String(ConnectionConfig.shared.wireguardServerPort)
    @State private var alwaysShowWireGuardConfig: Bool = UserDefaults.standard.alwaysShowWireGuardConfig
    @State private var acceptIPv6ConnectionConfig: Bool = UserDefaults.standard.acceptIPv6ConnectionConfig
    @State private var showConfirmDialog = false
    @State private var isTestingConnection = false
    @State private var testResultMessage: String?
    @State private var showTestResultAlert = false
    @State private var validationError: String?
    @State private var showValidationErrorAlert = false

    var body: some View {
        ZStack {
            List {
                Section {
                    Toggle("Usar VPN local", isOn: $draftUseLocalVPN)
                } footer: {
                    Text("Para instalar e renovar apps, deixe o Wi-Fi ligado e o LocalDevVPN conectado. O ponto vermelho em My Apps significa que a conexão com o aparelho ainda não está pronta (não é atualização pendente).")
                }

                Section {
                    SButton {
                        Task { await testAndReconnect() }
                    } label: {
                        HStack {
                            Text(isTestingConnection ? "Testando conexão…" : "Testar e reconectar")
                            Spacer()
                            if isTestingConnection {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(isTestingConnection)
                } footer: {
                    Text("Salva esta configuração, procura de novo a porta do pareamento e reinicia a conexão com o aparelho. Use se der erro de VPN (ex.: ConnectionReset) mesmo com a VPN ligada.")
                }

                if draftUseLocalVPN {
                    Section(header: Text("Detectado automaticamente na rede")) {
                        Group {
                            networkConfigRow(label: "IP do túnel", text: Binding<String?>(get: { config.formattedTunnelIface }, set: { _ in }), editable: false)
                            networkConfigRow(label: "IP do aparelho", text: Binding<String?>(get: { config.formattedTunnelPeer }, set: { _ in }), editable: false)
                            if minimuxer.gateway.pairingFileType == .rppairing {
                                networkConfigRow(label: "Porta RemotePair", text: Binding<String?>(get: { String(remotePairingPortCache) }, set: { _ in }), editable: false)
                            }
                            if config.overrideTunnelPeerIp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                let hasDiscoveredPeer = config.tunnelPeerIp != nil && !config.tunnelPeerIp!.isEmpty
                                networkConfigRow(
                                    label: "Acessível",
                                    text: Binding<String?>(get: { hasDiscoveredPeer ? config.tunnelPeerActive.rawValue : "N/D" }, set: { _ in }),
                                    editable: false,
                                    textColor: hasDiscoveredPeer ? (config.tunnelPeerActive == .yes ? .green : .red) : .gray
                                )
                            }
                        }
                    }
                    
                    Section {
                        networkConfigRow(
                            label: "IP do aparelho",
                            text: Binding<String?>(get: { draftOverrideTunnelPeerIp }, set: { draftOverrideTunnelPeerIp = $0 ?? "" }),
                            editable: true
                        )
                        if minimuxer.gateway.pairingFileType == .rppairing {
                            networkConfigRow(
                                label: "Porta RemotePair",
                                text: Binding<String?>(get: { draftRemotePairingPortOverride }, set: { draftRemotePairingPortOverride = $0 ?? "" }),
                                editable: true,
                                isPort: true
                            )
                        }
                        if !config.overrideTunnelPeerIp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            networkConfigRow(
                                label: "Ativo",
                                text: Binding<String?>(get: { config.overrideTunnelPeerActive.rawValue }, set: { _ in }),
                                editable: false,
                                textColor: config.overrideTunnelPeerActive == .yes ? .green : .red
                            )
                        }
                    } header: {
                        Text("Configuração do usuário")
                    } footer: {
                        HStack(alignment: .top, spacing: 0) {
                            Text("Obs.: ")
                            Text("'IP do aparelho' e 'Porta RemotePair' são opcionais. Se preencher, devem ser exatamente os da configuração da VPN. Deixe vazio para usar a detecção automática/porta padrão \(String(AppConstants.Minimuxer.remotePairingPort)).")
                        }
                    }
                } else {
                    Section {
                        networkConfigRow(
                            label: "IP do aparelho",
                            text: Binding<String?>(get: { draftRemoteServerIp }, set: { draftRemoteServerIp = $0 ?? "" }),
                            editable: true
                        )
                        if minimuxer.gateway.pairingFileType == .rppairing {
                            networkConfigRow(
                                label: "Porta RemotePair",
                                text: Binding<String?>(get: { draftRemotePairingPortOverride }, set: { draftRemotePairingPortOverride = $0 ?? "" }),
                                editable: true,
                                isPort: true
                            )
                        }
                        networkConfigRow(
                            label: "Acessível",
                            text: Binding<String?>(get: { config.remoteActive.rawValue }, set: { _ in }),
                            editable: false,
                            textColor: config.remoteActive == .yes ? .green : .red
                        )
                    } header: {
                        Text("Servidor remoto")
                    } footer: {
                        HStack(alignment: .top, spacing: 0) {
                            Text("Obs.: ")
                            Text("'IP do aparelho' é obrigatório. 'Porta RemotePair' é opcional (prefere detecção automática ou a padrão \(String(AppConstants.Minimuxer.remotePairingPort))).")
                        }
                    }
                }

                if UserDefaults.standard.enableEMPforWireguard || UserDefaults.standard.alwaysShowWireGuardConfig {
                    Section {
                        networkConfigRow(
                            label: "Host/IP de escuta",
                            text: Binding<String?>(get: { draftWireGuardServerHost }, set: { draftWireGuardServerHost = $0 ?? "" }),
                            editable: true
                        )
                        networkConfigRow(
                            label: "Porta de escuta",
                            text: Binding<String?>(get: { draftWireGuardServerPort }, set: { draftWireGuardServerPort = $0 ?? "" }),
                            editable: true,
                            isPort: true
                        )
                    } header: {
                        Text("Parâmetros do servidor WireGuard")
                    } footer: {
                        Text("Configura o host e a porta UDP locais usados pelo EMProxy.")
                    }
                }
            }
            .navigationTitle("Configuração de conexão")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    SButton("Confirmar") {
                        Task { await commitChanges() }
                    }
                }
            }
            .disabled(showConfirmDialog)
            .onAppear {
                draftUseLocalVPN = config.useLocalVPN
                draftOverrideTunnelPeerIp = config.overrideTunnelPeerIp
                draftRemoteServerIp = config.remoteServerIp
                let portOverride = UserDefaults.standard.remotePairingPortOverride
                draftRemotePairingPortOverride = (portOverride > 0 && portOverride <= 65535) ? String(portOverride) : ""
                draftWireGuardServerHost = config.wireguardServerHost
                draftWireGuardServerPort = String(config.wireguardServerPort)
                alwaysShowWireGuardConfig = UserDefaults.standard.alwaysShowWireGuardConfig
                acceptIPv6ConnectionConfig = UserDefaults.standard.acceptIPv6ConnectionConfig
            }
            .alert("Configuração inválida", isPresented: $showValidationErrorAlert) {
                SwiftUI.Button("OK", role: .cancel) {}
            } message: {
                Text(validationError ?? "Confira as configurações de conexão.")
            }
            .alert("Conexão com o aparelho", isPresented: $showTestResultAlert) {
                SwiftUI.Button("OK", role: .cancel) {}
            } message: {
                Text(testResultMessage ?? "")
            }
            
            if showConfirmDialog {
                Color.black.opacity(0.3)
                    .ignoresSafeArea()
                    #if !os(tvOS)
                    .onTapGesture {
                        showConfirmDialog = false
                    }
                    #endif
                
                VStack(spacing: 24) {
                    AnimatedCheckmarkView()
                        .padding(.top, 10)
                    
                    Text("Alterações salvas")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundColor(.white)
                    
                    SwiftUI.Button(action: {
                        showConfirmDialog = false
                    }) {
                        Text("OK")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 16)
                            .background(Color.white.opacity(0.12))
                            .clipShape(Capsule())
                    }
                    .buttonStyle(PlainButtonStyle())
                }
                .padding(24)
                .frame(width: 320)
                .background(.ultraThinMaterial)
                .environment(\.colorScheme, .dark)
                .clipShape(RoundedRectangle(cornerRadius: 30, style: .continuous))
                .shadow(color: Color.black.opacity(0.3), radius: 20, x: 0, y: 10)
                .transition(.scale.combined(with: .opacity))
            }
        }
        .animation(.easeInOut, value: showConfirmDialog)
    }

    private func isIPv6Address(_ value: String) -> Bool {
        var clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
        clean = clean.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if let scopeRange = clean.range(of: "%") {
            clean = String(clean[..<scopeRange.lowerBound])
        }
        var sin6 = sockaddr_in6()
        return inet_pton(AF_INET6, clean, &sin6.sin6_addr) == 1 || clean.contains(":")
    }

    private func isValidIPv6Address(_ value: String) -> Bool {
        var clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
        clean = clean.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if let scopeRange = clean.range(of: "%") {
            clean = String(clean[..<scopeRange.lowerBound])
        }
        var sin6 = sockaddr_in6()
        return inet_pton(AF_INET6, clean, &sin6.sin6_addr) == 1
    }

    private func validateInputs() -> String? {
        let acceptIPv6 = UserDefaults.standard.acceptIPv6ConnectionConfig

        if draftUseLocalVPN {
            let overridePeer = draftOverrideTunnelPeerIp.trimmingCharacters(in: .whitespacesAndNewlines)
            if !overridePeer.isEmpty && isIPv6Address(overridePeer) {
                guard acceptIPv6 else {
                    return "Endereços IPv6 não são aceitos no IP do aparelho, a menos que 'Aceitar configuração IPv6' esteja ligado nas Opções do desenvolvedor."
                }
                guard isValidIPv6Address(overridePeer) else {
                    return "Endereço IPv6 inválido no IP do aparelho."
                }
            }
        } else {
            let remoteIp = draftRemoteServerIp.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !remoteIp.isEmpty else {
                return "O IP do aparelho é obrigatório no modo Servidor remoto."
            }
            if isIPv6Address(remoteIp) {
                guard acceptIPv6 else {
                    return "Endereços IPv6 não são aceitos no IP do aparelho, a menos que 'Aceitar configuração IPv6' esteja ligado nas Opções do desenvolvedor."
                }
                guard isValidIPv6Address(remoteIp) else {
                    return "Endereço IPv6 inválido no IP do aparelho."
                }
            }
        }
        if minimuxer.gateway.pairingFileType == .rppairing {
            let portStr = draftRemotePairingPortOverride.trimmingCharacters(in: .whitespacesAndNewlines)
            if !portStr.isEmpty {
                guard let port = UInt16(portStr), port > 0 else {
                    return "A Porta RemotePair deve ser um número entre 1 e 65535, ou ficar vazia para detecção automática."
                }
            }
        }
        if UserDefaults.standard.enableEMPforWireguard || UserDefaults.standard.alwaysShowWireGuardConfig {
            let host = draftWireGuardServerHost.trimmingCharacters(in: .whitespaces)
            guard !host.isEmpty else {
                return "O Host/IP de escuta não pode ficar vazio."
            }
            if isIPv6Address(host) {
                guard acceptIPv6 else {
                    return "Endereços IPv6 não são aceitos no Host/IP de escuta, a menos que 'Aceitar configuração IPv6' esteja ligado nas Opções do desenvolvedor."
                }
                guard isValidIPv6Address(host) else {
                    return "Endereço IPv6 inválido no Host/IP de escuta."
                }
            }
            guard let port = UInt16(draftWireGuardServerPort), port > 0 else {
                return "A Porta de escuta deve ser um número entre 1 e 65535."
            }
        }
        return nil
    }

    private func testAndReconnect() async {
        guard !isTestingConnection else { return }
        isTestingConnection = true
        defer { isTestingConnection = false }

        await commitChanges(showSavedDialog: false)
        if showValidationErrorAlert {
            return
        }

        let ready = await AppBootManager.shared.restartMinimuxerIfNeeded(force: true)
        if ready {
            testResultMessage = "Conexão pronta. O ponto em My Apps deve ficar verde e já dá para instalar/renovar."
        } else {
            testResultMessage = "Ainda não conectou. Confira: 1) Wi-Fi ligado (dados móveis sozinhos não bastam); 2) LocalDevVPN conectado; 3) arquivo de pareamento válido. Depois toque em Testar e reconectar de novo. Se continuar com ConnectionReset, importe um novo arquivo de pareamento em Configurações avançadas."
        }
        showTestResultAlert = true
    }

    private func commitChanges(showSavedDialog: Bool = true) async {
        if let errorMsg = validateInputs() {
            self.validationError = errorMsg
            self.showValidationErrorAlert = true
            return
        }
        config.useLocalVPN = draftUseLocalVPN
        config.overrideTunnelPeerIp = draftOverrideTunnelPeerIp
        config.remoteServerIp = draftRemoteServerIp
        config.wireguardServerHost = draftWireGuardServerHost.trimmingCharacters(in: .whitespaces)
        config.wireguardServerPort = UInt16(draftWireGuardServerPort)!
        if minimuxer.gateway.pairingFileType == .rppairing {
            let portStr = draftRemotePairingPortOverride.trimmingCharacters(in: .whitespacesAndNewlines)
            if let port = Int(portStr), port > 0 && port <= 65535 {
                UserDefaults.standard.remotePairingPortOverride = port
            } else {
                UserDefaults.standard.remotePairingPortOverride = 0
            }
            syncMinimuxerBackendFromUserDefaults()
            try? await fetchUDID(forceLive: true)
        }
        await bindConnectionConfig()
        if showSavedDialog {
            showConfirmDialog = true
        }
    }
    
    private func dismiss() {
        presentationMode.wrappedValue.dismiss()
    }

    private func networkConfigRow(
        label: LocalizedStringKey,
        text: Binding<String?>,
        editable: Bool,
        textColor: Color? = nil,
        isPort: Bool = false
    ) -> some View {

        let proxy = Binding<String>(
            get: { text.wrappedValue ?? "N/D" },
            set: { text.wrappedValue = $0.isEmpty || $0 == "N/D" ? nil : $0 }
        )

        return HStack {
            Text(label)
                .foregroundColor(editable ? .primary : .gray)
            Spacer()
            TextField(label, text: proxy)
                .multilineTextAlignment(.trailing)
                .foregroundColor(textColor ?? (editable ? .secondary : .gray))
                .disabled(!editable)
                .keyboardType(isPort ? .numberPad : .numbersAndPunctuation)
                .onChange(of: proxy.wrappedValue) { newValue in
                    guard editable else { return }
                    if isPort {
                        let digits = newValue.filter { "0123456789".contains($0) }
                        if let val = UInt32(digits), val <= 65535 {
                            proxy.wrappedValue = digits
                        } else if digits.isEmpty {
                            proxy.wrappedValue = ""
                        } else {
                            proxy.wrappedValue = String(digits.prefix(5).filter { "0123456789".contains($0) })
                        }
                    } else {
                        proxy.wrappedValue = newValue.filter { "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ.:%_".contains($0) }
                    }
                }
        }
    }
}
