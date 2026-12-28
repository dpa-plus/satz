# Build artefacts live outside the repo: this folder is cloud-synced and a
# Swift build directory is large and churns constantly.
SCRATCH ?= $(HOME)/Library/Caches/satz-build
APP     ?= dist/satz.app
# Where the bundle is put together and signed, outside the synced folder.
STAGE   ?= $(SCRATCH)/bundle/satz.app
BIN     ?= $(SCRATCH)/release/SatzMac
MAC_ZIP ?= dist/satz.zip
MAC_DMG ?= dist/satz-mac.dmg
# Local builds retain the stable ad-hoc requirement. Public releases opt in
# to an existing Developer ID Application identity and notarytool profile.
SIGN_IDENTITY ?= -
NOTARY_PROFILE ?=

UNIVERSAL ?= $(HOME)/Library/Caches/satz-universal

# sherpa-onnx (Apache-2.0, k2-fsa): the second engine for "Lokal", running
# Parakeet, Canary, Moonshine and SenseVoice. The release's universal C
# libraries and the matching header, fetched once and checked against their
# SHA-256; never committed (vendor/ ignores itself).
SHERPA_VERSION := 1.13.8
SHERPA_LIBS    := sherpa-onnx-v$(SHERPA_VERSION)-osx-universal2-shared-no-tts-lib
SHERPA_LIBS_SHA := bdcc7c266d355697584dd4efb9dc766e45e18e87cec1fc553002a32cfcfab9a7
SHERPA_HEADER_SHA := 2a1b95084be8fd1deb3228fcad2fd3f7f0258b64582f7402281ec174c7b7f4ce
SHERPA := vendor/sherpa-onnx
SHERPA_READY := $(SHERPA)/ready-$(SHERPA_VERSION)
# Only these two: the C API and the ONNX Runtime it runs on.
SHERPA_DYLIBS := $(SHERPA)/lib/libsherpa-onnx-c-api.dylib $(SHERPA)/lib/libonnxruntime.dylib

.PHONY: app bundle share zip dmg release release-check run test test-release hero showcase icon clean sherpa

app: $(SHERPA_READY)
	swift build -c release --scratch-path "$(SCRATCH)"
	$(MAKE) bundle

# Apple chip and Intel in one app; the ZIP remains available for old links.
share: $(SHERPA_READY)
	swift build -c release --arch arm64 --arch x86_64 --scratch-path "$(UNIVERSAL)"
	$(MAKE) bundle BIN="$(UNIVERSAL)/out/Products/Release/SatzMac"
	$(MAKE) zip dmg

zip:
	# Checked and zipped from the staging copy: Finder never shows it (an
	# "Icon\r" it leaves in an app breaks the seal, the download would count
	# as damaged), and the sync never stamps it.
	codesign --verify --deep --strict "$(STAGE)"
	# Without the files' extended attributes: as ._ files they land inside the
	# bundle with any unzip but Finder's.
	mkdir -p "$(dir $(MAC_ZIP))"
	rm -f "$(MAC_ZIP)"
	ditto -c -k --norsrc --noextattr --keepParent "$(STAGE)" "$(MAC_ZIP)"
	@echo "built $(MAC_ZIP)"

# Packages an already staged app without rebuilding or touching the running app.
dmg:
	scripts/macos/create-dmg.sh "$(STAGE)" "$(MAC_DMG)"

# Opt-in public distribution. Credentials stay in the user's Keychain.
# The app is notarized/stapled before the compatibility ZIP is made, then the
# final DMG is signed, notarized and stapled as well. No release is published.
release: release-check
	$(MAKE) sherpa
	swift build -c release --arch arm64 --arch x86_64 --scratch-path "$(UNIVERSAL)"
	$(MAKE) bundle BIN="$(UNIVERSAL)/out/Products/Release/SatzMac" \
		APP="$(SCRATCH)/distribution/satz.app" STAGE="$(SCRATCH)/distribution/stage/satz.app"
	SIGN_IDENTITY="$(SIGN_IDENTITY)" NOTARY_PROFILE="$(NOTARY_PROFILE)" NOTARY_LOG_DIR="$(SCRATCH)/notary-logs" \
		scripts/macos/notarize.sh "$(SCRATCH)/distribution/stage/satz.app" "$(MAC_DMG)" "$(MAC_ZIP)"

release-check:
	@test -n "$(NOTARY_PROFILE)" || (echo "Set NOTARY_PROFILE to an existing notarytool Keychain profile." >&2; exit 1)
	scripts/macos/sign-app.py --check-identity --identity "$(SIGN_IDENTITY)"

bundle:
	rm -rf "$(STAGE)"
	mkdir -p "$(STAGE)/Contents/MacOS" "$(STAGE)/Contents/Resources"
	cp "$(BIN)" "$(STAGE)/Contents/MacOS/satz"
	cp Resources/Info.plist "$(STAGE)/Contents/Info.plist"
	cp -R Resources/Fonts "$(STAGE)/Contents/Resources/Fonts"
	cp LICENSE "$(STAGE)/Contents/Resources/LICENSE"
	cp -R Resources/Licenses "$(STAGE)/Contents/Resources/Licenses"
	cp Resources/AppIcon.icns "$(STAGE)/Contents/Resources/AppIcon.icns"
	cp -R Resources/en.lproj Resources/de.lproj "$(STAGE)/Contents/Resources/"
	# Use the same build as BIN, including when packaging a universal build.
	cp -R "$(dir $(BIN))FluidAudio_FluidAudio.bundle" "$(STAGE)/Contents/Resources/"
	# The clip a local model is timed with, and where it comes from.
	cp Resources/speedtest.wav Resources/speedtest.txt "$(STAGE)/Contents/Resources/"
	# Reads what is playing, from inside /usr/bin/perl (see now-playing.m).
	clang -dynamiclib -arch arm64 -arch x86_64 -mmacosx-version-min=14.0 -framework Foundation \
		Resources/NowPlaying/now-playing.m -o "$(STAGE)/Contents/Resources/now-playing.dylib"
	cp Resources/NowPlaying/now-playing.pl "$(STAGE)/Contents/Resources/"
	# sherpa-onnx, found through the binary's rpath @executable_path/../Frameworks.
	# Nested code is signed before the bundle that seals it.
	mkdir -p "$(STAGE)/Contents/Frameworks"
	cp $(SHERPA_DYLIBS) "$(STAGE)/Contents/Frameworks/"
	xattr -cr "$(STAGE)/Contents/Frameworks"
	# The updater's nested helpers must be embedded before any code is signed.
	@if test -x scripts/macos/embed-updater.sh; then \
		scripts/macos/embed-updater.sh "$(STAGE)" "$(dir $(BIN))"; \
	fi
	# The repo is cloud-synced, which stamps extended attributes onto every
	# file. codesign refuses to sign a bundle carrying them.
	xattr -cr "$(STAGE)"
	scripts/macos/sign-app.py --identity "$(SIGN_IDENTITY)" "$(STAGE)"
	# Built and signed outside the synced folder, then copied over whole: the
	# sync stamps a new bundle folder a moment after it appears, and with
	# sherpa-onnx's libraries the signing took long enough to be hit by it.
	rm -rf "$(APP)"
	mkdir -p "$(dir $(APP))"
	ditto "$(STAGE)" "$(APP)"
	@echo "built $(APP)"

# Quits the running copy first: open on an app that is already running only
# brings the old binary forward, it does not launch the new one.
run: app
	-pkill -x satz
	@sleep 0.5
	open "$(APP)"

test: $(SHERPA_READY)
	swift test --scratch-path "$(SCRATCH)"

# The core's tests in the optimised build satz ships as: the compiler once
# dropped most of a long recording's text there and not in a debug build.
test-release: $(SHERPA_READY)
	swift test -c release -Xswiftc -enable-testing --filter SatzKitTests --scratch-path "$(SCRATCH)-test-release"

sherpa: $(SHERPA_READY)

$(SHERPA_READY):
	rm -rf "$(SHERPA)"
	mkdir -p "$(SHERPA)/lib" "$(SHERPA)/include"
	printf '*\n' > vendor/.gitignore
	curl -fsSL -o "$(SHERPA)/libs.tar.bz2" \
		"https://github.com/k2-fsa/sherpa-onnx/releases/download/v$(SHERPA_VERSION)/$(SHERPA_LIBS).tar.bz2"
	echo "$(SHERPA_LIBS_SHA)  $(SHERPA)/libs.tar.bz2" | shasum -a 256 -c -
	tar -xjf "$(SHERPA)/libs.tar.bz2" -C "$(SHERPA)/lib" --strip-components 2 \
		"$(SHERPA_LIBS)/lib/libsherpa-onnx-c-api.dylib" "$(SHERPA_LIBS)/lib/libonnxruntime.dylib"
	curl -fsSL -o "$(SHERPA)/include/c-api.h" \
		"https://raw.githubusercontent.com/k2-fsa/sherpa-onnx/v$(SHERPA_VERSION)/sherpa-onnx/c-api/c-api.h"
	echo "$(SHERPA_HEADER_SHA)  $(SHERPA)/include/c-api.h" | shasum -a 256 -c -
	rm "$(SHERPA)/libs.tar.bz2"
	touch "$(SHERPA_READY)"

hero: app
	"$(APP)/Contents/MacOS/satz" --hero assets/hero.png
	@echo "rendered assets/hero.png"

showcase: app
	"$(APP)/Contents/MacOS/satz" --showcase assets/showcase.png
	@echo "rendered assets/showcase.png"

# The icon is drawn by the app itself from the brand mark, then packed.
icon: app
	rm -rf "$(SCRATCH)/AppIcon.iconset"
	"$(APP)/Contents/MacOS/satz" --icon "$(SCRATCH)/AppIcon.iconset"
	iconutil -c icns "$(SCRATCH)/AppIcon.iconset" -o Resources/AppIcon.icns
	@echo "wrote Resources/AppIcon.icns"

clean:
	rm -rf "$(SCRATCH)" dist
