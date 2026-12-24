.DEFAULT_GOAL := help

APP_NAME      := Maskerade
PROJECT       := $(APP_NAME).xcodeproj
PROJECT_PBX   := $(PROJECT)/project.pbxproj
SCHEME        := $(APP_NAME)
DERIVED_DATA  := build/DerivedData
DEBUG_APP     := $(DERIVED_DATA)/Build/Products/Debug/$(APP_NAME).app
RELEASE_APP   := $(DERIVED_DATA)/Build/Products/Release/$(APP_NAME).app
INSTALL_DIR   := /Applications
INSTALLED_APP := $(INSTALL_DIR)/$(APP_NAME).app
PROJECT_DIRS  := $(shell find Sources Tests Resources -type d 2>/dev/null)

.PHONY: help project build release package test test-release screenshots run install uninstall clean

help: ## List available commands
	@echo "Available commands:"
	@awk 'BEGIN {FS = ":.*## "} /^[a-zA-Z0-9_-]+:.*## / {printf "  \033[36m%-14s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)

$(PROJECT_PBX): project.yml $(PROJECT_DIRS)
	@command -v xcodegen >/dev/null 2>&1 || { echo "Error: xcodegen not found (install with: brew install xcodegen)" >&2; exit 1; }
	xcodegen generate
	@touch "$(PROJECT_PBX)"

project: ## Generate Maskerade.xcodeproj with XcodeGen
	@command -v xcodegen >/dev/null 2>&1 || { echo "Error: xcodegen not found (install with: brew install xcodegen)" >&2; exit 1; }
	xcodegen generate
	@touch "$(PROJECT_PBX)"

build: $(PROJECT_PBX) ## Build Debug configuration
	xcodebuild build \
		-project "$(PROJECT)" \
		-scheme "$(SCHEME)" \
		-configuration Debug \
		-destination platform=macOS \
		-derivedDataPath "$(DERIVED_DATA)"

release: $(PROJECT_PBX) ## Build universal Release configuration
	xcodebuild build \
		-project "$(PROJECT)" \
		-scheme "$(SCHEME)" \
		-configuration Release \
		-destination generic/platform=macOS \
		-derivedDataPath "$(DERIVED_DATA)" \
		ARCHS="arm64 x86_64" \
		ONLY_ACTIVE_ARCH=NO \
		ENABLE_HARDENED_RUNTIME=NO \
		CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO \
		MASKERADE_AUTO_UPDATE_ENABLED=NO

package: ## Build local ad-hoc universal DMG
	./scripts/release.sh --allow-adhoc --skip-notarize --skip-tests

test: $(PROJECT_PBX) ## Run unit tests
	xcodebuild test \
		-project "$(PROJECT)" \
		-scheme "$(SCHEME)" \
		-destination platform=macOS \
		-derivedDataPath "$(DERIVED_DATA)"

test-release: ## Run release pipeline tests
	./scripts/test-release-pipeline.sh

screenshots: $(PROJECT_PBX) ## Regenerate dark and light popover screenshots for README and site
	./scripts/generate-popover-screenshots.sh

run: build ## Build Debug and launch Maskerade.app
	open "$(DEBUG_APP)"

install: release ## Build Release and install to /Applications
	codesign --verify --deep --strict "$(RELEASE_APP)"
	rm -rf "$(INSTALLED_APP)"
	ditto "$(RELEASE_APP)" "$(INSTALLED_APP)"
	codesign --verify --deep --strict "$(INSTALLED_APP)"
	@echo "Installed $(INSTALLED_APP)"

uninstall: ## Remove Maskerade.app from /Applications
	rm -rf "$(INSTALLED_APP)"

clean: ## Remove build artifacts and generated Xcode project
	rm -rf build "$(PROJECT)"
