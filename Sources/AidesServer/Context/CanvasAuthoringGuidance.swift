import Foundation

/// Host-authored, versioned schema fragments. Never interpolate the request,
/// existing work, labels or data in system instructions.
enum CanvasAuthoringGuidance {
    static let revisionScript = "if(event)state.n=event.value;state.result=2*state.n;return {state};"
    static let revisionSummary = "Adjust the number to see its double."
    static let creationScript = "if(event)state.lamp=event.value;state.status=state.lamp?'on':'off';return {state};"
    static let creationSummary = "Switch the light on or off."

    // Smaller models can repeat the prompt with a fresh envelope, even when
    // the user asks for a completely different work. Also check the summary
    // independently because malformed blocks may degrade to fallback text.
    static func echoesExample(summary: String, scripts: [String], revision: Bool) -> Bool {
        let example = revision ? revisionSummary : creationSummary
        if summary.trimmingCharacters(in: .whitespacesAndNewlines) == example { return true }
        let script = (revision ? revisionScript : creationScript).filter { !$0.isWhitespace }
        return scripts.contains { $0.filter { !$0.isWhitespace } == script }
    }

    /// Creation needs one complete format example. A bare payload or an
    /// example markdown block encourages smaller models to omit the envelope.
    static func creation(for request: String, offer: PresentationOffer, grant: CanvasInputGrant?, prefilling: Bool) -> String {
        let source = grant.map { #""source":"\#($0.key)","# } ?? ""
        let policy = grant.map { "Allowed source tokens: \($0.key).\n" + $0.guidance } ?? "Use only public examples or values in the request. No source field."
        let opening = prefilling
            ? "The header and opening of the JSON summary are already supplied. Continue inside the summary string, then finish the object. Do not restart or repeat the header. For a refusal or clarification only, use one markdown block with kind and text instead of canvas. Full format:"
            : "Copy the first line exactly, then output one JSON object:"
        let events = prefilling ? """
        For whole counts use integer min/max and "step":1. State is NOT updated automatically. \
        For non-button events first assign state[event.id]=event.value, then recompute outputs from state. \
        Guard button actions with if(event && event.id==='buttonId'){...}. No action on initial render.
        """ : ""
        let format = """
        Create ONE working canvas for the request. No tutorial, tools, Markdown fences or prose outside the answer. \
        Adapt the control, calculation, initial values and labels to the request. This is a format example only. \
        Reply in the user's language. \(opening)
        \(offer.header)
        {"summary":"\(creationSummary)","blocks":[{"kind":"canvas",\(source)"fallback":"Light switch","payload":{"version":1,"title":"Lamp","purpose":"Demo","summary":"Switch the light","interaction":"Toggle","controls":[{"id":"lamp","kind":"toggle","label":"On"}],"initialState":{"lamp":false,"status":"off"},"script":"\(creationScript)"}}]}
        """
        return [forRequest(request, includeExample: false), policy, events, format].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    static func forRequest(_ request: String, includeExample: Bool = true) -> String {
        var fragments = ["Create an offline canvas only for an explicit runnable work. Its payload is a version 1 object."]
        if includeExample { fragments.append(examplePayload) }
        fragments.append(base)
        if request.range(of: #"网页|原型|布局|界面|看板|图标|页面|html|css|svg|dashboard|prototype|layout|web ?page"#,
                         options: [.caseInsensitive, .regularExpression]) != nil {
            fragments.append(layout)
        }
        if request.range(of: #"三维|立体|轨道|3d|webgl|three\.js|\b(?:orbit(?:al)?|planetary)\b"#,
                         options: [.caseInsensitive, .regularExpression]) != nil {
            fragments.append(scene)
        } else if request.range(of: #"二维|绘图|动画|波形|曲线|联动|画图|2d|drawing|animat|wave|curve|fourier|傅里叶"#,
                                options: [.caseInsensitive, .regularExpression]) != nil {
            fragments.append(drawing)
        }
        return fragments.joined(separator: "\n")
    }

    static let examplePayload = #"{"version":1,"title":"Double","purpose":"Example","summary":"Double a number","interaction":"Move n","controls":[{"id":"n","label":"Number","kind":"slider","min":0,"max":10,"step":1}],"initialState":{"n":2,"result":4},"script":"\#(revisionScript)"}"#

    private static let base = """
    Use ASCII IDs starting with a letter. number/slider require min/max, select/tabs require options. toggle is boolean. button emits true. \
    Initialize every control except buttons. Script is a synchronous JS function body with (input,state,event); event is null on first run, \
    otherwise {id,value,sequence}. Return {state}. Keep the entire reply below 128 KiB and each event under 500 ms. \
    Never use host APIs, external resources, network, files, credentials, modules, approvals or tool calls. \
    Explain interaction in the summary. Do not claim the work has run or has permission to act.
    """

    private static let layout = """
    Optional html is a strict fragment. Nest div/section/main, use literal p/h1/h2/span, <output data-key='result'/> for scalar state or <input data-control='n'/> once per control. \
    Set data-when='tab=Home' for conditional display. Use class='cards' with css such as .cards{display:grid;gap:12px;padding:8px;background-color:#eef4fa;color:#223344;border-radius:10px}. \
    Optional separate svg: <svg viewBox='0 0 320 180'><circle cx='80' cy='70' r='40' fill='#2277aa'/></svg>. \
    Use rect/circle/line/polyline/polygon/text only. No embedded script, URL or event attributes.
    """

    private static let drawing = """
    Declare drawing on the payload, then return {state,drawing} with recalculated nodes. \
    Example: {"width":640,"height":320,"duration":4,"nodes":[{"shape":"path","points":[[0,160],[320,60],[640,160]],"stroke":"#146CC3","lineWidth":2},{"shape":"circle","r":6,"fill":"#E96012","frames":[{"t":0,"x":0,"y":160},{"t":1,"x":640,"y":160}]}]}.
    Other shapes: rect (width,height), text (text,size), group (children). Use x,y offsets, rotation in radians, uniform scale, hit for a button ID. \
    Optional looping duration 0.1–600 seconds, frames t strictly increasing 0…1. At most 256 nodes, 8192 points, #RRGGBB.
    """

    private static let scene = """
    For 3D declare scene on the canvas payload, and return {state,scene} on updates. The bundled renderer owns Three.js and shaders. \
    Example scene: {"camera":{"distance":9,"pitch":0.4},"speed":1,"nodes":[{"shape":"sphere","color":"#ffb030","position":[3,0,0],"scale":[0.4,0.4,0.4],"orbit":0.6}]}.
    Use speed 0…20 and up to 128 nodes. Shape: group/sphere/box/plane/cylinder/cone/torus/ring or line with points. \
    Use #RRGGBB, vector triples for position, rotation, spin or positive scale, orbit in radians/second about Y. No external assets.
    """
}
