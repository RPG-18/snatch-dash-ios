.DEFAULT_GOAL := check
.DELETE_ON_ERROR:

SWIFTLINT_VERSION := 0.65.1
SWIFTLINT_SHA256 := c1e429b0599cf1b516f369a2d9ec04eaf0e436f3c12b637df8851fa52ff694d0
SWIFTLINT_DIR := .build/tools/swiftlint/$(SWIFTLINT_VERSION)
SWIFTLINT := $(SWIFTLINT_DIR)/swiftlint
SWIFT_FORMAT_VERSION := 6.4.4
SWIFT_DIRS := $(wildcard SnatchDash SnatchDashTests SnatchDashUITests)
TEST_DESTINATION ?= platform=iOS Simulator,name=iPhone 17

.PHONY: tools check-tools check-format-tool lint format-check format check build test ci video-smoke

tools: $(SWIFTLINT)

$(SWIFTLINT): Makefile
	mkdir -p "$(SWIFTLINT_DIR)"
	curl --fail --location --silent --show-error "https://github.com/realm/SwiftLint/releases/download/$(SWIFTLINT_VERSION)/portable_swiftlint.zip" -o "$(SWIFTLINT_DIR)/download.zip"
	printf '%s  %s\n' "$(SWIFTLINT_SHA256)" "$(SWIFTLINT_DIR)/download.zip" | shasum -a 256 --check --status
	ditto -x -k "$(SWIFTLINT_DIR)/download.zip" "$(SWIFTLINT_DIR)"
	rm "$(SWIFTLINT_DIR)/download.zip"
	touch "$(SWIFTLINT)"

check-tools: tools
	@test "$$($(SWIFTLINT) version)" = "$(SWIFTLINT_VERSION)" || { echo "SwiftLint version mismatch; remove $(SWIFTLINT_DIR) and run make tools." >&2; exit 1; }

check-format-tool:
	@test "$$(xcrun swift format --version)" = "$(SWIFT_FORMAT_VERSION)" || { echo "Expected swift-format $(SWIFT_FORMAT_VERSION) from Xcode 27.2. Select the matching Xcode with DEVELOPER_DIR." >&2; exit 1; }

lint: check-tools
	$(SWIFTLINT) lint --config .swiftlint.yml --strict --no-cache

format-check: check-format-tool
	xcrun swift format lint --configuration .swift-format --recursive --strict $(SWIFT_DIRS)

format: check-format-tool
	xcrun swift format format --configuration .swift-format --recursive --in-place $(SWIFT_DIRS)

check: format-check lint

build:
	xcodebuild -quiet -project SnatchDash.xcodeproj -scheme SnatchDash -configuration Debug -destination 'generic/platform=iOS Simulator' -derivedDataPath build CODE_SIGNING_ALLOWED=NO SWIFT_TREAT_WARNINGS_AS_ERRORS=YES build

test:
	xcodebuild -quiet -project SnatchDash.xcodeproj -scheme SnatchDash -configuration Debug -destination '$(TEST_DESTINATION)' -derivedDataPath build CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- SWIFT_TREAT_WARNINGS_AS_ERRORS=YES test

# Keep checks ahead of the build even when make is invoked with -j.
ci: check
	$(MAKE) build
	$(MAKE) test

# Native macOS diagnostic: actual encoder, app-owned connection, K1G and loopback RTP.
# It does not exercise iOS Wi-Fi permissions, broadcast or the physical dash.
video-smoke:
	mkdir -p .build
	xcrun swiftc -swift-version 6 -warnings-as-errors -parse-as-library \
		SnatchDash/Video/*.swift \
		SnatchDash/Networking/DashConnection.swift SnatchDash/Networking/DashWiFiError.swift \
		SnatchDash/Networking/DashTrafficGate.swift SnatchDash/Networking/DashTiming.swift \
		SnatchDash/Networking/Protocol/*.swift SnatchDash/Networking/Session/*.swift \
		SnatchDash/Networking/Video/*.swift SnatchDash/Networking/Transport/*.swift \
		tools/VideoSmoke.swift -o .build/video-smoke
	.build/video-smoke
