#if DEBUG
import AidesCore
import Foundation

extension ModelClient {
    /// Deterministic substitute for isolated component runs without weights or an
    /// account. It only applies the supplied test glossary and echoes other text.
    func translationFixture(_ request: ModelRequest) throws -> ModelOutput {
        let bytes = Data(request.context.currentMessage.text.utf8)
        let value = try ComponentJSONDocument.decode(bytes,path:"fixture")
        guard let rows = value["items"]?.arrayValue, rows.count <= 32,
              let glossary = value["glossary"]?.arrayValue, glossary.count <= 32 else {
            throw ModelExecutionError.unexpectedResponse
        }
        let items = try rows.map { item -> ComponentJSON in
            guard let id = item["id"], var text = item["text"]?.stringValue, text.utf8.count <= 16384 else {
                throw ModelExecutionError.unexpectedResponse
            }
            for pair in glossary {
                guard let from = pair["source"]?.stringValue, !from.isEmpty,
                      let to = pair["target"]?.stringValue, to.utf8.count <= 320 else { throw ModelExecutionError.unexpectedResponse }
                text = text.replacingOccurrences(of:from,with:to)
                guard text.utf8.count <= 16384 else { throw ModelExecutionError.outputLimit }
            }
            return .object(["id":id,"text":.string(text)])
        }
        let output = try JSONEncoder().encode(ComponentJSON.object(["items":.array(items)]))
        guard output.count <= 4 * request.maxOutputTokens else { throw ModelExecutionError.outputLimit }
        return ModelOutput(text:String(decoding:output,as:UTF8.self),inputTokens:nil,outputTokens:nil)
    }
}
#endif
