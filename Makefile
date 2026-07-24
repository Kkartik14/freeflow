.DEFAULT_GOAL := build

APP_NAME ?= FreeFlow Dev
BUNDLE_ID ?= com.zachlatta.freeflow.dev
BUILD_DIR = build
APP_BUNDLE = $(BUILD_DIR)/$(APP_NAME).app
CODESIGN_IDENTITY ?= -
CONTENTS = $(APP_BUNDLE)/Contents
MACOS_DIR = $(CONTENTS)/MacOS
empty :=
space := $(empty) $(empty)
APP_EXECUTABLE = $(MACOS_DIR)/$(APP_NAME)
APP_EXECUTABLE_TARGET := $(subst $(space),\ ,$(APP_EXECUTABLE))
BUILD_CONFIG_STAMP = $(BUILD_DIR)/.freeflow-build-config

SOURCES = $(shell find Sources -name '*.swift' -type f | LC_ALL=C sort)
TEST_RUNNER = $(BUILD_DIR)/FreeFlowTests
RESOURCES = $(CONTENTS)/Resources
ARCH ?= $(shell uname -m)
SWIFT ?= xcrun --sdk macosx swift
SWIFTC ?= xcrun --sdk macosx swiftc

ifeq ($(origin DEVELOPER_DIR), undefined)
SELECTED_DEVELOPER_DIR := $(shell xcode-select -p 2>/dev/null)
ifneq ($(wildcard $(SELECTED_DEVELOPER_DIR)/usr/bin/xcodebuild),)
export DEVELOPER_DIR := $(SELECTED_DEVELOPER_DIR)
else ifneq ($(wildcard /Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild),)
export DEVELOPER_DIR := /Applications/Xcode.app/Contents/Developer
endif
endif

# Pick the icon source based on which bundle we are building. Dev builds get
# a distinct hammer-on-waveform icon so a developer's dock shows at a glance
# which FreeFlow they are running when both are installed side by side.
ifeq ($(APP_NAME),FreeFlow Dev)
ICON_SOURCE = Resources/AppIcon-Dev-Source.png
ICON_ICNS = Resources/AppIcon-Dev.icns
else
ICON_SOURCE = Resources/AppIcon-Source.png
ICON_ICNS = Resources/AppIcon.icns
endif

.PHONY: all bootstrap build clean force run icon dmg codesign-dmg notarize test test-swift toolchain-info

force:

$(BUILD_CONFIG_STAMP): force
	@mkdir -p "$(BUILD_DIR)"
	@{ \
		printf '%s\n' \
			"APP_NAME=$(APP_NAME)" \
			"BUNDLE_ID=$(BUNDLE_ID)" \
			"ARCH=$(ARCH)" \
			"CODESIGN_IDENTITY=$(CODESIGN_IDENTITY)" \
			"DEVELOPER_DIR=$(DEVELOPER_DIR)"; \
	} > "$@.tmp"
	@if ! cmp -s "$@.tmp" "$@"; then \
		mv "$@.tmp" "$@"; \
	else \
		rm "$@.tmp"; \
	fi

bootstrap:
	@if [ -z "$(DEVELOPER_DIR)" ] || [ ! -x "$(DEVELOPER_DIR)/usr/bin/xcodebuild" ]; then \
		echo "error: full Xcode is required. Install Xcode or set DEVELOPER_DIR to an Xcode Contents/Developer directory." >&2; \
		exit 1; \
	fi
	@$(MAKE) --no-print-directory toolchain-info

build: all

toolchain-info:
	@xcodebuild -version
	@$(SWIFT) --version
	@echo "macOS SDK: $$(xcrun --sdk macosx --show-sdk-path)"

all: $(APP_EXECUTABLE_TARGET)

$(APP_EXECUTABLE_TARGET): $(SOURCES) Info.plist FreeFlow.entitlements Makefile $(ICON_ICNS) $(BUILD_CONFIG_STAMP)
$(APP_EXECUTABLE_TARGET): | bootstrap
	@mkdir -p "$(MACOS_DIR)" "$(RESOURCES)"
ifeq ($(ARCH),universal)
	$(SWIFTC) \
		-parse-as-library \
		-o "$(MACOS_DIR)/$(APP_NAME)-arm64" \
		-sdk "$$(xcrun --sdk macosx --show-sdk-path)" \
		-target arm64-apple-macosx13.0 \
		$(SOURCES)
	$(SWIFTC) \
		-parse-as-library \
		-o "$(MACOS_DIR)/$(APP_NAME)-x86_64" \
		-sdk "$$(xcrun --sdk macosx --show-sdk-path)" \
		-target x86_64-apple-macosx13.0 \
		$(SOURCES)
	lipo -create -output "$(MACOS_DIR)/$(APP_NAME)" \
		"$(MACOS_DIR)/$(APP_NAME)-arm64" \
		"$(MACOS_DIR)/$(APP_NAME)-x86_64"
	@rm "$(MACOS_DIR)/$(APP_NAME)-arm64" "$(MACOS_DIR)/$(APP_NAME)-x86_64"
else
	$(SWIFTC) \
		-parse-as-library \
		-o "$(MACOS_DIR)/$(APP_NAME)" \
		-sdk "$$(xcrun --sdk macosx --show-sdk-path)" \
		-target $(ARCH)-apple-macosx13.0 \
		$(SOURCES)
endif
	@cp Info.plist "$(CONTENTS)/"
	@plutil -replace CFBundleName -string "$(APP_NAME)" "$(CONTENTS)/Info.plist"
	@plutil -replace CFBundleDisplayName -string "$(APP_NAME)" "$(CONTENTS)/Info.plist"
	@plutil -replace CFBundleExecutable -string "$(APP_NAME)" "$(CONTENTS)/Info.plist"
	@plutil -replace CFBundleIdentifier -string "$(BUNDLE_ID)" "$(CONTENTS)/Info.plist"
	@cp $(ICON_ICNS) "$(RESOURCES)/AppIcon.icns"
	@plutil -replace NSMicrophoneUsageDescription -string "$(APP_NAME) needs microphone access to transcribe your speech." "$(CONTENTS)/Info.plist"
	@plutil -replace NSSpeechRecognitionUsageDescription -string "$(APP_NAME) needs speech recognition to convert your voice to text." "$(CONTENTS)/Info.plist"
	@plutil -replace NSAccessibilityUsageDescription -string "$(APP_NAME) needs accessibility access to detect the text cursor position and paste transcribed text." "$(CONTENTS)/Info.plist"
	@codesign --force --options runtime --sign "$(CODESIGN_IDENTITY)" --entitlements FreeFlow.entitlements "$(APP_BUNDLE)"
	@echo "Built $(APP_BUNDLE)"

test: test-swift

test-swift: $(TEST_RUNNER) | bootstrap
	@$(SWIFT) test --scratch-path "$(BUILD_DIR)/swiftpm"
	@$(TEST_RUNNER)

$(TEST_RUNNER): Sources/AppContextService.swift Sources/CharacterizationCore/ContextPrivacyPolicy.swift Sources/CharacterizationCore/RealtimeEndpoint.swift Sources/CharacterizationCore/RealtimeTranscriptionPolicy.swift Sources/LLMAPITransport.swift Sources/ModelConfiguration.swift Sources/RealtimeTranscriptionService.swift Tests/AppContextServiceTests.swift
$(TEST_RUNNER): | bootstrap
	@mkdir -p "$(BUILD_DIR)"
	$(SWIFTC) \
		-parse-as-library \
		-o "$(TEST_RUNNER)" \
		-sdk "$$(xcrun --sdk macosx --show-sdk-path)" \
		-target $(ARCH)-apple-macosx13.0 \
		Sources/AppContextService.swift \
		Sources/CharacterizationCore/ContextPrivacyPolicy.swift \
		Sources/CharacterizationCore/RealtimeEndpoint.swift \
		Sources/CharacterizationCore/RealtimeTranscriptionPolicy.swift \
		Sources/LLMAPITransport.swift \
		Sources/ModelConfiguration.swift \
		Sources/RealtimeTranscriptionService.swift \
		Tests/AppContextServiceTests.swift

icon: $(ICON_ICNS)

$(ICON_ICNS): $(ICON_SOURCE)
	@mkdir -p $(BUILD_DIR)/AppIcon.iconset
	@sips -z 16 16 $< --out $(BUILD_DIR)/AppIcon.iconset/icon_16x16.png > /dev/null
	@sips -z 32 32 $< --out $(BUILD_DIR)/AppIcon.iconset/icon_16x16@2x.png > /dev/null
	@sips -z 32 32 $< --out $(BUILD_DIR)/AppIcon.iconset/icon_32x32.png > /dev/null
	@sips -z 64 64 $< --out $(BUILD_DIR)/AppIcon.iconset/icon_32x32@2x.png > /dev/null
	@sips -z 128 128 $< --out $(BUILD_DIR)/AppIcon.iconset/icon_128x128.png > /dev/null
	@sips -z 256 256 $< --out $(BUILD_DIR)/AppIcon.iconset/icon_128x128@2x.png > /dev/null
	@sips -z 256 256 $< --out $(BUILD_DIR)/AppIcon.iconset/icon_256x256.png > /dev/null
	@sips -z 512 512 $< --out $(BUILD_DIR)/AppIcon.iconset/icon_256x256@2x.png > /dev/null
	@sips -z 512 512 $< --out $(BUILD_DIR)/AppIcon.iconset/icon_512x512.png > /dev/null
	@sips -z 1024 1024 $< --out $(BUILD_DIR)/AppIcon.iconset/icon_512x512@2x.png > /dev/null
	@iconutil -c icns -o $@ $(BUILD_DIR)/AppIcon.iconset
	@rm -rf $(BUILD_DIR)/AppIcon.iconset
	@echo "Generated $@"

dmg: all
	@rm -f "$(BUILD_DIR)/$(APP_NAME).dmg"
	@rm -rf $(BUILD_DIR)/dmg-staging
	@mkdir -p $(BUILD_DIR)/dmg-staging
	@cp -R "$(APP_BUNDLE)" $(BUILD_DIR)/dmg-staging/
	@osascript -e 'tell application "Finder" to make alias file to POSIX file "/Applications" at POSIX file "'"$$(cd $(BUILD_DIR)/dmg-staging && pwd)"'"'
	@ALIAS=$$(find $(BUILD_DIR)/dmg-staging -maxdepth 1 -not -name '*.app' -not -name '.DS_Store' -type f | head -1) && mv "$$ALIAS" "$(BUILD_DIR)/dmg-staging/Applications"
	@fileicon set "$(BUILD_DIR)/dmg-staging/Applications" /System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/ApplicationsFolderIcon.icns
	@echo "Creating DMG..."
	@create-dmg \
		--volname "$(APP_NAME)" \
		--volicon "$(ICON_ICNS)" \
		--background "Resources/dmg-background.tiff" \
		--window-pos 200 120 \
		--window-size 660 400 \
		--icon-size 128 \
		--icon "$(APP_NAME).app" 180 170 \
		--hide-extension "$(APP_NAME).app" \
		--icon "Applications" 480 170 \
		--no-internet-enable \
		"$(BUILD_DIR)/$(APP_NAME).dmg" \
		"$(BUILD_DIR)/dmg-staging"
	@rm -rf $(BUILD_DIR)/dmg-staging
	@echo "Created $(BUILD_DIR)/$(APP_NAME).dmg"

codesign-dmg: dmg
	codesign --force --sign "$(CODESIGN_IDENTITY)" "$(BUILD_DIR)/$(APP_NAME).dmg"

notarize:
	xcrun notarytool submit "$(BUILD_DIR)/$(APP_NAME).dmg" \
		--keychain-profile "$(NOTARIZE_PROFILE)" --wait
	xcrun stapler staple "$(BUILD_DIR)/$(APP_NAME).dmg"

clean:
	rm -rf $(BUILD_DIR)

run: all
	open "$(APP_BUNDLE)"
