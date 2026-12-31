import Foundation

/// Undo and redo by whole project states. Projects are value types that share storage, so a step costs only
/// what changed.
public struct History: Sendable {
    public struct Step: Sendable {
        public let project: Project
        public let name: String
    }

    public private(set) var undoSteps: [Step] = []
    public private(set) var redoSteps: [Step] = []
    private var openGesture: String?
    public var limit = 200

    public init() {}

    public var canUndo: Bool { !undoSteps.isEmpty }
    public var canRedo: Bool { !redoSteps.isEmpty }
    public var undoName: String? { undoSteps.last?.name }
    public var redoName: String? { redoSteps.last?.name }

    /// Records the state before a change. Repeated calls with the same gesture make one undo step.
    public mutating func record(_ project: Project, name: String, gesture: String? = nil) {
        if let gesture, gesture == openGesture { return }
        openGesture = gesture
        undoSteps.append(Step(project: project, name: name))
        if undoSteps.count > limit { undoSteps.removeFirst(undoSteps.count - limit) }
        redoSteps.removeAll()
    }

    /// Ends the current drag so the next one becomes its own step.
    public mutating func endGesture() { openGesture = nil }

    public mutating func undo(_ current: Project) -> Project? {
        guard let step = undoSteps.popLast() else { return nil }
        openGesture = nil
        redoSteps.append(Step(project: current, name: step.name))
        return step.project
    }

    public mutating func redo(_ current: Project) -> Project? {
        guard let step = redoSteps.popLast() else { return nil }
        openGesture = nil
        undoSteps.append(Step(project: current, name: step.name))
        return step.project
    }
}
