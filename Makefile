.DEFAULT_GOAL := check
.DELETE_ON_ERROR:

SWIFTLINT_VERSION := 0.65.1
SWIFTLINT_SHA256 := c1e429b0599cf1b516f369a2d9ec04eaf0e436f3c12b637df8851fa52ff694d0
SWIFTLINT_DIR := .build/tools/swiftlint/$(SWIFTLINT_VERSION)
SWIFTLINT := $(SWIFTLINT_DIR)/swiftlint
SWIFT_FORMAT_VERSION := 6.4.4
SWIFT_DIRS := $(wildcard SnatchDash SnatchDashTests SnatchDashUITests)
TEST_DESTINATION ?= platform=iOS Simulator,name=iPhone 17
THORMAP_ARCHIVE ?= ../ThorMap/build/packages/ThorMapKit.zip
THORMAP_REVISION := 2ce337c930803f9b003dc49b90640f55078a96ce
THORMAP_SHA256 := b5c3f6e052cd2ab233af3266be88124381855b93f9479d9289c967da2a2255a3
THORMAP_DIR := .build/thormap/2ce337c/ThorMapKit
XCODE_TEST = xcodebuild -quiet -project SnatchDash.xcodeproj -scheme SnatchDash -configuration Debug -destination '$(TEST_DESTINATION)' -derivedDataPath build CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- SWIFT_TREAT_WARNINGS_AS_ERRORS=YES

.PHONY: tools check-tools check-format-tool lint format-check format check thormap build test coverage ci video-smoke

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

thormap: $(THORMAP_DIR)/Package.swift

$(THORMAP_DIR)/Package.swift:
	@test -f "$(THORMAP_ARCHIVE)" || { echo "ThorMapKit.zip not found; set THORMAP_ARCHIVE to the pinned SDK archive (see README)." >&2; exit 1; }
	@printf '%s  %s\n' "$(THORMAP_SHA256)" "$(THORMAP_ARCHIVE)" | shasum -a 256 --check --status || { echo "Unexpected SHA-256 for ThorMapKit.zip; use the pinned archive." >&2; exit 1; }
	@set -eu; \
	  parent="$(dir $(THORMAP_DIR))"; \
	  mkdir -p "$$parent"; \
	  stage=$$(mktemp -d "$$parent.stage.XXXXXX"); \
	  trap 'rm -rf "$$stage"' EXIT; \
	  unzip -q "$(THORMAP_ARCHIVE)" -d "$$stage"; \
	  sdk="$$stage/ThorMapKit"; \
	  test "$$(cat "$$sdk/REVISION")" = "$(THORMAP_REVISION)"; \
	  test -f "$$sdk/Package.swift"; \
	  if test -e "$(THORMAP_DIR)" || test -L "$(THORMAP_DIR)"; then \
	    echo "ThorMapKit destination already exists; refusing nested install." >&2; exit 1; \
	  fi; \
	  mv "$$sdk" "$(THORMAP_DIR)"

build: thormap
	xcodebuild -quiet -project SnatchDash.xcodeproj -scheme SnatchDash -configuration Debug -destination 'generic/platform=iOS Simulator' -derivedDataPath build CODE_SIGNING_ALLOWED=NO SWIFT_TREAT_WARNINGS_AS_ERRORS=YES build

test: thormap
	$(XCODE_TEST) $(TEST_ARGS) test

coverage: thormap
	@set -eu; \
	  set -- $(TEST_ARGS); \
	  partial=no; for arg do case "$$arg" in \
	    -only-testing|-only-testing:*|-skip-testing|-skip-testing:*|-only-test-configuration|-skip-test-configuration) partial=yes;; \
	  esac; done; \
	  mkdir -p build/coverage; \
	  run=$$(mktemp -d build/coverage/run.XXXXXX); \
	  result="$$run/SnatchDash.xcresult"; \
	  printf 'Result bundle: %s\n' "$$result"; \
	  $(XCODE_TEST) "$$@" -enableCodeCoverage YES -resultBundlePath "$$result" test; \
	  xcrun xccov view --report --only-targets "$$result"; \
	  if [ "$$partial" = yes ]; then \
	    printf '%s\n' 'Partial test run: coverage threshold not applied'; \
	  else \
	    xcrun xccov view --report --json "$$result" > "$$run/coverage.json"; \
	    jq -ers -f tools/check-coverage.jq < "$$run/coverage.json"; \
	  fi

# Keep checks ahead of the build even when make is invoked with -j.
ci: check
	$(MAKE) build
	$(MAKE) coverage TEST_ARGS=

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
