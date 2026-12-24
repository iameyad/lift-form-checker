import Foundation

enum ExerciseType: String, CaseIterable, Identifiable, Sendable {
    case squat = "Squat"
    case deadlift = "Deadlift"

    var id: Self { self }

    var symbolName: String {
        switch self {
        case .squat:
            return "figure.strengthtraining.functional"
        case .deadlift:
            return "figure.strengthtraining.traditional"
        }
    }

    var setupTip: String {
        switch self {
        case .squat:
            return "Stand in side view • Align hips with top of knee at bottom"
        case .deadlift:
            return "Stand in side view • Shoulders over bar • Slight lean back at lockout"
        }
    }
}
