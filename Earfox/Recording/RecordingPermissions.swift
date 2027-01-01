import AVFoundation
import CoreAudio
import Foundation

/// État de l'autorisation du micro.
nonisolated enum MicrophoneAuthorization: Equatable, Sendable {
    case authorized
    /// Jamais demandée : `RecordingPermissions.requestMicrophone()` affichera la demande du système.
    case notDetermined
    case denied
    /// Bloquée par un profil de gestion ou le contrôle parental.
    case restricted
}

/// Autorisations nécessaires à l'enregistrement.
///
/// - Micro : `AVCaptureDevice` (demande système au premier enregistrement, `NSMicrophoneUsageDescription`), plus
///   l'entitlement `com.apple.security.device.audio-input` (runtime renforcé).
/// - Son du Mac : il n'existe pas d'API publique pour connaître l'état de l'autorisation « Enregistrement audio du
///   système ». La demande apparaît au premier démarrage d'une capture (`NSAudioCaptureUsageDescription`). Un refus
///   se traduit soit par une erreur à la création du tap (traduite ici, prudemment), soit par un son muet
///   (`RecordingSession` exprime un doute après deux vérifications espacées).
nonisolated enum RecordingPermissions {
    /// Réglages Système › Confidentialité et sécurité › Micro.
    static let microphoneSettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!
    /// Réglages Système › Confidentialité et sécurité › Enregistrement de l'écran et de l'audio système.
    static let systemAudioSettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!

    static var microphone: MicrophoneAuthorization {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: .authorized
        case .notDetermined: .notDetermined
        case .denied: .denied
        case .restricted: .restricted
        @unknown default: .denied
        }
    }

    /// Affiche la demande du système si elle n'a jamais été faite. Renvoie vrai si le micro est autorisé.
    static func requestMicrophone() async -> Bool {
        switch microphone {
        case .authorized: true
        case .notDetermined: await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted: false
        }
    }

    /// Lève une erreur claire si le micro n'est pas (ou plus) autorisé ; demande l'autorisation si besoin.
    static func ensureMicrophoneAccess() async throws {
        switch microphone {
        case .authorized:
            return
        case .restricted:
            throw RecordingError.microphoneRestricted
        case .denied:
            throw RecordingError.microphoneDenied
        case .notDetermined:
            guard await AVCaptureDevice.requestAccess(for: .audio) else { throw RecordingError.microphoneDenied }
        }
    }

    /// Traduit une erreur Core Audio de la capture du son du Mac en message clair.
    static func systemAudioError(status: OSStatus) -> RecordingError {
        switch status {
        case kAudioDevicePermissionsError, kAudioHardwareIllegalOperationError:
            // Ce que renvoie souvent le système quand l'autorisation manque, mais pas seulement : `'nope'` peut aussi
            // venir d'un processus disparu entre-temps. `SystemAudioTapSource` réessaie une fois avant de remonter
            // l'erreur, dont le message reste prudent.
            .systemAudioDenied
        default:
            .systemAudioFailed(String(localized: "erreur Core Audio \(fourCharacterCode(status))"))
        }
    }

    /// `'nope'` plutôt que 1852797029 quand le code est lisible.
    static func fourCharacterCode(_ status: OSStatus) -> String {
        let value = UInt32(bitPattern: status)
        let bytes = [24, 16, 8, 0].map { UInt8((value >> $0) & 0xFF) }
        if bytes.allSatisfy({ (0x20...0x7E).contains($0) }) {
            return "'\(String(decoding: bytes, as: UTF8.self))'"
        }
        return String(status)
    }
}
