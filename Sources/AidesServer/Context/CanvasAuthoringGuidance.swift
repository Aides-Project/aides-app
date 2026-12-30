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
    static func creation(offer: PresentationOffer, grant: CanvasInputGrant?, prefilling: Bool) -> String {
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
        return [schema, policy, events, format].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    static let examplePayload = #"{"version":1,"title":"Double","purpose":"Example","summary":"Double a number","interaction":"Move n","controls":[{"id":"n","label":"Number","kind":"slider","min":0,"max":10,"step":1}],"initialState":{"n":2,"result":4},"script":"\#(revisionScript)"}"#

    static let schema = """
    Use ASCII IDs starting with a letter. number/slider require min/max, select/tabs require options. toggle is boolean. button emits true. \
    Initialize every control except buttons. Script is a synchronous JS function body with (input,state,event); event is null on first run, \
    otherwise {id,value,sequence}. Return {state}. Keep the entire reply below 128 KiB and each event under 500 ms. \
    Never use host APIs, external resources, network, files, credentials, modules, approvals or tool calls. \
    Explain interaction in the summary. Do not claim the work has run or has permission to act.
    """
}
