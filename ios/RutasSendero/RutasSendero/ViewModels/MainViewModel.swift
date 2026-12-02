//
//  MainViewModel.swift
//  RutasSendero
//
//  ViewModel central para la pantalla principal (MainScreen) y el servicio de grabación.
//  Maneja el ciclo de vida del rastreo en segundo plano, cálculo de métricas en vivo,
//  y la interacción con MapKit y SwiftData.
//

import Foundation
import CoreLocation
import SwiftUI
import Observation
import MapKit
import UIKit
import AudioToolbox

public enum RecordingState: String, Sendable, CaseIterable {
    case stopped = "Detenido"
    case recording = "Grabando"
    case paused = "Pausado"
}

public enum AppRole: String, Sendable, CaseIterable {
    case registrar = "registrar" // Trazar
    case guia = "guia"           // Guía
    case visor = "visor"         // Visor
    
    public var title: String {
        switch self {
        case .registrar: return "TRAZAR"
        case .guia: return "GUÍA"
        case .visor: return "VISOR"
        }
    }
}

public enum ActiveSheet: Identifiable, Sendable {
    case senderistaRegistration
    case localRoutes
    case newRoute
    case addPoint
    case routeDetails
    case nearbyPeers
    case soundAlerts
    case quickDictate
    case cloudRoutes
    case recordingDashboard
    case settings
    case termsAndConditions
    case salidas
    
    public var id: String {
        switch self {
        case .senderistaRegistration: return "senderistaRegistration"
        case .localRoutes: return "localRoutes"
        case .newRoute: return "newRoute"
        case .addPoint: return "addPoint"
        case .routeDetails: return "routeDetails"
        case .nearbyPeers: return "nearbyPeers"
        case .soundAlerts: return "soundAlerts"
        case .quickDictate: return "quickDictate"
        case .cloudRoutes: return "cloudRoutes"
        case .recordingDashboard: return "recordingDashboard"
        case .settings: return "settings"
        case .termsAndConditions: return "termsAndConditions"
        case .salidas: return "salidas"
        }
    }
}

public enum MapStyleMode: String, CaseIterable, Identifiable {
    case standard = "Estándar"
    case satellite = "Satélite"
    case hybrid = "Híbrido"
    
    public var id: String { rawValue }
}

@Observable
public final class MainViewModel: @unchecked Sendable {
    
    // MARK: - Servicios
    public let locationTracker: LocationTracker
    public let bleBroadcaster: BleBeaconBroadcaster
    public let bleScanner: BleBeaconScanner
    public var rutasRepository: SwiftDataRutasRepository?
    public let guideService = HikingGuideService()
    
    // MARK: - Estado de Grabación
    public var recordingState: RecordingState = .stopped
    public var activeRoute: Route? = nil
    public var recordedTrace: [RouteTrace] = []
    public var recordedCoordinates: [CLLocationCoordinate2D] = []
    public var recordedPoints: [RoutePoint] = []
    
    // MARK: - Métricas en Vivo
    public var elapsedSeconds: Int64 = 0
    public var totalDistanceMeters: Double = 0.0
    public var elevationStats: ElevationStats = ElevationStats()
    public var caloriesBurned: Double = 0.0
    public var hikerWeightKg: Double = 70.0
    public var minimumRouteDistanceKm: Double = 4.0
    
    // MARK: - Balizas BLE y Compañeros Cercanos
    public var nearbyPeers: [String: PeerBeaconData] = [:]
    public var nearbyPeersList: [PeerBeaconData] {
        Array(nearbyPeers.values).sorted { $0.estimatedDistanceMeters < $1.estimatedDistanceMeters }
    }
    public var peerSenderistaProfiles: [String: HikerProfile] = [:]
    public var trackingRefreshIntervalSeconds: Double = 1.5
    public var acknowledgedEmergencies: Set<String> = []
    public var currentHikerProfile: HikerProfile? = nil
    public var isSavedLocally: Bool = false
    public var saveStatusMessage: String? = nil
    
    // MARK: - Modos y Balizas
    public var activeRole: AppRole = .visor {
        didSet {
            Task { @MainActor in
                if self.activeRole == .visor {
                    if self.isGuidingActive {
                        self.stopGuiding()
                    }
                }
                self.syncBackgroundNavigationMode()
            }
        }
    }
    public var isBeaconEmitting: Bool = false
    public var isStartingBeacon: Bool = false
    public var isEmergency911Active: Bool = false
    public var mapStyle: MapStyleMode = .standard
    public var isFollowingUser: Bool = false
    public var isPointsListReversed: Bool {
        get { isVisorReversed }
        set { isVisorReversed = newValue }
    }
    
    // MARK: - Simulación de Recorrido Virtual y Rutas de Consumo (1:1 Android)
    public var isRouteConsumptionOnly: Bool = false
    public var isVirtualTourActive: Bool = false
    public var virtualTourIndex: Int = 0
    public var isVirtualTourPaused: Bool = false
    public var isVisorReversed: Bool = false
    public var showVirtualTourPhotoCard: Bool = true
    private var virtualTourTask: Task<Void, Never>? = nil
    
    public var tourPoints: [RoutePoint] {
        isVisorReversed ? recordedPoints.reversed() : recordedPoints
    }
    
    // MARK: - Detalle de Punto y Visor de Fotos en Pantalla Completa (1:1 Android)
    public var selectedPointForDetail: RoutePoint? = nil
    public var pendingRouteForOrderSelection: Route? = nil
    public var isShowingVisorOrderDialog: Bool = false
    public var fullScreenPhotoPath: String? = nil
    public var isShowingFullScreenPhoto: Bool = false
    
    // MARK: - Estado de Sincronización y Guía de Senderos
    public var isSyncingRoutes: Bool = false
    public var targetGuideWaypoint: RoutePoint? = nil
    public var isGuidingActive: Bool = false
    public var guideDirectionForward: Bool = true
    public var guidanceStatusMessage: String? = nil
    public var isVoiceGuidanceEnabled: Bool = true
    /// Distancia máxima parametrizada para redirigir a Google Maps al iniciar Guía (1:1 Android: > 2.0 km)
    public var maxDistanceToStartGuideMeters: Double = 2000.0
    
    // MARK: - Parámetros de Configuración (1:1 Android PreferencesHelper + SettingsDialog)
    public var alertDistanceMeters: Int = 50
    public var arrivalToleranceMeters: Double = 25.0
    public var tapDistanceLimitMeters: Int = 15
    public var emergencyTimeoutMinutes: Int = 5
    public var rangoDiasBusquedaSalidas: Int = 20
    public var rangoKmBusquedaSalidas: Int = 30
    public var enableDopplerBeeps: Bool = true
    
    @ObservationIgnored
    private var acknowledgedEmergencyDates: [String: Date] = [:]
    @ObservationIgnored
    private var dopplerLoopTask: Task<Void, Never>? = nil
    @ObservationIgnored
    private var currentDopplerIntervalMs: Int = -1
    @ObservationIgnored
    private var peerEmergencyWatchdogTask: Task<Void, Never>? = nil
    
    @ObservationIgnored
    private var announcedGuideAlertKeys: Set<String> = []
    @ObservationIgnored
    private var lastGuideTtsTime: Date = .distantPast
    @ObservationIgnored
    private var lastGuideOffRouteWarningTime: Date = .distantPast
    @ObservationIgnored
    private var lastGuideDistanceToTarget: Double? = nil
    
    /// Compañero cercano activo con emergencia 911 sin silenciar (visto en los últimos 35s)
    public var activeUnacknowledgedEmergencyPeer: PeerBeaconData? {
        let now = Date()
        return nearbyPeers.values
            .filter { peer in
                let cleanId = peer.beaconId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return peer.isEmergency
                    && !acknowledgedEmergencies.contains(cleanId)
                    && now.timeIntervalSince(peer.lastDetectedTimestamp) <= 35.0
            }
            .min(by: { $0.estimatedDistanceMeters < $1.estimatedDistanceMeters })
    }
    
    public var distanceToTargetGuideWaypoint: Double? {
        guard let target = targetGuideWaypoint, let current = locationTracker.currentLocation else { return nil }
        let targetLoc = CLLocation(latitude: target.latitude, longitude: target.longitude)
        return current.distance(from: targetLoc)
    }
    
    /// Desnivel restante estimado hacia el siguiente punto objetivo en Modo Guía (positivo = subida, negativo = bajada).
    public var remainingElevationToTargetGuideWaypoint: Int? {
        guard let target = targetGuideWaypoint else { return nil }
        let pts = recordedPoints
        let prevPt: RoutePoint?
        if let curIdx = pts.firstIndex(where: { $0.id == target.id }) {
            let prevIdx = guideDirectionForward ? (curIdx - 1) : (curIdx + 1)
            prevPt = (prevIdx >= 0 && prevIdx < pts.count) ? pts[prevIdx] : nil
        } else {
            prevPt = nil
        }
        return RouteStatsCalculator.estimateRemainingElevationToTarget(
            prevPoint: prevPt,
            targetPoint: target,
            currentLocation: locationTracker.currentLocation,
            remainingDistanceMeters: distanceToTargetGuideWaypoint
        )
    }
    
    @MainActor
    public func stopGuiding() {
        isGuidingActive = false
        targetGuideWaypoint = nil
        guidanceStatusMessage = nil
        announcedGuideAlertKeys.removeAll()
        lastGuideDistanceToTarget = nil
        guideService.reset()
        stopDopplerBeepLoop()
        syncBackgroundNavigationMode()
    }
    
    @MainActor
    public func toggleVoiceGuidance() {
        isVoiceGuidanceEnabled.toggle()
        if !isVoiceGuidanceEnabled {
            TextToSpeechService.shared.stop()
        }
        recalculateDopplerFromCurrentLocation()
    }
    
    /// Locución bajo demanda al tocar el badge interactivo de Modo Guía
    @MainActor
    public func announceCurrentGuidePaceStatus() {
        guard isGuidingActive, activeRole == .guia, let target = targetGuideWaypoint else { return }
        let speech = guideService.generateInteractiveStatusSpeech(targetName: target.name)
        TextToSpeechService.shared.speak(speech)
        #if os(iOS)
        let generator = UIImpactFeedbackGenerator(style: .medium)
        generator.impactOccurred()
        #endif
    }
    
    @MainActor
    private func syncBackgroundNavigationMode() {
        // En Modo Visor el guiado GPS en segundo plano y alertas audibles quedan estrictamente apagados
        let needsActiveBackground = (isGuidingActive && activeRole == .guia) || recordingState == .recording
        locationTracker.setHighPrecisionNavigation(needsActiveBackground)
        HikerWhistlePlayer.shared.setBackgroundNavigationActive(needsActiveBackground)
        if !isGuidingActive || activeRole != .guia {
            stopDopplerBeepLoop()
        }
    }
    
    /// Jerarquía de roles: 'G' (Guía), 'A' (Admin), 'O' (Dueño) tienen permisos completos para crear rutas ilimitadas y borrarlas
    public var canCreateRoutes: Bool {
        RoleHierarchy.canCreateRoutes(currentHikerProfile?.role)
    }
    
    /// Determina si el usuario puede borrar rutas propias finalizadas (G, A, O sí; rol 'S' no)
    public var canDeleteOwnFinalizedRoutes: Bool {
        RoleHierarchy.canDeleteOwnFinalizedRoute(currentHikerProfile?.role)
    }
    
    /// Distancia mínima efectiva en km para finalizar una ruta (3.0 km para rol 'S', 4.0 km por defecto para G/A/O)
    public var effectiveMinRouteDistanceKm: Double {
        RoleHierarchy.getEffectiveMinRouteDistanceKm(
            rol: currentHikerProfile?.role,
            profileMinLongitud: currentHikerProfile?.minimoLongitud
        )
    }
    
    public var isGuiaRole: Bool {
        RoleHierarchy.canCreateRoutes(currentHikerProfile?.role)
    }
    
    // MARK: - Control de Pantalla Principal y Modales
    public var showMapScreen: Bool = false
    public var activeSheet: ActiveSheet? = nil
    
    public var isShowingSenderistaRegistration: Bool {
        get { activeSheet == .senderistaRegistration }
        set { activeSheet = newValue ? .senderistaRegistration : (activeSheet == .senderistaRegistration ? nil : activeSheet) }
    }
    public var localRoutesInitialTab: Int = 0
    public var isShowingLocalRoutesSheet: Bool {
        get { activeSheet == .localRoutes }
        set { activeSheet = newValue ? .localRoutes : (activeSheet == .localRoutes ? nil : activeSheet) }
    }
    public var isShowingNewRouteSheet: Bool {
        get { activeSheet == .newRoute }
        set { activeSheet = newValue ? .newRoute : (activeSheet == .newRoute ? nil : activeSheet) }
    }
    public var isShowingAddPointSheet: Bool {
        get { activeSheet == .addPoint }
        set { activeSheet = newValue ? .addPoint : (activeSheet == .addPoint ? nil : activeSheet) }
    }
    public var isShowingRouteDetailsSheet: Bool {
        get { activeSheet == .routeDetails }
        set { activeSheet = newValue ? .routeDetails : (activeSheet == .routeDetails ? nil : activeSheet) }
    }
    public var isShowingNearbyPeersSheet: Bool {
        get { activeSheet == .nearbyPeers }
        set { activeSheet = newValue ? .nearbyPeers : (activeSheet == .nearbyPeers ? nil : activeSheet) }
    }
    public var isShowingSoundAlertsSheet: Bool {
        get { activeSheet == .soundAlerts }
        set { activeSheet = newValue ? .soundAlerts : (activeSheet == .soundAlerts ? nil : activeSheet) }
    }
    public var isShowingDictateSheet: Bool {
        get { activeSheet == .quickDictate }
        set { activeSheet = newValue ? .quickDictate : (activeSheet == .quickDictate ? nil : activeSheet) }
    }
    public var isShowingCloudRoutesSheet: Bool {
        get { activeSheet == .cloudRoutes }
        set { activeSheet = newValue ? .cloudRoutes : (activeSheet == .cloudRoutes ? nil : activeSheet) }
    }
    public var isShowingRecordingDashboard: Bool {
        get { activeSheet == .recordingDashboard }
        set { activeSheet = newValue ? .recordingDashboard : (activeSheet == .recordingDashboard ? nil : activeSheet) }
    }
    public var isShowingSettingsSheet: Bool {
        get { activeSheet == .settings }
        set { activeSheet = newValue ? .settings : (activeSheet == .settings ? nil : activeSheet) }
    }
    public var isShowingTermsSheet: Bool {
        get { activeSheet == .termsAndConditions }
        set { activeSheet = newValue ? .termsAndConditions : (activeSheet == .termsAndConditions ? nil : activeSheet) }
    }
    public var isShowingSalidasSheet: Bool {
        get { activeSheet == .salidas }
        set { activeSheet = newValue ? .salidas : (activeSheet == .salidas ? nil : activeSheet) }
    }
    
    // MARK: - Estado de Salidas y Eventos (1:1 Android)
    public var rawAvailableOutings: [OutingInvitation] = []
    public var acceptedOutings: [OutingInvitation] = []
    public var isLoadingOutings: Bool = false
    public var outingsProgressMessage: String? = nil
    
    /// Pestaña 0 - Disponibles: Solo salidas futuras que cumplan con la regla de evento público o pertenencia a la agrupación
    public var availableOutings: [OutingInvitation] {
        let acceptedIds = Set(acceptedOutings.map { $0.idInvitacion })
        let currentLoc = locationTracker.currentLocation
        let maxKm = Double(rangoKmBusquedaSalidas)
        let userAgrup = currentHikerProfile?.idAgrupacion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        return rawAvailableOutings.filter { inv in
            // 0. Descartar si ya fue aceptada localmente
            if acceptedIds.contains(inv.idInvitacion) { return false }

            // 1. Filtro de Fecha Futura: Descartar pasadas (OutingDateUtils.isFutureOrCurrent)
            guard OutingDateUtils.isFutureOrCurrent(inv.fechaHoraSalida) else { return false }

            // 2. Filtro de Privacidad y Agrupación:
            // Si es_publico == true: la invitación es visible para todos los senderistas.
            // Si es_publico == false: verificar el idAgrupacion del senderista. Si pertenece, mostrar; si no, ocultar.
            if inv.tipoRuta == "E" && !inv.esPublico {
                let invAgrup = inv.idAgrupacion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if userAgrup.isEmpty || !userAgrup.equalsIgnoreCase(invAgrup) {
                    return false
                }
            }

            // 3. Filtro de distancia si aplica a rutas normales
            if inv.tipoRuta != "E", let lat = inv.latitud, let lng = inv.longitud, (lat != 0.0 || lng != 0.0), let loc = currentLoc {
                let outingLoc = CLLocation(latitude: lat, longitude: lng)
                let distKm = loc.distance(from: outingLoc) / 1000.0
                if distKm > maxKm {
                    return false
                }
            }
            return true
        }
    }

    /// Pestaña 1 - Mis Salidas: Solo salidas aceptadas que estén pendientes por realizar (fecha >= Date())
    public var pendingAcceptedOutings: [OutingInvitation] {
        acceptedOutings
            .filter { OutingDateUtils.isFutureOrCurrent($0.fechaHoraSalida) }
            .sorted { (OutingDateUtils.parseDate($0.fechaHoraSalida) ?? .distantFuture) < (OutingDateUtils.parseDate($1.fechaHoraSalida) ?? .distantFuture) }
    }

    /// Pestaña 2 - Historial: Salidas aceptadas concluidas/pasadas (fecha < Date()), ordenadas de la más reciente a la más antigua
    public var historyAcceptedOutings: [OutingInvitation] {
        acceptedOutings
            .filter { !OutingDateUtils.isFutureOrCurrent($0.fechaHoraSalida) }
            .sorted { (OutingDateUtils.parseDate($0.fechaHoraSalida) ?? .distantPast) > (OutingDateUtils.parseDate($1.fechaHoraSalida) ?? .distantPast) }
    }
    
    public var agrupacionLogoImage: UIImage? = nil
    public var agrupacionLogoData: Data? = nil
    public var agrupacionFrase: String? = nil
    
    @ObservationIgnored
    private var activeAgrupacionSyncId: String? = nil
    
    public var portadaFrase: String {
        if let clean = agrupacionFrase?.trimmingCharacters(in: .whitespacesAndNewlines), !clean.isEmpty {
            return clean
        }
        return "Rutas con Amigos"
    }
    
    public var isRegistrationMandatory: Bool = false
    public var isShowingFinishRouteConfirm: Bool = false
    public var isShowingRouteTooShortAlert: Bool = false
    public var isShowingRouteQuotaAlert: Bool = false
    public var routeQuotaAlertMessage: String = ""
    public var isShowingPointsListSheet: Bool = false
    public var isPocketModeActive: Bool = false
    public var isShowingAboutSheet: Bool = false
    public var availableLocalRoutes: [Route] = []
    
    // MARK: - Captura Rápida de Punto con Cámara en 1 Clic (1:1 Android MainScreen.kt:426-453)
    public var isShowingQuickCameraForPoint: Bool = false
    public var pendingPointEstado: Int = 1
    public var pendingPointIsFinRuta: Bool = false
    public var pendingPointLocationSnapshot: CLLocation? = nil
    
    // MARK: - Timer Privado
    @ObservationIgnored
    private var timer: Timer? = nil
    
    // MARK: - Inicialización
    public init(
        locationTracker: LocationTracker = LocationTracker(),
        bleBroadcaster: BleBeaconBroadcaster = BleBeaconBroadcaster(),
        bleScanner: BleBeaconScanner = BleBeaconScanner(),
        rutasRepository: SwiftDataRutasRepository? = nil
    ) {
        self.locationTracker = locationTracker
        self.bleBroadcaster = bleBroadcaster
        self.bleScanner = bleScanner
        self.rutasRepository = rutasRepository
        
        // Si Bluetooth se apaga mientras el Faro está activo, reflejar estado real
        self.bleBroadcaster.onBroadcastInterrupted = { [weak self] reason in
            Task { @MainActor in
                guard let self = self else { return }
                self.isBeaconEmitting = false
                self.isEmergency911Active = false
                self.saveStatusMessage = reason
            }
        }
        
        // Mantener coordenadas reales actualizadas en el Faro BLE incluso en interiores (Wi-Fi/Celular)
        self.locationTracker.onBeaconLocationFix = { [weak self] lat, lon in
            guard let self = self else { return }
            Task { @MainActor in
                if self.isBeaconEmitting {
                    self.bleBroadcaster.updateCoordinates(latitude: lat, longitude: lon)
                }
            }
        }
        
        // Mantener Modo Guía activo incluso cuando el iPhone va en el bolsillo con pantalla bloqueada (<= 90m)
        self.locationTracker.onGuideLocationUpdate = { [weak self] location in
            guard let self = self else { return }
            Task { @MainActor in
                if self.isGuidingActive && self.activeRole == .guia {
                    self.evaluateGuideProgress(
                        latitude: location.coordinate.latitude,
                        longitude: location.coordinate.longitude,
                        altitude: location.altitude
                    )
                }
            }
        }
        
        // Cargar parámetros configurables del senderista (UserDefaults 1:1 Android PreferencesHelper)
        self.loadPersistedSettings()
        
        // Iniciar rastreo básico para visualización en mapa
        self.startLocationUpdates()
        
        // Iniciar escaneo BLE de balizas de compañeros
        self.startBleScanning()
    }
    
    // MARK: - Persistencia de Configuración (1:1 Android PreferencesHelper + SettingsDialog)
    
    public func loadPersistedSettings() {
        let ud = UserDefaults.standard
        if ud.object(forKey: "tekins_alert_distance") != nil {
            self.alertDistanceMeters = max(5, ud.integer(forKey: "tekins_alert_distance"))
        }
        if ud.object(forKey: "tekins_arrival_tolerance") != nil {
            self.arrivalToleranceMeters = Double(max(5, ud.integer(forKey: "tekins_arrival_tolerance")))
        }
        if ud.object(forKey: "tekins_tap_distance_limit") != nil {
            self.tapDistanceLimitMeters = max(1, ud.integer(forKey: "tekins_tap_distance_limit"))
        }
        if ud.object(forKey: "tekins_emergency_timeout_min") != nil {
            self.emergencyTimeoutMinutes = max(1, ud.integer(forKey: "tekins_emergency_timeout_min"))
        }
        if ud.object(forKey: "tekins_rango_dias_salidas") != nil {
            self.rangoDiasBusquedaSalidas = max(1, ud.integer(forKey: "tekins_rango_dias_salidas"))
        }
        if ud.object(forKey: "tekins_rango_km_salidas") != nil {
            self.rangoKmBusquedaSalidas = max(1, ud.integer(forKey: "tekins_rango_km_salidas"))
        }
        if ud.object(forKey: "tekins_enable_doppler_beeps") != nil {
            self.enableDopplerBeeps = ud.bool(forKey: "tekins_enable_doppler_beeps")
        }
    }
    
    @MainActor
    public func saveHikingSettings(
        alertDistance: Int,
        arrivalTolerance: Int,
        tapDistanceLimit: Int,
        emergencyTimeout: Int,
        rangoDiasSalidas: Int,
        rangoKmSalidas: Int,
        enableBeeps: Bool
    ) {
        let cleanAlert = max(5, alertDistance)
        let cleanTolerance = max(5, arrivalTolerance)
        let cleanTap = max(1, tapDistanceLimit)
        let cleanTimeout = max(1, emergencyTimeout)
        let cleanDias = max(1, rangoDiasSalidas)
        let cleanKm = max(1, rangoKmSalidas)
        
        self.alertDistanceMeters = cleanAlert
        self.arrivalToleranceMeters = Double(cleanTolerance)
        self.tapDistanceLimitMeters = cleanTap
        self.emergencyTimeoutMinutes = cleanTimeout
        self.rangoDiasBusquedaSalidas = cleanDias
        self.rangoKmBusquedaSalidas = cleanKm
        self.enableDopplerBeeps = enableBeeps
        
        let ud = UserDefaults.standard
        ud.set(cleanAlert, forKey: "tekins_alert_distance")
        ud.set(cleanTolerance, forKey: "tekins_arrival_tolerance")
        ud.set(cleanTap, forKey: "tekins_tap_distance_limit")
        ud.set(cleanTimeout, forKey: "tekins_emergency_timeout_min")
        ud.set(cleanDias, forKey: "tekins_rango_dias_salidas")
        ud.set(cleanKm, forKey: "tekins_rango_km_salidas")
        ud.set(enableBeeps, forKey: "tekins_enable_doppler_beeps")
        
        recalculateDopplerFromCurrentLocation()
        self.saveStatusMessage = "Parámetros de senderismo actualizados."
    }
    
    deinit {
        timer?.invalidate()
        dopplerLoopTask?.cancel()
        peerEmergencyWatchdogTask?.cancel()
        bleBroadcaster.stopBroadcasting()
        bleScanner.stopScanning()
    }
    
    // MARK: - Manejo de Ubicación y GPS
    
    public func startLocationUpdates() {
        locationTracker.startTracking(distanceFilterMeters: 4.0) { [weak self] lat, lon, alt in
            guard let self = self else { return }
            Task { @MainActor in
                self.processLiveCoordinate(latitude: lat, longitude: lon, altitude: alt)
            }
        }
    }
    
    public func startBleScanning() {
        _ = bleScanner.startScanning { [weak self] peer in
            guard let self = self else { return }
            Task { @MainActor in
                let normalizedId = peer.beaconId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !normalizedId.isEmpty else { return }
                
                // Ignorar nuestra propia baliza si el radio local recibe eco
                let ownId = (self.currentHikerProfile?.beaconId ?? "")
                    .replacingOccurrences(of: ":", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                if !ownId.isEmpty && normalizedId == ownId {
                    return
                }
                
                let previousEmergency = self.nearbyPeers[normalizedId]?.isEmergency ?? false
                let normalizedPeer = PeerBeaconData(
                    beaconId: normalizedId,
                    latitude: peer.latitude,
                    longitude: peer.longitude,
                    rssi: peer.rssi,
                    txPower: peer.txPower,
                    estimatedDistanceMeters: peer.estimatedDistanceMeters,
                    lastDetectedTimestamp: peer.lastDetectedTimestamp,
                    isEmergency: peer.isEmergency
                )
                self.nearbyPeers[normalizedId] = normalizedPeer
                self.resolvePeerProfile(for: normalizedId)
                
                if !peer.isEmergency {
                    self.acknowledgedEmergencies.remove(normalizedId)
                    self.acknowledgedEmergencyDates.removeValue(forKey: normalizedId)
                } else if let ackDate = self.acknowledgedEmergencyDates[normalizedId] {
                    // Reactivar SOS tras Espera 911 configurada (1:1 Android GpsTrackingService.kt:1521)
                    let timeoutSeconds = Double(max(1, self.emergencyTimeoutMinutes)) * 60.0
                    if Date().timeIntervalSince(ackDate) >= timeoutSeconds {
                        self.acknowledgedEmergencies.remove(normalizedId)
                        self.acknowledgedEmergencyDates.removeValue(forKey: normalizedId)
                    }
                }
                
                // Si el compañero activó 911 (primera detección o tras cumplirse Espera 911), disparar voz + alarma acústica continua (1:1 Android)
                let shouldTriggerEmergencyAlert = peer.isEmergency
                    && !self.acknowledgedEmergencies.contains(normalizedId)
                    && (!previousEmergency || self.acknowledgedEmergencyDates[normalizedId] == nil)
                if shouldTriggerEmergencyAlert {
                    self.acknowledgedEmergencyDates[normalizedId] = Date()
                    let displayName = self.peerSenderistaProfiles[normalizedId]?.name ?? normalizedId.uppercased()
                    TextToSpeechService.shared.speak("¡Alerta! Emergencia 911 detectada de compañero \(displayName) a \(Int(peer.estimatedDistanceMeters)) metros.")
                    self.saveStatusMessage = "¡EMERGENCIA 911 DE \(displayName)!"
                }
                
                self.refreshPeerEmergencyAlarmState()
            }
        }
    }
    
    @MainActor
    public func refreshBleScanning() {
        bleScanner.refreshScan()
        refreshPeerEmergencyAlarmState()
    }
    
    @MainActor
    public func acknowledgePeerEmergency(beaconId: String) {
        let clean = beaconId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        acknowledgedEmergencies.insert(clean)
        acknowledgedEmergencyDates[clean] = Date()
        TextToSpeechService.shared.stop()
        refreshPeerEmergencyAlarmState()
        let name = peerSenderistaProfiles[clean]?.name ?? clean.uppercased()
        saveStatusMessage = "Alarma silenciada para \(name)"
    }
    
    @MainActor
    public func acknowledgeAllPeerEmergencies() {
        let now = Date()
        for peer in nearbyPeers.values where peer.isEmergency {
            let clean = peer.beaconId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            acknowledgedEmergencies.insert(clean)
            acknowledgedEmergencyDates[clean] = now
        }
        TextToSpeechService.shared.stop()
        refreshPeerEmergencyAlarmState()
        saveStatusMessage = "Alarma 911 silenciada"
    }
    
    @MainActor
    public func refreshPeerEmergencyAlarmState() {
        if activeUnacknowledgedEmergencyPeer != nil {
            HikerWhistlePlayer.shared.startPeerEmergency911Alarm()
            startPeerEmergencyWatchdogIfNeeded()
        } else {
            HikerWhistlePlayer.shared.stopPeerEmergency911Alarm()
            peerEmergencyWatchdogTask?.cancel()
            peerEmergencyWatchdogTask = nil
        }
    }
    
    @MainActor
    private func startPeerEmergencyWatchdogIfNeeded() {
        guard peerEmergencyWatchdogTask == nil else { return }
        peerEmergencyWatchdogTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                guard let self = self, !Task.isCancelled else { break }
                if self.activeUnacknowledgedEmergencyPeer == nil {
                    HikerWhistlePlayer.shared.stopPeerEmergency911Alarm()
                    break
                }
            }
            self?.peerEmergencyWatchdogTask = nil
        }
    }
    
    @MainActor
    private func processLiveCoordinate(latitude: Double, longitude: Double, altitude: Double) {
        // Si la baliza está transmitiendo, actualizar coordenadas emitidas
        if isBeaconEmitting {
            bleBroadcaster.updateCoordinates(latitude: latitude, longitude: longitude)
        }
        
        guard recordingState == .recording else { return }
        
        let newCoord = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
        
        // Filtrar jitter mínimo respecto al último punto de la traza (< 1.5 metros)
        if let lastCoord = recordedCoordinates.last {
            let loc1 = CLLocation(latitude: lastCoord.latitude, longitude: lastCoord.longitude)
            let loc2 = CLLocation(latitude: latitude, longitude: longitude)
            if loc1.distance(from: loc2) < 1.5 {
                return
            }
        }
        
        let newTrace = RouteTrace(
            id: recordedTrace.count + 1,
            routeId: activeRoute?.id ?? "temp",
            order: recordedTrace.count + 1,
            latitude: latitude,
            longitude: longitude,
            altitude: altitude
        )
        
        // Actualizar distancia euclidiana 3D
        if let lastPoint = recordedTrace.last {
            let segDist = RouteStatsCalculator.distance3D(
                from: lastPoint.latitude, lon1: lastPoint.longitude, alt1: lastPoint.altitude,
                to: latitude, lon2: longitude, alt2: altitude
            )
            totalDistanceMeters += segDist
        }
        
        recordedTrace.append(newTrace)
        recordedCoordinates.append(newCoord)
        
        // Actualizar estadísticas de elevación y calorías
        elevationStats = RouteStatsCalculator.calculateElevationStats(tracePoints: recordedTrace)
        caloriesBurned = RouteStatsCalculator.calculateCalories(weightKg: hikerWeightKg, distanceMeters: totalDistanceMeters)
    }
    
    // MARK: - Ciclo de Vida de Grabación
    
    /// Genera un ID alfanumérico de 10 caracteres (5 de prefijo + 5 aleatorios) 1:1 con Android RutaEntity.generateRouteId
    public static func generateRouteId(name: String) -> String {
        let allowed = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        let cleanName = name.uppercased().filter { allowed.contains($0) }
        var prefix = String(cleanName.prefix(5))
        while prefix.count < 5 {
            prefix.append("X")
        }
        let randomPart = String((0..<5).compactMap { _ in allowed.randomElement() })
        return prefix + randomPart
    }
    
    public static func generateAccessCode() -> String {
        let allowed = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        return String((0..<6).compactMap { _ in allowed.randomElement() })
    }
    
    @MainActor
    public func startRecording(name: String, description: String = "") {
        let effectiveName = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Sendero \(Date().formatted(date: .abbreviated, time: .shortened))"
            : name.trimmingCharacters(in: .whitespacesAndNewlines)
        let routeId = Self.generateRouteId(name: effectiveName)
        let accessCode = Self.generateAccessCode()
        
        let dfDate = DateFormatter()
        dfDate.dateFormat = "dd/MM/yyyy"
        dfDate.locale = Locale(identifier: "en_US_POSIX")
        let dateString = dfDate.string(from: Date())
        
        let dfIso = DateFormatter()
        dfIso.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        dfIso.locale = Locale(identifier: "en_US_POSIX")
        let startTimeIso = dfIso.string(from: Date())
        
        let loc = locationTracker.currentLocation ?? CLLocation(latitude: 19.4326, longitude: -99.1332)
        
        let route = Route(
            id: routeId,
            name: effectiveName,
            date: dateString,
            originLatitude: loc.coordinate.latitude,
            originLongitude: loc.coordinate.longitude,
            descriptionText: description,
            gpsDistanceMeters: 0.0,
            beaconDistanceMeters: 0.0,
            startTime: startTimeIso,
            endTime: nil,
            durationSeconds: 0,
            elevationGain: 0.0,
            elevationLoss: 0.0,
            climbsCount: 0,
            descentsCount: 0,
            connectivity: 100.0,
            accessCode: accessCode,
            isPublic: true,
            syncTimestamp: Int64(Date().timeIntervalSince1970 * 1000),
            creatorPhone: currentHikerProfile?.phone ?? "",
            importDate: nil
        )
        
        self.activeRoute = route
        self.activeRole = .registrar
        self.isRouteConsumptionOnly = false
        self.isVirtualTourActive = false
        self.showMapScreen = false // Jamás abrir el mapa automáticamente (1:1 Android)
        self.recordedTrace = []
        self.recordedCoordinates = []
        self.recordedPoints = [] // 1:1 Android: Inicia en 0 puntos y el primer punto se registra al tomar la foto
        self.totalDistanceMeters = 0.0
        self.elevationStats = ElevationStats()
        self.caloriesBurned = 0.0
        self.elapsedSeconds = 0
        self.recordingState = .recording
        
        let firstTrace = RouteTrace(
            id: 1,
            routeId: routeId,
            order: 1,
            latitude: loc.coordinate.latitude,
            longitude: loc.coordinate.longitude,
            altitude: loc.altitude
        )
        self.recordedTrace.append(firstTrace)
        self.recordedCoordinates.append(loc.coordinate)
        
        // Auto-guardar en SwiftData
        if let repo = rutasRepository {
            let r = route
            let tr = firstTrace
            Task {
                try? await repo.save(route: r)
                try? await repo.save(traceBatch: [tr])
            }
        }
        
        startTimer()
        syncBackgroundNavigationMode()
    }
    
    @MainActor
    public func pauseRecording() {
        recordingState = .paused
        stopTimer()
        syncBackgroundNavigationMode()
    }
    
    @MainActor
    public func resumeRecording() {
        recordingState = .recording
        startTimer()
        syncBackgroundNavigationMode()
    }
    
    /// Inicia el registro directo de un punto en 1 clic abriendo la cámara (1:1 Android MainScreen.kt:2456-2592)
    @MainActor
    public func startQuickPointCapture(estado: Int = 1, isFinRuta: Bool = false) {
        guard !isRouteConsumptionOnly else { return }
        pendingPointLocationSnapshot = locationTracker.currentLocation
        pendingPointEstado = estado
        pendingPointIsFinRuta = isFinRuta
        if activeSheet == .recordingDashboard {
            activeSheet = nil
        }
        isShowingQuickCameraForPoint = true
    }
    
    /// Se ejecuta automáticamente en cuanto el usuario toma la foto en la cámara, guardando el punto sin pedir más clics (1:1 Android MainScreen.kt:426-453)
    @MainActor
    public func completeQuickPointCapture(photoPath: String?) {
        let pointNumber = recordedPoints.count + 1
        let isFirstPoint = (pointNumber == 1)
        let autoDesc: String = {
            if pendingPointIsFinRuta {
                return "Fin de Ruta"
            } else if isFirstPoint && pendingPointEstado == 1 {
                return "Inicio de Ruta"
            } else if pendingPointEstado == 1 {
                return "Faro #\(pointNumber)"
            } else {
                let stateName = PointStateInfo.forPoint(estado: pendingPointEstado, isRouteEnd: false, description: "").name
                return "\(stateName) #\(pointNumber)"
            }
        }()
        
        addPoint(
            description: autoDesc,
            photoUrl: photoPath,
            isFinRuta: pendingPointIsFinRuta,
            estado: pendingPointEstado,
            locationOverride: pendingPointLocationSnapshot
        )
        pendingPointLocationSnapshot = nil
        saveStatusMessage = "Punto #\(pointNumber) registrado con éxito."
    }
    
    @MainActor
    public func addPoint(
        description: String,
        photoUrl: String? = nil,
        isFinRuta: Bool = false,
        estado: Int = 1,
        locationOverride: CLLocation? = nil
    ) {
        guard !isRouteConsumptionOnly else {
            print("⚠️ [RutasSendero] Ruta de solo lectura / consumo: no se pueden agregar puntos.")
            return
        }
        let loc = locationOverride ?? locationTracker.currentLocation ?? CLLocation(latitude: 19.4326, longitude: -99.1332)
        let dfTime = DateFormatter()
        dfTime.dateFormat = "dd/MM/yyyy HH:mm:ss"
        dfTime.locale = Locale(identifier: "en_US_POSIX")
        let dateString = dfTime.string(from: Date())
        let routeId = activeRoute?.id ?? "temp"
        let pointNumber = recordedPoints.count + 1
        
        let pointDesc = description.isEmpty
            ? (isFinRuta ? "Fin de Ruta" : (pointNumber == 1 ? "Inicio de Ruta" : "Faro #\(pointNumber)"))
            : description
        
        let newPoint = RoutePoint(
            id: pointNumber,
            routeId: routeId,
            timestamp: dateString,
            latitude: loc.coordinate.latitude,
            longitude: loc.coordinate.longitude,
            altitude: loc.altitude,
            descriptionText: pointDesc,
            photoUrl: photoUrl,
            isRouteEnd: isFinRuta,
            hasConnectivity: true,
            estado: estado
        )
        
        recordedPoints.append(newPoint)
        
        // Si es el primer punto registrado, actualizar coordenadas de origen de la ruta (1:1 Android RutasViewModel.kt:1098-1103)
        if pointNumber == 1, var route = activeRoute {
            route.originLatitude = loc.coordinate.latitude
            route.originLongitude = loc.coordinate.longitude
            self.activeRoute = route
            if let repo = rutasRepository {
                let r = route
                Task { try? await repo.save(route: r) }
            }
        }
        
        // Auto-guardar punto en SwiftData
        if let repo = rutasRepository {
            let pt = newPoint
            Task {
                try? await repo.save(point: pt)
            }
        }
        
        if isFinRuta {
            finishRoute(force: true)
        }
    }
    
    /// Permite editar la descripción o estado de cualquier punto después de tomar la foto (1:1 Android PuntoRutaDetailDialog)
    @MainActor
    public func updateRecordedPoint(_ updated: RoutePoint) {
        guard !isRouteConsumptionOnly else { return }
        if let idx = recordedPoints.firstIndex(where: { $0.id == updated.id }) {
            recordedPoints[idx] = updated
        }
        if selectedPointForDetail?.id == updated.id {
            selectedPointForDetail = updated
        }
        if let repo = rutasRepository {
            Task {
                try? await repo.save(point: updated)
            }
        }
        saveStatusMessage = "Punto #\(updated.id) actualizado."
    }
    
    @MainActor
    public func appendVoiceToLastPoint(text: String) {
        guard !recordedPoints.isEmpty else { return }
        let lastIndex = recordedPoints.count - 1
        var lastPoint = recordedPoints[lastIndex]
        if lastPoint.descriptionText.isEmpty {
            lastPoint.descriptionText = text
        } else {
            lastPoint.descriptionText += " - " + text
        }
        recordedPoints[lastIndex] = lastPoint
        
        if let repo = rutasRepository {
            let pt = lastPoint
            Task {
                try? await repo.save(point: pt)
            }
        }
    }
    
    @MainActor
    public func requestFinishRoute() {
        let pointsDist = RouteStatsCalculator.calculatePointsDistance(points: recordedPoints)
        let currentKm = max(totalDistanceMeters, pointsDist) / 1000.0
        let minKm = effectiveMinRouteDistanceKm
        self.minimumRouteDistanceKm = minKm
        if currentKm < minKm {
            isShowingRouteTooShortAlert = true
        } else {
            isShowingFinishRouteConfirm = true
        }
    }
    
    @MainActor
    public func finishRoute(force: Bool = false) {
        stopTimer()
        recordingState = .stopped
        self.activeRole = .visor
        syncBackgroundNavigationMode()
        
        if var route = activeRoute {
            // Garantizar que el último punto quede marcado como Fin de Ruta (es_fin_ruta = 1) al cerrar la ruta (1:1 Android)
            if !recordedPoints.isEmpty && !recordedPoints.contains(where: { $0.isRouteEnd }) {
                let lastIdx = recordedPoints.count - 1
                recordedPoints[lastIdx].isRouteEnd = true
            }
            
            let dfIso = DateFormatter()
            dfIso.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
            dfIso.locale = Locale(identifier: "en_US_POSIX")
            route.endTime = dfIso.string(from: Date())
            route.durationSeconds = elapsedSeconds
            route.gpsDistanceMeters = totalDistanceMeters
            route.beaconDistanceMeters = RouteStatsCalculator.calculatePointsDistance(points: recordedPoints)
            route.elevationGain = elevationStats.elevationGain
            route.elevationLoss = elevationStats.elevationLoss
            route.climbsCount = elevationStats.climbsCount
            route.descentsCount = elevationStats.descentsCount
            if !recordedPoints.isEmpty {
                let connectedCount = recordedPoints.filter { $0.hasConnectivity }.count
                route.connectivity = (Double(connectedCount) / Double(recordedPoints.count)) * 100.0
            } else {
                route.connectivity = 100.0
            }
            if route.accessCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                route.accessCode = Self.generateAccessCode()
            }
            if route.descriptionText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let creatorName = currentHikerProfile?.name ?? "Senderista"
                let distStr = String(format: "%.2f", totalDistanceMeters / 1000.0)
                route.descriptionText = "autor ; \(creatorName)\n\(route.date) , \(distStr) Kms , Finalizada"
            }
            self.activeRoute = route
            
            // Persistir ruta completa, puntos y traza en SwiftData y subir automáticamente a la nube (1:1 Android)
            if let repo = rutasRepository {
                let savedRoute = route
                let pts = self.recordedPoints
                let trs = self.recordedTrace
                let profile = self.currentHikerProfile
                Task {
                    do {
                        try await repo.save(route: savedRoute)
                        for p in pts {
                            try await repo.save(point: p)
                        }
                        try await repo.save(traceBatch: trs)
                        await self.loadLocalRoutes()
                        await MainActor.run {
                            self.isSavedLocally = true
                            self.saveStatusMessage = "☁️ Ruta guardada localmente. Subiendo a la nube..."
                        }
                        print("✅ [SwiftData] Ruta '\(savedRoute.name)' persistida exitosamente (\(pts.count) puntos, \(trs.count) trazas)")
                        
                        // Sincronización automática a la nube (PostgREST + Cloudinary 1:1 Android)
                        if let profile = profile {
                            do {
                                try await CloudSyncService.shared.uploadRouteToCloud(
                                    routeId: savedRoute.id,
                                    from: repo,
                                    creator: profile
                                )
                                await MainActor.run {
                                    self.saveStatusMessage = "¡Ruta '\(savedRoute.name)' subida a la nube exitosamente!"
                                }
                                print("☁️ [CloudSync] Ruta '\(savedRoute.name)' sincronizada automáticamente con la nube.")
                            } catch {
                                await MainActor.run {
                                    self.saveStatusMessage = "Ruta guardada en iPhone (pendiente subir a la nube: \(error.localizedDescription))"
                                }
                                print("⚠️ [CloudSync] Error sincronizando ruta con la nube: \(error.localizedDescription)")
                            }
                        }
                    } catch {
                        await MainActor.run {
                            self.saveStatusMessage = "Error al guardar: \(error.localizedDescription)"
                        }
                        print("❌ [SwiftData] Error al guardar ruta: \(error)")
                    }
                }
            }
        }
    }
    
    @MainActor
    public func cancelRecording() {
        stopTimer()
        recordingState = .stopped
        self.activeRole = .visor
        activeRoute = nil
        recordedTrace = []
        recordedCoordinates = []
        recordedPoints = []
        totalDistanceMeters = 0.0
        elapsedSeconds = 0
        syncBackgroundNavigationMode()
    }
    
    // MARK: - Manejo del Temporizador
    
    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            Task { @MainActor in
                if self.recordingState == .recording {
                    self.elapsedSeconds += 1
                }
            }
        }
    }
    
    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }
    
    // MARK: - Baliza y Emergencia
    
    @MainActor
    private func ensureValidBeaconId() async -> String? {
        guard var profile = currentHikerProfile else { return nil }
        let existing = (profile.beaconId ?? "")
            .replacingOccurrences(of: ":", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .filter { $0.isHexDigit }
        
        if existing.count >= 12 {
            return String(existing.prefix(12))
        }
        
        let generated = await CloudSyncService.shared.generateUniqueBeaconId()
        profile.beaconId = generated
        self.currentHikerProfile = profile
        
        if let repo = rutasRepository {
            try? await repo.updateBeaconId(generated)
        }
        let syncedProfile = profile
        Task.detached(priority: .background) {
            try? await CloudSyncService.shared.syncSenderista(profile: syncedProfile)
        }
        return generated
    }
    
    private func beaconFailureMessage(for code: Int) -> String {
        switch code {
        case -1:
            return "Bluetooth apagado o hardware BLE no disponible. Activa Bluetooth en el iPhone."
        case -2:
            return "No se pudo inicializar el paquete del Faro BLE."
        case -3:
            return "Permiso de Bluetooth denegado. Actívalo en Ajustes > RutasSendero."
        default:
            return bleBroadcaster.lastBroadcastError ?? "Error al iniciar emisión de Faro (Código \(code))."
        }
    }
    
    @MainActor
    public func toggleBeacon() {
        guard !isStartingBeacon else { return }
        
        if isBeaconEmitting {
            bleBroadcaster.stopBroadcasting()
            isBeaconEmitting = false
            if isEmergency911Active {
                isEmergency911Active = false
            }
            bleScanner.refreshScan()
            saveStatusMessage = "Emisión de Faro detenida"
            return
        }
        
        guard currentHikerProfile != nil else {
            saveStatusMessage = "Por favor, registra el perfil del senderista primero."
            isShowingSenderistaRegistration = true
            return
        }
        
        isStartingBeacon = true
        Task { @MainActor in
            defer { self.isStartingBeacon = false }
            
            guard let bId = await ensureValidBeaconId() else {
                self.isBeaconEmitting = false
                self.saveStatusMessage = "El senderista no tiene ID de Faro disponible."
                return
            }
            
            let realLoc = self.locationTracker.currentLocation
            let lat = realLoc?.coordinate.latitude ?? 0.0
            let lon = realLoc?.coordinate.longitude ?? 0.0
            
            let code = await self.bleBroadcaster.startBroadcastingWithCode(
                beaconId: bId,
                latitude: lat,
                longitude: lon,
                isEmergency: self.isEmergency911Active,
                hasRealLocation: realLoc != nil
            )
            
            if code == 0 {
                self.isBeaconEmitting = true
                self.bleScanner.refreshScan()
                self.saveStatusMessage = "Faro ENCENDIDO (ID: \(bId.uppercased()))"
            } else {
                self.isBeaconEmitting = false
                self.saveStatusMessage = self.beaconFailureMessage(for: code)
            }
        }
    }
    
    @MainActor
    public func toggleEmergency911() {
        guard !isStartingBeacon else { return }
        
        guard currentHikerProfile != nil else {
            saveStatusMessage = "No se puede emitir 911 sin perfil de senderista."
            isShowingSenderistaRegistration = true
            return
        }
        
        let activatingEmergency = !isEmergency911Active
        isStartingBeacon = true
        
        Task { @MainActor in
            defer { self.isStartingBeacon = false }
            
            guard let bId = await ensureValidBeaconId() else {
                self.saveStatusMessage = "No se puede emitir 911 sin ID de Faro."
                return
            }
            
            let realLoc = self.locationTracker.currentLocation
            let lat = realLoc?.coordinate.latitude ?? 0.0
            let lon = realLoc?.coordinate.longitude ?? 0.0
            
            if activatingEmergency {
                let code = await self.bleBroadcaster.startBroadcastingWithCode(
                    beaconId: bId,
                    latitude: lat,
                    longitude: lon,
                    isEmergency: true,
                    hasRealLocation: realLoc != nil
                )
                if code == 0 {
                    self.isEmergency911Active = true
                    self.isBeaconEmitting = true
                    self.bleScanner.refreshScan()
                    self.saveStatusMessage = "¡EMERGENCIA 911 ACTIVADA!"
                    TextToSpeechService.shared.speak("¡Emergencia 911 activada! Transmitiendo señal de auxilio por baliza a compañeros cercanos.")
                } else {
                    self.isEmergency911Active = false
                    self.saveStatusMessage = self.beaconFailureMessage(for: code)
                }
            } else {
                self.isEmergency911Active = false
                self.saveStatusMessage = "Emergencia cancelada"
                TextToSpeechService.shared.speak("Emergencia cancelada.")
                if self.isBeaconEmitting {
                    let code = await self.bleBroadcaster.startBroadcastingWithCode(
                        beaconId: bId,
                        latitude: lat,
                        longitude: lon,
                        isEmergency: false,
                        hasRealLocation: realLoc != nil
                    )
                    if code != 0 {
                        self.isBeaconEmitting = false
                    }
                    self.bleScanner.refreshScan()
                } else {
                    self.bleBroadcaster.stopBroadcasting()
                    self.bleScanner.refreshScan()
                }
            }
        }
    }
    
    /// Simula la detección de un compañero cercano (ideal para pruebas y validación visual)
    public func simulatePeerDetected(beaconId: String = "C0QU1M4TL4N1", distanceMeters: Double = 18.5) {
        let cleanId = beaconId.lowercased()
        let curLat = locationTracker.currentLocation?.coordinate.latitude ?? 19.2458
        let curLon = locationTracker.currentLocation?.coordinate.longitude ?? -103.7251
        let peer = PeerBeaconData(
            beaconId: cleanId,
            latitude: curLat + 0.0003,
            longitude: curLon + 0.0004,
            rssi: -62,
            txPower: -59,
            estimatedDistanceMeters: distanceMeters,
            lastDetectedTimestamp: Date()
        )
        nearbyPeers[cleanId] = peer
        resolvePeerProfile(for: cleanId)
    }
    
    /// Resuelve el nombre y datos de un compañero senderista desde PostgREST en la nube por su baliza BLE
    public func resolvePeerProfile(for beaconId: String) {
        let clean = beaconId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !clean.isEmpty, peerSenderistaProfiles[clean] == nil else { return }
        Task {
            if let profile = await CloudSyncService.shared.fetchSenderistaByBeaconId(idBeacon: clean) {
                await MainActor.run {
                    self.peerSenderistaProfiles[clean] = profile
                    print("☁️ [BLE] Identidad de baliza \(clean) resuelta desde la nube: \(profile.name)")
                }
            }
        }
    }
    
    /// Sincroniza y descarga el logo y la frase de la agrupación desde PostgREST en la nube (1:1 Android)
    public func syncAgrupacionLogo(idAgrupacion: String? = nil) {
        let id = (idAgrupacion ?? currentHikerProfile?.idAgrupacion ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, id != "@&" else {
            self.activeAgrupacionSyncId = nil
            self.agrupacionLogoImage = nil
            self.agrupacionLogoData = nil
            self.agrupacionFrase = nil
            return
        }
        
        let normalizedId = id.lowercased()
        self.activeAgrupacionSyncId = normalizedId
        
        // 1. Cargar de inmediato la frase en caché desde UserDefaults y refrescar desde PostgREST
        let fraseCacheKey = "tekins_agrupacion_frase_\(normalizedId)"
        let cachedFrase = UserDefaults.standard.string(forKey: fraseCacheKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.agrupacionFrase = (cachedFrase?.isEmpty == false) ? cachedFrase : nil
        
        Task {
            let result = await CloudSyncService.shared.fetchAgrupacionFrase(idAgrupacion: id)
            if result.fetched {
                if let cleanFrase = result.frase, !cleanFrase.isEmpty {
                    UserDefaults.standard.set(cleanFrase, forKey: fraseCacheKey)
                } else {
                    UserDefaults.standard.removeObject(forKey: fraseCacheKey)
                }
                await MainActor.run {
                    guard self.activeAgrupacionSyncId == normalizedId else { return }
                    self.agrupacionFrase = result.frase
                }
            }
        }
        
        let fileManager = FileManager.default
        let cacheDir = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
        let localFile = cacheDir?.appendingPathComponent("logo_agrupacion_\(normalizedId).png")
        
        // 2. Revisar si ya está en caché local
        if let path = localFile?.path, fileManager.fileExists(atPath: path),
           let data = try? Data(contentsOf: localFile!),
           let img = UIImage(data: data) {
            self.agrupacionLogoData = data
            self.agrupacionLogoImage = img
            return
        }
        
        // 3. Descargar de PostgREST
        Task {
            if let data = await CloudSyncService.shared.fetchAgrupacionLogo(idAgrupacion: id) {
                if let fileUrl = localFile {
                    try? data.write(to: fileUrl)
                }
                if let img = UIImage(data: data) {
                    await MainActor.run {
                        guard self.activeAgrupacionSyncId == normalizedId else { return }
                        self.agrupacionLogoData = data
                        self.agrupacionLogoImage = img
                        print("☁️ [Agrupación] Logo descargado y guardado para '\(id)'")
                    }
                }
            }
        }
    }
    
    // MARK: - Gestión de Perfil de Senderista (Onboarding Obligatorio)
    
    public func checkSenderistaRegistration() async {
        guard let repo = rutasRepository else {
            print("⚠️ [checkSenderistaRegistration] rutasRepository es nil, asignando activeSheet")
            await MainActor.run {
                self.isRegistrationMandatory = true
                self.activeSheet = .senderistaRegistration
            }
            return
        }
        do {
            if let profile = try await repo.getProfile() {
                await MainActor.run {
                    self.currentHikerProfile = profile
                    self.hikerWeightKg = profile.weightKg
                    self.minimumRouteDistanceKm = RoleHierarchy.getEffectiveMinRouteDistanceKm(
                        rol: profile.role,
                        profileMinLongitud: profile.minimoLongitud
                    )
                    self.activeRole = RoleHierarchy.canCreateRoutes(profile.role) ? .guia : .visor
                    self.activeSheet = nil
                    self.isRegistrationMandatory = false
                    self.syncAgrupacionLogo(idAgrupacion: profile.idAgrupacion)
                }
                // 1:1 Android (RutasViewModel.kt:448): Si falta id_beacon válido, generarlo y sincronizarlo
                let cleanBeacon = (profile.beaconId ?? "").replacingOccurrences(of: ":", with: "").trimmingCharacters(in: .whitespacesAndNewlines).filter { $0.isHexDigit }
                if cleanBeacon.count < 12 {
                    _ = await self.ensureValidBeaconId()
                }
                await self.loadLocalRoutes()
                print("✅ [checkSenderistaRegistration] Perfil existente: \(profile.name) (Rol: \(profile.role))")
                
                // 1:1 Android (RutasViewModel.kt:389-419): Refrescar rol, minimo_longitud, max_privadas y agrupación desde el servidor
                Task { [weak self] in
                    guard let self = self else { return }
                    if let cloudProfile = try? await CloudSyncService.shared.fetchSenderistaByEmail(email: profile.email) {
                        let serverRolRaw = cloudProfile.role.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                        let serverRol = serverRolRaw.isEmpty ? RoleHierarchy.rolSenderista : serverRolRaw
                        let cloudAgru = cloudProfile.idAgrupacion?.trimmingCharacters(in: .whitespacesAndNewlines)
                        let validCloudAgru = (cloudAgru?.isEmpty == false && cloudAgru != "@&") ? cloudAgru : nil
                        let needsUpdate = profile.role.uppercased() != serverRol
                            || profile.minimoLongitud != cloudProfile.minimoLongitud
                            || profile.maxPrivadas != cloudProfile.maxPrivadas
                            || (validCloudAgru != nil && profile.idAgrupacion != validCloudAgru)
                        if needsUpdate {
                            var updated = profile
                            updated.role = serverRol
                            updated.minimoLongitud = cloudProfile.minimoLongitud
                            updated.maxPrivadas = cloudProfile.maxPrivadas
                            if let agru = validCloudAgru {
                                updated.idAgrupacion = agru
                            }
                            try? await repo.save(profile: updated)
                            let finalUpdated = updated
                            await MainActor.run {
                                self.currentHikerProfile = finalUpdated
                                self.minimumRouteDistanceKm = RoleHierarchy.getEffectiveMinRouteDistanceKm(
                                    rol: finalUpdated.role,
                                    profileMinLongitud: finalUpdated.minimoLongitud
                                )
                                if let agru = validCloudAgru, profile.idAgrupacion != agru {
                                    self.syncAgrupacionLogo(idAgrupacion: agru)
                                }
                            }
                            print("☁️ [checkSenderistaRegistration] Perfil actualizado desde servidor (Rol: \(serverRol), minKm: \(finalUpdated.minimoLongitud))")
                        }
                    }
                }
                
                // Actualizar en segundo plano cualquier ruta local que haya sido modificada en el servidor (1:1 Android)
                Task { @MainActor [weak self] in
                    await self?.syncUpdatedRoutesFromCloud()
                }
            } else {
                // Primera vez: No existe perfil local en SwiftData -> Forzar Registro de Senderista
                await MainActor.run {
                    self.currentHikerProfile = nil
                    self.syncAgrupacionLogo(idAgrupacion: nil)
                    self.isRegistrationMandatory = true
                    self.activeSheet = .senderistaRegistration
                }
                print("ℹ️ [checkSenderistaRegistration] Sin perfil local, presentando registro obligatorio")
            }
        } catch {
            print("❌ [SwiftData] Error verificando perfil de senderista: \(error)")
            await MainActor.run {
                self.isRegistrationMandatory = true
                self.activeSheet = .senderistaRegistration
            }
        }
    }
    
    public func saveSenderistaProfile(_ profile: HikerProfile) async {
        guard let repo = rutasRepository else { return }
        do {
            var updatedProfile = profile
            // 1:1 Android: Rol por defecto 'S' (Senderista), respetando el rol de servidor si ya existe en PostgreSQL
            let cleanRole = updatedProfile.role.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            updatedProfile.role = cleanRole.isEmpty ? RoleHierarchy.rolSenderista : cleanRole
            
            if let cloudProfile = try? await CloudSyncService.shared.fetchSenderistaByEmail(email: updatedProfile.email),
               phonesMatch(cloudProfile.phone, updatedProfile.phone) {
                let serverRoleRaw = cloudProfile.role.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                updatedProfile.role = serverRoleRaw.isEmpty ? RoleHierarchy.rolSenderista : serverRoleRaw
                updatedProfile.minimoLongitud = cloudProfile.minimoLongitud
                updatedProfile.maxPrivadas = cloudProfile.maxPrivadas
                if (updatedProfile.beaconId ?? "").trimmingCharacters(in: .whitespacesAndNewlines).count < 12,
                   let cloudBeacon = cloudProfile.beaconId, !cloudBeacon.isEmpty {
                    updatedProfile.beaconId = cloudBeacon
                }
            }
            
            let cleanBeacon = updatedProfile.beaconId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if cleanBeacon.count < 12 {
                updatedProfile.beaconId = await CloudSyncService.shared.generateUniqueBeaconId()
            }
            
            let savedProfile = updatedProfile
            try await repo.save(profile: savedProfile)
            await MainActor.run {
                self.currentHikerProfile = savedProfile
                self.hikerWeightKg = savedProfile.weightKg
                self.minimumRouteDistanceKm = RoleHierarchy.getEffectiveMinRouteDistanceKm(
                    rol: savedProfile.role,
                    profileMinLongitud: savedProfile.minimoLongitud
                )
                self.activeRole = RoleHierarchy.canCreateRoutes(savedProfile.role) ? .guia : .visor
                self.isShowingSenderistaRegistration = false
                self.isRegistrationMandatory = false
                self.syncAgrupacionLogo(idAgrupacion: savedProfile.idAgrupacion)
            }
            print("✅ [SwiftData] Perfil de senderista registrado exitosamente: \(savedProfile.name) (Rol: \(savedProfile.role))")
            
            // Sincronización en segundo plano con PostgREST en la nube
            Task.detached(priority: .background) {
                do {
                    try await CloudSyncService.shared.syncSenderista(profile: savedProfile)
                } catch {
                    print("⚠️ [CloudSync] Error sincronizando perfil con la nube: \(error.localizedDescription)")
                }
            }
        } catch {
            print("❌ [SwiftData] Error guardando perfil: \(error)")
        }
    }
    
    // MARK: - Validación de Cuota y Borrado por Rol (1:1 Android RoleHierarchy)
    
    private func phonesMatch(_ phone1: String, _ phone2: String) -> Bool {
        let p1 = phone1.trimmingCharacters(in: .whitespacesAndNewlines)
        let p2 = phone2.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p1.isEmpty && !p2.isEmpty else { return false }
        if p1 == p2 { return true }
        let d1 = p1.filter { $0.isNumber }
        let d2 = p2.filter { $0.isNumber }
        if d1.count >= 10 && d2.count >= 10 {
            return d1.suffix(10) == d2.suffix(10)
        }
        return !d1.isEmpty && d1 == d2
    }
    
    /// Valida si el senderista actual puede crear una nueva ruta considerando su rol y cuota (1:1 Android RutasViewModel.validateCanCreateNewRoute)
    public func validateCanCreateNewRoute() async -> (allowed: Bool, reason: String?) {
        guard let profile = currentHikerProfile else {
            return (false, "Por favor, registra primero tu perfil de senderista.")
        }
        
        if RoleHierarchy.canCreateRoutes(profile.role) {
            return (true, nil)
        }
        
        let userPhone = profile.phone.trimmingCharacters(in: .whitespacesAndNewlines)
        let userEmail = profile.email.trimmingCharacters(in: .whitespacesAndNewlines)
        let localRoutes: [Route]
        if let repo = rutasRepository, let all = try? await repo.getAllRoutes() {
            localRoutes = all
        } else {
            localRoutes = availableLocalRoutes
        }
        
        let localOwnIds = Set(localRoutes.filter { $0.isOwnRoute(userPhone: userPhone) }.map { $0.id })
        var totalOwnCount = localOwnIds.count
        
        if totalOwnCount < RoleHierarchy.maxRutasSenderista {
            do {
                let cloudRoutes = try await CloudSyncService.shared.fetchCloudRoutes()
                let cloudOwnIds = Set(cloudRoutes.filter { route in
                    let cPhone = route.creatorPhone.trimmingCharacters(in: .whitespacesAndNewlines)
                    let cEmail = route.creatorEmail.trimmingCharacters(in: .whitespacesAndNewlines)
                    let phoneHit = !cPhone.isEmpty && phonesMatch(cPhone, userPhone)
                    let emailHit = !cEmail.isEmpty && cEmail.caseInsensitiveCompare(userEmail) == .orderedSame
                    return phoneHit || emailHit
                }.map { $0.id })
                totalOwnCount = localOwnIds.union(cloudOwnIds).count
            } catch {
                print("⚠️ [RoleHierarchy] validateCanCreateNewRoute: no se pudo consultar conteo en nube, usando conteo local (\(totalOwnCount)): \(error.localizedDescription)")
            }
        }
        
        if !RoleHierarchy.canCreateRouteWithQuota(rol: profile.role, currentOwnRoutesCount: totalOwnCount) {
            let maxRutas = RoleHierarchy.maxRutasSenderista
            return (false, "Como Senderista puedes registrar hasta \(maxRutas) rutas promocionales (ya tienes \(totalOwnCount)). ¡Solicita el rol de Guía para registrar rutas sin límite!")
        }
        
        return (true, nil)
    }
    
    /// Abre el formulario de Nueva Ruta previa validación de cuota/rol (1:1 Android MainScreen onAddRutaClick)
    @MainActor
    public func requestOpenNewRouteSheet() async {
        let result = await validateCanCreateNewRoute()
        if result.allowed {
            self.isShowingNewRouteSheet = true
        } else {
            self.routeQuotaAlertMessage = result.reason ?? "No puedes agregar más rutas."
            self.isShowingRouteQuotaAlert = true
        }
    }
    
    /// Elimina una ruta local (y de la nube si es propia), bloqueando el borrado de rutas propias finalizadas para rol 'S' (1:1 Android RutasViewModel.deleteRuta)
    @MainActor
    public func deleteLocalRoute(_ route: Route) async -> (deleted: Bool, message: String?) {
        guard let repo = rutasRepository else { return (false, nil) }
        let userPhone = currentHikerProfile?.phone ?? ""
        let isOwnRoute = route.isOwnRoute(userPhone: userPhone)
        
        let points = (try? await repo.getPoints(forRouteId: route.id)) ?? []
        let hasEndTime = !(route.endTime?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let hasEndPoint = points.contains(where: { $0.isRouteEnd })
        let isFinalized = hasEndTime || hasEndPoint || route.syncTimestamp > 0
        
        if isOwnRoute && isFinalized && !RoleHierarchy.canDeleteOwnFinalizedRoute(currentHikerProfile?.role) {
            return (false, "Una vez registrada, tu ruta de Senderista no se puede eliminar.")
        }
        
        do {
            try await repo.deleteRoute(byId: route.id)
            if activeRoute?.id == route.id {
                clearActiveRoute()
            }
            availableLocalRoutes.removeAll { $0.id == route.id }
            
            if isOwnRoute, let profile = currentHikerProfile {
                let routeId = route.id
                Task.detached(priority: .background) {
                    try? await CloudSyncService.shared.deleteRouteFromCloud(
                        routeId: routeId,
                        creatorEmail: profile.email,
                        creatorPhone: profile.phone,
                        rol: profile.role
                    )
                }
            }
            
            let fm = FileManager.default
            for pt in points {
                if let path = pt.photoUrl, !path.isEmpty, !path.hasPrefix("http"), fm.fileExists(atPath: path) {
                    try? fm.removeItem(atPath: path)
                }
            }
            
            return (true, nil)
        } catch {
            print("❌ [SwiftData] Error eliminando ruta \(route.id): \(error)")
            return (false, "No se pudo eliminar la ruta: \(error.localizedDescription)")
        }
    }
    
    // MARK: - Subir Ruta Local Cifrada a la Nube (PostgREST)
    public func uploadRouteToCloud(_ route: Route) async -> Bool {
        guard let repo = rutasRepository, let profile = currentHikerProfile else { return false }
        do {
            try await CloudSyncService.shared.uploadRouteToCloud(
                routeId: route.id,
                from: repo,
                creator: profile
            )
            await MainActor.run {
                self.saveStatusMessage = "¡Ruta '\(route.name)' subida a la nube exitosamente!"
            }
            return true
        } catch {
            print("❌ [CloudSync] Error subiendo ruta a la nube: \(error.localizedDescription)")
            await MainActor.run {
                self.saveStatusMessage = "Error al subir a la nube: \(error.localizedDescription)"
            }
            return false
        }
    }
    
    // MARK: - Gestión y Selección de Rutas Locales
    
    public func loadLocalRoutes() async {
        guard let repo = rutasRepository else { return }
        do {
            let routes = try await repo.getAllRoutes()
            await MainActor.run {
                self.availableLocalRoutes = routes
            }
        } catch {
            print("❌ [SwiftData] Error cargando rutas locales: \(error)")
        }
    }
    
    // MARK: - Gestión de Salidas e Invitaciones (1:1 Android)
    
    public func loadAcceptedOutings() async {
        guard let repo = rutasRepository else { return }
        do {
            let list = try await repo.getAcceptedOutings()
            await MainActor.run {
                self.acceptedOutings = list
            }
        } catch {
            print("❌ [SwiftData] Error cargando salidas aceptadas: \(error)")
        }
    }
    
    public func fetchAvailableOutings() async {
        await MainActor.run {
            self.isLoadingOutings = true
            self.outingsProgressMessage = "Buscando salidas disponibles..."
        }
        
        // 1. Cargar salidas aceptadas locales
        await loadAcceptedOutings()
        
        // 2. Limpieza local automática de salidas pasadas no realizadas
        await cleanupPastUnrealizedOutings()
        
        // 3. Consultar PostgREST
        let email = currentHikerProfile?.email ?? ""
        do {
            let rawList = try await CloudSyncService.shared.fetchAvailableInvitations(
                daysAhead: rangoDiasBusquedaSalidas,
                userEmail: email,
                repository: rutasRepository
            )
            
            // 4. Calcular distancias GPS locales si hay ubicación disponible
            let userLoc = locationTracker.currentLocation
            let updatedList = rawList.map { inv -> OutingInvitation in
                var item = inv
                if let lat = inv.latitud, let lon = inv.longitud, (lat != 0.0 || lon != 0.0), let uLoc = userLoc {
                    let outLoc = CLLocation(latitude: lat, longitude: lon)
                    item.distanciaKmAlUsuario = uLoc.distance(from: outLoc) / 1000.0
                }
                return item
            }
            
            await MainActor.run {
                self.rawAvailableOutings = updatedList
                self.isLoadingOutings = false
                self.outingsProgressMessage = nil
            }
        } catch {
            await MainActor.run {
                self.isLoadingOutings = false
                self.outingsProgressMessage = nil
                self.saveStatusMessage = "No se pudieron obtener salidas de la nube: \(error.localizedDescription)"
            }
        }
    }
    
    public func acceptOuting(_ outing: OutingInvitation) async {
        await MainActor.run {
            self.outingsProgressMessage = "Aceptando salida..."
        }
        
        // 1. Guardar localmente en SwiftData (SDInvitacionAceptada)
        if let repo = rutasRepository {
            try? await repo.saveAcceptedOuting(outing)
        }
        
        // 2. Notificar a PostgREST si es ruta pública
        let email = currentHikerProfile?.email ?? ""
        let phone = currentHikerProfile?.phone ?? ""
        let name = currentHikerProfile?.name ?? ""
        try? await CloudSyncService.shared.registerParticipationInCloud(
            idInvitacion: outing.idInvitacion,
            userEmail: email,
            userPhone: phone,
            userName: name
        )
        
        // 3. Descargar la ruta si no existe localmente (solo para tipo_ruta == "S")
        if outing.tipoRuta == "S" && !outing.idRuta.isEmpty, let repo = rutasRepository {
            let existingRoute = try? await repo.getRoute(byId: outing.idRuta)
            if existingRoute == nil {
                await MainActor.run {
                    self.outingsProgressMessage = "Descargando ruta desde la nube..."
                }
                _ = try? await CloudSyncService.shared.downloadAndSaveRoute(routeId: outing.idRuta, into: repo)
                await loadLocalRoutes()
            }
        }
        
        await loadAcceptedOutings()
        await MainActor.run {
            self.outingsProgressMessage = nil
            self.saveStatusMessage = "Salida aceptada exitosamente."
        }
    }
    
    public func cancelAcceptedOuting(_ outing: OutingInvitation) async {
        await MainActor.run {
            self.outingsProgressMessage = "Cancelando asistencia..."
        }
        
        let email = currentHikerProfile?.email ?? ""
        try? await CloudSyncService.shared.removeParticipationInCloud(
            idInvitacion: outing.idInvitacion,
            userEmail: email
        )
        
        if let repo = rutasRepository {
            try? await repo.deleteAcceptedOuting(byId: outing.idInvitacion)
        }
        
        await loadAcceptedOutings()
        await MainActor.run {
            self.outingsProgressMessage = nil
            self.saveStatusMessage = "Asistencia cancelada."
        }
    }
    
    public func deleteHistoryOuting(_ outing: OutingInvitation) async {
        if let repo = rutasRepository {
            try? await repo.deleteAcceptedOuting(byId: outing.idInvitacion)
        }
        await loadAcceptedOutings()
        await MainActor.run {
            self.saveStatusMessage = "Registro de historial eliminado."
        }
    }
    
    public func registerCooperation(
        for outing: OutingInvitation,
        amount: Double,
        receiptData: Data? = nil
    ) async {
        var updated = outing
        updated.cooperacionRealizada = amount
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        updated.fechaCooperacionRealizada = df.string(from: Date())
        if let receipt = receiptData {
            updated.comprobantePago = receipt
            updated.fechaSubidaComprobante = df.string(from: Date())
        }
        
        if let repo = rutasRepository {
            try? await repo.saveAcceptedOuting(updated)
        }
        await loadAcceptedOutings()
        await MainActor.run {
            self.saveStatusMessage = "Cooperación registrada exitosamente."
        }
    }
    
    /// Limpieza local automática (1:1 Android cleanupPastOutings):
    /// Elimina salidas aceptadas pasadas que no tengan comprobante ni cooperación realizada.
    public func cleanupPastUnrealizedOutings() async {
        guard let repo = rutasRepository else { return }
        do {
            let deletedCount = try await repo.deletePastUnrealizedOutings()
            if deletedCount > 0 {
                print("🧹 [Outings] Se eliminaron localmente \(deletedCount) salidas pasadas no realizadas.")
                await loadAcceptedOutings()
            }
        } catch {
            print("⚠️ [Outings] Error en limpieza automática de salidas: \(error)")
        }
    }
    
    public func selectRouteForTracking(_ route: Route, reversed: Bool = false, showMap: Bool = false) async {
        let pts = (try? await rutasRepository?.getPoints(forRouteId: route.id)) ?? []
        let trs = (try? await rutasRepository?.getTrace(forRouteId: route.id)) ?? []
        await MainActor.run {
            self.activeRoute = route
            let userPhone = self.currentHikerProfile?.phone ?? ""
            let isOwn = route.isOwnRoute(userPhone: userPhone)
            // Si la ruta no pertenece al senderista dueño, es de solo consumo (no se puede modificar)
            self.isRouteConsumptionOnly = !isOwn
            // Por omisión se activa el modo VISOR para ver la ruta (1:1 Android)
            self.activeRole = .visor
            self.isGuidingActive = false
            self.isFollowingUser = false
            self.isVisorReversed = reversed
            self.isVirtualTourActive = false
            self.virtualTourIndex = 0
            self.isVirtualTourPaused = false
            self.recordedPoints = pts
            self.recordedTrace = trs
            self.recordedCoordinates = trs.isEmpty
                ? pts.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
                : trs.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
            if trs.isEmpty {
                self.elevationStats = ElevationStats(
                    elevationGain: route.elevationGain,
                    elevationLoss: route.elevationLoss,
                    climbsCount: route.climbsCount,
                    descentsCount: route.descentsCount
                )
            } else {
                self.elevationStats = RouteStatsCalculator.calculateElevationStats(tracePoints: trs)
            }
            self.recordingState = .stopped
            self.showMapScreen = showMap
            self.isShowingLocalRoutesSheet = false
            self.isShowingVisorOrderDialog = false
            self.pendingRouteForOrderSelection = nil
        }
    }
    
    // MARK: - Iniciar Guía de Ruta con Verificación de Distancia (1:1 Android vs Especificación)
    
    @MainActor
    public func openGoogleMapsDirections(lat: Double, lon: Double, label: String = "Inicio") {
        let googleMapsAppUrl = URL(string: "comgooglemaps://?daddr=\(lat),\(lon)&directionsmode=driving")!
        let googleMapsWebUrl = URL(string: "https://www.google.com/maps/dir/?api=1&destination=\(lat),\(lon)")!
        let appleMapsUrl = URL(string: "maps://?daddr=\(lat),\(lon)")!
        
        if UIApplication.shared.canOpenURL(googleMapsAppUrl) {
            UIApplication.shared.open(googleMapsAppUrl)
        } else if UIApplication.shared.canOpenURL(googleMapsWebUrl) {
            UIApplication.shared.open(googleMapsWebUrl)
        } else {
            UIApplication.shared.open(appleMapsUrl)
        }
    }
    
    @MainActor
    public func startGuideRoute(_ route: Route, toStart: Bool) async {
        let pts = (try? await rutasRepository?.getPoints(forRouteId: route.id)) ?? []
        let trs = (try? await rutasRepository?.getTrace(forRouteId: route.id)) ?? []
        
        let orderedPts = toStart ? Array(pts.reversed()) : pts
        
        // Coordenada del punto de inicio según el sentido seleccionado (Ida vs Retorno)
        let startLat = orderedPts.first?.latitude ?? route.originLatitude
        let startLon = orderedPts.first?.longitude ?? route.originLongitude
        
        #if targetEnvironment(simulator)
        // En el simulador de iOS, si la ubicación del simulador no se configuró y está por omisión
        // en otro país (como San Francisco / Cupertino a > 50km de la ruta en México),
        // simular la ubicación en el inicio de la ruta para permitir la prueba fluida de la guía
        if let userLoc = locationTracker.currentLocation {
            let distFromRoute = userLoc.distance(from: CLLocation(latitude: startLat, longitude: startLon))
            if distFromRoute > 50_000 {
                locationTracker.simulateLocation(latitude: startLat, longitude: startLon)
            }
        } else {
            locationTracker.simulateLocation(latitude: startLat, longitude: startLon)
        }
        #endif
        
        let currentLoc = locationTracker.currentLocation
        
        // Distancia al punto de inicio objetivo
        let distToStartMeters: Double
        if let userLoc = currentLoc {
            distToStartMeters = userLoc.distance(from: CLLocation(latitude: startLat, longitude: startLon))
        } else {
            distToStartMeters = 0.0
        }
        
        // Distancia mínima a cualquiera de los puntos del sendero para orientar al senderista (1:1 Android MainScreen.kt:2704)
        var minDistanceMeters = distToStartMeters
        var closestPoint: RoutePoint? = orderedPts.first
        if let userLoc = currentLoc {
            for pt in pts {
                let ptLoc = CLLocation(latitude: pt.latitude, longitude: pt.longitude)
                let d = userLoc.distance(from: ptLoc)
                if d < minDistanceMeters {
                    minDistanceMeters = d
                    closestPoint = pt
                }
            }
        }
        
        // Siempre se carga la ruta y se posiciona el mapa de la aplicación en el punto donde inicia
        self.activeRoute = route
        let userPhone = self.currentHikerProfile?.phone ?? ""
        self.isRouteConsumptionOnly = !route.isOwnRoute(userPhone: userPhone)
        self.activeRole = .guia
        self.isFollowingUser = false
        self.isVisorReversed = toStart
        self.guideDirectionForward = !toStart
        self.announcedGuideAlertKeys.removeAll()
        self.lastGuideDistanceToTarget = nil
        self.lastGuideTtsTime = Date()
        self.recordedPoints = pts
        self.recordedTrace = trs
        self.recordedCoordinates = trs.isEmpty
            ? pts.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
            : trs.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
        if trs.isEmpty {
            self.elevationStats = ElevationStats(
                elevationGain: route.elevationGain,
                elevationLoss: route.elevationLoss,
                climbsCount: route.climbsCount,
                descentsCount: route.descentsCount
            )
        } else {
            self.elevationStats = RouteStatsCalculator.calculateElevationStats(tracePoints: trs)
        }
        
        let isVeryFarFromTrail = (minDistanceMeters > maxDistanceToStartGuideMeters && currentLoc != nil)
        let selectedInitialTarget: RoutePoint? = isVeryFarFromTrail ? orderedPts.first : (closestPoint ?? orderedPts.first)
        
        // Si el senderista ya está en el sendero o cerca (<= 2km), seguir su ubicación en vivo en el mapa;
        // si está lejos (> 2km), mantener el mapa posicionado en el Punto #1 de la ruta (1:1 Android)
        self.isFollowingUser = !isVeryFarFromTrail
        self.targetGuideWaypoint = selectedInitialTarget
        self.isGuidingActive = true
        if let target = selectedInitialTarget, let idx = pts.firstIndex(where: { $0.id == target.id }) {
            self.guideService.startGuidance(
                currentLocation: currentLoc,
                target: target,
                targetIndex: idx,
                points: pts,
                forward: !toStart
            )
        }
        self.isShowingVisorOrderDialog = false
        self.pendingRouteForOrderSelection = nil
        self.showMapScreen = true
        self.syncBackgroundNavigationMode()
        self.recalculateDopplerFromCurrentLocation()
        
        let destText = toStart ? "el inicio (retorno)" : "el final (ida)"
        let destSpeech = toStart ? "el inicio" : "el final"
        
        // REGLA 1 (1:1 Android MainScreen.kt:2717): Si la distancia es muy grande (> 2.0 km parametrizados):
        // Redirigir a Google Maps para cómo llegar al inicio, dejando el mapa de la app colocado en el punto donde inicia.
        if isVeryFarFromTrail {
            let distKm = minDistanceMeters / 1000.0
            let distStr = String(format: "%.1f", distKm)
            
            self.guidanceStatusMessage = "Está muy lejos del sendero (a \(distStr) km). Acérquese para iniciar. Redirigiendo a Google Maps..."
            self.saveStatusMessage = self.guidanceStatusMessage
            
            openGoogleMapsDirections(lat: startLat, lon: startLon, label: "Inicio de \(route.name)")
        } else {
            if let cp = closestPoint, minDistanceMeters > 50.0 {
                let pointDistStr = RouteStatsCalculator.formatDistanceShort(minDistanceMeters)
                self.guidanceStatusMessage = "Estás a \(pointDistStr) de \(cp.name). Dirígete hacia él para seguir la ruta hacia \(destText)."
                self.saveStatusMessage = self.guidanceStatusMessage
            } else {
                self.guidanceStatusMessage = "Iniciando guía hacia \(destText) del sendero."
                self.saveStatusMessage = self.guidanceStatusMessage
            }
            
            // Locución inicial de Modo Guía con distancia y subida/bajada (1:1 Android GpsTrackingService.kt:1864-1881)
            if isVoiceGuidanceEnabled, let target = selectedInitialTarget {
                let initialTargetMsg: String
                if let userLoc = currentLoc {
                    let tLoc = CLLocation(latitude: target.latitude, longitude: target.longitude)
                    let d = userLoc.distance(from: tLoc)
                    let prevPt = previousPointInGuideOrder(for: target)
                    let delta = RouteStatsCalculator.estimateRemainingElevationToTarget(
                        prevPoint: prevPt,
                        targetPoint: target,
                        currentLocation: userLoc,
                        remainingDistanceMeters: d
                    )
                    let dSpoken = RouteStatsCalculator.formatDistanceSpoken(d)
                    let eSuffix = RouteStatsCalculator.formatElevationSpeechSuffix(delta)
                    initialTargetMsg = "Avance al punto: \(target.name), distancia a caminar \(dSpoken)\(eSuffix)."
                } else {
                    initialTargetMsg = "Avance al punto: \(target.name)."
                }
                TextToSpeechService.shared.speak("Iniciando guía hacia \(destSpeech) del sendero. \(initialTargetMsg)")
            }
        }
    }
    
    private func previousPointInGuideOrder(for target: RoutePoint) -> RoutePoint? {
        guard let curIdx = recordedPoints.firstIndex(where: { $0.id == target.id }) else { return nil }
        let prevIdx = guideDirectionForward ? (curIdx - 1) : (curIdx + 1)
        return (prevIdx >= 0 && prevIdx < recordedPoints.count) ? recordedPoints[prevIdx] : nil
    }
    
    @MainActor
    public func advanceGuideToNextWaypoint() {
        guard let currentTarget = targetGuideWaypoint else { return }
        guard let index = recordedPoints.firstIndex(where: { $0.id == currentTarget.id }) else { return }
        let nextIndex = guideDirectionForward ? (index + 1) : (index - 1)
        
        if nextIndex >= 0 && nextIndex < recordedPoints.count {
            let nextPunto = recordedPoints[nextIndex]
            targetGuideWaypoint = nextPunto
            lastGuideDistanceToTarget = nil
            lastGuideTtsTime = Date()
            
            guideService.advanceToNextWaypoint(
                currentLocation: locationTracker.currentLocation,
                newTarget: nextPunto,
                newTargetIndex: nextIndex,
                points: recordedPoints,
                forward: guideDirectionForward
            )
            HikerWhistlePlayer.shared.playWaypointChime(isFinal: false)
            
            let fromLoc = locationTracker.currentLocation ?? CLLocation(latitude: currentTarget.latitude, longitude: currentTarget.longitude)
            let nextLoc = CLLocation(latitude: nextPunto.latitude, longitude: nextPunto.longitude)
            let segDist = fromLoc.distance(from: nextLoc)
            let segDeltaAlt = RouteStatsCalculator.calculateElevationDeltaMeters(fromAlt: currentTarget.altitude, toAlt: nextPunto.altitude)
                ?? RouteStatsCalculator.estimateRemainingElevationToTarget(
                    prevPoint: currentTarget,
                    targetPoint: nextPunto,
                    currentLocation: locationTracker.currentLocation,
                    remainingDistanceMeters: segDist
                )
            let nextDistSpoken = RouteStatsCalculator.formatDistanceSpoken(segDist)
            let nextElevSuffix = RouteStatsCalculator.formatElevationSpeechSuffix(segDeltaAlt)
            let nextEtaSpoken = HikingGuideService.formatSpokenDuration(guideService.targetEtaSeconds)
            if isVoiceGuidanceEnabled {
                TextToSpeechService.shared.speak("Punto \(currentTarget.name) localizado manualmente. Siguiente destino: \(nextPunto.name), distancia a caminar \(nextDistSpoken)\(nextElevSuffix). Llegarás en \(nextEtaSpoken).")
            }
            recalculateDopplerFromCurrentLocation()
        } else {
            let metaTiming = guideService.evaluateMetaArrival()
            let routeName = activeRoute?.name ?? currentTarget.name
            switch metaTiming {
            case .early(_, let formattedEarly):
                HikerWhistlePlayer.shared.playEarlyArrivalFanfare()
                if isVoiceGuidanceEnabled {
                    TextToSpeechService.shared.speak("¡Felicidades! Has llegado a tu meta final \(formattedEarly) antes de lo estimado, completando la ruta: \(routeName). ¡Excelente ritmo de caminata!")
                }
            case .late(_, let formattedLate):
                HikerWhistlePlayer.shared.playLateArrivalWarningTone()
                let expKmh = String(format: "%.1f", guideService.metaExpectedSpeedKmh)
                let curKmh = String(format: "%.1f", guideService.currentSpeedKmh)
                if isVoiceGuidanceEnabled {
                    TextToSpeechService.shared.speak("Has llegado a tu meta final con \(formattedLate) tarde completando la ruta: \(routeName). Se esperaba una velocidad de \(expKmh) kilómetros por hora y registraste \(curKmh) kilómetros por hora. ¡Buen esfuerzo, a mejorar el ritmo en la próxima!")
                }
            case .onTime:
                HikerWhistlePlayer.shared.playWaypointChime(isFinal: true)
                if isVoiceGuidanceEnabled {
                    TextToSpeechService.shared.speak("Felicidades. Has llegado a tu destino final, completando la ruta: \(routeName).")
                }
            }
            saveStatusMessage = "¡Ruta completada! Destino final alcanzado."
            stopGuiding()
        }
    }
    
    // MARK: - Bucle Continuo de Pitidos Doppler en Bolsillo / Pantalla Apagada (1:1 Android GpsTrackingService.kt:773-785, 862-879)
    
    @MainActor
    private func recalculateDopplerFromCurrentLocation() {
        guard isGuidingActive, activeRole == .guia, let dist = distanceToTargetGuideWaypoint else {
            stopDopplerBeepLoop()
            return
        }
        updateDopplerForDistance(dist)
    }
    
    @MainActor
    private func updateDopplerForDistance(_ distance: Double) {
        guard isGuidingActive, activeRole == .guia, enableDopplerBeeps, !isVoiceGuidanceEnabled else {
            stopDopplerBeepLoop()
            return
        }
        let limitDistance = max(arrivalToleranceMeters + 5.0, Double(alertDistanceMeters))
        if distance <= limitDistance && distance > arrivalToleranceMeters {
            let denom = max(1.0, limitDistance - arrivalToleranceMeters)
            let ratio = min(1.0, max(0.0, (limitDistance - distance) / denom))
            // Modulación lineal de 1500ms (lejos) hasta 150ms (inminente), idéntica a Android
            currentDopplerIntervalMs = Int(1500.0 - ratio * (1500.0 - 150.0))
            startDopplerBeepLoopIfNeeded()
        } else {
            stopDopplerBeepLoop()
        }
    }
    
    @MainActor
    private func startDopplerBeepLoopIfNeeded() {
        guard dopplerLoopTask == nil else { return }
        dopplerLoopTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self = self,
                      self.isGuidingActive,
                      self.activeRole == .guia,
                      self.enableDopplerBeeps,
                      !self.isVoiceGuidanceEnabled,
                      self.currentDopplerIntervalMs > 0 else {
                    break
                }
                HikerWhistlePlayer.shared.playDopplerPip()
                var elapsedMs = 0
                while !Task.isCancelled {
                    let targetMs = max(140, self.currentDopplerIntervalMs)
                    if self.currentDopplerIntervalMs <= 0 || elapsedMs >= targetMs {
                        break
                    }
                    let slice = min(75, targetMs - elapsedMs)
                    try? await Task.sleep(nanoseconds: UInt64(slice) * 1_000_000)
                    elapsedMs += slice
                }
            }
            self?.dopplerLoopTask = nil
        }
    }
    
    @MainActor
    private func stopDopplerBeepLoop() {
        currentDopplerIntervalMs = -1
        dopplerLoopTask?.cancel()
        dopplerLoopTask = nil
    }
    
    /// Motor en tiempo real de Modo Guía con avisos de distancia + subida/bajada (1:1 Android GpsTrackingService.kt:607-840)
    @MainActor
    private func evaluateGuideProgress(latitude: Double, longitude: Double, altitude: Double) {
        guard isGuidingActive, activeRole == .guia, let target = targetGuideWaypoint, !recordedPoints.isEmpty else { return }
        guard let currentIndex = recordedPoints.firstIndex(where: { $0.id == target.id }) else { return }
        
        let userLoc = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
            altitude: altitude,
            horizontalAccuracy: max(5.0, locationTracker.horizontalAccuracy),
            verticalAccuracy: RouteStatsCalculator.hasValidAltitude(altitude) ? 10.0 : -1.0,
            course: locationTracker.currentCourse,
            speed: locationTracker.currentSpeedKmh / 3.6,
            timestamp: Date()
        )
        
        // Actualizar ritmo de caminata y proyecciones ETA en tiempo real
        guideService.updateProgress(
            location: userLoc,
            target: target,
            targetIndex: currentIndex,
            points: recordedPoints,
            forward: guideDirectionForward
        )
        
        let targetLoc = CLLocation(latitude: target.latitude, longitude: target.longitude)
        let distance = userLoc.distance(from: targetLoc)
        let isMovingAway: Bool = {
            if let prevDist = lastGuideDistanceToTarget {
                return distance > prevDist + 3.0
            }
            return false
        }()
        lastGuideDistanceToTarget = distance
        
        // Detectar si el senderista tomó un atajo hacia un punto más adelante en el sentido de la guía
        let aheadIndices: [Int] = guideDirectionForward
            ? Array((currentIndex + 1)..<recordedPoints.count)
            : Array((0..<currentIndex).reversed())
        
        var closestAheadIdx: Int? = nil
        var minAheadDist = Double.greatestFiniteMagnitude
        var minRemainingDist = distance
        for idx in aheadIndices {
            let pt = recordedPoints[idx]
            let d = userLoc.distance(from: CLLocation(latitude: pt.latitude, longitude: pt.longitude))
            if d < minAheadDist {
                minAheadDist = d
                closestAheadIdx = idx
            }
            if d < minRemainingDist {
                minRemainingDist = d
            }
        }
        
        if isMovingAway, let aheadIdx = closestAheadIdx, minAheadDist < distance - 20.0 {
            let nextPoint = recordedPoints[aheadIdx]
            let prevAheadPt = previousPointInGuideOrder(for: nextPoint)
            let nextDeltaAlt = RouteStatsCalculator.estimateRemainingElevationToTarget(
                prevPoint: prevAheadPt,
                targetPoint: nextPoint,
                currentLocation: userLoc,
                remainingDistanceMeters: minAheadDist
            )
            let nextDistSpoken = RouteStatsCalculator.formatDistanceSpoken(minAheadDist)
            let nextElevSuffix = RouteStatsCalculator.formatElevationSpeechSuffix(nextDeltaAlt)
            targetGuideWaypoint = nextPoint
            lastGuideDistanceToTarget = minAheadDist
            updateDopplerForDistance(minAheadDist)
            if isVoiceGuidanceEnabled {
                TextToSpeechService.shared.speak("Parece que tomaste un atajo o desvío. Redirigiendo al punto: \(nextPoint.name), a \(nextDistSpoken)\(nextElevSuffix).")
            }
            return
        }
        
        let prevPt = previousPointInGuideOrder(for: target)
        let remDeltaAlt = RouteStatsCalculator.estimateRemainingElevationToTarget(
            prevPoint: prevPt,
            targetPoint: target,
            currentLocation: userLoc,
            remainingDistanceMeters: distance
        )
        let remElevSuffix = RouteStatsCalculator.formatElevationSpeechSuffix(remDeltaAlt)
        
        // 1. Avisos anticipados de puntos especiales usando Aviso Cerc. parametrizado y 20m con desnivel (1:1 Android GpsTrackingService.kt:638)
        let configuredAlertDist = Double(max(21, alertDistanceMeters))
        if target.estado != 1 {
            let stateInfo = PointStateInfo.forPoint(estado: target.estado, isRouteEnd: target.isRouteEnd, description: target.descriptionText)
            for threshold in [configuredAlertDist, 20.0] {
                if distance <= threshold {
                    let key = "\(target.id)_\(Int(threshold))"
                    if !announcedGuideAlertKeys.contains(key) {
                        announcedGuideAlertKeys.insert(key)
                        let descPart = target.descriptionText.isEmpty ? "" : ". A continuación: \(target.descriptionText)"
                        if threshold == configuredAlertDist {
                            TextToSpeechService.shared.speak("Atención a \(Int(configuredAlertDist)) metros\(remElevSuffix), \(stateInfo.name.lowercased())\(descPart).")
                        } else {
                            TextToSpeechService.shared.speak("Alerta, estás llegando a \(stateInfo.name.lowercased())\(descPart).")
                        }
                        let generator = UINotificationFeedbackGenerator()
                        generator.notificationOccurred(.warning)
                        break
                    }
                }
            }
        }
        
        // Pitidos Doppler continuos de cercanía cuando están activos y la voz guía está silenciada (1:1 Android GpsTrackingService.kt:773-785)
        updateDopplerForDistance(distance)
        
        // 2. Llegada al punto objetivo actual (<= tolerancia parametrizada)
        if distance <= arrivalToleranceMeters {
            stopDopplerBeepLoop()
            let nextIndex = guideDirectionForward ? (currentIndex + 1) : (currentIndex - 1)
            let generator = UINotificationFeedbackGenerator()
            generator.notificationOccurred(.success)
            
            if nextIndex >= 0 && nextIndex < recordedPoints.count {
                let arrivalTiming = guideService.evaluateWaypointArrival()
                let nextPunto = recordedPoints[nextIndex]
                let nextLoc = CLLocation(latitude: nextPunto.latitude, longitude: nextPunto.longitude)
                let segDist = userLoc.distance(from: nextLoc)
                let segDistMeters = Int(segDist.rounded())
                let segDistSpoken = RouteStatsCalculator.formatDistanceSpoken(segDist)
                let segDeltaAlt = RouteStatsCalculator.calculateElevationDeltaMeters(fromAlt: target.altitude, toAlt: nextPunto.altitude)
                    ?? RouteStatsCalculator.estimateRemainingElevationToTarget(
                        prevPoint: target,
                        targetPoint: nextPunto,
                        currentLocation: userLoc,
                        remainingDistanceMeters: segDist
                    )
                let nextElevSuffix = RouteStatsCalculator.formatElevationSpeechSuffix(segDeltaAlt)
                
                // Registrar tramo del nuevo hito objetivo
                guideService.advanceToNextWaypoint(
                    currentLocation: userLoc,
                    newTarget: nextPunto,
                    newTargetIndex: nextIndex,
                    points: recordedPoints,
                    forward: guideDirectionForward
                )
                
                let nextEtaSpoken = HikingGuideService.formatSpokenDuration(guideService.targetEtaSeconds)
                let metaEtaSpoken = HikingGuideService.formatSpokenDuration(guideService.metaEtaSeconds)
                let expKmh = String(format: "%.1f", guideService.targetExpectedSpeedKmh)
                let curKmh = String(format: "%.1f", guideService.currentSpeedKmh)
                
                switch arrivalTiming {
                case .early(_, let formattedEarly):
                    // Requisito 3A: Llegada TEMPRANA (anticipación >= 15 seg) -> Fanfarria Do-Mi-Sol-Do + Felicitación
                    HikerWhistlePlayer.shared.playEarlyArrivalFanfare()
                    if isVoiceGuidanceEnabled {
                        let msg = "¡Llegaste \(formattedEarly) antes al punto \(target.name), felicidades! Siguiente destino: \(nextPunto.name), distancia \(segDistMeters) metros. Llegarás en \(nextEtaSpoken). Tiempo a la meta: \(metaEtaSpoken)."
                        TextToSpeechService.shared.speak(msg)
                    }
                case .late(_, let formattedLate):
                    // Requisito 3B: Llegada TARDÍA (retraso >= 30 seg) -> Tono breve de advertencia + llamado de velocidad
                    HikerWhistlePlayer.shared.playLateArrivalWarningTone()
                    if isVoiceGuidanceEnabled {
                        let msg = "Llegaste \(formattedLate) tarde al punto \(target.name). Se esperaba una velocidad de \(expKmh) kilómetros por hora y traes una velocidad de \(curKmh) kilómetros por hora. ¡Apura el paso! Siguiente destino: \(nextPunto.name), distancia \(segDistMeters) metros. Llegarás en \(nextEtaSpoken). Tiempo a la meta: \(metaEtaSpoken)."
                        TextToSpeechService.shared.speak(msg)
                    }
                case .onTime:
                    // Requisito 3C: Llegada A TIEMPO NORMAL -> Chime estándar de llegada
                    HikerWhistlePlayer.shared.playWaypointChime(isFinal: false)
                    if isVoiceGuidanceEnabled {
                        let nextTargetMsg = "Siguiente destino: \(nextPunto.name), distancia a caminar \(segDistSpoken)\(nextElevSuffix). Llegarás en \(nextEtaSpoken). Tiempo a la meta: \(metaEtaSpoken)."
                        if target.estado == 1 {
                            TextToSpeechService.shared.speak("Llegaste a punto de ruta: \(target.name). \(nextTargetMsg)")
                        } else {
                            let stateInfo = PointStateInfo.forPoint(estado: target.estado, isRouteEnd: target.isRouteEnd, description: target.descriptionText)
                            TextToSpeechService.shared.speak("\(stateInfo.name). \(target.name). \(nextTargetMsg)")
                        }
                    }
                }
                
                targetGuideWaypoint = nextPunto
                lastGuideDistanceToTarget = segDist
                lastGuideTtsTime = Date()
                updateDopplerForDistance(segDist)
            } else {
                // Requisito 4: Llegada a la META FINAL de la ruta
                let metaTiming = guideService.evaluateMetaArrival()
                let routeName = activeRoute?.name ?? target.name
                let expKmh = String(format: "%.1f", guideService.metaExpectedSpeedKmh)
                let curKmh = String(format: "%.1f", guideService.currentSpeedKmh)
                
                switch metaTiming {
                case .early(_, let formattedEarly):
                    // Requisito 4A: Meta anticipada (>= 15s) -> Fanfarria alegre + felicitación
                    HikerWhistlePlayer.shared.playEarlyArrivalFanfare()
                    if isVoiceGuidanceEnabled {
                        TextToSpeechService.shared.speak("¡Felicidades! Has llegado a tu meta final \(formattedEarly) antes de lo estimado, completando la ruta: \(routeName). ¡Excelente ritmo de caminata!")
                    }
                case .late(_, let formattedLate):
                    // Requisito 4B: Meta tardía (>= 30s) -> Tono de aviso + llamada de atención
                    HikerWhistlePlayer.shared.playLateArrivalWarningTone()
                    if isVoiceGuidanceEnabled {
                        TextToSpeechService.shared.speak("Has llegado a tu meta final con \(formattedLate) tarde completando la ruta: \(routeName). Se esperaba una velocidad de \(expKmh) kilómetros por hora y registraste \(curKmh) kilómetros por hora. ¡Buen esfuerzo, a mejorar el ritmo en la próxima!")
                    }
                case .onTime:
                    // Requisito 4C: Meta a tiempo regular
                    HikerWhistlePlayer.shared.playWaypointChime(isFinal: true)
                    if isVoiceGuidanceEnabled {
                        TextToSpeechService.shared.speak("Felicidades. Has llegado a tu meta final completando la ruta: \(routeName). ¡Excelente recorrido!")
                    }
                }
                saveStatusMessage = "¡Ruta completada! Destino final alcanzado."
                stopGuiding()
            }
            return
        }
        
        // 3. Alarma de desvío peligroso (1:1 Android GpsTrackingService.kt:679-696)
        let distPrevToNext: Double = {
            if let p = prevPt {
                return CLLocation(latitude: p.latitude, longitude: p.longitude).distance(from: targetLoc)
            }
            return 0.0
        }()
        let maxAllowedDistance = max(150.0, distPrevToNext + 50.0)
        let now = Date()
        if minRemainingDist > maxAllowedDistance && now.timeIntervalSince(lastGuideOffRouteWarningTime) > 30.0 {
            lastGuideOffRouteWarningTime = now
            TextToSpeechService.shared.speak("Alarma. Te estás alejando peligrosamente de la ruta. Verifica el mapa.")
            return
        }
        
        // 4. Aviso periódico cuando se aleja del punto objetivo incluyendo subida/bajada (1:1 Android líneas 725-745)
        if isVoiceGuidanceEnabled && isMovingAway && now.timeIntervalSince(lastGuideTtsTime) > 20.0 && distance > arrivalToleranceMeters {
            lastGuideTtsTime = now
            if userLoc.course >= 0 && userLoc.speed > 0.5 {
                let targetBearing = Self.bearingDegrees(from: userLoc.coordinate, to: targetLoc.coordinate)
                var relative = targetBearing - userLoc.course
                while relative < -180 { relative += 360 }
                while relative > 180 { relative -= 360 }
                let dirText: String
                if relative >= -22.5 && relative <= 22.5 {
                    dirText = "adelante"
                } else if relative > 22.5 && relative <= 112.5 {
                    dirText = "gira a la derecha"
                } else if relative > 112.5 && relative <= 157.5 {
                    dirText = "da la vuelta a la derecha"
                } else if relative >= -112.5 && relative < -22.5 {
                    dirText = "gira a la izquierda"
                } else if relative >= -157.5 && relative < -112.5 {
                    dirText = "da la vuelta a la izquierda"
                } else {
                    dirText = "da la vuelta"
                }
                TextToSpeechService.shared.speak("A \(Int(distance)) metros\(remElevSuffix), \(dirText).")
            } else {
                TextToSpeechService.shared.speak("Punto a \(Int(distance)) metros\(remElevSuffix).")
            }
        }
    }
    
    private static func bearingDegrees(from start: CLLocationCoordinate2D, to end: CLLocationCoordinate2D) -> Double {
        let lat1 = start.latitude * .pi / 180.0
        let lon1 = start.longitude * .pi / 180.0
        let lat2 = end.latitude * .pi / 180.0
        let lon2 = end.longitude * .pi / 180.0
        let dLon = lon2 - lon1
        let y = sin(dLon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon)
        var brng = atan2(y, x) * 180.0 / .pi
        if brng < 0 { brng += 360.0 }
        return brng
    }
    
    // MARK: - Sincronización Manual con la Nube (1:1 Android)
    
    /// Revisa contra PostgREST si alguna ruta local fue modificada en el servidor (ej. puntos borrados por el administrador
    /// o cierre de ruta en el servidor) y actualiza la copia local en SwiftData (1:1 Android syncUpdatedRoutesFromServer).
    @MainActor
    public func syncUpdatedRoutesFromCloud() async -> [String] {
        guard let repo = rutasRepository, recordingState == .stopped else { return [] }
        let currentRoutes = (try? await repo.getAllRoutes()) ?? availableLocalRoutes
        guard !currentRoutes.isEmpty else { return [] }
        
        let updatedNames = await CloudSyncService.shared.syncUpdatedRoutesFromServer(
            localRoutes: currentRoutes,
            repository: repo
        )
        if !updatedNames.isEmpty {
            await loadLocalRoutes()
            if let activeId = activeRoute?.id,
               let refreshedRoute = try? await repo.getRoute(byId: activeId) {
                await selectRouteForTracking(refreshedRoute, reversed: isVisorReversed, showMap: showMapScreen)
            }
            saveStatusMessage = "Rutas actualizadas desde el servidor: \(updatedNames.joined(separator: ", "))"
        }
        return updatedNames
    }
    
    @MainActor
    public func triggerManualCloudSync() async {
        isSyncingRoutes = true
        defer { isSyncingRoutes = false }
        
        await loadLocalRoutes()
        
        // 1. Primero actualizar rutas locales que hayan sido modificadas por el administrador en el servidor
        let updatedFromServer = await syncUpdatedRoutesFromCloud()
        
        let userPhone = currentHikerProfile?.phone ?? ""
        var syncedAny = !updatedFromServer.isEmpty
        
        for route in availableLocalRoutes where route.isOwnRoute(userPhone: userPhone) {
            let ok = await uploadRouteToCloud(route)
            if ok { syncedAny = true }
        }
        
        if let profile = currentHikerProfile {
            try? await CloudSyncService.shared.syncSenderista(profile: profile)
            syncAgrupacionLogo(idAgrupacion: profile.idAgrupacion)
        }
        
        await loadLocalRoutes()
        
        if !updatedFromServer.isEmpty {
            self.saveStatusMessage = "Rutas actualizadas desde el servidor: \(updatedFromServer.joined(separator: ", "))"
        } else {
            self.saveStatusMessage = syncedAny
                ? "¡Rutas sincronizadas exitosamente con la nube!"
                : "Tus rutas locales ya están actualizadas con la nube."
        }
    }
    
    @MainActor
    public func selectPointForDetail(_ point: RoutePoint) {
        self.selectedPointForDetail = point
    }
    
    @MainActor
    public func nextPointDetail() {
        guard let current = selectedPointForDetail else { return }
        let pts = tourPoints
        if let idx = pts.firstIndex(where: { $0.id == current.id }), idx < pts.count - 1 {
            selectedPointForDetail = pts[idx + 1]
        }
    }
    
    @MainActor
    public func previousPointDetail() {
        guard let current = selectedPointForDetail else { return }
        let pts = tourPoints
        if let idx = pts.firstIndex(where: { $0.id == current.id }), idx > 0 {
            selectedPointForDetail = pts[idx - 1]
        }
    }
    
    @MainActor
    public func clearActiveRoute() {
        stopVirtualTour()
        stopGuiding()
        self.activeRoute = nil
        self.isRouteConsumptionOnly = false
        if self.activeRole == .registrar {
            self.activeRole = .visor
        }
        self.recordedPoints = []
        self.recordedTrace = []
        self.recordedCoordinates = []
        self.totalDistanceMeters = 0.0
        self.elevationStats = ElevationStats()
        self.recordingState = .stopped
        self.syncBackgroundNavigationMode()
    }
    
    // MARK: - Motor de Recorrido Virtual / Simulación (1:1 Android)
    
    @MainActor
    public func startVirtualTour() {
        guard activeRole == .visor else {
            print("⚠️ [VirtualTour] La simulación de recorrido (Play) es exclusiva de modo visor. Rol actual: \(activeRole)")
            return
        }
        guard !recordedPoints.isEmpty else { return }
        virtualTourTask?.cancel()
        isFollowingUser = false
        isVirtualTourActive = true
        isVirtualTourPaused = false
        virtualTourIndex = 0
        showVirtualTourPhotoCard = true
        showMapScreen = true // Mostrar el mapa posicionado en el punto de inicio de la simulación
        stepVirtualTour()
    }
    
    @MainActor
    public func togglePauseVirtualTour() {
        guard activeRole == .visor else { return }
        if !isVirtualTourActive {
            startVirtualTour()
            return
        }
        isVirtualTourPaused.toggle()
        if isVirtualTourPaused {
            virtualTourTask?.cancel()
            TextToSpeechService.shared.stop()
        } else {
            stepVirtualTour()
        }
    }
    
    @MainActor
    public func stopVirtualTour() {
        virtualTourTask?.cancel()
        virtualTourTask = nil
        isVirtualTourActive = false
        isVirtualTourPaused = false
        virtualTourIndex = 0
        TextToSpeechService.shared.stop()
    }
    
    @MainActor
    public func nextVirtualTourPoint() {
        virtualTourTask?.cancel()
        TextToSpeechService.shared.stop()
        let pts = tourPoints
        if virtualTourIndex < pts.count - 1 {
            virtualTourIndex += 1
            stepVirtualTour()
        } else {
            TextToSpeechService.shared.speak("Has completado el recorrido virtual.") { [weak self] in
                self?.stopVirtualTour()
            }
        }
    }
    
    @MainActor
    public func previousVirtualTourPoint() {
        virtualTourTask?.cancel()
        TextToSpeechService.shared.stop()
        if virtualTourIndex > 0 {
            virtualTourIndex -= 1
            stepVirtualTour()
        }
    }
    
    @MainActor
    public func stepVirtualTour() {
        guard isVirtualTourActive, !isVirtualTourPaused else { return }
        let pts = tourPoints
        guard virtualTourIndex < pts.count else {
            TextToSpeechService.shared.speak("Recorrido virtual completado. Has llegado al final de la ruta.") { [weak self] in
                self?.stopVirtualTour()
            }
            return
        }
        
        let currentPoint = pts[virtualTourIndex]
        let nextPoint = (virtualTourIndex < pts.count - 1) ? pts[virtualTourIndex + 1] : nil
        
        // Calcular distancia y subida/bajada respecto al punto actual hacia el siguiente (1:1 Android MainScreen.kt:499-523)
        let nextStepSpeech: String?
        if let next = nextPoint {
            let loc1 = CLLocation(latitude: currentPoint.latitude, longitude: currentPoint.longitude)
            let loc2 = CLLocation(latitude: next.latitude, longitude: next.longitude)
            let d = loc1.distance(from: loc2)
            let deltaAlt = RouteStatsCalculator.calculateElevationDeltaMeters(fromAlt: currentPoint.altitude, toAlt: next.altitude)
            nextStepSpeech = RouteStatsCalculator.formatNextPointSimulationSpeech(distanceMeters: d, deltaMeters: deltaAlt)
        } else {
            nextStepSpeech = nil
        }
        
        let stateInfo = PointStateInfo.forPoint(estado: currentPoint.estado, isRouteEnd: currentPoint.isRouteEnd, description: currentPoint.descriptionText)
        let isNormalPoint = (currentPoint.estado == 1 || stateInfo.name.lowercased() == "punto normal") && !currentPoint.isRouteEnd
        
        // Construir locución descriptiva SIN decir la altitud absoluta del punto, solo lo que sube o baja al siguiente punto
        var speech = "Punto \(virtualTourIndex + 1) de \(pts.count). "
        if !isNormalPoint {
            speech += "Tipo: \(stateInfo.name). "
        }
        if !currentPoint.descriptionText.isEmpty {
            speech += "Descripción: \(currentPoint.descriptionText). "
        }
        if let nextStepSpeech = nextStepSpeech {
            speech += nextStepSpeech
        } else {
            speech += "Este es el último punto del recorrido."
        }
        
        // Locución en español
        TextToSpeechService.shared.speak(speech) { [weak self] in
            guard let self = self, self.isVirtualTourActive, !self.isVirtualTourPaused else { return }
            // Pausa de cortesía para visualizar el mapa y la foto antes de avanzar al siguiente punto
            self.virtualTourTask = Task {
                try? await Task.sleep(nanoseconds: 3_500_000_000)
                guard !Task.isCancelled, self.isVirtualTourActive, !self.isVirtualTourPaused else { return }
                await MainActor.run {
                    if self.virtualTourIndex < pts.count - 1 {
                        self.virtualTourIndex += 1
                        self.stepVirtualTour()
                    } else {
                        self.stopVirtualTour()
                    }
                }
            }
        }
    }
    
    // MARK: - Privacidad de Ruta Propia (Pública / Privada + Clave 1:1 Android RutaDetailDialog)
    
    @MainActor
    public func updateActiveRoutePrivacy(isPublic: Bool) async {
        guard var route = activeRoute else { return }
        let userPhone = currentHikerProfile?.phone ?? ""
        guard route.isOwnRoute(userPhone: userPhone) else { return }
        
        if !isPublic {
            let maxLimit = currentHikerProfile?.maxPrivadas ?? 3
            if let allRoutes = try? await rutasRepository?.getAllRoutes() {
                let privateCount = allRoutes.filter { !$0.isPublic && $0.id != route.id && $0.isOwnRoute(userPhone: userPhone) }.count
                if privateCount >= maxLimit {
                    saveStatusMessage = "Límite alcanzado: Sólo puedes tener un máximo de \(maxLimit) rutas no públicas."
                    return
                }
            }
            if route.accessCode.isEmpty {
                let allowed = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
                route.accessCode = String((0..<5).compactMap { _ in allowed.randomElement() })
            }
            route.isPublic = false
        } else {
            route.isPublic = true
        }
        
        self.activeRoute = route
        if let idx = availableLocalRoutes.firstIndex(where: { $0.id == route.id }) {
            availableLocalRoutes[idx] = route
        }
        
        if let repo = rutasRepository {
            try? await repo.save(route: route)
            if let profile = currentHikerProfile {
                let routeId = route.id
                Task.detached(priority: .background) {
                    try? await CloudSyncService.shared.uploadRouteToCloud(
                        routeId: routeId,
                        from: repo,
                        creator: profile
                    )
                }
            }
        }
    }
}
