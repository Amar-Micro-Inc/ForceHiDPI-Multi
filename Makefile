# Local build from v1.0.18. Official releases at https://apps.amar.com/forcehidpi-multi/
BINARY = ForceHiDPI
APP_NAME = ForceHiDPI-Multi
BUILD_DIR := $(HOME)/Library/Caches/ForceHiDPI/Builds/$(shell pwd -P | shasum -a 256 | cut -c1-16)
APP_DIR = $(BUILD_DIR)/release/$(APP_NAME).app
APP_SIGN_IDENTITY ?= -
UPDATE_PUBLIC_KEY ?= wCF5xvwcajIP9MEW3PtwSxP2doI48u/Gd8lGc4A8Tr8=
UPDATE_FEED ?= https://apps.amar.com/forcehidpi-multi/releases/appcast.xml
CONFIGURATION = release
CURRENT_VERSION = 1.0.18
APP_MARKETING_VERSION = 1.0.18
APP_BUILD_VERSION = 47

.PHONY: app build test _bundle _compile
app: _bundle
build: _compile
test:
	swift test --scratch-path "$(BUILD_DIR)"

.PHONY: sparkle
sparkle:
	python3 scripts/sparkle.py fetch

ifeq ($(UPDATES),1)
export UPDATE_FEED UPDATE_PUBLIC_KEY
SPARKLE_DIR := $(shell python3 scripts/sparkle.py path)
_bundle: SPARKLE_FLAGS = -Xswiftc -DSPARKLE -Xswiftc "-F$(SPARKLE_DIR)" \
	-Xlinker "-F$(SPARKLE_DIR)" -Xlinker -framework -Xlinker Sparkle \
	-Xlinker -rpath -Xlinker @executable_path/../Frameworks
.PHONY: _prepare_updates
_prepare_updates:
	python3 scripts/sparkle.py prepare
_compile: _prepare_updates
endif

_compile:
	swift build $(SPARKLE_FLAGS) -c "$(CONFIGURATION)" --scratch-path "$(BUILD_DIR)"
	@echo "Built: $(BUILD_DIR)/$(CONFIGURATION)/$(BINARY)"

_bundle: _compile
ifneq ($(UPDATES),1)
	@test ! -e "$(APP_DIR)/Contents/Frameworks/Sparkle.framework" || { echo "Use a fresh APP_DIR when disabling updates"; exit 1; }
endif
	install -d "$(APP_DIR)/Contents/MacOS" "$(APP_DIR)/Contents/Resources"
	install -m 755 "$(BUILD_DIR)/release/$(BINARY)" "$(APP_DIR)/Contents/MacOS/$(APP_NAME)"
	install -m 644 Resources/Info.plist "$(APP_DIR)/Contents/Info.plist"
	install -m 644 LICENSE "$(APP_DIR)/Contents/Resources/LICENSE"
	install -m 644 Resources/AmarLogo.svg "$(APP_DIR)/Contents/Resources/AmarLogo.svg"
	install -m 644 Resources/ForceHiDPI-Multi.icns "$(APP_DIR)/Contents/Resources/ForceHiDPI-Multi.icns"
	/usr/bin/plutil -insert CFBundleShortVersionString -string "$(APP_MARKETING_VERSION)" "$(APP_DIR)/Contents/Info.plist"
	/usr/bin/plutil -insert ForceHiDPIVersion -string "$(CURRENT_VERSION)" "$(APP_DIR)/Contents/Info.plist"
	/usr/bin/plutil -insert CFBundleVersion -string "$(APP_BUILD_VERSION)" "$(APP_DIR)/Contents/Info.plist"
ifeq ($(UPDATES),1)
	python3 scripts/sparkle.py embed "$(APP_DIR)" "$(APP_SIGN_IDENTITY)"
endif
ifeq ($(APP_SIGN_IDENTITY),-)
	/usr/bin/codesign --force --sign - "$(APP_DIR)"
else
	/usr/bin/codesign --force --options runtime --timestamp --sign "$(APP_SIGN_IDENTITY)" "$(APP_DIR)"
endif
	/usr/bin/codesign --verify --deep --strict "$(APP_DIR)"
	@echo "Built: $(APP_DIR)"

.PHONY: artwork
artwork:
	swift scripts/artwork.swift "$(BUILD_DIR)/artwork"
	iconutil -c icns "$(BUILD_DIR)/artwork/Multi.iconset" -o Resources/ForceHiDPI-Multi.icns
	cp "$(BUILD_DIR)/artwork/Multi.iconset/icon_128x128@2x.png" docs/icon.png
	tiffutil -cathidpicheck "$(BUILD_DIR)/artwork/Install.png" "$(BUILD_DIR)/artwork/Install@2x.png" -out Resources/Install.tiff
