import Foundation

// Linux stand-in for the part of SwiftUI that the app uses. It evaluates the actual app and
// views into a tree, keeps their state by position as SwiftUI does, and lets a test read texts,
// type into enabled fields and press enabled buttons. It draws nothing.

// MARK: Observation and state

final class ObservableObjectPublisher {
    var receivers: [() -> Void] = []
    func send() { for receive in receivers { receive() } }
}
protocol ObservableObject: AnyObject { var objectWillChange: ObservableObjectPublisher { get } }

/// Values that outlive the view or app value declaring them.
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
        nonmutating set { link.cell.value = newValue; AppHost.current?.invalidate() }
    }
    var projectedValue: Binding<Value> { Binding(get: { wrappedValue }, set: { wrappedValue = $0 }) }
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
        if let object = storage.values[key] as? Object { link.object = object; return }
        let object = make()
        object.objectWillChange.receivers.append { MainActor.assumeIsolated { AppHost.current?.invalidate() } }
        storage.values[key] = object
        link.object = object
    }
}

@propertyWrapper struct ObservedObject<Object: ObservableObject> { var wrappedValue: Object }

@propertyWrapper @dynamicMemberLookup struct Binding<Value> {
    let get: () -> Value, set: (Value) -> Void
    init(get: @escaping () -> Value, set: @escaping (Value) -> Void) { self.get = get; self.set = set }
    var wrappedValue: Value { get { get() } nonmutating set { set(newValue) } }
    var projectedValue: Binding<Value> { self }
    subscript<Member>(dynamicMember path: WritableKeyPath<Value, Member>) -> Binding<Member> {
        Binding<Member>(get: { get()[keyPath: path] }, set: { var value = get(); value[keyPath: path] = $0; set(value) })
    }
}

// MARK: Views

@MainActor protocol View { associatedtype Body: View; @ViewBuilder var body: Body { get } }
extension Never: View { var body: Never { return fatalError() } }
@MainActor protocol Scene {}
@MainActor protocol App { associatedtype Body: Scene; init(); var body: Body { get } }
struct WindowGroup: Scene {
    let content: () -> Node
    init(@ViewBuilder content: @escaping () -> Node) { self.content = content }
}

@MainActor final class Node: View {
    enum Kind {
        case group, text(String), field(Binding<String>), toggle(Binding<Bool>), button(String, () -> Void)
        case change(value: Any, same: (Any) -> Bool, initial: Bool, run: (Any) -> Void)
    }
    let kind: Kind, children: [Node]
    var disabled = false
    init(_ kind: Kind, _ children: [Node] = []) { self.kind = kind; self.children = children }
    var body: Never { return fatalError() }
}

@resultBuilder @MainActor enum ViewBuilder {
    static func buildBlock<each Content: View>(_ content: repeat each Content) -> Node {
        var children: [Node] = []
        repeat children.append(evaluate(each content))
        return Node(.group, children)
    }
    static func buildOptional(_ content: Node?) -> Node { content ?? Node(.group) }
    static func buildEither(first: Node) -> Node { first }
    static func buildEither(second: Node) -> Node { second }
}

@MainActor func evaluate<Content: View>(_ view: Content) -> Node {
    if let node = view as? Node { return node }
    AppHost.connect(view, AppHost.current!.window)
    return evaluate(view.body)
}

extension View {
    func adding(_ kind: Node.Kind) -> Node { Node(kind, [evaluate(self)]) }
    func disabled(_ disabled: Bool) -> Node {
        let node = adding(.group)
        node.disabled = disabled
        return node
    }
    func onChange<Value: Equatable>(of value: Value, initial: Bool = false,
                                    _ action: @escaping (Value, Value) -> Void) -> Node {
        adding(.change(value: value, same: { $0 as! Value == value }, initial: initial) { action($0 as! Value, value) })
    }
    // Presentation without behavior.
    func font(_: Font) -> Node { evaluate(self) }
    func padding() -> Node { evaluate(self) }
    func padding(_: Edge, _: Double) -> Node { evaluate(self) }
    func frame(maxWidth: Double, alignment: Alignment = .center) -> Node { evaluate(self) }
    func cornerRadius(_: Double) -> Node { evaluate(self) }
    func textFieldStyle(_: RoundedBorderTextFieldStyle) -> Node { evaluate(self) }
    func toggleStyle(_: SwitchToggleStyle) -> Node { evaluate(self) }
    func autocapitalization(_: Autocapitalization) -> Node { evaluate(self) }
    func keyboardType(_: Keyboard) -> Node { evaluate(self) }
}
enum Font { case headline, footnote }
enum Edge { case top, bottom }
enum Alignment { case center, leading }
struct RoundedBorderTextFieldStyle {}
struct SwitchToggleStyle {}
enum Autocapitalization { case none }
enum Keyboard { case numberPad }

@MainActor func ScrollView(@ViewBuilder _ content: () -> Node) -> Node { content() }
@MainActor func VStack(@ViewBuilder _ content: () -> Node) -> Node { content() }
@MainActor func HStack(@ViewBuilder _ content: () -> Node) -> Node { content() }
@MainActor func Spacer() -> Node { Node(.group) }
@MainActor func Text(_ text: String) -> Node { Node(.text(text)) }
@MainActor func TextField(_ prompt: String, text: Binding<String>) -> Node { Node(.field(text)) }
@MainActor func SecureField(_ prompt: String, text: Binding<String>) -> Node { Node(.field(text)) }
@MainActor func Toggle(isOn: Binding<Bool>, @ViewBuilder _ label: () -> Node) -> Node { Node(.toggle(isOn), [label()]) }
@MainActor func Button(action: @escaping () -> Void, @ViewBuilder label: () -> Node) -> Node {
    Node(.button(AppHost.texts(label()).joined(), action))
}

// MARK: One app process with at most one window

@MainActor final class AppHost {
    static var current: AppHost?
    let window: StateStorage
    private let evaluateWindow: () -> Node
    private var tree = Node(.group)
    private var observed: [Int: Any] = [:]
    private var updating = false

    /// Opens a window. `process` outlives it, as an app outlives a window that iOS discards.
    init<Running: App>(_ type: Running.Type, process: StateStorage) {
        window = StateStorage()
        evaluateWindow = {
            let app = Running()
            AppHost.connect(app, process)
            return (app.body as! WindowGroup).content()
        }
        AppHost.current = self
        update()
    }

    static func connect(_ value: Any, _ storage: StateStorage) {
        for (index, child) in Mirror(reflecting: value).children.enumerated() {
            (child.value as? StoredProperty)?.connect("\(type(of: value)).\(index)", storage)
        }
    }

    func invalidate() {
        guard !updating, AppHost.current === self else { return }
        updating = true
        Task { @MainActor in
            updating = false
            if AppHost.current === self { update() }
        }
    }

    private func update() {
        tree = evaluateWindow()
        var actions: [() -> Void] = []
        var index = 0
        visit { node, _ in
            guard case .change(let value, let same, let initial, let run) = node.kind else { return }
            let old = observed.updateValue(value, forKey: index)
            index += 1
            if let old { if !same(old) { actions.append { run(old) } } } else if initial { actions.append { run(value) } }
        }
        for action in actions { action() }
    }

    func visit(_ body: (Node, Bool) -> Void) {
        func walk(_ node: Node, _ disabled: Bool) {
            let disabled = disabled || node.disabled
            body(node, disabled)
            for child in node.children { walk(child, disabled) }
        }
        walk(tree, false)
    }

    // MARK: What a person can see and do

    static func texts(_ node: Node) -> [String] {
        if case .text(let text) = node.kind { return [text] }
        return node.children.flatMap(texts)
    }
    var texts: [String] { Self.texts(tree) }

    /// A field is named by the text above it.
    func field(_ name: String) -> (text: Binding<String>, enabled: Bool) {
        var label = "", found: (Binding<String>, Bool)?
        visit { node, disabled in
            if case .text(let text) = node.kind { label = text }
            if case .field(let binding) = node.kind, label == name + ":" { found = (binding, !disabled) }
        }
        return found!
    }

    func button(_ name: String) -> (press: () -> Void, enabled: Bool) {
        var found: (() -> Void, Bool)?
        visit { node, disabled in
            if case .button(let title, let action) = node.kind, title == name { found = (action, !disabled) }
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
}
