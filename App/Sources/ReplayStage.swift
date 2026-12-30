import DashKit
import MapKit
import SceneKit
import SwiftUI

/// The 3D map with the car and its line. Moves its camera for every picture the screen draws.
final class ReplayStage: UIView, MKMapViewDelegate {
    private final class Piece: MKPolyline { var petrol = false, done = false, from = 0.0, to = 0.0 }
    private struct Post { let place: Geo, metres: Double, speed: Double, petrol: Bool }

    private let map = MKMapView(), car = SCNView(), body = SCNNode(), eye = SCNNode()
    private let wall = UIView(), sheets = (0..<4).map { _ in CAShapeLayer() }, rims = (0..<4).map { _ in CAShapeLayer() }
    var look = ReplayLook.chase { didSet { if look != oldValue { fresh = true; restyle() } } }
    var satellite = false { didSet { if satellite != oldValue { dress() } } }
    /// Asked for the moment to show, with the time since it was last asked. Without it, someone else calls place.
    var tick: ((Double) -> Date)?
    var version = -1
    /// Room kept at the bottom, so Apple's credit stays in view above anything laid over the map.
    var foot: CGFloat = 0 { didSet { map.layoutMargins = UIEdgeInsets(top: 0, left: 8, bottom: foot, right: 8) } }
    var carScale: CGFloat = 1 { didSet { restyle() } }
    private var link: CADisplayLink?, before: CFTimeInterval = 0
    private var track: Track?, posts: [Post] = [], pieces: [(Piece, MKPolylineRenderer)] = [], top = 1.0
    private var middle = Geo(lat: 0, lon: 0), reach = 0.0, across = 0.0
    private var facing = 0.0, fresh = true, last = Date.distantPast, drawn = -1.0, orbit = 0.0
    private var zoom = 1.0, zoomHeld = 1.0, spin = 0.0, spinHeld = 0.0

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true; backgroundColor = UIColor(Color.night)
        map.delegate = self; map.overrideUserInterfaceStyle = .dark; map.isUserInteractionEnabled = false
        map.showsCompass = false; map.showsScale = false; map.showsBuildings = true
        addSubview(map); addSubview(wall); addSubview(car)
        wall.isUserInteractionEnabled = false; car.isUserInteractionEnabled = false
        (sheets + rims).forEach { wall.layer.addSublayer($0) }
        build(); dress(); restyle()
        addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinch)))
        addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(turn)))
        let twice = UITapGestureRecognizer(target: self, action: #selector(reset)); twice.numberOfTapsRequired = 2; addGestureRecognizer(twice)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layoutSubviews() { super.layoutSubviews(); map.frame = bounds; wall.frame = bounds; fresh = true }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        link?.invalidate(); link = nil
        guard window != nil, tick != nil else { return }
        let l = CADisplayLink(target: self, selector: #selector(turnOver)); l.add(to: .main, forMode: .common); link = l; before = 0
    }
    @objc private func turnOver(_ l: CADisplayLink) {
        let dt = before == 0 ? 0 : min(0.1, l.timestamp - before); before = l.timestamp
        if let t = tick?(dt) { place(t, dt) }
    }

    // MARK: Looking around

    @objc private func pinch(_ g: UIPinchGestureRecognizer) { if g.state == .began { zoomHeld = zoom }; zoom = max(0.35, min(4, zoomHeld / Double(g.scale))) }
    @objc private func turn(_ g: UIPanGestureRecognizer) { if g.state == .began { spinHeld = spin }; spin = spinHeld - Double(g.translation(in: self).x) * 0.4 }
    @objc private func reset() { zoom = 1; spin = 0 }

    // MARK: Drawing

    private func dress() {
        if satellite { map.preferredConfiguration = MKImageryMapConfiguration(elevationStyle: .realistic) }
        else {
            let c = MKStandardMapConfiguration(elevationStyle: .flat, emphasisStyle: .muted)
            c.pointOfInterestFilter = .excludingAll; map.preferredConfiguration = c
        }
    }
    private func restyle() {
        wall.isHidden = look != .trip
        let s: CGFloat = (look == .chase ? 150 : look == .split ? 116 : 64) * carScale
        car.bounds = CGRect(x: 0, y: 0, width: s, height: s)
        for (_, r) in pieces { r.lineWidth = look == .trip ? 4 : 9; r.setNeedsDisplay() }
    }

    /// Only the part between these moments is drawn when a limit is given.
    func show(_ t: Track, _ log: CarLog, only: ClosedRange<Date>? = nil) {
        track = t; fresh = true; drawn = -1
        map.removeOverlays(map.overlays); pieces = []
        let a = only.map { t.metres(at: $0.lowerBound) } ?? 0, b = only.map { t.metres(at: $0.upperBound) } ?? t.distance
        var cuts: [(Double, Double, Bool)] = [], at = a
        for s in log.petrolSpans(t.start, t.end) {
            let x = max(a, t.metres(at: s.start)), y = min(b, t.metres(at: s.end))
            guard y > x + 1 else { continue }
            if x > at { cuts.append((at, x, false)) }
            cuts.append((x, y, true)); at = y
        }
        if at < b { cuts.append((at, b, false)) }
        for done in [false, true] {
            for c in cuts {
                let g = t.part(c.0, c.1).map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon) }
                guard g.count > 1 else { continue }
                let p = Piece(coordinates: g, count: g.count); p.petrol = c.2; p.done = done; p.from = c.0; p.to = c.1
                let r = MKPolylineRenderer(polyline: p); r.lineCap = .round; r.lineJoin = .round
                r.strokeColor = Self.colour(petrol: c.2, done: done); if done { r.strokeEnd = 0 }
                pieces.append((p, r))
            }
        }
        restyle()
        map.addOverlays(pieces.map { $0.0 }, level: .aboveRoads)

        let n = max(40, min(260, Int((b - a) / 20)))
        var speeds: [Double] = [], m: [Double] = []
        // Speed by distance: walk the drive in time and note it as each post is passed.
        var x = 0.0, next = 0
        while x <= t.length, next <= n {
            let o = t.moment(t.start.addingTimeInterval(x))
            while next <= n, o.metres >= a + (b - a) * Double(next) / Double(n) - 0.01 { m.append(a + (b - a) * Double(next) / Double(n)); speeds.append(o.speed); next += 1 }
            x += 1
        }
        top = max(5, speeds.max() ?? 5)
        posts = zip(m, speeds).map { d, s in Post(place: t.point(d), metres: d, speed: s, petrol: cuts.contains { $0.2 && $0.0 <= d && d <= $0.1 }) }
        let lat = posts.map(\.place.lat), lon = posts.map(\.place.lon)
        middle = Geo(lat: ((lat.min() ?? 0) + (lat.max() ?? 0)) / 2, lon: ((lon.min() ?? 0) + (lon.max() ?? 0)) / 2)
        reach = posts.map { $0.place.metres(to: middle) }.max() ?? 0
        // Seen at a slant, so the line runs corner to corner and its height shows.
        if let f = posts.first?.place, let l = posts.max(by: { $0.place.metres(to: f) < $1.place.metres(to: f) })?.place { across = Self.bearing(f, l) - 38 }
    }
    private var settled = false
    func mapViewDidFinishRenderingMap(_ m: MKMapView, fullyRendered: Bool) { settled = fullyRendered }
    func mapViewWillStartRenderingMap(_ m: MKMapView) { settled = false }
    /// Waits for the map to finish arriving, but never longer than this.
    func settle(_ seconds: Double) async {
        let until = Date().addingTimeInterval(seconds)
        repeat { try? await Task.sleep(nanoseconds: 50_000_000) } while !settled && Date() < until && !Task.isCancelled
    }
    func mapView(_ m: MKMapView, rendererFor o: MKOverlay) -> MKOverlayRenderer { pieces.first { $0.0 === o }?.1 ?? MKOverlayRenderer(overlay: o) }

    private static func colour(petrol: Bool, done: Bool) -> UIColor {
        if done { return UIColor(petrol ? Color.coral : Color.sky) }
        return petrol ? UIColor(red: 0.62, green: 0.38, blue: 0.33, alpha: 1) : UIColor(red: 0.42, green: 0.53, blue: 0.61, alpha: 1)
    }
    private static func bearing(_ a: Geo, _ b: Geo) -> Double { atan2((b.lon - a.lon) * cos(a.lat * .pi / 180), b.lat - a.lat) * 180 / .pi }
    private static func move(_ g: Geo, _ metres: Double, _ heading: Double) -> CLLocationCoordinate2D {
        let h = heading * .pi / 180
        return .init(latitude: g.lat + metres * cos(h) / 111_195, longitude: g.lon + metres * sin(h) / (111_195 * cos(g.lat * .pi / 180)))
    }

    /// Shows one moment of the drive.
    func place(_ t: Date, _ dt: Double) {
        guard let k = track, bounds.width > 20, bounds.height > 20 else { return }
        let m = k.moment(t), spot = Geo(lat: m.lat, lon: m.lon)
        let aim = k.heading(m.metres + 14, reach: 20)
        if fresh || abs(t.timeIntervalSince(last)) > 4 && look != .trip { facing = aim }
        var turn = (aim - facing).truncatingRemainder(dividingBy: 360)
        if turn > 180 { turn -= 360 } else if turn < -180 { turn += 360 }
        facing += turn * min(1, dt * 1.9)
        fresh = false; last = t

        let camera: MKMapCamera
        switch look {
        case .chase:
            let d = (250 + min(36, m.speed) * 7) * zoom
            camera = MKMapCamera(lookingAtCenter: Self.move(spot, d * 0.13, facing + spin), fromDistance: d, pitch: 66, heading: facing + spin)
        case .split:
            let d = (430 + min(36, m.speed) * 9) * zoom
            camera = MKMapCamera(lookingAtCenter: Self.move(spot, d * 0.05, facing + spin), fromDistance: d, pitch: 48, heading: facing + spin)
        case .trip:
            orbit += dt * 0.12
            // A long trip doesn't fit with any height to it, so the view travels along instead.
            let whole = max(700, reach * max(3, 3.1 * Double(bounds.height / bounds.width))), d = min(26_000, whole) * zoom, c = whole > 26_000 ? spot : middle
            camera = MKMapCamera(lookingAtCenter: .init(latitude: c.lat, longitude: c.lon), fromDistance: d, pitch: 58, heading: across + 13 * sin(orbit) + spin)
        }
        map.camera = camera
        let to = map.camera

        SCNTransaction.begin(); SCNTransaction.disableActions = true
        let tilt = Double(to.pitch) * .pi / 180, away = 15.0
        eye.position = SCNVector3(0, away * cos(tilt) + 0.6, away * sin(tilt)); eye.eulerAngles = SCNVector3(-(.pi / 2 - tilt), 0, 0)
        body.eulerAngles = SCNVector3(0, -(m.heading - to.heading) * .pi / 180, 0)
        SCNTransaction.commit()
        car.center = map.convert(.init(latitude: m.lat, longitude: m.lon), toPointTo: self)

        if abs(m.metres - drawn) > (look == .trip ? reach / 200 : 3) {
            drawn = m.metres
            for (p, r) in pieces where p.done {
                let e = CGFloat(max(0, min(1, (m.metres - p.from) / max(1, p.to - p.from))))
                if r.strokeEnd != e { r.strokeEnd = e; r.setNeedsDisplay() }
            }
        }
        if look == .trip { raise(to, m.metres) }
    }

    /// Draws the line standing up from the map, taller where the car was faster.
    private func raise(_ c: MKMapCamera, _ gone: Double) {
        let g = Geo(lat: c.centerCoordinate.latitude, lon: c.centerCoordinate.longitude), d = c.centerCoordinateDistance, h = c.heading
        // On flat ground the scale changes evenly down the screen, so two measurements give it everywhere.
        func scale(_ ahead: Double) -> (y: Double, k: Double) {
            let o = Self.move(g, ahead, h), p = map.convert(o, toPointTo: wall), q = map.convert(Self.move(Geo(lat: o.latitude, lon: o.longitude), d * 0.03, h + 90), toPointTo: wall)
            return (Double(p.y), hypot(Double(q.x - p.x), Double(q.y - p.y)) / (d * 0.03))
        }
        let near = scale(0), far = scale(d * 0.3), slope = abs(far.y - near.y) < 1 ? 0 : (far.k - near.k) / (far.y - near.y)
        let lift = sin(Double(c.pitch) * .pi / 180) * d * 0.13 / top, turn = h * .pi / 180
        let paths = (0..<4).map { _ in CGMutablePath() }, edges = (0..<4).map { _ in CGMutablePath() }
        var was: (foot: CGPoint, head: CGPoint)?, kind = -1
        for p in posts {
            let off = (y: (p.place.lat - g.lat) * 111_195, x: (p.place.lon - g.lon) * 111_195 * cos(g.lat * .pi / 180))
            // Nothing behind the viewer.
            if off.x * sin(turn) + off.y * cos(turn) < -d * 0.6 { was = nil; kind = -1; continue }
            let foot = map.convert(.init(latitude: p.place.lat, longitude: p.place.lon), toPointTo: wall)
            let k = max(0, near.k + (Double(foot.y) - near.y) * slope), head = CGPoint(x: foot.x, y: foot.y - CGFloat((p.speed + top * 0.04) * lift * k))
            let now = (p.petrol ? 1 : 0) + (p.metres <= gone ? 2 : 0)
            if let w = was {
                // Every panel is wound the same way round. Otherwise the way back would cancel out the way there.
                let panel = foot.x >= w.foot.x ? [w.foot, w.head, head, foot] : [foot, head, w.head, w.foot]
                paths[now].addLines(between: panel); paths[now].closeSubpath()
                if now != kind { edges[now].move(to: w.head) }
                edges[now].addLine(to: head)
            }
            was = (foot, head); kind = was == nil ? -1 : now
        }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for i in 0..<4 {
            let u = Self.colour(petrol: i % 2 == 1, done: i > 1)
            sheets[i].path = paths[i]; sheets[i].fillColor = u.withAlphaComponent(i > 1 ? 0.78 : 0.4).cgColor
            rims[i].path = edges[i]; rims[i].fillColor = nil; rims[i].strokeColor = u.cgColor; rims[i].lineWidth = 1.5; rims[i].lineJoin = .round
        }
        CATransaction.commit()
    }

    // MARK: The car

    private func build() {
        func paint(_ c: UIColor, _ shine: CGFloat = 0.5) -> SCNMaterial { let m = SCNMaterial(); m.lightingModel = .blinn; m.diffuse.contents = c; m.specular.contents = UIColor(white: shine, alpha: 1); return m }
        func slab(_ pts: [(Double, Double)], _ width: CGFloat, _ round: CGFloat, _ m: SCNMaterial) -> SCNNode {
            let p = UIBezierPath(); p.move(to: CGPoint(x: pts[0].0, y: pts[0].1)); pts.dropFirst().forEach { p.addLine(to: CGPoint(x: $0.0, y: $0.1)) }; p.close()
            let s = SCNShape(path: p, extrusionDepth: width); s.chamferRadius = round; s.materials = [m]
            // Drawn side on with the nose to the right, then turned to face away from the viewer.
            let n = SCNNode(geometry: s); n.eulerAngles.y = .pi / 2; return n
        }
        let green = paint(UIColor(red: 0.13, green: 0.42, blue: 0.33, alpha: 1), 0.8), glass = paint(UIColor(red: 0.05, green: 0.07, blue: 0.09, alpha: 1), 1), dark = paint(UIColor(white: 0.07, alpha: 1), 0.2)
        body.addChildNode(slab([(-2.3, 0.35), (2.25, 0.35), (2.35, 0.75), (2.2, 1.02), (1.0, 1.12), (-2.2, 1.12), (-2.35, 0.8)], 1.86, 0.12, green))
        body.addChildNode(slab([(-2.1, 1.08), (1.05, 1.08), (0.25, 1.62), (-1.75, 1.62)], 1.62, 0.1, glass))
        body.addChildNode(slab([(-1.8, 1.58), (0.28, 1.58), (0.1, 1.7), (-1.65, 1.7)], 1.5, 0.05, green))
        for (x, z) in [(-0.88, -1.42), (0.88, -1.42), (-0.88, 1.42), (0.88, 1.42)] {
            let w = SCNCylinder(radius: 0.38, height: 0.26); w.materials = [dark]
            let n = SCNNode(geometry: w); n.eulerAngles.z = .pi / 2; n.position = SCNVector3(x, 0.38, z); body.addChildNode(n)
        }
        let red = paint(UIColor(red: 1, green: 0.2, blue: 0.16, alpha: 1)); red.emission.contents = UIColor(red: 0.8, green: 0.08, blue: 0.05, alpha: 1)
        let bar = SCNBox(width: 1.6, height: 0.1, length: 0.06, chamferRadius: 0.02); bar.materials = [red]
        let b = SCNNode(geometry: bar); b.position = SCNVector3(0, 0.92, 2.37); body.addChildNode(b)
        let ground = SCNPlane(width: 3.4, height: 6); let shade = SCNMaterial(); shade.lightingModel = .constant; shade.isDoubleSided = true; shade.writesToDepthBuffer = false
        shade.diffuse.contents = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64)).image { c in
            let g = CGGradient(colorsSpace: nil, colors: [UIColor(white: 0, alpha: 0.75).cgColor, UIColor(white: 0, alpha: 0).cgColor] as CFArray, locations: [0.35, 1])
            if let g = g { c.cgContext.drawRadialGradient(g, startCenter: CGPoint(x: 32, y: 32), startRadius: 0, endCenter: CGPoint(x: 32, y: 32), endRadius: 32, options: []) }
        }
        ground.materials = [shade]; let s = SCNNode(geometry: ground); s.eulerAngles.x = -.pi / 2; s.position.y = 0.02; s.renderingOrder = -1; body.addChildNode(s)

        let scene = SCNScene(); scene.rootNode.addChildNode(body)
        let c = SCNCamera(); c.fieldOfView = 27; c.zNear = 0.5; c.zFar = 60; eye.camera = c; scene.rootNode.addChildNode(eye)
        let sun = SCNNode(); sun.light = SCNLight(); sun.light!.type = .directional; sun.light!.intensity = 1100; sun.eulerAngles = SCNVector3(-0.9, 0.5, 0); scene.rootNode.addChildNode(sun)
        let sky = SCNNode(); sky.light = SCNLight(); sky.light!.type = .ambient; sky.light!.intensity = 520; scene.rootNode.addChildNode(sky)
        car.scene = scene; car.pointOfView = eye; car.backgroundColor = .clear; car.isOpaque = false; car.antialiasingMode = .multisampling4X
    }
}

struct StageView: UIViewRepresentable {
    @ObservedObject var model: ReplayModel
    func makeUIView(context: Context) -> ReplayStage {
        let s = ReplayStage(); s.tick = { [weak model] dt in MainActor.assumeIsolated { model?.step(dt) ?? Date() } }
        return s
    }
    func updateUIView(_ s: ReplayStage, context: Context) {
        s.look = model.look; s.satellite = model.satellite
        if s.version != model.version, let t = model.track { s.version = model.version; s.show(t, model.log) }
    }
}
