import Foundation

/// Host-authored, versioned schema fragments. Never interpolate the request,
/// existing work, labels or data in system instructions.
enum CanvasAuthoringGuidance {
    static func forRequest(_ request: String) -> String {
        var fragments = [base]
        if request.range(of: #"三维|立体|轨道|3d|webgl|three\.js|\b(?:orbit(?:al)?|planetary)\b"#,
                         options: [.caseInsensitive, .regularExpression]) != nil {
            fragments.append(scene)
        }
        return fragments.joined(separator: "\n")
    }

    private static let base = """
    Create an offline canvas only for an explicit runnable work. Its payload is a version 1 object, e.g.
    {"version":1,"title":"Double","purpose":"Example","summary":"Double a number","interaction":"Move n","controls":[{"id":"n","label":"Number","kind":"slider","min":0,"max":10,"step":1}],"initialState":{"n":2,"result":4},"script":"if(event)state.n=event.value;state.result=2*state.n;return {state};"}
    Use ASCII identifiers starting with a letter. Number and slider need min/max, select and tabs need options, toggle is boolean. \
    Initialize every control except buttons. Script is a synchronous JS function body with (input,state,event); event is null on first run, \
    otherwise {id,value,sequence}. Return {state}. Keep the entire reply below 128 KiB and each event under 500 ms. \
    Never use host APIs, external resources, network, files, credentials, modules, approvals or tool calls. \
    Explain interaction in the summary. Do not claim the work has run or has permission to act.
    """

    private static let scene = """
    For 3D declare scene on the canvas payload, and return {state,scene} on updates. The bundled renderer owns Three.js and shaders. \
    Example scene: {"camera":{"distance":9,"pitch":0.4},"speed":1,"nodes":[{"shape":"sphere","color":"#ffb030","position":[3,0,0],"scale":[0.4,0.4,0.4],"orbit":0.6}]}.
    Use speed 0…20 and up to 128 nodes. Shape: group/sphere/box/plane/cylinder/cone/torus/ring or line with points. \
    Use #RRGGBB, vector triples for position, rotation, spin or positive scale, orbit in radians/second about Y. No external assets.
    """
}
