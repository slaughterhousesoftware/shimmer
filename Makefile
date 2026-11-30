# Glimmer - Mac-native game-streaming client.
#
# EVERYTHING BUT PUBLISH (the dev tier - notarized Release, installed, NOT
# published). Every build here is byte-for-byte what ships - same Developer-ID
# signing, notarization, and STRICT library validation - so there's no
# adhoc/Debug divergence to chase:
#   make                   Build (Release: Dev-ID + notarized) + install to
#                          /Applications. Falls back to adhoc Release w/o a cert.
#   make dev               Run tests, then build + install + relaunch. Inner loop.
#   make reinstall         Build + install + quit-and-relaunch (no tests).
#   make install           Build + install, no relaunch (same as bare `make`).
#   make open              Build + install + open.
#   make release           Build the notarized Release app only (no install).
#   make app               Quick compile-only check (no signing / notarize).
#   make test              Build + run the GlimmerTests unit-test bundle.
#   make uninstall         Remove Shimmer.app.
#   make clean             Remove build outputs.
#
# RELEASE (one published, auto-updatable build - everything flows here):
#   make release-publish   THE release. dist → ZIP + EdDSA-sign → GitHub release +
#                          appcast; existing installs auto-update (Sparkle).
#   make dist              Build-only checkpoint: Release → Developer ID sign →
#                          notarize → staple → DMG (no publish). This is
#                          release-publish's first step; run it alone only to
#                          inspect a DMG before publishing.
#
# ONE-TIME SETUP (signing / notarization / update keys):
#   make creds-init        Write the signing credentials file template.
#   make codesign-setup    Build the signing keychain + import the Developer ID.
#   make setup-notary      Store the notarytool profile.
#   make sparkle-keys      Generate the Sparkle EdDSA update-signing keypair.
#
# PROFILING / TELEMETRY:
#   make profile           Instruments → Time Profiler (CPU).
#   make profile-signposts Instruments → Logging (OSSignposts).
#   make enable-telem      Turn the app's opt-in telemetry exporter on.
#   make disable-telem     Turn the app's opt-in telemetry exporter off.

GLIMMER_APP_DST ?= /Applications/Shimmer.app
CONFIG          ?= Debug
# `.noindex`: Spotlight skips folders with that suffix, so LaunchServices never
# learns about the build products in here. That matters for the login item:
# launchd resolves the helper by BUNDLE ID through LaunchServices, and a
# Spotlight-registered build-dir copy (same id, different cdhash) hijacks the
# lookup and the spawn fails code-signing - see unregister-build-products.
DERIVED         := $(CURDIR)/build.noindex
GLIMMER_APP_SRC := $(DERIVED)/Build/Products/$(CONFIG)/Shimmer.app
OPENSSL_PREFIX  := $(shell brew --prefix openssl@3)
OPUS_PREFIX     := $(shell brew --prefix opus)
STREAM_XCCONFIG := Glimmer/StreamLib.xcconfig
INSTRUMENTS_DIR := $(HOME)/Library/Developer/Xcode/Instruments

# --- Code signing / notarization -------------------------------------------
# DEVELOPER_ID is auto-detected across the keychain search list (including the
# dedicated signing keychain codesign-setup builds) so the Makefile carries no
# per-machine name. Empty on machines without a Developer ID cert → builds
# fall back to adhoc (local dev keeps working). Override on the CLI if needed.
DEVELOPER_ID ?= $(shell security find-identity -v -p codesigning 2>/dev/null | \
                 sed -n 's/.*"\(Developer ID Application: .*\)"/\1/p' | head -1)
# Team ID = the 10-char code in the identity's trailing parens, e.g. 5T7M4RH3F8.
TEAM_ID      := $(shell printf '%s' '$(DEVELOPER_ID)' | sed -n 's/.*(\([A-Z0-9]\{10\}\))$$/\1/p')
# notarytool keychain profile name (created by `make setup-notary`).
NOTARY_PROFILE  ?= glimmer-notary
# Signing credentials file - the ONE secret store the release pipeline reads.
# Plain KEY=value, mode 0600, OUTSIDE the repo (gitleaks never even sees it);
# scripts/signing-creds.sh is the sole reader/writer and refuses loose
# permissions. This replaces the old 1Password-at-build-time flow: `op read`
# needs an interactive signin and the login keychain is locked in SSH/cron/CI
# sessions, so neither can back a non-interactive `make dist`. The owner fills
# the file ONCE (`make creds-init`, see docs/RELEASE.md); everything after that
# is automatic. Override the path per-invocation with
# `make dist SIGNING_CREDS=/path/to/creds` (or GLIMMER_SIGNING_CREDS in env).
SIGNING_CREDS   ?= $(HOME)/.config/shimmer/signing.env
export GLIMMER_SIGNING_CREDS := $(SIGNING_CREDS)
CREDS           := scripts/signing-creds.sh
# Dedicated signing keychain - kept SEPARATE from the login keychain so signing
# setup never touches the user's personal credentials, and so the Developer ID
# key can be imported with `-T /usr/bin/codesign` baked into its ACL (the only
# reliable way to get non-interactive codesign; set-key-partition-list alone
# can't retrofit that onto an already-imported login-keychain key). This is the
# standard CI/CD pattern. Created by `make codesign-setup`.
SIGN_KEYCHAIN   := $(HOME)/Library/Keychains/glimmer-signing.keychain-db
# Without a Developer ID, local builds sign with a stable self-signed identity
# when `make local-signing-setup` has created one, instead of ad hoc. An ad hoc
# signature's identity is its cdhash, new on every build, so every reinstall
# lost Input Monitoring and the background-item approval; this one is the same
# every build, so those grants survive. See scripts/setup-local-signing.sh.
LOCAL_SIGN_ID       := Shimmer Local Signing
LOCAL_SIGN_KEYCHAIN := $(HOME)/Library/Keychains/shimmer-local-signing.keychain-db
LOCAL_SIGN_PASS     := $(HOME)/.config/shimmer/local-signing.pass
ifeq ($(strip $(DEVELOPER_ID)),)
  ifneq ($(wildcard $(LOCAL_SIGN_KEYCHAIN)),)
    LOCAL_SIGNING := 1
  endif
endif
# Version single source of truth: Glimmer/Version.xcconfig (NOT pbxproj).
MARKETING_VERSION := $(shell sed -n 's/^MARKETING_VERSION = \(.*\)/\1/p' Glimmer/Version.xcconfig | tr -d ' ')
DMG_NAME        := Shimmer-$(MARKETING_VERSION).dmg
DIST_DIR        := $(DERIVED)/dist
# Build number (CFBundleVersion) - the monotonic stamp Sparkle keys updates on.
BUILD_NUMBER    := $(shell sed -n 's/^CURRENT_PROJECT_VERSION = \(.*\)/\1/p' Glimmer/Version.xcconfig | tr -d ' ')
# Repo that hosts the Sparkle appcast (GitHub Pages) + release assets - the
# public source repo itself.
RELEASES_REPO   ?= slaughterhousesoftware/shimmer
# Homebrew tap that carries the cask. Empty = no tap yet; the bump is skipped.
TAP_REPO        ?=
export RELEASES_REPO TAP_REPO
# Which release `make brew-bump` points the cask at - the one being built by default.
VERSION         ?= $(MARKETING_VERSION)
SPARKLE_VERSION ?= 2.9.3
export SPARKLE_VERSION

.PHONY: all release install reinstall uninstall clean app sign embed open local-signing-setup \
        reset-stale-tcc \
        profile profile-signposts setup-notary notarize dmg dmg-background dist preflight \
        codesign-setup codesign-teardown ensure-signing dev test \
        creds-init enable-telem disable-telem release-publish sparkle-keys \
        guard-clean-tree brew-bump

# TIER 1 - "everything but publish": the full release pipeline at Release
# (xcodebuild -> inside-out sign -> embed + re-sign dylibs -> notarize -> staple),
# stopping just short of cutting/uploading a DMG, then INSTALLED to /Applications.
# EVERY build goes through this, so what you run is byte-for-byte what ships:
# daemon registration, TCC, and STRICT library validation all behave identically
# - none of the adhoc/Debug divergence that used to cause heisenbugs. `make` /
# `make all` installs it (warning if an older copy is still running); `make dev`
# / `make reinstall` additionally quit + relaunch. TIER 2 - "publish" - is
# `make dist`. Quick compile-only check: `make app`.
all: install

# Build the notarized Release app (everything but publish) WITHOUT installing.
# Without a Dev ID cert: an un-notarized Release, signed with the local identity
# (`make local-signing-setup`, grants survive reinstalls) or else ad hoc.
release:
	@if [ -n "$(strip $(DEVELOPER_ID))" ]; then \
		echo "  ▶ everything-but-publish: Developer ID + notarized (matches release)"; \
		$(MAKE) CONFIG=Release notarize; \
	else \
		echo "  ▶ everything-but-publish: un-notarized Release (no Developer ID cert)"; \
		$(MAKE) CONFIG=Release app embed; \
	fi

# chiaki-ng's libchiaki (PS5 Remote Play), LAN-only flavour, as a static
# library the app links (see scripts/build-libchiaki.sh). Incremental.
libchiaki:
	@scripts/build-libchiaki.sh lan >/dev/null

# Build + run the hostless GlimmerTests unit-test bundle (swift-testing).
# Mirrors the app build invocation (same xcconfig + Homebrew prefixes +
# CODE_SIGNING_ALLOWED=NO) then runs the scheme's Test action. The shared
# Glimmer scheme's BuildAction builds ONLY the app, so `make app`/`make dist`
# are unaffected; only `xcodebuild test` pulls in the GlimmerTests target.
test: libchiaki
	xcodebuild test -project Glimmer.xcodeproj -scheme Glimmer -configuration Debug \
	  -xcconfig $(STREAM_XCCONFIG) OPENSSL_PREFIX=$(OPENSSL_PREFIX) OPUS_PREFIX=$(OPUS_PREFIX) \
	  CODE_SIGNING_ALLOWED=NO -derivedDataPath $(DERIVED) -destination 'platform=macOS'

app: libchiaki
	@echo "▶ Building Shimmer.app ($(CONFIG))..."
	@scripts/export-shimmer-icon.sh
	@scripts/generate-build-info.sh
	xcodebuild -project Glimmer.xcodeproj -scheme Glimmer -configuration $(CONFIG) \
		-xcconfig $(STREAM_XCCONFIG) \
		OPENSSL_PREFIX=$(OPENSSL_PREFIX) \
		OPUS_PREFIX=$(OPUS_PREFIX) \
		CODE_SIGNING_ALLOWED=NO \
		-derivedDataPath $(DERIVED) -destination 'platform=macOS' build
	@install -m 0755 scripts/shimmerctl-launcher.sh "$(GLIMMER_APP_SRC)/Contents/Resources/shimmerctl"
	@install -m 0644 scripts/shimmerctl "$(GLIMMER_APP_SRC)/Contents/Resources/shimmerctl.py"
	@install -m 0644 docs/CLI.md "$(GLIMMER_APP_SRC)/Contents/Resources/CLI.md"
# CODE_SIGNING_ALLOWED=NO: signing is owned EXCLUSIVELY by the `sign` target
# (keychain-pinned, prompt-free). Xcode's Automatic signing during the build
# resolves identities from the login keychain and produces a password prompt
# per nested bundle - the `sign` target re-signs --force --deep right after,
# so xcodebuild's own signatures were pure prompt-noise.

# Make signing robust without prompts, every build:
#  (a) the dedicated signing keychain can lock after the Mac sleeps - re-unlock
#      it with the password from the credentials file (works from ANY session:
#      SSH, cron, CI). Legacy fallback: the login-keychain stash that the old
#      codesign-setup wrote (GUI sessions only - the login keychain is locked
#      elsewhere), kept so pre-creds-file machines don't regress; and
#  (b) a sibling project's keychain (e.g. mx4-signing) can jump ahead in the
#      search list and shadow our partition-list-authorized cert with an
#      identically-named copy that prompts - re-assert ours first.
# No-op (and no prompt) if the signing keychain isn't set up yet - run
# `make codesign-setup` once to create it.
ensure-signing:
	@test -n "$(strip $(DEVELOPER_ID))" || exit 0; \
	test -f "$(SIGN_KEYCHAIN)" || exit 0; \
	others=$$(security list-keychains -d user | sed 's/[" ]//g' | grep -vF "$(SIGN_KEYCHAIN)" || true); \
	security list-keychains -d user -s "$(SIGN_KEYCHAIN)" $$others >/dev/null 2>&1 || true; \
	KCPW=$$($(CREDS) get SIGN_KEYCHAIN_PASSWORD --optional 2>/dev/null || true); \
	if [ -z "$$KCPW" ]; then \
		KCPW=$$(security find-generic-password -a "$(USER)" -s glimmer-signing-kc-pw -w \
			"$$HOME/Library/Keychains/login.keychain-db" 2>/dev/null || true); \
	fi; \
	if [ -n "$$KCPW" ]; then \
		security unlock-keychain -p "$$KCPW" "$(SIGN_KEYCHAIN)" 2>/dev/null || true; \
		if ! security find-identity -p codesigning "$(SIGN_KEYCHAIN)" 2>/dev/null | grep -q "Developer ID"; then \
			P12="$$($(CREDS) get P12_PATH --optional 2>/dev/null || true)"; \
			P12PW="$$($(CREDS) get P12_PASSWORD --optional 2>/dev/null || true)"; \
			if [ -s "$$P12" ] && [ -n "$$P12PW" ]; then \
				security import "$$P12" -k "$(SIGN_KEYCHAIN)" -P "$$P12PW" \
					-T /usr/bin/codesign -T /usr/bin/security 2>/dev/null || true; \
				echo "  ↺ re-imported Developer ID - dedicated keychain had been emptied (auto-heal)"; \
			else \
				echo "  ⚠ Developer ID missing from $(notdir $(SIGN_KEYCHAIN)) and no P12 to auto-heal -" >&2; \
				echo "    codesign will fall back to a non-headless keychain (prompts/errSecInternalComponent)." >&2; \
				echo "    Fix: put P12_PATH+P12_PASSWORD in $$($(CREDS) path 2>/dev/null) (or fill-from-op) and 'make codesign-setup'." >&2; \
			fi; \
		fi; \
		security set-key-partition-list -S apple-tool:,apple:,codesign: \
			-s -k "$$KCPW" "$(SIGN_KEYCHAIN)" >/dev/null 2>&1 || true; \
		echo "  ✓ signing keychain unlocked + authorized + prioritized"; \
	fi

# Inside-out signing (scripts/sign-bundle.sh) - NOT `codesign --deep`. --deep
# clobbers Sparkle's framework/XPC entitlements with Glimmer's (it stamped
# device.usb / moonlight exceptions onto the Sparkle downloader, which breaks the
# sandboxed installer XPC), and Apple deprecated it for distribution. The helper
# signs each nested component preserving its own entitlements, the app last.
# Strict library validation (Glimmer.entitlements) needs the Homebrew dylibs
# embedded + re-signed under our Team ID, which only the Release/Dev-ID path does
# (embed-dylibs). Debug and any adhoc build link the Homebrew copies as-is, so
# they get Glimmer-Debug.entitlements (disable-library-validation). See SECURITY.md.
sign: app ensure-signing
ifeq ($(LOCAL_SIGNING),1)
	@echo "▶ Signing bundle inside-out with the local identity ($(LOCAL_SIGN_ID))..."
	@security unlock-keychain -p "$$(cat "$(LOCAL_SIGN_PASS)")" "$(LOCAL_SIGN_KEYCHAIN)"
	scripts/sign-bundle.sh "$(GLIMMER_APP_SRC)" "$(LOCAL_SIGN_ID)" "$(LOCAL_SIGN_KEYCHAIN)" Glimmer/Glimmer-Debug.entitlements
else ifeq ($(strip $(DEVELOPER_ID)),)
	@echo "▶ Adhoc-signing bundle inside-out (no Developer ID; 'make local-signing-setup' gives a stable identity)..."
	scripts/sign-bundle.sh "$(GLIMMER_APP_SRC)" "-" "" Glimmer/Glimmer-Debug.entitlements
else
	@echo "▶ Signing bundle inside-out with: $(DEVELOPER_ID)"
	scripts/sign-bundle.sh "$(GLIMMER_APP_SRC)" "$(DEVELOPER_ID)" "$(SIGN_KEYCHAIN)" $(if $(filter Release,$(CONFIG)),Glimmer/Glimmer.entitlements,Glimmer/Glimmer-Debug.entitlements)
endif

# Embed + re-sign the Homebrew dylibs. Done AFTER `sign` because embedding
# rewrites the bundle (the app must be signed last); embed-dylibs re-signs the
# whole bundle itself with the same identity. Use this for distribution builds.
embed: sign
ifeq ($(LOCAL_SIGNING),1)
	scripts/embed-dylibs.sh "$(GLIMMER_APP_SRC)" "$(LOCAL_SIGN_ID)" "$(LOCAL_SIGN_KEYCHAIN)"
else
	scripts/embed-dylibs.sh "$(GLIMMER_APP_SRC)" "$(if $(strip $(DEVELOPER_ID)),$(DEVELOPER_ID),-)" "$(if $(strip $(DEVELOPER_ID)),$(SIGN_KEYCHAIN),)"
endif

# One-time: create the stable self-signed identity local builds sign with.
local-signing-setup:
	@scripts/setup-local-signing.sh

# Install the everything-but-publish build (see `release`) to /Applications.
# `reinstall`/`open`/`dev` build on this.
install: release
	@SRC="$(DERIVED)/Build/Products/Release/Shimmer.app"; \
	echo "▶ Installing Shimmer.app to $(GLIMMER_APP_DST)..."; \
	if [ -d "$(GLIMMER_APP_DST)" ]; then echo "  removing existing $(GLIMMER_APP_DST)"; rm -rf "$(GLIMMER_APP_DST)"; fi; \
	cp -R "$$SRC" "$(GLIMMER_APP_DST)"; \
	$(MAKE) --no-print-directory unregister-build-products; \
	COMMIT=$$(sed -nE 's/.*static let commit = "([^"]+)".*/\1/p' Glimmer/BuildInfo.generated.swift); \
	echo "  ✓ installed build $$COMMIT"; \
	if pgrep -x Shimmer >/dev/null 2>&1; then \
		echo "  ⚠ Shimmer is RUNNING an older build - it will NOT load $$COMMIT until you"; \
		echo "    fully QUIT (⌘Q) and relaunch. Run 'make reinstall' to do it automatically."; \
	fi; \
	$(MAKE) --no-print-directory reset-stale-tcc

# The login item ("Be ready at login") is a helper app registered by bundle id;
# launchd resolves that id to a PATH through LaunchServices at spawn time and
# pins the job to the helper's cdhash taken at registration. Spotlight indexes
# the build directory, so every build leaves LaunchServices with extra copies
# of the same bundle id - the helper target's own product
# (Products/<cfg>/Shimmer Login Helper.app), the one nested in the build-dir
# Shimmer.app, and the build-dir app itself - and it happily resolves the
# login item to one of THOSE. Their cdhash never matches the installed
# helper's, so launchd refuses the spawn (`launchctl print` shows `job state =
# spawn failed`, `last exit reason = OS_REASON_CODESIGNING`, `last exit code =
# 78: EX_CONFIG`, thousands of `runs`) while SMAppService still reports the
# item "enabled" - i.e. login launch silently never happens. Measured on
# 2026-09-14: with the stray copies unregistered and the item re-registered,
# launchd spawned the helper cleanly (exit 0). So: after every install, drop
# the build-dir registrations and re-register the installed bundle. The app's
# LoginItemManager.reconcile() then re-registers whenever the installed
# helper's cdhash changed, giving launchd a requirement that matches.
.PHONY: unregister-build-products
unregister-build-products:
	@LSR=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister; \
	for root in "$(DERIVED)" "$(CURDIR)/build"; do \
		for cfg in Debug Release; do \
			P="$$root/Build/Products/$$cfg"; \
			for b in "$$P/Shimmer Login Helper.app" \
			         "$$P/Shimmer.app/Contents/Library/LoginItems/Shimmer Login Helper.app" \
			         "$$P/Shimmer.app"; do \
				[ -d "$$b" ] && "$$LSR" -u "$$b" >/dev/null 2>&1 || true; \
			done; \
		done; \
	done; \
	"$$LSR" -f "$(GLIMMER_APP_DST)" >/dev/null 2>&1 || true; \
	echo "  ✓ LaunchServices: build-dir copies unregistered, installed bundle registered"

# TCC pins a privacy grant to the app's code requirement. With a Developer ID
# signature that is a stable Team ID and a grant survives forever - but an ADHOC
# build (no cert, the default for anyone who just cloned this repo) is pinned to
# the exact cdhash, which changes on EVERY build. The old grant then survives as
# a row in System Settings whose switch is ON while `IOHIDCheckAccess` correctly
# answers denied, because the row points at a binary that no longer exists.
#
# That state is unfalsifiable from inside the app - a stale grant and no grant
# are the same answer - so the app can only keep saying "turn it on", which is
# exactly how this was found. Clearing OUR OWN entry on each adhoc install keeps
# the list honest: the app re-registers with its current requirement the next
# time it asks. Narrow on purpose - one service, one bundle id, never anyone
# else's grants. A Developer ID or locally signed build skips it and keeps its grant.
reset-stale-tcc:
	@if [ -d "$(GLIMMER_APP_DST)" ] && \
	   codesign -dvv "$(GLIMMER_APP_DST)" 2>&1 | grep -q "Signature=adhoc"; then \
		BID=$$(/usr/libexec/PlistBuddy -c "Print CFBundleIdentifier" "$(GLIMMER_APP_DST)/Contents/Info.plist" 2>/dev/null); \
		if [ -n "$$BID" ] && tccutil reset ListenEvent "$$BID" >/dev/null 2>&1; then \
			echo "  ✓ cleared this adhoc build's stale Input Monitoring grant (re-grant on next launch)"; \
		fi; \
	fi

open: install
	open "$(GLIMMER_APP_DST)"

# Build + install + (quit any running instance and) relaunch - guarantees the
# NEW build is the one actually loaded. A running app keeps its old binary in
# memory: installing over the bundle on disk does nothing for the live process,
# and starting a new stream reuses the same instance, so a dev can unknowingly
# test stale code for an hour. Use this when iterating on a dev build. (Builds
# FIRST via the `install` prereq, so a failed build never quits a good session.)
reinstall: install
	@if pgrep -x Shimmer >/dev/null 2>&1; then \
		echo "▶ Quitting the running Shimmer so the new build can load..."; \
		osascript -e 'tell application "Shimmer" to quit' >/dev/null 2>&1 || true; \
		for i in 1 2 3 4 5 6 7 8; do pgrep -x Shimmer >/dev/null 2>&1 || break; sleep 1; done; \
		pkill -x Shimmer >/dev/null 2>&1 || true; \
	fi
	@echo "▶ Relaunching..."; open "$(GLIMMER_APP_DST)"
	@COMMIT=$$(sed -nE 's/.*static let commit = "([^"]+)".*/\1/p' Glimmer/BuildInfo.generated.swift); \
	echo "  ✓ now running build $$COMMIT"

# `make dev` is the inner loop: run the unit tests, THEN build + install +
# relaunch the notarized Release build. Tests run first so a failure skips the
# slow notarize. (Pipeline: `all` build/sign/embed/notarize + `install` stage +
# `reinstall` quit/relaunch.)
dev: test reinstall

uninstall:
	@echo "▶ Uninstalling Shimmer..."
	@rm -rf "$(GLIMMER_APP_DST)"
	@echo "  ✓ removed"

clean:
	rm -rf $(DERIVED)
	@echo "  ✓ cleaned"

# --- Code-signing keychain (CI-grade, non-interactive) ---------------------

# One-time setup: build a DEDICATED signing keychain containing the Developer ID
# identity, imported from the .p12 with `-T /usr/bin/codesign` so codesign gets
# non-interactive access (no "codesign wants to use key" prompt). This is the
# standard CI/CD pattern and is the ONLY reliable fix - the GUI "Allow all" and
# a bare `set-key-partition-list` don't stick on a key that was imported into
# the login keychain without codesign in its ACL.
#
# Non-destructive: creates a separate keychain, never touches the login
# keychain or any existing identity. The .p12 path + passphrase come from the
# credentials file (P12_PATH / P12_PASSWORD - see `make creds-init`). The
# keychain password is read from the credentials file too, or generated in-
# process on first run and stored back there (NEVER the login keychain, which
# is locked in non-GUI sessions), so `make ensure-signing` can re-unlock the
# keychain after a sleep/lock from any session. The keychain is left UNLOCKED
# so codesign can use it immediately; `make codesign-teardown` removes it.
#
# After this, `make embed` / `make dist` find the identity via DEVELOPER_ID
# (auto-detected across all keychains in the search list, including this one).
codesign-setup:
	@echo "▶ Building dedicated signing keychain $(SIGN_KEYCHAIN)..."
	@set -eu; \
	$(CREDS) check >/dev/null; \
	P12="$$($(CREDS) get P12_PATH)"; \
	test -s "$$P12" || { echo "ERR: P12_PATH '$$P12' missing or empty - export the Developer ID cert+key as .p12 first (docs/RELEASE.md)" >&2; exit 1; }; \
	P12PW="$$($(CREDS) get P12_PASSWORD)"; \
	KCPASS="$$($(CREDS) get SIGN_KEYCHAIN_PASSWORD --optional)"; \
	if [ -z "$$KCPASS" ]; then \
		KCPASS="$$(/usr/bin/openssl rand -base64 24)"; \
		$(CREDS) set SIGN_KEYCHAIN_PASSWORD "$$KCPASS"; \
		echo "  ✓ generated keychain password → $$($(CREDS) path)"; \
	fi; \
	if [ ! -f "$(SIGN_KEYCHAIN)" ]; then \
		security create-keychain -p "$$KCPASS" "$(SIGN_KEYCHAIN)"; \
		echo "  ✓ created keychain"; \
	else \
		echo "  • keychain exists - updating in place (preserves the notary profile)"; \
	fi; \
	security set-keychain-settings "$(SIGN_KEYCHAIN)"; \
	security unlock-keychain -p "$$KCPASS" "$(SIGN_KEYCHAIN)"; \
	if ! security find-identity -p codesigning "$(SIGN_KEYCHAIN)" 2>/dev/null | grep -q "Developer ID"; then \
		security import "$$P12" -k "$(SIGN_KEYCHAIN)" -P "$$P12PW" \
			-T /usr/bin/codesign -T /usr/bin/security; \
		echo "  ✓ imported Developer ID"; \
	else \
		echo "  • Developer ID already present - left as is"; \
	fi; \
	security set-key-partition-list -S apple-tool:,apple:,codesign: \
		-s -k "$$KCPASS" "$(SIGN_KEYCHAIN)" >/dev/null; \
	security list-keychains -d user -s "$(SIGN_KEYCHAIN)" \
		$$(security list-keychains -d user | sed 's/[" ]//g'); \
	echo "  ✓ signing keychain ready (codesign authorized, non-interactive)"
	@security find-identity -v -p codesigning "$(SIGN_KEYCHAIN)" | grep "Developer ID" || true

# Remove the dedicated signing keychain (drops it from the search list too).
codesign-teardown:
	@echo "▶ Removing $(SIGN_KEYCHAIN)..."
	@security list-keychains -d user -s \
		$$(security list-keychains -d user | sed 's/[" ]//g' | grep -v glimmer-signing) 2>/dev/null || true
	@security delete-keychain "$(SIGN_KEYCHAIN)" 2>/dev/null || true
	@echo "  ✓ removed"

# --- Notarization / distribution -------------------------------------------

# One-time setup: store the Apple ID app-specific password as a notarytool
# credential profile IN THE DEDICATED SIGNING KEYCHAIN (--keychain). The default
# would be the login keychain, which is locked in SSH/cron/CI sessions - the
# dedicated keychain is the one ensure-signing already knows how to unlock from
# the credentials file, so `notarytool submit` works from any session. Reads
# APPLE_ID / APPLE_APP_PASSWORD (+ optional APPLE_TEAM_ID) from the credentials
# file. Re-run only if the app-specific password rotates (edit the creds file
# first). Requires `make codesign-setup` to have created the keychain.
setup-notary:
	@echo "▶ Storing notary profile '$(NOTARY_PROFILE)' in the signing keychain..."
	@set -eu; \
	test -f "$(SIGN_KEYCHAIN)" || { echo "ERR: no signing keychain - run 'make codesign-setup' first (the profile lives there)" >&2; exit 1; }; \
	$(CREDS) missing APPLE_ID APPLE_APP_PASSWORD SIGN_KEYCHAIN_PASSWORD \
		|| { echo "  fill those in ($$($(CREDS) path)), then re-run - 'make dist' runs this automatically" >&2; exit 1; }; \
	APPLE_ID="$$($(CREDS) get APPLE_ID)"; \
	APP_PW="$$($(CREDS) get APPLE_APP_PASSWORD)"; \
	TEAM="$$($(CREDS) get APPLE_TEAM_ID --optional)"; \
	[ -n "$$TEAM" ] || TEAM='$(TEAM_ID)'; \
	[ -n "$$TEAM" ] || { echo "ERR: no team id - set APPLE_TEAM_ID in the creds file (no Developer ID cert to derive it from)" >&2; exit 1; }; \
	KCPW="$$($(CREDS) get SIGN_KEYCHAIN_PASSWORD)"; \
	security unlock-keychain -p "$$KCPW" "$(SIGN_KEYCHAIN)"; \
	xcrun notarytool store-credentials "$(NOTARY_PROFILE)" \
		--apple-id "$$APPLE_ID" --team-id "$$TEAM" --password "$$APP_PW" \
		--keychain "$(SIGN_KEYCHAIN)"; \
	echo "  ✓ notary profile stored (dedicated keychain - readable from any session)"

# Notarize the already-signed bundle: zip → submit (waits) → staple. Requires a
# Developer ID signature (the adhoc fallback can't notarize) and a stored
# notary profile (run `make setup-notary` first). Re-runs ensure-signing right
# before the submit because the Release build that precedes it is long enough
# for a sleep to re-lock the keychain holding the profile. The profile lookup
# probes the dedicated keychain first (where the current setup-notary stores
# it, readable any session) and falls back to notarytool's default search
# (login keychain) for profiles stored by the old setup-notary - a metadata
# probe only, so it never prompts.
notarize: embed
	@test -n "$(strip $(DEVELOPER_ID))" || { echo "ERR: no Developer ID cert - can't notarize" >&2; exit 1; }
	@$(MAKE) --no-print-directory ensure-signing
	@echo "▶ Notarizing $(GLIMMER_APP_SRC)..."
	@rm -f "$(DERIVED)/Glimmer-notarize.zip"
	ditto -c -k --sequesterRsrc --keepParent "$(GLIMMER_APP_SRC)" "$(DERIVED)/Glimmer-notarize.zip"
	@NKC=""; \
	if security find-generic-password -s com.apple.gke.notary.tool "$(SIGN_KEYCHAIN)" >/dev/null 2>&1 \
		|| security dump-keychain "$(SIGN_KEYCHAIN)" 2>/dev/null | grep -q notary; then \
		NKC="--keychain $(SIGN_KEYCHAIN)"; \
		echo "  ▶ notary profile '$(NOTARY_PROFILE)' (dedicated keychain)"; \
	else \
		echo "  ▶ notary profile '$(NOTARY_PROFILE)' (default keychain search - legacy)"; \
	fi; \
	xcrun notarytool submit "$(DERIVED)/Glimmer-notarize.zip" \
		--keychain-profile "$(NOTARY_PROFILE)" $$NKC --wait
	xcrun stapler staple "$(GLIMMER_APP_SRC)"
	@rm -f "$(DERIVED)/Glimmer-notarize.zip"
	@echo "  ✓ notarized + stapled"
	@spctl --assess --type execute --verbose=2 "$(GLIMMER_APP_SRC)" || true

# Build a distributable DMG from the signed (and ideally notarized) bundle.
# scripts/make-dmg.sh does the hdiutil + Finder-AppleScript dance (background
# art, window bounds, icon positions, baked .DS_Store) with no Homebrew
# dependency; it degrades to a plain-but-installable DMG if Finder scripting is
# unavailable, so a release never fails over cosmetics. Same output path/name as
# before, so `dist`, `release-publish`, and the Homebrew bump are unaffected.
dmg:
	@test -d "$(GLIMMER_APP_SRC)" || { echo "ERR: build first (make release embed)" >&2; exit 1; }
	@echo "▶ Building $(DMG_NAME)..."
	@rm -rf "$(DIST_DIR)" && mkdir -p "$(DIST_DIR)"
	@scripts/make-dmg.sh "$(GLIMMER_APP_SRC)" "$(DIST_DIR)/$(DMG_NAME)" "Shimmer $(MARKETING_VERSION)"
	@# The DMG itself is signed, notarized and stapled too, so the download
	@# passes Gatekeeper on its own (spctl -t install), not just the app inside.
	@if [ -n "$(strip $(DEVELOPER_ID))" ]; then \
		echo "▶ Signing + notarizing $(DMG_NAME)..."; \
		codesign --force --timestamp --keychain "$(SIGN_KEYCHAIN)" -s "$(DEVELOPER_ID)" "$(DIST_DIR)/$(DMG_NAME)" && \
		xcrun notarytool submit "$(DIST_DIR)/$(DMG_NAME)" --keychain-profile "$(NOTARY_PROFILE)" \
			--keychain "$(SIGN_KEYCHAIN)" --wait && \
		xcrun stapler staple "$(DIST_DIR)/$(DMG_NAME)" && \
		spctl -a -vv -t install "$(DIST_DIR)/$(DMG_NAME)"; \
	fi
	@echo "  ✓ $(DIST_DIR)/$(DMG_NAME)"
	@shasum -a 256 "$(DIST_DIR)/$(DMG_NAME)"

# Regenerate the DMG window background art (scripts/dmg/*.png). Committed, so
# this only needs re-running when the layout or palette changes - keep it in
# step with the geometry in scripts/make-dmg.sh.
dmg-background:
	@scripts/generate-dmg-background.swift

# Fail-fast gate for `make dist`: verify every non-interactive ingredient
# BEFORE the long Release build, so a missing cert/creds/profile surfaces in
# seconds instead of after minutes of compiling. SELF-BOOTSTRAPPING: the first
# run writes the creds template itself and says exactly
# which keys to fill; once the file is complete, the notary profile is stored
# automatically and a legacy login-keychain stash migrates into the file on
# the spot - the whole first-run flow is "make dist, fill 4 values, make dist".
# Human input is required ONLY for the secrets themselves. All probes are
# prompt-free: identity listing and generic-password lookups are metadata
# searches that work on locked keychains.
preflight:
	@set -eu; \
	echo "▶ Preflight (release signing)..."; \
	test -n "$(strip $(DEVELOPER_ID))" || { echo "ERR: no 'Developer ID Application' identity - run 'make codesign-setup' (docs/RELEASE.md)" >&2; exit 1; }; \
	echo "  ✓ identity: $(DEVELOPER_ID)"; \
	if ! $(CREDS) check >/dev/null 2>&1; then \
		$(CREDS) init >/dev/null; \
		echo "ERR: first run - signing credentials needed." >&2; \
		echo "  A template was just written to: $$($(CREDS) path)" >&2; \
		echo "  Fill in: APPLE_ID APPLE_APP_PASSWORD (and P12_PATH P12_PASSWORD if the" >&2; \
		echo "  signing keychain ever needs rebuilding), then re-run 'make dist' -" >&2; \
		echo "  notary setup and keychain migration are automatic from there." >&2; \
		exit 1; \
	fi; \
	echo "  ✓ creds file: $$($(CREDS) path)"; \
	if ! $(CREDS) missing APPLE_ID APPLE_APP_PASSWORD 2>/dev/null; then \
		echo "  ▶ fetching missing keys from 1Password (approve the prompt)..."; \
		$(CREDS) fill-from-op || true; \
		$(CREDS) missing APPLE_ID APPLE_APP_PASSWORD \
			|| { echo "  fill those in (or set OP_SOURCE - see the template), then re-run 'make dist'" >&2; exit 1; }; \
	fi; \
	if ! $(CREDS) get SIGN_KEYCHAIN_PASSWORD --optional | grep -q . ; then \
		if KCPW="$$(security find-generic-password -a "$(USER)" -s glimmer-signing-kc-pw -w \
				"$$HOME/Library/Keychains/login.keychain-db" 2>/dev/null)"; then \
			$(CREDS) set SIGN_KEYCHAIN_PASSWORD "$$KCPW"; \
			echo "  ✓ migrated keychain password from the legacy login-keychain stash"; \
		fi; \
	fi; \
	if ! security find-generic-password -s com.apple.gke.notary.tool >/dev/null 2>&1 \
		&& ! security dump-keychain "$(SIGN_KEYCHAIN)" 2>/dev/null | grep -q notary; then \
		echo "  ▶ no notary profile yet - storing it now (automatic setup-notary)..."; \
		$(MAKE) --no-print-directory setup-notary; \
	fi; \
	echo "  ✓ notary profile present"

# One-time: write the signing credentials file template (mode 0600, outside the
# repo) and print where it landed. Fill in the values, then `make codesign-setup`
# and `make setup-notary`. See docs/RELEASE.md for the full one-time checklist.
creds-init:
	@$(CREDS) init

# Release-integrity gate: refuse to build a release from a dirty worktree. A
# dirty tree means the bundle can contain uncommitted changes the tag won't
# capture, so the GPLv3 source at the tag wouldn't reproduce the binary (the .48
# regression). Catches both unstaged AND staged changes. Reused by dist (and
# thus release-publish). Commit or stash first.
guard-clean-tree:
	@git diff --quiet HEAD || { echo "ERROR: refusing to build a release from a dirty worktree (commit or stash first)"; exit 1; }
	@git diff --cached --quiet || { echo "ERROR: refusing to build a release with staged changes (commit or stash first)"; exit 1; }

# Full distribution pipeline: clean-tree gate → preflight (fail fast, see above)
# → clean Release → Developer ID sign + embed → notarize + staple → DMG. The
# DMG's app is stapled, so it passes Gatekeeper offline on any Mac.
# Non-interactive from any session once the one-time setup is done (creds file +
# codesign-setup + setup-notary - docs/RELEASE.md).
dist: guard-clean-tree
	$(MAKE) CONFIG=Release preflight clean app notarize dmg

# --- Auto-update publication (Sparkle) -------------------------------------

# One-time: generate the EdDSA (ed25519) update-signing keypair. The PRIVATE key
# is stored in the signing creds file (SPARKLE_ED_PRIVATE_KEY) so publishing is
# prompt-free from any session; the PUBLIC key is printed for Info.plist's
# SUPublicEDKey. Idempotent - re-running just reprints the public key. BACK UP the
# private key: it is the ROOT OF UPDATE TRUST; losing it means no client can
# auto-update past the last signed build, and a leak lets anyone sign a malicious
# update Glimmer will install.
sparkle-keys:
	@set -eu; \
	TOOLS="$$(scripts/sparkle-tools.sh)"; \
	if $(CREDS) get SPARKLE_ED_PRIVATE_KEY --optional | grep -q .; then \
		echo "  • SPARKLE_ED_PRIVATE_KEY already in $$($(CREDS) path)"; \
	else \
		TMPD="$$(mktemp -d)"; trap 'rm -rf "$$TMPD"' EXIT; \
		"$$TOOLS/generate_keys" --account shimmer >/dev/null 2>&1 || true; \
		"$$TOOLS/generate_keys" --account shimmer -x "$$TMPD/key" >/dev/null 2>&1; \
		$(CREDS) set SPARKLE_ED_PRIVATE_KEY "$$(cat "$$TMPD/key")"; \
		echo "  ✓ private key stored in $$($(CREDS) path) - BACK IT UP"; \
	fi; \
	echo "  SUPublicEDKey for Info.plist:"; \
	"$$TOOLS/generate_keys" --account shimmer -p

# Build + notarize + staple (via `dist`), then publish a Sparkle update: ZIP the
# notarized bundle, EdDSA-sign it (key from the creds file), upload the ZIP + DMG
# to the public glimmer GitHub release, and update the Pages-hosted appcast.xml.
# Prompt-free once the one-time signing / notary / sparkle-keys setup is done.
# Bump Glimmer/Version.xcconfig + commit FIRST - the appcast version comes from
# HEAD; the public repo at the tag is the GPL corresponding source.
release-publish: dist
	@scripts/publish-release.sh \
		"$(MARKETING_VERSION)" "$(BUILD_NUMBER)" \
		"$(DERIVED)/Build/Products/Release/Shimmer.app" \
		"$(DIST_DIR)" "$(RELEASES_REPO)"
	@[ -z "$(TAP_REPO)" ] || scripts/homebrew-bump.sh "$(MARKETING_VERSION)" || { \
		echo "" >&2; \
		echo "WARNING: Shimmer $(MARKETING_VERSION) IS published (release + appcast) -" >&2; \
		echo "  only the Homebrew cask bump failed. Recover with: make brew-bump" >&2; \
		exit 1; \
	}

# Point the Homebrew cask at the published release: download the DMG, checksum
# it, and push version + sha256 to the tap ($(TAP_REPO)). `release-publish` runs
# this last; run it by hand to recover from a failed bump, or to re-point the
# cask at an older tag with `make brew-bump VERSION=2026.8.13`.
# Idempotent - a cask already matching the published DMG makes no commit.
brew-bump:
	@scripts/homebrew-bump.sh "$(VERSION)"

# Profile under Instruments → Time Profiler. CPU hotspots only - for the
# OSSignpost-driven per-frame timeline, use `make profile-signposts`. Both
# targets depend on `install` so they pick up the freshly-signed bundle from
# /Applications/Glimmer.app. Traces land in ~/Library/Developer/Xcode/Instruments
# with a date-stamped name; double-click in Finder to open in Instruments.
#
# Use the Release configuration for steady-state numbers - Debug builds have
# overflow checks + `-Onone` so they're not representative:
#
#   make release && make profile
#
# Time limit is 60s for Time Profiler (long enough for a full stream startup
# + a minute of gameplay), 120s for the Logging template (signposts need more
# wall-clock to accumulate meaningful per-frame samples at 60Hz).
profile: install
	@echo "▶ Launching Shimmer under Instruments (Time Profiler)..."
	@mkdir -p "$(INSTRUMENTS_DIR)"
	xcrun xctrace record \
	    --template "Time Profiler" \
	    --launch "$(GLIMMER_APP_DST)" \
	    --output "$(INSTRUMENTS_DIR)/$(shell date +%Y%m%d-%H%M%S)-Shimmer.trace" \
	    --time-limit 60s

# Profile under Instruments → Logging template, which surfaces OSSignposts as
# intervals/events on the timeline. This is the right tool for Glimmer's hot
# paths because every interesting boundary (decode submit→complete, network
# handshake, pairing flow) is already wired with OSSignposter calls. After
# the trace opens in Instruments:
#
#   1. Drag the "os_signpost" track into view.
#   2. Filter by subsystem `com.kevinbpatel.shimmer`.
#   3. Examine DecodeFrame interval p50/p99 (target: <8ms p99 at 4K60).
#
# See docs/PROFILING.md for the full playbook.
profile-signposts: install
	@echo "▶ Launching Shimmer under Instruments (Logging - OSSignposts)..."
	@mkdir -p "$(INSTRUMENTS_DIR)"
	xcrun xctrace record \
	    --template "Logging" \
	    --launch "$(GLIMMER_APP_DST)" \
	    --output "$(INSTRUMENTS_DIR)/$(shell date +%Y%m%d-%H%M%S)-Shimmer-signposts.trace" \
	    --time-limit 120s

# Toggle the app's opt-in telemetry exporter. The remote-sink setup
# (scripts/telem-client.sh) is a local, gitignored extension point - provide your
# own if you run a Prometheus/Loki rig; these targets no-op it when it's absent.
enable-telem:
	@[ -x scripts/telem-client.sh ] && scripts/telem-client.sh enable || echo "  • no scripts/telem-client.sh (optional local rig setup) - skipping"
	@defaults write com.kevinbpatel.shimmer telemetryEnabled -bool YES
	@echo "  ✓ app telemetry exporter ON - relaunch Shimmer to pick it up"

disable-telem:
	@[ -x scripts/telem-client.sh ] && scripts/telem-client.sh disable || true
	@defaults write com.kevinbpatel.shimmer telemetryEnabled -bool NO
	@echo "  ✓ app telemetry exporter OFF - relaunch Shimmer to pick it up"
