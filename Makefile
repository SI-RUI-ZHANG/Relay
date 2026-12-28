BUILD_DIR ?= .build
APP := $(BUILD_DIR)/Relay Preview.app
ICON := $(BUILD_DIR)/Relay.iconset
BIN := $(APP)/Contents/MacOS/Relay

.PHONY: test integration app zip dmg format
test:
	bash Scripts/test.sh --scratch-path "$(BUILD_DIR)"

integration:
	RELAY_ENGINE_TEST=1 bash Scripts/test.sh --jobs 2 --no-parallel

app:
	swift build --jobs 2 --scratch-path "$(BUILD_DIR)" -c release
	rm -rf "$(APP)" "$(ICON)"
	mkdir -p "$(APP)/Contents/MacOS" "$(APP)/Contents/Resources" "$(ICON)"
	cp "$(BUILD_DIR)/release/Relay" "$(BIN)"
	/usr/bin/strip -S "$(BIN)"
	cp -RX "$(BUILD_DIR)/release/Relay_Relay.bundle" "$(APP)/Contents/Resources/"
	sed -E -i '' -f Scripts/offline-readme.sed "$(APP)/Contents/Resources/Relay_Relay.bundle"/README*.md
	cp Packaging/Info.plist "$(APP)/Contents/"
	swift Packaging/Icon.swift "$(ICON)"
	iconutil -c icns "$(ICON)" -o "$(APP)/Contents/Resources/Relay.icns"
	codesign --force --sign - --options runtime "$(APP)"
	codesign --verify --strict "$(APP)"

zip: app
	ditto --norsrc --noextattr -c -k --keepParent "$(APP)" "$(BUILD_DIR)/Relay-Preview.zip"

dmg: app
	swift -swift-version 6 Packaging/Installer.swift "$(BUILD_DIR)"
	uv tool run --python '>=3.11' --from dmgbuild==2.0.0 dmgbuild -s Packaging/dmg.py \
		-D app="$(APP)" -D background="$(BUILD_DIR)/installer.png" "Relay Preview" "$(BUILD_DIR)/Relay-Preview.dmg"
	hdiutil verify "$(BUILD_DIR)/Relay-Preview.dmg"

format:
	xcrun swift-format format -ir Sources Tests
