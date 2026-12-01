PLATFORM_IOS = iOS Simulator,name=iPad mini (A20 Pro)
IOS_SIM = 4DF1AA75-A2F8-4E1A-AF15-154F8671CBBC
PLATFORM_MACOS = macOS
SCHEME = DSPHeaders
XCCOV = xcrun xccov view --report --only-targets
WORKSPACE = $(PWD)/.workspace
BUILD_FLAGS = -skipMacroValidation \
	      -skipPackagePluginValidation \
	      -enableCodeCoverage YES \
	      -collect-test-diagnostics never \
	      -scheme $(SCHEME) \
	      -clonedSourcePackagesDirPath "$(WORKSPACE)"

ifeq ($(GITHUB_ENV),)
XCB = | xcbeautify --renderer github-actions
endif

default: report

report: percentage-iOS percentage-macOS
	@if [[ -n "$$GITHUB_ENV" ]]; then \
          echo "PERCENTAGE=$$(< coverage/percentage_macOS.txt)" >> $$GITHUB_ENV; \
	fi

percentage-iOS: coverage-iOS
	awk '/ DSPHeaders / { print $$4 }' coverage/coverage_iOS.txt > coverage/percentage_iOS.txt
	echo "iOS Coverage Pct:"
	cat coverage/percentage_iOS.txt

percentage-macOS: coverage-macOS
	awk '/ DSPHeaders / { print $$4 }' coverage/coverage_macOS.txt > coverage/percentage_macOS.txt
	echo "macOS Coverage Pct:"
	cat coverage/percentage_macOS.txt

coverage-iOS: test-iOS
	-mkdir coverage
	cp -r $(PWD)/.DerivedData-iOS/Logs/Test/*.xcresult coverage/iOS.xcresult
	$(XCCOV) $(PWD)/.DerivedData-iOS/Logs/Test/*.xcresult > coverage/coverage_iOS.txt
	echo "iOS Coverage:"
	cat coverage/coverage_iOS.txt

coverage-macOS: test-macOS
	-mkdir coverage
	cp -r $(PWD)/.DerivedData-macOS/Logs/Test/*.xcresult coverage/macOS.xcresult
	$(XCCOV) $(PWD)/.DerivedData-macOS/Logs/Test/*.xcresult > coverage/coverage_macOS.txt
	echo "macOS Coverage:"
	cat coverage/coverage_macOS.txt

test-iOS: clean
	rm -rf "$(PWD)/.DerivedData-iOS"
	USE_UNSAFE_FLAGS="1" set -o pipefail && xcodebuild test \
		$(BUILD_FLAGS) \
		-derivedDataPath "$(PWD)/.DerivedData-iOS" \
		-destination platform="$(PLATFORM_IOS)" \
		$(XCB)

test-macOS:
	rm -rf "$(PWD)/.DerivedData-macOS"
	USE_UNSAFE_FLAGS="1" xcodebuild test \
		$(BUILD_FLAGS) \
		-derivedDataPath "$(PWD)/.DerivedData-macOS" \
		-destination platform="$(PLATFORM_MACOS)" \
		$(XCB)

.PHONY: report test-iOS test-macOS coverage-iOS coverage-macOS coverage-iOS percentage-macOS percentage-iOS

clean:
	-rm -rf $(PWD)/.DerivedData-* "$(WORKSPACE)" coverage
