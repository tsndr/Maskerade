.DEFAULT_GOAL := help

APP_NAME      := Maskerade
PROJECT       := $(APP_NAME).xcodeproj
SCHEME        := $(APP_NAME)
DERIVED_DATA  := build/DerivedData
DEBUG_APP     := $(DERIVED_DATA)/Build/Products/Debug/$(APP_NAME).app
RELEASE_APP   := $(DERIVED_DATA)/Build/Products/Release/$(APP_NAME).app
INSTALL_DIR   := /Applications
INSTALLED_APP := $(INSTALL_DIR)/$(APP_NAME).app

.PHONY: help project build release package test test-release run install uninstall clean

help: ## List available commands
	@echo "Available commands:"
	@awk 'BEGIN {FS = ":.*## "} /^[a-zA-Z0-9_-]+:.*## / {printf "  \033[36m%-14s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)

$(PROJECT): project.yml
	xcodegen generate

project: ## Generate Maskerade.xcodeproj with XcodeGen
	xcodegen generate

build: $(PROJECT) ## Build Debug configuration
	xcodebuild build \
		-project $(PROJECT) \
		-scheme $(SCHEME) \
		-configuration Debug \
		-destination platform=macOS \
		-derivedDataPath $(DERIVED_DATA)

release: $(PROJECT) ## Build Release configuration
	xcodebuild build \
		-project $(PROJECT) \
		-scheme $(SCHEME) \
		-configuration Release \
		-destination platform=macOS \
		-derivedDataPath $(DERIVED_DATA)

package: $(PROJECT) ## Build local ad-hoc universal DMG
	./scripts/release.sh --allow-adhoc --skip-notarize --skip-tests

test: $(PROJECT) ## Run unit tests
	xcodebuild test \
		-project $(PROJECT) \
		-scheme $(SCHEME) \
		-destination platform=macOS \
		-derivedDataPath $(DERIVED_DATA)

test-release: ## Run release pipeline tests
	./scripts/test-release-pipeline.sh

run: build ## Build Debug and launch Maskerade.app
	open $(DEBUG_APP)

install: release ## Build Release and install to /Applications
	rm -rf $(INSTALLED_APP)
	ditto $(RELEASE_APP) $(INSTALLED_APP)
	codesign --verify --deep --strict $(INSTALLED_APP)
	@echo "Installed $(INSTALLED_APP)"

uninstall: ## Remove Maskerade.app from /Applications
	rm -rf $(INSTALLED_APP)

clean: ## Remove build artifacts and generated Xcode project
	rm -rf build $(PROJECT)
