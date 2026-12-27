import AidesCore
import SwiftUI

struct LocalModelCatalogModal: View {
    let workspace: Workspace
    let library: LocalModelLibrary
    var selection: Binding<LocalModelCatalogEntry?>? = nil
    let dismiss: () -> Void

    @Environment(\.desktopPalette) private var palette
    @ViewState private var query = ""
    @ViewState private var models: [LocalModelCatalogEntry] = []
    @ViewState private var nextPage: Int?
    @ViewState private var localSelection: LocalModelCatalogEntry?
    private var selectedModel: LocalModelCatalogEntry? {
        get { (selection ?? $localSelection).wrappedValue }
        nonmutating set { (selection ?? $localSelection).wrappedValue = newValue }
    }
    @ViewState private var selectedVariantID: String?
    @ViewState private var catalogPosition: String?
    @ViewState private var submitting = false
    @ViewState private var waiting = true
    @ViewState private var searchGeneration = UUID()
    @ViewState private var displayedQuery = ""
    @ViewState private var catalogError: String?
    @ViewState private var paginationTask: Task<Void, Never>?
    @ViewState private var retryCount = 0
    @FocusState private var isSearchFocused: Bool

    private var variant: LocalModelVariant? {
        selectedModel?.variants.first { $0.id == selectedVariantID }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(palette.edge.color)
            if let selectedModel {
                variantDetail(selectedModel)
            } else {
                catalog
            }
            Divider().overlay(palette.edge.color)
            footer
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("local-model-catalog")
        .disabled(submitting)
        .preference(key: SettingsBusyKey.self, value: submitting || library.isUpdating)
        .onAppear {
            library.clearActionError()
            isSearchFocused = true
        }
        .onDisappear { paginationTask?.cancel() }
        .task(id: ModelHost(workspace)) { await library.watch(workspace) }
        .task(id: SearchRequest(query: query, retryCount: retryCount, target: ModelHost(workspace))) {
            await loadFirst(query: query)
        }
        .onChange(of: selectedModel?.id) { _, id in
            if id == nil { selectedVariantID = nil }
            else { isSearchFocused = false }
        }
        .background {
            Button("") { isSearchFocused = true }
                .keyboardShortcut("f")
                .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(palette.secondary.color)
                TextField(L10n.text("Search local models"), text: $query)
                    .textFieldStyle(.plain)
                    .focused($isSearchFocused)
                    .accessibilityIdentifier("local-model-search")
                DesktopClearSearch(text: $query) { isSearchFocused = true }
            }
            .desktopInput(.search)
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
    }

    private var destination: some View {
        Label(ModelHost.label(workspace), systemImage: workspace.isLocalMode ? "desktopcomputer" : "network")
            .desktopUIFont(.callout).foregroundStyle(palette.secondary.color)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("local-model-host")
    }

    private var catalog: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                destination.padding(.bottom, 8)
                if models.isEmpty && !waiting && catalogError == nil {
                    ContentUnavailableView(
                        L10n.text("No models match your search."),
                        systemImage: "magnifyingglass"
                    )
                }
                ForEach(models) { model in
                    Button {
                        selectedModel = model
                        selectedVariantID = model.variants.count == 1 ? model.variants.first?.id : nil
                        library.clearActionError()
                    } label: {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(model.name).desktopUIFont(.body)
                                Text(model.variants.contains(where: \.acceptsImages)
                                     ? L10n.text("Text and images") : L10n.text("Text"))
                                    .desktopUIFont(.caption)
                                    .foregroundStyle(palette.secondary.color)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").imageScale(.small).foregroundStyle(palette.secondary.color)
                        }
                        .padding(9)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("local-catalog-model-\(model.id)")
                    .id(model.id)
                    if model.id != models.last?.id { Divider().overlay(palette.edge.color) }
                }
                if let error = catalogError {
                    ModelSettingsError(message: error)
                    Button(L10n.text("Retry")) {
                        if let page = nextPage {
                            beginLoadingMore(page: page)
                        } else {
                            retryCount += 1
                        }
                    }
                    .buttonStyle(.desktopFlat)
                } else if let page = nextPage {
                    ProgressView()
                        .controlSize(.small)
                        .frame(maxWidth: .infinity)
                        .padding(7)
                        .accessibilityLabel(L10n.text("Loading more models…"))
                        .id(page)
                        .onAppear { beginLoadingMore(page: page) }
                } else if waiting {
                    ProgressView()
                        .controlSize(.small)
                        .frame(maxWidth: .infinity)
                        .padding(7)
                        .accessibilityLabel(L10n.text("Loading local models…"))
                }
            }
            .scrollTargetLayout()
            .padding(16)
        }
        .scrollPosition(id: $catalogPosition, anchor: .top)
        .scrollBounceBehavior(.basedOnSize)
    }

    private func variantDetail(_ model: LocalModelCatalogEntry) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Button {
                    selectedModel = nil
                    library.clearActionError()
                } label: {
                    Label(L10n.text("Back to models"), systemImage: "chevron.left")
                }
                .desktopLink()
                DesktopSectionHeader(model.name)
                destination
                if model.variants.count == 1, let only = model.variants.first {
                    SettingsDetail(L10n.text("Quantization"), value: only.name)
                } else {
                    DesktopPicker(L10n.text("Quantization"), selection: $selectedVariantID,
                                  options: [DesktopOption<String?>(nil, L10n.text("Choose a version"))]
                                      + model.variants.map { DesktopOption<String?>($0.id, $0.name, detail: modelBytes($0.sizeBytes)) })
                        .accessibilityIdentifier("local-model-quantization")
                }
                if let variant {
                    variantInfo(variant)
                }
                if let error = library.refreshError {
                    ModelSettingsError(message: error)
                    Button(L10n.text("Retry")) { Task { await library.refresh(workspace) } }
                        .buttonStyle(.desktopFlat)
                }
                if let error = library.actionError {
                    ModelSettingsError(message: error)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private func variantInfo(_ item: LocalModelVariant) -> some View {
        DesktopSettingsGroup {
            SettingsField(L10n.text("Source")) {
                Link(item.repository, destination: URL(string: "https://huggingface.co")!.appending(path: item.repository)).desktopLink()
                    .accessibilityValue(item.repository)
                    .fixedSize(horizontal: false, vertical: true)
                    .disabled(workspace.isPreview)
            }
            SettingsDetail(L10n.text("Download size"), value: modelBytes(item.sizeBytes))
            SettingsDetail(L10n.text("Inputs"), value: item.inputLabel)
            if let memory = item.memoryBytes {
                SettingsDetail(L10n.text("Estimated memory"), value: modelBytes(memory))
            }
            if library.refreshError == nil, let existing = library.installations.first(where: { $0.id == item.id }) {
                VStack(alignment: .leading, spacing: 6) {
                    if existing.status == .downloaded {
                        Label(L10n.text("Downloaded"), systemImage: "checkmark.circle")
                    } else if existing.status == .downloading {
                        ModelDownloadProgress(item: existing)
                        Button(L10n.text("Cancel download")) {
                            guard let target = ModelHost(workspace) else { return }
                            Task { await library.cancel(item.id, on: workspace, target: target) }
                        }
                        .disabled(library.isUpdating || workspace.isPreview)
                        .accessibilityIdentifier("local-catalog-cancel-download")
                    } else {
                        Text(existing.status == .failed ? L10n.text("Download failed") : L10n.text("Download cancelled"))
                        if let error = existing.error { ModelSettingsError(message: error) }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var footer: some View {
        SettingsActions(alignment: .trailing) {
            Button(L10n.text("Close"), action: dismiss)
                .disabled(library.isUpdating)
            if let variant, library.refreshError == nil, !library.isLoading, needsDownload(variant) {
                Button(L10n.text("Download")) {
                    guard !submitting, canDownload(variant), let target = ModelHost(workspace) else { return }
                    submitting = true
                    Task {
                        defer { submitting = false }
                        let started = await library.download(variant, on: workspace, target: target)
                        if started, target == ModelHost(workspace) { dismiss() }
                    }
                }
                .buttonStyle(.desktopFlatProminent)
                .disabled(!canDownload(variant))
                .accessibilityIdentifier("local-model-download")
            }
        }
        .padding(12)
    }

    private func canDownload(_ variant: LocalModelVariant) -> Bool {
        !library.isUpdating && !library.isLoading && library.refreshError == nil &&
        !workspace.isPreview && ModelHost(workspace) != nil && needsDownload(variant)
    }

    private func needsDownload(_ variant: LocalModelVariant) -> Bool {
        !library.installations.contains {
            $0.id == variant.id && ($0.status == .downloaded || $0.status == .downloading)
        }
    }

    private func loadFirst(query: String) async {
        paginationTask?.cancel()
        paginationTask = nil
        let generation = UUID()
        searchGeneration = generation
        displayedQuery = query
        catalogPosition = nil
        selectedModel = nil
        selectedVariantID = nil
        models = []
        nextPage = nil
        catalogError = nil
        waiting = true
        guard let target = ModelHost(workspace) else {
            catalogError = "Could not reach the workspace host. Check the connection and reload."
            waiting = false
            return
        }
        do {
            if !query.isEmpty { try await Task.sleep(for: .milliseconds(220)) }
            let result = try await fetch(query: query, page: 1)
            guard target == ModelHost(workspace), searchGeneration == generation, query == self.query, !Task.isCancelled else { return }
            models = result.models
            nextPage = result.nextPage
        } catch {
            guard target == ModelHost(workspace), searchGeneration == generation, query == self.query, !Task.isCancelled else { return }
            catalogError = error.localizedDescription
        }
        waiting = false
    }

    private func beginLoadingMore(page: Int) {
        guard paginationTask == nil, !waiting, nextPage == page, displayedQuery == query else { return }
        paginationTask = Task { await loadMore(page: page) }
    }

    private func loadMore(page: Int) async {
        guard !waiting, nextPage == page, displayedQuery == query else { return }
        let generation = searchGeneration
        let keyword = query
        guard let target = ModelHost(workspace) else { return }
        waiting = true
        catalogError = nil
        defer {
            if searchGeneration == generation {
                paginationTask = nil
                waiting = false
            }
        }
        do {
            let result = try await fetch(query: keyword, page: page)
            guard target == ModelHost(workspace), searchGeneration == generation, keyword == query, !Task.isCancelled else { return }
            let existing = Set(models.map(\.id))
            models.append(contentsOf: result.models.filter { !existing.contains($0.id) })
            nextPage = result.nextPage.flatMap { $0 > page ? $0 : nil }
        } catch {
            guard target == ModelHost(workspace), searchGeneration == generation, keyword == query, !Task.isCancelled else { return }
            catalogError = error.localizedDescription
        }
    }

    private func fetch(query: String, page: Int) async throws -> LocalModelCatalogPage {
        if workspace.isPreview {
            return LocalModelLibraryPreview.page(query: query)
        }
        return try await workspace.authenticated().get(
            ["local-models", "catalog"],
            query: [URLQueryItem(name: "q", value: query.trimmed), URLQueryItem(name: "page", value: String(page))]
        )
    }

    private struct SearchRequest: Equatable {
        let query: String
        let retryCount: Int
        let target: ModelHost?
    }
}

#if DEBUG
#Preview("Local model catalog") {
    LocalModelCatalogModal(workspace: CanvasExamples.makeWorkspace(), library: LocalModelLibrary(), dismiss: {})
        .aidesCanvasFrame()
}
#endif
