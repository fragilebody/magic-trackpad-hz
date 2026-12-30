TARGET      := magic-trackpad-hz
LABEL       := com.fragilebody.magic-trackpad-hz
BIN_DIR     := $(HOME)/.local/bin
PLIST_DIR   := $(HOME)/Library/LaunchAgents
LOG_DIR     := $(HOME)/Library/Logs
PLIST_PATH  := $(PLIST_DIR)/$(LABEL).plist
UID         := $(shell id -u)

CFLAGS      := -O2 -Wall -Wextra -fobjc-arc
LDFLAGS     := -framework Foundation -framework IOKit

.PHONY: all clean install uninstall

all: $(TARGET)

$(TARGET): src/main.m
	clang $(CFLAGS) $(LDFLAGS) -o $@ $<

install: $(TARGET)
	mkdir -p "$(BIN_DIR)" "$(PLIST_DIR)" "$(LOG_DIR)"
	cp "$(TARGET)" "$(BIN_DIR)/$(TARGET)"
	sed -e 's|__BIN_PATH__|$(BIN_DIR)/$(TARGET)|g' \
	    -e 's|__LOG_DIR__|$(LOG_DIR)|g' \
	    launchd/$(LABEL).plist.in > "$(PLIST_PATH)"
	-launchctl bootout gui/$(UID)/$(LABEL) 2>/dev/null
	launchctl bootstrap gui/$(UID) "$(PLIST_PATH)"

uninstall:
	-launchctl bootout gui/$(UID)/$(LABEL) 2>/dev/null
	rm -f "$(PLIST_PATH)" "$(BIN_DIR)/$(TARGET)"

clean:
	rm -f $(TARGET)
