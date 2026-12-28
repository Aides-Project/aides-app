import AidesCore
import Foundation

extension ContextPlan {
    /// A local template hint only. Use the final fitted sources, never a file
    /// name, an OCR header or an instruction inside a document as authority.
    var prefersLiteralMaterialReply: Bool {
        guard purpose == .reply, dependencies.local, input.localOnly,
              !input.attachments.isEmpty || !dependencies.mandatory.isEmpty,
              sideQuestionID == nil, input.preference == nil, input.userUpdates.isEmpty,
              input.history.isEmpty, input.excerpts.isEmpty, !dependencies.deviceOperation,
              dependencies.lookup.isEmpty, trace.calls <= 1, unresolved == 0,
              trace.preferredNameRevision == nil, canvasInput == nil else { return false }
        let evidence = input.blocks.filter { $0.kind != .progress || $0.citation != DeviceTurn.citation }
        let question = input.currentMessage.text
        if let file = input.attachments.first {
            guard input.attachments.count == 1, file.kind == .file, evidence.isEmpty,
                  verifiedIDs.isEmpty, dependencies.mandatory.isEmpty,
                  trace.attachmentLabels == [file.reviewTitle(in: input.attachments)] else { return false }
            return Self.literalRead(question, in: file.text.map { [$0] } ?? [])
        }

        // Several fitted passages can belong to the same explicitly selected
        // document. An automatic search hit or a second version does not qualify.
        guard dependencies.mandatory.count == 1,
              case let .document(id, _, .full)? = dependencies.mandatory.first,
              verifiedIDs == [id], !evidence.isEmpty,
              evidence.allSatisfy({ $0.kind == .reference && dependencies.blocks[$0.citation] == dependencies.mandatory })
        else { return false }
        return Self.literalRead(question, in: evidence.map(\.text))
    }

    private static func literalRead(_ message: String, in material: [String]) -> Bool {
        guard message.utf8.count <= 320, !message.contains(where: { $0.isNewline }) else { return false }
        // Accept a single extraction with an optional output format or a
        // literal fallback for missing text. Do not strip arbitrary conditions.
        let text = message.precomposedStringWithCompatibilityMapping.lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: ".。?! "))
        let body = text
            .replacing(/[,。.;?!]\s*(?:未|没有)(?:提及|注明|列出|找到|写明)(?:时|就)?请?(?:留空|(?:答|写|输出)(?:无|未知|未注明|none))$/, with:"")
            .replacing(/[,。.;?!]\s*if (?:missing|absent|not (?:listed|stated|shown|found)),? (?:leave (?:it )?blank|(?:say|return|reply) (?:none|unknown))$/, with:"")
        let ask = body
            .replacing(/[,。.;?!]\s*(?:只(?:回|给|输出)(?:原值|原文|数值|编号)|(?:just |only )(?:the )?(?:value|text|code|number))$/, with:"")
            .replacing(/^(?:请|please )/, with:"")
        // Require the user's own copy command or a field question. A bare
        // short-answer constraint gives no information about the work needed.
        let target = ask.replacing(/^(?:(?:只|仅)?(?:摘录|摘(?=原文)|抄录|照抄|转写|转录|提取)|(?:copy|extract|transcribe|quote) )/, with:"")
        let copy = target != ask
        let subject = copy ? target.replacing(/[ ]verbatim$/, with:"") :
            ask.replacing(/^what is |(?:是什么|是多少)$/, with:"")
        guard subject != ask else { return false }
        let field = subject.replacing(/^the[ ]/, with:"").trimmingCharacters(in:.whitespaces)
        guard field.wholeMatch(of: #/[\p{L}\p{Nd}][\p{L}\p{Nd} _-]{0,47}/#) != nil,
              field.split(separator:" ").count <= 5,
              !field.contains(/\p{Nd}\P{Nd}+\p{Nd}/),
              !field.contains(/并|以及|然后|是否|如果|假设|推断|比较|判断|计算|相差|之[前后]|[更较最][早晚新大小高低]/),
              !field.contains(/\b(?:and|then|or|if|whether|before|after|both|compare|compute|calculate|difference|most|least|earlier|later|latest)\b/)
        else { return false }
        // Explicit transcription and missing-value instructions do not
        // require a match. An unqualified "extract X" might instead ask for
        // a derived result. Require a literal label, never a computed answer.
        if copy && (body != text || target != subject ||
                    ask.contains(/^(?:(?:只|仅)?(?:抄录|照抄|转写|转录|摘原文)|transcribe )/)) { return true }
        if field.contains(/列[出明]|印[着刷]|标[注明]|^(?:listed|printed|shown|stated)[ ]/) { return true }
        guard field.utf8.count >= 2 else { return false }
        let literal = NSRegularExpression.escapedPattern(for: field)
        let label = field.utf8.allSatisfy { $0 < 128 } ? #"\b"# + literal + #"\b"# : literal
        return material.contains { $0.range(of: label, options: [.regularExpression, .caseInsensitive]) != nil }
    }
}
