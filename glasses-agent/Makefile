.PHONY: all clean

BUILD_DIR := build
TARGET := $(BUILD_DIR)/ds-glasses-agent-arm64
BRIDGE_JAR := $(BUILD_DIR)/dsw-bridge.jar
DX_CACHE := $(HOME)/.cache/ds-workspace/dx.jar
DX_URL := https://repo1.maven.org/maven2/com/jakewharton/android/repackaged/dalvik-dx/9.0.0_r3/dalvik-dx-9.0.0_r3.jar

all: $(TARGET) $(BRIDGE_JAR)

$(TARGET): src/main.c src/protocol.h
	@mkdir -p $(BUILD_DIR)
	zig cc -target aarch64-linux-musl -std=c11 -O2 -s -static -Wall -Wextra src/main.c -o $(TARGET)
	@ls -lh $(TARGET)

$(DX_CACHE):
	@mkdir -p $(dir $(DX_CACHE))
	curl -sSL --max-time 30 -o $(DX_CACHE) "$(DX_URL)"

$(BRIDGE_JAR): bridge/DSWAndroidBridge.java $(DX_CACHE)
	@mkdir -p $(BUILD_DIR)/bridge-classes
	javac -Xlint:-options --release 8 -d $(BUILD_DIR)/bridge-classes bridge/DSWAndroidBridge.java
	@(cd $(BUILD_DIR)/bridge-classes && java -cp "$(DX_CACHE)" com.android.dx.command.Main --dex --output="../dsw-bridge.jar" DSWAndroidBridge.class)
	@rm -rf $(BUILD_DIR)/bridge-classes
	@ls -lh $(BRIDGE_JAR)

clean:
	rm -rf $(BUILD_DIR)
