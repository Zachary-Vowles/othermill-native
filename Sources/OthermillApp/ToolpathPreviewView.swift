import SwiftUI
import SceneKit
import OthermillCore

/// SceneKit toolpath preview: cut moves green, rapids red, stock box from machine limits.
struct ToolpathPreviewView: NSViewRepresentable {
    var segments: [ToolpathSegment]
    var limits: MachineLimits

    func makeNSView(context: Context) -> SCNView {
        let view = SCNView()
        view.backgroundColor = NSColor(calibratedWhite: 0.08, alpha: 1)
        view.allowsCameraControl = true
        view.antialiasingMode = .multisampling4X
        view.autoenablesDefaultLighting = true
        rebuildScene(into: view)
        return view
    }

    func updateNSView(_ view: SCNView, context: Context) {
        let key = segments.count
        if context.coordinator.lastSegmentCount != key {
            context.coordinator.lastSegmentCount = key
            rebuildScene(into: view)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var lastSegmentCount = -1
    }

    private func rebuildScene(into view: SCNView) {
        let scene = SCNScene()

        // machine volume from soft limits
        let stock = SCNBox(width: max(1, limits.max.x - limits.min.x),
                           height: max(1, limits.max.z - limits.min.z),
                           length: max(1, limits.max.y - limits.min.y),
                           chamferRadius: 0)
        stock.firstMaterial?.diffuse.contents = NSColor(calibratedWhite: 0.25, alpha: 0.25)
        stock.firstMaterial?.isDoubleSided = true
        let stockNode = SCNNode(geometry: stock)
        let cx = (limits.max.x + limits.min.x) / 2
        let cy = (limits.max.y + limits.min.y) / 2
        let cz = (limits.max.z + limits.min.z) / 2
        stockNode.position = SCNVector3(cx, cz, cy)   // SceneKit Y-up; map machine Z→Y, Y→Z
        scene.rootNode.addChildNode(stockNode)

        // grid at Z min
        let grid = SCNGeometry.grid(width: limits.max.x - limits.min.x,
                                    length: limits.max.y - limits.min.y,
                                    divisions: 10)
        grid.firstMaterial?.diffuse.contents = NSColor(calibratedWhite: 0.35, alpha: 1)
        let gridNode = SCNNode(geometry: grid)
        gridNode.position = SCNVector3(cx, limits.min.z, cy)
        scene.rootNode.addChildNode(gridNode)

        // split segments into rapid/cut polylines
        func addPath(_ segs: [ToolpathSegment], _ color: NSColor) {
            guard !segs.isEmpty else { return }
            var verts: [SCNVector3] = []
            var idx: [Int32] = []
            for s in segs {
                let base = Int32(verts.count)
                verts.append(SCNVector3(s.from.x, s.from.z, s.from.y))
                verts.append(SCNVector3(s.to.x, s.to.z, s.to.y))
                idx.append(base); idx.append(base + 1)
            }
            let src = SCNGeometrySource(vertices: verts)
            let elem = SCNGeometryElement(indices: idx, primitiveType: .line)
            let geo = SCNGeometry(sources: [src], elements: [elem])
            geo.firstMaterial?.diffuse.contents = color
            geo.firstMaterial?.lightingModel = .constant
            scene.rootNode.addChildNode(SCNNode(geometry: geo))
        }

        addPath(segments.filter { $0.rapid }, NSColor.systemRed)
        addPath(segments.filter { !$0.rapid }, NSColor.systemGreen)

        // camera framing
        let center = SIMD3<Double>(cx, cz, cy)
        let dist = max(150, Double(max(limits.max.x, limits.max.y)) * 2.2)
        let camera = SCNCamera()
        camera.zFar = 5000
        let camNode = SCNNode()
        camNode.camera = camera
        camNode.position = SCNVector3(center.x + dist * 0.7, center.y + dist * 0.6, center.z + dist * 0.7)
        camNode.look(at: SCNVector3(center.x, center.y, center.z))
        scene.rootNode.addChildNode(camNode)

        view.scene = scene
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
        let src = SCNGeometrySource(vertices: verts)
        let elem = SCNGeometryElement(indices: idx, primitiveType: .line)
        return SCNGeometry(sources: [src], elements: [elem])
    }
}
