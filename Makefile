.PHONY: help install uninstall test test-cli test-mac test-spatial build-agent build-spatial install-spatial build-app app status connect control mirror doctor

PREFIX ?= $(HOME)/.local/bin
CLI_ENTRY := $(CURDIR)/cli/bin/dsw

help:
	@echo "ds-workspace commands:"
	@echo "  make install         Link 'dsw' and 'ds-workspace' into $(PREFIX)"
	@echo "  make build-agent     Cross-compile ARM64 static /dev/uhid daemon (zig cc)"
	@echo "  make build-spatial   Build pure native OpenXR SixDof + GLES3 APK (glasses-spatial)"
	@echo "  make install-spatial Build, install & launch DS Workspace 6DoF on INMO Future"
	@echo "  make build-app       Build & sign macOS menu bar app (DSWorkspace.app)"
	@echo "  make app             Launch DSWorkspace.app (Double Right-Option + 6DoF Spatial Hub)"
	@echo "  make test            Run all Python CLI + Swift Core + C++ Spatial unit tests"
	@echo "  make connect      Connect to glasses (USB -> Wi-Fi auto switch)"
	@echo "  make status       Show live glasses telemetry & spatial windows"
	@echo "  make control      Start wireless UHID keyboard+mouse control (scrcpy)"
	@echo "  make mirror       Start wireless 1080p mirror + UHID control"
	@echo "  make doctor       Run full environment and glasses diagnostics"

install:
	@mkdir -p "$(PREFIX)"
	@chmod +x "$(CLI_ENTRY)"
	@ln -sfn "$(CLI_ENTRY)" "$(PREFIX)/dsw"
	@ln -sfn "$(CLI_ENTRY)" "$(PREFIX)/ds-workspace"
	@echo "Installed: $(PREFIX)/dsw -> $(CLI_ENTRY)"
	@echo "Installed: $(PREFIX)/ds-workspace -> $(CLI_ENTRY)"

uninstall:
	@rm -f "$(PREFIX)/dsw" "$(PREFIX)/ds-workspace"
	@echo "Removed dsw and ds-workspace from $(PREFIX)"

build-agent:
	@$(MAKE) -C "$(CURDIR)/glasses-agent"

build-spatial:
	@$(MAKE) -C "$(CURDIR)/glasses-spatial" build

install-spatial:
	@$(MAKE) -C "$(CURDIR)/glasses-spatial" install launch

build-app:
	@bash "$(CURDIR)/mac-app/scripts/build_app.sh"

app:
	@"$(CLI_ENTRY)" app

test-cli:
	@PYTHONPATH="$(CURDIR)/cli" python3 -m unittest discover -s "$(CURDIR)/cli/tests" -v

test-mac:
	@cd "$(CURDIR)/mac-app" && swift test

test-spatial:
	@clang++ -std=c++20 -O2 -Wall -Wextra "$(CURDIR)/glasses-spatial/tests/test_spatial_workspace.cpp" -o /tmp/dsw_test_spatial && /tmp/dsw_test_spatial && rm -f /tmp/dsw_test_spatial

test: test-cli test-mac test-spatial

connect:
	@"$(CLI_ENTRY)" connect

status:
	@"$(CLI_ENTRY)" status

control:
	@"$(CLI_ENTRY)" control

mirror:
	@"$(CLI_ENTRY)" mirror

doctor:
	@"$(CLI_ENTRY)" doctor
