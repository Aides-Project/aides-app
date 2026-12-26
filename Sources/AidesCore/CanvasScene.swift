import Foundation

extension CanvasValidators {
    /// The same allowlist runs before storage, after each script result and at display.
    /// No general Three.js object loader, materials, texture paths or GLSL are accepted.
    public static func validateScene(_ value: ComponentJSON) throws {
        var budget = SceneBudget()
        try budget.check(value)
    }
}

private struct SceneBudget {
    enum Invalid: Error { case structure, bounds, complexity }
    // Upper bounds for the primitives in CanvasScene.js, including cylinder caps.
    static let triangles = [
        "group": 0, "line": 0, "plane": 2, "box": 12, "sphere": 24 * 16 * 2,
        "cylinder": 96, "cone": 96, "torus": 48 * 12 * 2, "ring": 96
    ]
    var trianglesLeft = 60_000
    var pointsLeft = 4_096
    var framesLeft = 1_024
    var groups: [Int: Int] = [:]

    mutating func check(_ scene: ComponentJSON) throws {
        try fields(scene, ["background", "camera", "speed", "duration", "nodes"])
        try color(scene["background"])
        try scalar(scene["speed"], in: 0...20)
        try scalar(scene["duration"], in: 0.1...600)
        if let camera = scene["camera"] {
            try fields(camera, ["yaw", "pitch", "distance", "target", "fov"])
            try scalar(camera["yaw"], in: -100...100)
            try scalar(camera["pitch"], in: -1.55...1.55)
            try scalar(camera["distance"], in: 0.2...1_000)
            try scalar(camera["fov"], in: 15...100)
            try vector(camera["target"])
        }
        guard let nodes = scene["nodes"]?.arrayValue, (1...128).contains(nodes.count) else {
            throw Invalid.complexity
        }
        for (index, node) in nodes.enumerated() {
            try checkNode(node, index: index, hasDuration: scene["duration"] != nil)
        }
        guard groups.count < nodes.count else { throw Invalid.structure }
    }

    mutating func checkNode(_ node: ComponentJSON, index: Int, hasDuration: Bool) throws {
        guard let shape = node["shape"]?.stringValue, let cost = Self.triangles[shape] else {
            throw Invalid.structure
        }
        trianglesLeft -= cost
        guard trianglesLeft >= 0 else { throw Invalid.complexity }
        var allowed: Set<String> = ["shape", "parent", "position", "rotation", "orbit", "spin", "frames"]
        var depth = 0
        if let parent = node["parent"] {
            guard let id = parent.intValue, let parentDepth = groups[id], parentDepth < 8 else {
                throw Invalid.structure
            }
            depth = parentDepth + 1
        }
        try vector(node["position"])
        try vector(node["rotation"], in: -100...100)
        try vector(node["spin"], in: -20...20)
        try scalar(node["orbit"], in: -20...20)
        if let frames = node["frames"] {
            guard hasDuration, let array = frames.arrayValue, (2...120).contains(array.count),
                  array.count <= framesLeft, array.first?["t"] == .number(0), array.last?["t"] == .number(1)
            else { throw Invalid.complexity }
            framesLeft -= array.count
            var previous = -1.0
            for frame in array {
                try fields(frame, ["t", "position"])
                guard case let .number(t) = frame["t"], t > previous, t <= 1,
                      let position = frame["position"] else { throw Invalid.bounds }
                previous = t
                try vector(position)
            }
        }
        if shape == "group" {
            groups[index] = depth
        } else {
            allowed.formUnion(["color", "scale"])
            try vector(node["scale"], in: 0.001...100)
            try color(node["color"])
            if shape == "line" {
                allowed.insert("points")
                guard let points = node["points"]?.arrayValue, points.count >= 2, points.count <= pointsLeft else {
                    throw Invalid.complexity
                }
                pointsLeft -= points.count
                for point in points { try vector(point) }
            } else {
                allowed.formUnion(["wireframe", "unlit"])
                for key in ["wireframe", "unlit"] where node[key] != nil {
                    guard node[key]?.boolValue != nil else { throw Invalid.structure }
                }
            }
        }
        try fields(node, allowed)
    }

    func fields(_ value: ComponentJSON, _ allowed: Set<String>) throws {
        guard let dict = value.objectValue, dict.count <= allowed.count, dict.keys.allSatisfy(allowed.contains)
        else { throw Invalid.structure }
    }

    func color(_ value: ComponentJSON?) throws {
        guard let value else { return }
        guard let bytes = value.stringValue?.utf8, bytes.count == 7, bytes.first == 35,
              bytes.dropFirst().allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) })
        else { throw Invalid.bounds }
    }

    func scalar(_ value: ComponentJSON?, in range: ClosedRange<Double>) throws {
        guard let value else { return }
        guard case let .number(n) = value, n.isFinite, range.contains(n) else { throw Invalid.bounds }
    }

    func vector(_ value: ComponentJSON?, in range: ClosedRange<Double> = -1_000...1_000) throws {
        guard let value else { return }
        guard let items = value.arrayValue, items.count == 3 else { throw Invalid.structure }
        for item in items { try scalar(item, in: range) }
    }
}
