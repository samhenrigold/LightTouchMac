// A place for a device: the map (a click moves it), its coordinates, and the places worth a menu. The Carrier panel's
// Location (the modem's GPS receiver) and Tweaks' Simulated Location both choose with it.

import CoreLocation
import HostRuntime
import LightTouchCore
import MapKit
import SwiftUI

struct LocationPicker: View {
    /// The chosen place.
    let location: GPSLocation
    /// Where the pin is: a walk's latest step, or `location`.
    let pin: GPSLocation
    let choose: (GPSLocation) -> Void

    @State private var camera = MapCameraPosition.automatic
    @State private var macLocation = MacLocation()
    @State private var latitude = ""
    @State private var longitude = ""
    @State private var macLocationUnavailable = false

    private static let mapHeight: CGFloat = 180

    var body: some View {
        MapReader { map in
            Map(position: $camera) {
                Marker("GPS", coordinate: pin.coordinate)
            }
            .frame(height: Self.mapHeight)
            .onTapGesture(coordinateSpace: .local) { point in
                if let c = map.convert(point, from: .local) {
                    choose(GPSLocation(latitude: c.latitude, longitude: c.longitude))
                }
            }
        }
        .onChange(of: location, initial: true) {
            show(location)
        }

        LabeledContent("Coordinates") {
            HStack {
                TextField("Latitude", text: $latitude)
                    .labelsHidden()

                TextField("Longitude", text: $longitude)
                    .labelsHidden()

                Button("Set") {
                    typed.map(choose)
                }
                .disabled(typed == nil || typed == location)
            }
        }

        Menu("Go To") {
            Button("Apple Park") {
                choose(.applePark)
            }

            Button("This Mac’s Location") {
                macLocation.request { location in
                    macLocationUnavailable = location == nil
                    location.map(choose)
                }
            }
        }
        .fixedSize()

        if macLocationUnavailable {
            Text("This Mac’s location isn’t available.")
                .foregroundStyle(.secondary)
        }
    }

    private var typed: GPSLocation? {
        guard let latitude = Double(latitude), let longitude = Double(longitude) else { return nil }
        let location = GPSLocation(latitude: latitude, longitude: longitude)
        return location.isValid ? location : nil
    }

    private func show(_ location: GPSLocation) {
        latitude = String(format: "%.6f", location.latitude)
        longitude = String(format: "%.6f", location.longitude)
        camera = .region(
            MKCoordinateRegion(center: location.coordinate, latitudinalMeters: 1500, longitudinalMeters: 1500)
        )
    }
}

extension GPSLocation {
    fileprivate var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

/// The Mac's own position, asked for only when the user picks it (Core Location prompts the first time).
@MainActor final class MacLocation: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var done: ((GPSLocation?) -> Void)?

    /// `done` gets the position, or nil when Core Location has none to give (denied, no fix).
    func request(_ done: @escaping (GPSLocation?) -> Void) {
        self.done = done
        manager.delegate = self
        manager.requestWhenInUseAuthorization()
        manager.requestLocation()
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let c = locations.last?.coordinate else { return }
        MainActor.assumeIsolated {
            done?(GPSLocation(latitude: c.latitude, longitude: c.longitude))
            done = nil
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: any Error) {
        MainActor.assumeIsolated {
            done?(nil)
            done = nil
        }
    }
}
