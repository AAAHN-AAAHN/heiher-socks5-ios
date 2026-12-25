import Foundation

// What the Statistics and Background tabs take from Apple's frameworks beyond UIHost.swift and
// SettingsUIHost.swift. The audio and location doubles of the Background tests supply the rest.

struct IdentifierElement { let name: String }

@MainActor func Section(@ViewBuilder _ content: () -> Primitive, @ViewBuilder header: () -> Primitive) -> Primitive {
    Primitive(nil, around: [header(), content()])
}
@MainActor func Grid(alignment: Alignment, horizontalSpacing: Double, verticalSpacing: Double,
                     @ViewBuilder _ content: () -> Primitive) -> Primitive { content() }
@MainActor func GridRow(@ViewBuilder _ content: () -> Primitive) -> Primitive { content() }
@MainActor func ForEach<Item: Identifiable>(_ items: [Item], @ViewBuilder _ content: (Item) -> Primitive) -> Primitive {
    Primitive(nil, around: items.map(content))
}
@MainActor func VStack(alignment: Alignment, @ViewBuilder _ content: @escaping () -> Primitive) -> Primitive { VStack(content) }
@MainActor func LabeledContent(_ title: String, @ViewBuilder _ content: () -> Primitive) -> Primitive {
    Primitive(nil, around: [Text(title), content()])
}
@MainActor func LabeledContent(_ title: String, value: String) -> Primitive { LabeledContent(title) { Text(value) } }
@MainActor func Toggle(_ title: String, isOn: Binding<Bool>) -> Primitive { Toggle(isOn: isOn) { Text(title) } }
@MainActor func TextField(_ title: String, text: Binding<String>, prompt: Primitive?, axis: Axis = .horizontal) -> Primitive {
    // UIHost names a field by the text before it.
    Primitive(nil, around: [Text(title + ":"), TextField(title, text: text)])
}
@MainActor func Text(_ date: Date, format: TimeFormat) -> Primitive { Text(format.parts.joined(separator: ":")) }
@MainActor func ToolbarItem(placement: ToolbarPlacement, @ViewBuilder _ content: () -> Primitive) -> Primitive { content() }

struct Color: View {
    var body: Primitive { Primitive(nil) }
    init(white: Double) {}
    static let primary = Color(white: 0), secondary = primary, black = primary, white = primary
}
enum Axis { case horizontal, vertical }
enum ToolbarPlacement { case topBarTrailing }
struct TimeFormat {
    var parts: [String] = []
    static let dateTime = TimeFormat()
    func hour() -> Self { .init(parts: parts + ["hour"]) }
    func minute() -> Self { .init(parts: parts + ["minute"]) }
    func second() -> Self { .init(parts: parts + ["second"]) }
}
struct EdgeInsets { init(top: Double, leading: Double, bottom: Double, trailing: Double) {} }
extension Font {
    enum Weight { case regular, bold }
    static var body: Font { .headline }
    static var callout: Font { .headline }
    static var caption: Font { .footnote }
    func weight(_: Weight) -> Font { self }
}
extension Edge {
    static var vertical: Edge { .top }
    static var horizontal: Edge { .top }
    static var trailing: Edge { .top }
}
extension Alignment { static var trailing: Alignment { .leading } }
enum TextAlignment { case trailing }
enum InputCapitalization { case never }
enum ChildBehavior { case ignore }

@propertyWrapper struct ScaledMetric {
    var wrappedValue: CGFloat
    init(wrappedValue: CGFloat, relativeTo: Font) { self.wrappedValue = wrappedValue }
}
@propertyWrapper @MainActor struct FocusState<Value: Hashable>: StoredProperty {
    private let state: State<Value>
    init() where Value: ExpressibleByNilLiteral { state = State(wrappedValue: nil) }
    var wrappedValue: Value { get { state.wrappedValue } nonmutating set { state.wrappedValue = newValue } }
    var projectedValue: Self { self }
    func connect(_ key: String, _ storage: StateStorage) { state.connect(key, storage) }
}

@MainActor protocol ViewModifier {
    associatedtype Body: View
    typealias Content = Primitive
    @ViewBuilder func body(content: Content) -> Body
}

/// Something that lives as long as its view: a subscription or a task.
@MainActor final class Lifetime<Value>: Effect {
    var action: (Value) -> Void
    private let begin: (Lifetime) -> AnyCancellable
    private var running: AnyCancellable?
    private var kept: Lifetime?
    init(_ action: @escaping (Value) -> Void, begin: @escaping (Lifetime) -> AnyCancellable) {
        self.action = action
        self.begin = begin
    }
    func run(after previous: (any Effect)?) {
        guard let previous = previous as? Lifetime else { running = begin(self); return }
        // The first one keeps running and acts like the latest.
        kept = previous.kept ?? previous
        kept!.action = action
    }
    func end() { kept?.end(); running = nil }
}

/// Emits the notifications with one name.
struct NotificationPublisher {
    let center: NotificationCenter, name: Notification.Name
    func receive(on: RunLoop) -> Self { self }
}
extension NotificationCenter {
    func publisher(for name: Notification.Name) -> NotificationPublisher { .init(center: self, name: name) }
}
extension UIApplication { nonisolated static let didBecomeActiveNotification = Notification.Name("DidBecomeActive") }

extension View {
    func modifier<Modifier: ViewModifier>(_ modifier: Modifier) -> Modifier.Body {
        modifier.body(content: Primitive(nil, around: [self]))
    }
    func onReceive(_ publisher: ObservableObjectPublisher, perform action: @escaping (()) -> Void) -> Primitive {
        Primitive(Lifetime(action) { lifetime in
            publisher.sink { [weak lifetime] in MainActor.assumeIsolated { lifetime?.action(()) } }
        }, around: [self])
    }
    func onReceive(_ publisher: NotificationPublisher, perform action: @escaping (Notification) -> Void) -> Primitive {
        Primitive(Lifetime(action) { lifetime in
            let token = publisher.center.addObserver(forName: publisher.name, object: nil, queue: nil) { [weak lifetime] in
                nonisolated(unsafe) let notification = $0
                Task { @MainActor in lifetime?.action(notification) }
            }
            return AnyCancellable { publisher.center.removeObserver(token) }
        }, around: [self])
    }
    func task(_ action: @escaping @MainActor () async -> Void) -> Primitive {
        Primitive(Lifetime<Void>({ _ in }) { _ in
            let task = Task { @MainActor in await action() }
            AppWindow.tasks += 1
            return AnyCancellable { task.cancel(); AppWindow.tasks -= 1 }
        }, around: [self])
    }
    func toolbar(@ViewBuilder _ content: () -> Primitive) -> Primitive { Primitive(nil, around: [content(), self]) }
    func accessibilityIdentifier(_ name: String) -> Primitive { Primitive(IdentifierElement(name: name), around: [self]) }
    // Appearance only.
    func accessibilityElement(children: ChildBehavior) -> Self { self }
    func accessibilityHidden(_: Bool) -> Self { self }
    func accessibilityLabel(_: String) -> Self { self }
    func accessibilityValue(_: String) -> Self { self }
    func autocorrectionDisabled() -> Self { self }
    func background(_: Color) -> Self { self }
    func fixedSize(horizontal: Bool, vertical: Bool) -> Self { self }
    func focused<Value: Hashable>(_: FocusState<Value?>, equals: Value) -> Self { self }
    func fontWeight(_: Font.Weight) -> Self { self }
    func foregroundStyle(_: Color) -> Self { self }
    func frame(height: Double) -> Self { self }
    func frame(width: Double, alignment: Alignment = .center) -> Self { self }
    func gridCellUnsizedAxes(_: Axis) -> Self { self }
    func lineLimit(_: Int) -> Self { self }
    func listRowBackground(_: Color) -> Self { self }
    func listRowInsets(_: EdgeInsets) -> Self { self }
    func minimumScaleFactor(_: Double) -> Self { self }
    func monospacedDigit() -> Self { self }
    func multilineTextAlignment(_: TextAlignment) -> Self { self }
    func overlay(alignment: Alignment, @ViewBuilder _ content: () -> Primitive) -> Self { self }
    func textCase(_: Never?) -> Self { self }
    func textInputAutocapitalization(_: InputCapitalization) -> Self { self }
}

extension AppWindow {
    /// The tasks of the views that are on screen.
    static var tasks = 0

    /// The switch with this title, if a person could use it now.
    func toggle(_ name: String) -> Binding<Bool>? {
        var found: Binding<Bool>?
        visit { node, enabled in
            if let toggle = node.element as? ToggleElement, node.texts == [name], enabled { found = toggle.isOn }
        }
        return found
    }

    /// The visible texts of every element with an accessibility identifier.
    var values: [String: String] {
        var found: [String: String] = [:]
        visit { node, _ in
            if let element = node.element as? IdentifierElement { found[element.name] = node.texts.joined(separator: " ") }
        }
        return found
    }
}
