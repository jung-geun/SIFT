import XCTest

/// Runs the real prioritization pass (whatever engine the device routes to) end to end.
@MainActor
final class AIPrioritizeUITests: SIFTUITestCase {
    private func launchWithSeededTodos() {
        XCUIDevice.shared.orientation = .portrait
        launch(.init(additionalArguments: [
            "-ui-test-mac-presentation",
            "-pieroot.todo.board.isBoardMode", "NO"
        ]))
        require(labeled("발표 자료 검토"), message: "시드 할 일이 없습니다.")
    }

    private func startPrioritize() {
        let direct = app.buttons["todo.prioritizeButton"]
        if direct.exists && direct.isHittable {
            direct.tap()
        } else {
            tap(app.buttons["todo.moreActionsMenu"], message: "더 보기 메뉴가 없습니다.")
            tap(app.buttons["todo.prioritizeButton"], message: "AI 정리 항목이 없습니다.")
        }
    }

    func testPrioritizeShowsProgressAndCompletes() throws {
        launchWithSeededTodos()
        let banner = app.descendants(matching: .any)["todo.prioritize.banner"]
        let started = Date()
        step("AI 정리 시작 시 진행 배너 표시") {
            startPrioritize()
            require(banner, timeout: 5, message: "AI 정리 진행 배너가 나타나지 않았습니다.")
            XCTAssertTrue(app.buttons["todo.prioritize.cancel"].exists, "취소 버튼이 없습니다.")
        }
        step("정리가 끝나면 배너가 사라지고 오류가 없음") {
            let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: banner)
            XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 300), .completed, "AI 정리가 끝나지 않았습니다.")
            XCTAssertFalse(app.alerts.firstMatch.exists, "AI 정리 중 오류 알림이 표시됐습니다.")
            let elapsed = XCTAttachment(string: String(format: "prioritize elapsed: %.1fs", Date().timeIntervalSince(started)))
            elapsed.lifetime = .keepAlways
            add(elapsed)
        }
        step("행에 AI 정리 완료 표시") {
            let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "보고서 보내기", "AI 정리 완료")).firstMatch
            require(row, message: "AI 결과가 할 일에 반영되지 않았습니다.")
        }
        step("상세에 AI 우선순위 근거가 기록됨") {
            tap(labeled("보고서 보내기"), message: "정리한 할 일을 열 수 없습니다.")
            // The rationale sits below the graphical date picker; scroll until it is laid out.
            requireHittable(app.staticTexts["AI 우선순위"], in: app.collectionViews.firstMatch, maxSwipes: 8, message: "AI 우선순위 근거가 기록되지 않았습니다.")
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = "Prioritized detail"
            shot.lifetime = .keepAlways
            add(shot)
        }
    }

    func testCancelStopsPrioritizeImmediately() throws {
        launchWithSeededTodos()
        let banner = app.descendants(matching: .any)["todo.prioritize.banner"]
        startPrioritize()
        require(banner, timeout: 5, message: "AI 정리 진행 배너가 나타나지 않았습니다.")
        let cancel = app.buttons["todo.prioritize.cancel"]
        // A fast route can finish before the tap lands; a banner already gone is also a stop.
        if cancel.exists && cancel.isHittable { cancel.tap() }
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: banner)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 3), .completed, "취소 후 배너가 남아 있습니다.")
        XCTAssertFalse(app.alerts.firstMatch.exists, "취소가 오류로 표시됐습니다.")
    }
}
