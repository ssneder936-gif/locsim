import MapKit
import SwiftUI
import UniformTypeIdentifiers

@main
struct LocSimApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

// MARK: - Model

@MainActor
final class SpoofModel: ObservableObject {
    @Published var coordinate: CLLocationCoordinate2D?
    @Published var recenterToken = 0
    @Published var query = ""
    @Published var latText = ""
    @Published var lonText = ""
    @Published var status = "Search or tap the map to place the pin, then press Start."
    @Published var isSpoofing = false
    @Published var busy = false
    @Published var hasPairingFile = PairingStore.exists

    private var timer: Timer?

    /// Called when the user taps the map, drags the pin, searches, or types coordinates.
    /// While spoofing, the new position is sent right away.
    func setPin(_ newCoordinate: CLLocationCoordinate2D, recenter: Bool = false) {
        coordinate = newCoordinate
        latText = String(format: "%.6f", newCoordinate.latitude)
        lonText = String(format: "%.6f", newCoordinate.longitude)
        if recenter { recenterToken += 1 }
        if isSpoofing { Task { await push() } }
    }

    func applyTypedCoordinates() {
        let latitude = Double(latText.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "."))
        let longitude = Double(lonText.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "."))
        guard let latitude, let longitude,
              latitude.isFinite, longitude.isFinite,
              (-90.0...90.0).contains(latitude), (-180.0...180.0).contains(longitude) else {
            status = "Enter a latitude from -90 to 90 and a longitude from -180 to 180."
            return
        }
        setPin(CLLocationCoordinate2D(latitude: latitude, longitude: longitude), recenter: true)
    }

    func search() async {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = text
        do {
            let response = try await MKLocalSearch(request: request).start()
            guard let item = response.mapItems.first else {
                status = "No results for that search."
                return
            }
            setPin(item.placemark.coordinate, recenter: true)
            status = "Pin moved to \(item.name ?? text)."
        } catch {
            status = "Search failed: \(error.localizedDescription)"
        }
    }

    func start() async {
        guard let coordinate else {
            status = "Place the pin first."
            return
        }
        guard hasPairingFile else {
            status = "Import a pairing file first."
            return
        }
        busy = true
        defer { busy = false }
        do {
            try await LocationEngine.shared.setLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
            isSpoofing = true
            KeepAlive.shared.start()
            startTimer()
            status = "Spoofing \(latText), \(lonText). Open Maps to check."
        } catch {
            status = error.localizedDescription
        }
    }

    func stop() async {
        timer?.invalidate()
        timer = nil
        busy = true
        defer { busy = false }
        do {
            try await LocationEngine.shared.clearLocation()
            status = "Real location restored."
        } catch {
            status = error.localizedDescription
        }
        isSpoofing = false
        KeepAlive.shared.stop()
    }

    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: DeviceConfig.resendInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.push() }
        }
    }

    private func push() async {
        guard isSpoofing, let coordinate else { return }
        do {
            try await LocationEngine.shared.setLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        } catch {
            status = "Update failed: \(error.localizedDescription)"
        }
    }

    func importPairing(_ result: Result<URL, Error>) {
        switch result {
        case .success(let url):
            do {
                try PairingStore.importFile(from: url)
                hasPairingFile = true
                status = "Pairing file imported."
            } catch {
                status = "Could not import it: \(error.localizedDescription)"
            }
        case .failure(let error):
            status = "Could not import it: \(error.localizedDescription)"
        }
    }

    func deletePairing() {
        Task {
            if isSpoofing { await stop() }
            PairingStore.remove()
            hasPairingFile = false
            status = "Pairing file deleted."
        }
    }
}

// MARK: - Screen

struct ContentView: View {
    @StateObject private var model = SpoofModel()
    @State private var showImporter = false

    var body: some View {
        MapPicker(coordinate: model.coordinate, recenterToken: model.recenterToken) { model.setPin($0) }
            .ignoresSafeArea()
            .safeAreaInset(edge: .top) { searchBar }
            .safeAreaInset(edge: .bottom) { controls }
            .fileImporter(isPresented: $showImporter, allowedContentTypes: [.item]) { model.importPairing($0) }
    }

    private var searchBar: some View {
        HStack {
            Image(systemName: "magnifyingglass")
            TextField("Search an address or place", text: $model.query)
                .submitLabel(.search)
                .onSubmit { Task { await model.search() } }
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal)
    }

    private var controls: some View {
        VStack(spacing: 10) {
            HStack {
                TextField("Latitude", text: $model.latText)
                    .keyboardType(.numbersAndPunctuation)
                TextField("Longitude", text: $model.lonText)
                    .keyboardType(.numbersAndPunctuation)
                Button("Go") { model.applyTypedCoordinates() }
            }
            .textFieldStyle(.roundedBorder)

            Text(model.status)
                .font(.footnote)
                .multilineTextAlignment(.center)

            if DeviceConfig.pairingPort == nil {
                Text("The pairing port is not set in Config.swift, so Start cannot connect yet.")
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
            }

            HStack {
                Button(model.isSpoofing ? "Stop and restore" : "Start") {
                    Task {
                        if model.isSpoofing {
                            await model.stop()
                        } else {
                            await model.start()
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.busy)

                Menu {
                    Button("Import pairing file") { showImporter = true }
                    if model.hasPairingFile {
                        Button("Delete pairing file", role: .destructive) { model.deletePairing() }
                    }
                } label: {
                    Label("Pairing", systemImage: model.hasPairingFile ? "checkmark.seal" : "key")
                }
            }
        }
        .padding()
        .background(.regularMaterial)
    }
}

// MARK: - Map with a draggable pin

/// Tap the map to move the pin. Touch and hold the pin, then drag it.
struct MapPicker: UIViewRepresentable {
    var coordinate: CLLocationCoordinate2D?
    var recenterToken: Int
    var onPick: (CLLocationCoordinate2D) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        map.addGestureRecognizer(tap)
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        let pin = coordinator.pin

        guard let coordinate else {
            map.removeAnnotation(pin)
            return
        }

        if pin.coordinate.latitude != coordinate.latitude || pin.coordinate.longitude != coordinate.longitude {
            pin.coordinate = coordinate
        }
        if !map.annotations.contains(where: { $0 === pin }) {
            map.addAnnotation(pin)
        }
        if coordinator.lastToken != recenterToken {
            coordinator.lastToken = recenterToken
            let region = MKCoordinateRegion(center: coordinate, latitudinalMeters: 2000, longitudinalMeters: 2000)
            map.setRegion(region, animated: true)
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var parent: MapPicker
        let pin = MKPointAnnotation()
        var lastToken = -1

        init(_ parent: MapPicker) { self.parent = parent }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let map = gesture.view as? MKMapView else { return }
            let point = gesture.location(in: map)
            parent.onPick(map.convert(point, toCoordinateFrom: map))
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            guard annotation === pin else { return nil }
            let identifier = "pin"
            let view = (mapView.dequeueReusableAnnotationView(withIdentifier: identifier) as? MKMarkerAnnotationView)
                ?? MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: identifier)
            view.annotation = annotation
            view.isDraggable = true
            view.canShowCallout = false
            return view
        }

        func mapView(
            _ mapView: MKMapView,
            annotationView view: MKAnnotationView,
            didChange newState: MKAnnotationView.DragState,
            fromOldState oldState: MKAnnotationView.DragState
        ) {
            guard newState == .ending, let dropped = view.annotation?.coordinate else { return }
            view.dragState = .none
            parent.onPick(dropped)
        }
    }
}
