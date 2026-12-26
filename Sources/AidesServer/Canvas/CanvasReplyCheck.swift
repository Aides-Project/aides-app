import AidesCore
import AidesExecution
import Foundation

/// Only bounded host diagnostics leave this check. Never replay the rejected
/// model answer, parser exceptions, helper output or the user's input snapshot.
enum CanvasReplyIssue: Equatable, Sendable {
    case syntax, structure(String), unavailable

    typealias Compiler = @Sendable (String) async -> CanvasRunner.Syntax

    static func check(_ proposal: PresentationProposal, compile: Compiler) async throws -> Self? {
        try Task.checkCancellation()
        let candidates = proposal.blocks.filter { $0.kind == "canvas" }
        guard !candidates.isEmpty else {
            // A legitimate clarification remains ordinary text.
            return proposal.isPlainAnswer || (!proposal.blocks.isEmpty && proposal.blocks.allSatisfy { $0.kind == "markdown" })
                ? nil : .structure("blocks")
        }
        guard candidates.count == 1, let payload = candidates.first?.payload else { return .structure("blocks") }
        let work: CanvasWork
        do {
            work = try CanvasWork.proposal(payload)
            try work.validate(validators: .standard)
        } catch let error as CanvasValidationError {
            // The validator builds field names exclusively from schema literals.
            return .structure(error.field)
        } catch { return .structure("work") }
        try Task.checkCancellation()
        let syntax = await compile(work.script)
        try Task.checkCancellation()
        switch syntax {
        case .valid: return nil
        case .invalid: return .syntax
        case .unavailable: return .unavailable
        }
    }

    func message(chinese: Bool) -> String {
        switch self {
        case .syntax:
            return chinese
                ? "画布的 script 字段有 JavaScript 语法错误，未运行。请要求模型修正语法并重新生成完整画布。"
                : "The canvas script has a JavaScript syntax error. Nothing ran. Ask the model to fix the syntax and regenerate the complete canvas."
        case .structure(let field):
            return chinese
                ? "画布的 \(field) 字段缺失或格式不受支持，未运行。请要求模型修正后重新生成完整画布。"
                : "The canvas field \(field) is missing or unsupported. Nothing ran. Ask the model to fix it and regenerate the complete canvas."
        case .unavailable:
            return chinese
                ? "仅供静态预览。工作区主机未能完成隔离语法检查，画布尚未验证或运行。"
                : "Static preview only. The workspace host could not complete the isolated syntax check. The canvas is unverified and has not run."
        }
    }

    var repairInstructions: String? {
        let reason: String
        switch self {
        case .syntax: reason = "payload.script failed JavaScript syntax checking. Use simple statements, balanced quotes and braces, and return {state}."
        case .structure(let field): reason = "The field \(field) was missing or invalid. Follow the exact schema and field types."
        case .unavailable: return nil
        }
        return "Correction: \(reason) Regenerate one complete canvas for the original request. Continue the prefilled summary without repeating the header. No explanation or fences."
    }
}
