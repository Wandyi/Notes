// Generates "Envoy: per-stream load balancing" tutorial video.
// Native macOS only: CoreGraphics frames + `say` narration + AVFoundation mux.
//
// usage: build_video <workdir> <out.mp4>            full render
//        build_video <workdir> still <t1,t2,...>    PNG stills at those times
import Foundation
import CoreGraphics
import CoreText
import AVFoundation
import ImageIO

let W = 1280, H = 720, FPS = 30

// MARK: - Basics
func C(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: a)
}
func clampD(_ v: Double, _ a: Double = 0, _ b: Double = 1) -> Double { min(max(v, a), b) }
func cl(_ v: CGFloat) -> CGFloat { min(max(v, 0), 1) }
func ease(_ v: Double) -> CGFloat { let t = clampD(v); return CGFloat(t * t * (3 - 2 * t)) }
func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat { a + (b - a) * t }

let ink = C(0xe8eefb), muted = C(0x8fa1c2), panel = C(0x131d33), edge = C(0x2b3a5c)
let agentHex: [UInt32] = [0x38bdf8, 0xa78bfa, 0xfb923c]
let envHex: UInt32 = 0x34d399, podHex: UInt32 = 0xf472b6, amberHex: UInt32 = 0xfacc15
let redHex: UInt32 = 0xf87171, upHex: UInt32 = 0x2dd4bf

// MARK: - Geometry
let laneY: [CGFloat] = [325, 410, 495]
let agentX: CGFloat = 20, agentW: CGFloat = 120
let podX: CGFloat = 1140, podW: CGFloat = 120
let envX: CGFloat = 250, envY: CGFloat = 200, envW: CGFloat = 780, envH: CGFloat = 385
let colW: CGFloat = 134, colGap: CGFloat = 10, colX0: CGFloat = 285
let colY: CGFloat = 225, colH: CGFloat = 340
func colX(_ i: Int) -> CGFloat { colX0 + CGFloat(i) * (colW + colGap) }
func colCX(_ i: Int) -> CGFloat { colX(i) + colW / 2 }

let podOf = [0, 1, 2, 0, 1, 2]            // stream index -> pod index (s1..s6)
func agentOf(_ k: Int) -> Int { k / 2 }
func off(_ k: Int) -> CGFloat { k % 2 == 0 ? 0 : 40 }
func laneC(_ k: Int) -> CGFloat { laneY[agentOf(k)] }
func laneS(_ k: Int) -> CGFloat { laneY[agentOf(k)] + (k % 2 == 0 ? -15 : 15) }
func lanePod(_ k: Int) -> CGFloat { laneY[podOf[k]] }
func ss(_ a: CGFloat, _ b: CGFloat, _ v: CGFloat) -> CGFloat {
    let t = min(max((v - a) / (b - a), 0), 1); return t * t * (3 - 2 * t)
}
/// y position of stream k's path at horizontal position x
func yAt(_ k: Int, _ x: CGFloat) -> CGFloat {
    laneC(k) + (laneS(k) - laneC(k)) * ss(496, 563, x) + (lanePod(k) - laneS(k)) * ss(760, 830, x)
}
func lockMode(_ x: CGFloat) -> Int {   // 0 none, 1 closed (encrypted), 2 open (being opened/closed)
    let c0 = colCX(0), c4 = colCX(4)
    if x < c0 - 14 { return 1 }
    if x < c0 + 14 { return 2 }
    if x < c4 - 14 { return 0 }
    if x < c4 + 14 { return 2 }
    return 1
}

// MARK: - Drawing primitives
func rrPath(_ r: CGRect, _ rad: CGFloat) -> CGPath {
    let m = min(rad, r.height / 2, r.width / 2)
    return CGPath(roundedRect: r, cornerWidth: m, cornerHeight: m, transform: nil)
}
func box(_ c: CGContext, _ r: CGRect, _ rad: CGFloat, fill: CGColor?, stroke: CGColor? = nil, lw: CGFloat = 1) {
    let p = rrPath(r, rad)
    if let f = fill { c.setFillColor(f); c.addPath(p); c.fillPath() }
    if let s = stroke { c.setStrokeColor(s); c.setLineWidth(lw); c.addPath(p); c.strokePath() }
}
enum Al { case l, c, r }
func ctFont(_ size: CGFloat, bold: Bool, mono: Bool) -> CTFont {
    let n = mono ? (bold ? "Menlo-Bold" : "Menlo-Regular") : (bold ? "HelveticaNeue-Bold" : "HelveticaNeue")
    return CTFontCreateWithName(n as CFString, size, nil)
}
func ctLine(_ s: String, _ size: CGFloat, _ color: CGColor, bold: Bool, mono: Bool, kern: CGFloat) -> CTLine {
    let attrs: [CFString: Any] = [kCTFontAttributeName: ctFont(size, bold: bold, mono: mono),
                                  kCTForegroundColorAttributeName: color, kCTKernAttributeName: kern]
    let a = CFAttributedStringCreate(nil, s as CFString, attrs as CFDictionary)!
    return CTLineCreateWithAttributedString(a)
}
func width(_ s: String, _ size: CGFloat, bold: Bool = false, mono: Bool = false, kern: CGFloat = 0) -> CGFloat {
    CGFloat(CTLineGetTypographicBounds(ctLine(s, size, ink, bold: bold, mono: mono, kern: kern), nil, nil, nil))
}
func text(_ c: CGContext, _ s: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat, _ color: CGColor,
          bold: Bool = false, mono: Bool = false, al: Al = .l, kern: CGFloat = 0) {
    let l = ctLine(s, size, color, bold: bold, mono: mono, kern: kern)
    let w = CGFloat(CTLineGetTypographicBounds(l, nil, nil, nil))
    let px = al == .l ? x : (al == .c ? x - w / 2 : x - w)
    c.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
    c.textPosition = CGPoint(x: px, y: y)
    CTLineDraw(l, c)
}
func wrap(_ s: String, _ maxW: CGFloat, _ size: CGFloat) -> [String] {
    var lines: [String] = [], cur = ""
    for w in s.split(separator: " ") {
        let t = cur.isEmpty ? String(w) : cur + " " + w
        if width(t, size) > maxW && !cur.isEmpty { lines.append(cur); cur = String(w) } else { cur = t }
    }
    if !cur.isEmpty { lines.append(cur) }
    return lines
}
func circle(_ c: CGContext, _ x: CGFloat, _ y: CGFloat, _ r: CGFloat, fill: CGColor?, stroke: CGColor? = nil, lw: CGFloat = 1) {
    let rect = CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r)
    if let f = fill { c.setFillColor(f); c.fillEllipse(in: rect) }
    if let s = stroke { c.setStrokeColor(s); c.setLineWidth(lw); c.strokeEllipse(in: rect) }
}
func drawLock(_ c: CGContext, _ x: CGFloat, _ y: CGFloat, closed: Bool, a: CGFloat) {
    let col = closed ? C(amberHex, a) : C(envHex, a)
    c.setStrokeColor(col); c.setLineWidth(1.8)
    let sh = closed ? CGRect(x: x - 3.5, y: y - 8, width: 7, height: 9) : CGRect(x: x + 0.5, y: y - 10, width: 7, height: 9)
    c.addPath(rrPath(sh, 3.5)); c.strokePath()
    box(c, CGRect(x: x - 6, y: y - 1, width: 12, height: 9), 2, fill: col)
}
func drawChip(_ c: CGContext, _ k: Int, _ x: CGFloat, _ y: CGFloat, _ a: CGFloat, lock: Int) {
    guard a > 0.02 else { return }
    let hex = agentHex[k / 2]
    c.saveGState()
    c.setShadow(offset: .zero, blur: 9, color: C(hex, 0.8 * a))
    box(c, CGRect(x: x - 17, y: y - 9, width: 34, height: 18), 5, fill: C(hex, a))
    c.restoreGState()
    text(c, "s\(k + 1)", x, y + 4, 11, C(0x0b1220, a), bold: true, al: .c)
    if lock != 0 { drawLock(c, x + 13, y - 12, closed: lock == 1, a: a) }
}
func polyline(_ c: CGContext, _ k: Int, from x0: CGFloat, to x1: CGFloat) {
    guard x1 > x0 else { return }
    var x = x0
    c.move(to: CGPoint(x: x, y: yAt(k, x)))
    while x < x1 { x = min(x + 4, x1); c.addLine(to: CGPoint(x: x, y: yAt(k, x))) }
    c.strokePath()
}

// MARK: - Visual state per frame
struct Pk { var k: Int; var x: CGFloat; var a: CGFloat = 1; var straight = false }
struct Vis {
    var ga: CGFloat = 1, colA: CGFloat = 0, wm: CGFloat = 0
    var hl: [CGFloat] = [0, 0, 0, 0, 0]
    var tubeEnd: CGFloat = 250, tubesOn: CGFloat = 0
    var splitTo: CGFloat = 496, splitA: CGFloat = 0
    var decA: [CGFloat] = [0, 0, 0, 0, 0, 0]
    var up: CGFloat = 0, l4: CGFloat = 0
    var dots: [Int]? = nil, lists: CGFloat = 0
    var card: String? = nil, cardHex: UInt32 = envHex, cardMono = false
    var candK = 0, cand: [Int] = [], candA: CGFloat = 0, winner = -1, winA: CGFloat = 0
    var pk: [Pk] = []
    var step = 0   // 0 none, 1...5 step, 6 recap
}

// MARK: - Scenes
struct Scene { let narr: String; var start = 0.0; var aud = 0.0; var dur = 0.0; var lead = 0.7; var tail = 1.0 }
var scenes: [Scene] = [
    Scene(narr: "Envoy doesn't forward bytes blindly. In this short tutorial, we'll follow one request through Envoy, and see how it balances HTTP/2 traffic one stream at a time.", lead: 1.0, tail: 0.8),
    Scene(narr: "Here is the setup. Three agents on the left, each holding a single long-lived HTTP/2 connection to Envoy. On the right, three gateway pods. Envoy sits in the middle, and its job is to spread the agents' traffic across those pods."),
    Scene(narr: "If Envoy only forwarded bytes, it would be a layer four proxy. Each agent's connection would be glued to one pod, and everything on it would follow, however busy that pod is. So Envoy does something smarter. It terminates the connection, and reads what's inside."),
    Scene(narr: "Step one. TLS termination. Envoy decrypts the traffic from the agent. Until it does, all it can see is opaque, encrypted bytes."),
    Scene(narr: "Step two. The HTTP/2 codec. It parses the byte stream into frames, and sorts them into streams. This is the key move. One connection becomes several independent requests, and Envoy can treat each one separately."),
    Scene(narr: "Step three. Routing. Envoy reads the path header. Here it's the OpenTelemetry Export method, and it matches a route that points at the gateway cluster."),
    Scene(narr: "Step four. Load balancing, per stream. With the least request policy, Envoy uses power of two choices. For each stream, it picks two pods at random, compares how many requests each one is handling right now, and sends the stream to the less busy one. The unit being balanced is the stream. Not the agent, and not the connection."),
    Scene(narr: "Step five. Envoy re-encrypts the stream, and sends it upstream over its own, separate pool of connections to the gateways. Downstream connections and upstream connections are completely independent."),
    Scene(narr: "To recap. Envoy terminates TLS, splits the connection into streams, routes each stream by path, picks a pod per stream with least request, and re-encrypts toward the gateways. Each agent still keeps just one connection, which is cheap for the agent, but its batches land on different pods, spread by current load."),
    Scene(narr: "Remember: Envoy balances streams, not connections.", lead: 0.8, tail: 2.8),
]
var totalDur = 0.0
func sceneIndex(_ t: Double) -> Int {
    var idx = 0
    for i in scenes.indices where scenes[i].start <= t { idx = i }
    return idx
}
func speakText(_ s: String) -> String {
    s.replacingOccurrences(of: "TLS", with: "T L S").replacingOccurrences(of: "HTTP/2", with: "HTTP 2")
}
func sentences(_ s: String) -> [String] {
    var out: [String] = [], cur = ""
    for ch in s {
        cur.append(ch)
        if ".?!".contains(ch) { out.append(cur.trimmingCharacters(in: .whitespaces)); cur = "" }
    }
    if !cur.trimmingCharacters(in: .whitespaces).isEmpty { out.append(cur.trimmingCharacters(in: .whitespaces)) }
    var merged: [String] = [], carry = ""
    for x in out {
        let t = carry.isEmpty ? x : carry + " " + x
        if t.count < 34 { carry = t } else { merged.append(t); carry = "" }
    }
    if !carry.isEmpty { if merged.isEmpty { merged.append(carry) } else { merged[merged.count - 1] += " " + carry } }
    return merged
}

// MARK: - Scene logic
func lin(_ st: Double, _ dur: Double, _ a: CGFloat, _ b: CGFloat, frac: Double = 0.8) -> CGFloat {
    let span = max((dur - 1.8) * frac, 0.5)
    return a + (b - a) * ease((st - 0.8) / span)
}
func trainPk(_ base: CGFloat) -> [Pk] {
    (0..<6).map { k in let x = base - off(k); return Pk(k: k, x: x, a: cl((x - 150) / 25)) }
}
let p2cPairs = [[0, 2], [0, 1], [1, 2], [0, 1], [0, 1], [0, 2]]

func vis(_ i: Int, _ st: Double, _ s: Scene) -> Vis {
    var v = Vis()
    let dur = s.dur
    if i >= 3 && i <= 8 { v.colA = 1; v.tubeEnd = 496; v.tubesOn = 1; v.step = i - 2 }
    switch i {
    case 1:
        v.ga = ease(st / 0.7); v.wm = 1
        v.tubesOn = ease((st - 1.2) / 1.2)
        v.card = "3 agents  ·  1 HTTP/2 connection each  ·  3 gateway pods"
    case 2:
        let tS = 0.7 + 0.6 * s.aud
        let sw = ease((st - tS) / 0.9)
        v.tubesOn = 1; v.colA = sw; v.wm = 1 - sw; v.tubeEnd = 250 + 246 * sw
        v.l4 = 1 - ease((st - tS) / 0.7)
        if st < tS { v.card = "Layer-4 view: bytes forwarded, each connection pinned to one pod"; v.cardHex = redHex }
        else { v.card = "Layer-7 view: Envoy terminates the connection and reads what's inside" }
        if v.l4 > 0.01 {
            let L = 950.0
            for k in 0..<6 {
                let xx = CGFloat(160 + fmod(st * 170 + L * 2 - Double(off(k)) + Double(k / 2) * 130, L))
                v.pk.append(Pk(k: k, x: xx, a: cl((xx - 150) / 25) * cl((1125 - xx) / 25) * v.l4, straight: true))
            }
        }
        v.step = 0
    case 3:
        v.hl[0] = ease(st / 0.6)
        v.card = "TLS termination: Envoy decrypts, so it can finally read the bytes"
        v.pk = trainPk(lin(st, dur, 190, 440))
    case 4:
        v.hl[1] = ease(st / 0.6)
        v.splitA = 1; v.splitTo = 496 + (745 - 496) * ease((st - 0.8) / (dur * 0.6))
        v.card = "HTTP/2 codec: 1 connection becomes N independent streams"
        v.pk = trainPk(lin(st, dur, 440, 600))
    case 5:
        v.hl[2] = ease(st / 0.6)
        v.splitA = 1; v.splitTo = 760
        v.card = ":path = /opentelemetry.../Export   →   cluster: gateways"; v.cardMono = true
        v.pk = trainPk(lin(st, dur, 600, 700))
    case 6:
        v.hl[3] = ease(st / 0.6)
        v.splitA = 1; v.splitTo = 760
        let t0 = 0.8, te = dur - 1.3, w = (te - t0) / 6
        var counts = [0, 0, 0]
        v.card = "least_request + P2C: pick 2 random pods, send to the less busy one"
        var loadsBefore = [[Int]]()
        var running = [0, 0, 0]
        for k in 0..<6 { loadsBefore.append(running); running[podOf[k]] += 1 }
        for k in 0..<6 {
            let phi = (st - t0 - Double(k) * w) / w
            let wait = 700 - off(k), appr: CGFloat = 745, hold: CGFloat = k < 3 ? 890 : 850
            var x: CGFloat
            if phi < 0.12 { x = wait }
            else if phi < 0.45 { x = lerp(wait, appr, ease((phi - 0.12) / 0.25)) }
            else if phi < 0.6 { x = appr }
            else if phi < 1.0 { x = lerp(appr, hold, ease((phi - 0.6) / 0.4)) }
            else { x = hold }
            if phi >= 0.5 { counts[podOf[k]] += 1 }
            v.decA[k] = ease((phi - 0.6) / 0.4)
            v.pk.append(Pk(k: k, x: x, a: 1))
            if phi >= 0 && phi < 1.0 {
                let pr = p2cPairs[k], a = pr[0], b = pr[1], win = podOf[k]
                let la = loadsBefore[k][a], lb = loadsBefore[k][b]
                v.candK = k; v.cand = pr
                v.candA = ease((phi - 0.1) / 0.1) * (1 - ease((phi - 0.7) / 0.2))
                v.winner = win; v.winA = ease((phi - 0.45) / 0.1) * (1 - ease((phi - 0.85) / 0.15))
                if phi < 0.45 {
                    v.card = "s\(k + 1): two random pods picked: gw-pod-\(a + 1) and gw-pod-\(b + 1)"
                } else if la == lb {
                    v.card = "s\(k + 1): gw-pod-\(a + 1) has \(la) active, gw-pod-\(b + 1) has \(lb)  →  tie, pick gw-pod-\(win + 1)"
                } else {
                    v.card = "s\(k + 1): gw-pod-\(a + 1) has \(la) active, gw-pod-\(b + 1) has \(lb)  →  gw-pod-\(win + 1) is less busy"
                }
            }
        }
        if st - t0 - 6 * w >= 0 { v.card = "2 streams per pod: load spread evenly, per stream" }
        v.dots = counts
    case 7:
        v.hl[4] = ease(st / 0.6)
        v.splitA = 1; v.splitTo = 760; v.decA = [1, 1, 1, 1, 1, 1]
        v.up = ease(st / 1.0); v.dots = [2, 2, 2]
        let p = ease((st - 0.8) / max((dur - 1.8) * 0.8, 0.5))
        for k in 0..<6 {
            let hold: CGFloat = k < 3 ? 890 : 850, end: CGFloat = k < 3 ? 1100 : 1060
            v.pk.append(Pk(k: k, x: lerp(hold, end, p), a: 1))
        }
        v.lists = ease((Double(p) - 0.9) / 0.1)
        v.card = "Re-encrypt, then a separate upstream pool of connections (Envoy ↔ gateways)"
    case 8:
        v.splitA = 1; v.splitTo = 760; v.decA = [1, 1, 1, 1, 1, 1]
        v.up = 1; v.dots = [2, 2, 2]; v.lists = 1
        let seg = 0.34 * s.aud / 5
        for j in 0..<5 {
            let a0 = 0.7 + Double(j) * seg
            v.hl[j] = ease((st - a0) / 0.3) * (1 - ease((st - (a0 + seg)) / 0.3))
        }
        if st < 0.7 + 0.5 * s.aud { v.card = "TLS terminate  →  streams  →  route  →  LB per stream  →  re-encrypt" }
        else { v.card = "1 connection per agent  ·  batches spread across pods by current load" }
        let L = 920.0
        for k in 0..<6 {
            let xx = CGFloat(190 + fmod(st * 140 + Double(k) * 153, L))
            v.pk.append(Pk(k: k, x: xx, a: cl((xx - 190) / 30) * cl((1115 - xx) / 30)))
        }
        v.step = 6
    default: break
    }
    return v
}

// MARK: - Diagram
func drawDiagram(_ c: CGContext, _ v: Vis, _ t: Double) {
    c.saveGState(); c.setAlpha(v.ga)
    let ga = v.ga

    // top labels
    text(c, "DOWNSTREAM", 135, 172, 12, muted, bold: true, al: .c, kern: 2)
    text(c, "agents ↔ Envoy", 135, 189, 11, muted, al: .c)
    text(c, "ENVOY", 640, 172, 12, C(envHex), bold: true, al: .c, kern: 2)
    text(c, "terminates HTTP/2  ·  routes  ·  balances", 640, 189, 11, muted, al: .c)
    text(c, "UPSTREAM", 1145, 172, 12, muted, bold: true, al: .c, kern: 2)
    text(c, "Envoy ↔ gateways", 1145, 189, 11, muted, al: .c)

    // envoy box
    box(c, CGRect(x: envX, y: envY, width: envW, height: envH), 18, fill: C(envHex, 0.035), stroke: C(envHex, 0.45), lw: 1.5)
    if v.wm > 0 { text(c, "ENVOY", 640, 410 + 22, 72, C(envHex, 0.10 * v.wm), bold: true, al: .c, kern: 6) }

    // columns
    let titles = ["TLS terminate", "HTTP/2 codec", "Route by :path", "LB per stream", "Re-encrypt"]
    let descs = ["decrypt the bytes", "frames → streams", "match the path", "least_request · P2C", "encrypt again"]
    if v.colA > 0.01 {
        for i in 0..<5 {
            let a = v.colA, hl = v.hl[i]
            let r = CGRect(x: colX(i), y: colY, width: colW, height: colH)
            box(c, r, 12, fill: C(0x16243f, 0.9 * a), stroke: C(0x35497a, a), lw: 1)
            if hl > 0.01 {
                c.saveGState()
                c.setShadow(offset: .zero, blur: 18 * hl, color: C(envHex, 0.7 * hl * a))
                box(c, r, 12, fill: C(envHex, 0.10 * hl * a), stroke: C(envHex, 0.95 * hl * a), lw: 2)
                c.restoreGState()
            }
            circle(c, colCX(i), 247, 11, fill: hl > 0.5 ? C(envHex, a) : C(0x2b3a5c, a))
            text(c, "\(i + 1)", colCX(i), 252, 13, hl > 0.5 ? C(0x0b1220, a) : C(0xe8eefb, a), bold: true, al: .c)
            text(c, titles[i], colCX(i), 280, 13, C(0xe8eefb, a * (0.6 + 0.4 * hl)), bold: true, al: .c)
            text(c, descs[i], colCX(i), 551, 11, C(0x8fa1c2, a * (0.7 + 0.3 * hl)), al: .c)
        }
    }

    // L4 straight lines
    if v.l4 > 0.01 {
        c.setLineWidth(2); c.setLineDash(phase: 0, lengths: [8, 6]); c.setLineCap(.round)
        for a in 0..<3 {
            c.setStrokeColor(C(agentHex[a], 0.45 * v.l4))
            c.move(to: CGPoint(x: agentX + agentW, y: laneY[a])); c.addLine(to: CGPoint(x: podX, y: laneY[a])); c.strokePath()
        }
        c.setLineDash(phase: 0, lengths: [])
    }

    // downstream tubes
    if v.tubesOn > 0.01 {
        c.setLineCap(.round)
        for a in 0..<3 {
            let y = laneY[a], x1 = v.tubeEnd
            c.setStrokeColor(C(agentHex[a], 0.20 * v.tubesOn)); c.setLineWidth(12)
            c.move(to: CGPoint(x: 140, y: y)); c.addLine(to: CGPoint(x: x1, y: y)); c.strokePath()
            c.setStrokeColor(C(agentHex[a], 0.85 * v.tubesOn)); c.setLineWidth(2.5)
            c.move(to: CGPoint(x: 140, y: y)); c.addLine(to: CGPoint(x: x1, y: y)); c.strokePath()
            text(c, "1 conn", 195, y - 26, 11, C(agentHex[a], v.tubesOn), bold: true, al: .c)
        }
    }

    // thin per-stream lines
    c.setLineCap(.round)
    if v.splitA > 0.01 {
        for k in 0..<6 {
            c.setLineWidth(2); c.setStrokeColor(C(agentHex[agentOf(k)], 0.5 * v.splitA))
            polyline(c, k, from: 496, to: min(v.splitTo, 760))
        }
    }
    for k in 0..<6 where v.decA[k] > 0.01 {
        c.setLineWidth(2); c.setStrokeColor(C(agentHex[agentOf(k)], 0.5 * v.decA[k]))
        polyline(c, k, from: 760, to: 995)
    }

    // candidate bezier hints (P2C)
    if v.candA > 0.01 {
        let ys = laneS(v.candK)
        c.setLineWidth(1.6); c.setLineDash(phase: 0, lengths: [5, 5])
        for p in v.cand {
            c.setStrokeColor(C(amberHex, 0.55 * v.candA))
            c.move(to: CGPoint(x: 851, y: ys))
            c.addCurve(to: CGPoint(x: podX - 4, y: laneY[p]), control1: CGPoint(x: 960, y: ys), control2: CGPoint(x: 1050, y: laneY[p]))
            c.strokePath()
        }
        c.setLineDash(phase: 0, lengths: [])
    }

    // upstream tubes
    if v.up > 0.01 {
        for p in 0..<3 {
            let y = laneY[p]
            c.setStrokeColor(C(upHex, 0.20 * v.up)); c.setLineWidth(12)
            c.move(to: CGPoint(x: 995, y: y)); c.addLine(to: CGPoint(x: podX, y: y)); c.strokePath()
            c.setStrokeColor(C(upHex, 0.9 * v.up)); c.setLineWidth(2.5)
            c.move(to: CGPoint(x: 995, y: y)); c.addLine(to: CGPoint(x: podX, y: y)); c.strokePath()
            text(c, "own conn", 1068, y - 28, 11, C(upHex, v.up), bold: true, al: .c)
        }
    }

    // agents
    for a in 0..<3 {
        let r = CGRect(x: agentX, y: laneY[a] - 36, width: agentW, height: 72)
        box(c, r, 12, fill: C(0x0f1a30), stroke: C(agentHex[a], 0.85), lw: 1.5)
        text(c, "agent-\(a + 1)", agentX + agentW / 2, laneY[a] - 36 + 22, 14, ink, bold: true, al: .c)
        text(c, "HTTP/2 client", agentX + agentW / 2, laneY[a] - 36 + 40, 11, muted, al: .c)
        text(c, "s\(2 * a + 1) · s\(2 * a + 2)", agentX + agentW / 2, laneY[a] - 36 + 60, 11, C(agentHex[a]), bold: true, al: .c)
    }
    // pods
    for p in 0..<3 {
        let r = CGRect(x: podX, y: laneY[p] - 36, width: podW, height: 72)
        box(c, r, 12, fill: C(0x0f1a30), stroke: C(podHex, 0.85), lw: 1.5)
        if v.candA > 0.01 && v.cand.contains(p) {
            let rr = r.insetBy(dx: -5, dy: -5)
            c.setStrokeColor(C(amberHex, 0.95 * v.candA)); c.setLineWidth(2); c.setLineDash(phase: 0, lengths: [6, 4])
            c.addPath(rrPath(rr, 15)); c.strokePath(); c.setLineDash(phase: 0, lengths: [])
        }
        if v.winA > 0.01 && v.winner == p {
            c.saveGState()
            c.setShadow(offset: .zero, blur: 16 * v.winA, color: C(envHex, 0.9 * v.winA))
            c.setStrokeColor(C(envHex, v.winA)); c.setLineWidth(3)
            c.addPath(rrPath(r.insetBy(dx: -5, dy: -5), 15)); c.strokePath()
            c.restoreGState()
        }
        text(c, "gw-pod-\(p + 1)", podX + podW / 2, laneY[p] - 36 + 20, 14, ink, bold: true, al: .c)
        if let d = v.dots {
            text(c, "active", podX + 10, laneY[p] - 36 + 42, 10, muted)
            for n in 0..<max(d[p], 0) { circle(c, podX + 62 + CGFloat(n) * 13, laneY[p] - 36 + 39, 4.5, fill: C(amberHex)) }
            if d[p] == 0 { text(c, "0", podX + 62, laneY[p] - 36 + 42, 10, muted) }
        }
        if v.lists > 0.01 {
            let ids = (0..<6).filter { podOf[$0] == p }.map { "s\($0 + 1)" }.joined(separator: " · ")
            text(c, ids, podX + podW / 2, laneY[p] - 36 + 62, 11, C(podHex, v.lists), bold: true, al: .c)
        }
    }

    // packets
    for pk in v.pk {
        let y = pk.straight ? laneC(pk.k) : yAt(pk.k, pk.x)
        drawChip(c, pk.k, pk.x, y, pk.a, lock: pk.straight ? 1 : lockMode(pk.x))
    }
    c.restoreGState()
}

func drawCard(_ c: CGContext, _ s: String, hex: UInt32, mono: Bool, a: CGFloat) {
    var size: CGFloat = 21
    while width(s, size, mono: mono) > 900 && size > 12 { size -= 1 }
    box(c, CGRect(x: 160, y: 92, width: 960, height: 52), 14, fill: C(hex, 0.12 * a), stroke: C(hex, 0.7 * a), lw: 1.5)
    text(c, s, 640, 124, size, C(0xf4f8ff, a), bold: !mono, mono: mono, al: .c)
}

func drawHeader(_ c: CGContext, step: Int) {
    text(c, "How Envoy load-balances HTTP/2 streams", 40, 46, 26, ink, bold: true)
    c.setFillColor(C(envHex)); c.fill(CGRect(x: 40, y: 58, width: 56, height: 3))
    if step > 0 {
        let label = step == 6 ? "RECAP" : "STEP \(step) / 5"
        text(c, label, 1240, 44, 13, C(envHex), bold: true, al: .r, kern: 2)
        for n in 0..<5 {
            let on = step == 6 || n < step
            circle(c, 1240 - 8 - CGFloat(4 - n) * 18, 62, 5, fill: on ? C(envHex) : C(0x2b3a5c))
        }
    }
}

func drawCaption(_ c: CGContext, _ s: Scene, _ st: Double) {
    let ss = sentences(s.narr)
    let total = ss.reduce(0) { $0 + $1.count }
    var cum = 0
    for sent in ss {
        let a0 = s.lead + Double(cum) / Double(total) * s.aud
        cum += sent.count
        let a1 = s.lead + Double(cum) / Double(total) * s.aud
        let isFirst = sent == ss.first, isLast = sent == ss.last
        let t0 = isFirst ? -10 : a0 - 0.05, t1 = isLast ? 1e6 : a1 - 0.05
        if st >= t0 && st < t1 {
            let a = (isFirst ? 1 : ease((st - t0) / 0.15)) * (isLast ? 1 : (1 - ease((st - (t1 - 0.12)) / 0.12)))
            let lines = wrap(sent, 1020, 24)
            let lh: CGFloat = 34
            let h = CGFloat(lines.count) * lh + 22
            let cy: CGFloat = 660
            box(c, CGRect(x: 90, y: cy - h / 2, width: 1100, height: h), 16, fill: C(0x050a14, 0.82 * a), stroke: C(0x2b3a5c, 0.9 * a), lw: 1)
            for (n, l) in lines.enumerated() {
                text(c, l, 640, cy - h / 2 + 11 + lh * CGFloat(n) + 25, 24, C(0xf4f8ff, a), al: .c)
            }
            break
        }
    }
}

func drawHero(_ c: CGContext, _ l1: String, _ l2: String?, _ sub: String, _ t: Double, alpha: CGFloat, hero: Bool) {
    c.saveGState(); c.setAlpha(alpha)
    // animated lanes
    let ly: [CGFloat] = [430, 470, 510]
    box(c, CGRect(x: 520, y: 405, width: 240, height: 130), 16, fill: C(envHex, 0.06), stroke: C(envHex, 0.5), lw: 1.5)
    for a in 0..<3 {
        c.setStrokeColor(C(agentHex[a], 0.30)); c.setLineWidth(2)
        c.move(to: CGPoint(x: 140, y: ly[a])); c.addLine(to: CGPoint(x: 1140, y: ly[a])); c.strokePath()
    }
    for k in 0..<6 {
        let L = 1000.0
        let x = CGFloat(140 + fmod(t * 150 + Double(k) * (L / 6), L))
        let a = cl((x - 150) / 30) * cl((1130 - x) / 30)
        let a0 = k / 2
        let y = ly[a0] + (k % 2 == 0 ? -6 : 6) * 0
        let hex = agentHex[a0]
        c.saveGState(); c.setShadow(offset: .zero, blur: 8, color: C(hex, 0.7 * a))
        box(c, CGRect(x: x - 15, y: y - 8, width: 30, height: 16), 5, fill: C(hex, 0.9 * a)); c.restoreGState()
    }
    text(c, "ENVOY", 640, 478, 22, C(envHex, 0.7), bold: true, al: .c, kern: 4)
    text(c, l1, 640, l2 == nil ? 230 : 190, hero ? 54 : 56, ink, bold: true, al: .c)
    if let l2 = l2 { text(c, l2, 640, 262, 56, C(envHex), bold: true, al: .c) }
    text(c, sub, 640, l2 == nil ? 290 : 322, 25, muted, al: .c)
    c.restoreGState()
}

// MARK: - Frame
func renderFrame(_ c: CGContext, _ t: Double) {
    let space = CGColorSpaceCreateDeviceRGB()
    let g = CGGradient(colorsSpace: space, colors: [C(0x0a101d), C(0x101a2f)] as CFArray, locations: [0, 1])!
    c.drawLinearGradient(g, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: CGFloat(H)), options: [])
    let i = sceneIndex(t), s = scenes[i], st = t - s.start
    if i == 0 {
        let a = ease(st / 0.8) * (1 - ease((st - (s.dur - 0.5)) / 0.5))
        drawHero(c, "Envoy doesn't forward", "bytes blindly", "How HTTP/2 traffic gets load-balanced, one stream at a time", t, alpha: a, hero: true)
    } else if i == scenes.count - 1 {
        let a = ease(st / 0.8)
        drawHero(c, "Envoy balances streams,", "not connections", "each agent keeps 1 connection  ·  every stream gets its own pod pick", t, alpha: a, hero: false)
    } else {
        let v = vis(i, st, s)
        drawHeader(c, step: v.step)
        drawDiagram(c, v, t)
        if let card = v.card { drawCard(c, card, hex: v.cardHex, mono: v.cardMono, a: ease(st / 0.4) * v.ga) }
    }
    drawCaption(c, s, st)
}

// MARK: - Plumbing
@discardableResult func sh(_ path: String, _ args: [String]) -> Int32 {
    let p = Process(); p.executableURL = URL(fileURLWithPath: path); p.arguments = args
    try? p.run(); p.waitUntilExit(); return p.terminationStatus
}
func makeContext(_ pb: CVPixelBuffer?) -> CGContext {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    let c: CGContext
    if let pb = pb {
        c = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: W, height: H, bitsPerComponent: 8,
                      bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: space, bitmapInfo: info)!
    } else {
        c = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: info)!
    }
    c.translateBy(x: 0, y: CGFloat(H)); c.scaleBy(x: 1, y: -1)
    c.setShouldAntialias(true); c.setShouldSmoothFonts(true)
    return c
}

let args = CommandLine.arguments
guard args.count >= 3 else { print("usage: build_video <workdir> <out.mp4 | still t1,t2,...>"); exit(1) }
let work = URL(fileURLWithPath: args[1])
try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

// 1. narration audio
for i in scenes.indices {
    let f = work.appendingPathComponent("n\(i).wav")
    if !FileManager.default.fileExists(atPath: f.path) {
        sh("/usr/bin/say", ["-v", "Samantha", "-r", "168", "-o", f.path, "--data-format=LEI16@44100", speakText(scenes[i].narr)])
    }
    let af = try AVAudioFile(forReading: f)
    scenes[i].aud = Double(af.length) / af.processingFormat.sampleRate
}
var tcur = 0.0
for i in scenes.indices {
    scenes[i].start = tcur
    scenes[i].dur = scenes[i].lead + scenes[i].aud + scenes[i].tail
    tcur += scenes[i].dur
}
totalDur = tcur
print(String(format: "total %.1fs", totalDur))
for (i, s) in scenes.enumerated() { print(String(format: "scene %d start %.1f dur %.1f", i, s.start, s.dur)) }

if args[2] == "still" {
    for ts in args[3].split(separator: ",") {
        let t = Double(ts)!
        let c = makeContext(nil)
        renderFrame(c, t)
        let img = c.makeImage()!
        let url = work.appendingPathComponent(String(format: "still_%06.2f.png", t))
        let d = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(d, img, nil); CGImageDestinationFinalize(d)
        print("wrote", url.path)
    }
    exit(0)
}

// 2. mix narration into one track
let sr = 44100.0
let nFrames = AVAudioFrameCount(totalDur * sr)
let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sr, channels: 1, interleaved: false)!
let mix = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: nFrames)!
mix.frameLength = nFrames
let md = mix.floatChannelData![0]
for n in 0..<Int(nFrames) { md[n] = 0 }
for (i, s) in scenes.enumerated() {
    let af = try AVAudioFile(forReading: work.appendingPathComponent("n\(i).wav"))
    let b = AVAudioPCMBuffer(pcmFormat: af.processingFormat, frameCapacity: AVAudioFrameCount(af.length))!
    try af.read(into: b)
    let src = b.floatChannelData![0]
    let o = Int((s.start + s.lead) * sr)
    for n in 0..<Int(b.frameLength) where o + n < Int(nFrames) { md[o + n] = src[n] }
}
let wavURL = work.appendingPathComponent("narration.wav"), m4aURL = work.appendingPathComponent("narration.m4a")
try? FileManager.default.removeItem(at: wavURL); try? FileManager.default.removeItem(at: m4aURL)
do {
    let wf = try AVAudioFile(forWriting: wavURL, settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sr,
        AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false])
    try wf.write(from: mix)
}   // wf released here, which finalizes the WAV header before afconvert reads it
sh("/usr/bin/afconvert", ["-f", "m4af", "-d", "aac", "-b", "128000", wavURL.path, m4aURL.path])

// 3. video frames
let vidURL = work.appendingPathComponent("video.mp4")
try? FileManager.default.removeItem(at: vidURL)
let writer = try AVAssetWriter(outputURL: vidURL, fileType: .mp4)
let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
    AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: W, AVVideoHeightKey: H,
    AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 5_000_000,
                                      AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                                      AVVideoMaxKeyFrameIntervalKey: 60]])
vInput.expectsMediaDataInRealTime = false
let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: vInput, sourcePixelBufferAttributes: [
    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
    kCVPixelBufferWidthKey as String: W, kCVPixelBufferHeightKey as String: H])
writer.add(vInput); writer.startWriting(); writer.startSession(atSourceTime: .zero)
let nVid = Int(ceil(totalDur * Double(FPS)))
for f in 0..<nVid {
    while !vInput.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.002) }
    var pbOpt: CVPixelBuffer?
    CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &pbOpt)
    let pb = pbOpt!
    CVPixelBufferLockBaseAddress(pb, [])
    renderFrame(makeContext(pb), Double(f) / Double(FPS))
    CVPixelBufferUnlockBaseAddress(pb, [])
    adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(f), timescale: CMTimeScale(FPS)))
    if f % 300 == 0 { print("frame \(f)/\(nVid)") }
}
vInput.markAsFinished()
let sem = DispatchSemaphore(value: 0)
writer.finishWriting { sem.signal() }
sem.wait()
if writer.status != .completed { print("video write failed:", writer.error as Any); exit(2) }

// 4. mux
let comp = AVMutableComposition()
let vAsset = AVURLAsset(url: vidURL), aAsset = AVURLAsset(url: m4aURL)
let vt = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!
let at = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!
try vt.insertTimeRange(CMTimeRange(start: .zero, duration: vAsset.duration), of: vAsset.tracks(withMediaType: .video)[0], at: .zero)
try at.insertTimeRange(CMTimeRange(start: .zero, duration: min(aAsset.duration, vAsset.duration)), of: aAsset.tracks(withMediaType: .audio)[0], at: .zero)
let outURL = URL(fileURLWithPath: args[2])
try? FileManager.default.removeItem(at: outURL)
let ex = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetPassthrough)!
ex.outputURL = outURL; ex.outputFileType = .mp4
let sem2 = DispatchSemaphore(value: 0)
ex.exportAsynchronously { sem2.signal() }
sem2.wait()
print("export status:", ex.status.rawValue, ex.error as Any)
print("done ->", outURL.path)
