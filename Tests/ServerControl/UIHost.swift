import Foundation

// Linux stand-in for the part of SwiftUI that the app uses. It evaluates the actual app and its
// views into a tree, keeps their state by position and runs their effects, so that a test can read
// texts, type into enabled fields and press enabled buttons. It draws nothing. A branch with more
// views adds them in a file of its own: functions that return a Primitive, and Effect types.

// MARK: Observation and state

final class AnyCancellable {
    private var action: (() -> Void)?
    init(_ action: @escaping () -> Void) { self.action = action }
    func cancel() { action?(); action = nil }
    deinit { action?() }
}
final class ObservableObjectPublisher {
    private var receivers: [(id: UUID, receive: (()) -> Void)] = []
    fileprivate var window: AnyCancellable?
    func send() { for receiver in receivers { receiver.receive(()) } }
    func sink(receiveValue: @escaping (()) -> Void) -> AnyCancellable {
        let id = UUID()
        receivers.append((id, receiveValue))
        return AnyCancellable { [weak self] in self?.receivers.removeAll { $0.id == id } }
    }
}
protocol ObservableObject: AnyObject { var objectWillChange: ObservableObjectPublisher { get } }

/// Values that outlive the view or app declaring them, by its position.
final class StateStorage { var values: [String: AnyObject] = [:] }
@MainActor protocol StoredProperty { func connect(_ key: String, _ storage: StateStorage) }

@propertyWrapper @MainActor struct State<Value>: StoredProperty {
    final class Cell { var value: Value; init(_ value: Value) { self.value = value } }
    final class Link { var cell: Cell; init(_ cell: Cell) { self.cell = cell } }
    let link: Link
    init(wrappedValue: Value) { link = Link(Cell(wrappedValue)) }
    init() where Value: ExpressibleByNilLiteral { self.init(wrappedValue: nil) }
    var wrappedValue: Value {
        get { link.cell.value }
        nonmutating set { link.cell.value = newValue; AppWindow.current?.invalidate() }
    }
    var projectedValue: Binding<Value> { Binding(get: { wrappedValue }, set: { wrappedValue = $0 }, made: wrappedValue) }
    func connect(_ key: String, _ storage: StateStorage) {
        if let cell = storage.values[key] as? Cell { link.cell = cell } else { storage.values[key] = link.cell }
    }
}

@propertyWrapper @MainActor struct StateObject<Object: ObservableObject>: StoredProperty {
    final class Link { var object: Object? }
    let link = Link(), make: () -> Object
    init(wrappedValue: @autoclosure @escaping () -> Object) { make = wrappedValue }
    var wrappedValue: Object { link.object! }
    func connect(_ key: String, _ storage: StateStorage) {
        link.object = storage.values[key] as? Object ?? make()
        storage.values[key] = link.object
        AppWindow.observe(link.object!)
    }
}

@propertyWrapper @MainActor struct ObservedObject<Object: ObservableObject>: StoredProperty {
    var wrappedValue: Object
    func connect(_ key: String, _ storage: StateStorage) { AppWindow.observe(wrappedValue) }
}

@propertyWrapper @dynamicMemberLookup struct Binding<Value> {
    let get: () -> Value, set: (Value) -> Void
    /// While the views are updated, a Binding of a State reads the value that it was made with.
    private let made: Value?
    init(get: @escaping () -> Value, set: @escaping (Value) -> Void, made: Value? = nil) {
        self.get = get
        self.set = set
        self.made = made
    }
    var wrappedValue: Value {
        get { AppWindow.isUpdating ? made ?? get() : get() }
        nonmutating set { set(newValue) }
    }
    var projectedValue: Binding<Value> { self }
    subscript<Member>(dynamicMember path: WritableKeyPath<Value, Member>) -> Binding<Member> {
        Binding<Member>(get: { get()[keyPath: path] }, set: { var value = get(); value[keyPath: path] = $0; set(value) },
                        made: made?[keyPath: path])
    }
}

// MARK: Views and their evaluation

@MainActor protocol View { associatedtype Body: View; @ViewBuilder var body: Body { get } }
extension Never: View { var body: Never { return fatalError() } }

/// A view that the host evaluates at a given position.
@MainActor struct Primitive: View {
    let node: (String) -> Node
    init(_ node: @escaping (String) -> Node) { self.node = node }
    /// What a person sees or uses, around the views inside it.
    init(_ element: Any?, around content: [any View] = []) {
        node = { path in
            Node(path: path, element: element, children: content.enumerated().map { evaluate($1, "\(path).\($0)") })
        }
    }
    var body: Never { return fatalError() }
}

/// A hidden node keeps its state and effects, like the content of a tab that is not selected.
struct Node {
    let path: String, element: Any?
    var children: [Node], disabled = false, hidden = false
    @MainActor var texts: [String] {
        hidden ? [] : [(element as? TextElement)?.text].compactMap { $0 } + children.flatMap(\.texts)
    }
}
struct TextElement { let text: String }
struct FieldElement { let text: Binding<String> }
struct ToggleElement { let isOn: Binding<Bool> }
struct ButtonElement { let action: () -> Void }

/// Acts when its view appears, is evaluated again or disappears.
@MainActor protocol Effect { func run(after previous: (any Effect)?); func end() }
extension Effect { func end() {} }

struct Change<Value: Equatable>: Effect {
    let value: Value, initial: Bool, action: (Value, Value) -> Void
    func run(after previous: (any Effect)?) {
        if let old = (previous as? Self)?.value { if old != value { action(old, value) } }
        else if initial { action(value, value) }
    }
}

@MainActor func evaluate(_ view: some View, _ path: String) -> Node {
    if let primitive = view as? Primitive { return primitive.node(path) }
    AppWindow.connect(view, path, AppWindow.current!.storage)
    return evaluate(view.body, path + "/")
}

@resultBuilder @MainActor enum ViewBuilder {
    static func buildBlock<each Content: View>(_ content: repeat each Content) -> Primitive {
        var views: [any View] = []
        repeat views.append(each content)
        return Primitive(nil, around: views)
    }
    static func buildOptional(_ content: Primitive?) -> Primitive { content ?? Primitive(nil) }
    static func buildEither(first: Primitive) -> Primitive { Primitive { first.node($0 + "a") } }
    static func buildEither(second: Primitive) -> Primitive { Primitive { second.node($0 + "b") } }
}

// MARK: Controls and modifiers

@MainActor func ScrollView(@ViewBuilder _ content: @escaping () -> Primitive) -> Primitive { Primitive { content().node($0) } }
@MainActor func VStack(@ViewBuilder _ content: @escaping () -> Primitive) -> Primitive { Primitive { content().node($0) } }
@MainActor func HStack(@ViewBuilder _ content: @escaping () -> Primitive) -> Primitive { Primitive { content().node($0) } }
@MainActor func Spacer() -> Primitive { Primitive(nil) }
@MainActor func Text(_ text: String) -> Primitive { Primitive(TextElement(text: text)) }
@MainActor func TextField(_ prompt: String, text: Binding<String>) -> Primitive { Primitive(FieldElement(text: text)) }
@MainActor func SecureField(_ prompt: String, text: Binding<String>) -> Primitive { Primitive(FieldElement(text: text)) }
@MainActor func Toggle(isOn: Binding<Bool>, @ViewBuilder _ label: () -> Primitive) -> Primitive {
    Primitive(ToggleElement(isOn: isOn), around: [label()])
}
@MainActor func Button(action: @escaping () -> Void, @ViewBuilder label: () -> Primitive) -> Primitive {
    Primitive(ButtonElement(action: action), around: [label()])
}

extension View {
    func disabled(_ disabled: Bool) -> Primitive {
        Primitive { path in
            var node = evaluate(self, path)
            node.disabled = node.disabled || disabled
            return node
        }
    }
    func onChange<Value: Equatable>(of value: Value, initial: Bool = false,
                                    _ action: @escaping (Value, Value) -> Void) -> Primitive {
        Primitive(Change(value: value, initial: initial, action: action), around: [self])
    }
    // Appearance only.
    func font(_: Font) -> Self { self }
    func padding() -> Self { self }
    func padding(_: Edge, _: Double) -> Self { self }
    func frame(maxWidth: Double, alignment: Alignment = .center) -> Self { self }
    func cornerRadius(_: Double) -> Self { self }
    func textFieldStyle(_: RoundedBorderTextFieldStyle) -> Self { self }
    func toggleStyle(_: SwitchToggleStyle) -> Self { self }
    func autocapitalization(_: Autocapitalization) -> Self { self }
    func keyboardType(_: Keyboard) -> Self { self }
}
enum Font { case headline, footnote }
enum Edge { case top, bottom }
enum Alignment { case center, leading }
struct RoundedBorderTextFieldStyle {}
struct SwitchToggleStyle {}
enum Autocapitalization { case none }
enum Keyboard { case numberPad }

// MARK: A process with at most one window

@MainActor protocol Scene {}
@MainActor protocol App { associatedtype Body: Scene; init(); var body: Body { get } }
struct WindowGroup: Scene {
    let content: () -> Primitive
    init(@ViewBuilder content: @escaping () -> Primitive) { self.content = content }
}

/// A running app. It outlives its window, which iOS can discard and open again.
@MainActor final class AppProcess {
    let app: any App
    let storage = StateStorage()
    init(_ app: any App) { self.app = app }
}

@MainActor final class AppWindow {
    static var current: AppWindow?
    nonisolated(unsafe) private(set) static var isUpdating = false
    let process: AppProcess
    let storage = StateStorage()
    private(set) var tree = Node(path: "", element: nil, children: [])
    private var effects: [String: any Effect] = [:]
    private var updating = false

    init(_ process: AppProcess) {
        self.process = process
        AppWindow.current = self
        update()
    }

    static func connect(_ value: Any, _ path: String, _ storage: StateStorage) {
        for (index, property) in Mirror(reflecting: value).children.enumerated() {
            (property.value as? StoredProperty)?.connect("\(path)#\(index)", storage)
        }
    }

    static func observe(_ object: some ObservableObject) {
        let publisher = object.objectWillChange
        guard publisher.window == nil else { return }
        publisher.window = publisher.sink { MainActor.assumeIsolated { AppWindow.current?.invalidate() } }
    }

    func invalidate() {
        guard !updating else { return }
        updating = true
        Task { @MainActor in
            updating = false
            if AppWindow.current === self { update() }
        }
    }

    static func whileUpdating<Value>(_ body: () -> Value) -> Value {
        isUpdating = true
        defer { isUpdating = false }
        return body()
    }

    private func update() {
        AppWindow.connect(process.app, "app", process.storage)
        tree = AppWindow.whileUpdating { (process.app.body as! WindowGroup).content().node("") }
        var found: [(String, any Effect)] = []
        visit(hidden: true) { node, _ in
            if let effect = node.element as? any Effect { found.append((node.path, effect)) }
        }
        let previous = effects
        effects = Dictionary(uniqueKeysWithValues: found)
        for (path, effect) in previous where effects[path] == nil { effect.end() }
        for (path, effect) in found { effect.run(after: previous[path]) }
    }

    func visit(hidden: Bool = false, _ body: (Node, _ enabled: Bool) -> Void) {
        func walk(_ node: Node, _ enabled: Bool) {
            guard hidden || !node.hidden else { return }
            let enabled = enabled && !node.disabled
            body(node, enabled)
            for child in node.children { walk(child, enabled) }
        }
        walk(tree, true)
    }

    // MARK: What a person sees and does

    var texts: [String] { tree.texts }

    /// A field is named by the text before it.
    func field(_ name: String) -> (text: Binding<String>, enabled: Bool) {
        var label = "", found: (Binding<String>, Bool)?
        visit { node, enabled in
            if let text = node.element as? TextElement { label = text.text }
            if let field = node.element as? FieldElement, label == name + ":" { found = (field.text, enabled) }
        }
        return found!
    }

    func button(_ name: String) -> (press: () -> Void, enabled: Bool) {
        var found: (() -> Void, Bool)?
        visit { node, enabled in
            if let button = node.element as? ButtonElement, node.texts == [name] { found = (button.action, enabled) }
        }
        return found!
    }

    /// One keystroke at a time; a disabled field ignores them.
    func replace(_ name: String, with text: String) async {
        while field(name).enabled, !field(name).text.wrappedValue.isEmpty {
            field(name).text.wrappedValue.removeLast()
            await settle()
        }
        for character in text where field(name).enabled {
            field(name).text.wrappedValue.append(character)
            await settle()
        }
    }

    func press(_ name: String) async {
        precondition(button(name).enabled, "\(name) is disabled")
        button(name).press()
        await settle()
    }

    func settle(_ milliseconds: Int = 10) async { try? await Task.sleep(for: .milliseconds(milliseconds)) }

    /// Waits for what must happen. What must not happen is checked after settling.
    func expect(_ outcome: String, _ condition: () -> Bool) async {
        for _ in 0..<500 where !condition() { await settle() }
        precondition(condition(), "Missing: \(outcome). The window shows \(texts)")
    }
}
