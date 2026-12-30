import Charts
import DashKit
import MapKit
import SwiftUI

/// Apple's map with routes drawn on it.
struct RouteMap: UIViewRepresentable {
    var routes: [(id: String, route: Route)]
    var here: Fix?
    var marks: [Fix] = []
    var centre: CLLocationCoordinate2D?
    var tap: ((CLLocationCoordinate2D) -> Void)?

    final class Dot: MKPointAnnotation { var kind = 0 }
    final class Boss: NSObject, MKMapViewDelegate {
        var parent: RouteMap
        var drawn = "", went: CLLocationCoordinate2D?, dot = Dot()
        init(_ p: RouteMap) { parent = p; dot.kind = 1 }
        func mapView(_ m: MKMapView, rendererFor o: MKOverlay) -> MKOverlayRenderer {
            let r = MKPolylineRenderer(overlay: o); r.strokeColor = UIColor(Color.sky); r.lineWidth = 4; r.lineCap = .round; r.lineJoin = .round; return r
        }
        func mapView(_ m: MKMapView, viewFor a: MKAnnotation) -> MKAnnotationView? {
            guard let d = a as? Dot else { return nil }
            let id = "\(d.kind)", v = m.dequeueReusableAnnotationView(withIdentifier: id) ?? MKAnnotationView(annotation: d, reuseIdentifier: id)
            v.annotation = d
            let size: CGFloat = d.kind == 1 ? 20 : 16
            v.image = UIGraphicsImageRenderer(size: CGSize(width: size, height: size)).image { c in
                UIColor.white.setFill(); c.cgContext.fillEllipse(in: CGRect(x: 0, y: 0, width: size, height: size))
                UIColor(d.kind == 1 ? Color.night : d.kind == 2 ? Color.sky : Color.coral).setFill(); c.cgContext.fillEllipse(in: CGRect(x: 3, y: 3, width: size - 6, height: size - 6))
            }
            return v
        }
        @objc func tapped(_ g: UITapGestureRecognizer) { if let m = g.view as? MKMapView { parent.tap?(m.convert(g.location(in: m), toCoordinateFrom: m)) } }
    }
    func makeCoordinator() -> Boss { Boss(self) }
    func makeUIView(context c: Context) -> MKMapView {
        let m = MKMapView(); m.delegate = c.coordinator; m.overrideUserInterfaceStyle = .dark; m.pointOfInterestFilter = .excludingAll; m.isPitchEnabled = false
        if tap != nil { m.addGestureRecognizer(UITapGestureRecognizer(target: c.coordinator, action: #selector(Boss.tapped))) } else { m.isRotateEnabled = false }
        return m
    }
    func updateUIView(_ m: MKMapView, context c: Context) {
        let b = c.coordinator; b.parent = self
        let key = routes.map { "\($0.id)\($0.route.fixes.count)" }.joined() + "\(marks.count)\(centre?.latitude ?? 0)"
        if key != b.drawn {
            b.drawn = key
            m.removeOverlays(m.overlays); m.removeAnnotations(m.annotations.filter { ($0 as? Dot)?.kind != 1 })
            for r in routes { let p = r.route.fixes.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon) }; m.addOverlay(MKPolyline(coordinates: p, count: p.count)) }
            for f in marks { let d = Dot(); d.coordinate = .init(latitude: f.lat, longitude: f.lon); m.addAnnotation(d) }
            if let p = centre {
                let d = Dot(); d.kind = 2; d.coordinate = p; m.addAnnotation(d)
                if b.went?.latitude != p.latitude { b.went = p; if tap == nil || !m.visibleMapRect.contains(MKMapPoint(p)) { m.setRegion(.init(center: p, latitudinalMeters: 1500, longitudinalMeters: 1500), animated: true) } }
            } else {
                let all = m.overlays.reduce(MKMapRect.null) { $0.union($1.boundingMapRect) }
                if !all.isNull { m.setVisibleMapRect(all, edgePadding: .init(top: 30, left: 30, bottom: 30, right: 30), animated: false) }
            }
        }
        if let h = here {
            b.dot.coordinate = .init(latitude: h.lat, longitude: h.lon)
            if !m.annotations.contains(where: { $0 === b.dot }) { m.addAnnotation(b.dot) }
        } else { m.removeAnnotation(b.dot) }
    }
}

/// Speed along the drive, with where you are in it.
struct SpeedGraph: View {
    let drive: Drive, route: Route, position: TimeInterval
    private var points: [(t: Double, mph: Double)] {
        let all = route.speeds.map { (t: $0.time.timeIntervalSince(drive.start), mph: $0.speed * 2.236936) }.filter { $0.t >= 0 && $0.t <= drive.length }
        let step = max(1, all.count / 150); return stride(from: 0, to: all.count, by: step).map { all[$0] }
    }
    var body: some View {
        let now = route.at(drive.start.addingTimeInterval(position))?.speed.map { Int(($0 * 2.236936).rounded()) }
        VStack(alignment: .leading, spacing: 6) {
            HStack { Text("Speed").font(.subheadline).foregroundStyle(Color.soft); Spacer(); if let n = now { Text("\(n) mph").font(.head(20)).monospacedDigit() } }
            Chart {
                ForEach(Array(points.enumerated()), id: \.offset) { _, p in
                    AreaMark(x: .value("Time", p.t), y: .value("mph", p.mph)).foregroundStyle(Color.deepSky.opacity(0.45))
                    LineMark(x: .value("Time", p.t), y: .value("mph", p.mph)).foregroundStyle(Color.sky)
                }
                RuleMark(x: .value("Now", position)).foregroundStyle(.white)
            }
            .chartXScale(domain: 0...max(1, drive.length)).chartXAxis(.hidden)
            .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { AxisGridLine().foregroundStyle(Color.raised); AxisValueLabel().foregroundStyle(Color.soft) } }
            .frame(height: 90)
            .accessibilityElement().accessibilityLabel("Speed graph").accessibilityValue(now.map { "\($0) miles an hour" } ?? "Not known here")
            Text("Worked out from the car's position, so it's approximate.").font(.caption).foregroundStyle(Color.soft)
        }
    }
}

struct MapScreen: View {
    let open: (Spot) -> Void
    @EnvironmentObject private var hub: Hub
    @EnvironmentObject private var routes: Routes
    @State private var words = ""
    @State private var place: CLLocationCoordinate2D?
    @State private var name = "that place"
    @State private var note: String?
    private var drawn: [(id: String, route: Route)] { hub.library.drives.compactMap { d in routes.route(d).map { (d.id, $0) } } }
    private var passes: [(drive: Drive, time: Date, metres: Double)] {
        guard let p = place else { return [] }
        return hub.library.drives.compactMap { d in routes.route(d)?.closest(lat: p.latitude, lon: p.longitude, within: 200).map { (d, $0.time, $0.metres) } }.filter { $0.time >= $0.drive.start && $0.time < $0.drive.end }
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(Color.soft)
                TextField("Street, town or postcode", text: $words).submitLabel(.search).onSubmit(find).autocorrectionDisabled()
                if !words.isEmpty { Button { words = ""; place = nil } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Color.soft).frame(width: 44, height: 44) }.accessibilityLabel("Clear") }
            }.padding(.leading, 14).frame(minHeight: 48).background(Color.panel, in: RoundedRectangle(cornerRadius: 14)).padding(.horizontal, 20).padding(.vertical, 10)
            if drawn.isEmpty {
                VStack(spacing: 14) {
                    Text(routes.ready ? "No routes yet. They appear after your next look at the camera's card." : "Choose where routes come from: this iPhone, or your car in Home Assistant.").multilineTextAlignment(.center).foregroundStyle(Color.soft)
                    if let p = routes.problem { Text(p).font(.footnote).foregroundStyle(Color.coral) }
                    NavigationLink("Set up routes") { RouteSettings() }.buttonStyle(Pill(fill: .sky, ink: .ink))
                }.padding(30).frame(maxHeight: .infinity)
            } else {
                RouteMap(routes: drawn, centre: place) { p in place = p; name = "that place"; note = nil }.accessibilityLabel("Map of your drives")
                VStack(alignment: .leading, spacing: 10) {
                    if let n = note { Text(n).foregroundStyle(Color.soft) }
                    else if place == nil { Text("Tap the map, or search, to find footage from a place.").foregroundStyle(Color.soft) }
                    else if passes.isEmpty { Text("No footage within 200 m of \(name).").foregroundStyle(Color.soft) }
                    else {
                        Text(passes.count == 1 ? "1 drive passed here" : "\(passes.count) drives passed here").font(.head(20))
                        ScrollView { VStack(spacing: 0) { ForEach(passes, id: \.drive.id) { p in
                            Button { open(Spot(drive: p.drive, at: max(0, p.time.timeIntervalSince(p.drive.start) - 8))) } label: {
                                HStack { Text("\(Say.day(p.time)), \(Say.clock(p.time))").font(.head(18, .semibold)); Spacer(); Text("\(Int(p.metres)) m away").font(.subheadline).foregroundStyle(Color.soft); Image(systemName: "play.fill").foregroundStyle(Color.sky) }.frame(minHeight: 48).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        } } }.frame(maxHeight: 200)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(20).background(Color.night)
            }
        }.background(Color.night).navigationTitle("Map").navigationBarTitleDisplayMode(.inline)
        .task {
            await routes.load(hub.library.drives)
            #if DEBUG
            if Launch.value("-screen") == "map" { try? await Task.sleep(nanoseconds: 2_000_000_000); place = .init(latitude: 52.9445, longitude: -1.1950) }
            #endif
        }
    }
    private func find() {
        let r = MKLocalSearch.Request(); r.naturalLanguageQuery = words
        Task {
            guard let i = try? await MKLocalSearch(request: r).start().mapItems.first else { note = "Couldn't find that. Searching needs an internet connection."; return }
            note = nil; name = i.name ?? "that place"; place = i.placemark.coordinate
        }
    }
}

struct LogScreen: View {
    let open: (Spot) -> Void
    @EnvironmentObject private var hub: Hub
    @EnvironmentObject private var routes: Routes
    private var rows: [LogRow] { hub.library.drives.map { LogRow($0, routes.route($0)) } }
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                let miles = rows.compactMap(\.metres).reduce(0, +) / 1609.344, time = rows.reduce(0) { $0 + $1.end.timeIntervalSince($1.start) }
                HStack(alignment: .top, spacing: 28) {
                    big("\(rows.count)", rows.count == 1 ? "drive" : "drives"); big(Say.long(max(1, time)), "recorded"); if miles > 0 { big(String(format: "%.0f", miles), "miles") }
                }.padding(.vertical, 16)
                if !routes.ready { NavigationLink { RouteSettings() } label: { Banner(icon: "map", text: "Turn on routes to add distance and top speed.") }.buttonStyle(.plain).padding(.bottom, 10) }
                ForEach(hub.library.drives) { d in
                    let r = LogRow(d, routes.route(d))
                    Button { open(Spot(drive: d)) } label: {
                        HStack(alignment: .firstTextBaseline) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(Say.day(d.start)), \(Say.time(d.start)) to \(Say.time(d.end))").font(.head(18, .semibold))
                                Text([Say.long(d.length), r.top.map { "top \(Int(($0 * 2.236936).rounded())) mph" }, r.events > 0 ? "\(r.events) event\(r.events == 1 ? "" : "s")" : nil].compactMap { $0 }.joined(separator: ", ")).font(.subheadline).foregroundStyle(Color.soft)
                            }
                            Spacer()
                            Text(r.metres.map { String(format: "%.1f mi", $0 / 1609.344) } ?? "").font(.head(20)).monospacedDigit()
                        }.padding(.vertical, 12).overlay(alignment: .bottom) { Rectangle().fill(Color.raised).frame(height: 1) }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }.padding(.horizontal, 20)
        }.background(Color.night).navigationTitle("Drive log").navigationBarTitleDisplayMode(.inline)
        .toolbar { if let u = file { ShareLink(item: u) { Image(systemName: "square.and.arrow.up") }.accessibilityLabel("Share as a spreadsheet") } }
        .task { await routes.load(hub.library.drives) }
    }
    private func big(_ n: String, _ w: String) -> some View { VStack(alignment: .leading, spacing: 0) { Text(n).font(.head(30)).monospacedDigit(); Text(w).font(.subheadline).foregroundStyle(Color.soft) } }
    private var file: URL? {
        guard !rows.isEmpty else { return nil }
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("Drive log.csv")
        return (try? Data(LogRow.csv(rows).utf8).write(to: u)) == nil ? nil : u
    }
}

struct RouteSettings: View {
    @EnvironmentObject private var routes: Routes
    @EnvironmentObject private var hub: Hub
    @State private var token = ""
    @State private var found: [HomeAssistant.Tracker] = []
    @State private var note: String?
    @State private var busy = false
    var body: some View {
        List {
            Section {
                Toggle("Record with this iPhone", isOn: Binding(get: { routes.usePhone }, set: { routes.usePhone = $0; routes.objectWillChange.send() }))
                if routes.usePhone {
                    if routes.permission == .denied || routes.permission == .restricted { Link("Allow location in Settings", destination: URL(string: UIApplication.openSettingsURLString)!) }
                    else if routes.permission == .authorizedWhenInUse { Button("Allow all the time, so it works with the screen off") { routes.askPermission() } }
                    if routes.recording { Label("Recording your route now", systemImage: "location.fill") }
                }
            } footer: { Text("The most accurate, and the only way to spot hard braking. It starts by itself when you drive off and stops five minutes after you park. Uses some battery while driving.") }
            Section {
                TextField("Address, such as https://home.example.com", text: routes.$address).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                SecureField(routes.token.isEmpty ? "Long-lived access token" : "Token saved. Type to replace it", text: $token)
                Button { connect() } label: { HStack { Text("Find my car"); Spacer(); if busy { ProgressView() } } }.disabled(busy || routes.address.isEmpty || (token.isEmpty && routes.token.isEmpty))
                ForEach(found) { t in Button { routes.tracker = t.id; routes.trackerName = t.name; routes.forgetTries(); routes.objectWillChange.send(); Task { await routes.load(hub.library.drives) } } label: { HStack { Text(t.name); Spacer(); if routes.tracker == t.id { Image(systemName: "checkmark") } } } }
                if found.isEmpty, !routes.tracker.isEmpty { LabeledContent("Using", value: routes.trackerName) }
                if let n = note ?? routes.problem { Text(n).font(.footnote).foregroundStyle(Color.coral) }
            } header: { Text("Your car in Home Assistant") } footer: { Text("Covers past drives too, as far back as Home Assistant keeps history. In Home Assistant, open your profile, then Security, to make a long-lived access token. It stays in this iPhone's Keychain, and this app only reads.") }
            Section { Button("Forget all routes", role: .destructive) { routes.forgetAll(); ReplayFile.forgetAll() } }
        }.scrollContentBackground(.hidden).background(Color.night).navigationTitle("Routes").navigationBarTitleDisplayMode(.inline)
    }
    private func connect() {
        if !token.isEmpty { routes.token = token; token = "" }
        guard let h = routes.home else { note = LinkError.address.localizedDescription; return }
        busy = true; note = nil
        Task {
            defer { busy = false }
            do { found = try await h.trackers(); if found.isEmpty { note = "Home Assistant has no trackers with a position." } } catch { note = error.localizedDescription }
        }
    }
}
