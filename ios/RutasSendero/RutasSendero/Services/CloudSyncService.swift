//
//  CloudSyncService.swift
//  RutasSendero
//
//  Servicio de sincronización con la nube (PostgREST en Render).
//  Descarga el catálogo de rutas públicas y comunitarias,
//  descifra el payload cifrado con AES-256 GCM usando CryptoKit
//  e importa la ruta, puntos e hitos directamente a SwiftData local.
//

import Foundation
import CryptoKit
import UIKit

public struct CloudRouteSummary: Identifiable, Sendable {
    public let id: String
    public let name: String
    public let date: String
    public let creatorName: String
    public let creatorEmail: String
    public let creatorPhone: String
    public let distanceGpsMeters: Double
    public let descriptionText: String
    public let originLatitude: Double
    public let originLongitude: Double
    public let isPublic: Bool
    public let code: String
    
    public var formattedDistanceKm: String {
        String(format: "%.2f km", distanceGpsMeters / 1000.0)
    }
}

public final class CloudSyncService: @unchecked Sendable {
    public static let shared = CloudSyncService()
    
    private let baseUrl = "https://postgrest-latest-09dh.onrender.com"
    
    // Clave AES-256 precompartida (32 bytes) 1:1 con Android CryptoUtils
    private let secretKeyBytes: [UInt8] = [
        0x5F, 0x2A, 0x1E, 0x7D, 0x4C, 0x3B, 0x0A, 0x7E,
        0x12, 0x5D, 0x4E, 0x3F, 0x2C, 0x1B, 0x0A, 0x6E,
        0x78, 0x69, 0x5A, 0x4B, 0x3C, 0x2D, 0x1E, 0x0F,
        0x7E, 0x6F, 0x5D, 0x4C, 0x3B, 0x2A, 0x19, 0x08
    ]
    
    // MARK: - Autenticación JWT (HS256) 1:1 con Android JwtManager
    private let jwtSecret = "mi_clave_secreta_super_segura_rutas_sendero_2026"
    
    public func generateJwtToken(
        email: String = "senderista@rutassendero.com",
        telefono: String = "",
        rol: String = "S",
        idAgrupacion: String? = nil,
        validityDays: Int = 365
    ) -> String {
        let cleanEmail = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanTelefono = telefono.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanRol = rol.trimmingCharacters(in: .whitespacesAndNewlines).uppercased().isEmpty ? "S" : rol.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        
        let headerObj: [String: Any] = [
            "alg": "HS256",
            "typ": "JWT"
        ]
        
        let nowSeconds = Int64(Date().timeIntervalSince1970)
        let expSeconds = nowSeconds + Int64(validityDays * 24 * 60 * 60)
        
        var payloadObj: [String: Any] = [
            "role": "senderista",
            "rol": cleanRol,
            "email": cleanEmail,
            "iat": nowSeconds,
            "exp": expSeconds
        ]
        if !cleanTelefono.isEmpty {
            payloadObj["telefono"] = cleanTelefono
        }
        if let idAgru = idAgrupacion?.trimmingCharacters(in: .whitespacesAndNewlines), !idAgru.isEmpty, idAgru != "@&" {
            payloadObj["id_agrupacion"] = idAgru
        }
        
        guard let headerData = try? JSONSerialization.data(withJSONObject: headerObj),
              let payloadData = try? JSONSerialization.data(withJSONObject: payloadObj) else {
            return ""
        }
        
        let headerBase64 = base64UrlEncode(headerData)
        let payloadBase64 = base64UrlEncode(payloadData)
        let signingInput = "\(headerBase64).\(payloadBase64)"
        
        let symmetricKey = SymmetricKey(data: Data(jwtSecret.utf8))
        let signature = HMAC<SHA256>.authenticationCode(for: Data(signingInput.utf8), using: symmetricKey)
        let signatureBase64 = base64UrlEncode(Data(signature))
        
        return "\(signingInput).\(signatureBase64)"
    }
    
    private func base64UrlEncode(_ data: Data) -> String {
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: "="))
    }
    
    // MARK: - Ejecución con Degradación Transparente a Modo Anónimo (1:1 Android)
    private let lock = NSLock()
    private var _isJwtSupportedByServer = false
    private var _lastJwtCheckTime: TimeInterval = 0
    
    private func shouldAttemptJwt() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if _isJwtSupportedByServer { return true }
        let now = Date().timeIntervalSince1970
        return (now - _lastJwtCheckTime > 300)
    }
    
    private func markJwtFailed() {
        lock.lock()
        _isJwtSupportedByServer = false
        _lastJwtCheckTime = Date().timeIntervalSince1970
        lock.unlock()
    }
    
    private func markJwtSuccess() {
        lock.lock()
        _isJwtSupportedByServer = true
        lock.unlock()
    }
    
    private func isJwtSecretMissingError(statusCode: Int, body: String) -> Bool {
        return (statusCode == 500 || statusCode == 401) && (
            body.localizedCaseInsensitiveContains("Server lacks JWT secret") ||
            body.localizedCaseInsensitiveContains("PGRST300") ||
            body.localizedCaseInsensitiveContains("JWT secret not found") ||
            body.localizedCaseInsensitiveContains("secret not found")
        )
    }
    
    public func executeGet(url: URL, token: String? = nil) async throws -> (Data, HTTPURLResponse) {
        func buildRequest(useToken: Bool) -> URLRequest {
            var req = URLRequest(url: url)
            req.timeoutInterval = 20
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            if useToken {
                let jwt = token ?? generateJwtToken()
                req.setValue("Bearer \(jwt)", forHTTPHeaderField: "Authorization")
            }
            return req
        }
        
        let tryJwt = shouldAttemptJwt()
        let initialReq = buildRequest(useToken: tryJwt)
        let (data, response) = try await URLSession.shared.data(for: initialReq)
        let httpResponse = response as? HTTPURLResponse ?? HTTPURLResponse()
        let bodyStr = String(data: data, encoding: .utf8) ?? ""
        
        if tryJwt && isJwtSecretMissingError(statusCode: httpResponse.statusCode, body: bodyStr) {
            print("⚠️ [CloudSync] Servidor PostgREST sin PGRST_JWT_SECRET. Degradando de forma transparente a modo anónimo (1:1 Android)...")
            markJwtFailed()
            let (anonData, anonResponse) = try await URLSession.shared.data(for: buildRequest(useToken: false))
            guard let anonHttp = anonResponse as? HTTPURLResponse else {
                throw URLError(.badServerResponse)
            }
            return (anonData, anonHttp)
        }
        
        if tryJwt && (200...299).contains(httpResponse.statusCode) {
            markJwtSuccess()
        }
        return (data, httpResponse)
    }
    
    public func executePost(url: URL, body: Data, prefer: String? = nil, token: String? = nil) async throws -> (Data, HTTPURLResponse) {
        func buildRequest(useToken: Bool) -> URLRequest {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 25
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if let p = prefer {
                req.setValue(p, forHTTPHeaderField: "Prefer")
            }
            if useToken {
                let jwt = token ?? generateJwtToken()
                req.setValue("Bearer \(jwt)", forHTTPHeaderField: "Authorization")
            }
            req.httpBody = body
            return req
        }
        
        let tryJwt = shouldAttemptJwt()
        let initialReq = buildRequest(useToken: tryJwt)
        let (data, response) = try await URLSession.shared.data(for: initialReq)
        let httpResponse = response as? HTTPURLResponse ?? HTTPURLResponse()
        let bodyStr = String(data: data, encoding: .utf8) ?? ""
        
        if tryJwt && isJwtSecretMissingError(statusCode: httpResponse.statusCode, body: bodyStr) {
            print("⚠️ [CloudSync] Servidor PostgREST sin PGRST_JWT_SECRET. Reintentando POST en modo anónimo (1:1 Android)...")
            markJwtFailed()
            let (anonData, anonResponse) = try await URLSession.shared.data(for: buildRequest(useToken: false))
            guard let anonHttp = anonResponse as? HTTPURLResponse else {
                throw URLError(.badServerResponse)
            }
            return (anonData, anonHttp)
        }
        
        if tryJwt && (200...299).contains(httpResponse.statusCode) {
            markJwtSuccess()
        }
        return (data, httpResponse)
    }
    
    public func executeDelete(url: URL, token: String? = nil) async throws -> (Data, HTTPURLResponse) {
        func buildRequest(useToken: Bool) -> URLRequest {
            var req = URLRequest(url: url)
            req.httpMethod = "DELETE"
            req.timeoutInterval = 25
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            if useToken {
                let jwt = token ?? generateJwtToken()
                req.setValue("Bearer \(jwt)", forHTTPHeaderField: "Authorization")
            }
            return req
        }
        
        let tryJwt = shouldAttemptJwt()
        let initialReq = buildRequest(useToken: tryJwt)
        let (data, response) = try await URLSession.shared.data(for: initialReq)
        let httpResponse = response as? HTTPURLResponse ?? HTTPURLResponse()
        let bodyStr = String(data: data, encoding: .utf8) ?? ""
        
        if tryJwt && isJwtSecretMissingError(statusCode: httpResponse.statusCode, body: bodyStr) {
            markJwtFailed()
            let (anonData, anonResponse) = try await URLSession.shared.data(for: buildRequest(useToken: false))
            guard let anonHttp = anonResponse as? HTTPURLResponse else {
                throw URLError(.badServerResponse)
            }
            return (anonData, anonHttp)
        }
        
        if tryJwt && (200...299).contains(httpResponse.statusCode) {
            markJwtSuccess()
        }
        return (data, httpResponse)
    }

    // MARK: - Descargar Agrupaciones de PostgREST
    public func fetchAgrupaciones() async -> [Agrupacion] {
        let primaryEndpoint = "\(baseUrl)/agrupaciones?select=id_agrupacion,nombre,frase&order=nombre.asc"
        let fallbackEndpoint = "\(baseUrl)/agrupaciones?select=id_agrupacion,nombre&order=nombre.asc"
        guard let primaryUrl = URL(string: primaryEndpoint) else {
            return Agrupacion.defaultAgrupaciones
        }
        
        do {
            var (data, httpResponse) = try await executeGet(url: primaryUrl)
            if !(200...299).contains(httpResponse.statusCode),
               let fallbackUrl = URL(string: fallbackEndpoint) {
                (data, httpResponse) = try await executeGet(url: fallbackUrl)
            }
            guard (200...299).contains(httpResponse.statusCode) else {
                return Agrupacion.defaultAgrupaciones
            }
            guard let list = try JSONSerialization.jsonObject(with: data) as? [[String: Any]], !list.isEmpty else {
                return Agrupacion.defaultAgrupaciones
            }
            
            var agrupaciones: [Agrupacion] = []
            for item in list {
                let id = (item["id_agrupacion"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let nombre = (item["nombre"] as? String ?? id).trimmingCharacters(in: .whitespacesAndNewlines)
                let rawFrase = (item["frase"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let frase = (rawFrase?.isEmpty == false) ? rawFrase : nil
                if !id.isEmpty {
                    agrupaciones.append(Agrupacion(idAgrupacion: id, nombre: nombre, frase: frase))
                }
            }
            return agrupaciones.isEmpty ? Agrupacion.defaultAgrupaciones : agrupaciones
        } catch {
            print("⚠️ [CloudSync] Error descargando agrupaciones: \(error.localizedDescription). Usando predeterminadas.")
            return Agrupacion.defaultAgrupaciones
        }
    }
    
    // MARK: - Descargar Frase de Agrupación de PostgREST
    public func fetchAgrupacionFrase(idAgrupacion: String) async -> (fetched: Bool, frase: String?) {
        let cleanId = idAgrupacion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty, cleanId != "@&",
              let encodedId = cleanId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "\(baseUrl)/agrupaciones?select=id_agrupacion,frase&id_agrupacion=eq.\(encodedId)") else {
            return (false, nil)
        }
        
        do {
            let token = generateJwtToken(idAgrupacion: cleanId)
            let (data, httpResponse) = try await executeGet(url: url, token: token)
            guard (200...299).contains(httpResponse.statusCode) else {
                return (false, nil)
            }
            guard let list = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                return (false, nil)
            }
            let rawFrase = (list.first?["frase"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanFrase = (rawFrase?.isEmpty == false) ? rawFrase : nil
            return (true, cleanFrase)
        } catch {
            print("⚠️ [CloudSync] Error descargando frase para agrupación \(cleanId): \(error.localizedDescription)")
            return (false, nil)
        }
    }
    
    // MARK: - Descargar Logo de Agrupación de PostgREST
    public func fetchAgrupacionLogo(idAgrupacion: String) async -> Data? {
        let cleanId = idAgrupacion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty, cleanId != "@&",
              let encodedId = cleanId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "\(baseUrl)/agrupaciones?select=id_agrupacion,logo&id_agrupacion=eq.\(encodedId)") else {
            return nil
        }
        
        do {
            let token = generateJwtToken(idAgrupacion: cleanId)
            let (data, httpResponse) = try await executeGet(url: url, token: token)
            guard (200...299).contains(httpResponse.statusCode) else {
                return nil
            }
            guard let list = try JSONSerialization.jsonObject(with: data) as? [[String: Any]],
                  let first = list.first,
                  let rawLogo = first["logo"] as? String else {
                return nil
            }
            
            return parseLogoBytes(rawLogo)
        } catch {
            print("⚠️ [CloudSync] Error descargando logo para agrupación \(cleanId): \(error.localizedDescription)")
            return nil
        }
    }
    
    private func parseLogoBytes(_ raw: String) -> Data? {
        var clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty || clean.lowercased() == "null" { return nil }
        
        if clean.hasPrefix("\"") && clean.hasSuffix("\"") && clean.count >= 2 {
            clean = String(clean.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        
        // Formato PostgreSQL hex: \x... o 0x...
        if clean.hasPrefix("\\x") || clean.hasPrefix("\\X") {
            let hexStr = String(clean.dropFirst(2))
            return decodeHex(hexStr)
        } else if clean.hasPrefix("0x") || clean.hasPrefix("0X") {
            let hexStr = String(clean.dropFirst(2))
            return decodeHex(hexStr)
        } else if let b64Data = Data(base64Encoded: clean) {
            return b64Data
        }
        return nil
    }
    
    private func decodeHex(_ hex: String) -> Data? {
        let utf8 = Array(hex.utf8)
        guard utf8.count >= 2 else { return nil }
        var data = Data(capacity: utf8.count / 2)
        
        func hexVal(_ byte: UInt8) -> UInt8? {
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"):
                return byte - UInt8(ascii: "0")
            case UInt8(ascii: "a")...UInt8(ascii: "f"):
                return byte - UInt8(ascii: "a") + 10
            case UInt8(ascii: "A")...UInt8(ascii: "F"):
                return byte - UInt8(ascii: "A") + 10
            default:
                return nil
            }
        }
        
        var i = 0
        if utf8.count % 2 != 0 {
            if let v = hexVal(utf8[0]) {
                data.append(v)
            }
            i = 1
        }
        
        while i + 1 < utf8.count {
            guard let high = hexVal(utf8[i]), let low = hexVal(utf8[i + 1]) else {
                return nil
            }
            data.append((high << 4) | low)
            i += 2
        }
        return data.isEmpty ? nil : data
    }
    
    // MARK: - Auto-Recuperación de Senderista por Email
    public func fetchSenderistaByEmail(email: String) async throws -> HikerProfile? {
        let cleanEmail = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let encodedEmail = cleanEmail.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "\(baseUrl)/senderistas?email=eq.\(encodedEmail)&limit=1") else {
            return nil
        }
        
        let token = generateJwtToken(email: cleanEmail)
        let (data, httpResponse) = try await executeGet(url: url, token: token)
        guard (200...299).contains(httpResponse.statusCode) else {
            return nil
        }
        guard let array = try JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              let obj = array.first else {
            return nil
        }
        
        return mapJsonToProfile(obj)
    }
    
    // MARK: - Generación de id_beacon Único (1:1 Android CloudSyncManager.generateUniqueBeaconId)
    public func generateUniqueBeaconId() async -> String {
        for _ in 0..<10 {
            var bytes = [UInt8](repeating: 0, count: 6)
            for i in 0..<6 {
                bytes[i] = UInt8.random(in: 0...255)
            }
            let candidate = bytes.map { String(format: "%02x", $0) }.joined()
            if await fetchSenderistaByBeaconId(idBeacon: candidate) == nil {
                return candidate
            }
        }
        return String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)).lowercased()
    }
    
    // MARK: - Consulta de Senderista por Baliza BLE
    public func fetchSenderistaByBeaconId(idBeacon: String) async -> HikerProfile? {
        let cleanBeacon = idBeacon.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleanBeacon.isEmpty,
              let encoded = cleanBeacon.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "\(baseUrl)/senderistas?id_beacon=eq.\(encoded)&limit=1") else {
            return nil
        }
        
        do {
            let (data, httpResponse) = try await executeGet(url: url)
            guard (200...299).contains(httpResponse.statusCode) else {
                return nil
            }
            guard let array = try JSONSerialization.jsonObject(with: data) as? [[String: Any]],
                  let obj = array.first else {
                return nil
            }
            return mapJsonToProfile(obj)
        } catch {
            print("⚠️ [CloudSync] Error al buscar senderista por baliza BLE \(cleanBeacon): \(error.localizedDescription)")
            return nil
        }
    }
    
    private func mapJsonToProfile(_ obj: [String: Any]) -> HikerProfile {
        let email = obj["email"] as? String ?? ""
        let rolRaw = (obj["rol"] as? String ?? "S").trimmingCharacters(in: .whitespacesAndNewlines)
        let rol = rolRaw.isEmpty ? "S" : rolRaw.uppercased()
        let telefono = obj["telefono"] as? String ?? ""
        let nombre = obj["nombre"] as? String ?? ""
        let sexo = obj["sexo"] as? String ?? "M"
        
        let rawDob = obj["fecha_nacimiento"] as? String ?? "2000-01-01"
        var formattedDob = rawDob
        let dfIn = DateFormatter()
        dfIn.dateFormat = "yyyy-MM-dd"
        dfIn.locale = Locale(identifier: "en_US_POSIX")
        if let d = dfIn.date(from: rawDob) {
            let dfOut = DateFormatter()
            dfOut.dateFormat = "dd/MM/yyyy"
            dfOut.locale = Locale(identifier: "en_US_POSIX")
            formattedDob = dfOut.string(from: d)
        }
        
        let aQuienes = obj["a_quienes_avisar"] as? String ?? "Familia"
        let tel1 = obj["a_quien_avisar_telefono1"] as? String ?? ""
        let tel2 = obj["a_quien_avisar_telefono2"] as? String
        
        let tieneEnf = (obj["tiene_enfermedad_cronica"] as? String) == "S"
        let enf1 = obj["enfermedad_cronica1"] as? String
        let enf2 = obj["enfermedad_cronica2"] as? String
        let tieneAuto = (obj["tiene_auto"] as? String) == "S"
        let direccion = obj["direccion"] as? String
        let llevaMascota = (obj["lleva_mascota"] as? String) == "S"
        let alergias = obj["alergias"] as? String
        let tipoSangre = obj["tipo_sangre"] as? String
        let seguro = obj["seguro_medico"] as? String
        let nivel = obj["nivel_senderista"] as? String ?? "principiante"
        let beacon = obj["id_beacon"] as? String
        let defaultMinLong = RoleHierarchy.canCreateRoutes(rol)
            ? RoleHierarchy.minDistanciaKmDefaultGuia
            : RoleHierarchy.minDistanciaKmSenderista
        let minLong = obj["minimo_longitud"] as? Double ?? defaultMinLong
        let codigoConfianza = obj["codigo_confianza"] as? String
        let peso = obj["peso"] as? Double ?? 70.0
        let idAgrupacion = obj["id_agrupacion"] as? String
        let maxPriv = obj["max_privadas"] as? Int ?? 3
        let consTerminos = obj["consentimiento_terminos"] as? Bool ?? true
        let consFicha = obj["consentimiento_ficha_medica"] as? Bool ?? true
        let consGps = obj["consentimiento_gps_multimedia"] as? Bool ?? true
        let timeUtc = (obj["timestamp_consentimiento_utc"] as? NSNumber)?.int64Value
        
        return HikerProfile(
            email: email,
            name: nombre,
            phone: telefono,
            role: rol,
            sexo: sexo,
            fechaNacimiento: formattedDob,
            idAgrupacion: idAgrupacion,
            codigoConfianza: codigoConfianza,
            beaconId: beacon,
            experienceLevel: nivel,
            bloodType: tipoSangre,
            contactName: aQuienes,
            emergencyPhone1: tel1,
            emergencyPhone2: tel2,
            weightKg: peso,
            tieneEnfermedadCronica: tieneEnf,
            enfermedadCronica1: enf1,
            enfermedadCronica2: enf2,
            tieneAuto: tieneAuto,
            direccion: direccion,
            llevaMascota: llevaMascota,
            alergias: alergias,
            seguroMedico: seguro,
            minimoLongitud: minLong,
            maxPrivadas: maxPriv,
            consentimientoTerminos: consTerminos,
            consentimientoFichaMedica: consFicha,
            consentimientoGpsMultimedia: consGps,
            timestampConsentimientoUtc: timeUtc
        )
    }
    
    // MARK: - Upsert de Senderista en PostgREST
    public func syncSenderista(profile: HikerProfile) async throws {
        let endpoint = "\(baseUrl)/senderistas"
        guard let url = URL(string: endpoint) else {
            throw URLError(.badURL)
        }
        
        let token = generateJwtToken(
            email: profile.email,
            telefono: profile.phone,
            rol: profile.role,
            idAgrupacion: profile.idAgrupacion
        )
        
        var formattedDob = "2000-01-01"
        let cleanDob = profile.fechaNacimiento.trimmingCharacters(in: .whitespacesAndNewlines)
        for fmt in ["dd/MM/yyyy", "yyyy-MM-dd", "yyyy/MM/dd"] {
            let df = DateFormatter()
            df.dateFormat = fmt
            df.locale = Locale(identifier: "en_US_POSIX")
            if let d = df.date(from: cleanDob) {
                let dfOut = DateFormatter()
                dfOut.dateFormat = "yyyy-MM-dd"
                dfOut.locale = Locale(identifier: "en_US_POSIX")
                formattedDob = dfOut.string(from: d)
                break
            }
        }
        
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let fupdateIso = isoFormatter.string(from: Date())
        
        var payload: [String: Any] = [
            "email": profile.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            "rol": profile.role.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
            "telefono": profile.phone.trimmingCharacters(in: .whitespacesAndNewlines),
            "nombre": profile.name.trimmingCharacters(in: .whitespacesAndNewlines),
            "sexo": profile.sexo,
            "fecha_nacimiento": formattedDob,
            "a_quienes_avisar": profile.contactName.trimmingCharacters(in: .whitespacesAndNewlines),
            "a_quien_avisar_telefono1": profile.emergencyPhone1.trimmingCharacters(in: .whitespacesAndNewlines),
            "tiene_enfermedad_cronica": profile.tieneEnfermedadCronica ? "S" : "N",
            "tiene_auto": profile.tieneAuto ? "S" : "N",
            "lleva_mascota": profile.llevaMascota ? "S" : "N",
            "nivel_senderista": profile.experienceLevel,
            "fupdate": fupdateIso,
            "minimo_longitud": profile.minimoLongitud,
            "bloqueado": false,
            "consentimiento_terminos": profile.consentimientoTerminos,
            "consentimiento_ficha_medica": profile.consentimientoFichaMedica,
            "consentimiento_gps_multimedia": profile.consentimientoGpsMultimedia,
            "max_privadas": profile.maxPrivadas,
            "peso": profile.weightKg
        ]
        
        if let p2 = profile.emergencyPhone2?.trimmingCharacters(in: .whitespacesAndNewlines), !p2.isEmpty {
            payload["a_quien_avisar_telefono2"] = p2
        } else {
            payload["a_quien_avisar_telefono2"] = NSNull()
        }
        
        if profile.tieneEnfermedadCronica, let e1 = profile.enfermedadCronica1?.trimmingCharacters(in: .whitespacesAndNewlines), !e1.isEmpty {
            payload["enfermedad_cronica1"] = e1
        } else {
            payload["enfermedad_cronica1"] = NSNull()
        }
        
        if profile.tieneEnfermedadCronica, let e2 = profile.enfermedadCronica2?.trimmingCharacters(in: .whitespacesAndNewlines), !e2.isEmpty {
            payload["enfermedad_cronica2"] = e2
        } else {
            payload["enfermedad_cronica2"] = NSNull()
        }
        
        if let dir = profile.direccion?.trimmingCharacters(in: .whitespacesAndNewlines), !dir.isEmpty {
            payload["direccion"] = dir
        } else {
            payload["direccion"] = NSNull()
        }
        
        if let alg = profile.alergias?.trimmingCharacters(in: .whitespacesAndNewlines), !alg.isEmpty {
            payload["alergias"] = alg
        } else {
            payload["alergias"] = NSNull()
        }
        
        if let ts = profile.bloodType?.trimmingCharacters(in: .whitespacesAndNewlines), !ts.isEmpty, ts != "No especificado" {
            payload["tipo_sangre"] = ts
        } else {
            payload["tipo_sangre"] = NSNull()
        }
        
        if let seg = profile.seguroMedico?.trimmingCharacters(in: .whitespacesAndNewlines), !seg.isEmpty {
            payload["seguro_medico"] = seg
        } else {
            payload["seguro_medico"] = NSNull()
        }
        
        if let bid = profile.beaconId?.trimmingCharacters(in: .whitespacesAndNewlines), !bid.isEmpty {
            payload["id_beacon"] = bid
        } else {
            payload["id_beacon"] = NSNull()
        }
        
        if let agru = profile.idAgrupacion?.trimmingCharacters(in: .whitespacesAndNewlines), !agru.isEmpty, agru != "@&" {
            payload["id_agrupacion"] = agru
        } else {
            payload["id_agrupacion"] = NSNull()
        }
        
        if let cod = profile.codigoConfianza?.trimmingCharacters(in: .whitespacesAndNewlines), !cod.isEmpty {
            payload["codigo_confianza"] = cod
        } else {
            payload["codigo_confianza"] = NSNull()
        }
        
        if let timeUtc = profile.timestampConsentimientoUtc {
            payload["timestamp_consentimiento_utc"] = timeUtc
        } else {
            payload["timestamp_consentimiento_utc"] = Int64(Date().timeIntervalSince1970 * 1000)
        }
        
        let bodyData = try JSONSerialization.data(withJSONObject: payload)
        let (_, httpResponse) = try await executePost(url: url, body: bodyData, prefer: "resolution=merge-duplicates", token: token)
        guard (200...299).contains(httpResponse.statusCode) else {
            print("⚠️ [CloudSync] Error sincronizando senderista en PostgREST (HTTP \(httpResponse.statusCode))")
            throw URLError(.badServerResponse)
        }
        
        print("☁️ [CloudSync] Senderista \(profile.email) sincronizado exitosamente con PostgREST en la nube.")
    }
    
    // MARK: - Eliminar Ruta Propia en PostgREST (1:1 Android CloudSyncManager.deleteRouteFromCloud)
    public func deleteRouteFromCloud(routeId: String, creatorEmail: String, creatorPhone: String = "", rol: String = "S") async throws {
        let cleanId = routeId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanEmail = creatorEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPhone = creatorPhone.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty,
              let encodedId = cleanId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let encodedEmail = cleanEmail.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else {
            throw URLError(.badURL)
        }
        
        let query: String
        if !cleanPhone.isEmpty, let encodedPhone = cleanPhone.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            query = "rutas?id=eq.\(encodedId)&or=(email_creador.eq.\(encodedEmail),telefono_creador.eq.\(encodedPhone))"
        } else {
            query = "rutas?id=eq.\(encodedId)&email_creador=eq.\(encodedEmail)"
        }
        guard let url = URL(string: "\(baseUrl)/\(query)") else {
            throw URLError(.badURL)
        }
        let token = generateJwtToken(email: cleanEmail, telefono: cleanPhone, rol: rol)
        let (_, httpResponse) = try await executeDelete(url: url, token: token)
        guard (200...299).contains(httpResponse.statusCode) else {
            print("⚠️ [CloudSync] Error eliminando ruta \(cleanId) en PostgREST (HTTP \(httpResponse.statusCode))")
            throw URLError(.badServerResponse)
        }
        print("☁️ [CloudSync] Ruta \(cleanId) eliminada de PostgREST.")
    }

    // MARK: - 1. Consultar Catálogo de Rutas en la Nube
    
    public func fetchCloudRoutes() async throws -> [CloudRouteSummary] {
        let endpoint = "\(baseUrl)/rutas?select=id,nombre,fecha,latitud_orig,longitud_orig,descripcion,distancia_gps,email_creador,telefono_creador,publico,codigo,senderistas(nombre)&order=fecha_registro_nube.desc"
        
        guard let url = URL(string: endpoint) else {
            throw URLError(.badURL)
        }
        
        let (data, httpResponse) = try await executeGet(url: url)
        
        guard (200...299).contains(httpResponse.statusCode) else {
            throw URLError(.badServerResponse)
        }
        
        guard let jsonArray = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        
        var summaries: [CloudRouteSummary] = []
        
        for item in jsonArray {
            let id = item["id"] as? String ?? ""
            guard !id.isEmpty else { continue }
            
            let nombre = item["nombre"] as? String ?? "Sin nombre"
            let fecha = item["fecha"] as? String ?? ""
            let lat = item["latitud_orig"] as? Double ?? 0.0
            let lon = item["longitud_orig"] as? Double ?? 0.0
            let desc = item["descripcion"] as? String ?? ""
            let distancia = item["distancia_gps"] as? Double ?? 0.0
            let email = item["email_creador"] as? String ?? ""
            let tel = item["telefono_creador"] as? String ?? ""
            let pub = item["publico"] as? Bool ?? false
            let cod = item["codigo"] as? String ?? ""
            
            var senderistaName = "Senderista"
            if let sendObj = item["senderistas"] as? [String: Any], let sName = sendObj["nombre"] as? String {
                senderistaName = sName
            }
            
            summaries.append(
                CloudRouteSummary(
                    id: id,
                    name: nombre,
                    date: fecha,
                    creatorName: senderistaName,
                    creatorEmail: email,
                    creatorPhone: tel,
                    distanceGpsMeters: distancia,
                    descriptionText: desc,
                    originLatitude: lat,
                    originLongitude: lon,
                    isPublic: pub,
                    code: cod
                )
            )
        }
        
        return summaries
    }
    
    // MARK: - 2. Descargar, Descifrar (AES-256 GCM) y Guardar en SQLite Local
    
    public func downloadAndSaveRoute(
        routeId: String,
        into repository: RutasRepositoryProtocol
    ) async throws -> Route {
        guard let encodedId = routeId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else {
            throw URLError(.badURL)
        }
        
        let endpoint = "\(baseUrl)/rutas?id=eq.\(encodedId)&select=datos_encriptados,telefono_creador&limit=1"
        guard let url = URL(string: endpoint) else {
            throw URLError(.badURL)
        }
        
        var request = URLRequest(url: url)
        request.timeoutInterval = 35
        
        let (data, response) = try await URLSession.shared.data(for: request)
        
        guard let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode) else {
            throw URLError(.badServerResponse)
        }
        
        guard let jsonArray = try JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              let firstItem = jsonArray.first,
              let encryptedBase64 = firstItem["datos_encriptados"] as? String,
              let encryptedData = Data(base64Encoded: encryptedBase64) else {
            throw NSError(domain: "CloudSync", code: 404, userInfo: [NSLocalizedDescriptionKey: "No se encontraron los datos cifrados de la ruta."])
        }
        
        // Descifrado mediante CryptoKit (AES-256 GCM con IV de 12 bytes al inicio)
        let symmetricKey = SymmetricKey(data: secretKeyBytes)
        let sealedBox = try AES.GCM.SealedBox(combined: encryptedData)
        let decryptedData = try AES.GCM.open(sealedBox, using: symmetricKey)
        
        guard let root = try JSONSerialization.jsonObject(with: decryptedData) as? [String: Any],
              let rJson = root["ruta"] as? [String: Any] else {
            throw NSError(domain: "CloudSync", code: 500, userInfo: [NSLocalizedDescriptionKey: "El contenido de la ruta no tiene el formato esperado."])
        }
        
        // Mapear Ruta
        let id = rJson["id"] as? String ?? routeId
        let nombre = rJson["nombre"] as? String ?? "Ruta Importada"
        let fecha = rJson["fecha"] as? String ?? ""
        let latOrig = rJson["latitud_orig"] as? Double ?? 0.0
        let lonOrig = rJson["longitud_orig"] as? Double ?? 0.0
        let desc = rJson["descripcion"] as? String ?? ""
        let distGps = rJson["distancia_gps"] as? Double ?? 0.0
        let distBeacons = rJson["distancia_beacons"] as? Double ?? 0.0
        let fInicio = rJson["fecha_hora_inicio"] as? String
        let fFin = rJson["fecha_hora_fin"] as? String
        let duracion = Int64(rJson["duracion_segundos"] as? Int ?? 0)
        let desPos = rJson["desnivel_positivo"] as? Double ?? 0.0
        let desNeg = rJson["desnivel_negativo"] as? Double ?? 0.0
        let subidas = rJson["contador_subidas"] as? Int ?? 0
        let bajadas = rJson["contador_bajadas"] as? Int ?? 0
        let conectividad: Double = {
            if let num = rJson["conectividad"] as? NSNumber {
                if CFGetTypeID(num) == CFBooleanGetTypeID() {
                    return num.boolValue ? 100.0 : 0.0
                }
                return num.doubleValue
            }
            return 0.0
        }()
        let codigoRuta = rJson["codigo"] as? String ?? ""
        let esPublico = rJson["publico"] as? Bool ?? true
        let telFromRow = firstItem["telefono_creador"] as? String ?? ""
        let tel = (rJson["telefono"] as? String ?? "").isEmpty
            ? (telFromRow.isEmpty ? (rJson["telefono_creador"] as? String ?? "") : telFromRow)
            : (rJson["telefono"] as? String ?? "")
        
        let existingRoute = try? await repository.getRoute(byId: id)
        let existingPoints = (try? await repository.getPoints(forRouteId: id)) ?? []
        let importDate: Int64? = {
            if let existing = existingRoute {
                return existing.importDate
            }
            return Int64(Date().timeIntervalSince1970 * 1000)
        }()
        
        let route = Route(
            id: id,
            name: nombre,
            date: fecha,
            originLatitude: latOrig,
            originLongitude: lonOrig,
            descriptionText: desc,
            gpsDistanceMeters: distGps,
            beaconDistanceMeters: distBeacons,
            startTime: fInicio,
            endTime: fFin,
            durationSeconds: duracion,
            elevationGain: desPos,
            elevationLoss: desNeg,
            climbsCount: subidas,
            descentsCount: bajadas,
            connectivity: conectividad,
            accessCode: codigoRuta,
            isPublic: esPublico,
            syncTimestamp: Int64(Date().timeIntervalSince1970 * 1000),
            creatorPhone: tel.isEmpty ? (existingRoute?.creatorPhone ?? "") : tel,
            importDate: importDate
        )
        
        // Limpiar puntos y traza previos para evitar duplicación o conservar puntos eliminados en el servidor (1:1 Android d5a3eac)
        try await repository.deletePointsAndTrace(forRouteId: id)
        
        // Guardar Ruta en SwiftData
        try await repository.save(route: route)
        
        // Mapear, Filtrar, Deduplicar y Guardar Puntos (1:1 Android downloadRoute)
        if let pArray = root["puntos"] as? [[String: Any]] {
            var seenKeys = Set<String>()
            var deduplicatedRaw: [[String: Any]] = []
            for pObj in pArray {
                let pDesc = pObj["descripcion"] as? String ?? ""
                if pDesc == "Pausado por vehículo" || pDesc == "Reanudando a pie" {
                    continue
                }
                let pTimestamp = pObj["fecha_hora"] as? String ?? ""
                let pLat = pObj["latitud"] as? Double ?? 0.0
                let pLon = pObj["longitud"] as? Double ?? 0.0
                let dedupKey = "\(pTimestamp)_\(String(format: "%.6f", pLat))_\(String(format: "%.6f", pLon))"
                if !seenKeys.contains(dedupKey) {
                    seenKeys.insert(dedupKey)
                    deduplicatedRaw.append(pObj)
                }
            }
            
            for (idx, pObj) in deduplicatedRaw.enumerated() {
                let pId = idx + 1
                let pTimestamp = pObj["fecha_hora"] as? String ?? ""
                let pLat = pObj["latitud"] as? Double ?? 0.0
                let pLon = pObj["longitud"] as? Double ?? 0.0
                let pAlt = pObj["altitud"] as? Double ?? 0.0
                let pDesc = pObj["descripcion"] as? String ?? ""
                var pFoto = pObj["foto_path"] as? String
                if (pFoto == nil || pFoto?.isEmpty == true),
                   let matchedLocal = existingPoints.first(where: {
                       abs($0.latitude - pLat) < 0.00005 && abs($0.longitude - pLon) < 0.00005
                   }),
                   let localPhoto = matchedLocal.photoUrl, !localPhoto.isEmpty {
                    pFoto = localPhoto
                }
                let pFin = (pObj["es_fin_ruta"] as? Int ?? 0) != 0 || (pObj["es_fin_ruta"] as? Bool ?? false)
                let pCon = (pObj["tiene_conectividad"] as? Int ?? 1) != 0 || (pObj["tiene_conectividad"] as? Bool ?? false)
                var pEstado = (pObj["estado"] as? NSNumber)?.intValue ?? (pObj["estado"] as? Int ?? (Int(pObj["estado"] as? String ?? "") ?? 1))
                if pEstado == 1 && !pDesc.isEmpty {
                    let lower = pDesc.lowercased()
                    if lower.contains("bifurcac") || lower.contains("unión de dos ríos") || lower.contains("union de dos rios") {
                        pEstado = 3
                    } else if lower.contains("suelo flojo") || lower.contains("resbalos") {
                        pEstado = 4
                    } else if lower.contains("cuidado") || lower.contains("precauci") {
                        pEstado = 5
                    } else if lower.contains("alerta") || lower.contains("peligro") {
                        pEstado = 6
                    } else if lower.contains("vehiculo") || lower.contains("vehículo") || lower.contains("carro") {
                        pEstado = 8
                    } else if lower.contains("refugio") || lower.contains("campamento") {
                        pEstado = 9
                    } else if lower.contains("comida") || lower.contains("restaurante") {
                        pEstado = 10
                    } else if lower.contains("interes") || lower.contains("interés") || lower.contains("mirador") || lower.contains("arroyo") || lower.contains("ranchito") {
                        pEstado = 2
                    }
                }
                
                let point = RoutePoint(
                    id: pId,
                    routeId: id,
                    timestamp: pTimestamp,
                    latitude: pLat,
                    longitude: pLon,
                    altitude: pAlt,
                    descriptionText: pDesc,
                    photoUrl: pFoto,
                    isRouteEnd: pFin,
                    hasConnectivity: pCon,
                    estado: pEstado
                )
                try await repository.save(point: point)
            }
        }
        
        // Mapear y Guardar Traza
        if let tArray = root["traza"] as? [[String: Any]] {
            var traceBatch: [RouteTrace] = []
            for (idx, tObj) in tArray.enumerated() {
                let tId = idx + 1
                let tOrder = tObj["orden"] as? Int ?? (idx + 1)
                let tLat = tObj["latitud"] as? Double ?? 0.0
                let tLon = tObj["longitud"] as? Double ?? 0.0
                let tAlt = tObj["altitud"] as? Double ?? 0.0
                
                traceBatch.append(
                    RouteTrace(
                        id: tId,
                        routeId: id,
                        order: tOrder,
                        latitude: tLat,
                        longitude: tLon,
                        altitude: tAlt
                    )
                )
            }
            if !traceBatch.isEmpty {
                try await repository.save(traceBatch: traceBatch)
            }
        }
        
        return route
    }
    
    /// Revisa al iniciar la aplicación o al sincronizar manualmente si alguna ruta local fue modificada
    /// en el servidor (ej. el administrador eliminó puntos, editó un punto o marcó es_fin_ruta = 1)
    /// y la actualiza automáticamente reemplazando los puntos locales (1:1 Android syncUpdatedRoutesFromServer).
    public func syncUpdatedRoutesFromServer(
        localRoutes: [Route],
        repository: RutasRepositoryProtocol
    ) async -> [String] {
        var updatedRouteNames: [String] = []
        let symmetricKey = SymmetricKey(data: secretKeyBytes)
        
        for route in localRoutes {
            do {
                let localPoints = try await repository.getPoints(forRouteId: route.id)
                guard !localPoints.isEmpty else { continue }
                
                guard let encodedId = route.id.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
                      let url = URL(string: "\(baseUrl)/rutas?id=eq.\(encodedId)&select=datos_encriptados,telefono_creador&limit=1") else {
                    continue
                }
                
                let (data, httpResponse) = try await executeGet(url: url)
                guard (200...299).contains(httpResponse.statusCode),
                      let jsonArray = try JSONSerialization.jsonObject(with: data) as? [[String: Any]],
                      let firstItem = jsonArray.first,
                      let encryptedBase64 = firstItem["datos_encriptados"] as? String,
                      let encryptedData = Data(base64Encoded: encryptedBase64) else {
                    continue
                }
                
                let sealedBox = try AES.GCM.SealedBox(combined: encryptedData)
                let decryptedData = try AES.GCM.open(sealedBox, using: symmetricKey)
                guard let root = try JSONSerialization.jsonObject(with: decryptedData) as? [String: Any],
                      let rJson = root["ruta"] as? [String: Any],
                      let pArray = root["puntos"] as? [[String: Any]] else {
                    continue
                }
                
                var seenKeys = Set<String>()
                var serverPoints: [[String: Any]] = []
                for pObj in pArray {
                    let pDesc = pObj["descripcion"] as? String ?? ""
                    if pDesc == "Pausado por vehículo" || pDesc == "Reanudando a pie" {
                        continue
                    }
                    let pTimestamp = pObj["fecha_hora"] as? String ?? ""
                    let pLat = pObj["latitud"] as? Double ?? 0.0
                    let pLon = pObj["longitud"] as? Double ?? 0.0
                    let dedupKey = "\(pTimestamp)_\(String(format: "%.6f", pLat))_\(String(format: "%.6f", pLon))"
                    if !seenKeys.contains(dedupKey) {
                        seenKeys.insert(dedupKey)
                        serverPoints.append(pObj)
                    }
                }
                
                guard !serverPoints.isEmpty else { continue }
                
                let serverName = rJson["nombre"] as? String ?? route.name
                let serverDesc = rJson["descripcion"] as? String ?? route.descriptionText
                let metadataChanged = (serverName != route.name) || (serverDesc != route.descriptionText)
                let countChanged = serverPoints.count != localPoints.count
                let pointsChanged: Bool = {
                    guard !countChanged else { return true }
                    for idx in serverPoints.indices {
                        let sObj = serverPoints[idx]
                        let lPt = localPoints[idx]
                        let sFin = (sObj["es_fin_ruta"] as? Int ?? 0) != 0 || (sObj["es_fin_ruta"] as? Bool ?? false)
                        let sDesc = sObj["descripcion"] as? String ?? ""
                        let sEst = (sObj["estado"] as? NSNumber)?.intValue ?? (sObj["estado"] as? Int ?? 1)
                        let sLat = sObj["latitud"] as? Double ?? 0.0
                        let sLon = sObj["longitud"] as? Double ?? 0.0
                        if sFin != lPt.isRouteEnd ||
                            sDesc != lPt.descriptionText ||
                            sEst != lPt.estado ||
                            abs(sLat - lPt.latitude) > 0.00001 ||
                            abs(sLon - lPt.longitude) > 0.00001 {
                            return true
                        }
                    }
                    return false
                }()
                
                if metadataChanged || countChanged || pointsChanged {
                    print("☁️ [CloudSync] Ruta '\(route.name)' (\(route.id)) modificada en el servidor (local=\(localPoints.count) pts vs servidor=\(serverPoints.count) pts). Actualizando...")
                    _ = try await downloadAndSaveRoute(routeId: route.id, into: repository)
                    updatedRouteNames.append(serverName)
                }
            } catch {
                print("⚠️ [CloudSync] No se pudo verificar actualización de ruta \(route.id) en servidor: \(error.localizedDescription)")
            }
        }
        
        return updatedRouteNames
    }
    
    // MARK: - Credenciales Cloudinary Ofuscadas (1:1 con Android SecureCredentialsManager.kt XOR 0x5A)
    private let obfuscatedCloudinaryCloud: [UInt8] = [52, 46, 109, 63, 34, 109, 53, 56]
    private let obfuscatedCloudinaryKey: [UInt8] = [110, 109, 105, 108, 107, 109, 109, 99, 111, 110, 107, 98, 105, 99, 104]
    private let obfuscatedCloudinarySecret: [UInt8] = [35, 59, 51, 61, 110, 104, 45, 2, 107, 61, 22, 28, 119, 105, 46, 119, 54, 44, 107, 54, 104, 57, 43, 111, 23, 10, 27]
    
    private func deobfuscate(_ bytes: [UInt8]) -> String {
        let decoded = bytes.map { $0 ^ 0x5A }
        return String(bytes: decoded, encoding: .utf8) ?? ""
    }
    
    /// Comprime y redimensiona la imagen local (máx 1080px, JPEG 80%) y la sube a Cloudinary (1:1 Android CloudSyncManager.kt)
    private func uploadPhotoToCloudinary(filePath: String, publicId: String) async throws -> String {
        guard let image = ImageStorageHelper.loadImage(from: filePath) else {
            throw NSError(domain: "Cloudinary", code: 404, userInfo: [NSLocalizedDescriptionKey: "No se pudo leer la foto local: \(filePath)"])
        }
        
        // Redimensionar proporcionalmente a máximo 1080px en su lado mayor (1:1 Android compressImage)
        let maxDim: CGFloat = 1080.0
        let size = image.size
        let targetImage: UIImage
        if size.width > maxDim || size.height > maxDim {
            let ratio = min(maxDim / max(1, size.width), maxDim / max(1, size.height))
            let newSize = CGSize(width: floor(size.width * ratio), height: floor(size.height * ratio))
            let renderer = UIGraphicsImageRenderer(size: newSize)
            targetImage = renderer.image { _ in
                image.draw(in: CGRect(origin: .zero, size: newSize))
            }
        } else {
            targetImage = image
        }
        
        guard let jpegData = targetImage.jpegData(compressionQuality: 0.80) else {
            throw NSError(domain: "Cloudinary", code: 500, userInfo: [NSLocalizedDescriptionKey: "No se pudo comprimir la foto en JPEG."])
        }
        
        let cloudName = deobfuscate(obfuscatedCloudinaryCloud)
        let apiKey = deobfuscate(obfuscatedCloudinaryKey)
        let apiSecret = deobfuscate(obfuscatedCloudinarySecret)
        let folder = "rutas_senderismo"
        let overwrite = "true"
        let timestamp = "\(Int(Date().timeIntervalSince1970))"
        
        // Firma SHA-1 exigida por el API REST firmado de Cloudinary (parámetros en orden alfabético + api_secret)
        let toSign = "folder=\(folder)&overwrite=\(overwrite)&public_id=\(publicId)&timestamp=\(timestamp)\(apiSecret)"
        let sha1Digest = Insecure.SHA1.hash(data: Data(toSign.utf8))
        let signature = sha1Digest.map { String(format: "%02x", $0) }.joined()
        
        guard let uploadUrl = URL(string: "https://api.cloudinary.com/v1_1/\(cloudName)/image/upload") else {
            throw URLError(.badURL)
        }
        
        let boundary = "Boundary-\(UUID().uuidString)"
        var request = URLRequest(url: uploadUrl)
        request.httpMethod = "POST"
        request.timeoutInterval = 45
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        
        var body = Data()
        let textFields: [(String, String)] = [
            ("api_key", apiKey),
            ("timestamp", timestamp),
            ("folder", folder),
            ("public_id", publicId),
            ("overwrite", overwrite),
            ("signature", signature)
        ]
        for (key, val) in textFields {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(key)\"\r\n\r\n".utf8))
            body.append(Data("\(val)\r\n".utf8))
        }
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"\(publicId).jpg\"\r\n".utf8))
        body.append(Data("Content-Type: image/jpeg\r\n\r\n".utf8))
        body.append(jpegData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        
        let (data, response) = try await URLSession.shared.upload(for: request, from: body)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let errText = String(data: data, encoding: .utf8) ?? "Error HTTP"
            print("⚠️ [Cloudinary] Error subiendo imagen \(publicId): \(errText)")
            throw NSError(domain: "Cloudinary", code: (response as? HTTPURLResponse)?.statusCode ?? 500, userInfo: [NSLocalizedDescriptionKey: "Error subiendo foto a Cloudinary"])
        }
        
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let secureUrl = json["secure_url"] as? String, !secureUrl.isEmpty else {
            throw NSError(domain: "Cloudinary", code: 500, userInfo: [NSLocalizedDescriptionKey: "Respuesta de Cloudinary sin secure_url"])
        }
        
        print("☁️ [Cloudinary] Foto subida exitosamente: \(secureUrl)")
        return secureUrl
    }
    
    private func normalizePostgresDate(_ rawDate: String) -> String {
        let clean = rawDate.trimmingCharacters(in: .whitespacesAndNewlines)
        for fmt in ["dd/MM/yyyy", "yyyy-MM-dd", "yyyy/MM/dd", "yyyy-MM-dd'T'HH:mm:ssZ", "yyyy-MM-dd'T'HH:mm:ss"] {
            let dfIn = DateFormatter()
            dfIn.dateFormat = fmt
            dfIn.locale = Locale(identifier: "en_US_POSIX")
            if let d = dfIn.date(from: clean) {
                let dfOut = DateFormatter()
                dfOut.dateFormat = "yyyy-MM-dd"
                dfOut.locale = Locale(identifier: "en_US_POSIX")
                return dfOut.string(from: d)
            }
        }
        let iso = ISO8601DateFormatter()
        if let d = iso.date(from: clean) {
            let dfOut = DateFormatter()
            dfOut.dateFormat = "yyyy-MM-dd"
            dfOut.locale = Locale(identifier: "en_US_POSIX")
            return dfOut.string(from: d)
        }
        if clean.count >= 10 {
            let prefix10 = String(clean.prefix(10))
            if prefix10.contains("-") {
                return prefix10
            }
        }
        let dfOut = DateFormatter()
        dfOut.dateFormat = "yyyy-MM-dd"
        dfOut.locale = Locale(identifier: "en_US_POSIX")
        return dfOut.string(from: Date())
    }
    
    // MARK: - 3. Subir Ruta Local Cifrada a la Nube (PostgREST + Cloudinary 1:1 Android)
    public func uploadRouteToCloud(
        routeId: String,
        from repository: RutasRepositoryProtocol,
        creator: HikerProfile
    ) async throws {
        guard let route = try await repository.getRoute(byId: routeId) else {
            throw NSError(domain: "CloudSync", code: 404, userInfo: [NSLocalizedDescriptionKey: "No se encontró la ruta en el almacenamiento local."])
        }
        
        // 0. Sincronizar primero al senderista creador para garantizar integridad referencial (FK email_creador en PostgreSQL)
        try? await syncSenderista(profile: creator)
        
        var points = try await repository.getPoints(forRouteId: routeId)
        let trace = try await repository.getTrace(forRouteId: routeId)
        
        // Normalizar ID de ruta y código corto (máx 10 caracteres para compatibilidad con rutas previas en iOS y esquema PostgreSQL)
        let cloudRouteId: String = {
            let clean = route.id.replacingOccurrences(of: "-", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            return clean.count > 12 ? String(clean.prefix(10)).uppercased() : route.id
        }()
        let cloudAccessCode: String = {
            let rawCode = route.accessCode.trimmingCharacters(in: .whitespacesAndNewlines)
            if !rawCode.isEmpty && rawCode.count <= 10 {
                return rawCode.uppercased()
            }
            let clean = cloudRouteId.replacingOccurrences(of: "-", with: "")
            return String(clean.suffix(6)).uppercased()
        }()
        
        // 1. Subir fotos locales de los puntos a Cloudinary antes de cifrar el payload (1:1 Android CloudSyncManager.kt:728-771)
        for idx in points.indices {
            if let localPath = points[idx].photoUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
               !localPath.isEmpty,
               !localPath.lowercased().hasPrefix("http") {
                let publicId = "\(cloudRouteId)_\(points[idx].id)"
                do {
                    let cloudUrl = try await uploadPhotoToCloudinary(filePath: localPath, publicId: publicId)
                    points[idx].photoUrl = cloudUrl
                    try? await repository.save(point: points[idx])
                } catch {
                    print("⚠️ [CloudSync] No se pudo subir la foto del punto #\(points[idx].id) a Cloudinary, continuando con la ruta: \(error.localizedDescription)")
                }
            }
        }
        
        let conectividadPct: Double = {
            if route.connectivity > 0 {
                return route.connectivity
            }
            guard !points.isEmpty else { return 100.0 }
            let connected = points.filter { $0.hasConnectivity }.count
            return (Double(connected) / Double(points.count)) * 100.0
        }()
        
        let formattedDate = normalizePostgresDate(route.date)
        let effectiveDescription: String = {
            let trimmed = route.descriptionText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
            let distStr = String(format: "%.2f", route.gpsDistanceMeters / 1000.0)
            return "autor ; \(creator.name)\n\(formattedDate) , \(distStr) Kms , Finalizada"
        }()
        
        // 2. Construir JSON interno idéntico a Android (CloudSyncManager.kt:777-833)
        var routeDict: [String: Any] = [
            "id": cloudRouteId,
            "nombre": route.name,
            "fecha": route.date,
            "latitud_orig": route.originLatitude,
            "longitud_orig": route.originLongitude,
            "descripcion": effectiveDescription,
            "distancia_gps": route.gpsDistanceMeters,
            "distancia_beacons": route.beaconDistanceMeters,
            "duracion_segundos": route.durationSeconds,
            "desnivel_positivo": route.elevationGain,
            "desnivel_negativo": route.elevationLoss,
            "contador_subidas": route.climbsCount,
            "contador_bajadas": route.descentsCount,
            "telefono": route.creatorPhone.isEmpty ? creator.phone : route.creatorPhone,
            "conectividad": conectividadPct,
            "codigo": cloudAccessCode,
            "publico": route.isPublic
        ]
        if let start = route.startTime { routeDict["fecha_hora_inicio"] = start }
        if let end = route.endTime { routeDict["fecha_hora_fin"] = end }
        
        let isRouteFinalized = (route.endTime != nil && !(route.endTime ?? "").isEmpty) || points.contains(where: { $0.isRouteEnd })
        var pointsArray: [[String: Any]] = []
        for (idx, p) in points.enumerated() {
            let isLastPoint = (idx == points.count - 1)
            let isEndFlag: Bool = p.isRouteEnd || (isRouteFinalized && isLastPoint && !points.contains(where: { $0.isRouteEnd }))
            var pDict: [String: Any] = [
                "id": p.id,
                "id_ruta": cloudRouteId,
                "fecha_hora": p.timestamp,
                "latitud": p.latitude,
                "longitud": p.longitude,
                "altitud": p.altitude,
                "descripcion": p.descriptionText,
                // IMPORTANTE: En Android (org.json.JSONObject), optBoolean("es_fin_ruta", false) exige Bool JSON (true/false), NO entero 1/0.
                "es_fin_ruta": isEndFlag,
                "tiene_conectividad": p.hasConnectivity,
                "estado": p.estado
            ]
            if let f = p.photoUrl { pDict["foto_path"] = f }
            pointsArray.append(pDict)
        }
        
        var traceArray: [[String: Any]] = []
        for t in trace {
            let tDict: [String: Any] = [
                "id": t.id,
                "id_ruta": cloudRouteId,
                "orden": t.order,
                "latitud": t.latitude,
                "longitud": t.longitude,
                "altitud": t.altitude
            ]
            traceArray.append(tDict)
        }
        
        let rootPayload: [String: Any] = [
            "ruta": routeDict,
            "puntos": pointsArray,
            "traza": traceArray
        ]
        
        let jsonData = try JSONSerialization.data(withJSONObject: rootPayload)
        
        // 3. Cifrar con AES-256 GCM (CryptoKit) y codificar a Base64 (1:1 Android CryptoUtils)
        let symmetricKey = SymmetricKey(data: secretKeyBytes)
        let sealedBox = try AES.GCM.seal(jsonData, using: symmetricKey)
        guard let combinedData = sealedBox.combined else {
            throw NSError(domain: "CloudSync", code: 500, userInfo: [NSLocalizedDescriptionKey: "Error cifrando los datos de la ruta."])
        }
        let encryptedBase64 = combinedData.base64EncodedString()
        
        // 4. Construir payload de PostgREST /rutas (1:1 Android CloudSyncManager.kt:842-867)
        // IMPORTANTE: 'conectividad' es numérico (Float/Double) en PostgreSQL, nunca Bool.
        let cleanCreatorAgru = creator.idAgrupacion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rutaAgrupacion = (cleanCreatorAgru.isEmpty || cleanCreatorAgru == "@&") ? "" : cleanCreatorAgru
        var rutaPayload: [String: Any] = [
            "id": cloudRouteId,
            "nombre": route.name,
            "fecha": formattedDate,
            "latitud_orig": route.originLatitude,
            "longitud_orig": route.originLongitude,
            "telefono_creador": route.creatorPhone.isEmpty ? creator.phone : route.creatorPhone,
            "descripcion": effectiveDescription,
            "distancia_gps": route.gpsDistanceMeters,
            "distancia_beacons": route.beaconDistanceMeters,
            "duracion_segundos": route.durationSeconds,
            "desnivel_positivo": route.elevationGain,
            "desnivel_negativo": route.elevationLoss,
            "contador_subidas": route.climbsCount,
            "contador_bajadas": route.descentsCount,
            "datos_encriptados": encryptedBase64,
            "email_creador": creator.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            "conectividad": conectividadPct,
            "codigo": cloudAccessCode,
            "publico": route.isPublic,
            "agrupacion": rutaAgrupacion
        ]
        if let start = route.startTime, !start.isEmpty {
            rutaPayload["fecha_hora_inicio"] = String(start.prefix(19))
        }
        if let end = route.endTime, !end.isEmpty {
            rutaPayload["fecha_hora_fin"] = String(end.prefix(19))
        }
        
        guard let url = URL(string: "\(baseUrl)/rutas") else {
            throw URLError(.badURL)
        }
        
        let token = generateJwtToken(email: creator.email, telefono: creator.phone, rol: creator.role, idAgrupacion: creator.idAgrupacion)
        let bodyData = try JSONSerialization.data(withJSONObject: rutaPayload)
        let (respData, httpResponse) = try await executePost(url: url, body: bodyData, prefer: "resolution=merge-duplicates", token: token)
        guard (200...299).contains(httpResponse.statusCode) else {
            let errBody = String(data: respData, encoding: .utf8) ?? "HTTP \(httpResponse.statusCode)"
            print("⚠️ [CloudSync] Error subiendo ruta a PostgREST (HTTP \(httpResponse.statusCode)): \(errBody)")
            throw NSError(domain: "CloudSync", code: httpResponse.statusCode, userInfo: [NSLocalizedDescriptionKey: "Servidor rechazó la subida (HTTP \(httpResponse.statusCode)): \(errBody)"])
        }
        
        print("☁️ [CloudSync] Ruta '\(route.name)' (\(cloudRouteId)) subida exitosamente a la nube.")
    }

    // MARK: - Gestión y Sincronización de Salidas y Eventos (1:1 Android CloudSyncManager)
    
    public func fetchAvailableInvitations(
        daysAhead: Int = 20,
        userEmail: String = "",
        repository: SwiftDataRutasRepository? = nil
    ) async throws -> [OutingInvitation] {
        let cleanEmail = userEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var invitations: [OutingInvitation] = []
        
        let now = Date()
        let sdfIso = ISO8601DateFormatter()
        let startIso = sdfIso.string(from: now.addingTimeInterval(-24 * 3600)) // Margen de gracia 24h
        let endIso = sdfIso.string(from: now.addingTimeInterval(Double(max(1, daysAhead)) * 86400))
        
        // 0. Consultar participaciones registradas en la nube para excluir las ya aceptadas por el usuario
        var joinedInvitationIds = Set<Int>()
        if !cleanEmail.isEmpty,
           let encodedEmail = cleanEmail.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
           let urlParts = URL(string: "\(baseUrl)/participantes_invitacion?email_senderista=eq.\(encodedEmail)&select=id_invitacion") {
            do {
                let (dataParts, respParts) = try await executeGet(url: urlParts)
                if (200...299).contains(respParts.statusCode),
                   let partsArray = try JSONSerialization.jsonObject(with: dataParts) as? [[String: Any]] {
                    for part in partsArray {
                        if let id = part["id_invitacion"] as? Int {
                            joinedInvitationIds.insert(id)
                        }
                    }
                } else {
                    let errBody = String(data: dataParts, encoding: .utf8) ?? ""
                    print("⚠️ [CloudSync] Servidor devolvió HTTP \(respParts.statusCode) en participantes_invitacion: \(errBody)")
                }
            } catch {
                print("⚠️ [CloudSync] Error consultando participantes_invitacion: \(error.localizedDescription)")
            }
        }
        
        // 1. Fetch invitaciones_ruta
        let queryInv = "invitaciones_ruta?fecha_hora_salida=gte.\(startIso)&fecha_hora_salida=lte.\(endIso)&select=id_invitacion,id_ruta,telefono,fecha_hora_salida,punto_reunion,link_google_maps,cooperacion_minima,fecha_limite_registro,nivel,instrucciones,latitud,longitud,tipo_ruta,comentario,es_publico,nombre_agrupacion,rutas(nombre,conectividad,distancia_gps,desnivel_positivo,desnivel_negativo,contador_subidas,contador_bajadas,duracion_segundos)&order=fecha_hora_salida.asc"
        
        if let urlInv = URL(string: "\(baseUrl)/\(queryInv)") {
            do {
                let (data, httpResp) = try await executeGet(url: urlInv)
                if (200...299).contains(httpResp.statusCode),
                   let array = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                    for item in array {
                        let idInv = item["id_invitacion"] as? Int ?? 0
                        guard idInv != 0 else { continue }
                        
                        // Filtrar si el usuario ya está registrado en la nube para esta invitación
                        if joinedInvitationIds.contains(idInv) { continue }
                        
                        let idRuta = item["id_ruta"] as? String ?? ""
                        let tel = item["telefono"] as? String ?? ""
                        let fechaSalida = item["fecha_hora_salida"] as? String ?? ""
                        let puntoReunion = item["punto_reunion"] as? String ?? ""
                        let linkMaps = item["link_google_maps"] as? String
                        let coopMin = item["cooperacion_minima"] as? Double ?? 0.0
                        let fechaLimite = item["fecha_limite_registro"] as? String
                        let nivel = item["nivel"] as? String ?? "Intermedio"
                        let instrucciones = item["instrucciones"] as? String
                        let lat = item["latitud"] as? Double
                        let lon = item["longitud"] as? Double
                        let tipoRuta = item["tipo_ruta"] as? String ?? "S"
                        let comentario = item["comentario"] as? String
                        
                        // Parse es_publico y nombre_agrupacion / id_agrupacion si existen
                        let esPub: Bool
                        if let b = item["es_publico"] as? Bool {
                            esPub = b
                        } else if let num = item["es_publico"] as? NSNumber {
                            esPub = num.intValue != 0
                        } else if let str = item["es_publico"] as? String {
                            let l = str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                            esPub = !(l == "false" || l == "0" || l == "f")
                        } else {
                            esPub = true
                        }
                        let idAgrup = (item["nombre_agrupacion"] as? String ?? item["id_agrupacion"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                        
                        var rutaNombre = "Ruta de Senderismo"
                        var conectividad: Float? = nil
                        var distGps: Double? = nil
                        var desPos: Double? = nil
                        var desNeg: Double? = nil
                        var subidas: Int? = nil
                        var bajadas: Int? = nil
                        var duracion: Int64? = nil
                        
                        if let rObj = item["rutas"] as? [String: Any] {
                            rutaNombre = rObj["nombre"] as? String ?? rutaNombre
                            if let c = rObj["conectividad"] as? NSNumber { conectividad = c.floatValue }
                            distGps = rObj["distancia_gps"] as? Double
                            desPos = rObj["desnivel_positivo"] as? Double
                            desNeg = rObj["desnivel_negativo"] as? Double
                            subidas = rObj["contador_subidas"] as? Int
                            bajadas = rObj["contador_bajadas"] as? Int
                            if let d = rObj["duracion_segundos"] as? NSNumber { duracion = d.int64Value }
                        }
                        
                        invitations.append(
                            OutingInvitation(
                                idInvitacion: idInv,
                                idRuta: idRuta,
                                nombreRuta: rutaNombre,
                                telefonoCreador: tel,
                                fechaHoraSalida: fechaSalida,
                                puntoReunion: puntoReunion,
                                linkGoogleMaps: linkMaps,
                                cooperacionMinima: coopMin,
                                fechaLimiteRegistro: fechaLimite,
                                nivel: nivel,
                                instrucciones: instrucciones,
                                latitud: lat,
                                longitud: lon,
                                tipoRuta: tipoRuta,
                                comentario: comentario,
                                conectividad: conectividad,
                                distanciaGps: distGps,
                                desnivelPositivo: desPos,
                                desnivelNegativo: desNeg,
                                contadorSubidas: subidas,
                                contadorBajadas: bajadas,
                                duracionSegundos: duracion,
                                esPublico: esPub,
                                idAgrupacion: idAgrup
                            )
                        )
                    }
                } else {
                    let errBody = String(data: data, encoding: .utf8) ?? ""
                    print("⚠️ [CloudSync] Servidor devolvió HTTP \(httpResp.statusCode) en invitaciones_ruta: \(errBody)")
                }
            } catch {
                print("⚠️ [CloudSync] Error descargando invitaciones_ruta: \(error.localizedDescription)")
            }
        }
        
        // 2. Fetch eventos con select=*
        if let urlEv = URL(string: "\(baseUrl)/eventos?select=*") {
            do {
                let (data, httpResp) = try await executeGet(url: urlEv)
                if (200...299).contains(httpResp.statusCode),
                   let array = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                    for json in array {
                        let idEv = (json["id_invitacion"] as? Int) ?? (json["id_evento"] as? Int) ?? (json["id"] as? Int) ?? 0
                        guard idEv != 0 else { continue }
                        
                        // Filtrar si el usuario ya está registrado en la nube para este evento
                        if joinedInvitationIds.contains(idEv) || joinedInvitationIds.contains(-idEv) { continue }
                        
                        let nombre = (json["id_ruta"] as? String) ?? (json["nombre_agrupacion"] as? String) ?? (json["nombre_evento"] as? String) ?? "Evento"
                        let tel = (json["telefono"] as? String) ?? (json["telefono_creador"] as? String) ?? ""
                        let fechaSalida = json["fecha_hora_salida"] as? String ?? ""
                        let puntoReunion = json["punto_reunion"] as? String ?? ""
                        let linkMaps = json["link_google_maps"] as? String
                        let coopMin = json["cooperacion_minima"] as? Double ?? 0.0
                        let fechaLimite = json["fecha_limite_registro"] as? String
                        let instrucciones = json["instrucciones"] as? String
                        let lat = json["latitud"] as? Double
                        let lon = json["longitud"] as? Double
                        let comentario = json["comentario"] as? String
                        let fupdateMillis: Int64 = {
                            if let num = json["fupdate"] as? NSNumber { return num.int64Value }
                            return Int64(Date().timeIntervalSince1970 * 1000)
                        }()
                        
                        // Mapeo solicitado de es_publico (soportando bool, número o string)
                        let esPublico: Bool = {
                            if let b = json["es_publico"] as? Bool {
                                return b
                            } else if let num = json["es_publico"] as? NSNumber {
                                return num.intValue != 0
                            } else if let str = json["es_publico"] as? String {
                                let l = str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                                return !(l == "false" || l == "0" || l == "f")
                            }
                            return true
                        }()
                        
                        let rawAgrup = (json["id_agrupacion"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                        let idAgrup = (rawAgrup?.isEmpty == false && rawAgrup != "@&" && rawAgrup?.lowercased() != "null") ? rawAgrup : nil
                        
                        // Guardar/actualizar en SQLite/SwiftData local (SDEvento)
                        let sdEvento = SDEvento(
                            id: idEv,
                            idRuta: nombre,
                            fechaHoraSalida: fechaSalida,
                            instrucciones: instrucciones,
                            comentario: comentario,
                            fupdate: fupdateMillis,
                            esPublico: esPublico,
                            idAgrupacion: idAgrup
                        )
                        if let repo = repository {
                            try? await repo.saveEvento(sdEvento)
                        }
                        
                        // Mapeo como salida disponible tipo "E" (evento con ID negativo para distinguirlo de invitaciones de ruta)
                        invitations.append(
                            OutingInvitation(
                                idInvitacion: -idEv,
                                idRuta: "EVENTO",
                                nombreRuta: nombre,
                                telefonoCreador: tel,
                                fechaHoraSalida: fechaSalida,
                                puntoReunion: puntoReunion,
                                linkGoogleMaps: linkMaps,
                                cooperacionMinima: coopMin,
                                fechaLimiteRegistro: fechaLimite,
                                nivel: "Evento",
                                instrucciones: instrucciones,
                                latitud: lat,
                                longitud: lon,
                                tipoRuta: "E",
                                comentario: comentario,
                                conectividad: 0.0,
                                distanciaGps: 0.0,
                                desnivelPositivo: 0.0,
                                desnivelNegativo: 0.0,
                                contadorSubidas: 0,
                                contadorBajadas: 0,
                                duracionSegundos: 0,
                                esPublico: esPublico,
                                idAgrupacion: idAgrup,
                                fupdate: fupdateMillis
                            )
                        )
                    }
                } else {
                    let errBody = String(data: data, encoding: .utf8) ?? ""
                    print("⚠️ [CloudSync] Servidor devolvió HTTP \(httpResp.statusCode) en eventos: \(errBody)")
                }
            } catch {
                print("⚠️ [CloudSync] Error descargando eventos: \(error.localizedDescription)")
            }
        }
        
        return invitations
    }
    
    public func registerParticipationInCloud(
        idInvitacion: Int,
        userEmail: String,
        userPhone: String,
        userName: String
    ) async throws {
        let cleanEmail = userEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleanEmail.isEmpty, idInvitacion > 0, let url = URL(string: "\(baseUrl)/participantes_invitacion") else {
            return
        }
        
        let sdfIso = ISO8601DateFormatter()
        let payload: [String: Any] = [
            "id_invitacion": idInvitacion,
            "email_senderista": cleanEmail,
            "telefono_senderista": userPhone,
            "nombre_senderista": userName,
            "fecha_registro": sdfIso.string(from: Date())
        ]
        
        let bodyData = try JSONSerialization.data(withJSONObject: payload)
        let token = generateJwtToken(email: cleanEmail, telefono: userPhone)
        _ = try? await executePost(url: url, body: bodyData, prefer: "resolution=merge-duplicates", token: token)
    }
    
    public func removeParticipationInCloud(
        idInvitacion: Int,
        userEmail: String
    ) async throws {
        let cleanEmail = userEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleanEmail.isEmpty, idInvitacion > 0,
              let encodedEmail = cleanEmail.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "\(baseUrl)/participantes_invitacion?id_invitacion=eq.\(idInvitacion)&email_senderista=eq.\(encodedEmail)") else {
            return
        }
        
        let token = generateJwtToken(email: cleanEmail)
        _ = try? await executeDelete(url: url, token: token)
    }
}
