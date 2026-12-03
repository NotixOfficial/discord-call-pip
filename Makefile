# Discord PiP — camera picture-in-picture for Discord calls on macOS.
#
#   make            build/Discord PiP.app (universal: Apple Silicon + Intel)
#   make install    copy to /Applications (stops a running copy first)
#   make run        install + open
#   make test       end-to-end test with a test window (no Discord needed; ~2 min; admin account; the terminal
#                   needs Screen Recording + Accessibility + Automation (System Events) permission)
#   make release    build/Discord-PiP-<version>.zip, signed with a secure timestamp
#   make notarize   notarize + staple the release (NOTARY_PROFILE=<notarytool keychain profile>)
#   make icon       regenerate Resources/AppIcon.icns
#   make clean
#
# Signing: uses the first "Developer ID Application" identity in your keychain, otherwise ad-hoc.
# macOS ties the Screen Recording / Accessibility permissions to the signature: with ad-hoc signing
# you have to grant them again after every rebuild. Override with SIGN_ID="<identity>" (SIGN_ID=- = ad-hoc).

APP_NAME       := Discord PiP
EXEC           := DiscordPiP
BUNDLE_ID      := com.dragangavric.discordpip
VERSION        := $(shell /usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Info.plist)
BUILD          := build
APP            := $(BUILD)/$(APP_NAME).app
ZIP            := $(BUILD)/Discord-PiP-$(VERSION).zip
INSTALL_DIR    ?= /Applications
MIN_MACOS      := 14.0
ARCHS          ?= arm64 x86_64
SIGN_ID        ?= $(shell security find-identity -v -p codesigning 2>/dev/null | awk '/Developer ID Application/ {print $$2; exit}')
TIMESTAMP      ?= --timestamp=none
NOTARY_PROFILE ?=
SOURCES        := $(wildcard Sources/*.swift)
SWIFTFLAGS     := -O -swift-version 5 -module-name DiscordPiP -import-objc-header Sources/Private.h

.DEFAULT_GOAL := build
.PHONY: build install run test test-tools release notarize icon clean

build:
	rm -rf "$(APP)" $(BUILD)/obj
	mkdir -p "$(APP)/Contents/MacOS" "$(APP)/Contents/Resources" $(BUILD)/obj
	@for arch in $(ARCHS); do \
		echo "swiftc ($$arch)"; \
		swiftc $(SWIFTFLAGS) -target $$arch-apple-macos$(MIN_MACOS) $(SOURCES) -o $(BUILD)/obj/$(EXEC)-$$arch || exit 1; \
	done
	lipo -create $(foreach a,$(ARCHS),$(BUILD)/obj/$(EXEC)-$(a)) -output "$(APP)/Contents/MacOS/$(EXEC)"
	cp Info.plist "$(APP)/Contents/Info.plist"
	cp Resources/AppIcon.icns "$(APP)/Contents/Resources/"
	cp -R Resources/*.lproj "$(APP)/Contents/Resources/"
	@if [ -n "$(SIGN_ID)" ] && [ "$(SIGN_ID)" != "-" ]; then \
		echo "codesign: Developer ID ($(SIGN_ID))"; \
		codesign --force --options runtime $(TIMESTAMP) --identifier $(BUNDLE_ID) --sign "$(SIGN_ID)" "$(APP)"; \
	else \
		echo "codesign: ad-hoc (no Developer ID identity; permissions must be re-granted after each rebuild)"; \
		codesign --force --sign - --identifier $(BUNDLE_ID) "$(APP)"; \
	fi
	codesign --verify --strict "$(APP)"
	@echo "built: $(APP) ($(VERSION), $(ARCHS))"

install: build
	-pkill -x $(EXEC); sleep 0.5
	mkdir -p "$(INSTALL_DIR)"
	rm -rf "$(INSTALL_DIR)/$(APP_NAME).app"
	ditto "$(APP)" "$(INSTALL_DIR)/$(APP_NAME).app"
	@echo "installed: $(INSTALL_DIR)/$(APP_NAME).app"

run: install
	open "$(INSTALL_DIR)/$(APP_NAME).app"

test-tools:
	mkdir -p $(BUILD)
	swiftc -O tests/test_source.swift -o $(BUILD)/test_source
	swiftc -O tests/check_pattern.swift -o $(BUILD)/check_pattern
	swiftc -O tests/find_window.swift -o $(BUILD)/find_window

test: build test-tools
	tests/e2e.sh

release:
	$(MAKE) build TIMESTAMP=--timestamp
	rm -f "$(ZIP)"
	cd $(BUILD) && ditto -c -k --keepParent "$(APP_NAME).app" "$(notdir $(ZIP))"
	@echo "release: $(ZIP)"

notarize: release
	@test -n "$(NOTARY_PROFILE)" || { echo "set NOTARY_PROFILE (see: xcrun notarytool store-credentials)"; exit 1; }
	xcrun notarytool submit "$(ZIP)" --keychain-profile "$(NOTARY_PROFILE)" --wait
	xcrun stapler staple "$(APP)"
	rm -f "$(ZIP)"
	cd $(BUILD) && ditto -c -k --keepParent "$(APP_NAME).app" "$(notdir $(ZIP))"
	@echo "notarized: $(ZIP)"

icon:
	mkdir -p $(BUILD)
	swiftc -O tools/make_icon.swift -o $(BUILD)/make_icon
	rm -rf $(BUILD)/AppIcon.iconset && mkdir -p $(BUILD)/AppIcon.iconset
	$(BUILD)/make_icon $(BUILD)/AppIcon.iconset
	iconutil -c icns $(BUILD)/AppIcon.iconset -o Resources/AppIcon.icns

clean:
	rm -rf $(BUILD)
