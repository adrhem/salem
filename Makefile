# Day-to-day commands. `make` lists them; recipes run in /bin/sh, whatever your shell is.
# Override variables per call, e.g. `make run SIM="iPhone 18 Pro Max"` or `make test FILTER=SalemCoreTests`.

SIM ?= iPhone 18 Pro
FILTER ?=
MUSIC ?=
# UDID of the first physical device CoreDevice knows about (USB or Wi-Fi); `xcrun devicectl list devices` lists them.
DEVICE ?= $(shell xcrun devicectl list devices --filter "Reality = 'physical'" --hide-default-columns --columns Identifier --hide-headers 2>/dev/null | awk 'NR == 1 {print $$1}')
XCODEBUILD_BASE = xcodebuild -project Salem.xcodeproj -scheme Salem -derivedDataPath build
XCODEBUILD = $(XCODEBUILD_BASE) -destination 'platform=iOS Simulator,name=$(SIM)'
APP = build/Build/Products/Debug-iphonesimulator/Salem.app
DEVICE_APP = build/Build/Products/Debug-iphoneos/Salem.app
BUNDLE_ID = /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier'

.DEFAULT_GOAL := help
.PHONY: help generate test build test-sim run sim-music device hooks format lint check lsp clean

help: ## List the targets
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*## "} {printf "  %-10s %s\n", $$1, $$2}'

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
	xcrun simctl launch '$(SIM)' "$$($(BUNDLE_ID) $(APP)/Info.plist)"

sim-music: ## Copy a folder into the app's Documents on the simulator; needs `make run` first (MUSIC=<folder>)
# A quoted ~ reaches make unexpanded, so expand a leading ~/ here. Strip a trailing slash: BSD cp would copy
# the folder's contents instead of the folder.
	@src="$(MUSIC)"; case "$$src" in "~/"*) src="$$HOME/$${src#??}" ;; esac; src="$${src%/}"; \
	test -d "$$src" || { echo "Not a folder: '$$src'. Pass MUSIC=<folder>, e.g. MUSIC=\"\$$HOME/Music/Some Album\""; exit 1; }; \
	docs="$$(xcrun simctl get_app_container '$(SIM)' "$$($(BUNDLE_ID) $(APP)/Info.plist)" data)/Documents" && \
	cp -R "$$src" "$$docs/" && echo "Copied '$$src' into $$docs"

device: generate ## Build, install and launch on a connected iPhone (DEVICE=<UDID>)
	@test -n "$(DEVICE)" || { echo 'No physical device found: connect and unlock the iPhone, or pass DEVICE=<UDID>.'; exit 1; }
# With the Xcode account, xcodebuild registers the device and creates the certificate and profile on first use.
	$(XCODEBUILD_BASE) -destination 'platform=iOS,id=$(DEVICE)' -allowProvisioningUpdates -allowProvisioningDeviceRegistration build
	xcrun devicectl device install app --device '$(DEVICE)' $(DEVICE_APP)
	xcrun devicectl device process launch --device '$(DEVICE)' "$$($(BUNDLE_ID) $(DEVICE_APP)/Info.plist)"

hooks: ## Use the repo's git hooks (.githooks: lint + test before every push)
	git config core.hooksPath .githooks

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
