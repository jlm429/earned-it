import XCTest
import UIKit

final class EarnedItUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        app = XCUIApplication()
        app.launchArguments = ["--ui-test-store", "--ui-test-reset"]
        if name.contains("LargeType") {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        if name.contains("WeeklyAllowance") {
            app.launchArguments += ["--ui-test-weekly-fixture", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        }
        if name.contains("ProgressHistory") {
            app.launchArguments += ["--ui-test-progress-history", "--ui-test-date=2026-09-21T16:00:00Z"]
            if name.contains("LargeType") { app.launchArguments += ["--ui-test-dark", "--ui-test-reduce-motion"] }
        }
        app.launch()
        if name.contains("WeeklyAllowance") {
            XCTAssertTrue(screen("parent-dashboard").waitForExistence(timeout: 8))
        } else {
            XCTAssertTrue(app.navigationBars["Welcome"].waitForExistence(timeout: 8))
        }
    }

    /// The same native flow captures both device categories and checks real completion persistence.
    func testPremiumRedesignDemoAndAccessibility() throws {
        func audit() throws {
            try app.performAccessibilityAudit(for: [.sufficientElementDescription, .textClipped]) { issue in
                print("Accessibility audit: \(issue.compactDescription); \(issue.element?.debugDescription ?? "No element supplied")")
                if issue.element == nil { print(self.app.debugDescription) }
                return false
            }
        }
        func launchDemo(member: String = "alex-smith", reset: Bool = false, accessible: Bool = false) {
            app.terminate()
            app.launchArguments = ["--ui-test-store", "--marketing-demo", "--marketing-member=\(member)",
                                   "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
            if reset { app.launchArguments.append("--ui-test-reset") }
            if accessible {
                app.launchArguments += ["--ui-test-dark", "--ui-test-reduce-motion",
                    "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
            }
            app.launch()
            XCTAssertTrue(screen(member == "alex-smith" ? "parent-dashboard" : "child-home").waitForExistence(timeout: 10))
        }

        keepScreenshot("qa-welcome")
        try checkDeletedChoreDailyOverview()
        launchDemo(reset: true)
        XCTAssertTrue(screen("parent-profile-header").label.contains("The Smiths"))
        keepScreenshot("marketing-daily-chores")
        try audit()
        tap("family-management")
        XCTAssertTrue(app.navigationBars["Manage Family"].waitForExistence(timeout: 5))
        keepScreenshot("marketing-family")
        try audit()
        let familyAllowance = screen("family-allowance-remy-smith")
        reveal(familyAllowance)
        XCTAssertEqual(familyAllowance.label, "Weekly allowance")
        XCTAssertTrue((familyAllowance.value as? String)?.contains("$12.00 USD") == true)
        try audit()
        tap("family-add-child")
        XCTAssertTrue(app.textFields["family-display-name"].waitForExistence(timeout: 5))
        keepScreenshot("qa-member-form")
        tap("Cancel")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        tap("parent-child-remy-smith")
        XCTAssertTrue(screen("parent-child-detail").waitForExistence(timeout: 5))
        keepScreenshot("qa-parent-progress")
        try audit()
        app.navigationBars.buttons.element(boundBy: 0).tap()
        tap("weekday-lists-link")
        XCTAssertTrue(screen("weekday-lists").waitForExistence(timeout: 5))
        keepScreenshot("qa-chore-management")
        tap("weekday-4")
        tap("add-responsibility")
        XCTAssertTrue(app.textFields["responsibility-title"].waitForExistence(timeout: 5))
        keepScreenshot("qa-chore-form")
        tap("Cancel")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()
        tap("family-activity-button")
        XCTAssertTrue(screen("family-activity").waitForExistence(timeout: 5))
        keepScreenshot("qa-family-activity")
        tap("Done")
        tap("about-menu")
        app.buttons["about-settings"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        keepScreenshot("qa-settings")

        launchDemo(member: "remy-smith")
        XCTAssertTrue(screen("child-weekly-allowance-value").label.contains("$12.00 USD"))
        keepScreenshot("marketing-progress")
        try audit()
        tap("view-weekly-summary")
        XCTAssertTrue(screen("weekly-summary").waitForExistence(timeout: 5))
        keepScreenshot("qa-weekly-history")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        tap("state-pack-your-school-bag-remy-smith")
        XCTAssertTrue(waitForLabel(app.buttons["state-pack-your-school-bag-remy-smith"], containing: "Done"))
        XCTAssertFalse(app.buttons["state-pack-your-school-bag-piper-smith"].exists)
        launchDemo(member: "remy-smith")
        reveal(app.buttons["state-pack-your-school-bag-remy-smith"])
        XCTAssertTrue(waitForLabel(app.buttons["state-pack-your-school-bag-remy-smith"], containing: "Done"))
        launchDemo(member: "piper-smith")
        reveal(app.buttons["state-pack-your-school-bag-piper-smith"])
        XCTAssertTrue(waitForLabel(app.buttons["state-pack-your-school-bag-piper-smith"], containing: "Unmarked"))

        launchDemo(member: "remy-smith", accessible: true)
        keepScreenshot("qa-child-dark-largest-text-reduced-motion")
        try audit()
        tap("view-weekly-summary")
        keepScreenshot("qa-history-dark-largest-text-reduced-motion")
        try audit()
        launchDemo(accessible: true)
        keepScreenshot("qa-parent-dark-largest-text-reduced-motion")
        try audit()
        tap("family-management")
        keepScreenshot("qa-family-dark-largest-text-reduced-motion")
        try audit()
        // Leave the fictional demo reset and pristine for subsequent manual captures.
        launchDemo(reset: true)
    }

    func testChildChoreFunctionalEquivalence() {
        createFamily(name: "The Smiths", parent: "Alex Smith")
        addChild("Remy Smith")
        addChild("Piper Smith")
        tap("setup-weekday-lists")
        tap("weekday-\(Calendar.current.component(.weekday, from: Date()))")

        tap("add-responsibility")
        fill("responsibility-title", with: "Make your bed")
        tap("save-responsibility")

        tap("add-responsibility")
        fill("responsibility-title", with: "Water plants")
        tap("chore-requirement")
        tap("One child")
        app.switches["eligible-piper-smith"].switches.firstMatch.tap()
        tap("save-responsibility")

        tap("add-responsibility")
        fill("responsibility-title", with: "Set the table")
        tap("chore-requirement")
        tap("Alternate / take turns")
        app.switches["eligible-remy-smith"].switches.firstMatch.tap()
        app.switches["eligible-piper-smith"].switches.firstMatch.tap()
        tap("alternating-first-child")
        tap("Piper Smith")
        tap("save-responsibility")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()
        tap("finish-setup")

        XCTAssertTrue(app.buttons["family-management"].exists)
        XCTAssertTrue(app.buttons["weekday-lists-link"].exists)
        tap("chore-history-link")
        tap("state-make-your-bed-piper-smith")
        XCTAssertTrue(waitForLabel(app.buttons["state-make-your-bed-piper-smith"], containing: "Done"))
        XCTAssertTrue(waitForLabel(app.buttons["state-make-your-bed-remy-smith"], containing: "Unmarked"))
        keepScreenshot("equivalence-parent-independent-completions")

        launchBoundMember("remy-smith")
        XCTAssertTrue(screen("child-home").waitForExistence(timeout: 8))
        XCTAssertTrue(screen("child-profile-header").label.contains("Remy Smith"))
        XCTAssertFalse(app.buttons["family-management"].exists)
        XCTAssertFalse(app.buttons["weekday-lists-link"].exists)
        let sibling = screen("state-make-your-bed-piper-smith")
        reveal(sibling)
        XCTAssertTrue(sibling.label.contains("Done"))
        XCTAssertEqual(sibling.value as? String, "View only")
        XCTAssertFalse(app.buttons["state-make-your-bed-piper-smith"].exists)
        XCTAssertFalse(app.buttons["state-menu-make-your-bed-piper-smith"].exists)
        sibling.tap()
        XCTAssertTrue(sibling.label.contains("Done"))
        XCTAssertTrue(waitForLabel(app.buttons["state-make-your-bed-remy-smith"], containing: "Unmarked"))
        XCTAssertFalse(app.staticTexts["Water plants"].exists)
        XCTAssertFalse(app.staticTexts["Set the table"].exists)
        keepScreenshot("equivalence-remy-read-only-sibling")

        tap("state-make-your-bed-remy-smith")
        XCTAssertTrue(waitForLabel(app.buttons["state-make-your-bed-remy-smith"], containing: "Done"))
        tap("state-make-your-bed-remy-smith")
        XCTAssertTrue(waitForLabel(app.buttons["state-make-your-bed-remy-smith"], containing: "Unmarked"))
        tap("state-menu-make-your-bed-remy-smith")
        XCTAssertFalse(app.buttons["Not Needed Today"].exists)
        XCTAssertFalse(app.buttons["Missed"].exists)
        app.buttons["Done"].tap()
        XCTAssertTrue(waitForLabel(app.buttons["state-make-your-bed-remy-smith"], containing: "Done"))
        relaunch()
        XCTAssertTrue(screen("child-home").waitForExistence(timeout: 8))
        reveal(app.buttons["state-make-your-bed-remy-smith"])
        XCTAssertTrue(waitForLabel(app.buttons["state-make-your-bed-remy-smith"], containing: "Done"))
        XCTAssertEqual(screen("state-make-your-bed-piper-smith").value as? String, "View only")

        launchBoundMember("piper-smith")
        XCTAssertTrue(screen("child-home").waitForExistence(timeout: 8))
        XCTAssertTrue(screen("child-profile-header").label.contains("Piper Smith"))
        reveal(app.buttons["state-water-plants-piper-smith"])
        XCTAssertTrue(app.buttons["state-water-plants-piper-smith"].exists)
        XCTAssertFalse(app.buttons["state-water-plants-remy-smith"].exists)
        reveal(app.buttons["state-set-the-table-piper-smith"])
        XCTAssertTrue(app.staticTexts["full-status-set-the-table"].label.contains("Your turn"))
        XCTAssertFalse(app.buttons["state-set-the-table-remy-smith"].exists)
        keepScreenshot("equivalence-piper-particular-and-current-turn")
        tap("state-set-the-table-piper-smith")
        XCTAssertTrue(waitForLabel(app.buttons["state-set-the-table-piper-smith"], containing: "Done"))

        launchBoundMember("alex-smith")
        XCTAssertTrue(screen("parent-dashboard").waitForExistence(timeout: 8))
        tap("chore-history-link")
        reveal(app.buttons["state-make-your-bed-remy-smith"])
        XCTAssertTrue(waitForLabel(app.buttons["state-make-your-bed-remy-smith"], containing: "Done"))
        XCTAssertTrue(waitForLabel(app.buttons["state-make-your-bed-piper-smith"], containing: "Done"))
        tap("state-make-your-bed-remy-smith")
        XCTAssertTrue(waitForLabel(app.buttons["state-make-your-bed-remy-smith"], containing: "Unmarked"))
        XCTAssertTrue(waitForLabel(app.buttons["state-make-your-bed-piper-smith"], containing: "Done"))
        reveal(app.buttons["state-set-the-table-piper-smith"])
        XCTAssertTrue(waitForLabel(app.buttons["state-set-the-table-piper-smith"], containing: "Done"))
        keepScreenshot("equivalence-parent-persisted-results")
    }

    func testNotificationPreferenceOnOffRelaunchAndRefresh() throws {
        app.terminate()
        app.launchArguments = ["--ui-test-store", "--ui-test-reset", "--ui-test-profile-binding=parent",
                               "--ui-test-alerts-undetermined"]
        app.launch()
        XCTAssertTrue(screen("parent-dashboard").waitForExistence(timeout: 8))
        tap("family-activity-button")
        XCTAssertTrue(app.staticTexts["activity-alerts-undetermined"].waitForExistence(timeout: 5))
        let toggle = app.switches["activity-alerts-toggle"]
        XCTAssertEqual(toggle.value as? String, "0")
        toggle.tap()
        XCTAssertTrue(app.staticTexts["activity-alerts-allowed"].waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.value as? String, "1")
        toggle.tap()
        XCTAssertTrue(waitForLabel(app.staticTexts["activity-alerts-preference"], containing: "Off"))
        keepScreenshot("notifications-discoverable-preference-off-ios-allowed")
        tap("Done")
        app.terminate()
        app.launchArguments = ["--ui-test-store", "--ui-test-profile-binding=parent", "--ui-test-alerts-allowed"]
        app.launch()
        XCTAssertTrue(screen("parent-dashboard").waitForExistence(timeout: 8))
        screen("parent-dashboard").swipeDown()
        XCTAssertFalse(app.alerts["Unable to Update"].exists)
        tap("family-activity-button")
        XCTAssertEqual(toggle.value as? String, "0")
        XCTAssertTrue(app.staticTexts["activity-alerts-allowed"].exists)
        toggle.tap()
        XCTAssertTrue(waitForLabel(app.staticTexts["activity-alerts-preference"], containing: "On"))
        screen("family-activity").swipeDown()
        XCTAssertFalse(app.alerts["Unable to Update"].exists)
        try app.performAccessibilityAudit(for: [.sufficientElementDescription, .textClipped])
    }

    func testSingleProfileNavigationAndClaimSelectionAtLargeType() throws {
        for role in ["parent", "child"] {
            app.terminate()
            app.launchArguments = ["--ui-test-store", "--ui-test-reset", "--ui-test-profile-binding=\(role)",
                                   "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
            app.launch()
            let home = role == "parent" ? "parent-dashboard" : "child-home"
            XCTAssertTrue(screen(home).waitForExistence(timeout: 8))
            XCTAssertFalse(app.buttons["switch-user"].exists)
            XCTAssertFalse(screen("profile-selection").exists)
            tap("family-activity-button")
            XCTAssertTrue(screen("family-activity").waitForExistence(timeout: 5))
            tap("Done")
            tap("about-menu")
            let settings = app.descendants(matching: .any).matching(identifier: "about-settings").firstMatch
            XCTAssertTrue(settings.waitForExistence(timeout: 5))
            settings.tap()
            XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
            app.navigationBars.buttons.element(boundBy: 0).tap()
            if role == "parent" {
                tap("family-management")
                XCTAssertTrue(screen("family-management-screen").waitForExistence(timeout: 5))
                app.navigationBars.buttons.element(boundBy: 0).tap()
            } else {
                XCTAssertFalse(app.buttons["family-management"].exists)
                reveal(app.buttons["state-water-plants-hanna"])
                tap("state-water-plants-hanna")
                XCTAssertTrue(waitForLabel(app.buttons["state-water-plants-hanna"], containing: "Done"))
                XCTAssertFalse(app.buttons["state-water-plants-alek"].exists)
            }
            keepScreenshot("single-profile-\(role)-largest-text")
            try app.performAccessibilityAudit(for: [.sufficientElementDescription, .textClipped])
            relaunch(largeType: true)
            XCTAssertTrue(screen(home).waitForExistence(timeout: 8))
            XCTAssertFalse(app.buttons["switch-user"].exists)
            if role == "child" {
                reveal(app.buttons["state-water-plants-hanna"])
                XCTAssertTrue(waitForLabel(app.buttons["state-water-plants-hanna"], containing: "Done"))
            }
        }
        app.terminate()
        app.launchArguments = ["--ui-test-store", "--ui-test-reset", "--ui-test-profile-binding=child",
                               "--ui-test-profile-unselected"]
        app.launch()
        XCTAssertTrue(screen("profile-selection").waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["Who’s using Earned It?"].exists)
        XCTAssertFalse(app.buttons["user-card-test-parent"].exists)
        XCTAssertFalse(app.buttons["user-card-alek"].exists)
        tap("user-card-hanna")
        XCTAssertTrue(screen("child-home").waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["switch-user"].exists)
        app.terminate()
        app.launchArguments = ["--ui-test-store", "--ui-test-reset", "--ui-test-profile-binding=child",
                               "--ui-test-profile-unclaimed"]
        app.launch()
        XCTAssertTrue(screen("profile-selection").waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["user-card-hanna"].exists)
        XCTAssertTrue(app.textFields["connected-invitation-code"].exists)
        XCTAssertTrue(app.buttons["profile-settings"].exists)
        tap("profile-settings")
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
    }

    func testPartialSetupDuplicatePreventionAndConfirmedResetAtLargeType() throws {
        reveal(app.buttons["join-family"])
        XCTAssertTrue(app.buttons["join-family"].exists)
        reveal(app.buttons["create-family"])
        XCTAssertTrue(app.buttons["create-family"].exists)
        createFamily()
        relaunch(largeType: true)
        XCTAssertTrue(app.navigationBars["Family Setup"].waitForExistence(timeout: 8))
        XCTAssertTrue(screen("setup-user-test-parent").exists)
        tap("setup-add-child")
        fill("family-display-name", with: "Discarded")
        tap("Cancel")
        reveal(app.buttons["finish-setup"])
        XCTAssertFalse(app.buttons["finish-setup"].isEnabled)
        tap("setup-add-child")
        fill("family-display-name", with: "Hanna")
        tap("save-family-user")
        XCTAssertTrue(app.buttons["connect-child-now"].waitForExistence(timeout: 5))
        reveal(app.buttons["connect-child-now"])
        keepScreenshot("family-polish-connect-next-step")
        try app.performAccessibilityAudit(for: [.sufficientElementDescription, .textClipped])
        tap("connect-child-now")
        XCTAssertTrue(app.navigationBars["Invite Family"].waitForExistence(timeout: 5))
        reveal(app.buttons["create-invitation"])
        XCTAssertTrue(app.buttons["create-invitation"].isEnabled)
        keepScreenshot("family-polish-prefilled-invitation")
        tap("Cancel")
        tap("connect-child-later")
        XCTAssertTrue(app.staticTexts["Not connected yet"].waitForExistence(timeout: 5))
        tap("setup-add-child")
        fill("family-display-name", with: " hanna ")
        tap("save-family-user")
        XCTAssertTrue(app.alerts["Unable to Save"].waitForExistence(timeout: 5))
        tap("OK")
        tap("Cancel")
        keepScreenshot("persisted-setup-largest-text")
        tap("finish-setup")
        XCTAssertTrue(screen("parent-dashboard").waitForExistence(timeout: 5))
        keepScreenshot("empty-parent-largest-text")
        if app.frame.width >= 700 {
            XCUIDevice.shared.orientation = .landscapeLeft
            XCTAssertTrue(screen("parent-dashboard").waitForExistence(timeout: 5))
        }
        tap("family-management")
        reveal(app.buttons["invite-profile"])
        XCTAssertTrue(app.buttons["invite-profile"].exists)
        XCTAssertFalse(app.buttons["manage-apple-sharing"].exists)
        tap("household-settings")
        XCTAssertFalse(app.buttons["clear-all-data"].exists)
        XCTAssertFalse(app.buttons["delete-family"].exists)
        XCTAssertFalse(app.buttons["delete-all-earned-it-data"].exists)
        tap("delete-all-data")
        XCTAssertTrue(app.alerts["Delete All Data?"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.alerts.staticTexts.containing(NSPredicate(
            format: "label CONTAINS 'permanently deletes the entire family for everyone'"
        )).firstMatch.exists)
        tap("Cancel")
        XCTAssertTrue(app.navigationBars["Settings"].exists)
        tap("delete-all-data")
        app.alerts["Delete All Data?"].buttons["Delete All Data"].tap()
        if app.frame.width > app.frame.height {
            XCUIDevice.shared.orientation = .portrait
        }
        XCTAssertTrue(app.navigationBars["Welcome"].waitForExistence(timeout: 5))
        relaunch(largeType: true)
        XCTAssertTrue(app.navigationBars["Welcome"].waitForExistence(timeout: 8))
        reveal(app.buttons["create-family"])
        XCTAssertTrue(app.buttons["create-family"].exists)
        keepScreenshot("fresh-after-confirmed-local-reset")
        try app.performAccessibilityAudit(for: .sufficientElementDescription)
    }

    func testInvitationPackageColdAndWarmURLRoutingKeepsUnclaimedSetup() throws {
        let url = try XCTUnwrap(URL(string: "earnedit-invitation://join?code=2345-6789-AB&share=https%3A%2F%2Fwww.icloud.com%2Fshare%2Fsynthetic-only"))
        XCUIDevice.shared.system.open(url)
        XCTAssertTrue(app.alerts["Unable to Update"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.alerts.staticTexts.containing(NSPredicate(format: "label CONTAINS 'iCloud sharing is unavailable'")).firstMatch.exists)
        keepScreenshot("invitation-package-warm-route")
        tap("OK")
        XCTAssertTrue(app.navigationBars["Welcome"].exists)

        app.terminate()
        app.launchArguments = ["--ui-test-store"]
        app.open(url)
        XCTAssertTrue(app.alerts["Unable to Update"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.alerts.staticTexts.containing(NSPredicate(format: "label CONTAINS 'iCloud sharing is unavailable'")).firstMatch.exists)
        keepScreenshot("invitation-package-cold-route")
        tap("OK")
        XCTAssertTrue(app.navigationBars["Welcome"].exists)
        XCTAssertFalse(screen("parent-dashboard").exists)
        XCTAssertFalse(screen("child-home").exists)

        tap("join-family")
        fill("invitation-link", with: url.absoluteString)
        XCTAssertTrue(app.buttons["accept-invitation"].isEnabled)
        tap("accept-invitation")
        XCTAssertTrue(app.alerts["Unable to Join"].waitForExistence(timeout: 8))
        tap("OK")
        tap("Cancel")
        relaunch()
        XCTAssertTrue(app.navigationBars["Welcome"].waitForExistence(timeout: 8))
        app.terminate()
        app.launchArguments = ["--ui-test-store", "--ui-test-pending-invitation",
                               "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        XCTAssertTrue(screen("pending-invitation-screen").waitForExistence(timeout: 8))
        reveal(app.buttons["continue-invitation"])
        keepScreenshot("pending-invitation-largest-text")
        tap("continue-invitation")
        XCTAssertTrue(app.alerts["Unable to Update"].waitForExistence(timeout: 8))
        tap("OK")
        relaunch(largeType: true)
        XCTAssertTrue(screen("pending-invitation-screen").waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["continue-invitation"].exists)
        try app.performAccessibilityAudit(for: .sufficientElementDescription)
    }

    func testInvitationActionsUseDistinctLargeTypeTapTargets() throws {
        app.terminate()
        app.launchArguments = [
            "--ui-test-store",
            "--ui-test-reset",
            "--ui-test-invitation-actions",
            "-UIPreferredContentSizeCategoryName",
            "UICTContentSizeCategoryAccessibilityXXXL"
        ]
        app.launch()

        XCTAssertTrue(screen("parent-dashboard").waitForExistence(timeout: 8))
        tap("family-management")
        XCTAssertTrue(screen("family-management-screen").waitForExistence(timeout: 5))
        let recover = app.buttons["recover-invitation"]
        let revoke = app.buttons["revoke-invitation"]
        reveal(recover)
        reveal(revoke)

        XCTAssertTrue(recover.isHittable)
        XCTAssertTrue(revoke.isHittable)
        XCTAssertGreaterThanOrEqual(recover.frame.height, 44 - 0.01)
        XCTAssertGreaterThanOrEqual(revoke.frame.height, 44 - 0.01)
        XCTAssertGreaterThanOrEqual(revoke.frame.minY - recover.frame.maxY, 8)
        XCTAssertTrue(recover.label.contains("Show invitation again for Hanna"))
        XCTAssertTrue(revoke.label.contains("Revoke invitation for Hanna"))

        recover.tap()
        XCTAssertFalse(app.alerts["Revoke this invitation?"].exists)
        XCTAssertTrue(app.alerts["Unable to Update"].waitForExistence(timeout: 5))
        tap("OK")

        reveal(revoke)
        revoke.tap()
        XCTAssertTrue(app.alerts["Revoke this invitation?"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.alerts["Revoke this invitation?"].buttons["Revoke Access"].exists)
        app.alerts["Revoke this invitation?"].buttons["Cancel"].tap()
        keepScreenshot("distinct-invitation-actions-largest-text")
        try app.performAccessibilityAudit(for: [.sufficientElementDescription, .textClipped, .hitRegion])

        app.terminate()
        app.launchArguments = [
            "--ui-test-store",
            "--ui-test-reset",
            "--ui-test-invitation-actions",
            "--ui-test-non-owner-invitation-actions"
        ]
        app.launch()

        XCTAssertTrue(screen("parent-dashboard").waitForExistence(timeout: 8))
        tap("family-management")
        XCTAssertTrue(screen("family-management-screen").waitForExistence(timeout: 5))
        reveal(app.buttons["revoke-invitation"])
        XCTAssertFalse(app.buttons["recover-invitation"].exists)
        XCTAssertTrue(app.buttons["revoke-invitation"].exists)
    }

    func testJoinDiagnosticsStayOutOfOnboarding() {
        app.terminate()
        app.launchArguments = ["--ui-test-store", "--ui-test-reset", "--ui-test-last-join-receipt"]
        app.launch()
        XCTAssertTrue(app.navigationBars["Welcome"].waitForExistence(timeout: 8))
        XCTAssertFalse(screen("last-join-receipt").exists)
        XCTAssertFalse(app.staticTexts["cloudKitPermission"].exists)
        XCTAssertFalse(app.staticTexts["claim"].exists)
        XCTAssertFalse(screen("child-home").exists)
        XCTAssertFalse(screen("parent-dashboard").exists)
    }

    func testAuthoritativeFamilyDeletionOffersConfirmedResetAtLargeType() throws {
        app.terminate()
        app.launchArguments = [
            "--ui-test-store",
            "--ui-test-reset",
            "--ui-test-unavailable-family",
            "-UIPreferredContentSizeCategoryName",
            "UICTContentSizeCategoryAccessibilityXXXL"
        ]
        app.launch()

        XCTAssertTrue(screen("family-no-longer-available").waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["Family No Longer Available"].exists)
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(
            format: "label CONTAINS 'This family was deleted'"
        )).firstMatch.exists)
        let reset = app.buttons["reset-unavailable-family"]
        reveal(reset)
        XCTAssertTrue(reset.isHittable)
        XCTAssertGreaterThanOrEqual(reset.frame.height, 44 - 0.01)
        if app.frame.width >= 700 {
            XCUIDevice.shared.orientation = .landscapeLeft
            XCTAssertTrue(screen("family-no-longer-available").waitForExistence(timeout: 5))
            XCTAssertTrue(reset.isHittable)
        }
        reset.tap()
        let alert = app.alerts["Reset App?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.staticTexts.containing(NSPredicate(
            format: "label CONTAINS \"obsolete family's profiles\""
        )).firstMatch.exists)
        alert.buttons["Cancel"].tap()
        XCTAssertTrue(screen("family-no-longer-available").exists)
        keepScreenshot("family-no-longer-available-largest-text")
        let title = app.staticTexts["Family No Longer Available"]
        reveal(title)
        let traits = UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge)
        let font = UIFont.preferredFont(forTextStyle: .title1, compatibleWith: traits)
        let boldDescriptor = try XCTUnwrap(font.fontDescriptor.withSymbolicTraits(.traitBold))
        let boldFont = UIFont(descriptor: boldDescriptor, size: font.pointSize)
        let requiredBounds = (title.label as NSString).boundingRect(
            with: CGSize(width: title.frame.width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: boldFont], context: nil
        )
        XCTAssertGreaterThanOrEqual(title.frame.height, requiredBounds.height)
        XCTAssertTrue(app.frame.contains(title.frame))
        keepScreenshot("deleted-family-title-unclipped-largest-text")
        // iOS 26.5 flags this fully rendered multiline bold title. Independently
        // check its text bounds above; retain clipping audits for every other element.
        try app.performAccessibilityAudit(for: [.sufficientElementDescription, .textClipped, .hitRegion]) { issue in
            issue.auditType == .textClipped
                && issue.element?.elementType == .staticText
                && issue.element?.label == title.label
                && issue.element?.frame == title.frame
        }
        reveal(reset)
        reset.tap()
        app.alerts["Reset App?"].buttons["Reset App"].tap()
        if app.frame.width > app.frame.height {
            XCUIDevice.shared.orientation = .portrait
        }
        XCTAssertTrue(app.navigationBars["Welcome"].waitForExistence(timeout: 5))

        relaunch()
        XCTAssertTrue(app.navigationBars["Welcome"].waitForExistence(timeout: 8))
        XCTAssertFalse(screen("family-no-longer-available").exists)
    }

    func testOwnerMembershipRecoveryOffersReconnectAndAccountResetConfirmation() throws {
        app.terminate()
        app.launchArguments = ["--ui-test-store", "--ui-test-reset", "--ui-test-stale-owner-membership",
                               "--ui-test-account-reset",
                               "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()

        XCTAssertTrue(screen("owner-membership-recovery-required").waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["Your Family Is Not Available"].exists)
        XCTAssertTrue(app.staticTexts.containing(
            NSPredicate(format: "label CONTAINS 'owning-parent membership'")
        ).firstMatch.exists)
        reveal(app.buttons["retry-owner-membership-recovery"])
        XCTAssertTrue(app.buttons["retry-owner-membership-recovery"].isHittable)
        reveal(app.buttons["release-stale-owner-membership"])
        XCTAssertTrue(app.buttons["release-stale-owner-membership"].isHittable)
        reveal(app.buttons["delete-all-earned-it-data"])
        XCTAssertTrue(app.buttons["delete-all-earned-it-data"].isHittable)
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS[c] 'ask a parent'")).firstMatch.exists)
        keepScreenshot("owner-membership-recovery-largest-text")
        try app.performAccessibilityAudit(for: .sufficientElementDescription)

        tap("delete-all-earned-it-data")
        XCTAssertTrue(app.staticTexts["Delete All Earned It Data?"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts.containing(
            NSPredicate(format: "label == 'This permanently deletes your Earned It family data, membership, invitations, and local app data from iCloud and this device. This cannot be undone.'")
        ).firstMatch.exists)
        XCTAssertTrue(app.buttons["Delete All Earned It Data"].exists)
        keepScreenshot("owner-membership-account-reset-confirmation")
        app.alerts["Delete All Earned It Data?"].buttons["Delete All Earned It Data"].tap()
        XCTAssertTrue(app.navigationBars["Welcome"].waitForExistence(timeout: 8))
        XCTAssertFalse(screen("owner-membership-recovery-required").exists)

        relaunch(largeType: true)
        XCTAssertTrue(app.navigationBars["Welcome"].waitForExistence(timeout: 8))
        XCTAssertFalse(screen("owner-membership-recovery-required").exists)
    }

    func testMembershipRecoveryProgressKeepsReconnectAndResetReachable() throws {
        app.terminate()
        app.launchArguments = ["--ui-test-store", "--ui-test-reset",
                               "--ui-test-membership-recovery-progress", "--ui-test-account-reset",
                               "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()

        XCTAssertTrue(screen("membership-recovery-progress").waitForExistence(timeout: 8))
        reveal(app.buttons["retry-membership-recovery-progress"])
        XCTAssertTrue(app.buttons["retry-membership-recovery-progress"].isHittable)
        reveal(app.buttons["delete-all-earned-it-data"])
        XCTAssertTrue(app.buttons["delete-all-earned-it-data"].isHittable)
        try app.performAccessibilityAudit(for: .sufficientElementDescription)

        tap("delete-all-earned-it-data")
        let alert = app.alerts["Delete All Earned It Data?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["Delete All Earned It Data"].tap()
        XCTAssertTrue(app.navigationBars["Welcome"].waitForExistence(timeout: 8))
    }

    func testRecoveryAndStartupFailureResetsReturnToWelcome() throws {
        app.terminate()
        app.launchArguments = ["--ui-test-store", "--ui-test-reset", "--ui-test-family-access-lost",
                               "--ui-test-account-reset",
                               "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()

        XCTAssertTrue(screen("family-access-ended").waitForExistence(timeout: 8))
        reveal(app.buttons["retry-family-access"])
        XCTAssertTrue(app.buttons["retry-family-access"].isHittable)
        XCTAssertFalse(app.buttons["delete-all-earned-it-data"].exists)

        app.terminate()
        app.launchArguments = ["--ui-test-store", "--ui-test-startup-failure",
                               "--ui-test-account-reset",
                               "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()

        XCTAssertTrue(screen("startup-failure-recovery").waitForExistence(timeout: 8))
        reveal(app.buttons["retry-open-family-data"])
        XCTAssertTrue(app.buttons["retry-open-family-data"].isHittable)
        reveal(app.buttons["delete-all-earned-it-data"])
        XCTAssertTrue(app.buttons["delete-all-earned-it-data"].isHittable)

        tap("delete-all-earned-it-data")
        let alert = app.alerts["Delete All Earned It Data?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.staticTexts.containing(NSPredicate(
            format: "label == 'This permanently deletes your Earned It family data, membership, invitations, and local app data from iCloud and this device. This cannot be undone.'"
        )).firstMatch.exists)
        alert.buttons["Delete All Earned It Data"].tap()
        XCTAssertTrue(app.navigationBars["Welcome"].waitForExistence(timeout: 8))
        XCTAssertFalse(screen("startup-failure-recovery").exists)
    }

    func testParentRenamesFamilyFromSettingsAndPersistsIt() {
        createFamily()
        addChild("Hanna")
        tap("finish-setup")
        XCTAssertTrue(screen("parent-dashboard").waitForExistence(timeout: 5))
        tap("family-management")
        tap("household-settings")

        replaceText("family-name", with: "Renamed Family")
        tap("save-family-name")
        XCTAssertEqual(app.textFields["family-name"].value as? String, "Renamed Family")
        keepScreenshot("renamed-family-settings")

        relaunch()
        XCTAssertTrue(screen("parent-dashboard").waitForExistence(timeout: 8))
        tap("family-management")
        tap("household-settings")
        XCTAssertEqual(app.textFields["family-name"].value as? String, "Renamed Family")
    }

    func testPendingFamilyDeletionOffersFinishActionAfterRelaunch() throws {
        app.terminate()
        app.launchArguments = [
            "--ui-test-store",
            "--ui-test-reset",
            "--ui-test-weekly-fixture",
            "--ui-test-hide-clock",
            "--ui-test-pending-family-deletion"
        ]
        app.launch()

        assertFinishDeletingAction()

        app.terminate()
        app.launchArguments = ["--ui-test-store"]
        app.launch()

        assertFinishDeletingAction()

        app.terminate()
        app.launchArguments = ["--ui-test-store", "--ui-test-reset", "--ui-test-recovered-owner-deletion",
                               "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        let recovery = screen("owner-deletion-recovery-required")
        XCTAssertTrue(recovery.waitForExistence(timeout: 5))
        let finish = app.buttons["retry-delete-family"]
        reveal(finish)
        XCTAssertTrue(finish.isEnabled)
        XCTAssertGreaterThanOrEqual(finish.frame.height, 44)
        XCTAssertFalse(app.buttons["release-stale-owner-membership"].exists)
        XCTAssertFalse(app.buttons["delete-all-earned-it-data"].exists)
        finish.tap()
        XCTAssertTrue(app.alerts["Unable to Update"].waitForExistence(timeout: 5))
        app.alerts["Unable to Update"].buttons["OK"].tap()
        XCTAssertTrue(recovery.exists)
        XCTAssertTrue(finish.isEnabled)
        try app.performAccessibilityAudit(for: [.sufficientElementDescription, .hitRegion])
        keepScreenshot("reinstalled-owner-finish-deletion-largest-text")
    }

    func testPrivacyAndSupportLinksRemainAvailableFromFirstRunThroughParentUse() {
        let setupPrivacy = screen("privacy-policy-link")
        let setupSupport = screen("support-link")
        reveal(setupPrivacy)
        XCTAssertTrue(setupPrivacy.isHittable)
        XCTAssertTrue(setupSupport.exists)
        keepScreenshot("release-links-first-run")

        createFamily()
        addChild("Hanna")
        tap("finish-setup")
        XCTAssertTrue(screen("parent-dashboard").waitForExistence(timeout: 5))
        tap("about-menu")
        XCTAssertTrue(app.buttons["Privacy Policy"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Support"].exists)
        keepScreenshot("release-links-parent-menu")
    }

    func testChoreAssignmentDatesAfterMembershipChanges() throws {
        createFamily()
        addChild("Hanna")
        addChild("Alek")
        tap("finish-setup")
        tap("family-management")
        tap("family-add-child")
        fill("family-display-name", with: "Nora")
        tap("save-family-user")
        tap("Manage Alek")
        tap("Remove Family Member")
        tap("Remove")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        tap("weekday-lists-link")
        tap("weekday-2")
        tap("add-responsibility")
        fill("responsibility-title", with: "New assignment")
        tap("chore-requirement")
        tap("One child")
        let alek = app.switches["eligible-alek"]
        reveal(alek)
        XCTAssertTrue(app.switches["eligible-nora"].exists)
        alek.switches.firstMatch.tap()
        XCTAssertEqual(alek.value as? String, "1")
        keepScreenshot("r12-new-chore-today-eligibility")
        tap("save-responsibility")
        XCTAssertTrue(app.staticTexts["New assignment"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.alerts["Unable to Save"].exists)
        tap("Edit")
        let nora = app.switches["eligible-nora"]
        reveal(nora)
        XCTAssertFalse(app.switches["eligible-alek"].exists)
        nora.switches.firstMatch.tap()
        XCTAssertEqual(nora.value as? String, "1")
        keepScreenshot("r12-edit-chore-tomorrow-eligibility")
        tap("save-responsibility")
        XCTAssertTrue(app.staticTexts["Starts tomorrow"].waitForExistence(timeout: 5))
        relaunch()
        tap("weekday-lists-link")
        tap("weekday-2")
        tap("Edit")
        reveal(app.switches["eligible-nora"])
        XCTAssertEqual(app.switches["eligible-nora"].value as? String, "1")
        XCTAssertFalse(app.switches["eligible-alek"].exists)
        keepScreenshot("r12-reassignment-persists-after-relaunch")
        tap("Cancel")
    }

    func testExistingAllChildrenChoreIncludesNewChildImmediately() throws {
        createFamily()
        addChild("Hanna")
        addChild("Alek")
        tap("setup-weekday-lists")
        tap("weekday-\(Calendar.current.component(.weekday, from: Date()))")
        tap("add-responsibility")
        fill("responsibility-title", with: "Feed dog")
        tap("save-responsibility")
        tap("add-responsibility")
        fill("responsibility-title", with: "Read book")
        tap("chore-requirement")
        tap("One child")
        app.switches["eligible-hanna"].switches.firstMatch.tap()
        tap("save-responsibility")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()
        tap("finish-setup")
        tap("chore-history-link")
        tap("state-feed-dog-alek")
        XCTAssertTrue(waitForLabel(app.buttons["state-feed-dog-alek"], containing: "Done"))
        keepScreenshot("after-compact-two-children")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        tap("family-management")
        tap("family-add-child")
        fill("family-display-name", with: "New Child")
        tap("save-family-user")
        XCTAssertFalse(app.staticTexts["Joins lists tomorrow"].exists)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        tap("chore-history-link")
        XCTAssertTrue(app.buttons["state-feed-dog-new-child"].waitForExistence(timeout: 5))
        XCTAssertTrue(waitForLabel(app.buttons["state-feed-dog-alek"], containing: "Done"))
        XCTAssertTrue(waitForLabel(app.buttons["state-feed-dog-new-child"], containing: "Unmarked"))
        XCTAssertFalse(app.buttons["state-read-book-new-child"].exists)
        checkControls(["state-feed-dog-alek", "state-feed-dog-hanna", "state-feed-dog-new-child"])
        keepScreenshot("after-new-child-immediately-in-today")
        try app.performAccessibilityAudit(for: [.sufficientElementDescription, .textClipped, .contrast, .hitRegion])
        launchBoundMember("new-child")
        reveal(app.buttons["state-feed-dog-new-child"])
        XCTAssertFalse(app.buttons["state-feed-dog-alek"].exists)
        XCTAssertFalse(app.staticTexts["Read book"].exists)
        tap("state-feed-dog-new-child")
        XCTAssertTrue(waitForLabel(app.buttons["state-feed-dog-new-child"], containing: "Done"))
        tap("state-feed-dog-new-child")
        XCTAssertTrue(waitForLabel(app.buttons["state-feed-dog-new-child"], containing: "Unmarked"))
        XCTAssertFalse(app.alerts["Remove this contribution?"].exists)
        app.buttons["state-feed-dog-new-child"].press(forDuration: 1)
        XCTAssertFalse(app.buttons["Not Needed Today"].exists)
        tap("Done")
        XCTAssertTrue(waitForLabel(app.buttons["state-feed-dog-new-child"], containing: "Done"))
        keepScreenshot("after-child-own-control-and-sibling-states")
        relaunch()
        XCTAssertTrue(screen("child-home").waitForExistence(timeout: 8))
        reveal(app.buttons["state-feed-dog-new-child"])
        XCTAssertTrue(waitForLabel(app.buttons["state-feed-dog-new-child"], containing: "Done"))
        launchBoundMember("test-parent")
        tap("chore-history-link")
        reveal(app.buttons["state-feed-dog-new-child"])
        XCTAssertTrue(waitForLabel(app.buttons["state-feed-dog-alek"], containing: "Done"))
        keepScreenshot("after-parent-completions-persist")
        tap("state-feed-dog-new-child")
        XCTAssertTrue(waitForLabel(app.buttons["state-feed-dog-new-child"], containing: "Unmarked"))
        XCTAssertTrue(waitForLabel(app.buttons["state-feed-dog-alek"], containing: "Done"))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        tap("family-management")
        tap("family-add-child")
        fill("family-display-name", with: "Alexandria Montgomery")
        tap("save-family-user")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        relaunch(largeType: true)
        tap("chore-history-link")
        reveal(app.buttons["state-feed-dog-alek"])
        keepScreenshot("after-largest-type-chore-title")
        checkControls(["state-feed-dog-alexandria-montgomery"])
        let longName = app.buttons["state-feed-dog-alexandria-montgomery"]
        let distance = min(300, max(0, longName.frame.midY - app.frame.midY))
        if distance > 0 {
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.8))
            start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -distance)),
                        withVelocity: .slow, thenHoldForDuration: 0.3)
        }
        keepScreenshot("after-largest-type-long-name")
        checkControls(["state-feed-dog-alek", "state-feed-dog-hanna", "state-feed-dog-new-child"])
        keepScreenshot("after-daily-list-largest-type")
        tap("state-feed-dog-new-child")
        XCTAssertTrue(waitForLabel(app.buttons["state-feed-dog-new-child"], containing: "Done"))
        keepScreenshot("after-largest-type-direct-toggle")
    }

    func testAlternatingChoreShowsOnlyTheCurrentChildTurn() throws {
        createFamily()
        addChild("Hanna")
        addChild("Alek")
        addChild("Nora")
        tap("setup-weekday-lists")
        tap("weekday-\(Calendar.current.component(.weekday, from: Date()))")
        tap("add-responsibility")
        fill("responsibility-title", with: "Set the table")
        tap("chore-requirement")
        tap("Alternate / take turns")
        app.switches["eligible-hanna"].switches.firstMatch.tap()
        app.switches["eligible-alek"].switches.firstMatch.tap()
        app.switches["eligible-nora"].switches.firstMatch.tap()
        tap("alternating-first-child")
        tap("Nora")
        XCTAssertEqual(app.staticTexts["alternating-turn-order"].label,
                       "Turn order: Nora, Alek, Hanna. It advances with each scheduled date.")
        keepScreenshot("alternating-three-child-turn-order")
        tap("save-responsibility")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()
        tap("finish-setup")

        tap("chore-history-link")
        XCTAssertTrue(app.staticTexts["full-status-set-the-table"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["full-status-set-the-table"].label.contains("Nora’s turn"))
        XCTAssertTrue(app.buttons["state-set-the-table-nora"].exists)
        XCTAssertFalse(app.buttons["state-set-the-table-hanna"].exists)
        XCTAssertFalse(app.buttons["state-set-the-table-alek"].exists)
        keepScreenshot("alternating-parent-current-owner")

        launchBoundMember("nora")
        XCTAssertTrue(app.staticTexts["full-status-set-the-table"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["full-status-set-the-table"].label.contains("Your turn"))
        XCTAssertTrue(app.buttons["state-set-the-table-nora"].exists)
        keepScreenshot("alternating-current-child-your-turn")

        launchBoundMember("hanna")
        XCTAssertFalse(app.staticTexts["Set the table"].waitForExistence(timeout: 2))
        XCTAssertFalse(app.buttons["state-set-the-table-nora"].exists)
        keepScreenshot("alternating-other-child-hidden")
    }

    func testParentDailyAssignmentManagementAndMissedCorrection() throws {
        let fixture = ["--ui-test-store", "--ui-test-weekly-fixture", "--ui-test-family-polish",
                       "--ui-test-hide-clock", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        func launch(_ extra: [String]) {
            app.terminate()
            app.launchArguments = fixture + extra
            app.launch()
            XCTAssertTrue(screen("parent-dashboard").waitForExistence(timeout: 8))
        }
        func completion(_ prefix: String) -> XCUIElement {
            app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "complete-\(prefix)-2026-09-07-")).firstMatch
        }
        func markDone(_ element: XCUIElement) {
            XCTAssertTrue(element.waitForExistence(timeout: 5))
            reveal(element)
            XCTAssertGreaterThanOrEqual(element.frame.height, 44)
            element.tap()
            XCTAssertTrue(element.waitForNonExistence(timeout: 5))
        }
        launch(["--ui-test-reset"])
        XCTAssertEqual(app.buttons["weekday-lists-link"].label, "Manage Chores")
        XCTAssertTrue(app.buttons["weekday-lists-link"].isHittable)
        XCTAssertFalse(app.staticTexts["Today’s Chores"].exists)
        XCTAssertTrue(waitForLabel(screen("outstanding-heading"), containing: "(3)"))
        XCTAssertFalse(app.buttons["toggle-outstanding"].exists)
        keepScreenshot("daily-parent-home")
        markDone(completion("feed-fish-hanna"))
        tap("make-available-feed-fish")
        XCTAssertTrue(waitForLabel(completion("feed-fish-hanna"), containing: "Assignment 2"))
        tap("weekday-lists-link")
        XCTAssertTrue(screen("weekday-lists").waitForExistence(timeout: 5))
        keepScreenshot("daily-management")
        markDone(completion("feed-fish-hanna"))
        tap("as-needed-chores")
        XCTAssertTrue(app.staticTexts["Completed 2 times today"].waitForExistence(timeout: 5))

        let nextDay = ["--ui-test-date=2026-09-08T16:00:00Z", "--ui-test-dark", "--ui-test-reduce-motion"]
        launch(nextDay)
        keepScreenshot("daily-missed-dark")
        markDone(completion("water-plants-alek"))
        launch(nextDay)
        XCTAssertFalse(completion("water-plants-alek").exists)
        tap("chore-history-link")
        XCTAssertTrue(screen("chore-history").waitForExistence(timeout: 5))
        XCTAssertTrue(waitForLabel(app.buttons["state-water-plants-alek"], containing: "Done"))
        keepScreenshot("daily-history")

        launch(["--ui-test-date=2026-09-21T16:00:00Z", "--ui-test-dark", "--ui-test-reduce-motion"])
        let toggle = app.buttons["toggle-outstanding"]
        let heading = screen("outstanding-heading")
        reveal(heading)
        XCTAssertTrue(waitForLabel(heading, containing: "(11)"))
        let oldest = completion("team-dishes-hanna")
        reveal(oldest)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Overdue'")).firstMatch.exists)
        keepScreenshot("parent-overdue-preview")
        reveal(toggle)
        XCTAssertEqual(toggle.label, "Show 8 More")
        toggle.tap()
        markDone(oldest)
        XCTAssertTrue(waitForLabel(heading, containing: "(10)"))
        reveal(toggle)
        XCTAssertEqual(toggle.label, "Show Less")
        toggle.tap()
        reveal(toggle)
        XCTAssertEqual(toggle.label, "Show 7 More")
        let first = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'complete-pack-school-bag-alek-2026-09-13-'")).firstMatch
        markDone(first)
        reveal(toggle)
        XCTAssertEqual(toggle.label, "Show 6 More")
        XCTAssertTrue(waitForLabel(heading, containing: "(9)"))

        launch(nextDay + ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        checkControls(["home-as-needed", "home-add-chore"])
        keepScreenshot("parent-quick-list-large-type")
    }

    func testParentActivatesAndCompletesAsNeededChore() {
        createFamily()
        addChild("Hanna")
        tap("finish-setup")
        XCTAssertTrue(screen("outstanding-empty").waitForExistence(timeout: 5))
        checkControls(["home-as-needed", "home-add-chore"])
        keepScreenshot("parent-empty-chores")
        tap("home-as-needed")
        XCTAssertTrue(app.staticTexts["No open assignments."].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["No chores available to assign."].exists)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        tap("home-add-chore")
        XCTAssertFalse(app.buttons["chore-weekday"].exists)
        fill("responsibility-title", with: "Unload dishwasher")
        tap("chore-requirement")
        tap("One child")
        app.switches["eligible-hanna"].switches.firstMatch.tap()
        tap("save-responsibility")

        tap("home-add-chore")
        tap("chore-schedule")
        tap("Scheduled")
        XCTAssertTrue(app.buttons["chore-weekday"].waitForExistence(timeout: 5))
        fill("responsibility-title", with: "Tidy room")
        tap("save-responsibility")
        tap("weekday-lists-link")
        tap("weekday-2")
        XCTAssertTrue(app.staticTexts["Tidy room"].waitForExistence(timeout: 5))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()
        tap("make-available-unload-dishwasher")
        XCTAssertTrue(waitForLabel(screen("assignment-unload-dishwasher"), containing: "Assigned to Hanna"))
        tap("home-as-needed")
        let done = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'complete-unload-dishwasher-hanna-'")).firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        XCTAssertTrue(done.label.contains("Today"))
        tap("withdraw-availability-unload-dishwasher")
        let withdrawDialog = app.sheets["Withdraw this availability?"]
        XCTAssertTrue(withdrawDialog.buttons["Withdraw Availability"].waitForExistence(timeout: 5))
        withdrawDialog.buttons["Withdraw Availability"].tap()
        tap("make-available-unload-dishwasher")
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["make-available-unload-dishwasher"].exists)
        keepScreenshot("parent-open-assignment")
        done.tap()
        XCTAssertTrue(app.staticTexts["Completed 1 time today"].waitForExistence(timeout: 5))
        tap("make-available-unload-dishwasher")
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        XCTAssertTrue(done.label.contains("Assignment 2"))
        done.tap()
        XCTAssertTrue(app.staticTexts["Completed 2 times today"].waitForExistence(timeout: 5))
        keepScreenshot("as-needed-completed-today")
        relaunch()
        tap("weekday-lists-link")
        tap("as-needed-chores")
        XCTAssertTrue(app.staticTexts["Completed 2 times today"].waitForExistence(timeout: 5))
        keepScreenshot("as-needed-completed-after-relaunch")
    }

    func testConvertingChoreToAlternatingRequiresFirstChild() {
        createFamily()
        addChild("Hanna")
        addChild("Alek")
        addChild("Nora")
        tap("finish-setup")
        tap("weekday-lists-link")
        tap("weekday-\(Calendar.current.component(.weekday, from: Date()))")
        tap("add-responsibility")
        fill("responsibility-title", with: "Set the table")
        tap("save-responsibility")

        tap("Edit")
        tap("chore-requirement")
        tap("Alternate / take turns")
        app.switches["eligible-hanna"].switches.firstMatch.tap()
        app.switches["eligible-alek"].switches.firstMatch.tap()
        app.switches["eligible-nora"].switches.firstMatch.tap()
        XCTAssertTrue(app.buttons["alternating-first-child"].exists)
        XCTAssertFalse(app.buttons["save-responsibility"].isEnabled)
        tap("alternating-first-child")
        tap("Nora")
        XCTAssertTrue(app.buttons["save-responsibility"].isEnabled)
        tap("save-responsibility")
        XCTAssertTrue(app.staticTexts["Starts tomorrow"].waitForExistence(timeout: 5))
    }

    func testAlternatingAsNeededShowsNextSkipOwnerAndImmediateDelete() {
        createFamily()
        addChild("Hanna")
        addChild("Alek")
        addChild("Nora")
        tap("finish-setup")
        tap("weekday-lists-link")
        tap("as-needed-chores")
        tap("add-as-needed-chore")
        fill("responsibility-title", with: "Empty dishwasher")
        tap("chore-requirement")
        tap("Alternate / take turns")
        app.switches["eligible-hanna"].switches.firstMatch.tap()
        app.switches["eligible-alek"].switches.firstMatch.tap()
        app.switches["eligible-nora"].switches.firstMatch.tap()
        tap("alternating-first-child")
        tap("Nora")
        XCTAssertTrue(app.staticTexts["alternating-turn-order"].label.contains("Completing it advances the turn"))
        tap("save-responsibility")

        XCTAssertEqual(app.staticTexts["next-turn-empty-dishwasher"].label, "Next turn: Nora")
        tap("skip-next-empty-dishwasher")
        XCTAssertEqual(app.staticTexts["next-turn-empty-dishwasher"].label, "Next turn: Alek")
        tap("make-available-empty-dishwasher")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'complete-empty-dishwasher-alek-'")).firstMatch.waitForExistence(timeout: 5))
        keepScreenshot("as-needed-alternating-active-owner")

        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()
        tap("chore-history-link")
        XCTAssertTrue(asNeededStateButton("state-empty-dishwasher-alek", state: "Unmarked")
            .waitForExistence(timeout: 5))
        XCTAssertFalse(asNeededStateButtons("state-empty-dishwasher-hanna").firstMatch.exists)
        launchBoundMember("alek")
        let alekOccurrence = asNeededStateButton("state-empty-dishwasher-alek", state: "Unmarked")
        XCTAssertTrue(alekOccurrence.waitForExistence(timeout: 5))
        XCTAssertFalse(asNeededStateButtons("state-empty-dishwasher-hanna").firstMatch.exists)
        alekOccurrence.tap()
        XCTAssertTrue(waitForLabel(app.staticTexts["full-status-empty-dishwasher"], containing: "Complete"))
        launchBoundMember("test-parent")

        tap("weekday-lists-link")
        tap("as-needed-chores")
        XCTAssertEqual(app.staticTexts["next-turn-empty-dishwasher"].label, "Next turn: Hanna")
        tap("make-available-empty-dishwasher")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'complete-empty-dishwasher-hanna-'")).firstMatch.waitForExistence(timeout: 5))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()
        tap("chore-history-link")
        XCTAssertTrue(asNeededStateButton("state-empty-dishwasher-hanna", state: "Unmarked")
            .waitForExistence(timeout: 5))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        tap("weekday-lists-link")
        tap("as-needed-chores")
        app.buttons["Manage Chore"].tap()
        app.buttons["Delete Chore"].tap()
        XCTAssertTrue(app.alerts["Delete \"Empty dishwasher\"?"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.alerts.staticTexts[
            "Deletion is immediate and cannot be undone. Already resolved history and allowance results are preserved."
        ].exists)
        app.alerts.buttons["Delete"].tap()
        XCTAssertFalse(app.staticTexts["Empty dishwasher"].waitForExistence(timeout: 2))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertFalse(app.staticTexts["Empty dishwasher"].exists)
        launchBoundMember("alek")
        XCTAssertFalse(app.staticTexts["Empty dishwasher"].exists)
        keepScreenshot("deleted-chore-removed-for-child")
    }

    func testParentChoosesAlternatingNotNeededRotationBehavior() {
        createFamily()
        addChild("Hanna")
        addChild("Alek")
        addChild("Nora")
        tap("setup-weekday-lists")
        tap("weekday-\(Calendar.current.component(.weekday, from: Date()))")
        tap("add-responsibility")
        fill("responsibility-title", with: "Set the table")
        tap("chore-requirement")
        tap("Alternate / take turns")
        app.switches["eligible-hanna"].switches.firstMatch.tap()
        app.switches["eligible-alek"].switches.firstMatch.tap()
        app.switches["eligible-nora"].switches.firstMatch.tap()
        tap("alternating-first-child")
        tap("Alek")
        tap("save-responsibility")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()
        tap("finish-setup")

        tap("chore-history-link")
        tap("not-needed-set-the-table")
        XCTAssertTrue(app.buttons["keep-turn"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["advance-rotation"].firstMatch.exists)
        app.buttons["keep-turn"].firstMatch.tap()
        XCTAssertTrue(waitForLabel(app.staticTexts["full-status-set-the-table"], containing: "Not needed today"))
        XCTAssertFalse(app.buttons["state-set-the-table-alek"].exists)
        keepScreenshot("alternating-not-needed-today")
        tap("restore-requirement-set-the-table")
        XCTAssertTrue(app.buttons["state-set-the-table-alek"].waitForExistence(timeout: 5))
        tap("state-set-the-table-alek")
        XCTAssertFalse(app.buttons["not-needed-set-the-table"].exists)
        launchBoundMember("alek")
        XCTAssertTrue(app.staticTexts["Set the table"].waitForExistence(timeout: 5))
    }

    func testManageFamilyUsesPullToRefreshWithoutDedicatedRefreshButton() {
        createFamily()
        addChild("Hanna")
        tap("finish-setup")
        tap("family-management")

        XCTAssertTrue(app.navigationBars["Manage Family"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Refresh Family"].exists)
        app.swipeDown()
        XCTAssertTrue(app.navigationBars["Manage Family"].exists)
        keepScreenshot("manage-family-pull-to-refresh")
    }

    func testWeeklyAllowanceProgressHistorySwipeBoundsAndRelaunch() throws {
        let pager = app.scrollViews["parent-weekly-pager"]
        reveal(pager)
        let previous = app.buttons["progress-previous-week"]
        let next = app.buttons["progress-next-week"]
        let current = app.buttons["progress-current-week"]
        func check(_ day: String, _ count: String) {
            let heading = screen("progress-week-\(day)")
            XCTAssertTrue(heading.waitForExistence(timeout: 3))
            XCTAssertGreaterThan(heading.frame.width, 0)
            XCTAssertGreaterThanOrEqual(heading.frame.minX, app.frame.minX)
            XCTAssertLessThanOrEqual(heading.frame.maxX, app.frame.maxX)
            XCTAssertEqual(screen("parent-weekly-progress-hanna").label, count)
        }
        check("2026-09-21", "0 of 2 required items accounted for this week")
        XCTAssertTrue(screen("progress-week-2026-09-21").label.contains("Current week"))
        XCTAssertTrue(screen("progress-week-2026-09-21").label.contains("Week of Sep 21, 2026 through Sep 27, 2026"))
        XCTAssertFalse(next.isEnabled)
        XCTAssertFalse(current.isEnabled)
        pager.swipeLeft()
        check("2026-09-21", "0 of 2 required items accounted for this week")
        pager.swipeRight()
        check("2026-09-14", "0 of 2 required items accounted for that week")
        XCTAssertTrue(screen("progress-week-2026-09-14").label.contains("Finished week"))
        XCTAssertTrue(screen("progress-week-2026-09-14").label.contains("Week of Sep 14, 2026 through Sep 20, 2026"))
        pager.swipeRight()
        check("2026-09-07", "1 of 2 required items accounted for that week")
        reveal(screen("parent-weekly-progress-hanna"))
        keepScreenshot("progress-history-previous-week")
        tap("parent-child-hanna")
        XCTAssertTrue(app.staticTexts["$12.34 weekly allowance"].waitForExistence(timeout: 5))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        reveal(pager)
        check("2026-09-07", "1 of 2 required items accounted for that week")
        for _ in 0..<4 { tap("progress-previous-week") }
        check("2026-08-10", "0 of 2 required items accounted for that week")
        XCTAssertFalse(previous.isEnabled)
        pager.swipeRight()
        check("2026-08-10", "0 of 2 required items accounted for that week")
        tap("progress-current-week")
        check("2026-09-21", "0 of 2 required items accounted for this week")
        pager.swipeRight()
        app.terminate()
        app.launchArguments.removeAll { $0 == "--ui-test-reset" }
        app.launch()
        reveal(pager)
        check("2026-09-21", "0 of 2 required items accounted for this week")
        keepScreenshot("progress-history-current-after-relaunch")
    }

    func testWeeklyAllowanceProgressHistoryLargeType() throws {
        reveal(app.buttons["progress-previous-week"])
        checkControls(["progress-previous-week", "progress-current-week", "progress-next-week"])
        XCTAssertLessThan(app.buttons["progress-current-week"].frame.height, app.frame.height / 3,
                          "The current-week label must wrap at words rather than form a tall column of letters.")
        app.buttons["progress-previous-week"].tap()
        let heading = screen("progress-week-2026-09-14")
        XCTAssertTrue(heading.waitForExistence(timeout: 3))
        reveal(heading)
        keepScreenshot("progress-history-largest-type")
        try app.performAccessibilityAudit(for: [.sufficientElementDescription, .textClipped])
    }

    func testWeeklyAllowancePolishAtLargeType() throws {
        let parentHeader = screen("parent-profile-header")
        XCTAssertTrue(parentHeader.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(parentHeader.frame.minX, app.frame.minX)
        XCTAssertLessThanOrEqual(parentHeader.frame.maxX, app.frame.maxX)
        keepScreenshot("ui-polish-parent-largest-text")

        tap("chore-history-link")
        let category = screen("category-water-plants")
        reveal(category)
        XCTAssertEqual(category.label, "Home")

        let stateMenu = app.buttons["state-menu-water-plants-alek"]
        reveal(stateMenu)
        XCTAssertGreaterThanOrEqual(stateMenu.frame.width, 44 - 0.01)
        XCTAssertGreaterThanOrEqual(stateMenu.frame.height, 44 - 0.01)
        keepScreenshot("ui-polish-chore-controls-largest-text")
        stateMenu.tap()
        XCTAssertTrue(app.buttons["Missed"].waitForExistence(timeout: 5))
        app.buttons["Missed"].tap()
        XCTAssertTrue(waitForLabel(app.buttons["state-water-plants-alek"], containing: "Missed"))
        app.navigationBars.buttons.element(boundBy: 0).tap()

        let parentProgress = screen("parent-weekly-progress-alek")
        reveal(parentProgress)
        XCTAssertTrue(parentProgress.label.contains("required items accounted for this week"))

        tap("parent-child-hanna")
        let details = app.buttons["weekly-progress-details"]
        reveal(details)
        details.tap()
        XCTAssertTrue(app.staticTexts.containing(
            NSPredicate(format: "label CONTAINS 'Weeks run Monday through Sunday'")
        ).firstMatch.waitForExistence(timeout: 5))
        app.navigationBars.buttons.element(boundBy: 0).tap()

        launchBoundMember("hanna")
        let childHeader = screen("child-profile-header")
        XCTAssertTrue(childHeader.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(childHeader.frame.minX, app.frame.minX)
        XCTAssertLessThanOrEqual(childHeader.frame.maxX, app.frame.maxX)
        keepScreenshot("ui-polish-parent-child-largest-text")
        try app.performAccessibilityAudit(for: [.sufficientElementDescription, .textClipped])
        relaunch(largeType: true)
        XCTAssertTrue(screen("child-home").waitForExistence(timeout: 8))
        launchBoundMember("test-parent")
        XCTAssertTrue(screen("parent-dashboard").waitForExistence(timeout: 5))

        relaunchWeekly(date: "2026-09-14T16:00:00Z", largeType: true)
        advanceWeeklyClock(to: "Next Tuesday", date: "2026-09-15T16:00:00Z")
        launchBoundMember("hanna")
        XCTAssertTrue(screen("child-home").waitForExistence(timeout: 5))
        launchBoundMember("alek")
        tap("view-weekly-summary")
        tap("weekly-item-2026-09-13-pack-school-bag")
        XCTAssertTrue(app.navigationBars["Day’s Items"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["state-pack-school-bag-alek"].exists)
        XCTAssertTrue(screen("completion-cutoff").exists)
        keepScreenshot("weekly-bound-child-keeps-advanced-date")
        launchBoundMember("test-parent")
        XCTAssertTrue(screen("parent-dashboard").waitForExistence(timeout: 5))
        tap("parent-child-alek")
        tap("previous-week")
        tap("weekly-item-2026-09-13-pack-school-bag")
        XCTAssertTrue(app.buttons["state-pack-school-bag-alek"].waitForExistence(timeout: 5))
        keepScreenshot("weekly-returning-parent-keeps-history-permissions")
    }

    func testWeeklyAllowanceHistoryGraceCelebrationAndRollover() throws {
        keepScreenshot("ui-polish-parent-today")
        tap("parent-child-hanna")
        tap("edit-allowance")
        fill("allowance-amount", with: "12.345")
        tap("save-allowance")
        XCTAssertTrue(app.alerts["Unable to Save"].waitForExistence(timeout: 5))
        tap("OK")
        replaceAmount("12.34")
        keepScreenshot("weekly-edit-fractional-allowance")
        tap("save-allowance")
        XCTAssertTrue(waitForLabel(screen("current-weekly-allowance-value"), containing: "$12.34"))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        tap("parent-child-alek")
        tap("edit-allowance")
        fill("allowance-amount", with: "4.50")
        tap("save-allowance")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        launchBoundMember("hanna")
        keepScreenshot("weekly-current-week-start")
        checkControls(["view-weekly-summary"])
        XCTAssertFalse(screen("week-celebration").exists)
        keepScreenshot("weekly-current-future-not-missed")
        advanceWeeklyClock(to: "Sunday", date: "2026-09-13T16:00:00Z")
        XCTAssertFalse(screen("week-celebration").exists)
        advanceWeeklyClock(to: "Next Monday", date: "2026-09-14T16:00:00Z")
        reveal(screen("parent-check-in"))
        keepScreenshot("weekly-finished-gentle-parent-reminder")
        tap("yesterday-items")
        tap("state-pack-school-bag-hanna")
        XCTAssertTrue(waitForLabel(app.buttons["state-pack-school-bag-hanna"], containing: "Done"))
        keepScreenshot("weekly-sunday-completed-during-monday-grace")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        reveal(screen("week-celebration"))
        XCTAssertTrue(app.staticTexts["Way to go!"].exists)
        keepScreenshot("weekly-earned-it-way-to-go")
        // A correction removes the accomplishment; restoring it cannot replay its receipt.
        tap("yesterday-items")
        tap("state-pack-school-bag-hanna")
        XCTAssertTrue(waitForLabel(app.buttons["state-pack-school-bag-hanna"], containing: "Missed"))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        reveal(screen("parent-check-in"))
        XCTAssertTrue(screen("parent-check-in").exists)
        XCTAssertFalse(screen("week-celebration").exists)
        XCTAssertFalse(screen("earned-it-badge").exists)
        keepScreenshot("weekly-correction-clears-accomplishment")
        tap("yesterday-items")
        tap("state-pack-school-bag-hanna")
        XCTAssertTrue(waitForLabel(app.buttons["state-pack-school-bag-hanna"], containing: "Done"))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        reveal(screen("earned-it-badge"))
        XCTAssertTrue(screen("earned-it-badge").exists)
        XCTAssertFalse(screen("week-celebration").exists)
        keepScreenshot("weekly-restored-accomplishment-without-replay")
        relaunchWeekly(date: "2026-09-14T16:00:00Z")
        XCTAssertFalse(screen("week-celebration").exists)
        reveal(screen("earned-it-badge"))
        keepScreenshot("weekly-badge-persists-without-replay")
        advanceWeeklyClock(to: "Next Tuesday", date: "2026-09-15T16:00:00Z")
        launchBoundMember("alek")
        tap("view-weekly-summary")
        XCTAssertTrue(app.navigationBars["Weekly History"].waitForExistence(timeout: 5))
        tap("weekly-item-2026-09-13-pack-school-bag")
        XCTAssertTrue(app.navigationBars["Day’s Items"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["state-pack-school-bag-alek"].exists)
        XCTAssertTrue(screen("completion-cutoff").exists)
        XCTAssertFalse(app.staticTexts["Tap a name to mark done or undo. Touch and hold for other states."].exists)
        keepScreenshot("weekly-child-locked-after-grace")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()
        launchBoundMember("test-parent")
        tap("parent-child-alek")
        tap("previous-week")
        keepScreenshot("weekly-parent-missing-items-and-dates")
        tap("weekly-item-2026-09-13-pack-school-bag")
        tap("state-pack-school-bag-alek")
        XCTAssertTrue(waitForLabel(app.buttons["state-pack-school-bag-alek"], containing: "Done"))
        keepScreenshot("weekly-parent-corrects-locked-sunday")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        tap("weekly-item-2026-09-07-water-plants")
        tap("state-water-plants-alek")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        reveal(screen("earned-it-badge"))
        keepScreenshot("weekly-corrected-parent-earned-outcome")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        tap("parent-child-hanna")
        tap("edit-allowance")
        replaceAmount("20.05")
        tap("save-allowance")
        tap("previous-week")
        XCTAssertTrue(app.staticTexts["$12.34 weekly allowance"].waitForExistence(timeout: 5))
        keepScreenshot("weekly-finished-amount-preserved-after-edit")
        relaunchWeekly(date: "2026-09-15T16:00:00Z", largeType: true)
        tap("parent-child-hanna")
        reveal(app.staticTexts["$20.05 weekly allowance"])
        keepScreenshot("weekly-current-largest-type")
        try app.performAccessibilityAudit(for: .sufficientElementDescription)
    }

    private func advanceWeeklyClock(to title: String, date: String) {
        tap("test-clock")
        // A presented native menu is outside the scrolling content bounds.
        let option = app.buttons[title]
        XCTAssertTrue(option.waitForExistence(timeout: 5))
        XCTAssertTrue(option.isHittable)
        option.tap()
        app.launchArguments.removeAll { $0.hasPrefix("--ui-test-date=") }
        app.launchArguments.append("--ui-test-date=\(date)")
    }

    private func replaceAmount(_ text: String) {
        let field = app.textFields["allowance-amount"]
        reveal(field)
        field.tap()
        let current = field.value as? String ?? ""
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count) + text)
    }

    private func relaunchWeekly(date: String, largeType: Bool = false, hideClock: Bool = false) {
        app.terminate()
        app.launchArguments = ["--ui-test-store", "--ui-test-weekly-fixture", "--ui-test-date=\(date)",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        if hideClock { app.launchArguments += ["--ui-test-hide-clock"] }
        if largeType { app.launchArguments += ["--ui-test-dark", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] }
        app.launch()
        XCTAssertTrue(screen("child-home").waitForExistence(timeout: 8) || screen("parent-dashboard").exists)
    }

    private func checkControls(_ identifiers: [String]) {
        for identifier in identifiers {
            let button = app.buttons[identifier]
            reveal(button)
            XCTAssertGreaterThanOrEqual(button.frame.width, 44 - 0.01)
            XCTAssertGreaterThanOrEqual(button.frame.height, 44 - 0.01)
            XCTAssertGreaterThanOrEqual(button.frame.minX, 0)
            XCTAssertLessThanOrEqual(button.frame.maxX, app.frame.width)
        }
    }

    private func checkDeletedChoreDailyOverview() throws {
        createFamily(name: "The Smiths", parent: "Alex Smith")
        addChild("Remy Smith")
        let weekday = Calendar.current.component(.weekday, from: Date())
        tap("setup-weekday-lists")
        tap("weekday-\(weekday)")
        for title in ["Pack school bag", "Water plants"] {
            tap("add-responsibility")
            fill("responsibility-title", with: title)
            tap("save-responsibility")
        }
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()
        tap("finish-setup")
        tap("chore-history-link")
        tap("state-pack-school-bag-remy-smith")
        tap("state-menu-water-plants-remy-smith")
        app.buttons["Missed"].tap()
        XCTAssertTrue(waitForLabel(app.buttons["state-water-plants-remy-smith"], containing: "Missed"))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        reveal(app.staticTexts["1 of 2 chores accounted for"])
        XCTAssertTrue(app.staticTexts["1 of 2 chores accounted for"].exists)

        for title in ["Pack school bag", "Water plants"] {
            tap("weekday-lists-link")
            tap("weekday-\(weekday)")
            app.buttons["Delete Chore"].firstMatch.tap()
            let alert = app.alerts["Delete \"\(title)\"?"]
            XCTAssertTrue(alert.waitForExistence(timeout: 5))
            alert.buttons["Delete"].tap()
            app.navigationBars.buttons.element(boundBy: 0).tap()
            app.navigationBars.buttons.element(boundBy: 0).tap()
            if title == "Pack school bag" {
                XCTAssertTrue(app.staticTexts["0 of 1 chores accounted for"].exists)
                XCTAssertTrue(screen("parent-profile-header").exists)
            }
        }
        let emptyList = screen("outstanding-empty")
        reveal(emptyList)
        XCTAssertTrue(emptyList.exists)
        app.scrollViews.firstMatch.swipeDown()
        keepScreenshot("qa-deleted-chores-empty-dashboard")
        XCTAssertTrue(screen("parent-profile-header").exists)
        XCTAssertTrue(app.staticTexts["No chores expected for this day."].exists)
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == 'daily-overview' AND label == %@", "0 of 0 accounted for"
        )).firstMatch.exists)
        try app.performAccessibilityAudit(for: [.sufficientElementDescription, .textClipped])
        tap("parent-child-remy-smith")
        reveal(screen("parent-weekly-count"))
        XCTAssertEqual(screen("parent-weekly-count").label, "1 of 2 required items accounted for this week")
        XCTAssertTrue(app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH 'weekly-item-' AND identifier ENDSWITH '-water-plants'"
        )).firstMatch.exists)
    }

    func testFamilyPolishBonusNudgeSwapAndPersistence() throws {
        app.terminate()
        app.launchArguments = ["--ui-test-store", "--ui-test-reset", "--ui-test-weekly-fixture", "--ui-test-family-polish",
                               "--ui-test-hide-clock", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        XCTAssertTrue(screen("parent-dashboard").waitForExistence(timeout: 8))
        tap("chore-history-link")
        tap("nudge-team-dishes")
        XCTAssertEqual(app.buttons["nudge-team-dishes"].label, "Nudge again soon")
        XCTAssertFalse(app.buttons["nudge-team-dishes"].isEnabled)
        tap("nudge-feed-fish")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        tap("parent-child-hanna")
        tap("edit-allowance")
        fill("allowance-amount", with: "12.34")
        tap("save-allowance")
        let awardButton = app.buttons["award-bonus"]
        XCTAssertTrue(awardButton.waitForExistence(timeout: 5))
        reveal(awardButton)
        XCTAssertGreaterThanOrEqual(awardButton.frame.width, 44)
        XCTAssertGreaterThanOrEqual(awardButton.frame.height, 44)
        tap("award-bonus")
        fill("bonus-amount", with: "3.50")
        fill("bonus-note", with: "Helping the team")
        tap("save-bonus")
        reveal(screen("weekly-bonus-USD"))
        XCTAssertTrue(screen("weekly-bonus-USD").label.contains("+$3.50 bonus this week"))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "$15.84 weekly allowance")).firstMatch.exists)
        reveal(screen("bonus-history"))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Helping the team")).firstMatch.exists)
        keepScreenshot("family-polish-parent-bonus-history")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        launchBoundMember("hanna")
        XCTAssertFalse(app.buttons["family-management"].exists)
        tap("request-swap-team-dishes")
        tap("Ask Alek")
        tap("Send Swap Request")
        XCTAssertTrue(app.buttons["cancel-swap-request"].waitForExistence(timeout: 5))
        app.terminate()
        app.launchArguments.removeAll { $0 == "--ui-test-reset" }
        app.launch()
        XCTAssertTrue(app.buttons["cancel-swap-request"].waitForExistence(timeout: 5))
        launchBoundMember("alek")
        tap("family-activity-button")
        keepScreenshot("family-polish-pending-exchange")
        tap("accept-swap")
        XCTAssertFalse(app.buttons["accept-swap"].exists)
        XCTAssertFalse(app.staticTexts["Punt Stats"].exists)
        keepScreenshot("family-polish-accepted-exchange")
        tap("Done")
        tap("state-team-dishes-alek")
        XCTAssertTrue(waitForLabel(app.buttons["state-team-dishes-alek"], containing: "Done"))
        app.terminate()
        app.launch()
        XCTAssertTrue(waitForLabel(app.buttons["state-team-dishes-alek"], containing: "Done"))
        launchBoundMember("hanna")
        tap("view-weekly-summary")
        reveal(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Helping the team")).firstMatch)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Helping the team")).firstMatch.exists)
        keepScreenshot("family-polish-child-bonus-history")
        try app.performAccessibilityAudit(for: .sufficientElementDescription)
    }

    func testFamilyPolishVisualHierarchyAndLargeType() throws {
        func launch(member: String, accessible: Bool = false, reset: Bool = false) {
            app.terminate()
            app.launchArguments = ["--ui-test-store", "--marketing-demo", "--marketing-member=\(member)",
                                   "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
            if reset { app.launchArguments.append("--ui-test-reset") }
            if accessible {
                app.launchArguments += ["--ui-test-dark", "--ui-test-reduce-motion",
                    "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
            }
            app.launch()
            XCTAssertTrue(screen(member == "alex-smith" ? "parent-dashboard" : "child-home").waitForExistence(timeout: 8))
        }
        launch(member: "alex-smith", reset: true)
        XCTAssertFalse(app.staticTexts["A little teamwork. A little more together."].exists)
        XCTAssertTrue(screen("parent-profile-header").label.contains("The Smiths"))
        keepScreenshot("family-polish-parent-light")
        try app.performAccessibilityAudit(for: [.sufficientElementDescription, .textClipped])
        tap("parent-child-remy-smith")
        checkControls(["award-bonus"])
        XCTAssertTrue(app.buttons["award-bonus"].isHittable)
        keepScreenshot("family-polish-bonus-placement-light")
        try app.performAccessibilityAudit(for: [.sufficientElementDescription, .textClipped])
        launch(member: "remy-smith")
        XCTAssertTrue(app.buttons["state-pack-your-school-bag-remy-smith"].isHittable)
        keepScreenshot("family-polish-child-light")
        try app.performAccessibilityAudit(for: [.sufficientElementDescription, .textClipped])
        launch(member: "alex-smith", accessible: true)
        keepScreenshot("family-polish-parent-dark-largest-type")
        tap("chore-history-link")
        reveal(app.buttons["state-pack-your-school-bag-remy-smith"])
        checkControls(["state-pack-your-school-bag-remy-smith", "nudge-pack-your-school-bag"])
        try app.performAccessibilityAudit(for: [.sufficientElementDescription, .textClipped])
        app.navigationBars.buttons.element(boundBy: 0).tap()
        tap("parent-child-remy-smith")
        checkControls(["award-bonus"])
        XCTAssertTrue(app.buttons["award-bonus"].isHittable)
        keepScreenshot("family-polish-bonus-placement-dark-largest-type")
        tap("award-bonus")
        XCTAssertTrue(app.navigationBars["Award a Bonus"].waitForExistence(timeout: 5))
        reveal(app.textFields["bonus-amount"])
        XCTAssertTrue(app.textFields["bonus-amount"].isHittable)
        keepScreenshot("family-polish-bonus-form-largest-type")
        launch(member: "remy-smith", accessible: true)
        keepScreenshot("family-polish-child-dark-largest-type")
        reveal(app.buttons["state-pack-your-school-bag-remy-smith"])
        try app.performAccessibilityAudit(for: [.sufficientElementDescription, .textClipped])
    }

    private func createFamily(name: String = "Test Family", parent: String = "Test Parent") {
        tap("create-family")
        fill("family-name", with: name)
        fill("parent-name", with: parent)
        tap("save-family")
        XCTAssertTrue(app.navigationBars["Family Setup"].waitForExistence(timeout: 5))
    }

    private func addChild(_ name: String) {
        tap("setup-add-child")
        fill("family-display-name", with: name)
        tap("save-family-user")
        let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: app.textFields["family-display-name"])
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed)
        if app.buttons["connect-child-later"].waitForExistence(timeout: 2) { tap("connect-child-later") }
    }

    private func fill(_ identifier: String, with text: String) {
        let field = app.textFields[identifier]
        reveal(field)
        field.tap()
        field.typeText(text)
        if app.keyboards.buttons["Return"].exists { app.keyboards.buttons["Return"].tap() }
    }

    private func replaceText(_ identifier: String, with text: String) {
        let field = app.textFields[identifier]
        reveal(field)
        field.tap()
        let current = field.value as? String ?? ""
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count) + text)
        if app.keyboards.buttons["Return"].exists { app.keyboards.buttons["Return"].tap() }
    }

    private func assertFinishDeletingAction() {
        XCTAssertTrue(screen("parent-dashboard").waitForExistence(timeout: 8))
        XCTAssertFalse(app.alerts["Unable to Update"].exists)
        tap("family-management")
        tap("household-settings")
        let finish = app.buttons["delete-all-data"]
        reveal(finish)
        XCTAssertEqual(finish.label, "Finish Deleting")
        XCTAssertTrue(finish.isEnabled)
        XCTAssertTrue(finish.isHittable)
        XCTAssertGreaterThanOrEqual(finish.frame.height, 44 - 0.01)
        finish.tap()
        let alert = app.alerts["Finish Deleting?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.buttons["Finish Deleting"].exists)
        XCTAssertTrue(alert.staticTexts.containing(NSPredicate(
            format: "label CONTAINS 'continues the deletion already started for this family'"
        )).firstMatch.exists)
        alert.buttons["Cancel"].tap()
    }

    private func launchBoundMember(_ slug: String) {
        app.terminate()
        app.launchArguments.removeAll { $0 == "--ui-test-reset" || $0.hasPrefix("--ui-test-bound-member=") }
        app.launchArguments.append("--ui-test-bound-member=\(slug)")
        app.launch()
        XCTAssertFalse(app.buttons["switch-user"].exists)
        XCTAssertFalse(screen("profile-selection").exists)
    }

    private func relaunch(largeType: Bool = false) {
        app.terminate()
        app.launchArguments = ["--ui-test-store"]
        if largeType { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] }
        app.launch()
    }

    private func tap(_ identifier: String) {
        let element = app.buttons[identifier]
        _ = element.waitForExistence(timeout: 5)
        // Wait before classifying a newly pushed toolbar. iOS can expose its floating
        // buttons outside the navigation bar subtree while the transition settles.
        let bar = app.navigationBars.firstMatch
        let isTopBarControl = element.exists && bar.exists && element.isHittable
            && element.frame.minY >= bar.frame.minY - 1 && element.frame.maxY <= bar.frame.maxY + 1
        if identifier != "test-clock" && !isTopBarControl && !app.navigationBars.buttons[identifier].exists {
            reveal(element)
        }
        XCTAssertTrue(element.exists)
        element.tap()
    }

    private func asNeededStateElement(_ identifierPrefix: String, state: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "\(identifierPrefix)-", state
        )).firstMatch
    }

    private func asNeededStateButtons(_ identifierPrefix: String) -> XCUIElementQuery {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "\(identifierPrefix)-"))
    }

    private func asNeededStateButton(_ identifierPrefix: String, state: String) -> XCUIElement {
        asNeededStateButtons(identifierPrefix)
            .matching(NSPredicate(format: "label CONTAINS %@", state))
            .firstMatch
    }

    private func reveal(_ element: XCUIElement) {
        _ = element.waitForExistence(timeout: 2)
        // SwiftUI can report a link as hittable while it is covered by an inset or bar.
        // Scroll its center into the content area before synthesizing the tap.
        func contentTop() -> CGFloat {
            let navigationBar = app.navigationBars.firstMatch
            return navigationBar.exists ? navigationBar.frame.maxY + 8 : app.frame.minY + 8
        }
        func safelyVisible() -> Bool {
            guard element.exists, element.isHittable else { return false }
            let top = contentTop()
            let bottom = app.frame.maxY - 36
            return element.frame.midY > top && element.frame.midY < bottom
        }
        let scroll: XCUIElement
        // An iPad sheet can leave its dimmed page in the accessibility tree.
        // Prefer the foreground form so gestures scroll the presented content.
        if let form = app.collectionViews.allElementsBoundByIndex.last(where: { $0.isHittable }) {
            scroll = form
        } else if let table = app.tables.allElementsBoundByIndex.last(where: { $0.isHittable }) {
            scroll = table
        } else if let content = app.scrollViews.allElementsBoundByIndex.last(where: { $0.isHittable }) {
            scroll = content
        } else {
            scroll = app
        }
        // Forms virtualize distant cells. Search enough content at accessibility text sizes
        // before reversing direction; once mounted, the element's frame directs each drag.
        for index in 0..<80 {
            if safelyVisible() { break }
            let top = contentTop()
            let bottom = app.frame.maxY - 36
            let center = (top + bottom) / 2
            let targetY = element.exists && !element.frame.isEmpty
                ? element.frame.midY : (index < 40 ? bottom + 160 : top - 160)
            let distance = min(160, max(-160, targetY - center))
            let start = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0))
                .withOffset(CGVector(dx: 0, dy: center - scroll.frame.minY))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -distance)),
                        withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        XCTAssertTrue(element.exists)
        XCTAssertTrue(safelyVisible(), "Target \(element.identifier), frame \(element.frame), navigation bar \(app.navigationBars.firstMatch.frame)")
    }

    private func waitForLabel(_ element: XCUIElement, containing text: String) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", text), object: element)
        return XCTWaiter.wait(for: [expectation], timeout: 3) == .completed
    }

    private func screen(_ identifier: String) -> XCUIElement { app.descendants(matching: .any)[identifier] }
    private func keepScreenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
