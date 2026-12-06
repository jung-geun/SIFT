import Foundation
import Testing
@testable import todo

@Suite("Model scores never undercut a known deadline")
@MainActor
struct DeadlineFloorTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("An overdue to-do keeps at least the rule score even when the model returns 0.15")
    func overdueSingleScoreIsFloored() {
        let floored = DeadlineFloor.score(0.15, dueDate: now.addingTimeInterval(-86_400), now: now)
        #expect(floored >= 0.45)
    }

    @Test("A higher model score and an undated to-do are left to the model")
    func modelScoreKeptWhenAboveFloor() {
        #expect(DeadlineFloor.score(0.92, dueDate: now.addingTimeInterval(-3_600), now: now) == 0.92)
        #expect(DeadlineFloor.score(0.4, dueDate: nil, now: now) == 0.4)
        // Low model scores on undated to-dos must keep their relative order, not tie at a floor.
        #expect(DeadlineFloor.score(0.05, dueDate: nil, now: now) == 0.05)
        #expect(DeadlineFloor.score(0.1, dueDate: nil, now: now) == 0.1)
    }

    @Test("Overdue axes from a model are raised; importance and chaining stay the model's")
    func overdueAxesAreFloored() {
        let model = AxisScores(deadlineProximity: 1, urgency: 1, importance: 3, chaining: 2)
        let floored = DeadlineFloor.axes(model, dueDate: now.addingTimeInterval(-60), now: now)
        #expect(floored.deadlineProximity == 10)
        #expect(floored.urgency == 7)
        #expect(floored.importance == 3)
        #expect(floored.chaining == 2)
    }

    @Test("The V9 parser ranks an overdue task above an undated one despite low model axes")
    func parserAppliesFloor() throws {
        let overdue = Todo(title: "보고서 보내기", dueDate: Date().addingTimeInterval(-86_400))
        let undated = Todo(title: "아이디어 정리")
        let json = """
        {"scheduled_tasks":[
          {"task_id":"T1","scoring":{"deadline_proximity":1,"urgency":1,"task_importance":3,"task_chaining":2},"reasoning":{"summary":"마감 초과로 긴급성 증가"}},
          {"task_id":"T2","scoring":{"deadline_proximity":0,"urgency":4,"task_importance":6,"task_chaining":2},"reasoning":{"summary":"여유 있음"}}
        ]}
        """
        let results = try #require(OnDeviceLLMIntelligenceEngine().parseScheduleResponseV9(text: json, todos: [overdue, undated], persona: .empty))
        let overdueScore = try #require(results.first { $0.todoID == overdue.id }?.score)
        let undatedScore = try #require(results.first { $0.todoID == undated.id }?.score)
        #expect(overdueScore > undatedScore)
    }
}
