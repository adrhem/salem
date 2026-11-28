# Day-to-day commands. `make` lists them; recipes run in /bin/sh, whatever your shell is.
# Override variables per call, e.g. `make run SIM="iPhone 18 Pro Max"` or `make test FILTER=SalemCoreTests`.

SIM ?= iPhone 18 Pro
FILTER ?=
XCODEBUILD = xcodebuild -project Salem.xcodeproj -scheme Salem -destination 'platform=iOS Simulator,name=$(SIM)' -derivedDataPath build
APP = build/Build/Products/Debug-iphonesimulator/Salem.app

.DEFAULT_GOAL := help
.PHONY: help generate test build test-sim run format lint check lsp clean

help: ## List the targets
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*## "} {printf "  %-9s %s\n", $$1, $$2}'

generate: ## Regenerate Salem.xcodeproj from project.yml
	xcodegen --quiet

test: ## SalemKit tests on macOS, no simulator (FILTER=<target, suite or test>)
	swift test --package-path Packages/SalemKit $(if $(FILTER),--filter $(FILTER))

build: generate ## Build the app for the simulator (SIM=<device name>)
	$(XCODEBUILD) build

test-sim: generate ## SalemKit tests on the iOS simulator (the Salem scheme's test action)
	$(XCODEBUILD) test

run: build ## Build, then install and launch on the simulator
	xcrun simctl bootstatus '$(SIM)' -b
# DeviceHub (Simulator.app before Xcode 27) shows the window; it is optional, a headless simulator runs the app too.
	-open -a DeviceHub
	xcrun simctl install '$(SIM)' $(APP)
	xcrun simctl launch '$(SIM)' "$$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' $(APP)/Info.plist)"

format: ## Format Swift sources in place
	swift format --in-place --recursive Salem Packages/SalemKit

lint: ## Lint Swift sources; fails on any warning
	swift format lint --strict --recursive Salem Packages/SalemKit

check: lint test test-sim ## Everything a step must pass before a commit

lsp: build ## Point SourceKit-LSP at the app build (then: Swift: Restart LSP Server)
	xcode-build-server config -project Salem.xcodeproj -scheme Salem --build_root '$(CURDIR)/build'
	mv buildServer.json Salem/

clean: ## Delete build products (build/ and the package's .build/)
	rm -rf build Packages/SalemKit/.build
