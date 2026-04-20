APP       := LocalDictate
BUNDLE    := build/$(APP).app
BIN       := $(BUNDLE)/Contents/MacOS/$(APP)
PLIST     := $(BUNDLE)/Contents/Info.plist
SRC       := Sources/main.swift
SWIFT     := $(shell xcrun -find swiftc)
SDK       := $(shell xcrun --show-sdk-path)

# Signing identity. Defaults to ad-hoc ("-"). Override with your Developer ID
# or Apple Development cert to keep TCC (Accessibility / Input Monitoring)
# grants stable across rebuilds:
#   make build SIGN_ID="Apple Development: Your Name (TEAMID)"
SIGN_ID   ?= -
BUNDLE_ID := app.localdictate

.PHONY: all build clean install run reset-tcc

all: build

build: $(BIN) $(PLIST)
	@codesign --force --deep --options runtime --sign "$(SIGN_ID)" $(BUNDLE)
	@echo "built: $(BUNDLE)"

reset-tcc:
	tccutil reset All $(BUNDLE_ID)
	@echo "TCC reset for $(BUNDLE_ID) — next launch will re-prompt"

$(BIN): $(SRC) | bundle-dirs
	$(SWIFT) -O \
		-sdk $(SDK) \
		-framework Cocoa -framework AVFoundation -framework Carbon -framework Speech \
		$(SRC) -o $(BIN)

$(PLIST): Info.plist | bundle-dirs
	cp Info.plist $(PLIST)

bundle-dirs:
	@mkdir -p $(BUNDLE)/Contents/MacOS

run: build
	open $(BUNDLE)

install: build
	rm -rf /Applications/$(APP).app
	cp -R $(BUNDLE) /Applications/
	@echo "installed to /Applications/$(APP).app"

clean:
	rm -rf build
