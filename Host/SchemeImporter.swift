import Foundation
import Rime
import SwiftUI
import UniformTypeIdentifiers

private enum SchemeImportError: LocalizedError {
    case missing, invalid(String), unavailable
    var errorDescription: String? {
        switch self {
        case .missing: return L10n.text("文件夹顶层需要至少一个 .schema.yaml 方案文件。", "The folder must contain at least one .schema.yaml file at its top level.")
        case .invalid(let id):
            return L10n.text("无法部署方案「\(id)」。请检查方案文件、词典和依赖是否齐全。",
                             "Could not deploy the scheme “\(id)”. Check that its scheme file, dictionaries, and dependencies are present.")
        case .unavailable: return L10n.text("无法读取 YaH 内置的 Rime 数据。", "YaH could not read its built-in Rime data.")
        }
    }
}

private actor SchemeImporter {
    static let shared = SchemeImporter()

    private var didSetup = false

    func install(from source: URL) throws -> CommunitySchemes {
        let access = source.startAccessingSecurityScopedResource()
        defer { if access { source.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        let root = try CommunitySchemes.root()
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let revision = UUID()
        let stage = root.appendingPathComponent(revision.uuidString)
        let user = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var published = false
        defer {
            try? fm.removeItem(at: user)
            if !published { try? fm.removeItem(at: stage) }
        }
        guard let plugins = Bundle.main.builtInPlugInsURL,
              let keyboard = try fm.contentsOfDirectory(at: plugins, includingPropertiesForKeys: nil)
                .compactMap({ Bundle(url: $0) }).first(where: { $0.bundleIdentifier == "dev.d0zingcat.yah.keyboard" }),
              let bundled = keyboard.url(forResource: "RimeData", withExtension: nil)
        else { throw SchemeImportError.unavailable }
        let ids = try CommunitySchemes.schemaIDs(in: source)
        guard !ids.isEmpty else { throw SchemeImportError.missing }
        for id in ids {
            guard !id.isEmpty, id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 95 || $0 == 45 })
            else { throw SchemeImportError.invalid(id) }
        }
        try fm.copyItem(at: bundled, to: stage)
        try fm.createDirectory(at: user, withIntermediateDirectories: true)
        try copySources(from: source, to: stage)
        let schemes = try deploy(ids: ids, data: stage, user: user)
        let built = user.appendingPathComponent("build")
        for file in try fm.contentsOfDirectory(at: built, includingPropertiesForKeys: nil) {
            let output = stage.appendingPathComponent("build").appendingPathComponent(file.lastPathComponent)
            if fm.fileExists(atPath: output.path) { try fm.removeItem(at: output) }
            try fm.copyItem(at: file, to: output)
        }
        try Data().write(to: stage.appendingPathComponent(".lease"))
        let library = CommunitySchemes(revision: revision, schemes: schemes)
        try JSONEncoder().encode(library).write(to: root.appendingPathComponent("installed.json"), options: .atomic)
        published = true
        for folder in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            guard folder.lastPathComponent != revision.uuidString, UUID(uuidString: folder.lastPathComponent) != nil else { continue }
            let fd = open(folder.appendingPathComponent(".lease").path, O_RDONLY)
            if fd >= 0 {
                if flock(fd, LOCK_EX | LOCK_NB) == 0 { try? fm.removeItem(at: folder) }
                close(fd)
            }
        }
        return library
    }

    private func copySources(from source: URL, to target: URL) throws {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey]
        for file in try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles) {
            let name = file.lastPathComponent
            let values = try file.resourceValues(forKeys: keys)
            guard values.isSymbolicLink != true, name != "build", name != "sync", !name.hasSuffix(".userdb"),
                  name != "user.yaml", name != "installation.yaml" else { continue }
            let output = target.appendingPathComponent(name)
            if values.isDirectory == true {
                try fm.createDirectory(at: output, withIntermediateDirectories: true)
                try copySources(from: file, to: output)
            } else if values.isRegularFile == true && ["yaml","lua","txt","json","ocd2","gram","bin"].contains(file.pathExtension) {
                if fm.fileExists(atPath: output.path) { try fm.removeItem(at: output) }
                try fm.copyItem(at: file, to: output)
            }
        }
    }

    private func deploy(ids: [String], data: URL, user: URL) throws -> [CommunitySchemes.Scheme] {
        let api = rime_get_api()!.pointee
        return try data.path.withCString { shared in
            try user.path.withCString { writable in
                try "rime.yah.import".withCString { name in
                    var traits = RimeTraits()
                    traits.data_size = Int32(MemoryLayout<RimeTraits>.size - MemoryLayout<Int32>.size)
                    traits.shared_data_dir = shared
                    traits.user_data_dir = writable
                    traits.app_name = name
                    if !didSetup { api.setup(&traits); didSetup = true }
                    api.deployer_initialize(&traits)
                    defer { api.finalize() }
                    return try ids.map { id in
                        let path = data.appendingPathComponent(id + ".schema.yaml").path
                        guard api.deploy_schema(path) else { throw SchemeImportError.invalid(id) }
                        let compiled = user.appendingPathComponent("build/" + id + ".schema.yaml")
                        guard FileManager.default.fileExists(atPath: compiled.path) else { throw SchemeImportError.invalid(id) }
                        var config = RimeConfig()
                        guard api.schema_open(id, &config) else { throw SchemeImportError.invalid(id) }
                        defer { api.config_close(&config) }
                        var display = [CChar](repeating: 0, count: 512)
                        let title = api.config_get_string(&config, "schema/name", &display, display.count) ? String(cString: display) : id
                        let alphabet = api.config_get_string(&config, "speller/alphabet", &display, display.count) ? String(cString: display) : nil
                        return .init(id: id, name: title, alphabet: alphabet)
                    }
                }
            }
        }
    }
}

struct CommunitySchemeSettings: View {
    @State private var installed = CommunitySchemes.installed()
    @State private var picking = false
    @State private var working = false
    @State private var message = ""

    var body: some View {
        Form {
            Section { NavigationLink(L10n.text("个人词库", "Personal Dictionary")) { PersonalLexiconSettings() } }
            Section(L10n.text("已导入", "Imported")) {
                if let installed {
                    ForEach(installed.schemes, id: \.id) { scheme in
                        LabeledContent(scheme.name, value: scheme.id)
                    }
                } else { Text(L10n.text("尚未导入社区方案", "No community schemes imported yet")) }
            }
            Section {
                Button(working
                       ? L10n.text("正在部署…", "Deploying…")
                       : L10n.text("导入 Rime 方案文件夹", "Import Rime Scheme Folder")) { picking = true }
                    .disabled(working)
                if working { ProgressView() }
                if !message.isEmpty { Text(message) }
            } footer: {
                Text(L10n.text(
                    "选择包含 .schema.yaml 和所需词典的文件夹。YaH 在本机编译，成功后替换上次导入的一组方案。回到键盘，点候选栏左侧的方案名即可切换。",
                    "Choose a folder containing .schema.yaml files and the required dictionaries. YaH compiles the schemes on this device and replaces the previously imported set when it succeeds. To switch schemes, tap the scheme name on the left of the keyboard’s candidate bar."
                ))
            }
        }
        .navigationTitle(L10n.text("社区方案", "Community Schemes"))
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            switch result {
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError { message = error.localizedDescription }
            case .success(let url):
                working = true
                message = ""
                Task {
                    defer { working = false }
                    do {
                        installed = try await SchemeImporter.shared.install(from: url)
                        message = L10n.text("部署完成。", "Deployment complete.")
                    } catch { message = error.localizedDescription }
                }
            }
        }
    }
}

private struct PhraseTableDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.plainText] }
    let data: Data
    init(entries: [PersonalLexicon.Entry]) { data = Data(PersonalLexicon.serialize(entries).utf8) }
    init(configuration: ReadConfiguration) throws {
        guard let contents = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        data = contents
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

private struct PersonalLexiconSettings: View {
    @State private var entries: [PersonalLexicon.Entry] = []
    @State private var search = ""
    @State private var picking = false
    @State private var exporting = false
    @State private var editor = false
    @State private var editing: PersonalLexicon.Entry?
    @State private var phrase = ""
    @State private var code = ""
    @State private var weight = ""
    @State private var message = ""
    @State private var busy = false
    @State private var importPreview: PersonalLexicon.ImportPreview?
    @State private var previewError = ""
    @State private var applying = false
    @State private var previewStale = false

    private var presentingImportPreview: Binding<Bool> {
        Binding(
            get: { importPreview != nil },
            set: { if !$0 { importPreview = nil } }
        )
    }

    var body: some View {
        let preview = importPreview
        let matches = entries.lazy.filter { search.isEmpty || $0.phrase.localizedCaseInsensitiveContains(search) || $0.code.localizedCaseInsensitiveContains(search) }
        Form {
            Section {
                Button(L10n.text("添加词条", "Add Entry")) { open(nil) }
                Button(L10n.text("导入文本词库", "Import Dictionary Text File")) { picking = true }
                Button(L10n.text("导出文本词库", "Export Dictionary Text File")) { exporting = true }.disabled(entries.isEmpty)
                if busy { ProgressView() }
                if !message.isEmpty { Text(message) }
            } footer: {
                Text(L10n.text(
                    "支持 UTF-8 的 Rime 自定义短语和独立 .dict.yaml 词典。每行依次为词条、字母编码、可选整数权重，用制表符分隔。同一词条与编码重复导入时更新权重。",
                    "YaH accepts UTF-8 Rime custom phrases and standalone .dict.yaml dictionaries. Use tabs to separate the phrase, letter code, and optional integer weight on each line. Importing the same phrase and code again updates its weight."
                ))
            }
            Section {
                ForEach(Array(matches.prefix(100))) { item in
                    Button { open(item) } label: {
                        VStack(alignment: .leading) {
                            Text(item.phrase).foregroundStyle(.primary)
                            Text(L10n.text("\(item.code) · 权重 \(item.weight)", "\(item.code) · Weight \(item.weight)")).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .swipeActions {
                        Button(L10n.text("删除", "Delete"), role: .destructive) { run { try await PersonalLexiconStore.shared.change(removing: item) } }
                    }
                }
                if matches.dropFirst(100).first != nil { Text(L10n.text("请搜索以查看其他词条。", "Search to find more entries.")).foregroundStyle(.secondary) }
            } header: { Text(L10n.text("个人词库（\(entries.count)）", "Personal Dictionary (\(entries.count))")) }
              footer: {
                Text(L10n.text(
                    "内置全拼、小鹤双拼和自然码双拼按输入的实际编码匹配，九宫格自动映射相同字母的数字键。切回 YaH 键盘后生效。",
                    "The built-in Pinyin, Xiaohe Double Pinyin, and Ziranma Double Pinyin schemes match the letter codes you type. The 9-key layout maps those letters to their number keys. Switch back to the YaH keyboard to use your changes."
                ))
              }
        }
        .disabled(busy)
        .navigationTitle(L10n.text("个人词库", "Personal Dictionary"))
        .searchable(text: $search, prompt: Text(L10n.text("搜索词条或编码", "Search phrases or codes")))
        .task { do { entries = try await PersonalLexiconStore.shared.load() } catch { message = error.localizedDescription } }
        .sheet(isPresented: $editor) {
            NavigationStack {
                Form {
                    TextField(L10n.text("词条", "Phrase"), text: $phrase)
                    TextField(L10n.text("字母编码", "Letter Code"), text: $code).textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField(L10n.text("权重", "Weight"), text: $weight).keyboardType(.numbersAndPunctuation)
                    if !message.isEmpty { Text(message) }
                }
                .navigationTitle(editing == nil ? L10n.text("添加词条", "Add Entry") : L10n.text("编辑词条", "Edit Entry"))
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button(L10n.text("取消", "Cancel")) { editor = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(L10n.text("保存", "Save")) { saveEntry() }.disabled(busy || phrase.isEmpty || code.isEmpty)
                    }
                }
            }
        }
        .sheet(isPresented: presentingImportPreview) {
            if let preview { previewSheet(preview) }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.plainText, .tabSeparatedText, .data]) { result in
            switch result {
            case .success(let url):
                guard !busy, importPreview == nil else { return }
                busy = true
                message = ""
                Task { @MainActor in
                    defer { busy = false }
                    do {
                        previewError = ""
                        previewStale = false
                        importPreview = try await PersonalLexiconStore.shared.previewImport(from: url)
                    } catch { message = error.localizedDescription }
                }
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError { message = error.localizedDescription }
            }
        }
        .fileExporter(isPresented: $exporting, document: exporting ? PhraseTableDocument(entries: entries) : nil, contentType: .plainText, defaultFilename: "custom_phrase") { result in
            if case .failure(let error) = result, (error as NSError).code != NSUserCancelledError { message = error.localizedDescription }
        }
    }

    private func previewSheet(_ preview: PersonalLexicon.ImportPreview) -> some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent(L10n.text("文件", "File"), value: preview.fileName)
                    LabeledContent(L10n.text("新增", "Added"), value: "\(preview.addedCount)")
                    LabeledContent(L10n.text("更新权重", "Weight Updates"), value: "\(preview.updatedCount)")
                    LabeledContent(L10n.text("无变化", "Unchanged"), value: "\(preview.unchangedCount)")
                }
                if preview.isAllUnchanged {
                    Section { Text(L10n.text("词库已包含这些条目。", "Your dictionary already contains these entries.")) }
                } else if preview.exceedsLimit {
                    Section { Text(PersonalLexicon.ImportError.tooLarge.localizedDescription) }
                }
                if previewStale && preview.canImport {
                    Section { Text(L10n.text("词库已发生变化，已更新预览。请再次确认。", "Your dictionary changed, so this preview was refreshed. Please confirm again.")) }
                }
                if !preview.sampleChanges.isEmpty {
                    Section(L10n.text("变化", "Changes")) {
                        ForEach(preview.sampleChanges, id: \.entry.id) { change in
                            VStack(alignment: .leading) {
                                Text(change.entry.phrase).foregroundStyle(.primary)
                                if let old = change.oldWeight {
                                    Text(L10n.text("\(change.entry.code) · 权重 \(old) → \(change.entry.weight)", "\(change.entry.code) · Weight \(old) → \(change.entry.weight)"))
                                        .font(.caption).foregroundStyle(.secondary)
                                } else {
                                    Text(L10n.text("\(change.entry.code) · 权重 \(change.entry.weight)", "\(change.entry.code) · Weight \(change.entry.weight)"))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                if applying { Section { ProgressView() } }
                if !previewError.isEmpty { Section { Text(previewError) } }
            }
            .navigationTitle(L10n.text("导入预览", "Import Preview"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.text("取消", "Cancel")) { importPreview = nil }.disabled(applying)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.text("导入", "Import")) { confirmImport(preview) }
                        .disabled(applying || !preview.canImport)
                }
            }
        }
        .interactiveDismissDisabled(applying)
    }

    private func open(_ entry: PersonalLexicon.Entry?) {
        editing = entry
        phrase = entry?.phrase ?? ""
        code = entry?.code ?? ""
        weight = String(entry?.weight ?? 0)
        message = ""
        editor = true
    }

    private func saveEntry() {
        do {
            let typed = "\(phrase)\t\(code)\t\(weight.isEmpty ? "0" : weight)"
            let updates = try PersonalLexicon.parse(Data(typed.utf8))
            let old = editing
            run {
                let result = try await PersonalLexiconStore.shared.change(removing: old, adding: updates)
                editor = false
                return result
            }
        } catch { message = error.localizedDescription }
    }

    private func confirmImport(_ preview: PersonalLexicon.ImportPreview) {
        guard !applying, preview.canImport else { return }
        applying = true
        previewError = ""
        Task { @MainActor in
            defer { applying = false }
            do {
                switch try await PersonalLexiconStore.shared.apply(preview) {
                case .applied(let result, let added, let updated):
                    entries = result
                    importPreview = nil
                    previewStale = false
                    message = L10n.text("导入完成：新增 \(added) 条，更新 \(updated) 条。", "Import complete: \(added) added, \(updated) updated.")
                case .stale(let refreshed):
                    entries = refreshed.baseline
                    importPreview = refreshed
                    previewStale = true
                }
            } catch { previewError = error.localizedDescription }
        }
    }

    private func run(_ perform: @escaping @MainActor () async throws -> [PersonalLexicon.Entry]) {
        busy = true
        message = ""
        Task { @MainActor in
            defer { busy = false }
            do { entries = try await perform() }
            catch { message = error.localizedDescription }
        }
    }
}
