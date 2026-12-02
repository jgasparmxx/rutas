//
//  NewRouteSheetView.swift
//  RutasSendero
//
//  Hoja modal para iniciar una nueva grabación de sendero.
//

import SwiftUI

public struct NewRouteSheetView: View {
    @Bindable var viewModel: MainViewModel
    @Environment(\.dismiss) private var dismiss
    
    @State private var routeName: String = ""
    @State private var routeDescription: String = ""
    @State private var senderistaPromoInfo: (nextNum: Int, maxAllowed: Int)? = nil
    @State private var quotaError: String? = nil
    
    public init(viewModel: MainViewModel) {
        self.viewModel = viewModel
    }
    
    public var body: some View {
        NavigationStack {
            Form {
                if let promo = senderistaPromoInfo {
                    Section {
                        Text("Ruta promocional \(promo.nextNum) de \(promo.maxAllowed) • Distancia mínima: \(String(format: "%.1f", RoleHierarchy.minDistanciaKmSenderista)) km.\nUna vez registrada y finalizada, no se podrá eliminar.")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(AppTheme.primary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                    }
                }
                
                if let err = quotaError {
                    Section {
                        Text(err)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(AppTheme.alert)
                    }
                }
                
                Section {
                    TextField("Nombre de la ruta (ej. Sendero Los Encinos)", text: $routeName)
                        .font(.system(size: 15))
                    
                    TextField("Descripción u objetivo (opcional)", text: $routeDescription, axis: .vertical)
                        .lineLimit(3...5)
                        .font(.system(size: 14))
                } header: {
                    Text("Detalles de la Aventura")
                }
                
                Section {
                    // Sugerencias rápidas
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(["Cerro Grande", "Cascada El Salto", "Mirador del Valle", "Sendero Panorámico"], id: \.self) { suggestion in
                                Button {
                                    routeName = suggestion
                                } label: {
                                    Text(suggestion)
                                        .font(.system(size: 12, weight: .medium))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(AppTheme.cardMuted)
                                        .foregroundStyle(AppTheme.accent)
                                        .clipShape(Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                } header: {
                    Text("Sugerencias Rápidas")
                }
                
                Section {
                    HStack {
                        Image(systemName: "location.fill")
                            .foregroundStyle(AppTheme.accent)
                        Text("GPS Listo:")
                        Spacer()
                        Text(viewModel.locationTracker.isGpsReady ? "Sí (±\(Int(viewModel.locationTracker.horizontalAccuracy))m)" : "Buscando señal...")
                            .foregroundStyle(viewModel.locationTracker.isGpsReady ? AppTheme.success : AppTheme.warningOrange)
                    }
                    .font(.system(size: 13))
                }
            }
            .navigationTitle("Nueva Ruta")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .task {
                if let profile = viewModel.currentHikerProfile,
                   !RoleHierarchy.canCreateRoutes(profile.role) {
                    let userPhone = profile.phone
                    let allRoutes = (try? await viewModel.rutasRepository?.getAllRoutes()) ?? viewModel.availableLocalRoutes
                    let ownCount = allRoutes.filter { $0.isOwnRoute(userPhone: userPhone) }.count
                    let nextNum = min(ownCount + 1, RoleHierarchy.maxRutasSenderista)
                    await MainActor.run {
                        self.senderistaPromoInfo = (nextNum, RoleHierarchy.maxRutasSenderista)
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancelar") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Comenzar") {
                        Task {
                            let validation = await viewModel.validateCanCreateNewRoute()
                            if validation.allowed {
                                await MainActor.run {
                                    viewModel.startRecording(name: routeName, description: routeDescription)
                                    dismiss()
                                }
                            } else {
                                await MainActor.run {
                                    quotaError = validation.reason ?? "No puedes agregar más rutas."
                                }
                            }
                        }
                    }
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(AppTheme.accent)
                }
            }
        }
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
    }
}
