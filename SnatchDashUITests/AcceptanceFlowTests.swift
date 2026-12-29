#if DEBUG && targetEnvironment(simulator)
    import XCTest

    final class AcceptanceFlowTests: XCTestCase {
        @MainActor func testBlockedAttemptPersistsInHistory() throws {
            continueAfterFailure = false
            let app = XCUIApplication()
            app.launchEnvironment["SNATCHDASH_UI_TEST_RUN_ID"] = UUID().uuidString
            app.launch()

            try reveal(element("dashAcceptance", in: app), in: app)
            element("dashAcceptance", in: app).tap()
            let newRun = element("acceptanceNew", in: app)
            XCTAssertTrue(newRun.waitForExistence(timeout: 10))
            newRun.tap()
            try reveal(element("acceptanceStart", in: app), in: app)
            element("acceptanceStart", in: app).tap()

            let signing = element("networking/1.2", in: app)
            XCTAssertTrue(signing.waitForExistence(timeout: 10))
            try openAttempt(signing, in: app)
            let installed = app.switches["Установлен именно этот артефакт"].firstMatch
            try reveal(installed, in: app)
            XCTAssertFalse(installed.isEnabled)
            app.navigationBars.buttons.firstMatch.tap()

            try openAttempt(element("video-pipeline/6.3", in: app), in: app)
            let map = element("acceptanceRideMap", in: app)
            try reveal(map, in: app)
            XCTAssertTrue(map.waitForExistence(timeout: 10))
            let rideStart = element("dashRideStart", in: app)
            XCTAssertTrue(rideStart.waitForExistence(timeout: 10))
            XCTAssertFalse(rideStart.isEnabled)
            let probe = app.switches["acceptanceRideClearProbe"]
            try reveal(probe, in: app)
            XCTAssertEqual(probe.value as? String, "0")
            probe.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
            XCTAssertEqual(probe.value as? String, "1")

            let noDash = element("acceptanceNoDash", in: app)
            try reveal(noDash, in: app)
            noDash.tap()
            let blocked = app.staticTexts["Заблокировано"].firstMatch
            try reveal(blocked, in: app)
            XCTAssertTrue(blocked.waitForExistence(timeout: 10))
            app.navigationBars.buttons.firstMatch.tap()

            let finish = element("acceptanceFinish", in: app)
            try reveal(finish, in: app)
            finish.tap()
            XCTAssertTrue(newRun.waitForExistence(timeout: 10))
            let history = element("acceptanceHistoryRun", in: app)
            try reveal(history, in: app)
            history.tap()
            XCTAssertTrue(element("acceptanceShareHistory", in: app).waitForExistence(timeout: 10))
            XCTAssertTrue(app.navigationBars["Завершённый прогон"].exists)
            let report = app.staticTexts.matching(
                NSPredicate(
                    format: "(label CONTAINS %@ AND label CONTAINS %@ AND label CONTAINS %@) OR "
                        + "(value CONTAINS %@ AND value CONTAINS %@ AND value CONTAINS %@)",
                    "video-pipeline/6.3", "Заблокировано", "Нет физического дэша",
                    "video-pipeline/6.3", "Заблокировано", "Нет физического дэша")
            ).firstMatch
            XCTAssertTrue(report.waitForExistence(timeout: 10))

            let screenshot = XCTAttachment(screenshot: app.screenshot())
            screenshot.name = "Finished acceptance history"
            screenshot.lifetime = .keepAlways
            add(screenshot)
        }

        @MainActor private func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
            app.descendants(matching: .any).matching(identifier: identifier).firstMatch
        }

        @MainActor private func openAttempt(_ criterion: XCUIElement, in app: XCUIApplication) throws {
            try reveal(criterion, in: app)
            criterion.tap()
            let attempt = element("acceptanceAttempt", in: app)
            try reveal(attempt, in: app)
            attempt.tap()
        }

        @MainActor private func reveal(_ element: XCUIElement, in app: XCUIApplication) throws {
            for _ in 0..<8 {
                if element.isHittable { return }
                if element.exists && element.frame.midY < app.frame.midY {
                    app.swipeDown()
                } else {
                    app.swipeUp()
                }
            }
            if !element.isHittable { XCTFail("Element is not hittable: \(element.identifier)") }
        }
    }
#endif
