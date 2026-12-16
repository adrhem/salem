# Day-to-day commands. `make` lists them; recipes run in /bin/sh, whatever your shell is.
# Override variables per call, e.g. `make run SIM="iPhone 18 Pro Max"` or `make test FILTER=SalemCoreTests`.

SIM ?= iPhone 18 Pro
FILTER ?=
MUSIC ?=
# Extra launch arguments for `make run` and `make device`.
ARGS ?=
FIXTURES = Packages/SalemKit/Tests/SalemLibraryTests/Fixtures
# UDID of the first physical device CoreDevice knows about (USB or Wi-Fi); `xcrun devicectl list devices` lists them.
DEVICE ?= $(shell xcrun devicectl list devices --filter "Reality = 'physical' AND Platform = 'iOS'" --hide-default-columns --columns Identifier --hide-headers 2>/dev/null | awk 'NR == 1 {print $$1}')
XCODEBUILD_BASE = xcodebuild -project Salem.xcodeproj -scheme Salem -derivedDataPath build
# SIM is a name or a UDID (`xcrun simctl list devices`): two simulators can share a name.
SIM_KEY = $(if $(shell printf '%s' '$(SIM)' | grep -ixE '[0-9a-f-]{36}'),id,name)
XCODEBUILD = $(XCODEBUILD_BASE) -destination 'platform=iOS Simulator,$(SIM_KEY)=$(SIM)'
APP = build/Build/Products/Debug-iphonesimulator/Salem.app
DEVICE_APP = build/Build/Products/Debug-iphoneos/Salem.app
MAC_APP = build/Build/Products/Debug/Salem.app
BUNDLE_ID = /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier'

.DEFAULT_GOAL := help
.PHONY: help metal icons generate test bench build test-sim run run-synthetic mac run-mac sim-music fixtures device device-synthetic device-music archive upload dmg hooks format lint site site-build strings-export strings-import check lsp clean

help: ## List the targets
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*## "} {printf "  %-15s %s\n", $$1, $$2}'

metal: ## Install Xcode's Metal Toolchain if missing (~800 MB, once): the visualizer's shader needs it
	xcodebuild -showComponent MetalToolchain | grep -q 'Status: installed' || xcodebuild -downloadComponent MetalToolchain

# The app icons Appearance offers (plan D36), drawn from Art/Icons into an asset catalog the project includes. Again
# only when a drawing, the colors or the drawing code changed.
ICONS = build/AppIcons.xcassets
icons: $(ICONS) ## Draw the app icons from Art/Icons (every build does it first)
$(ICONS): Art/Icons/*.svg Art/AppIcons.swift Salem/AppIconStyle.swift
	@mkdir -p build
	swiftc -O -parse-as-library -o build/appicons Art/AppIcons.swift Salem/AppIconStyle.swift
	build/appicons Art/Icons $(ICONS)

generate: icons ## Regenerate Salem.xcodeproj from project.yml
	xcodegen --quiet

test: ## SalemKit tests on macOS, no simulator (FILTER=<target, suite or test>)
	swift test --package-path Packages/SalemKit $(if $(FILTER),--filter $(FILTER))

# Silent (@): make would print the command, and the password in it.
test-subsonic: ## The Subsonic backend against a running server (SUBSONIC=http://<user>:<password>@<host>:<port>)
	@SALEM_SUBSONIC='$(SUBSONIC)' swift test --package-path Packages/SalemKit --filter LiveServerTests

bench: ## Time the library's key queries on 20,000 made-up tracks (release build, prints medians)
	SALEM_BENCH=1 swift test --package-path Packages/SalemKit -c release -Xswiftc -enable-testing --filter LibraryBenchmark

build: generate ## Build the app for the simulator (SIM=<device name or UDID>)
	$(XCODEBUILD) build

test-sim: generate ## SalemKit tests on the iOS simulator (the Salem scheme's test action)
	$(XCODEBUILD) test

run: build ## Build, then install and launch on the simulator
	xcrun simctl bootstatus '$(SIM)' -b
# DeviceHub (Simulator.app before Xcode 27) shows the window; it is optional, a headless simulator runs the app too.
	-open -a DeviceHub
	xcrun simctl install '$(SIM)' $(APP)
	xcrun simctl launch '$(SIM)' "$$($(BUNDLE_ID) $(APP)/Info.plist)" $(ARGS)

run-synthetic: ## Like run, on a made-up 20,000-track library instead of Documents (debug builds only)
	$(MAKE) run ARGS=--synthetic-library

# A Mac build is signed with the team in Config/Local.xcconfig and a profile for iCloud (plan D31), which xcodebuild
# makes with the Xcode account, registering the Mac on first use; CI has none, so it builds unsigned there.
mac: generate ## Build the Mac app (plan D30)
	$(XCODEBUILD_BASE) -destination 'platform=macOS' \
		$(if $(CI),CODE_SIGNING_ALLOWED=NO,-allowProvisioningUpdates -allowProvisioningDeviceRegistration) build

run-mac: mac ## Build, then quit the Mac app if it runs and open the new build
	osascript -e 'if application "Salem" is running then quit application "Salem"'
	@# quit returns before it's gone, and open would fail with -609. The Mac's binary only: the simulator's is Salem too.
	@# At most 10 s: a quit can be refused.
	@for i in $$(seq 50); do pgrep -qf 'Salem.app/Contents/MacOS/Salem' || break; sleep 0.2; done
	open $(MAC_APP) $(if $(ARGS),--args $(ARGS))

sim-music: ## Copy a folder into the app's Documents on the simulator; needs `make run` first (MUSIC=<folder>)
# A quoted ~ reaches make unexpanded, so expand a leading ~/ here. Strip a trailing slash: BSD cp would copy
# the folder's contents instead of the folder.
	@src="$(MUSIC)"; case "$$src" in "~/"*) src="$$HOME/$${src#??}" ;; esac; src="$${src%/}"; \
	test -d "$$src" || { echo "Not a folder: '$$src'. Pass MUSIC=<folder>, e.g. MUSIC=\"\$$HOME/Music/Some Album\""; exit 1; }; \
	docs="$$(xcrun simctl get_app_container '$(SIM)' "$$($(BUNDLE_ID) $(APP)/Info.plist)" data)/Documents" && \
	cp -R "$$src" "$$docs/" && echo "Copied '$$src' into $$docs"

fixtures: ## Regenerate the tiny audio test fixtures (needs `brew install ffmpeg flac`)
# tagged.flac: 16-bit mono, 4,410 samples in 4,096-sample blocks, so two frames, the last one shorter. Tags cover
# multiple values, UTF-8 and a lowercase key; the cover is a 2x2 PNG.
# stereo24.flac: 24-bit stereo at 96 kHz (above MP4's 16-bit rate field), 5,760 samples in three frames.
# tagged.m4a: ALAC with the usual iTunes atoms (track and disc as number/total) and a 2x2 PNG cover.
# fragmented.m4a: 1 s of AAC in 0.2 s fragments, as DASH downloads are, with a sidx; unindexed.m4a: the same without.
# tagged.aiff: the tone with an ID3v2.4 chunk after the audio (UTF-8, number/total, TXXX ReplayGain, USLT, the PNG).
# stereo24.aiff: 24-bit stereo at 96 kHz with an ID3v2.3 chunk (a UTF-16 title). sowt.aiff: AIFF-C, little-endian.
# tagged.wav: the tone with RIFF INFO tags, before the audio.
# tagged.mp3: the tone in stereo VBR with an ID3v2.3 tag and a LAME header (no -bitexact: it writes one Core Audio
# ignores; in mono the header frame is too small for it). cbr22.mp3: CBR MPEG-2 at 22,050 Hz, no header and no tag.
	@tmp="$$(mktemp -d)"; trap 'rm -rf "$$tmp"' EXIT; set -e; mkdir -p '$(FIXTURES)'; \
	ffmpeg -v error -f lavfi -i 'sine=frequency=440:sample_rate=44100' -t 0.1 -ac 1 -c:a pcm_s16le -bitexact "$$tmp/tone.wav"; \
	ffmpeg -v error -f lavfi -i 'color=red:size=2x2' -frames:v 1 "$$tmp/cover.png"; \
	flac -s -f --blocksize=4096 --padding=64 -o '$(FIXTURES)/tagged.flac' "$$tmp/tone.wav"; \
	metaflac --set-tag='TITLE=Tíme ✓' --set-tag=ARTIST=One --set-tag=ARTIST=Two --set-tag=ALBUM=Fixtures \
		--set-tag=TRACKNUMBER=4 --set-tag=DATE=1973-03-01 --set-tag='REPLAYGAIN_TRACK_GAIN=-7.20 dB' \
		--set-tag=musicbrainz_albumid=f5093c06-23e3-404f-aeaa-40f72885ee3a \
		--import-picture-from="3||Front|2x2x24|$$tmp/cover.png" '$(FIXTURES)/tagged.flac'; \
	ffmpeg -v error -f lavfi -i 'sine=frequency=440:sample_rate=96000' -t 0.06 -ac 2 -c:a pcm_s24le -bitexact "$$tmp/hi.wav"; \
	flac -s -f --blocksize=2048 --padding=0 -o '$(FIXTURES)/stereo24.flac' "$$tmp/hi.wav"; \
	ffmpeg -v error -y -i "$$tmp/tone.wav" -i "$$tmp/cover.png" -map 0 -map 1 -c:a alac -c:v copy \
		-disposition:v attached_pic -metadata 'title=Tíme ✓' -metadata artist=One -metadata album_artist=Various \
		-metadata album=Fixtures -metadata track=4/10 -metadata disc=1/2 -metadata date=1973 -metadata genre=Rock \
		-bitexact '$(FIXTURES)/tagged.m4a'; \
	ffmpeg -v error -y -f lavfi -i 'sine=frequency=440:sample_rate=44100' -t 1 -ac 1 -c:a aac -b:a 64k \
		-movflags +frag_keyframe+empty_moov+default_base_moof+global_sidx -frag_duration 200000 \
		-bitexact '$(FIXTURES)/fragmented.m4a'; \
	ffmpeg -v error -y -i '$(FIXTURES)/fragmented.m4a' -c copy -movflags +frag_keyframe+empty_moov+default_base_moof \
		-frag_duration 200000 -bitexact '$(FIXTURES)/unindexed.m4a'; \
	ffmpeg -v error -y -i "$$tmp/tone.wav" -i "$$tmp/cover.png" -map 0 -map 1 -c:a pcm_s16be -c:v copy \
		-disposition:v attached_pic -write_id3v2 1 -id3v2_version 4 -metadata 'title=Tíme ✓' -metadata artist=One \
		-metadata album_artist=Various -metadata album=Fixtures -metadata track=4/10 -metadata disc=1/2 \
		-metadata date=1973 -metadata genre=Rock -metadata 'REPLAYGAIN_TRACK_GAIN=-7.20 dB' \
		-metadata 'lyrics=[00:00.05]Línea ✓' -bitexact '$(FIXTURES)/tagged.aiff'; \
	ffmpeg -v error -y -i "$$tmp/hi.wav" -c:a pcm_s24be -write_id3v2 1 -id3v2_version 3 -metadata 'title=Tíme ✓' \
		-metadata artist=One -bitexact '$(FIXTURES)/stereo24.aiff'; \
	ffmpeg -v error -y -i "$$tmp/tone.wav" -c:a pcm_s16le -f aiff -bitexact '$(FIXTURES)/sowt.aiff'; \
	ffmpeg -v error -y -i "$$tmp/tone.wav" -c:a pcm_s16le -metadata 'title=Tíme ✓' -metadata artist=One \
		-metadata album=Fixtures -metadata track=4 -metadata date=1973 -bitexact '$(FIXTURES)/tagged.wav'; \
	ffmpeg -v error -y -i "$$tmp/tone.wav" -i "$$tmp/cover.png" -map 0 -map 1 -ac 2 -c:a libmp3lame -q:a 0 -c:v copy \
		-disposition:v attached_pic -id3v2_version 3 -metadata 'title=Tíme ✓' -metadata artist=One \
		-metadata album=Fixtures -metadata track=4/10 -metadata 'REPLAYGAIN_TRACK_GAIN=-7.20 dB' \
		-metadata 'lyrics=[00:00.05]Línea ✓' '$(FIXTURES)/tagged.mp3'; \
	ffmpeg -v error -y -f lavfi -i 'sine=frequency=440:sample_rate=22050' -t 0.2 -ac 2 -c:a libmp3lame -b:a 64k \
		-write_xing 0 -id3v2_version 0 -bitexact '$(FIXTURES)/cbr22.mp3'; \
	ls -l '$(FIXTURES)'

device: generate ## Build, install and launch on a connected iPhone or iPad, the first one listed (DEVICE=<UDID>)
	@test -n "$(DEVICE)" || { echo 'No physical device found: connect and unlock the iPhone or iPad, or pass DEVICE=<UDID> (xcrun devicectl list devices).'; exit 1; }
# With the Xcode account, xcodebuild registers the device and creates the certificate and profile on first use.
	$(XCODEBUILD_BASE) -destination 'platform=iOS,id=$(DEVICE)' -allowProvisioningUpdates -allowProvisioningDeviceRegistration build
	xcrun devicectl device install app --device '$(DEVICE)' $(DEVICE_APP)
	xcrun devicectl device process launch --device '$(DEVICE)' "$$($(BUNDLE_ID) $(DEVICE_APP)/Info.plist)" $(ARGS)

device-synthetic: ## Like device, on the made-up 20,000-track library (debug builds only)
	$(MAKE) device ARGS=--synthetic-library

device-music: ## Copy a folder into the app's Documents on the iPhone or iPad; needs `make device` first (MUSIC=<folder>)
	@test -n "$(DEVICE)" || { echo 'No physical device found: connect and unlock the iPhone or iPad, or pass DEVICE=<UDID> (xcrun devicectl list devices).'; exit 1; }
# Same MUSIC handling as sim-music. devicectl skips files already there unchanged, so a repeat copy is cheap.
	@src="$(MUSIC)"; case "$$src" in "~/"*) src="$$HOME/$${src#??}" ;; esac; src="$${src%/}"; \
	test -d "$$src" || { echo "Not a folder: '$$src'. Pass MUSIC=<folder>, e.g. MUSIC=\"\$$HOME/Music/Some Album\""; exit 1; }; \
	xcrun devicectl device copy to --device '$(DEVICE)' --domain-type appDataContainer \
		--domain-identifier "$$($(BUNDLE_ID) $(DEVICE_APP)/Info.plist)" \
		--source "$$src" --destination "Documents/$$(basename "$$src")"

# The App Store (plan D32): one record for iPhone, iPad and the Mac, so one archive per platform, each signed with the
# Xcode account's team. App Store Connect must have the app before an upload.
archive: generate ## Release archives for the App Store, iOS and the Mac
	$(XCODEBUILD_BASE) -configuration Release -destination 'generic/platform=iOS' -archivePath build/Salem-iOS.xcarchive -allowProvisioningUpdates archive
	$(XCODEBUILD_BASE) -configuration Release -destination 'generic/platform=macOS' -archivePath build/Salem-macOS.xcarchive -allowProvisioningUpdates archive

upload: archive ## Archive, then upload both to App Store Connect for TestFlight
# Xcode packs the app with /usr/bin/rsync, which starts its peer from PATH; Homebrew's rsync 3.x rejects Apple's
# --extended-attributes and the export fails with "Copy failed". A system-only PATH keeps both ends Apple's.
	for platform in iOS macOS; do \
		env PATH=/usr/bin:/bin:/usr/sbin:/sbin xcodebuild -exportArchive -archivePath build/Salem-$$platform.xcarchive \
			-exportOptionsPlist Config/ExportOptions.plist -exportPath build/export-$$platform -allowProvisioningUpdates || exit 1; \
	done

# Mac alphas outside the App Store (plan D32): signed for Developer ID (Config/Shared.xcconfig), notarized and stapled,
# so Gatekeeper opens it offline. Needs the "Developer ID Application" certificate and the "Salem Developer ID"
# profile installed, and notarytool's credentials: a keychain profile here (`xcrun notarytool store-credentials
# salem`), an App Store Connect API key in CI (NOTARY_AUTH="--key <file> --key-id <id> --issuer <id>").
NOTARY_AUTH ?= --keychain-profile salem
DMG = build/Salem.dmg
# CI passes the tag's version and the run's number; locally, Config/Shared.xcconfig's.
VERSION ?=
BUILD ?=

dmg: generate ## Notarized Mac disk image and its SHA-256, for a GitHub release (build/Salem.dmg)
	rm -rf build/Salem-DeveloperID.xcarchive build/dmg $(DMG) $(DMG).sha256
	$(XCODEBUILD_BASE) -configuration Release -destination 'generic/platform=macOS' \
		-archivePath build/Salem-DeveloperID.xcarchive SALEM_DEVELOPER_ID=YES \
		$(if $(VERSION),MARKETING_VERSION=$(VERSION)) $(if $(BUILD),CURRENT_PROJECT_VERSION=$(BUILD)) archive
	env PATH=/usr/bin:/bin:/usr/sbin:/sbin xcodebuild -exportArchive -archivePath build/Salem-DeveloperID.xcarchive \
		-exportOptionsPlist Config/ExportOptions-DeveloperID.plist -exportPath build/dmg
	rm -f build/dmg/*.plist build/dmg/*.log
	ln -s /Applications build/dmg/Applications  # drag Salem onto it
	hdiutil create -volname Salem -srcfolder build/dmg -format UDZO -fs APFS $(DMG)
	codesign --sign "Developer ID Application" --timestamp $(DMG)  # Gatekeeper assesses the downloaded image too
	xcrun notarytool submit $(DMG) $(NOTARY_AUTH) --wait
	xcrun stapler staple $(DMG)
	cd build && shasum -a 256 Salem.dmg > Salem.dmg.sha256 && cat Salem.dmg.sha256

hooks: ## Use the repo's git hooks (.githooks: lint + test before every push)
	git config core.hooksPath .githooks

format: ## Format Swift sources in place
	swift format --in-place --recursive Salem Packages/SalemKit Art

lint: ## Lint Swift sources; fails on any warning
	swift format lint --strict --recursive Salem Packages/SalemKit Art

# Translations (plan D28): one XLIFF per language, which a translator edits without Xcode (or Weblate, Crowdin). LANG
# is also the shell's locale, so strings-export takes it only from the command line.
# No -sdk: the export builds every platform the target supports, so a text only the Mac or only iOS shows isn't
# marked stale.
strings-export: generate ## Sync the String Catalogs with the code; write build/strings/<LANG>.xcloc (LANG=<code>)
	@test "$(origin LANG)" = "command line" || { echo "Pass the language: make strings-export LANG=es"; exit 1; }
	$(XCODEBUILD_BASE) -exportLocalizations -localizationPath build/strings -exportLanguage $(LANG)

strings-import: generate ## Read translations into the String Catalogs (XLIFF=<.xliff or .xcloc>; default: build/strings)
	@for f in $(or $(XLIFF),build/strings/*.xcloc); do \
		xcodebuild -importLocalizations -project Salem.xcodeproj -localizationPath "$$f" || exit 1; \
	done

check: lint test test-sim mac ## Everything a step must pass before a commit

# The website (plan D37): docs/ with VitePress, published on GitHub Pages with every release. Needs Node.
docs/node_modules: docs/package-lock.json
	cd docs && npm ci --no-audit --no-fund

site: docs/node_modules ## Preview the website as you edit docs/ (http://localhost:5173/salem/)
	cd docs && npx vitepress dev

site-build: docs/node_modules ## Build the website into docs/.vitepress/dist, as GitHub Pages serves it
	cd docs && npx vitepress build

lsp: build ## Point SourceKit-LSP at the app build (then restart the language server in your editor)
	xcode-build-server config -project Salem.xcodeproj -scheme Salem --build_root '$(CURDIR)/build'
	mv buildServer.json Salem/

clean: ## Delete build products (build/ and the package's .build/)
	rm -rf build Packages/SalemKit/.build
