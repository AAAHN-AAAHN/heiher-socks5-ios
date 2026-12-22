import Foundation

// What the root with saved settings and the Settings screen take from Apple's frameworks beyond
// UIHost.swift: tabs, forms, an alert, the document picker, coordinated reading and the scene phase.

struct TagElement { let value: AnyHashable }
struct TabItemElement { let label: Primitive }
/// Covers what it is attached to. As in iOS, each of its buttons also closes it.
struct AlertElement {}
/// A file dialog is in the tree only while it is open.
struct ImporterElement { let isPresented: Binding<Bool>, finish: (Result<URL, any Error>) -> Void }
struct ExporterElement { let isPresented: Binding<Bool>, data: Data, finish: (Result<URL, any Error>) -> Void }

/// Work that starts again for another value. That value, or the end of the view, cancels it.
@MainActor final class ValueTask<Value: Equatable>: Effect {
    private let value: Value, action: @MainActor () async -> Void
    private var task: Task<Void, Never>?
    init(_ value: Value, _ action: @escaping @MainActor () async -> Void) { self.value = value; self.action = action }
    func run(after previous: (any Effect)?) {
        if let previous = previous as? ValueTask, previous.value == value { task = previous.task; return }
        previous?.end()
        task = Task { [action] in await action() }
    }
    func end() { task?.cancel() }
}

/// The tab bar is a row of buttons. All tabs keep their state and effects; one is visible.
@MainActor func TabView<Value: Hashable>(selection: Binding<Value>,
                                         @ViewBuilder _ content: @escaping () -> Primitive) -> Primitive {
    Primitive { path in
        var node = content().node(path)
        var bar: [any View] = []
        for index in node.children.indices {
            let tag = (node.children[index].element as! TagElement).value.base as! Value
            let item = node.children[index].children[0].element as! TabItemElement
            node.children[index].hidden = tag != selection.wrappedValue
            bar.append(Button(action: { selection.wrappedValue = tag }) { item.label })
        }
        node.children.append(evaluate(Primitive(nil, around: bar), path + ".bar"))
        return node
    }
}
@MainActor func NavigationStack(@ViewBuilder _ content: @escaping () -> Primitive) -> Primitive { VStack(content) }
@MainActor func Form(@ViewBuilder _ content: @escaping () -> Primitive) -> Primitive { VStack(content) }
@MainActor func Section(@ViewBuilder _ content: () -> Primitive) -> Primitive { content() }
@MainActor func Section(_ title: String, @ViewBuilder _ content: () -> Primitive) -> Primitive {
    Primitive(nil, around: [Text(title), content()])
}
@MainActor func Section(@ViewBuilder _ content: () -> Primitive, @ViewBuilder header: () -> Primitive,
                        @ViewBuilder footer: () -> Primitive) -> Primitive {
    Primitive(nil, around: [header(), content(), footer()])
}
@MainActor func Label(_ title: String, systemImage: String) -> Primitive { Text(title) }
@MainActor func Button(_ title: String, action: @escaping () -> Void) -> Primitive {
    Button(action: action) { Text(title) }
}

extension View {
    func tabItem(@ViewBuilder _ label: () -> Primitive) -> Primitive {
        Primitive(TabItemElement(label: label()), around: [self])
    }
    func tag(_ value: some Hashable) -> Primitive { Primitive(TagElement(value: value), around: [self]) }
    func navigationTitle(_: String) -> Self { self }
    func task<Value: Equatable>(id value: Value, _ action: @escaping @MainActor () async -> Void) -> Primitive {
        Primitive(ValueTask(value, action), around: [self])
    }
    func alert(_ title: String, isPresented: Binding<Bool>, @ViewBuilder actions: () -> Primitive,
               @ViewBuilder message: () -> Primitive) -> Primitive {
        guard isPresented.wrappedValue else { return Primitive(nil, around: [self]) }
        func closing(_ node: Node) -> Node {
            var element = node.element
            if let button = element as? ButtonElement {
                element = ButtonElement { button.action(); isPresented.wrappedValue = false }
            }
            return Node(path: node.path, element: element, children: node.children.map(closing))
        }
        let buttons = actions()
        return Primitive(AlertElement(), around: [disabled(true), Text(title), message(), Primitive { closing(buttons.node($0)) }])
    }
    func fileImporter(isPresented: Binding<Bool>, allowedContentTypes: [UTType],
                      onCompletion: @escaping (Result<URL, any Error>) -> Void) -> Primitive {
        let importer = ImporterElement(isPresented: isPresented, finish: onCompletion)
        return Primitive(isPresented.wrappedValue ? importer : nil, around: [self])
    }
    func fileExporter(isPresented: Binding<Bool>, document: some FileDocument, contentType: UTType,
                      defaultFilename: String, onCompletion: @escaping (Result<URL, any Error>) -> Void) -> Primitive {
        let file = try? document.fileWrapper(configuration: WriteConfiguration())
        let exporter = ExporterElement(isPresented: isPresented, data: file!.contents, finish: onCompletion)
        return Primitive(isPresented.wrappedValue ? exporter : nil, around: [self])
    }
}

struct UTType { static let json = UTType() }
struct FileWrapper {
    let contents: Data
    init(regularFileWithContents contents: Data) { self.contents = contents }
    var regularFileContents: Data? { contents }
}
struct ReadConfiguration { let file: FileWrapper }
struct WriteConfiguration {}
protocol FileDocument {
    init(configuration: ReadConfiguration) throws
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper
}

enum ScenePhase { case background, inactive, active }
struct EnvironmentValues { var scenePhase = ScenePhase.inactive }
@propertyWrapper @MainActor struct Environment<Value>: StoredProperty {
    let path: KeyPath<EnvironmentValues, Value>
    init(_ path: KeyPath<EnvironmentValues, Value>) { self.path = path }
    var wrappedValue: Value { AppWindow.environment[keyPath: path] }
    func connect(_ key: String, _ storage: StateStorage) {}
}

extension AppWindow {
    static var environment = EnvironmentValues()

    func enter(_ phase: ScenePhase) async {
        AppWindow.environment.scenePhase = phase
        invalidate()
        await settle()
    }

    /// The user leaves the open document picker with a file or an error.
    func pick(_ result: Result<URL, any Error>) async {
        var picker: ImporterElement?
        visit { node, _ in if let importer = node.element as? ImporterElement { picker = importer } }
        picker!.isPresented.wrappedValue = false
        picker!.finish(result)
        await settle()
    }

    /// Whether a file dialog is open, which iOS sets to false when the user leaves it.
    var openDialog: Binding<Bool>? {
        var found: Binding<Bool>?
        visit { node, _ in
            found = (node.element as? ImporterElement)?.isPresented ?? (node.element as? ExporterElement)?.isPresented ?? found
        }
        return found
    }

    /// The text of the open alert.
    var alert: String? {
        var text: String?
        visit { node, _ in if node.element is AlertElement { text = node.texts.dropLast().last } }
        return text
    }

    /// The document the exporter offers, and its completion as it was when it was presented.
    var exporter: ExporterElement? {
        var found: ExporterElement?
        visit { node, _ in if let exporter = node.element as? ExporterElement { found = exporter } }
        return found
    }
}
