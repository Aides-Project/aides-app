import AidesCore
import Foundation
import Vapor

extension ServerState {
    func componentCatalog(_ query:CJ, invalid:Set<String> = [], iconRegistry:ComponentRegistry? = nil, device:UUID? = nil) throws -> CJ {
        if query["mastodonChoice"] != nil { return try mastodonBindingChoice(query,device:device) }
        let area = query["area"]?.uuid, project = query["project"]?.uuid
        guard (query["area"] == nil || area != nil), (query["project"] == nil || (project != nil && area != nil))
        else { throw Abort(.badRequest) }
        if let area { _ = try chatArea(area, projectID:project) }
        let members = componentMembership
        var memberAreas = [String:[String]]()
        for (id,keys) in members {
            for key in keys { memberAreas[key,default:[]].append(id.uuidString) }
        }
        let counts = Dictionary(grouping: bindings ?? [], by: \.component).mapValues(\.count)
        var usage = [String:Set<UUID>]()
        if area == nil {
            for binding in bindings ?? [] { usage[binding.component,default:[]].insert(binding.area) }
            for set in components.datasets.values {
                if let manager = set.manager { usage[manager.uuidString,default:[]].insert(set.area) }
            }
        }
        let visible = (bindings ?? []).filter {
            $0.area == area && (project == nil || $0.projects.isEmpty || $0.projects.contains(where:{ $0 == project }))
        }
        let connectors = Dictionary(visible.filter { $0.kind == .connector }.map { ($0.id, $0) },
                                    uniquingKeysWith: { first,_ in first })
        let unavailable = visible.compactMap { page -> CJ? in
            guard page.kind == .view || page.kind == .widget,
                  let connector = components.settings[page.id]?["connector"]?.uuid.flatMap({ connectors[$0] }),
                  unavailablePage(page,connector:connector) else { return nil }
            return .id(page.id)
        }
        let configured = Set(visible.filter { bindingInTime($0.id) }.map(\.id))
        let ids = Set(visible.filter { componentsAllowed($0) && configured.contains($0.id) }.map(\.id))
        let active = visible.filter { $0.enabled && ids.contains($0.id) }
        let localized = query["localeCapability"]?.intValue == NativePresentation.localizedVersion
        let negotiatedTemplates = WidgetPresentation.negotiated(with: query["hostCapabilities"])
        let gallery = localized && project == nil && query["languagesOnly"] != .bool(true) && negotiatedTemplates
        let packages = try (installed ?? [:]).values.sorted { $0.storageKey < $1.storageKey }.map { package -> CJ in
            var metadata = [String:CJ](), pages = [String:CJ]()
            // The legacy pages map has no kind discriminator. Only project
            // unique IDs there, otherwise a skill can inherit a widget form.
            let entries = package.manifest.entries
            let occurrences = Dictionary(grouping: entries.filter { $0.0 != .connector }, by: { $0.1.id })
            var configurations = [String:CJ]()
            var sourceDefaults = [String:CJ]()
            var presentation = [String:CJ]()
            var names = [String:CJ]()
            var templates = [String:CJ]()
            // Management sees names and form labels. Limit other page copy to
            // enabled bindings in the requested Area and project.
            var keys: Set<String> = ["component.name","component.description"]
            var includeControls = false
            func collect(_ data: CJ?) {
                guard let data else { return }
                if let text = data.stringValue, text.hasPrefix(ComponentMessages.marker) {
                    keys.insert(String(text.dropFirst(ComponentMessages.marker.count)))
                }
                if let fields = data.objectValue { for value in fields.values { collect(value) } }
                if let list = data.arrayValue { for value in list { collect(value) } }
            }
            for (kind,entry) in entries {
                let identity = kind.rawValue + "." + entry.id
                keys.insert(identity + ".name")
                keys.insert(identity + ".description")
                guard let body = package.definitions?[entry.entry] else { continue }
                if localized {
                    collect(body["configuration"])
                    collect(body["title"])
                    // Project only validated static sample keys. This is not page
                    // access and must never rely on a visible or enabled grant.
                    if gallery, kind == .widget, !invalid.contains(package.storageKey),
                       let template = package.widgetTemplate(body) {
                        templates[entry.id] = template
                        collect(template["widgetPresentation"])
                    }
                    if (kind == .view || kind == .widget) && active.contains(where: {
                        $0.component == package.storageKey && $0.kind == kind && $0.entry == entry.id
                    }) {
                        includeControls = true
                        collect(NativePresentation.livePage(body))
                    }
                }
                if kind == .view || kind == .widget {
                    let key = kind.rawValue + "." + entry.id
                    if let version = body["presentationVersion"] { presentation[key] = version }
                    if let title = body["title"] {
                        var display: [String:CJ] = ["title":title]
                        if let translation = body["translations"]?[title.text] {
                            display["translations"] = .object([title.text:translation])
                        }
                        if body["chat"] == .array([.object(["mode":.string("entry")])]) {
                            display["chatEntry"] = .bool(true)
                            if kind == .widget { display["target"] = body["target"] }
                        }
                        names[key] = .object(display)
                    }
                }
                if kind == .connector {
                    keys.insert(identity + ".resourceHint")
                    // Management can display operation titles before any page is enabled.
                    // Never include other page, script or provider fields in this projection.
                    if localized, let english = package.definitions?["locales/en.json"] {
                        for operation in body["operations"]?.list ?? [] {
                            guard let id = operation["id"]?.stringValue,
                                  let name = operation["name"]?.stringValue else { continue }
                            let marker = ComponentMessages.marker
                            let key = name.hasPrefix(marker) ? String(name.dropFirst(marker.count)) : "op." + id
                            guard let source = english[key]?.stringValue,
                                  name.hasPrefix(marker) || source == name else { continue }
                            keys.insert(key)
                        }
                    }
                    var display = body.objectValue ?? [:]
                    display["purposeUses"] = DataPurposePolicy.catalog(body, entry: entry.id, package: package, state: self)
                    display["supportsDocuments"] = .bool(body["resources"]?.list.contains { $0["type"] == .string("documents") } == true)
                    metadata[entry.id] = .object(display)
                    if let area, project == nil, componentsEnabled(area), !componentPaused(package.storageKey, in: area),
                       members[area]?.contains(package.storageKey) == true, !invalid.contains(package.storageKey) {
                        let siblings = visible.filter {
                            $0.component == package.storageKey && $0.kind == .connector && $0.entry == entry.id
                        }
                        let restricted = !siblings.isEmpty && !siblings.contains {
                            $0.enabled && ids.contains($0.id) && $0.projects.isEmpty
                        }
                        sourceDefaults[entry.id] = additionalSourceOperations(package, entry: entry.id,
                            definition: body, area: area, restricted: restricted)
                    }
                } else if let schema = body["configuration"] {
                    if occurrences[entry.id]?.count == 1 { pages[entry.id] = .object(["configuration":schema]) }
                    else { configurations[identity] = schema }
                }
            }
            var extra = [String:CJ]()
            if !sourceDefaults.isEmpty { extra["additionalSourceOperations"] = .object(sourceDefaults) }
            if !configurations.isEmpty { extra["entryConfigurations"] = .object(configurations) }
            if localized, !invalid.contains(package.storageKey), let definitions = package.definitions {
                extra["presentations"] = .object(presentation)
                extra["pageNames"] = .object(names)
                if !templates.isEmpty { extra["widgetTemplates"] = .object(templates) }
                // The authorized installation catalog contains static UI data only.
                // A generation and revision match is required before omitting known dictionaries.
                var tables = [String:CJ]()
                for (path,value) in definitions where path.hasPrefix("locales/") {
                    tables[String(path.dropFirst(8).dropLast(5))] = value
                }
                let legacy = definitions.values.contains { $0["translations"]?.objectValue?.isEmpty == false }
                let tags = Set(tables.keys).union(legacy ? ["en","zh-Hans"] : [])
                extra["languages"] = .array(tags.sorted().map(CJ.string))
                if query["languagesOnly"] == .bool(true) {
                    return .object(["id":.string(package.storageKey),"languages":extra["languages"] ?? .array([])])
                }
                if !tables.isEmpty, let generation = package.generation {
                    let projection = templates.isEmpty ? "operation-titles-v1" : "widget-templates-v1"
                    let scope = [projection, workspaceID?.uuidString, area?.uuidString, project?.uuidString,
                                 package.storageKey, generation.uuidString, package.digest].map { $0 ?? "-" }
                    let grants = active.filter { $0.component == package.storageKey }.map { $0.id.uuidString }.sorted()
                    let stamp = LocalImport.digest(Data((scope + grants + [String(contextRevision ?? 0)]).joined(separator: ":").utf8))
                    extra["localeStamp"] = .string(stamp)
                    if query["knownLocales"]?[package.storageKey] != .string(stamp) {
                        extra["locales"] = .object(tables.mapValues { table in
                            .object((table.objectValue ?? [:]).filter { keys.contains($0.key) ||
                                (includeControls && $0.key.hasPrefix("ui.")) })
                        })
                    }
                }
            }
            // Older dashboards validate the shape of these three arrays.
            // Disabled features remain disabled in the binding projection.
            extra["memberAreas"] = .array((memberAreas[package.storageKey] ?? []).sorted().map(CJ.string))
            extra["pausedComponentAreas"] = .array([])
            extra["pausedMemberAreas"] = .array([])
            if let area, project == nil, members[area]?.contains(package.storageKey) == true,
               let notice = components.pauseMigrationNotices?[area]?[package.storageKey] {
                extra["pauseMigrationNotice"] = .id(notice)
            }
            extra["bindingCount"] = .int(counts[package.storageKey] ?? 0)
            let incompatible = package.manifest.minAidesVersion.map { (try? PackageContract.supports($0)) != true } ?? false
            let requirements = package.catalogRequirements(widgetPresentation: negotiatedTemplates)
            let upgrade = !HostCapability.accepts(requirements, advertised:query["hostCapabilities"])
            if requirements.objectValue?.isEmpty == false {
                extra["hostRequirements"] = requirements
                extra["upgradeClient"] = .bool(upgrade)
            }
            extra["incompatible"] = .bool(incompatible || upgrade)
            // Older stored manifests omitted icon. Recover just that field from the
            // pinned file in management views, without rewriting the installed record.
            var manifest = try CJ.encoding(package.manifest)
            if package.manifest.icon == nil, let iconRegistry, !invalid.contains(package.storageKey),
               let icon = package.verifiedLegacyIcon(in: iconRegistry), var fields = manifest.objectValue {
                fields["icon"] = .string(icon)
                manifest = .object(fields)
            }
            let summary: [String:CJ] = ["id":.string(package.storageKey),"manifest":manifest,
                            "source":.string(package.github == nil ? "local" : "github"),"official":.bool(package.github?.official == true),
                            "repository":.string(package.github?.repository ?? ""),"digest":.string(package.digest ?? ""),
                            "ownerID":package.github.map { .int($0.ownerID) } ?? .null,
                            "repositoryID":package.github.map { .int($0.repositoryID) } ?? .null,
                            "generation":package.generation.map(CJ.id) ?? .null,
                            "updatePolicy":.string(package.effectiveUpdatePolicy),"connectors":.object(metadata),"pages":.object(pages),
                            "areas":.array((usage[package.storageKey] ?? []).map(\.uuidString).sorted().map(CJ.string)),
                            "invalid":.bool(package.definitions == nil || invalid.contains(package.storageKey))]
            return .object(summary.merging(extra) { prior,_ in prior })
        }
        let rows = try visible.map { binding -> CJ in
            var fields = components.settings[binding.id]?.objectValue ?? [:]
            fields.merge(try CJ.encoding(binding).objectValue ?? [:]) { _,new in new }
            if binding.kind == .connector, let definition = installed?[binding.component]?.definition(binding),
               let settings = components.settings[binding.id] {
                if binding.entry == "repository", installed?[binding.component]?.manifest.id == "github" {
                    fields["availableOperations"] = .array(GitHubInspection.available(binding,in:self).sorted().map(CJ.string))
                }
                fields["selectionRestricted"] = .bool(!SelectionSourceGrant.mayRetain(binding,settings:settings,original:definition,in:self))
            }
            fields.removeValue(forKey:"generation")
            fields.removeValue(forKey: HomeLightReview.storageKey)
            fields.removeValue(forKey:"directoryID")
            fields["fileSelections"] = HostFileSelection.visible(.object(fields))
            fields.removeValue(forKey:"fileGrants")
            if let source = fields["apple"]?.objectValue {
                fields["apple"] = .object(source.filter { ["profile","device","revision","label","cloud","actions"].contains($0.key) })
            }
            if let directory = components.directories[binding.id] { fields["directoryName"] = .string(URL(fileURLWithPath:directory).lastPathComponent) }
            fields.removeValue(forKey:"mcpPins")
            if !localized, [.widget, .view].contains(binding.kind),
               let page = installed?[binding.component]?.definition(binding),
               let title = page["title"]?.stringValue,
               let translation = page["translations"]?[title]?.stringValue {
                fields["presentationTitleZH"] = .string(translation)
            }
            if binding.kind == .widget, var presentation = components.widgetLayout?[binding.id]?.objectValue {
                // A legacy binding row describes a single presentation only.
                presentation["instances"] = nil
                fields["widgetLayout"] = .object(presentation)
            }
            fields["installation"] = .string(binding.component)
            fields["configuredEnabled"] = .bool(binding.enabled)
            if !ids.contains(binding.id) { fields["enabled"] = .bool(false) }
            return .object(fields)
        }
        let sets = components.datasets.values.filter { $0.area == area && project == nil }.map { set -> CJ in
            let isDocuments = set.definition == ComponentDataset.documents
            var fields: [String:CJ] = [
                "id":.id(set.id), "name":.string(set.name), "area":.id(set.area), "revision":.int(set.revision),
                "definition":set.definition, "documents":.bool(isDocuments), "sourceBound":.bool(set.favoriteBinding != nil),
                "quarantined":.bool(set.copiesVerified == false), "manager":set.manager.map(CJ.id) ?? .null
            ]
            // A restriction can be displayed without exposing its binding or
            // the size of a private source. A missing count never means zero.
            if !isDocuments, set.copiesVerified != false, !LocalDatasetUse.sensitive(set, in: self) {
                fields["recordCount"] = .int(set.records.values.reduce(0) { $0 + $1.count })
            }
            return .object(fields)
        }
        let hostSets = Set(sets.filter { $0["quarantined"] != .bool(true) }.compactMap { $0["id"]?.uuid })
        let copies = try (documents ?? []).filter { hostSets.contains($0.binding) }.map { try CJ.encoding($0) }
        let projected = try active.flatMap { binding -> [CJ] in
            let names = components.settings[binding.id]?["slots"]?.objectValue?.keys.map { Optional($0) } ?? [nil]
            return try names.flatMap { slot -> [CJ] in
                let allowed = (try? grantedDocuments(binding,slot:slot,permission:"list")) ?? []
                return try allowed.map { doc in
                    var row = try CJ.encoding(doc).objectValue ?? [:]
                    row["binding"] = .id(binding.id)
                    row["slot"] = slot.map(CJ.string)
                    return .object(row)
                }
            }
        }
        let scopedAccounts = Set(rows.compactMap { $0["connection"]?.uuid })
        let connections = components.connections.compactMap { id,row -> CJ? in
            guard project == nil || scopedAccounts.contains(id) else { return nil }
            if row["generation"] != nil { return try? HostAccount.decode(row).catalogProjection(in:self) }
            return .object((row.objectValue ?? [:]).filter { ["id","name","entry","origin","installation"].contains($0.key) })
        }
        var catalog: [String:CJ] = ["hostCapabilities":HostCapability.advertisement, "activationVersion":.int(1),
                        "featureSwitchVersion":ActivationPlanner.featureSwitchVersion,
                        "homeLightTargetVersion": HomeLightReview.version,
                        "workspaceID":workspaceID.map(CJ.id) ?? .null, "memberships":.bool(true),"backgroundUpdates":.bool(true),
                            "componentRetirementVersion":.int(1),
                        "areaEnabled":.bool(true),"componentsAlwaysOn":.int(1),
                        "revision":.int(contextRevision ?? 0),"installations":.array(packages),"bindings":.array(rows),
                        "selectionHandoffs":.bool(true),"fileLocationPicker":.int(1),
                        "widgetRevision":.int(components.widgetRevision ?? 0),"activity":.bool(true),"projectActivity":.bool(true),
                        "datasets":.array(sets),"connections":.array(connections),
                        "unavailablePages":.array(unavailable),
                        "accountAccess":accountAccess(scopedAccounts.union(connections.compactMap { $0["id"]?.uuid })),
                        "rules":.array(components.rules.values.filter { $0["binding"]?.uuid.map(configured.contains) == true }.compactMap { automationProjection($0,device:device) }),
                        "copies":.array(copies),"documents":.array(projected),"copyImportVersion":.int(1)]
        // A read-only management projection, separate from editable bindings
        // and fileSelections. No bookmarks, selectors or paths leave the host.
        if area != nil, project == nil, let device, (try? requirePairedDevice(device)) != nil {
            var targets = [String:CJ]()
            for binding in active where binding.kind == .connector {
                guard let settings = components.settings[binding.id], settings["fileGrants"] != nil,
                      (try? activeBinding(binding.id)) != nil,
                      let files = try? HostFileSelection.grants(settings) else { continue }
                var roles = [String:CJ]()
                for (role,grant) in files where HostFileSelection.roles.contains(role) {
                    guard grant.binding == binding.id, grant.installation == binding.component,
                          grant.area == binding.area, grant.entry == binding.entry, let target = grant.target
                    else { continue }
                    roles[role] = .id(target)
                }
                if !roles.isEmpty { targets[binding.id.uuidString] = .object(roles) }
            }
            catalog["fileTargets"] = .object(targets)
        }
        if let area, project == nil { catalog["widgetGrid"] = widgetGridCatalog(area: area) }
        return .object(catalog)
    }

    // These are requested actions for a NEW source, never proof of access.
    // Existing choices belong to the particular source the user reviewed.
    private func additionalSourceOperations(_ package: InstalledComponent, entry: String, definition: CJ,
                                            area: UUID, restricted: Bool) -> CJ {
        guard !restricted, let workspaceID, let installation = package.installation else { return .array([]) }
        let pending = components.activationChoices?.first {
            $0.binding == nil && $0.matches(workspaceID, installation, area, .connector, entry)
        }
        var requested = Set((definition["operations"]?.list ?? []).compactMap { op -> String? in
            guard op["availability"]?.strings.contains(where: { OperationEligibility.permits(op, $0) }) == true
            else { return nil }
            return op["id"]?.stringValue
        })
        if let pending {
            guard pending.enabled, !pending.removed, pending.requiresReview != true,
                  let current = try? ActivationChoice.signatures(definition, package: package) else { return .array([]) }
            requested = requested.intersection(pending.selected).filter {
                current[$0] != nil && pending.reviewed[$0] == current[$0]
            }
        }
        return .array(requested.sorted().map(CJ.string))
    }

    func bindingInTime(_ id: UUID, now: Date = .now) -> Bool {
        guard let limit = components.settings[id]?["expires"] else { return true }
        guard let seconds = limit.intValue else { return false }
        return Double(seconds) > now.timeIntervalSince1970
    }

    func activeBinding(_ id:UUID) throws -> ComponentBinding {
        guard bindingInTime(id), let binding = bindings?.first(where:{ $0.id == id && $0.enabled }),
              componentsAllowed(binding), installed?[binding.component]?.definitions != nil else { throw Abort(.forbidden) }
        try requireArea(binding.area)
        if let settings = components.settings[id] {
            // A mixed connector may still serve its independent local operations.
            // The Apple gateway also checks the target of every Apple invocation.
            if let source = settings["apple"], Set(settings["operations"]?.strings ?? []) == Set(source["actions"]?.strings ?? []) {
                try requirePairedDevice(source.identifier("device"))
            }
            if let target = settings["directoryTarget"]?.uuid { try requireResourceTarget(target) }
            for grant in try HostFileSelection.grants(settings).values {
                if let target = grant.target { try requireResourceTarget(target) }
            }
        }
        return binding
    }

    func pageConnector(_ page:ComponentBinding) throws -> ComponentBinding {
        guard [.view,.widget].contains(page.kind),
              let id = components.settings[page.id]?["connector"]?.uuid else { throw Abort(.forbidden) }
        let b = try activeBinding(id)
        guard let entry = installed?[page.component]?.manifest.entries.first(where: {
                  $0.0 == page.kind && $0.1.id == page.entry
              })?.1, b.kind == .connector, b.area == page.area, b.component == page.component,
              b.projects.isEmpty || (!page.projects.isEmpty && Set(page.projects).isSubset(of:b.projects)),
              components.settings[page.id]?["connectorVersion"]?.intValue == b.version else { throw Abort(.forbidden) }
        let required = (entry.requires ?? []).filter { $0.hasPrefix("connector:") }
        let accepted = required.isEmpty ? (entry.optionalRequires ?? []) : required
        guard accepted.contains("connector:" + b.entry) else { throw Abort(.forbidden) }
        return b
    }

    func checkPageDependencies(_ binding:ComponentBinding, definition:CJ) throws {
        let requires = installed?[binding.component]?.manifest.entries.first(where: {
            $0.0 == binding.kind && $0.1.id == binding.entry
        })?.1.requires ?? []
        if definition["dataSources"]?.list.isEmpty == false || definition["actions"]?.list.isEmpty == false ||
            requires.contains(where:{ $0.hasPrefix("connector:") }) || components.settings[binding.id]?["connector"] != nil {
            _ = try pageConnector(binding)
        }
    }

    private func requireResourceTarget(_ target: UUID) throws {
        try requirePairedDevice(target)
        guard devices?.host == target else { throw Abort(.forbidden) }
    }

    @discardableResult
    mutating func saveBinding(_ raw:CJ, registry:ComponentRegistry, device:UUID, github:GitHubSelection? = nil) throws -> UUID {
        try requirePairedDevice(device)
        let installation = try raw.identifier("installation")
        let area = try raw.identifier("area")
        let lightReview = try HomeLightReview(raw)
        let entry = try lightReview != nil ? "homeassistant" : raw.field("entry")
        guard let kind = EntryKind(rawValue:try raw.field("kind")), let package = installed?[installation.uuidString],
              package.definitions != nil else { throw Abort(.badRequest) }
        var b = ComponentBinding(area:area,component:installation.uuidString,kind:kind,entry:entry)
        if raw["id"] != nil {
            guard let old = bindings?.first(where:{ $0.id == raw["id"]?.uuid }), old.version == raw["version"]?.intValue,
                  old.component == b.component, old.area == area, old.entry == entry, old.kind == kind else { throw Abort(.conflict) }
            b = old
        } else if let ticket = raw["appleTicket"]?.uuid {
            guard let choice = context.appleChoices[ticket], choice.scope == AppleSourceScope.project(raw),
                  choice.invocation.origin == device else { throw Abort(.forbidden) }
            b = choice.proposal
        }
        // Older clients can still turn off an existing grant. Never consume a
        // replacement folder ticket or rewrite the stored scope on this path.
        if package.github?.retired == true {
            guard raw["id"]?.uuid == b.id, raw["enabled"] == .bool(false) else { throw Abort(.forbidden) }
            b.enabled = false
            try bind(b)
            return b.id
        }
        b.enabled = raw["enabled"]?.boolValue ?? true
        b.manual = raw["manual"]?.boolValue ?? false
        b.eligible = raw["eligible"]?.boolValue ?? false
        // Enforce the interactive-only registration on writes from every
        // client. Older skill and widget bindings may still be disabled.
        // Development archives have no catalog receipt and cannot acquire
        // a Vercel OAuth account. They remain usable for isolated previews.
        if b.enabled, package.manifest.id == "vercel", package.github != nil {
            guard VercelOAuth.trusted(package,installation:installation), VercelService.installed != nil,
                  (kind == .connector && entry == "vercel" &&
                   raw["connection"]?.uuid.flatMap({ components.connections[$0]?["method"] }) == .string("oauth")) ||
                  (kind == .view && raw["connector"]?.uuid != nil) else { throw ComponentAdapterError.denied }
            b.manual = true
            b.eligible = false
        }
        let projects = raw["projects"]?.list ?? []
        b.projects = projects.compactMap(\.uuid)
        guard b.projects.count == projects.count else { throw Abort(.badRequest) }
        var fields = (raw.objectValue ?? [:]).filter { ["name","operations","connection","resources","dataset","configuration","connector","size","order","expires"].contains($0.key) }
        if kind == .widget {
            // Layout is independent from the grant. Preserve legacy preferences
            // when a binding is edited, even if a new client omits both fields.
            if fields["name"] == .string(""), components.settings[b.id]?["name"] == nil {
                fields["name"] = nil
            }
            for key in ["size", "order", "name"] {
                let stored = components.settings[b.id]?[key]
                if let supplied = fields[key], supplied != stored { throw Abort(.badRequest) }
                fields[key] = stored
            }
        }
        if let expiry = raw["expires"] {
            guard let seconds = expiry.intValue, seconds < 253_402_300_800,
                  !b.enabled || Double(seconds) > Date.now.timeIntervalSince1970 else { throw Abort(.badRequest) }
        }
        let definition = package.definition(b)
        if let schema = definition?["configuration"] { try ComponentSchema.check(raw["configuration"] ?? .object([:]),schema) }
        var reservedGeneration: UUID?
        if kind == .connector {
            try DataPurposeConsent.save(raw, previous: components.settings[b.id], into: &fields)
            try requireDriveAgentChoice(raw, binding:&b)
            reservedGeneration = try bindAppleSource(raw, to: b, definition: definition, device: device, fields: &fields)
            let ops = Set(definition?["operations"]?.list.compactMap { $0["id"]?.stringValue } ?? [])
            guard Set(raw["operations"]?.strings ?? []).isSubset(of:ops) else { throw Abort(.forbidden) }
            if let connection = raw["connection"]?.uuid {
                guard let owner = components.connections[connection], owner["installation"]?.uuid == installation,
                      owner["entry"]?.text == entry else { throw Abort(.forbidden) }
                if b.enabled { try requireActiveConnection(connection) }
                try bindGitHub(raw,binding:b,row:owner,proof:github,fields:&fields)
                if b.enabled, let definition {
                    if entry == "vercel", owner["method"] == .string("oauth") {
                        try VercelService.validateBinding(raw, account:HostAccount.decode(owner))
                    }
                    for op in definition["operations"]?.list ?? [] where raw["operations"]?.strings.contains(op["id"]?.text ?? "") == true {
                        try checkConnection(owner,id:connection,operation:op,definition:definition)
                        try ServiceSourceGrant.validateSelection(raw,operation:op,entry:entry)
                    }
                }
            }
            if let previous = components.settings[b.id], previous["connection"]?.uuid != raw["connection"]?.uuid {
                // Do not inherit a different account's local uploads or save destinations.
                let replaced = Set(raw["revokeFiles"]?.strings ?? []).union(raw["fileTokens"]?.objectValue?.keys.map { $0 } ?? [])
                guard try Set(HostFileSelection.grants(previous).keys).isSubset(of: replaced),
                      previous["directoryID"] == nil || raw["revokeDirectory"] == .bool(true) ||
                        raw["directoryToken"]?.uuid != nil else { throw Abort(.forbidden) }
            }
            if raw["fileTokens"] != nil || components.settings[b.id]?["fileGrants"] != nil {
                guard definition?["operations"]?.list.contains(where: {
                    $0["execution"]?["adapter"] == .string("host") &&
                        ["file","format"].contains($0["execution"]?["capability"]?.text ?? "")
                }) == true else { throw ComponentAdapterError.denied }
                var selected: [String: ComponentFileGrant] = [:]
                for (role, token) in raw["fileTokens"]?.objectValue ?? [:] {
                    guard let id = token.uuid else { throw Abort(.badRequest) }
                    if let (choice, pin) = try consumeResource(id, role: role, device: device, binding: b, raw: raw, registry: registry) {
                        selected[role] = try choice.grant(pin, binding: b, previous: raw["id"]?.uuid)
                    }
                }
                try HostFileSelection.edit(raw, prior: components.settings[b.id] ?? .object([:]), binding: b,
                                           registry: registry, fields: &fields,
                                           metricResource: ComponentCellMetric.resource(in: definition),
                                           target: devices?.host, selected: selected)
            }
            var selection: ResourceChoice?
            if raw["revokeDirectory"] == .bool(true) {
                guard raw["directoryToken"] == nil else { throw Abort(.badRequest) }
                components.directories[b.id] = nil
                let local = definition?["operations"]?.list.filter { op in
                    guard let execution = op["execution"] else { return false }
                    return ["files","cli"].contains(execution["adapter"]?.text ?? "") ||
                        (execution["adapter"] == .string("host") && execution["capability"] == .string("command")) ||
                        (execution["adapter"]?.text == "mcp" && execution["program"] != nil)
                }.compactMap { $0["id"]?.text } ?? []
                fields["operations"] = .array((raw["operations"]?.strings ?? []).filter { !local.contains($0) }.map(CJ.string))
            } else if let token = raw["directoryToken"]?.uuid {
                let pin: ComponentFilePin
                if let (choice, value) = try consumeResource(token, role: "directory", device: device, binding: b, raw: raw, registry: registry) {
                    selection = choice
                    pin = value
                } else {
                    let file = registry.data.appending(path:token.uuidString+".directory")
                    let grant = try JSONDecoder().decode(CJ.self,from:LocalImport.read(file,limit:8192))
                    guard grant["request"] == nil else { throw Abort(.forbidden) }
                    try FileManager.default.removeItem(at:file)
                    let url = URL(fileURLWithPath:try grant.field("path")).standardizedFileURL
                    guard url.resolvingSymlinksInPath().path == url.path, !registry.workspace.path.hasPrefix(url.path+"/"),
                          !url.path.hasPrefix(registry.workspace.path), url.path != "/" else { throw Abort(.forbidden) }
                    pin = try .choose(url, directory: true)
                }
                fields["directoryID"] = .string(pin.identity)
                fields["directoryTarget"] = devices?.host.map(CJ.id)
                components.directories[b.id] = pin.root.path
            } else {
                fields["directoryID"] = components.settings[b.id]?["directoryID"]
                fields["directoryTarget"] = components.settings[b.id]?["directoryTarget"]
            }
            // A fresh local folder choice is required to pin any new executable.
            // Unrelated edits cannot silently approve a replacement binary.
            var pins = [String:CJ]()
            for op in definition?["operations"]?.list ?? [] {
                guard let name = op["id"]?.stringValue, fields["operations"]?.strings.contains(name) == true,
                      let execution = op["execution"], execution["adapter"] == .string("mcp") else { continue }
                var item = ["schema":try CJ.string(execution.field("schemaDigest"))]
                if let program = execution["program"]?.stringValue {
                    if raw["directoryToken"]?.uuid != nil {
                        guard let directory = components.directories[b.id], let identity = fields["directoryID"] else {
                            throw Abort(.forbidden)
                        }
                        var host = ComponentAdapterHost()
                        host.directory = URL(fileURLWithPath:directory,isDirectory:true)
                        host.resource = .object(["directoryID":identity])
                        let bytes = try host.localMCPProgram(program)
                        item["program"] = .string(program)
                        let digest = ComponentAdapterHost.digest(bytes)
                        if let selection, selection.programs[program] != digest { throw Abort(.conflict) }
                        item["digest"] = .string(digest)
                    } else {
                        guard let old = components.settings[b.id]?["mcpPins"]?[name],
                              old["schema"] == item["schema"], old["program"] == .string(program),
                              old["digest"] != nil else { throw Abort(.conflict) }
                        pins[name] = old
                        continue
                    }
                }
                pins[name] = .object(item)
            }
            if !pins.isEmpty { fields["mcpPins"] = .object(pins) }
            if let zone = raw["timeZone"] {
                guard let name = zone.stringValue, TimeZone(identifier:name) != nil else { throw Abort(.badRequest) }
                fields["timeZone"] = zone
            }
            if let slots = raw["slots"] {
                guard let grants = slots.objectValue, grants.count <= 16, let definition else { throw Abort(.badRequest) }
                for (key,value) in grants { _ = try checkSlot(value,key:key,binding:b,definition:definition) }
                fields["slots"] = slots
                fields["dataset"] = grants.count == 1 ? grants.values.first?["dataset"] : nil
            } else if let id = raw["dataset"]?.uuid {
                guard let set = components.datasets[id], set.area == area, set.copiesVerified != false else { throw Abort(.forbidden) }
                if set.definition == ComponentDataset.documents {
                    let resources = definition?["resources"]?.list.filter { $0["type"]?.text == "documents" } ?? []
                    guard resources.count == 1, let slot = resources.first?["id"]?.stringValue else { throw Abort(.forbidden) }
                    fields["slots"] = .object([slot:.object(["dataset":.id(id),
                        "permissions":.array(["list","search","read"].map(CJ.string))])])
                } else {
                    guard definition?["datasets"]?.list.contains(set.definition) == true,
                          set.manager == installation || components.settings[b.id]?["dataset"]?.uuid == id && components.settings[b.id]?["slots"] == nil
                    else { throw Abort(.conflict) }
                }
            }
        }
        if kind == .connector { try requireDropboxChoice(fields,binding:b,device:device) }
        if kind == .connector { try requireDriveChoice(fields,binding:b,device:device) }
        if [.view,.widget].contains(kind), b.enabled {
            guard let definition else { throw Abort(.badRequest) }
            if let connector = raw["connector"]?.uuid {
                fields["connectorVersion"] = .int(try activeBinding(connector).version)
            }
            components.settings[b.id] = .object(fields)
            try checkPageDependencies(b,definition:definition)
        }
        try bind(b, reservedGeneration: reservedGeneration)
        if lightReview?.confirmed == true {
            guard let generation = package.generation, let saved = bindings?.first(where: { $0.id == b.id }),
                  let connection = fields["connection"]?.uuid, let row = components.connections[connection],
                  package.manifest.id == "home-assistant" else { throw Abort(.forbidden) }
            fields[HomeLightReview.storageKey] = try HomeLightReview.pin(
                binding: saved, settings: fields, account: HostAccount.decode(row), installation: generation)
        }
        components.settings[b.id] = .object(fields)
        if raw["requireReadySource"] == .bool(true) {
            guard b.kind == .connector, raw["id"] == nil, b.enabled,
                  let operations = raw["operations"]?.strings, !operations.isEmpty,
                  operations.count == Set(operations).count, raw["operations"]?.list.count == operations.count,
                  operations.allSatisfy({ id in
                      guard let op = definition?["operations"]?.list.first(where: { $0["id"] == .string(id) })
                      else { return false }
                      return op["availability"]?.strings.contains(where: { OperationEligibility.permits(op, $0) }) == true
                  }) else { throw Abort(.forbidden) }
            try verifyConnectorAccess(activeBinding(b.id), requested: Set(operations))
        }
        try recordBindingChoice(b.id)
        return b.id
    }

    mutating func editDataset(_ payload:CJ, in registry:ComponentRegistry) throws -> CJ {
        let action = try payload.field("action")
        guard payload["project"] == nil,
              payload["workspaceID"] == nil || (workspaceID != nil && payload["workspaceID"]?.uuid == workspaceID)
        else { throw Abort(.forbidden) }
        if action == "createCollection" {
            let area = try payload.identifier("area")
            try requireArea(area)
            let set = ComponentDataset(area:area,name:try AidesService.required(payload.field("name"),max:120),definition:ComponentDataset.documents)
            components.datasets[set.id] = set
            return .object(["dataset":.id(set.id)])
        } else if action == "createDataset" {
            let area = try payload.identifier("area"), installer = try payload.identifier("installation")
            try requireArea(area)
            guard let package = installed?[installer.uuidString],
                  let entry = package.manifest.connectors?.first(where: { $0.id == payload["entry"]?.text }),
                  let choices = package.definitions?[entry.entry]?["datasets"]?.list,
                  let schema = choices.first(where: { $0["id"] == payload["schema"] || (payload["schema"] == nil && choices.count == 1) })
            else { throw Abort(.badRequest) }
            let set = ComponentDataset(area:area,name:try payload.field("name"),definition:schema,manager:installer,
                                       source:installer,privateLocal:LocalDatasetUse.sensitive(package) ? true : nil)
            try set.validate()
            components.datasets[set.id] = set
            return .object(["dataset":.id(set.id)])
        } else if action == "restore" {
            let area = try payload.identifier("area")
            try requireArea(area)
            guard let data = payload["data"], let definition = data["definition"] else { throw Abort(.badRequest) }
            var set = ComponentDataset(area:area,name:try data.field("name"),definition:definition)
            if let marker = data["privateLocal"] {
                guard marker == .bool(true), definition != ComponentDataset.documents else { throw Abort(.badRequest) }
                set.privateLocal = true
            }
            for (key,rows) in data["records"]?.objectValue ?? [:] {
                guard let list = rows.arrayValue else { throw Abort(.badRequest) }
                set.records[key] = list
            }
            try set.validate()
            if let attachments = data["attachments"] {
                guard let items = attachments.arrayValue else { throw Abort(.badRequest) }
                if !items.isEmpty {
                    guard definition == ComponentDataset.documents else { throw Abort(.badRequest) }
                    let batch = try DocumentCopies(items, target:set.id, version:1, restoring:true)
                    try batch.write(to:registry)
                    set.documentIDs = batch.documents.map(\.id)
                    documents = (documents ?? []) + batch.documents
                }
            }
            components.datasets[set.id] = set
        } else {
            let id = try payload.identifier("dataset")
            guard var set = components.datasets[id] else { throw Abort(.notFound) }
            try requireArea(set.area)
            guard payload["area"] == nil || payload["area"]?.uuid == set.area else { throw Abort(.forbidden) }
            guard set.copiesVerified != false else { throw Abort(.conflict) }
            // No raw export, migration or ownership transfer of source-bound rows.
            guard set.favoriteBinding == nil || action == "deleteDataset" else { throw Abort(.forbidden) }
            switch action {
            case "copyDetail":
                guard set.definition == ComponentDataset.documents, let doc = documents?.first(where:{
                    $0.id == payload["document"]?.uuid && $0.binding == id && $0.version == payload["version"]?.intValue
                }), set.documentIDs.contains(doc.id) else { throw StorageError("This copy is unavailable or has been replaced.") }
                let bytes = try LocalImport.read(registry.file(doc.id),limit:2097152)
                guard LocalImport.digest(bytes) == doc.digest else { throw Abort(.conflict) }
                if payload["export"] == .bool(true) { return .object(["content":.string(bytes.base64EncodedString())]) }
                let text = try Passage.parse(doc,bytes:bytes).map { $0.location.position + "\n" + $0.text }.joined(separator:"\n\n")
                return .object(["text":.string(text)])
            case "export":
                if payload["format"]?.text == "csv" { return .object(["data":.string(try set.exportCSV())]) }
                let attachments = try (documents ?? []).filter { $0.binding == id }.map { doc -> CJ in
                    let bytes = try LocalImport.read(registry.file(doc.id),limit:2097152)
                    guard LocalImport.digest(bytes) == doc.digest else { throw Abort(.conflict) }
                    return .object(["name":.string(doc.name),"content":.string(bytes.base64EncodedString()),"digest":.string(doc.digest),"version":.int(doc.version),"id":.id(doc.id)])
                }
                var copy: [String:CJ] = ["definition":set.definition, "name":.string(set.name),
                    "records":.object(set.records.mapValues(CJ.array)), "attachments":.array(attachments)]
                if LocalDatasetUse.sensitive(set, in: self) { copy["privateLocal"] = .bool(true) }
                return .object(["data":.object(copy)])
            case "deleteDataset":
                guard !components.settings.values.contains(where:{ Self.datasetIDs($0).contains(id) }) else { throw Abort(.conflict) }
                components.datasets[id] = nil
                if let binding = bindings?.first(where:{ $0.id == id }), installed?[binding.component]?.definitions == nil {
                    bindings?.removeAll { $0.id == id }
                }
                documents?.removeAll { $0.binding == id }
            case "transfer","migrationPreview":
                let owner = try payload.identifier("installation")
                guard let package = installed?[owner.uuidString], package.installation == owner,
                      set.revision < Int.max else { throw Abort(.conflict) }
                let compatible = package.definitions?.values.contains(where:{ body in
                    set.definition == ComponentDataset.documents ?
                        body["resources"]?.list.contains(where: { $0["type"]?.text == "documents" }) == true :
                        body["datasets"]?.list.contains(set.definition) == true
                }) == true
                if action == "migrationPreview" {
                    guard payload["area"]?.uuid == set.area else { throw Abort(.forbidden) }
                    if compatible { return .object(["compatible":.bool(true)]) }
                    let prepared = try preparedMigration(payload,source:set,package:package)
                    return .object(["migration":prepared.ticket])
                }
                if set.definition != ComponentDataset.documents,
                   LocalDatasetUse.sensitive(package) || LocalDatasetUse.sensitive(set, in: self) {
                    set.privateLocal = true
                    set.ordinaryRecordScope = nil
                }
                let former = set.manager
                let migrating = payload["migration"] != nil
                if let ticket = payload["migration"] {
                    let prepared = try preparedMigration(payload,source:set,package:package)
                    guard !compatible, prepared.ticket == ticket else { throw Abort(.conflict) }
                    try Task.checkCancellation()
                    set = prepared.candidate
                } else {
                    guard compatible else { throw Abort(.conflict) }
                    set.manager = owner
                    set.revision += 1
                }
                components.datasets[id] = set
                for i in (bindings ?? []).indices {
                    if let b = bindings?[i], Self.datasetIDs(components.settings[b.id]).contains(id) {
                        var fields = components.settings[b.id]?.objectValue ?? [:]
                        let grants = fields["slots"]?.objectValue
                        let manages = grants?.values.contains { $0["dataset"]?.uuid == id && $0["permissions"]?.strings.contains("manage") == true }
                            ?? (b.component == former?.uuidString)
                        guard migrating || (manages && former != owner) else { continue }
                        // A later transfer back must not restore a retired write grant.
                        if let grants { fields["slots"] = .object(grants.filter { $0.value["dataset"]?.uuid != id }) }
                        if fields["dataset"]?.uuid == id { fields["dataset"] = nil }
                        components.settings[b.id] = .object(fields)
                        cancelComponentReviews([b.id])
                        retireSyncs(binding: b.id)
                        bindings?[i].enabled = false
                        bindings?[i].eligible = false
                        bindings?[i].version += 1
                        bindings?[i].generation = UUID()
                    }
                }
            default: throw Abort(.badRequest)
            }
        }
        return .object([:])
    }
}
