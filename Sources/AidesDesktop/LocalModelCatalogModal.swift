import AidesCore
import SwiftUI

struct LocalModelCatalogModal: View {
    let workspace: Workspace
    let library: LocalModelLibrary
    let dismiss: () -> Void

    @ViewState private var query = ""
    @ViewState private var models: [LocalModelCatalogEntry] = []
    @ViewState private var nextPage: Int?
    @ViewState private var selection: LocalModelCatalogEntry?
    @ViewState private var selectedVariantID: String?
    @ViewState private var waiting = true
    @ViewState private var searchGeneration = UUID()
    @ViewState private var displayedQuery = ""
    @ViewState private var catalogError: String?
    @ViewState private var paginationTask: Task<Void, Never>?
    @ViewState private var retryCount = 0
    @FocusState private var isSearchFocused: Bool

    private var variant: LocalModelVariant? {
        selection?.variants.first { $0.id == selectedVariantID }
    }

    var body: some View {
        ModelsModalCard(preferredHeight: { _ in 625 }, dismiss: dismiss) {
            VStack(spacing: 0) {
                header
                Divider()
                if let selection {
                    variantDetail(selection)
                } else {
                    catalog
                }
                Divider()
                footer
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("local-model-catalog")
        }
        .onExitCommand(perform: dismiss)
        .onAppear { isSearchFocused = true }
        .onDisappear { paginationTask?.cancel() }
        .task(id: SearchRequest(query: query, retryCount: retryCount)) {
            await loadFirst(query: query)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(L10n.text("Download model")).desktopUIFont(.title2, weight: .semibold)
                    Text(workspace.isLocalMode ? L10n.text("Runs on this Mac") : L10n.text("Runs on the remote Mac · \(workspace.address)"))
                        .desktopUIFont(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Button(action: dismiss) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.text("Close"))
            }
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(L10n.text("Search local models"), text: $query)
                    .textFieldStyle(.plain)
                    .focused($isSearchFocused)
                    .accessibilityIdentifier("local-model-search")
                if !query.isEmpty {
                    Button {
                        query = ""
                        isSearchFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n.text("Clear search"))
                }
            }
            .padding(9)
            .background(.primary.opacity(0.055), in: .rect(cornerRadius: 8))
        }
        .padding(20)
    }

    private var catalog: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                if models.isEmpty && !waiting && catalogError == nil {
                    ContentUnavailableView(
                        L10n.text("No models match your search."),
                        systemImage: "magnifyingglass"
                    )
                }
                ForEach(models) { model in
                    Button {
                        selection = model
                        selectedVariantID = nil
                        library.clearActionError()
                    } label: {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(model.name).desktopUIFont(.body, weight: .medium)
                                Text(model.variants.contains(where: \.acceptsImages)
                                     ? L10n.text("Text and images") : L10n.text("Text"))
                                    .desktopUIFont(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").imageScale(.small).foregroundStyle(.secondary)
                        }
                        .padding(9)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("local-catalog-model-\(model.id)")
                    Divider()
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
            .padding(16)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private func variantDetail(_ model: LocalModelCatalogEntry) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Button {
                    selection = nil
                    library.clearActionError()
                } label: {
                    Label(L10n.text("Back to models"), systemImage: "chevron.left")
                }
                .buttonStyle(.borderless)
                Text(model.name).desktopUIFont(.headline)
                Picker(L10n.text("Quantization"), selection: $selectedVariantID) {
                    Text(L10n.text("Choose a version")).tag(String?.none)
                    ForEach(model.variants) { item in
                        Text(item.name).tag(Optional(item.id))
                    }
                }
                .accessibilityIdentifier("local-model-quantization")
                if let variant {
                    variantInfo(variant)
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
        VStack(alignment: .leading, spacing: 9) {
            SettingsField(L10n.text("Source")) {
                Link(item.repository, destination: URL(string: "https://huggingface.co")!.appending(path: item.repository))
                    .fixedSize(horizontal: false, vertical: true)
                    .disabled(workspace.isPreview)
            }
            SettingsDetail(L10n.text("Download size"), value: modelBytes(item.sizeBytes))
            SettingsDetail(L10n.text("Inputs"), value: item.inputLabel)
            if let memory = item.memoryBytes {
                SettingsDetail(L10n.text("Estimated memory"), value: modelBytes(memory))
            }
            if let existing = library.installations.first(where: { $0.id == item.id }) {
                if existing.status == .downloaded {
                    Label(L10n.text("Downloaded"), systemImage: "checkmark.circle")
                } else if existing.status == .downloading {
                    Label(L10n.text("Download in progress"), systemImage: "arrow.down.circle")
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.primary.opacity(0.04), in: .rect(cornerRadius: 8))
    }

    private var footer: some View {
        HStack(spacing: 9) {
            if library.isUpdating { ProgressView().controlSize(.small) }
            Spacer()
            Button(L10n.text("Close"), action: dismiss).keyboardShortcut(.cancelAction)
            if let variant {
                Button(L10n.text("Download")) {
                    Task {
                        if await library.download(variant, on: workspace) { dismiss() }
                    }
                }
                .buttonStyle(.desktopFlatProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(library.isUpdating || workspace.isPreview || library.installations.contains {
                    $0.id == variant.id && ($0.status == .downloaded || $0.status == .downloading)
                })
                .accessibilityIdentifier("local-model-download")
            }
        }
        .padding(16)
    }

    private func loadFirst(query: String) async {
        paginationTask?.cancel()
        paginationTask = nil
        let generation = UUID()
        searchGeneration = generation
        displayedQuery = query
        selection = nil
        selectedVariantID = nil
        models = []
        nextPage = nil
        catalogError = nil
        waiting = true
        do {
            if !query.isEmpty { try await Task.sleep(for: .milliseconds(220)) }
            let result = try await fetch(query: query, page: 1)
            guard searchGeneration == generation, query == self.query, !Task.isCancelled else { return }
            models = result.models
            nextPage = result.nextPage
        } catch {
            guard searchGeneration == generation, query == self.query, !Task.isCancelled else { return }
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
            guard searchGeneration == generation, keyword == query, !Task.isCancelled else { return }
            let existing = Set(models.map(\.id))
            models.append(contentsOf: result.models.filter { !existing.contains($0.id) })
            nextPage = result.nextPage.flatMap { $0 > page ? $0 : nil }
        } catch {
            guard searchGeneration == generation, keyword == query, !Task.isCancelled else { return }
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
    }
}

#if DEBUG
#Preview("Local model catalog") {
    LocalModelCatalogModal(workspace: CanvasExamples.makeWorkspace(), library: LocalModelLibrary(), dismiss: {})
        .aidesCanvasFrame()
}
#endif
