import AidesCore

/// A verified openNotice response selects one page, operation and immutable row version.
struct NoticeSelection: Equatable {
    let view: String
    let operation: String
    let record: String
    let version: Int

    init?(_ response: ComponentJSON) {
        view = response.text("view")
        operation = response.text("operation")
        record = response.text("record")
        guard !view.isEmpty, !operation.isEmpty, !record.isEmpty,
              let version = response["recordVersion"]?.intValue else { return nil }
        self.version = version
    }

    func matches(_ result: ComponentJSON) -> Bool {
        ComponentPage.rows(result).contains { $0.fieldID == record && $0["version"]?.intValue == version }
    }

    /// Beyond the first page, narrow the original list query under its revision.
    /// Bind the ID after resolving the template so even "$state.foo" is literal data.
    func lookup(_ source: ComponentJSON, fields: ComponentJSON, result: ComponentJSON) throws -> ComponentJSON? {
        guard source.text("operation") == operation, result.flag("partial"),
              let revision = result["revision"], revision.intValue != nil,
              !ComponentPage.rows(result).contains(where: { $0.fieldID == record }) else { return nil }
        let input = try ComponentPage.parameters(source,state:fields,row:.null)
        guard input["ids"] == nil || input.strings("ids").contains(record) else { return nil }
        return input.updating("offset",nil).updating("ids",.array([.string(record)])).updating("revision",revision)
    }
}
