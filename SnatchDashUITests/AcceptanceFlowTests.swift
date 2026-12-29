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

        @MainActor func testStandCancelsArrivesAndExportsNonHardwareRun() throws {
            continueAfterFailure = false
            let app = XCUIApplication()
            app.launchEnvironment["SNATCHDASH_UI_TEST_RUN_ID"] = UUID().uuidString
            app.launchArguments = ["--ride-diagnostic-stand"]
            app.launch()
            XCTAssertTrue(element("dashStand", in: app).waitForExistence(timeout: 10))
            try tap("dashConnect", in: app)
            XCTAssertTrue(app.staticTexts["Стенд готов"].waitForExistence(timeout: 10))
            try tap("dashAcceptance", in: app)
            try tap("acceptanceNew", in: app)
            try tap("acceptanceStart", in: app)
            try openAttempt(element("video-pipeline/6.3", in: app), in: app)
            try tap("dashRideStart", in: app)

            try tap("standRouteRight", in: app)
            try tap("acceptanceRoute-0", in: app)
            try tap("acceptanceCancelGuidance", in: app)
            XCTAssertTrue(app.staticTexts["Ведение отменено"].waitForExistence(timeout: 10))
            try tap("standRouteLeft", in: app)
            try tap("acceptanceRoute-0", in: app)
            try tap("standApproach", in: app)
            try tap("standArrival", in: app)
            let arrived = app.staticTexts["Прибытие подтверждено"]
            try reveal(arrived, in: app)
            XCTAssertTrue(arrived.waitForExistence(timeout: 10))

            let screenshot = XCTAttachment(screenshot: app.screenshot())
            screenshot.name = "Stand arrival"
            screenshot.lifetime = .keepAlways
            add(screenshot)
            try tap("dashRideStop", in: app)
            app.navigationBars.buttons.firstMatch.tap()
            try tap("acceptanceFinish", in: app)
            XCTAssertTrue(element("acceptanceNew", in: app).waitForExistence(timeout: 10))
            try tap("acceptanceHistoryRun", in: app)
            let report = app.staticTexts.containing(
                NSPredicate(format: "label CONTAINS %@", "Локальный стенд: без дэша, Wi-Fi/K1G")
            ).firstMatch
            XCTAssertTrue(report.waitForExistence(timeout: 10))
            try tap("acceptanceShareHistory", in: app)
            XCTAssertTrue(app.buttons["header.closeButton"].waitForExistence(timeout: 10))
        }

        @MainActor private func tap(_ identifier: String, in app: XCUIApplication) throws {
            let item = element(identifier, in: app)
            try reveal(item, in: app)
            item.tap()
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
