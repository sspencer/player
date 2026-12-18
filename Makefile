SWIFT_BUILD_FLAGS ?= --build-system native
CLT_FW := /Library/Developer/CommandLineTools/Library/Developer/Frameworks
TEST_FLAGS := $(if $(wildcard $(CLT_FW)/Testing.framework),-Xswiftc -F$(CLT_FW) -Xlinker -F$(CLT_FW) -Xlinker -rpath -Xlinker $(CLT_FW),)

.PHONY: build test clean

build:
	swift build $(SWIFT_BUILD_FLAGS) -c release

test:
	swift test $(SWIFT_BUILD_FLAGS) $(TEST_FLAGS)

clean:
	swift package clean
