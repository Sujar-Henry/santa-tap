SWIFTC ?= swiftc
BUILD  := build
APP    := $(BUILD)/Santa Tap.app

.PHONY: all run demo app clean

all: $(BUILD)/santa-tap $(BUILD)/tap-recorder

$(BUILD)/santa-tap: src/santa-tap.swift
	@mkdir -p $(BUILD)
	$(SWIFTC) -O $< -o $@

$(BUILD)/tap-recorder: tools/tap-recorder.swift
	@mkdir -p $(BUILD)
	$(SWIFTC) -O $< -o $@

run: $(BUILD)/santa-tap
	$(BUILD)/santa-tap

demo: $(BUILD)/santa-tap
	$(BUILD)/santa-tap --demo

# A double-clickable app with no Dock icon, for Login Items.
app: $(BUILD)/santa-tap
	@rm -rf "$(APP)"
	@mkdir -p "$(APP)/Contents/MacOS"
	cp $(BUILD)/santa-tap "$(APP)/Contents/MacOS/santa-tap"
	cp src/Info.plist "$(APP)/Contents/Info.plist"
	codesign --force --sign - "$(APP)"
	@echo "Built $(APP)"

clean:
	rm -rf $(BUILD)
