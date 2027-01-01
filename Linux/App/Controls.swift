import Adwaita
import ConversionCore
import Observation

// GTK doesn't redraw from state as SwiftUI does. Every view here is built once, and `following`
// updates only the widget whose values changed.

protocol Following: GObjectRef {}
extension GObjectRef: Following {}

extension Following {
    /// Runs `update` now and after anything it read from an observable model changes, until this
    /// object goes away. `update` gets the object as its argument: capturing it would keep it alive.
    @discardableResult
    func following(_ update: @escaping @MainActor (Self) -> Void) -> Self {
        let follower = Follower { [weak self] in if let self { update(self) } }
        // The object owns it. The model's observation list only points to it: that list keeps what
        // it gets until the next change, which for a video no longer shown never comes.
        Follower.List.of(self).followers.append(follower)
        follower.run()
        return self
    }
}

@MainActor
private final class Follower {
    private let update: @MainActor () -> Void

    init(_ update: @escaping @MainActor () -> Void) { self.update = update }

    func run() {
        withObservationTracking(update) { [weak self] in
            Task { @MainActor in self?.run() }
        }
    }

    /// Everything one object follows, released with it.
    @MainActor
    final class List {
        var followers: [Follower] = []

        static func of(_ object: GObjectRef) -> List {
            let key = "trimcode-followers"
            if let found = g_object_get_data(object.gobjectPointer, key) { return Unmanaged<List>.fromOpaque(found).takeUnretainedValue() }
            let list = List()
            g_object_set_data_full(object.gobjectPointer, key, Unmanaged.passRetained(list).toOpaque()) { Unmanaged<List>.fromOpaque($0!).release() }
            return list
        }
    }
}

/// Tells a control's own change signal apart from one caused by showing the model's value;
/// without it the two would update each other in a loop.
@MainActor
final class Echo {
    private(set) var isShowing = false

    func show(_ body: () -> Void) {
        isShowing = true
        body()
        isShowing = false
    }
}

/// One choice in a menu row.
struct Option<Value: Equatable> {
    var value: Value
    var label: String

    init(_ value: Value, _ label: String) {
        (self.value, self.label) = (value, label)
    }
}

/// The rows every settings panel is made of. `get` reads the model; `set` runs only for a change
/// the person made.
@MainActor
enum Row {
    static func choice<Value: Equatable>(_ title: String, help: String? = nil, options: @escaping @MainActor () -> [Option<Value>],
                                         get: @escaping @MainActor () -> Value, set: @escaping @MainActor (Value) -> Void) -> ComboRow {
        let row = ComboRow(title: title), echo = Echo(), labels = StringList()
        var shown: [Option<Value>] = []
        row.useMarkup = false
        row.subtitle = help
        row.setModel(labels)
        row.following { row in
            let options = options(), value = get()
            echo.show {
                if options.map(\.label) != shown.map(\.label) { labels.replaceAll(options.map(\.label)) }
                shown = options
                row.selected = options.firstIndex { $0.value == value } ?? Int(GTK_INVALID_LIST_POSITION)
            }
        }
        row.onNotify(.selected) { [weak row] in
            guard !echo.isShowing, let index = row?.selectedIndex, shown.indices.contains(index) else { return }
            let value = shown[index].value
            if value != get() { set(value) }
        }
        return row
    }

    static func toggle(_ title: String, help: String? = nil, get: @escaping @MainActor () -> Bool,
                       set: @escaping @MainActor (Bool) -> Void) -> SwitchRow {
        let row = SwitchRow(title: title), echo = Echo()
        row.useMarkup = false
        row.subtitle = help
        row.following { row in
            let value = get()
            echo.show { row.active = value }
        }
        row.onActiveChanged { value in
            if !echo.isShowing, value != get() { set(value) }
        }
        return row
    }

    /// A whole or decimal number. Typing counts after Enter or when focus leaves.
    static func number(_ title: String, step: Double = 1, digits: Int = 0, caption: @escaping @MainActor () -> String? = { nil },
                       range: @escaping @MainActor () -> ClosedRange<Double>,
                       get: @escaping @MainActor () -> Double, set: @escaping @MainActor (Double) -> Void) -> SpinRow {
        let row = SpinRow(title: title, min: 0, max: 1, step: step), echo = Echo()
        row.useMarkup = false
        row.digits = digits
        row.numeric = true
        row.following { row in
            let range = range(), value = get(), caption = caption()
            echo.show {
                row.setRange(range.lowerBound, max: max(range.lowerBound, range.upperBound))
                if row.value != value { row.value = value }
                row.subtitle = caption
            }
        }
        row.onNotify(.value) { [weak row] in
            guard !echo.isShowing, let value = row?.value, value != get() else { return }
            set(value)
        }
        return row
    }

    /// A slider under its name, with what the value means beside the name.
    static func slider(_ title: String, range: ClosedRange<Double>, step: Double, describe: @escaping @MainActor (Double) -> String,
                       get: @escaping @MainActor () -> Double, set: @escaping @MainActor (Double) -> Void) -> ListBoxRow {
        let scale = Scale(min: range.lowerBound, max: range.upperBound, step: step), echo = Echo()
        scale.drawValue = false
        scale.hexpand = true
        scale.setAccessibleLabel(title)
        scale.following { scale in
            let value = get()
            echo.show { scale.value = value }
            scale.setAccessibleDescription(describe(value))
        }
        scale.onValueChanged { [weak scale] in
            guard !echo.isShowing, let scale else { return }
            let value = (scale.value / step).rounded() * step
            if value != get() { set(value) }
        }
        let caption = Label("").cssClass(.dimLabel).cssClass(.numeric).following { $0.text = describe(get()) }
        let header = Box(orientation: GTK_ORIENTATION_HORIZONTAL, spacing: 12)
        header.append(Label(title).hexpand().halign(.start))
        header.append(caption)
        let box = Box(spacing: 2)
        box.append(header)
        box.append(scale)
        return custom(box)
    }

    /// Free text, applied while typing. Typing has the field's own undo.
    static func text(_ title: String, get: @escaping @MainActor () -> String, set: @escaping @MainActor (String) -> Void) -> EntryRow {
        let row = EntryRow(title: title), echo = Echo()
        row.useMarkup = false
        row.following { row in
            let value = get()
            if row.text != value { echo.show { row.text = value } }
        }
        row.onChanged { [weak row] in
            guard !echo.isShowing, let text = row?.text, text != get() else { return }
            set(text)
        }
        return row
    }

    /// A time such as 1:02.500, applied with Enter or its button. Up and Down step it.
    static func time(_ title: String, step: @escaping @MainActor () -> TimeStep, get: @escaping @MainActor () -> MediaTime?,
                     set: @escaping @MainActor (MediaTime) -> Void) -> EntryRow {
        let row = EntryRow(title: title)
        row.useMarkup = false
        row.showApplyButton = true
        row.onApply(editing(row, \.text, step: step, get: get, set: set))
        return row
    }

    /// The same as a small field, for the bars under the preview. It also applies when focus leaves.
    static func timeField(_ name: String, step: @escaping @MainActor () -> TimeStep, get: @escaping @MainActor () -> MediaTime?,
                          set: @escaping @MainActor (MediaTime) -> Void) -> Entry {
        let entry = Entry()
        entry.setAccessibleLabel(name)
        gtk_editable_set_width_chars(entry.opaquePointer, 11)
        gtk_editable_set_max_width_chars(entry.opaquePointer, 11)
        let apply = editing(entry, \.text, step: step, get: get, set: set)
        entry.onActivate(apply)
        let focus = EventControllerFocus()
        focus.onLeave(apply)
        entry.addController(focus)
        return entry
    }

    /// Shows a time in a text field and steps it with Up and Down. Returns what applies typed text.
    private static func editing<Field: Widget>(_ field: Field, _ text: ReferenceWritableKeyPath<Field, String>, step: @escaping @MainActor () -> TimeStep,
                                               get: @escaping @MainActor () -> MediaTime?, set: @escaping @MainActor (MediaTime) -> Void) -> @MainActor () -> Void {
        var input = TimeInput()
        field.cssClass(.numeric)
        field.following { field in
            input.display(get())
            field.tooltipText = "Type a time such as 1:02.500, or use Up and Down to step by \(step().description)"
            if field[keyPath: text] != input.text { field[keyPath: text] = input.text }
        }
        let keys = EventControllerKey()
        keys.propagationPhase = .capture
        keys.onKeyPressed { event in
            guard event.isKey(.up) || event.isKey(.down) else { return false }
            let delta = step().step, time = get() ?? .zero
            if let next = event.isKey(.up) ? time.adding(delta) : time.subtracting(delta) { set(max(next, .zero)) }
            return true
        }
        field.addController(keys)
        return { [weak field] in
            guard let field else { return }
            input.text = field[keyPath: text]
            switch input.takeEdit(currentTime: get()) {
            case .unchanged: break
            case .invalid: AppFeedback.beep()
            case .value(let time): set(time)
            }
            input.display(get()) // A refused or adjusted time shows the one in use.
            field[keyPath: text] = input.text
        }
    }

    /// A name with a value to read; the value can be selected and copied.
    static func value(_ title: String, _ value: @escaping @MainActor () -> String) -> ActionRow {
        let row = ActionRow(title: title)
        row.useMarkup = false
        row.cssClass("property")
        row.subtitleSelectable = true
        row.activatable = false
        return row.following { $0.subtitle = value() }
    }

    static func value(_ title: String, _ text: String) -> ActionRow { value(title) { text } }

    /// A wrapped note. An empty or missing text hides the row.
    static func note(_ text: @escaping @MainActor () -> String?) -> ListBoxRow {
        custom(Row.caption(""), following: { label, row in
            let text = text() ?? ""
            label.text = text
            row.visible = !text.isEmpty
        })
    }

    static func note(_ text: String) -> ListBoxRow { note { text } }

    static func caption(_ text: String) -> Label {
        let label = Label(text).halign(.start).cssClass(.dimLabel).cssClass(.caption)
        label.wrap = true
        label.pangoWrapMode = .wordChar
        label.xalign = 0
        return label
    }

    /// Buttons side by side; they wrap in a narrow panel.
    static func buttons(_ buttons: [Widget]) -> ListBoxRow {
        let box = WrapBox()! // Since libadwaita 1.7; the app needs 1.9.
        box.childSpacing = 8
        box.lineSpacing = 8
        for button in buttons { box.append(button) }
        return custom(box)
    }

    /// Rows with their own border, such as one segment or caption inside a section.
    static func list(_ rows: [Widget], bordered: Bool = true) -> ListBox {
        let list = ListBox()
        if bordered { list.addCSSClass(.boxedList) }
        list.selectionMode = .none
        for row in rows { list.append(row) }
        return list
    }

    /// Any widget as a row that can't be selected itself.
    static func custom(_ child: Widget) -> ListBoxRow {
        let row = ListBoxRow()
        row.child = child.margins(12)
        row.activatable = false
        row.selectable = false
        row.isFocusable = false
        return row
    }

    private static func custom<Child: Widget>(_ child: Child, following update: @escaping @MainActor (Child, ListBoxRow) -> Void) -> ListBoxRow {
        custom(child).following { [weak child] row in
            if let child { update(child, row) }
        }
    }

    /// The planner's findings: what is wrong, and what to do about it.
    static func issues(_ issues: @escaping @MainActor () -> [ValidationIssue]) -> ListBoxRow {
        custom(Box(spacing: 10), following: { box, row in
            let issues = issues()
            row.visible = !issues.isEmpty
            box.removeAll()
            for issue in issues { box.append(line(issue)) }
        })
    }

    private static func line(_ issue: ValidationIssue) -> Widget {
        let (icon, style, kind) = switch issue.severity {
        case .error: ("dialog-error-symbolic", CSSClass.error, "Problem")
        case .warning: ("dialog-warning-symbolic", CSSClass.warning, "Warning")
        case .info: ("dialog-information-symbolic", CSSClass.dimLabel, "Note")
        }
        let box = iconLine(icon, style: style, text: issue.message, note: issue.recovery)
        box.setAccessibleLabel("\(kind): \(issue.message)")
        return box
    }

    /// An icon and wrapped text, with what to do about it below.
    static func iconLine(_ icon: String, style: CSSClass? = nil, text: String, note: String? = nil) -> Box {
        let image = Image(iconName: icon).valign(.start)
        if let style { image.addCSSClass(style) }
        let label = Label(text).halign(.start)
        label.wrap = true
        label.pangoWrapMode = .wordChar
        label.xalign = 0
        let lines = Box(spacing: 2).hexpand()
        lines.append(label)
        if let note { lines.append(caption(note)) }
        let box = Box(orientation: GTK_ORIENTATION_HORIZONTAL, spacing: 8)
        box.append(image)
        box.append(lines)
        return box
    }
}

extension Box {
    func removeAll() {
        for child in children() { remove(child) }
    }

    /// Replaces the children whenever `key` changes, and only then, so a control being used stays.
    @discardableResult
    func rebuilding<Key: Equatable>(_ key: @escaping @MainActor () -> Key, _ build: @escaping @MainActor (Key) -> [Widget]) -> Self {
        var shown: Key?
        return following { box in
            let key = key()
            guard key != shown else { return }
            shown = key
            box.removeAll()
            for child in build(key) { box.append(child) }
        }
    }
}

extension Following {
    /// Runs `react` when a value changes, with the old and the new one.
    @discardableResult
    func reacting<Value: Equatable>(to value: @escaping @MainActor () -> Value, _ react: @escaping @MainActor (Value, Value) -> Void) -> Self {
        var last: Value?
        return following { _ in
            let new = value()
            defer { last = new }
            // Apart from this tracking, so what `react` reads doesn't run it again.
            if let last, last != new { Task { react(last, new) } }
        }
    }
}

extension Following where Self: Widget {
    /// Shows the widget only while `condition` holds.
    @discardableResult
    func shown(when condition: @escaping @MainActor () -> Bool) -> Self { following { $0.visible = condition() } }

    @discardableResult
    func enabled(when condition: @escaping @MainActor () -> Bool) -> Self { following { $0.sensitive = condition() } }

    /// What an icon-only control is called, for the pointer and for screen readers.
    @discardableResult
    func named(_ name: String) -> Self {
        tooltipText = name
        setAccessibleLabel(name)
        return self
    }
}

extension Following where Self: Widget {
    /// Makes a button run a named action. It is off while the action is.
    @discardableResult
    func runs(_ action: String) -> Self {
        gtk_actionable_set_action_name(opaquePointer, action)
        return self
    }
}

extension Button {
    /// A button whose label wraps instead of widening its panel.
    static func text(_ label: String, _ action: @escaping @MainActor () -> Void) -> Button {
        let button = Button(label: label, onClicked: action)
        button.halign = .start
        return button
    }

    static func icon(_ icon: String, _ name: String, _ action: @escaping @MainActor () -> Void) -> Button {
        Button(iconName: icon, onClicked: action).cssClass(.flat).named(name)
    }
}

extension PreferencesGroup {
    convenience init(_ title: String, description: String? = nil, _ rows: [Widget]) {
        self.init(title: title)
        self.description = description
        for row in rows { add(row) }
    }
}

/// One entry of a context menu; a `nil` action in a list separates sections.
struct MenuItem {
    var label: String
    var enabled = true
    var action: @MainActor () -> Void
}

extension Widget {
    /// Shows a menu at a point of this widget.
    func showMenu(_ sections: [[MenuItem]], x: Int, y: Int) {
        let menu = GMenuRef(), group = SimpleActionGroup()
        var index = 0
        for section in sections where !section.isEmpty {
            let part = GMenuRef()
            for item in section {
                let action = SimpleAction(name: "item\(index)", handler: item.action)
                action.enabled = item.enabled
                group.addAction(action)
                part.append(item.label, action: "menu.item\(index)")
                index += 1
            }
            menu.appendSection(nil, section: part)
        }
        guard index > 0 else { return }
        insertActionGroup("menu", group)
        let popover = PopoverMenu(model: menu)
        popover.hasArrow = false
        popover.onClosed { [weak popover] in
            MainContext.task { popover?.unparent() } // After the chosen action has run.
        }
        popover.present(from: self, x: x, y: y)
    }
}

/// The modifier keys held with a key; Caps Lock and Num Lock don't count.
struct HeldKeys: Equatable {
    var control = false, shift = false, alt = false
}

extension KeyEvent {
    var held: HeldKeys {
        func holds(_ mask: GdkModifierType) -> Bool { modifiers.rawValue & mask.rawValue != 0 }
        return HeldKeys(control: holds(GDK_CONTROL_MASK), shift: holds(GDK_SHIFT_MASK), alt: holds(GDK_ALT_MASK))
    }
}
