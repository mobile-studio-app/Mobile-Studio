import UIKit

/// An on-screen controller over the game stage, for testing games without a keyboard or a real
/// controller: a D-pad, A, B, X and Y, and Start and Select. It sends key presses (or, in gamepad
/// mode, a gamepad's buttons and left stick) to the running LÖVE game through the Chat agent's
/// input (GameAgent.control), so the game sees them in love.keypressed and love.keyboard.isDown
/// (or love.gamepadpressed and joystick:isGamepadDown) as from a real one.
///
/// Only the controls take touches; the rest of the overlay lets them through to the game.
/// Holding a button lets you pick the key it presses.
final class GameControllerView: UIView {
    enum Mode: String { case keyboard, gamepad }

    /// Sends an agent command ({ op, ... }) to the game.
    var send: (([String: Any]) -> Void)?
    /// Asks for a button's key (long press): its name, the current key, and what to do with the new one.
    var onChooseKey: ((String, String, @escaping (String) -> Void) -> Void)?

    var mode: Mode {
        get { Mode(rawValue: UserDefaults.standard.string(forKey: "gameController.mode") ?? "") ?? .keyboard }
        set {
            releaseAll()
            UserDefaults.standard.set(newValue.rawValue, forKey: "gameController.mode")
            updateModeButton()
        }
    }

    /// The keys the buttons press in keyboard mode.
    static let defaultKeys: [String: String] = [
        "up": "up", "down": "down", "left": "left", "right": "right",
        "a": "space", "b": "x", "x": "z", "y": "c", "start": "return", "back": "escape",
    ]
    /// The gamepad buttons they press in gamepad mode.
    private static let padButtons: [String: String] = [
        "up": "dpup", "down": "dpdown", "left": "dpleft", "right": "dpright",
        "a": "a", "b": "b", "x": "x", "y": "y", "start": "start", "back": "back",
    ]

    static func key(for control: String) -> String {
        UserDefaults.standard.string(forKey: "gameController.key." + control) ?? defaultKeys[control] ?? control
    }

    private let dpad = DPadView()
    private var buttons: [String: ControllerButton] = [:]
    private let modeButton = UIButton(type: .system)
    /// What's held: control name → what was pressed for it (key or gamepad button), to let go of the same.
    private var held: [String: (op: String, name: String)] = [:]

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        backgroundColor = .clear

        dpad.onChange = { [weak self] pressed in self?.dpadChanged(pressed) }
        addSubview(dpad)

        for (name, label, color) in [("a", "A", UIColor.systemGreen), ("b", "B", .systemRed), ("x", "X", .systemBlue), ("y", "Y", .systemYellow)] {
            add(ControllerButton(title: label, tint: color, round: true), name)
        }
        add(ControllerButton(title: "Select", tint: .white, round: false), "back")
        add(ControllerButton(title: "Start", tint: .white, round: false), "start")

        var cfg = UIButton.Configuration.plain()
        cfg.baseForegroundColor = UIColor(white: 1, alpha: 0.85)
        cfg.background.backgroundColor = UIColor(white: 0, alpha: 0.45)
        cfg.background.cornerRadius = 12
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 2, leading: 8, bottom: 2, trailing: 8)
        modeButton.configuration = cfg
        modeButton.addTarget(self, action: #selector(toggleMode), for: .touchUpInside)
        addSubview(modeButton)
        updateModeButton()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func add(_ button: ControllerButton, _ name: String) {
        button.onPress = { [weak self] down in self?.set(name, down) }
        button.onLongPress = { [weak self] in self?.chooseKey(for: name) }
        buttons[name] = button
        addSubview(button)
    }

    // MARK: - Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        let side = min(bounds.width, bounds.height)
        // Sized to the stage, within thumb-friendly limits.
        let pad = max(110, min(170, side * 0.42))
        let button = pad * 0.36
        let margin: CGFloat = 14
        let bottom = bounds.maxY - margin

        dpad.frame = CGRect(x: margin, y: bottom - pad, width: pad, height: pad)

        // A diamond of A (bottom), B (right), X (left), Y (top), like most controllers.
        let center = CGPoint(x: bounds.maxX - margin - pad / 2, y: bottom - pad / 2)
        let offset = pad * 0.33
        let spots: [String: CGPoint] = [
            "a": CGPoint(x: center.x, y: center.y + offset), "b": CGPoint(x: center.x + offset, y: center.y),
            "x": CGPoint(x: center.x - offset, y: center.y), "y": CGPoint(x: center.x, y: center.y - offset),
        ]
        for (name, point) in spots {
            buttons[name]?.frame = CGRect(x: point.x - button / 2, y: point.y - button / 2, width: button, height: button)
        }

        // Select and Start between them, the mode switch above.
        let small = CGSize(width: 58, height: 26)
        let middle = (dpad.frame.maxX + (center.x - pad / 2)) / 2
        let row = bottom - small.height
        buttons["back"]?.frame = CGRect(x: middle - small.width - 4, y: row, width: small.width, height: small.height)
        buttons["start"]?.frame = CGRect(x: middle + 4, y: row, width: small.width, height: small.height)
        modeButton.sizeToFit()
        modeButton.frame.size.height = 24
        modeButton.center = CGPoint(x: middle, y: row - 22)
        // Too narrow for the middle row (a phone in portrait): Select and Start go above the D-pad.
        let crowded = middle - small.width - 4 < dpad.frame.maxX || middle + 4 + small.width > center.x - pad / 2
        if crowded {
            buttons["back"]?.frame.origin = CGPoint(x: margin, y: dpad.frame.minY - small.height - 8)
            buttons["start"]?.frame.origin = CGPoint(x: bounds.maxX - margin - small.width, y: dpad.frame.minY - small.height - 8)
            modeButton.center = CGPoint(x: bounds.midX, y: dpad.frame.minY - small.height / 2 - 8)
        }
    }

    /// Only the controls take touches: the rest goes through to the game underneath.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }

    // MARK: - Input

    private func dpadChanged(_ pressed: Set<String>) {
        for direction in ["up", "down", "left", "right"] {
            let down = pressed.contains(direction)
            if down != (held[direction] != nil) { set(direction, down) }
        }
        // In gamepad mode the D-pad is the left stick too, for games that read the stick.
        if mode == .gamepad {
            let x: Double = pressed.contains("left") ? -1 : pressed.contains("right") ? 1 : 0
            let y: Double = pressed.contains("up") ? -1 : pressed.contains("down") ? 1 : 0
            send?(["op": "stick", "stick": "left", "x": x, "y": y, "seconds": 0])
        }
    }

    private func set(_ control: String, _ down: Bool) {
        if down {
            guard held[control] == nil else { return }
            let pressed: (op: String, name: String) = mode == .keyboard
                ? ("key", Self.key(for: control))
                : ("gamepad", Self.padButtons[control] ?? control)
            held[control] = pressed
            send?(["op": pressed.op, pressed.op == "key" ? "key" : "button": pressed.name, "action": "down"])
        } else if let pressed = held.removeValue(forKey: control) {
            send?(["op": pressed.op, pressed.op == "key" ? "key" : "button": pressed.name, "action": "up"])
        }
    }

    /// Lets go of everything held (hiding the controller, switching mode, a game ending).
    func releaseAll() {
        for control in Array(held.keys) { set(control, false) }
        dpad.reset()
        if mode == .gamepad { send?(["op": "stick", "stick": "left", "x": 0, "y": 0, "seconds": 0]) }
    }

    @objc private func toggleMode() {
        mode = mode == .keyboard ? .gamepad : .keyboard
        UISelectionFeedbackGenerator().selectionChanged()
    }

    private func updateModeButton() {
        let keyboard = mode == .keyboard
        modeButton.configuration?.image = UIImage(systemName: keyboard ? "keyboard" : "gamecontroller",
                                                  withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold))
        modeButton.configuration?.title = keyboard ? "Keys" : "Gamepad"
        modeButton.configuration?.imagePadding = 4
        modeButton.configuration?.attributedTitle = AttributedString(keyboard ? "Keys" : "Gamepad",
                                                                     attributes: AttributeContainer([.font: UIFont.systemFont(ofSize: 11, weight: .semibold)]))
        modeButton.accessibilityLabel = keyboard ? "Controller sends keys. Switch to gamepad" : "Controller is a gamepad. Switch to keys"
        setNeedsLayout()
    }

    private func chooseKey(for control: String) {
        guard mode == .keyboard, control != "up", control != "down", control != "left", control != "right" else { return }
        let label = control == "back" ? "Select" : control == "start" ? "Start" : control.uppercased()
        onChooseKey?(label, Self.key(for: control)) { key in
            let key = key.trimmingCharacters(in: .whitespaces).lowercased()
            if key.isEmpty || key == Self.defaultKeys[control] {
                UserDefaults.standard.removeObject(forKey: "gameController.key." + control)
            } else {
                UserDefaults.standard.set(key, forKey: "gameController.key." + control)
            }
        }
    }
}

/// A controller button: pressed while a finger is on it.
private final class ControllerButton: UIView {
    var onPress: ((Bool) -> Void)?
    var onLongPress: (() -> Void)?
    private let label = UILabel()
    private let tint: UIColor
    private let round: Bool
    private var touch: UITouch?
    private var longPress: DispatchWorkItem?

    init(title: String, tint: UIColor, round: Bool) {
        self.tint = tint
        self.round = round
        super.init(frame: .zero)
        isMultipleTouchEnabled = false
        label.text = title
        label.textAlignment = .center
        label.textColor = tint.withAlphaComponent(0.95)
        label.font = round ? .systemFont(ofSize: 20, weight: .bold) : .systemFont(ofSize: 11, weight: .semibold)
        addSubview(label)
        layer.borderWidth = 1.5
        layer.borderColor = tint.withAlphaComponent(0.5).cgColor
        isAccessibilityElement = true
        accessibilityLabel = title
        accessibilityTraits = .button
        draw(pressed: false)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = bounds
        layer.cornerRadius = round ? bounds.height / 2 : bounds.height / 2
        label.font = round ? .systemFont(ofSize: bounds.height * 0.42, weight: .bold) : label.font
    }

    private func draw(pressed: Bool) {
        backgroundColor = pressed ? tint.withAlphaComponent(0.45) : UIColor(white: 0, alpha: 0.38)
        transform = pressed ? CGAffineTransform(scaleX: 0.93, y: 0.93) : .identity
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard touch == nil, let first = touches.first else { return }
        touch = first
        draw(pressed: true)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        onPress?(true)
        let work = DispatchWorkItem { [weak self] in self?.onLongPress?() }
        longPress = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { end(touches) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { end(touches) }

    private func end(_ touches: Set<UITouch>) {
        guard let touch, touches.contains(touch) else { return }
        self.touch = nil
        longPress?.cancel()
        longPress = nil
        draw(pressed: false)
        onPress?(false)
    }
}

/// An eight-way D-pad: the finger's direction from its centre, with a dead zone in the middle,
/// pressing up to two directions at once. Sliding the finger round changes them.
private final class DPadView: UIView {
    var onChange: ((Set<String>) -> Void)?
    private var touch: UITouch?
    private var pressed: Set<String> = []
    private let arms = CAShapeLayer()
    private let lit = CAShapeLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = false
        arms.fillColor = UIColor(white: 0, alpha: 0.38).cgColor
        arms.strokeColor = UIColor(white: 1, alpha: 0.35).cgColor
        arms.lineWidth = 1.5
        lit.fillColor = UIColor(white: 1, alpha: 0.35).cgColor
        layer.addSublayer(arms)
        layer.addSublayer(lit)
        isAccessibilityElement = true
        accessibilityLabel = "D-pad"
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        arms.frame = bounds
        lit.frame = bounds
        arms.path = crossPath().cgPath
        drawPressed()
    }

    private var arm: CGFloat { bounds.width / 3 }

    private func crossPath() -> UIBezierPath {
        let w = bounds.width, a = arm
        let path = UIBezierPath(roundedRect: CGRect(x: a, y: 0, width: a, height: w), cornerRadius: 8)
        path.append(UIBezierPath(roundedRect: CGRect(x: 0, y: a, width: w, height: a), cornerRadius: 8))
        return path
    }

    private func drawPressed() {
        let w = bounds.width, a = arm
        let path = UIBezierPath()
        let rects: [String: CGRect] = [
            "up": CGRect(x: a, y: 0, width: a, height: a), "down": CGRect(x: a, y: w - a, width: a, height: a),
            "left": CGRect(x: 0, y: a, width: a, height: a), "right": CGRect(x: w - a, y: a, width: a, height: a),
        ]
        for direction in pressed { if let r = rects[direction] { path.append(UIBezierPath(roundedRect: r, cornerRadius: 8)) } }
        lit.path = path.cgPath
    }

    private func directions(at point: CGPoint) -> Set<String> {
        let dx = point.x - bounds.midX, dy = point.y - bounds.midY
        guard hypot(dx, dy) > bounds.width * 0.12 else { return [] }
        // Eight sectors of 45°: straight directions, and the diagonals between them.
        let angle = atan2(dy, dx) * 180 / .pi   // 0 = right, 90 = down
        let sector = Int(((angle + 360 + 22.5).truncatingRemainder(dividingBy: 360)) / 45)
        let sets: [Set<String>] = [["right"], ["right", "down"], ["down"], ["down", "left"], ["left"], ["left", "up"], ["up"], ["up", "right"]]
        return sets[sector]
    }

    private func update(_ point: CGPoint?) {
        let now = point.map(directions(at:)) ?? []
        guard now != pressed else { return }
        if !now.subtracting(pressed).isEmpty { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
        pressed = now
        drawPressed()
        onChange?(now)
    }

    func reset() {
        touch = nil
        pressed = []
        drawPressed()
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard touch == nil, let first = touches.first else { return }
        touch = first
        update(first.location(in: self))
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch, touches.contains(touch) else { return }
        update(touch.location(in: self))
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { end(touches) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { end(touches) }

    private func end(_ touches: Set<UITouch>) {
        guard let touch, touches.contains(touch) else { return }
        self.touch = nil
        update(nil)
    }
}
