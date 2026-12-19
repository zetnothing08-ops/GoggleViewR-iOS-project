import CoreLocation
import Foundation

/// Port of mod.goggleview.PhoneLoc. snapshot() -> "lat,lon,accuracy,heading,n"
/// (empty until a fix exists). Android used the location permission +
/// rotation/GPS bearing; iOS uses CoreLocation (location + compass heading).
final class PhoneLocation: NSObject, CLLocationManagerDelegate {
    static let shared = PhoneLocation()

    private let mgr = CLLocationManager()
    private var started = false
    private var hasFix = false
    private var lat = 0.0, lon = 0.0, acc = 0.0
    private var hdg = -1.0, gpsBrg = -1.0
    private var gpsBrgAt = Date.distantPast
    private var n = 0

    /// Call on the main thread; asks for permission the first time.
    func start() {
        guard !started else { return }
        started = true
        mgr.delegate = self
        mgr.desiredAccuracy = kCLLocationAccuracyBest
        mgr.headingFilter = 2
        mgr.requestWhenInUseAuthorization()
        begin()
    }

    private func begin() {
        switch mgr.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            mgr.startUpdatingLocation()
            if CLLocationManager.headingAvailable() { mgr.startUpdatingHeading() }
        default: break
        }
    }

    func snapshot() -> String {
        guard hasFix else { return "" }
        var h = hdg
        if h < 0, Date().timeIntervalSince(gpsBrgAt) <= 5 { h = gpsBrg }
        return String(format: "%.7f,%.7f,%.1f,%.1f,%d", lat, lon, acc, h, n)
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) { begin() }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let l = locations.last else { return }
        lat = l.coordinate.latitude; lon = l.coordinate.longitude
        acc = l.horizontalAccuracy; hasFix = true; n += 1
        if l.course >= 0, l.speed > 1 { gpsBrg = l.course; gpsBrgAt = Date() }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateHeading h: CLHeading) {
        hdg = h.trueHeading >= 0 ? h.trueHeading : h.magneticHeading
    }
}
