.PHONY: build install launch logs clean

APK := build/ds-spatial.apk
PKG := dev.dsworkspace.spatial
ACT := $(PKG)/.SpatialActivity

build:
	@chmod +x scripts/build_apk.sh
	@./scripts/build_apk.sh

install: build
	@adb install -r -g "$(APK)"

launch:
	@adb shell pm grant "$(PKG)" android.permission.CAMERA || true
	@adb shell am force-stop "$(PKG)" || true
	@adb shell am start -n "$(ACT)"

logs:
	@adb logcat -s DSW_XR:I DSW_GL:I DSW_DEC:I DSW_CAM:I

clean:
	@rm -rf build
