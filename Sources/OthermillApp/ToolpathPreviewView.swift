import SwiftUI
import SceneKit
import OthermillCore

/// SceneKit toolpath preview: low-glare slate background, live 3D cutter cone
/// tracking the spindle position, camera presets (Top / Iso / Fit).
///
/// Coordinate mapping: CNC (x, y, z) → SceneKit (x, z, **-y**) — a proper
/// right-handed rotation (determinant +1). The naive (x, z, y) swap mirrors
/// every PCB layout (review finding). Toolpath segments are rendered in the
/// machine frame using the live work offset (sr `ofsx/ofsy/ofsz`), so the
/// cutter cone (mpos) lines up with the toolpath.
struct ToolpathPreviewView: NSViewRepresentable {
    var segments: [ToolpathSegment]
    var programID: UUID?
    var bounds: (min: SIMD3<Double>, max: SIMD3<Double>)?
    var limits: MachineLimits
    var workOrigin: SIMD3<Double>
    var toolPosition: MachinePosition
    var cameraPreset: AppModel.CameraPreset
    var cameraTrigger: UUID

    /// scene position for a machine-frame point
    private func mapPoint(_ mx: Double, _ my: Double, _ mz: Double) -> SCNVector3 {
        SCNVector3(mx, mz, -my)
    }

    func makeNSView(context: Context) -> SCNView {
        let view = SCNView()
        view.backgroundColor = NSColor(red: 0.094, green: 0.102, blue: 0.122, alpha: 1.0) // #181A1F
        view.allowsCameraControl = true
        view.antialiasingMode = .multisampling4X
        view.autoenablesDefaultLighting = true
        rebuildScene(into: view, coordinator: context.coordinator)
        return view
    }

    func updateNSView(_ view: SCNView, context: Context) {
        let limitsKey = "\(limits.min.x),\(limits.min.y),\(limits.min.z),\(limits.max.x),\(limits.max.y),\(limits.max.z)"
        let originKey = String(format: "%.3f,%.3f,%.3f", workOrigin.x, workOrigin.y, workOrigin.z)
        let sceneKey = "\(programID?.uuidString ?? "none")|\(segments.count)|\(limitsKey)|\(originKey)"
        if context.coordinator.lastSceneKey != sceneKey {
            context.coordinator.lastSceneKey = sceneKey
            rebuildScene(into: view, coordinator: context.coordinator)
        } else {
            // Update live cutter tip position without rebuilding geometry
            context.coordinator.toolNode?.position = mapPoint(toolPosition.x, toolPosition.y, toolPosition.z)
        }
        if context.coordinator.lastCameraTrigger != cameraTrigger {
            context.coordinator.lastCameraTrigger = cameraTrigger
            applyCamera(preset: cameraPreset, into: view, coordinator: context.coordinator)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var lastSceneKey = ""
        var lastCameraTrigger = UUID()
        var toolNode: SCNNode?
        var cameraNode: SCNNode?
    }

    private func rebuildScene(into view: SCNView, coordinator: Coordinator) {
        let scene = SCNScene()

        let w = max(1, limits.max.x - limits.min.x)
        let l = max(1, limits.max.y - limits.min.y)
        let cx = (limits.max.x + limits.min.x) / 2
        let cy = (limits.max.y + limits.min.y) / 2
        let cz = (limits.max.z + limits.min.z) / 2

        // Spoilboard / bed slab
        let bed = SCNBox(width: w, height: 1.5, length: l, chamferRadius: 0)
        bed.firstMaterial?.diffuse.contents = NSColor(white: 0.18, alpha: 0.9)
        let bedNode = SCNNode(geometry: bed)
        bedNode.position = mapPoint(cx, cy, limits.min.z - 0.75)
        scene.rootNode.addChildNode(bedNode)

        // Subtle bed grid
        let grid = SCNGeometry.grid(width: w, length: l, divisions: 14)
        grid.firstMaterial?.diffuse.contents = NSColor(white: 0.28, alpha: 0.65)
        let gridNode = SCNNode(geometry: grid)
        gridNode.position = mapPoint(cx, cy, limits.min.z + 0.05)
        scene.rootNode.addChildNode(gridNode)

        // Toolpaths in MACHINE frame (work origin applied), teal cuts / coral rapids
        func addPath(_ segs: [ToolpathSegment], _ color: NSColor) {
            guard !segs.isEmpty else { return }
            var verts: [SCNVector3] = []
            var idx: [Int32] = []
            verts.reserveCapacity(segs.count * 2)
            idx.reserveCapacity(segs.count * 2)
            for s in segs {
                let base = Int32(verts.count)
                verts.append(mapPoint(s.from.x + workOrigin.x, s.from.y + workOrigin.y, s.from.z + workOrigin.z))
                verts.append(mapPoint(s.to.x + workOrigin.x, s.to.y + workOrigin.y, s.to.z + workOrigin.z))
                idx.append(base); idx.append(base + 1)
            }
            let geo = SCNGeometry(
                sources: [SCNGeometrySource(vertices: verts)],
                elements: [SCNGeometryElement(indices: idx, primitiveType: .line)]
            )
            geo.firstMaterial?.diffuse.contents = color
            geo.firstMaterial?.lightingModel = .constant
            scene.rootNode.addChildNode(SCNNode(geometry: geo))
        }

        addPath(segments.filter { $0.rapid }, NSColor(red: 0.96, green: 0.45, blue: 0.38, alpha: 0.55))
        addPath(segments.filter { !$0.rapid }, NSColor(red: 0.22, green: 0.85, blue: 0.62, alpha: 0.95))

        // Live 3D cutter indicator (inverted cone, tip exactly at spindle position)
        let cone = SCNCone(topRadius: 3.0, bottomRadius: 0.15, height: 14.0)
        cone.firstMaterial?.diffuse.contents = NSColor.systemOrange
        cone.firstMaterial?.emission.contents = NSColor.systemOrange.withAlphaComponent(0.35)
        let toolHolder = SCNNode()
        let coneNode = SCNNode(geometry: cone)
        coneNode.position = SCNVector3(0, 7.0, 0)   // tip sits at holder origin
        toolHolder.addChildNode(coneNode)
        toolHolder.position = mapPoint(toolPosition.x, toolPosition.y, toolPosition.z)
        scene.rootNode.addChildNode(toolHolder)
        coordinator.toolNode = toolHolder

        let camera = SCNCamera()
        camera.zFar = 5000
        let camNode = SCNNode()
        camNode.camera = camera
        scene.rootNode.addChildNode(camNode)
        coordinator.cameraNode = camNode

        view.scene = scene
        applyCamera(preset: cameraPreset, into: view, coordinator: coordinator)
    }

    private func applyCamera(preset: AppModel.CameraPreset, into view: SCNView, coordinator: Coordinator) {
        guard let camNode = coordinator.cameraNode else { return }
        let cx = (limits.max.x + limits.min.x) / 2
        let cy = (limits.max.y + limits.min.y) / 2
        let cz = (limits.max.z + limits.min.z) / 2

        SCNTransaction.begin()
        SCNTransaction.animationDuration = 0.25
        switch preset {
        case .top:
            camNode.position = mapPoint(cx, cy, cz + 240)
            camNode.look(at: mapPoint(cx, cy, cz))
        case .fit where !segments.isEmpty:
            if let b = bounds {
                let bx = (b.min.x + b.max.x) / 2 + workOrigin.x
                let by = (b.min.y + b.max.y) / 2 + workOrigin.y
                let bz = (b.min.z + b.max.z) / 2 + workOrigin.z
                let span = max(40, max(b.max.x - b.min.x, b.max.y - b.min.y) * 1.45)
                // isometric from machine +X/+Y (scene -Z side), above
                camNode.position = SCNVector3(bx + span * 0.45, bz + span * 0.85, -by + span * 0.65)
                camNode.look(at: mapPoint(bx, by, bz))
            }
        default: // .isometric
            let dist = max(160, Double(max(limits.max.x, limits.max.y)) * 1.85)
            camNode.position = SCNVector3(cx + dist * 0.65, cz + dist * 0.75, -cy + dist * 0.75)
            camNode.look(at: mapPoint(cx, cy, cz))
        }
        SCNTransaction.commit()
    }
}

extension SCNGeometry {
    static func grid(width: Double, length: Double, divisions: Int) -> SCNGeometry {
        var verts: [SCNVector3] = []
        var idx: [Int32] = []
        let hw = width / 2, hl = length / 2
        for i in 0...divisions {
            let t = -hw + width * Double(i) / Double(divisions)
            verts.append(SCNVector3(t, 0, -hl)); verts.append(SCNVector3(t, 0, hl))
            idx.append(Int32(verts.count - 2)); idx.append(Int32(verts.count - 1))
            let u = -hl + length * Double(i) / Double(divisions)
            verts.append(SCNVector3(-hw, 0, u)); verts.append(SCNVector3(hw, 0, u))
            idx.append(Int32(verts.count - 2)); idx.append(Int32(verts.count - 1))
        }
        return SCNGeometry(
            sources: [SCNGeometrySource(vertices: verts)],
            elements: [SCNGeometryElement(indices: idx, primitiveType: .line)]
        )
    }
}
