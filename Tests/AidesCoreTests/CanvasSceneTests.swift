import AidesCore
import Foundation
import Testing

private func scene(_ json: String) throws -> ComponentJSON {
    try JSONDecoder().decode(ComponentJSON.self, from: Data(json.utf8))
}

@Test func boundedOrbitSceneAcceptsPausesAndScriptResults() throws {
    let value = try scene(##"""
    {"camera":{"distance":9,"target":[0,0,0]},"duration":8,"speed":0,"nodes":[
      {"shape":"group","orbit":0.5},{"shape":"sphere","parent":0,"position":[3,0,0],"spin":[0,1,0]},
      {"shape":"line","color":"#77aBee","points":[[0,1,0],[2,3,1]]},
      {"shape":"box","frames":[{"t":0,"position":[0,0,1]},{"t":1,"position":[0,1,0]}]}]}
    """##)
    let validators = CanvasValidators(scene: CanvasValidators.validateScene)
    let work = CanvasWork(title: "Orbit", purpose: "Study", summary: "Scale simplified", interaction: "Drag",
                          controls: [], initialState: .object([:]), script: "return {state}", scene: value)
    try work.validate(validators: validators)
    try CanvasFrame(state: .object([:]), scene: value).validate(for: work, validators: validators)
    #expect(throws: (any Error).self) {
        try CanvasFrame(state: .object([:]), scene: scene(#"{"nodes":[{"shape":"box","map":"x"}]}"#))
            .validate(for: work, validators: validators)
    }
}

@Test func sceneRejectsExternalCodeAndUnboundedGeometry() throws {
    for json in [
        #"{"nodes":[]}"#, #"{"nodes":[{"shape":"group"}]}"#,
        #"{"nodes":[{"shape":"sphere","shader":"void main(){}"}]}"#,
        #"{"nodes":[{"shape":"sphere","color":"url(file:///x)"}]}"#,
        #"{"nodes":[{"shape":"sphere","texture":"https://example.invalid"}]}"#,
        #"{"nodes":[{"shape":"gltf","url":"http://127.0.0.1"}]}"#,
        #"{"nodes":[{"shape":"box","wireframe":1}]}"#,
        #"{"nodes":[{"shape":"box","parent":0}]}"#,
        #"{"nodes":[{"shape":"box","position":[0,1]}]}"#,
        #"{"nodes":[{"shape":"box","scale":[1,1,0]}]}"#,
        #"{"nodes":[{"shape":"line","points":[[]]}]}"#,
        #"{"nodes":[{"shape":"box","frames":[{"t":0,"position":[0,0,0]},{"t":1,"position":[1,2,3]}]}]}"#,
        #"{"nodes":[{"shape":"box"}],"speed":21}"#,
        #"{"nodes":[{"shape":"box"}],"camera":{"distance":0}}"#
    ] {
        let input = try scene(json)
        #expect(throws: (any Error).self) { try CanvasValidators.validateScene(input) }
    }
    for (shape, count) in [("sphere",79), ("torus",53), ("box",129)] {
        let node = ComponentJSON.object(["shape": .string(shape)])
        let nodes = Array(repeating: node, count: count)
        #expect(throws: (any Error).self) { try CanvasValidators.validateScene(.object(["nodes": .array(nodes)])) }
    }
    for speed in [Double.infinity, .nan] {
        #expect(throws: (any Error).self) {
            try CanvasValidators.validateScene(.object(["speed": .number(speed), "nodes": .array([.object(["shape": .string("box")])])]))
        }
    }
}

@Test func sceneDocumentsPinThePackagedRendererAcrossRoundTrips() throws {
    let value = try scene(#"{"nodes":[{"shape":"box"}]}"#)
    let work = CanvasWork(title: "Box", purpose: "Geometry", summary: "A unit cube", interaction: "Rotate",
                          controls: [], initialState: .object([:]), script: "return {state}", scene: value)
    let snapshot = CanvasSnapshot(basis: .example, scope: "Synthetic", capturedAt: Date(timeIntervalSince1970: 100),
                                  input: .object([:]))
    let document = CanvasDocument(work: work, snapshot: snapshot)
    let encoded = try document.encoded(validators: .standard)
    #expect(document.manifest.dependencies["three"] == "0.180.0")
    #expect(try CanvasDocument.decode(encoded, validators: .standard) == document)
    let altered = String(decoding: encoded, as: UTF8.self).replacingOccurrences(of: "0.180.0", with: "0.179.0")
    #expect(throws: (any Error).self) {
        try CanvasDocument.decode(Data(altered.utf8), validators: .standard)
    }
}
