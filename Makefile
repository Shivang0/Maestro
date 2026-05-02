.PHONY: project build run install-brain clean smoke obsidian-smoke app help

SDK := $(shell xcrun --show-sdk-path)
TARGET := arm64-apple-macos14.0
APP := build/Maestro.app
EXEC := $(APP)/Contents/MacOS/Maestro
SIGN_IDENTITY := Maestro Local
HAS_CERT := $(shell security find-certificate -c "$(SIGN_IDENTITY)" >/dev/null 2>&1 && echo yes || echo no)

help:
	@echo "Maestro — make targets"
	@echo "  make app             Build Maestro.app via swiftc (no Xcode needed)"
	@echo "  make run             Build + launch via 'open'"
	@echo "  make project         Generate Maestro.xcodeproj via xcodegen (for opening in Xcode)"
	@echo "  make build           Build through xcodebuild (requires full Xcode)"
	@echo "  make install-brain   Install ~/CanonBrain/ from bundled defaults"
	@echo "  make obsidian-smoke  Write 3 sample whispers to your Obsidian vault"
	@echo "  make smoke           File-presence smoke test"
	@echo "  make clean           Remove build artifacts"

project:
	@command -v xcodegen >/dev/null 2>&1 || { echo >&2 "xcodegen not installed. brew install xcodegen"; exit 1; }
	xcodegen generate

build: project
	xcodebuild -project Maestro.xcodeproj -scheme Maestro -configuration Debug \
		CODE_SIGN_IDENTITY="-" CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO \
		-derivedDataPath build/

app:
	@if [ "$(HAS_CERT)" = "no" ]; then \
		echo "Creating stable code-signing cert (one-time)…"; \
		./Scripts/create-cert.sh; \
	fi
	@mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	@find Maestro -name "*.swift" -print0 | xargs -0 xcrun swiftc \
		-target $(TARGET) -sdk $(SDK) -O -parse-as-library -o $(EXEC)
	@cp Maestro/Info.plist $(APP)/Contents/Info.plist
	@cp Resources/replay.json $(APP)/Contents/Resources/replay.json
	@/usr/libexec/PlistBuddy -c "Set :CFBundleExecutable Maestro" $(APP)/Contents/Info.plist || true
	@codesign --force --deep --sign "$(SIGN_IDENTITY)" \
		--entitlements Maestro/Maestro.entitlements $(APP) >/dev/null
	@echo "Built: $(APP) (signed by '$(SIGN_IDENTITY)')"

run: app
	@pkill -f $(APP)/Contents/MacOS/Maestro 2>/dev/null || true
	@sleep 0.5
	@open $(APP)
	@sleep 1
	@pgrep -fl Maestro || (echo "Maestro did not launch — check logs"; exit 1)
	@echo "Maestro is running. Press ⌥⌘. on your Mac to fire a replay whisper."

obsidian-smoke:
	@xcrun swift Scripts/obsidian-smoke.swift

install-brain:
	./Scripts/install-canonbrain.sh

smoke:
	@echo "Smoke test: replay JSON parses, canon files present, env loadable."
	@test -f Resources/replay.json && echo "  replay.json: ok"
	@test -f CanonBrain/Canon/shopping.md && echo "  canon/shopping.md: ok"
	@test -f CanonBrain/Canon/comms.md && echo "  canon/comms.md: ok"
	@test -f CanonBrain/Canon/calendar.md && echo "  canon/calendar.md: ok"
	@test -f CanonBrain/Profile/persona.md && echo "  profile/persona.md: ok"
	@python3 -c "import json,sys; json.load(open('Resources/replay.json'))" && echo "  replay.json valid JSON"

clean:
	rm -rf build/ Maestro.xcodeproj
