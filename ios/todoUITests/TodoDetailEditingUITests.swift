import XCTest

@MainActor
final class TodoLifecycleUITests: SIFTUITestCase {
    func testCancelDiscardsUnsavedChanges() throws {
        launch(.init(additionalArguments: ["-pieroot.todo.board.isBoardMode", "YES"]))
        let source = "취소 원본"
        let changed = "저장하면 안 됨"

        step("검증용 할 일 만들기") {
            tap(app.buttons["todo.addButton"], message: "할 일 추가 버튼이 없습니다.")
            let title = app.textFields["todo.add.titleField"]
            tap(title, message: "제목 필드가 없습니다.")
            title.typeText(source)
            #if targetEnvironment(macCatalyst)
            assertTrailingEditorActions(prefix: "todo.add")
            #endif
            tap(app.buttons["todo.add.saveButton"], message: "할 일 저장 버튼이 없습니다.")
            require(labeled(source), message: "생성한 할 일이 목록에 없습니다.")
        }

        step("수정 후 폐기하기") {
            tap(labeled(source), message: "생성한 할 일을 찾지 못했습니다.")
            replaceText(in: app.textFields["todo.detail.titleField"], with: changed)
            #if targetEnvironment(macCatalyst)
            assertTrailingEditorActions(prefix: "todo.detail")
            #endif
            tap(app.buttons["todo.detail.cancelButton"], message: "취소 버튼이 없습니다.")
            tap(app.buttons["폐기"], message: "폐기 확인 버튼이 없습니다.")
            require(labeled(source), message: "원래 제목이 보존되지 않았습니다.")
            XCTAssertFalse(labeled(changed).exists)
        }
    }

    func testDragDownKeepsEditorOpenWithUnsavedChanges() throws {
        launch()
        let source = "드래그 원본"
        let changed = "드래그로 닫으면 안 됨"

        step("검증용 할 일 만들기") {
            tap(app.buttons["todo.addButton"], message: "할 일 추가 버튼이 없습니다.")
            let title = app.textFields["todo.add.titleField"]
            tap(title, message: "제목 필드가 없습니다.")
            title.typeText(source)
            tap(app.buttons["todo.add.saveButton"], message: "할 일 저장 버튼이 없습니다.")
            require(labeled(source), message: "생성한 할 일이 목록에 없습니다.")
        }

        step("수정 후 아래로 끌어도 시트가 닫히지 않음") {
            tap(labeled(source), message: "생성한 할 일을 찾지 못했습니다.")
            replaceText(in: app.textFields["todo.detail.titleField"], with: changed)
            let bar = app.navigationBars.firstMatch
            require(bar, message: "시트의 내비게이션 바가 없습니다.")
            let start = bar.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.97))
            start.press(forDuration: 0.1, thenDragTo: end)
            // Unsaved edits must never be dropped silently; the editor stays open.
            requireHittable(app.textFields["todo.detail.titleField"], message: "저장하지 않은 수정이 있는데 드래그로 시트가 닫혔습니다.")
        }

        step("취소에서 폐기를 선택해야 닫힘") {
            tap(app.buttons["todo.detail.cancelButton"], message: "취소 버튼이 없습니다.")
            tap(app.buttons["폐기"], message: "폐기 선택지가 없습니다.")
        }

        step("저장되지 않고 원래 제목이 남는지 확인") {
            require(labeled(source), message: "드래그로 닫은 뒤 원래 제목이 없습니다.")
            XCTAssertFalse(labeled(changed).exists, "드래그로 닫았는데 수정 내용이 저장됐습니다.")
        }
    }

    func testBoardMenuEditsRemainAvailableInListView() throws {
        launch(.init(additionalArguments: [
            "-pieroot.todo.board.showActive", "YES",
            "-pieroot.todo.board.showOverdue", "NO",
            "-pieroot.todo.board.showReview", "NO",
            "-pieroot.todo.board.showCompleted", "YES",
            "-pieroot.todo.board.autoHideEmpty", "NO"
        ]))
        guard app.frame.width >= 700 else {
            throw XCTSkip("Board detail navigation requires an iPad regular-width destination.")
        }
        tap(app.buttons["todo.moreActionsMenu"], message: "보드 보기 메뉴를 열 수 없습니다.")
        let boardOption = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "보드 보기")).firstMatch
        // Wide but compact-width screens (a non-Max phone in landscape) have no board mode.
        guard boardOption.waitForExistence(timeout: 2) else {
            throw XCTSkip("Board mode needs a regular-width window.")
        }
        tap(boardOption, message: "보드 보기로 전환할 수 없습니다.")
        let original = "보드 상세 원본"
        let edited = "보드에서 수정한 할 일"
        let notes = "보드 메뉴에서 저장한 메모"

        step("보드 메뉴에서 기존 상세 편집 화면 열기") {
            tap(app.buttons["todo.addButton"], message: "할 일 추가 버튼이 없습니다.")
            let title = app.textFields["todo.add.titleField"]
            tap(title, message: "제목 필드가 없습니다.")
            title.typeText(original)
            tap(app.buttons["todo.add.saveButton"], message: "할 일 저장 버튼이 없습니다.")
            let card = labeled(original)
            require(card, message: "보드에 저장한 할 일이 없습니다.")
            // Use the card's More menu: a long-press context menu over a draggable card never
            // reports idle to XCTest, which stalls each query for 60 seconds.
            tap(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "todo.board.more.")).firstMatch,
                message: "보드 카드의 더 보기 메뉴가 없습니다.")
            tap(app.buttons["todo.board.openDetails"], message: "보드 메뉴에서 세부 정보를 열 수 없습니다.")
            replaceText(in: app.textFields["todo.detail.titleField"], with: edited)
            replaceText(in: app.textFields["todo.detail.notesField"], with: notes)
            tap(app.buttons["todo.detail.saveButton"], message: "보드 상세 변경사항을 저장할 수 없습니다.")
        }

        step("카드와 목록에서 동일한 저장 결과 확인") {
            tap(labeled(edited), message: "수정한 보드 카드를 열 수 없습니다.")
            XCTAssertEqual(app.textFields["todo.detail.titleField"].value as? String, edited)
            XCTAssertEqual(app.textFields["todo.detail.notesField"].value as? String, notes)
            tap(app.buttons["todo.detail.cancelButton"], message: "상세 화면을 닫을 수 없습니다.")
            tap(app.buttons["todo.moreActionsMenu"], message: "더보기에서 보기 방식을 열 수 없습니다.")
            tap(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "목록 보기")).firstMatch,
                message: "목록 보기로 전환할 수 없습니다.")
            tap(labeled(edited), message: "목록에서 수정한 할 일을 열 수 없습니다.")
            XCTAssertEqual(app.textFields["todo.detail.titleField"].value as? String, edited)
            XCTAssertEqual(app.textFields["todo.detail.notesField"].value as? String, notes)
        }
    }

    #if targetEnvironment(macCatalyst)
    private func assertTrailingEditorActions(prefix: String) {
        let cancel = app.buttons["\(prefix).cancelButton"]
        let save = app.buttons["\(prefix).saveButton"]
        require(cancel, message: "취소 버튼이 없습니다.")
        require(save, message: "저장 버튼이 없습니다.")
        XCTAssertEqual(cancel.frame.midY, save.frame.midY, accuracy: 8)
        XCTAssertLessThanOrEqual(cancel.frame.maxX, save.frame.minX + 1)
        XCTAssertLessThanOrEqual(save.frame.minX - cancel.frame.maxX, 44)
    }
    #endif

}
