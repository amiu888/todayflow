import Foundation

// What the app shows when a use case refuses. Without these, SwiftUI shows
// "The operation couldn't be completed. (TodayFlowCore.CompleteTask.Error
// error 2.)", which tells the user nothing.

private let taskIsGone = "This task no longer exists. It may have been deleted on another device."

extension CompleteTask.Error: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notFound: taskIsGone
        case .blocked: "This task is waiting on another task. Finish that one first."
        case .alreadyTerminal: "This task is already finished."
        }
    }
}

extension DeleteTask.Error: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notFound: taskIsGone
        }
    }
}

extension MoveToTomorrow.Error: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notFound: taskIsGone
        }
    }
}

extension LinkTasks.Error: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .selfLink: "A task can't be linked to itself."
        case .notFound: "One of these tasks no longer exists."
        case .duplicate: "These two tasks are already linked."
        case .chainFull: "One of these tasks is already in a chain here. A task can wait on one task and be waited on by one."
        case .wouldCreateLoop: "This link would make the tasks wait on each other in a loop."
        }
    }
}

extension ReorderTask.Error: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notFound:
            return taskIsGone
        case .invalidParent(let kind, let parentKind):
            guard let parentKind else {
                return "The place you dropped this on no longer exists."
            }
            return "A \(kind.rawValue) cannot go inside a \(parentKind.rawValue)."
        }
    }
}

extension SetPriority.Error: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notFound: taskIsGone
        case .unchanged: "The task already has this priority."
        }
    }
}

extension RescheduleTask.Error: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notFound: taskIsGone
        case .dateInPast: "That time has already passed. Pick a later date."
        }
    }
}

extension SetStartTime.Error: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notFound: taskIsGone
        }
    }
}

extension SetStatus.Error: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notFound: taskIsGone
        case .unchanged: "The task already has this status."
        }
    }
}
