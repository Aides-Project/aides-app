import AidesCore

extension InstalledComponent {
    /// Report the negotiated presentation ABI to clients checking the ZIP
    /// against its catalog row. Keep older clients on the live-page projection
    /// without blocking unrelated connectors, views, or permission changes.
    func catalogRequirements(widgetPresentation: Bool) -> CJ {
        let requirements = hostRequirements
        guard widgetPresentation, var fields = requirements.objectValue,
              manifest.widgets?.contains(where: { definitions?[$0.entry]?["widgetPresentation"] != nil }) == true
        else { return requirements }
        fields[HostCapability.widgetPresentation] = .int(1)
        return .object(fields)
    }

    /// Explicit allowlist for the catalog. No page layout, actions, references,
    /// account settings, source data, or user-defined aliases enter a sample.
    func widgetTemplate(_ body: CJ) -> CJ? {
        if body["widgetPresentation"] == nil {
            let size = WidgetGridSize.resolved(body["size"]?.stringValue)
            let kind = WidgetSampleKind.derive(page: body)
            return .object(["size": .string(size.rawValue), "legacyKind": .string(kind.rawValue)])
        }
        guard let definitions, let minimum = manifest.minAidesVersion,
              NativePresentation.supported.contains(body["presentationVersion"]?.intValue ?? 0),
              NativePresentation.localized(body), let declaration = body["widgetPresentation"] else { return nil }
        do {
            try WidgetPresentation.validatePage(body, caller: "widget", minimum: minimum)
            guard let sample = try WidgetPresentation.parse(body) else { return nil }
            var locales = [String:CJ]()
            for (name, table) in definitions where name.hasPrefix("locales/") && name.hasSuffix(".json") {
                locales[String(name.dropFirst(8).dropLast(5))] = table
            }
            try sample.validate(locales: locales)
            return .object(["size": .string(sample.size.rawValue), "widgetPresentation": declaration])
        } catch {
            // Stored snapshots predating current checks must not be able to
            // smuggle extra fields, URLs or interpolated messages to previews.
            return nil
        }
    }
}
