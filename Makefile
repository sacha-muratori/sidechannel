# Sidechannel. Everything installs under your user account, nothing system wide.
DATA_DIR  := $(HOME)/Library/Application Support/SRERadar
APP_DIR   := $(HOME)/Applications
AGENT     := $(HOME)/Library/LaunchAgents/com.sre-radar.collector.plist
LABEL     := com.sre-radar.collector
INTERVAL  ?= 20
UID_NUM   := $(shell id -u)

.PHONY: help test build install install-app start stop uninstall collect dry-run demo snapshot logs status restart apply-config dist icon slack-token model-key forget-secrets

help:
	@echo "make test         run the collector tests (no network)"
	@echo "make build        build dist/Sidechannel.app"
	@echo "make install-app  build, install and (re)start the app. Does NOT start reading Slack"
	@echo "make apply-config copy config.local.json (your channel list) into place, keeping a backup"
	@echo "make demo         load sample data to preview the app (never overwrites real data)"
	@echo "make dry-run      print the prompt and command, call nothing"
	@echo "make collect      run the collector once now, in this terminal"
	@echo "make start        start the scheduled collector (INTERVAL=20 minutes)"
	@echo "make install      install-app + start, in one step"
	@echo "make stop         stop the scheduled collector"
	@echo "make restart      run the scheduled collector now"
	@echo "make logs         follow the collector log"
	@echo "make status       show scheduled job status and last topics update"
	@echo "make snapshot     render the panel to dist/snapshot.png (uses demo data)"
	@echo "make uninstall    remove app and scheduled job (keeps your data)"

test:
	python3 collector/test_collect.py
	python3 collector/test_actions.py

# Your own settings live in config.local.json (not committed). This validates the
# file, shows which private channels it enables, and copies it into the data folder.
apply-config:
	@test -f config.local.json || { echo "No config.local.json. Copy collector/config.example.json to config.local.json and edit it."; exit 1; }
	@python3 -c "import json;c=json.load(open('config.local.json'));p=c.get('private_channels',[]);print('Private channels that will be read (%d):'%len(p));[print('  #'+n) for n in p];print('Muted:',c.get('mute_channels') or '(none)')"
	@mkdir -p "$(DATA_DIR)"
	@test ! -f "$(DATA_DIR)/config.json" || cp "$(DATA_DIR)/config.json" "$(DATA_DIR)/config.backup.json"
	cp config.local.json "$(DATA_DIR)/config.json"
	@echo "Config applied. It is used from the next collector run."
	@# Tabs belong to the app once they exist: tabs.local.json only seeds a new install.
	@test ! -f tabs.local.json || test -f "$(DATA_DIR)/tabs.json" || { cp tabs.local.json "$(DATA_DIR)/tabs.json" && echo "Tabs seeded from tabs.local.json."; }

build:
	./scripts/bundle.sh

# The installer: a disk image. Open it, drag Sidechannel onto Applications, done.
# The disk and the .dmg file both get the app icon. Staging happens in a fresh temporary
# folder, which macOS cleans up by itself.
dist: build
	@set -e; work="$$(mktemp -d)"; stage="$$work/Sidechannel"; mkdir -p "$$stage" "$$work/mount"; \
	cp -R dist/Sidechannel.app "$$stage/"; ln -s /Applications "$$stage/Applications"; \
	cp app/AppIcon.icns "$$stage/.VolumeIcon.icns"; \
	hdiutil create -quiet -volname Sidechannel -srcfolder "$$stage" -format UDRW -ov "$$work/rw.dmg"; \
	hdiutil attach -quiet -nobrowse -mountpoint "$$work/mount" "$$work/rw.dmg"; \
	SetFile -a C "$$work/mount"; \
	hdiutil detach -quiet "$$work/mount"; \
	hdiutil convert -quiet "$$work/rw.dmg" -format UDZO -ov -o dist/Sidechannel.dmg; \
	swift scripts/set_icon.swift app/AppIcon.icns dist/Sidechannel.dmg
	@echo "Made dist/Sidechannel.dmg"

# Draw the app icon again (only needed after changing scripts/make_icon.swift).
icon:
	@set -e; work="$$(mktemp -d)"; mkdir -p "$$work/AppIcon.iconset"; \
	swift scripts/make_icon.swift "$$work/icon-1024.png"; \
	for s in 16 32 128 256 512; do \
	    sips -z $$s $$s "$$work/icon-1024.png" --out "$$work/AppIcon.iconset/icon_$${s}x$${s}.png" >/dev/null; \
	    d=$$(( s * 2 )); \
	    sips -z $$d $$d "$$work/icon-1024.png" --out "$$work/AppIcon.iconset/icon_$${s}x$${s}@2x.png" >/dev/null; \
	done; \
	iconutil -c icns "$$work/AppIcon.iconset" -o app/AppIcon.icns; \
	mkdir -p dist; cp "$$work/icon-1024.png" dist/icon-1024.png
	@echo "Made app/AppIcon.icns"

install-app: build
	mkdir -p "$(DATA_DIR)/collector" "$(APP_DIR)"
	rm -f "$(DATA_DIR)/collector/prompt.md"
	cp collector/collect.py collector/actions.py collector/localkeys.py collector/model_api.py collector/slack_source.py collector/prompt_*.md "$(DATA_DIR)/collector/"
	@test -f "$(DATA_DIR)/config.json" || cp collector/config.example.json "$(DATA_DIR)/config.json"
	@# Quit a running copy first: macOS keeps the old version in memory otherwise.
	-@pkill -x SRERadar 2>/dev/null && sleep 1 || true
	@# The app was called SRERadar.app before the rename: remove that copy too.
	rm -rf "$(APP_DIR)/Sidechannel.app" "$(APP_DIR)/SRERadar.app"
	cp -R dist/Sidechannel.app "$(APP_DIR)/Sidechannel.app"
	open "$(APP_DIR)/Sidechannel.app"
	@echo ""
	@echo "App installed and (re)started. Reopen it any time with:  open ~/Applications/Sidechannel.app"

start:
	@test -f "$(DATA_DIR)/collector/collect.py" || { echo "Run 'make install-app' first."; exit 1; }
	mkdir -p "$(HOME)/Library/LaunchAgents"
	sed -e "s|__DATA_DIR__|$(DATA_DIR)|g" -e "s|__HOME__|$(HOME)|g" \
	    -e "s|__INTERVAL_SECONDS__|$$(( $(INTERVAL) * 60 ))|g" \
	    launchd/$(LABEL).plist.template > "$(AGENT)"
	-launchctl bootout gui/$(UID_NUM)/$(LABEL) 2>/dev/null
	@# bootout is not instant: retry the load for a few seconds
	@for i in 1 2 3 4 5; do \
	    launchctl bootstrap gui/$(UID_NUM) "$(AGENT)" 2>/dev/null && break; \
	    test $$i = 5 && { echo "Could not load the scheduled job."; exit 1; }; \
	    sleep 1; \
	done
	@echo "Collector scheduled every $(INTERVAL) minutes. The first run starts now (see: make logs)."

install: install-app start

stop:
	-launchctl bootout gui/$(UID_NUM)/$(LABEL) 2>/dev/null
	rm -f "$(AGENT)"

uninstall: stop
	rm -rf "$(APP_DIR)/Sidechannel.app" "$(APP_DIR)/SRERadar.app"
	@echo "Removed app and job. Your data is still in: $(DATA_DIR)"
	@echo "Delete it too with: rm -rf \"$(DATA_DIR)\""

restart:
	@# No -k: a run that is already in progress is left to finish, not killed.
	launchctl kickstart gui/$(UID_NUM)/$(LABEL)
	@echo "Collector triggered (or already running). Watch it with: make logs"

collect:
	SRE_RADAR_DATA="$(DATA_DIR)" python3 collector/collect.py --force

dry-run:
	SRE_RADAR_DATA="$(DATA_DIR)" python3 collector/collect.py --dry-run

demo:
	SRE_RADAR_DATA="$(DATA_DIR)" python3 scripts/demo.py

snapshot: build
	@rm -rf dist/snapshot-data && mkdir -p dist/snapshot-data
	SRE_RADAR_DATA="$(CURDIR)/dist/snapshot-data" python3 scripts/demo.py
	SRE_RADAR_DATA="$(CURDIR)/dist/snapshot-data" SRE_RADAR_EXPAND="C1:a" \
	    dist/Sidechannel.app/Contents/MacOS/SRERadar --snapshot "$(CURDIR)/dist/snapshot.png"
	@echo "Wrote dist/snapshot.png"

logs:
	tail -f "$(DATA_DIR)/collector.log"

status:
	-launchctl print gui/$(UID_NUM)/$(LABEL) | grep -E "state|last exit|run interval"
	@python3 -c "import json;d=json.load(open('$(DATA_DIR)/topics.json'));print('topics:',len(d['topics']),'| demo:',bool(d.get('demo')),'| updated:',d.get('updated_at'),'| error:',d.get('last_error'))" 2>/dev/null || echo "no topics.json yet"

# Store a secret in the macOS Keychain. You type or paste it at the prompt: it is not shown,
# not written to a file and not kept in the shell history.
slack-token:
	@echo "Paste your Slack token (xoxp-...) and press Return. Nothing is shown while you type."
	@security add-generic-password -U -s sidechannel-slack-token -a "$$USER" -w

model-key:
	@echo "Paste the API key of your model provider and press Return. Nothing is shown while you type."
	@security add-generic-password -U -s sidechannel-model-key -a "$$USER" -w

forget-secrets:
	-@security delete-generic-password -s sidechannel-slack-token >/dev/null 2>&1
	-@security delete-generic-password -s sidechannel-model-key >/dev/null 2>&1
	@echo "Removed the Slack token and the model key from the Keychain, if they were there."
