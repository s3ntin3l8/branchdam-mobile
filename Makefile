.PHONY: all check test lint check-libc-overlay contract-sync android android-test ios-test ios-compile-mock mobile-build mobile-build-android mobile-build-ios screenshots screenshots-landing clean file-length file-length-update

UNAME_S := $(shell uname -s)

# Simulator for the two iOS XCTest steps below. Empty means "resolve one at
# recipe time" with scripts/ios-sim-dest.sh (an available iPhone under the
# newest iOS runtime); `make ios-test IOS_DEST=id=<udid>` passes its own
# destination through unchanged. The recipe fails if nothing resolves.
IOS_DEST ?=
IOS_XCTEST = @dest='$(IOS_DEST)'; \
	if [ -z "$$dest" ]; then dest=$$(./scripts/ios-sim-dest.sh) || exit 1; fi; \
	echo "==> iOS simulator destination: $$dest"; \
	xcodebuild test -project ios/BranchDamApp.xcodeproj -scheme BranchDamApp -destination "$$dest" CODE_SIGNING_ALLOWED=NO

# The iOS app links the gomobile-bound Go core. It is gitignored, so a fresh
# checkout or worktree has none and `xcodebuild test` cannot link without it.
# Declared as a file target so the iOS test steps below build it once when it
# is missing and rebuild it only when a Go input is newer (tests excluded).
IOS_XCFRAMEWORK := ios/Frameworks/branchdam.xcframework
IOS_XCFRAMEWORK_SRC := $(filter-out %_test.go,$(wildcard *.go core/*/*.go) $(shell find third_party -name '*.go' 2>/dev/null)) go.mod go.sum core/go.mod core/go.sum scripts/build-mobile.sh

$(IOS_XCFRAMEWORK): $(IOS_XCFRAMEWORK_SRC)
	./scripts/build-mobile.sh --ios-only

# Recipe line shared by the two iOS test steps. third_party/ is in the inputs
# because the vendored modernc libc overlay compiles into the framework (go.mod
# `replace`), so re-running scripts/update-libc-overlay.sh must rebuild it.
# The leading `+` matters: make only recognises a recursive line by the literal
# $(MAKE) in the unexpanded recipe, and a variable hides it, so without `+`
# `make -j` loses the jobserver and `make -n` stops descending into this step.
BUILD_IOS_XCFRAMEWORK = +@$(MAKE) --no-print-directory $(IOS_XCFRAMEWORK)

all: check

FILELENGTH ?= GOTOOLCHAIN=auto go run github.com/s3ntin3l8/filelength/cmd/filelength@v0.1.0

file-length: ## Check that no file grew past 1200 code lines (ratchet baseline: .filelength-baseline.json)
	$(FILELENGTH)

file-length-update: ## After a split: lower or drop baseline entries that shrank
	$(FILELENGTH) -update

check: lint test

test:
	cd core && go test -race -v ./...
	cd . && go test -race -v ./.
ifeq ($(UNAME_S),Darwin)
	@echo "==> Running iOS unit tests..."
	$(BUILD_IOS_XCFRAMEWORK)
	$(IOS_XCTEST)
else
	@echo "==> Linux detected: Skipping iOS xcodebuild tests."
endif

# BRANCHDAM points at a branchDAM checkout (default: a sibling directory).
BRANCHDAM ?= ../branchdam
# Refresh core/client/testdata/contract from branchDAM's generated
# agent-API fixtures, then run the conformance tests against them.
# contract-sync copies the fixtures of a clean branchDAM checkout, records
# its commit in SOURCE and runs the conformance tests. If `make lint` then
# flags a fixture value as a secret (detect-secrets), refresh the baseline:
# detect-secrets scan --baseline .secrets.baseline
contract-sync:
	@test -d "$(BRANCHDAM)/docs/contract/fixtures" || { echo "no $(BRANCHDAM)/docs/contract/fixtures -- set BRANCHDAM=<branchdam checkout>"; exit 1; }
	@git -C "$(BRANCHDAM)" rev-parse --is-inside-work-tree >/dev/null 2>&1 || { echo "$(BRANCHDAM) is not a git checkout; SOURCE needs its commit -- use a clone"; exit 1; }
	@test -z "$$(git -C "$(BRANCHDAM)" status --porcelain -- docs/contract/fixtures)" || { echo "$(BRANCHDAM)/docs/contract/fixtures has uncommitted changes; SOURCE would name a commit without them -- commit first"; exit 1; }
	rm -f core/client/testdata/contract/*.json
	cp "$(BRANCHDAM)"/docs/contract/fixtures/*.json core/client/testdata/contract/
	git -C "$(BRANCHDAM)" log -1 --format='branchdam %H %s' -- docs/contract/fixtures > core/client/testdata/contract/SOURCE
	@test -s core/client/testdata/contract/SOURCE || { echo "no commit touches $(BRANCHDAM)/docs/contract/fixtures; SOURCE is empty"; exit 1; }
	cd core && go test ./client/ ./engine/ -run Contract -count=1

# The patched modernc.org/libc overlay must track the version go.mod requires
# (a sqlite bump pulls libc forward); a stale overlay builds sqlite against the
# wrong libc. Fix with scripts/update-libc-overlay.sh <version>.
check-libc-overlay:
	@have=$$(sed -n 's/.*overlay of `modernc.org\/libc` `\(v[^`]*\)`.*/\1/p' third_party/modernc.org/libc/README.md | head -1); \
	for f in go.mod core/go.mod; do \
	  need=$$(awk '$$1=="modernc.org/libc" && $$2 ~ /^v/ {print $$2} $$1=="require" && $$2=="modernc.org/libc" {print $$3}' $$f | head -1); \
	  [ -n "$$need" ] && [ "$$have" = "$$need" ] || { echo "libc overlay is '$$have' but $$f requires '$$need': run scripts/update-libc-overlay.sh <version>"; exit 1; }; \
	done

lint: check-libc-overlay
	pre-commit run --all-files
	cd core && go vet ./...
	cd . && go vet ./.

android:
	cd android && if [ -f "./gradlew" ]; then ./gradlew assembleDebug; fi

# Single gradlew invocation runs unit tests and release compilation in one daemon pass.
android-test:
	cd android && if [ -f "./gradlew" ]; then ./gradlew testDebugUnitTest compileReleaseKotlin; fi

# Build the gomobile-bound branchdam library (Android AAR + iOS xcframework).
# Produces android/app/libs/branchdam.aar and ios/Frameworks/BranchDam.xcframework.
# Sub-issue A replaces the legacy ios-framework target; old name removed.
mobile-build:
	./scripts/build-mobile.sh

mobile-build-android:
	./scripts/build-mobile.sh --android-only

mobile-build-ios:
	./scripts/build-mobile.sh --ios-only

# Android screenshots from a headless emulator paired with a throwaway
# branchDAM demo (../branchDAM, `make demo`). See scripts/screenshots.sh.
# A relative OUT is resolved against this repo's root.
OUT ?= docs/screenshots
screenshots:
	./scripts/screenshots.sh --out "$(OUT)"

# The same capture named for personal-landing (<scene>-mobile.png, 1170x2532;
# visual-kit's landing contract). OUT is required: it is a delivery directory.
screenshots-landing:
	@test -n "$(filter command line,$(origin OUT))" || { echo "usage: make screenshots-landing OUT=<dir>"; exit 2; }
	./scripts/screenshots.sh --landing --out "$(OUT)"

ios-test:
ifeq ($(UNAME_S),Darwin)
	$(BUILD_IOS_XCFRAMEWORK)
	$(IOS_XCTEST)
else
	@echo "==> Linux detected: xcodebuild is unavailable on Linux."
endif

ios-compile-mock:
ifeq ($(UNAME_S),Darwin)
	$(BUILD_IOS_XCFRAMEWORK)
	@dest='$(IOS_DEST)'; \
	if [ -z "$$dest" ]; then dest=$$(./scripts/ios-sim-dest.sh) || exit 1; fi; \
	echo "==> iOS simulator destination (mock compile): $$dest"; \
	xcodebuild build-for-testing -project ios/BranchDamApp.xcodeproj -scheme BranchDamApp -destination "$$dest" CODE_SIGNING_ALLOWED=NO SWIFT_ACTIVE_COMPILATION_CONDITIONS='$$(inherited) BRANCHDAM_ALLOW_MOCK_CORE'
else
	@echo "==> Linux detected: xcodebuild is unavailable on Linux."
endif

clean:
	rm -rf dist/ coverage.txt core/coverage.txt \
		android/app/libs/branchdam.aar \
		ios/Frameworks/branchdam.xcframework \
		ios/Frameworks/BranchDam.xcframework \
		ios/BranchDamCore.xcframework
	cd android && if [ -f "./gradlew" ]; then ./gradlew clean; fi
