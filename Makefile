# Day-to-day commands. `make` lists them; recipes run in /bin/sh, whatever your shell is.
# Override variables per call, e.g. `make run SIM="iPhone 18 Pro Max"` or `make test FILTER=SalemCoreTests`.

SIM ?= iPhone 18 Pro
FILTER ?=
SCHEME ?= Salem
# UDID of the first physical device CoreDevice knows about (USB or Wi-Fi); `xcrun devicectl list devices` lists them.
DEVICE ?= $(shell xcrun devicectl list devices --filter "Reality = 'physical'" --hide-default-columns --columns Identifier --hide-headers 2>/dev/null | awk 'NR == 1 {print $$1}')
XCODEBUILD_BASE = xcodebuild -project Salem.xcodeproj -scheme $(SCHEME) -derivedDataPath build
XCODEBUILD = $(XCODEBUILD_BASE) -destination 'platform=iOS Simulator,name=$(SIM)'
APP = build/Build/Products/Debug-iphonesimulator/$(SCHEME).app
DEVICE_APP = build/Build/Products/Debug-iphoneos/$(SCHEME).app
BUNDLE_ID = /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier'

.DEFAULT_GOAL := help
.PHONY: help generate test build test-sim run device spike-media spike-push hooks format lint check lsp clean

help: ## List the targets
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*## "} {printf "  %-11s %s\n", $$1, $$2}'

generate: ## Regenerate Salem.xcodeproj from project.yml
	xcodegen --quiet

test: ## SalemKit tests on macOS, no simulator (FILTER=<target, suite or test>)
	swift test --package-path Packages/SalemKit $(if $(FILTER),--filter $(FILTER))

build: generate ## Build the app for the simulator (SIM=<device name>, SCHEME=SalemSpike for the D2 spike)
	$(XCODEBUILD) build

test-sim: generate ## SalemKit tests on the iOS simulator (the Salem scheme's test action)
	$(XCODEBUILD) test

run: build ## Build, then install and launch on the simulator
	xcrun simctl bootstatus '$(SIM)' -b
# DeviceHub (Simulator.app before Xcode 27) shows the window; it is optional, a headless simulator runs the app too.
	-open -a DeviceHub
	xcrun simctl install '$(SIM)' $(APP)
	xcrun simctl launch '$(SIM)' "$$($(BUNDLE_ID) $(APP)/Info.plist)"

device: generate ## Build, install and launch on a connected iPhone (DEVICE=<UDID>)
	@test -n "$(DEVICE)" || { echo 'No physical device found: connect and unlock the iPhone, or pass DEVICE=<UDID>.'; exit 1; }
# With the Xcode account, xcodebuild registers the device and creates the certificate and profile on first use.
	$(XCODEBUILD_BASE) -destination 'platform=iOS,id=$(DEVICE)' -allowProvisioningUpdates -allowProvisioningDeviceRegistration build
	xcrun devicectl device install app --device '$(DEVICE)' $(DEVICE_APP)
	xcrun devicectl device process launch --device '$(DEVICE)' "$$($(BUNDLE_ID) $(DEVICE_APP)/Info.plist)"

# Throwaway D2 spike (docs/plan.md): removed with Spikes/ when Phase 1 ends.
SPIKE_MEDIA = TestMedia/spike

spike-media: ## D2 spike: generate the FLAC test tones into TestMedia/spike (gitignored)
	swift -O Spikes/make-spike-media.swift $(SPIKE_MEDIA)
# Controls for the seek test, same audio: with a SEEKTABLE every 10 s (brew install flac), and remuxed into MP4 (ffmpeg).
	cp $(SPIKE_MEDIA)/seek/position-61min.flac $(SPIKE_MEDIA)/seek/position-61min-seektable.flac
	metaflac --add-seekpoint=10s $(SPIKE_MEDIA)/seek/position-61min-seektable.flac
	ffmpeg -v error -y -i $(SPIKE_MEDIA)/seek/position-61min.flac -c:a copy -f mp4 $(SPIKE_MEDIA)/seek/position-61min-flac-in-mp4.m4a
# The gapless tones remuxed into MP4 too (fallback a): ffmpeg keeps the short last packet, AVAssetExportSession pads it.
	for f in $(SPIKE_MEDIA)/tones/*/*.flac; do \
		out=$$(echo "$${f%.flac}.m4a" | sed 's|/tones/|/tones-mp4/|'); mkdir -p "$$(dirname "$$out")"; \
		ffmpeg -v error -y -i "$$f" -c:a copy -f mp4 "$$out" || exit 1; \
	done

spike-push: ## D2 spike: copy TestMedia/spike into the spike app's Documents on the iPhone (after make device SCHEME=SalemSpike)
	xcrun devicectl device copy to --device '$(DEVICE)' --domain-type appDataContainer --domain-identifier "$$($(BUNDLE_ID) build/Build/Products/Debug-iphoneos/SalemSpike.app/Info.plist)" --source $(SPIKE_MEDIA) --destination Documents

hooks: ## Use the repo's git hooks (.githooks: lint + test before every push)
	git config core.hooksPath .githooks

format: ## Format Swift sources in place
	swift format --in-place --recursive Salem Packages/SalemKit Spikes

lint: ## Lint Swift sources; fails on any warning
	swift format lint --strict --recursive Salem Packages/SalemKit Spikes

check: lint test test-sim ## Everything a step must pass before a commit

lsp: build ## Point SourceKit-LSP at the app build (then: Swift: Restart LSP Server)
	xcode-build-server config -project Salem.xcodeproj -scheme Salem --build_root '$(CURDIR)/build'
	mv buildServer.json Salem/

clean: ## Delete build products (build/ and the package's .build/)
	rm -rf build Packages/SalemKit/.build
