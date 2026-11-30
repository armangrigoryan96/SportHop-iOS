import CoreLocation
import MapKit
import SwiftUI

/// Ticket 27: "Open in Maps" offers Apple, Google and Yandex. Google and Yandex open their app
/// when it is installed and the website otherwise.
enum MapApp: CaseIterable, Identifiable {
    case apple, google, yandex

    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .apple: "Apple Maps"
        case .google: "Google Maps"
        case .yandex: "Yandex Maps"
        }
    }

    /// The installed app's link, then the website. Apple Maps opens through MapKit instead.
    func urls(for coordinate: CLLocationCoordinate2D) -> [URL] {
        let lat = coordinate.latitude, lng = coordinate.longitude
        switch self {
        case .apple:
            return []
        case .google:
            return [
                URL(string: "comgooglemaps://?q=\(lat),\(lng)&center=\(lat),\(lng)&zoom=16")!,
                URL(string: "https://www.google.com/maps/search/?api=1&query=\(lat),\(lng)")!,
            ]
        case .yandex:
            // Yandex takes longitude first.
            return [
                URL(string: "yandexmaps://maps.yandex.ru/?pt=\(lng),\(lat)&z=16&l=map")!,
                URL(string: "https://yandex.com/maps/?pt=\(lng),\(lat)&z=16&l=map")!,
            ]
        }
    }
}

extension View {
    /// The button's choice of map apps for one place.
    func mapAppChoice(isPresented: Binding<Bool>, name: String, coordinate: CLLocationCoordinate2D) -> some View {
        modifier(MapAppChoice(isPresented: isPresented, name: name, coordinate: coordinate))
    }
}

private struct MapAppChoice: ViewModifier {
    @Binding var isPresented: Bool
    let name: String
    let coordinate: CLLocationCoordinate2D
    @Environment(\.openURL) private var openURL

    func body(content: Content) -> some View {
        content.confirmationDialog("Open in", isPresented: $isPresented, titleVisibility: .visible) {
            ForEach(MapApp.allCases) { app in
                Button(app.title) { open(app) }
            }
        }
    }

    private func open(_ app: MapApp) {
        guard app != .apple else {
            let item = MKMapItem(placemark: MKPlacemark(coordinate: coordinate))
            item.name = name
            item.openInMaps()
            return
        }
        open(app.urls(for: coordinate)[...])
    }

    /// Tries each link in turn: the app's scheme fails when the app isn't installed.
    private func open(_ urls: ArraySlice<URL>) {
        guard let url = urls.first else { return }
        openURL(url) { accepted in
            if !accepted { open(urls.dropFirst()) }
        }
    }
}
