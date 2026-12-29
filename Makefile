SWIFTC ?= swiftc
PYTHON ?= python3
BUILD ?= .build/manual
CORE := $(wildcard Sources/WAUICore/*.swift)
CLI := $(wildcard Sources/WAUI/*.swift)
.PHONY: all build test
all: build
build: $(BUILD)/wa-ui
$(BUILD)/libWAUICore.a: $(CORE) Sources/CSQLite/module.modulemap Sources/CSQLite/shim.h
	mkdir -p $(BUILD)
	$(SWIFTC) -swift-version 5 -emit-module -emit-library -static -module-name WAUICore -I Sources/CSQLite $(CORE) -emit-module-path $(BUILD)/WAUICore.swiftmodule -o $@
$(BUILD)/wa-ui: $(BUILD)/libWAUICore.a $(CLI)
	$(SWIFTC) -swift-version 5 -I Sources/CSQLite -I $(BUILD) -L $(BUILD) -lWAUICore -lsqlite3 $(CLI) -o $@
$(BUILD)/wa-ui-tests: $(BUILD)/libWAUICore.a Tests/WAUICoreTests/main.swift
	$(SWIFTC) -swift-version 5 -I Sources/CSQLite -I $(BUILD) -L $(BUILD) -lWAUICore -lsqlite3 Tests/WAUICoreTests/main.swift -o $@
test: $(BUILD)/wa-ui-tests
	$(BUILD)/wa-ui-tests
	$(PYTHON) Tests/WAUIRegressionTests/run.py --build "$(BUILD)" --swiftc "$(SWIFTC)"
