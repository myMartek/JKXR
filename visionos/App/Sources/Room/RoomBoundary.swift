// The play area in the game: how near the player is to its edge, and what is shown for it (KLRoomGuard.mode, a setting of
// the app). Adapted from Klepton (MIT, Copyright (c) 2026 Max Thomas; license text third_party/klepton/LICENSE), fork
// https://github.com/myMartek/Klepton branch avp-play, toolchain 973 (0530d51), visionos/Sources/KleptonBoundary.swift, by
// way of the Skyrim VR port for the Vision Pro (VXRuntime/xros/app/Sources/Room/VXRoomBoundary.swift, commit 619d504).
// The same rules and the same look; what differs is where it is drawn:
//
//  - Klepton draws inside its composite pass with vertex amplification. Here every eye is its own pass over the finished eye
//    image, on the command buffer that presents it (TBXR_Common.mm, TBXR_submitFrame: JKXR_Raum_Bild, then JKXR_Raum_Auge
//    per eye), through the eye's rasterization rate map, as the performance panel (Leistung/Leistungsanzeige.swift).
//    No depth test: the wall lies over the game's picture, as Klepton's does over the game and its panels.
//  - Klepton hands the room to the game (an emulated Guardian) and stops at the game's own passthrough. JKXR asks for
//    neither and never shows the room (its space is a full one), so neither is here.
//
//  - wall: a see-through grid on the edge of the area, barely there when the head comes within 35 cm of it (a hand 25 cm),
//    clearer the nearer, and lit only round the part that is near; never more than about half opaque.
//  - room: the game turns see-through near the edge so the real room shows. Only in a mixed space; JKXR's is full, so the
//    wall is drawn instead (as Klepton and Skyrim VR do in a full space).
//
// Only the distance across the floor counts: the area is a shape on the floor, so a controller held low or swung at the
// floor never sets it off. The room is found through this app's own world anchor for it (KLRoomStore.anchors), which
// the start window's check (KLRoomFlow, purpose .check) has made sure exists; the game's world tracking (Bridge/
// WorldTracking.m, TBXR_visionOS_WatchWorldAnchors) brings it back. Until it comes back nothing is shown.
import Foundation
import Metal
import simd

final class RoomBoundary: @unchecked Sendable {
    private let lock = NSLock()
    fileprivate struct Active {
        let room: KLRoomRecord
        var rawFromRoom: simd_float4x4
        let sdf: [Float]
        let wallVerts: MTLBuffer?
        let wallCount: Int
    }
    private var active: Active?
    private let device: MTLDevice
    private let rooms: [KLRoomRecord]
    private let anchorRoom: [UUID: UUID]
    private let mode: KLRoomGuard.Mode
    let stationary: Bool
    private var pipes: [MTLPixelFormat: (wall: MTLRenderPipelineState, fade: MTLRenderPipelineState)] = [:]
    private var library: MTLLibrary?
    private var placed: [UUID: (room: KLRoomRecord, rawFromRoom: simd_float4x4)] = [:]
    private var sdfOf: [UUID: [Float]] = [:]
    private var lastHead: SIMD3<Float>?
    private var nextRoomCheck = 0
    private var watching = false
    private var said = Set<String>()
    private var lastNear: Float = 0
    private var centred = false

    /// nil where there is nothing to show: the play area is off, its edge set to show nothing, or no room is measured.
    static func make(device: MTLDevice) -> RoomBoundary? {
        guard KLRoomGuard.enabled else { roomLog("[room] play area: off in this game"); return nil }
        let mode = KLRoomGuard.mode
        guard mode != .off else { roomLog("[room] play area: shown as nothing (the setting)"); return nil }
        let stationary = KLRoomGuard.style == .stationary
        let rooms = stationary ? [] : KLRoomStore.load()
        guard stationary || !rooms.isEmpty else { roomLog("[room] play area: no room measured — nothing to show"); return nil }
        return RoomBoundary(device: device, mode: mode, rooms: rooms, stationary: stationary)
    }

    private init(device: MTLDevice, mode: KLRoomGuard.Mode, rooms: [KLRoomRecord], stationary: Bool) {
        self.device = device
        self.mode = mode
        self.rooms = rooms
        self.stationary = stationary
        var map: [UUID: UUID] = [:]
        for (room, anchor) in KLRoomStore.anchors { map[anchor] = room }
        anchorRoom = map
        do { library = try device.makeLibrary(source: Self.msl, options: nil) }
        catch { roomLog("[room] play area: the shaders failed to build: \(error) — nothing shown") }
        if stationary {
            roomLog("[room] play area: stationary, a circle of %.2f m round the player, shown as %@", KLRoomGuard.stationaryRadius, mode.rawValue)
        } else {
            roomLog("[room] play area: shown as %@, %d measured room(s), this app knows %d of them", mode.rawValue, rooms.count, map.count)
        }
    }

    private func pipelines(_ format: MTLPixelFormat) -> (wall: MTLRenderPipelineState, fade: MTLRenderPipelineState)? {
        if let p = pipes[format] { return p }
        guard let lib = library else { return nil }
        func make(_ v: String, _ f: String, fade: Bool) -> MTLRenderPipelineState? {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = lib.makeFunction(name: v)
            d.fragmentFunction = lib.makeFunction(name: f)
            d.colorAttachments[0].pixelFormat = format
            let c = d.colorAttachments[0]!
            c.isBlendingEnabled = true
            c.rgbBlendOperation = .add; c.alphaBlendOperation = .add
            if fade {
                // what is there, times the fragment's alpha: the picture fades towards nothing (the room in a mixed space)
                c.sourceRGBBlendFactor = .zero; c.sourceAlphaBlendFactor = .zero
                c.destinationRGBBlendFactor = .sourceAlpha; c.destinationAlphaBlendFactor = .sourceAlpha
            } else {
                c.sourceRGBBlendFactor = .one; c.sourceAlphaBlendFactor = .one
                c.destinationRGBBlendFactor = .oneMinusSourceAlpha; c.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
            return try? device.makeRenderPipelineState(descriptor: d)
        }
        guard let w = make("vxb_wall_v", "vxb_wall_f", fade: false), let f = make("vxb_full_v", "vxb_full_f", fade: true) else {
            roomLog("[room] play area: the pipelines failed to build for format %d — nothing shown", Int(format.rawValue))
            library = nil
            return nil
        }
        pipes[format] = (w, f)
        return (w, f)
    }

    /// The anchors visionOS hands back (Bridge/WorldTracking.m through JKXR_Raum_Anker): one of ours means we are in that room.
    func watch() {
        guard !watching, !stationary else { return }
        watching = true
        TBXR_visionOS_WatchWorldAnchors()
    }

    fileprivate func anchorUpdate(id: UUID, originFromAnchor: simd_float4x4, tracked: Bool, removed: Bool) {
        guard let roomID = anchorRoom[id], let room = rooms.first(where: { $0.id == roomID }) else { return }
        lock.lock(); let current = active; lock.unlock()
        if removed || !tracked {
            if current?.room.id == roomID { roomLog("[room] play area: the room's anchor is not tracked now — the edge holds where it was") }
            return
        }
        // on this space's floor (its origin is on it): the anchor's own height was 2 m off once in Klepton (2026-10-17)
        var m = originFromAnchor
        if abs(m.columns.3.y) > 0.05 { roomLog("[room] play area: the room's anchor is %.2f m above this space's floor — put on the floor", m.columns.3.y) }
        m.columns.3.y = 0
        lock.lock(); placed[roomID] = (room, m); let head = lastHead; lock.unlock()
        if let cur = current, cur.room.id == roomID {
            lock.lock(); if active?.room.id == roomID { active?.rawFromRoom = m }; lock.unlock()
            return
        }
        // another measured room: only when the head is in it and not in the current one (Klepton: Spatial Zombies, 2026-10-28)
        if let cur = current {
            guard let head, contains(room, m, head), !contains(cur.room, cur.rawFromRoom, head) else { return }
        }
        activate(room, m)
    }

    private func contains(_ room: KLRoomRecord, _ rawFromRoom: simd_float4x4, _ head: SIMD3<Float>) -> Bool {
        lock.lock(); var sdf = sdfOf[room.id]; lock.unlock()
        if sdf == nil {
            let mask = room.playMask()
            var f = [Float](repeating: 0, count: mask.count)
            mask.withUnsafeBufferPointer { m in f.withUnsafeMutableBufferPointer { o in kl_room_sdf(room.grid, m.baseAddress, o.baseAddress) } }
            lock.lock(); sdfOf[room.id] = f; lock.unlock()
            sdf = f
        }
        let r = rawFromRoom.inverse * SIMD4<Float>(head, 1)
        return sdf!.withUnsafeBufferPointer { kl_room_sdf_at(room.grid, $0.baseAddress, r.x, r.z) } > 0
    }

    private func activate(_ room: KLRoomRecord, _ m: simd_float4x4) {
        let mask = room.playMask()
        var sdf = [Float](repeating: 0, count: mask.count)
        mask.withUnsafeBufferPointer { p in sdf.withUnsafeMutableBufferPointer { s in kl_room_sdf(room.grid, p.baseAddress, s.baseAddress) } }
        let (buf, count) = makeWalls(room, mask: mask)
        lock.lock()
        active = Active(room: room, rawFromRoom: m, sdf: sdf, wallVerts: buf, wallCount: count)
        sdfOf[room.id] = sdf
        lock.unlock()
        roomLog("[room] play area: in room %@ (%.1f m², %d wall vertices)", room.id.uuidString, room.areaM2, count)
    }

    private func roomCheck(_ head: SIMD3<Float>, _ a: Active) {
        lock.lock()
        lastHead = head
        nextRoomCheck -= 1
        let due = nextRoomCheck <= 0
        if due { nextRoomCheck = 45 }
        let others = placed.values.filter { $0.room.id != a.room.id }
        lock.unlock()
        guard due, !stationary, !others.isEmpty, !contains(a.room, a.rawFromRoom, head) else { return }
        if let o = others.first(where: { contains($0.room, $0.rawFromRoom, head) }) {
            roomLog("[room] play area: the head is in room %@, not in %@ — switching", o.room.id.uuidString, a.room.id.uuidString)
            activate(o.room, o.rawFromRoom)
        }
    }

    /// The edge of the area as walls 2.6 m high, in the room's frame: x, y, z and the distance along the edge (for the grid).
    private func makeWalls(_ room: KLRoomRecord, mask: [UInt8]) -> (MTLBuffer?, Int) {
        var pts = [Float](repeating: 0, count: 2 * 40000)
        var lens = [Int32](repeating: 0, count: 256)
        let g = room.grid
        let loops = mask.withUnsafeBufferPointer { m in
            pts.withUnsafeMutableBufferPointer { p in
                lens.withUnsafeMutableBufferPointer { l in kl_room_contours(g, m.baseAddress, p.baseAddress, 40000, l.baseAddress, 256) }
            }
        }
        guard loops > 0 else { return (nil, 0) }
        var v: [SIMD4<Float>] = []
        var start = 0
        for k in 0..<Int(loops) {
            let n = Int(lens[k])
            var loop: [SIMD2<Float>] = []
            for i in 0..<n {
                let p = SIMD2<Float>(pts[2 * (start + i)], pts[2 * (start + i) + 1])
                if let last = loop.last, simd_distance(last, p) < 0.08 { continue }
                loop.append(p)
            }
            start += n
            guard loop.count >= 3 else { continue }
            var s: Float = 0
            for i in 0..<loop.count {
                let a = loop[i], b = loop[(i + 1) % loop.count]
                let l = simd_distance(a, b)
                let a0 = SIMD4<Float>(a.x, 0, a.y, s), a1 = SIMD4<Float>(a.x, 2.6, a.y, s)
                let b0 = SIMD4<Float>(b.x, 0, b.y, s + l), b1 = SIMD4<Float>(b.x, 2.6, b.y, s + l)
                v += [a0, b0, b1, a0, b1, a1]
                s += l
            }
        }
        guard !v.isEmpty else { return (nil, 0) }
        return (device.makeBuffer(bytes: v, length: v.count * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared), v.count)
    }

    /// Stationary: a circle round the head (ARKit's frame), on the floor below it, put there at the first frame with a head.
    private func centre(at head: SIMD3<Float>) {
        let r = KLRoomGuard.stationaryRadius
        let g = kl_room_grid_make(0, 0, r + 0.6, 0.05)
        var mask = [UInt8](repeating: 0, count: Int(kl_room_cells(g)))
        var ring: [Float] = []
        for k in 0..<96 { let a = Float(k) / 96 * 2 * .pi; ring += [r * cos(a), r * sin(a)] }
        mask.withUnsafeMutableBufferPointer { m in ring.withUnsafeMutableBufferPointer { p in kl_room_fill_polygon(g, m.baseAddress, p.baseAddress, 96, 1) } }
        let room = KLRoomRecord(id: UUID(), created: Date(), updated: Date(), cell: g.cell, x0: g.x0, z0: g.z0,
                                w: g.w, h: g.h, play: KLRoomRecord.pack(mask, bit: 1), obstacles: Data(), walls: [])
        var sdf = [Float](repeating: 0, count: mask.count)
        mask.withUnsafeBufferPointer { m in sdf.withUnsafeMutableBufferPointer { s in kl_room_sdf(g, m.baseAddress, s.baseAddress) } }
        let (buf, count) = makeWalls(room, mask: mask)
        var m = matrix_identity_float4x4
        m.columns.3 = SIMD4<Float>(head.x, 0, head.z, 1)
        lock.lock(); active = Active(room: room, rawFromRoom: m, sdf: sdf, wallVerts: buf, wallCount: count); lock.unlock()
        roomLog("[room] play area: stationary circle centred at (%.2f, %.2f)", head.x, head.z)
    }

    private func sayOnce(_ key: String, _ s: String) { if said.insert(key).inserted { roomLog("[room] play area: %@", s) } }

    /// What this frame shows, worked out once for both eyes: nil when nothing. `head` and `hands` in ARKit's frame (the
    /// immersive space's origin, which is where the drawable's views are placed too).
    struct FrameState { fileprivate let a: Active; fileprivate let near: [SIMD4<Float>]; fileprivate let fade: Float; fileprivate let useFade: Bool }
    func prepare(head: SIMD3<Float>, hands: [SIMD3<Float>], mixedSpace: Bool) -> FrameState? {
        if stationary, !centred { centred = true; centre(at: head) }
        lock.lock(); let a = active; lock.unlock()
        guard let a else { return nil }
        roomCheck(head, a)
        let roomFromRaw = a.rawFromRoom.inverse
        var near: [SIMD4<Float>] = []
        var most: Float = 0, fade: Float = 0
        for (k, p) in ([head] + hands.prefix(2)).enumerated() {
            let r = roomFromRaw * SIMD4<Float>(p, 1)
            let d = a.sdf.withUnsafeBufferPointer { s in kl_room_sdf_at(a.room.grid, s.baseAddress, r.x, r.z) }
            let start: Float = k == 0 ? 0.35 : 0.25
            var t = max(0, min(1, (start - d) / start))
            t = t * t * (3 - 2 * t)
            most = max(most, t)
            near.append(SIMD4<Float>(r.x, r.y, r.z, t))
            let fadeStart: Float = k == 0 ? 0.20 : 0.10
            let f = max(0, min(1, (fadeStart - d) / fadeStart))
            fade = max(fade, f * f)
        }
        while near.count < 3 { near.append(.zero) }
        if most > 0.6 && lastNear <= 0.6 { roomLog("[room] play area: near the edge (%.2f)", most) }
        lastNear = most
        guard most > 0.002 else { return nil }
        let useFade = mode == .room && mixedSpace
        if useFade { sayOnce("room", "the game turns see-through near the edge"); guard fade > 0.002 else { return nil } }
        else if mode == .room { sayOnce("full", "a full space shows no room — the wall is drawn instead") }
        else { sayOnce("wall", "a wall at the edge") }
        return FrameState(a: a, near: near, fade: fade, useFade: useFade)
    }

    /// One eye: a pass over its finished image. `viewFromOrigin` and `projection` as the eye was drawn with.
    func encode(_ s: FrameState, cb: MTLCommandBuffer, color: MTLTexture, viewFromOrigin: simd_float4x4, projection: simd_float4x4,
                map: MTLRasterizationRateMap?, viewport: MTLViewport) {
        guard let p = pipelines(color.pixelFormat) else { return }
        if !s.useFade, s.a.wallVerts == nil || s.a.wallCount == 0 { return }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].loadAction = .load
        pass.colorAttachments[0].storeAction = .store
        if let map { pass.rasterizationRateMap = map }
        guard let enc = cb.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.label = "JKXR play area"
        if map != nil, viewport.width > 0, viewport.height > 0 { enc.setViewport(viewport) }
        if s.useFade {
            var u = SIMD4<Float>(0.9 * s.fade, 0, 0, 0)
            enc.setRenderPipelineState(p.fade)
            enc.setFragmentBytes(&u, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        } else if let buf = s.a.wallVerts {
            var mvp = projection * viewFromOrigin * s.a.rawFromRoom
            var frag = s.near + [SIMD4<Float>(0.45, 0.72, 1.0, 1), SIMD4<Float>(0.55, 0, 0, 0)]
            enc.setRenderPipelineState(p.wall)
            enc.setCullMode(.none)
            enc.setVertexBuffer(buf, offset: 0, index: 0)
            enc.setVertexBytes(&mvp, length: MemoryLayout<simd_float4x4>.stride, index: 1)
            enc.setFragmentBytes(&frag, length: frag.count * MemoryLayout<SIMD4<Float>>.stride, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: s.a.wallCount)
        }
        enc.endEncoding()
    }

    private static let msl = """
    #include <metal_stdlib>
    using namespace metal;
    struct WOut { float4 pos [[position]]; float3 room; float s; };
    vertex WOut vxb_wall_v(uint vid [[vertex_id]], const device float4 *v [[buffer(0)]], constant float4x4 &mvp [[buffer(1)]]) {
        float4 p = v[vid];
        WOut o;
        o.pos = mvp * float4(p.xyz, 1.0);
        o.room = p.xyz;
        o.s = p.w;
        return o;
    }
    // u[0..2]: head and hands (room frame, w = how near), u[3]: colour, u[4].x: the most opaque it gets
    fragment float4 vxb_wall_f(WOut in [[stage_in]], constant float4 *u [[buffer(0)]]) {
        float a = 0.0;
        for (int k = 0; k < 3; k++) {
            float t = u[k].w;
            if (t <= 0.0) continue;
            float d = distance(in.room, u[k].xyz);
            float reach = 0.35 + 0.9 * t;
            a = max(a, t * (1.0 - smoothstep(0.15, reach, d)));
        }
        // a 25 cm grid, its lines 1.5 cm wide
        float2 g = abs(fract(float2(in.s, in.room.y) / 0.25 + 0.5) - 0.5) * 0.25;
        float line = 1.0 - smoothstep(0.006, 0.014, min(g.x, g.y));
        float top = 1.0 - smoothstep(2.0, 2.6, in.room.y);
        float alpha = clamp(a * (0.22 + 0.78 * line) * top * u[4].x, 0.0, 1.0);
        return float4(u[3].rgb * alpha, alpha);
    }
    struct FOut { float4 pos [[position]]; };
    vertex FOut vxb_full_v(uint vid [[vertex_id]]) {
        float2 p = float2(float((vid << 1) & 2u), float(vid & 2u));
        FOut o;
        o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0);
        return o;
    }
    fragment float4 vxb_full_f(constant float4 *u [[buffer(0)]]) {
        return float4(0.0, 0.0, 0.0, 1.0 - u[0].x);
    }
    """
}

// ---- what the engine calls (Projects/Android/jni/OpenJK/JKXR/visionos/TBXR_Common.mm, TBXR_submitFrame) and the world anchors
// (Bridge/WorldTracking.m). Plain C names, resolved when the app is linked, as the performance panel's (Leistungsanzeige.swift).
// Everything here runs on the engine's render thread, but the anchors (their own queue, RoomBoundary's lock).

enum JKXRRaum {
    nonisolated(unsafe) static var boundary: RoomBoundary?
    nonisolated(unsafe) static var tried = false
    nonisolated(unsafe) static var frame: RoomBoundary.FrameState?
    nonisolated(unsafe) static var originFromDevice = matrix_identity_float4x4
}

private func jkxrMatrix(_ p: UnsafePointer<Float>) -> simd_float4x4 {
    func column(_ i: Int) -> SIMD4<Float> { SIMD4(p[4 * i], p[4 * i + 1], p[4 * i + 2], p[4 * i + 3]) }
    return simd_float4x4(columns: (column(0), column(1), column(2), column(3)))
}

/// One frame: the head (origin from device, as the compositor was given it). True when the edge is to be drawn this frame;
/// then the engine passes each eye to JKXR_Raum_Auge. The play area is made at the first frame (the game shows from it on).
@_cdecl("JKXR_Raum_Bild")
func jkxrRaumBild(_ originFromDevice: UnsafePointer<Float>) -> Bool {
    if !JKXRRaum.tried {
        JKXRRaum.tried = true
        if let device = MTLCreateSystemDefaultDevice() {
            JKXRRaum.boundary = RoomBoundary.make(device: device)
            JKXRRaum.boundary?.watch()
        }
    }
    guard let b = JKXRRaum.boundary else { return false }
    let head = jkxrMatrix(originFromDevice)
    var xyz = [Float](repeating: 0, count: 6)
    let n = Int(xyz.withUnsafeMutableBufferPointer { TBXR_visionOS_ControllerPositions($0.baseAddress, 2) })
    let hands = (0..<n).map { SIMD3<Float>(xyz[3 * $0], xyz[3 * $0 + 1], xyz[3 * $0 + 2]) }
    JKXRRaum.originFromDevice = head
    JKXRRaum.frame = b.prepare(head: SIMD3<Float>(head.columns.3.x, head.columns.3.y, head.columns.3.z), hands: hands, mixedSpace: false)
    return JKXRRaum.frame != nil
}

/// One eye: the command buffer that presents it, its colour texture, its view (device from eye) and projection as 16 floats
/// each, column by column, its rate map or nothing, and its viewport.
@_cdecl("JKXR_Raum_Auge")
func jkxrRaumAuge(_ cb: UnsafeMutableRawPointer, _ color: UnsafeMutableRawPointer,
                  _ view: UnsafePointer<Float>, _ projection: UnsafePointer<Float>, _ map: UnsafeMutableRawPointer?,
                  _ x: Double, _ y: Double, _ w: Double, _ h: Double) {
    guard let b = JKXRRaum.boundary, let state = JKXRRaum.frame,
          let buffer = Unmanaged<AnyObject>.fromOpaque(cb).takeUnretainedValue() as? MTLCommandBuffer,
          let texture = Unmanaged<AnyObject>.fromOpaque(color).takeUnretainedValue() as? MTLTexture else { return }
    let rate = map.flatMap { Unmanaged<AnyObject>.fromOpaque($0).takeUnretainedValue() as? MTLRasterizationRateMap }
    b.encode(state, cb: buffer, color: texture, viewFromOrigin: (JKXRRaum.originFromDevice * jkxrMatrix(view)).inverse,
             projection: jkxrMatrix(projection), map: rate,
             viewport: MTLViewport(originX: x, originY: y, width: w, height: h, znear: 0, zfar: 1))
}

/// A world anchor of this app, as the game's world tracking brings it back (Bridge/WorldTracking.m).
@_cdecl("JKXR_Raum_Anker")
func jkxrRaumAnker(_ uuid: UnsafePointer<UInt8>, _ originFromAnchor: UnsafePointer<Float>, _ tracked: Bool, _ removed: Bool) {
    guard let b = JKXRRaum.boundary else { return }
    let id = UUID(uuid: (uuid[0], uuid[1], uuid[2], uuid[3], uuid[4], uuid[5], uuid[6], uuid[7],
                         uuid[8], uuid[9], uuid[10], uuid[11], uuid[12], uuid[13], uuid[14], uuid[15]))
    b.anchorUpdate(id: id, originFromAnchor: jkxrMatrix(originFromAnchor), tracked: tracked, removed: removed)
}
