# Verification harness for the Splat paint engine (Linux, clang + Swift).
#
#   make check     strict syntax/type check of Kernels.metal against a mock
#                  metal_stdlib (catches C++-level mistakes, not Metal-only rules)
#   make run       build everything, render all scenarios on all surfaces
#                  into build/out/*.png
#
# SWIFTC defaults to swiftc on PATH.

SWIFTC   ?= swiftc
CXX      := clang++
SHADERS  := ../Splat/Shaders
CXXFLAGS := -std=c++17 -O2 -fopenmp -DSPLAT_HARNESS -flax-vector-conversions=none \
            -Wall -Wextra -Wno-unused-parameter -I. -I$(SHADERS)
BUILD    := build
SCENARIOS := ink wash pencil oil mixed interact blend
SURFACES  := 0 1 2

.PHONY: all check test run clean

all: $(BUILD)/run $(BUILD)/strokegen

$(BUILD):
	mkdir -p $(BUILD)/out

$(BUILD)/run: run.cpp engine.cpp engine.h $(SHADERS)/SplatCore.h $(SHADERS)/SplatCompat.h $(SHADERS)/SplatTypes.h | $(BUILD)
	$(CXX) $(CXXFLAGS) run.cpp engine.cpp -o $@

$(BUILD)/strokegen: strokegen/main.swift ../Splat/Engine/StrokeEngine.swift ../Splat/Engine/StrokeDocument.swift | $(BUILD)
	$(SWIFTC) -O ../Splat/Engine/StrokeEngine.swift ../Splat/Engine/StrokeDocument.swift strokegen/main.swift -o $@

check:
	$(CXX) -std=c++17 -fsyntax-only -x c++ -D__METAL_VERSION__=300 -flax-vector-conversions=none \
	    -Wall -Wno-unknown-attributes -Wno-unused-function -Imock_metal -I$(SHADERS) $(SHADERS)/Kernels.metal
	@echo "Kernels.metal: mock compile OK"
	@# Metal's own type names can't name a variable (C++ allows it, so the
	@# mock compile misses it).
	@! grep -nE '\b(float|int|uint|bool)[234]?[[:space:]]+(half|half[234]|bool[234]|char[234]?|uchar[234]?|short[234]?|ushort[234]?)[[:space:]]*[=;,)]' \
	    $(SHADERS)/*.h $(SHADERS)/*.metal || (echo "a Metal type name used as a variable"; false)
	@echo "Metal names: OK"

$(BUILD)/media_test: media_test.cpp engine.cpp engine.h $(SHADERS)/SplatCore.h $(SHADERS)/SplatCompat.h $(SHADERS)/SplatTypes.h | $(BUILD)
	$(CXX) $(CXXFLAGS) media_test.cpp engine.cpp -o $@

$(BUILD)/erase_test: erase_test.cpp engine.cpp engine.h $(SHADERS)/SplatCore.h $(SHADERS)/SplatCompat.h $(SHADERS)/SplatTypes.h | $(BUILD)
	$(CXX) $(CXXFLAGS) erase_test.cpp engine.cpp -o $@

$(BUILD)/place_test: place_test.cpp engine.cpp engine.h $(SHADERS)/SplatCore.h $(SHADERS)/SplatCompat.h $(SHADERS)/SplatTypes.h | $(BUILD)
	$(CXX) $(CXXFLAGS) place_test.cpp engine.cpp -o $@

STROKE_TEST_SRC := ../Splat/Engine/StrokeEngine.swift ../Splat/Engine/CanvasTiles.swift \
                   ../Splat/Engine/ImageExport.swift ../Splat/Engine/StrokeDocument.swift

$(BUILD)/stroke_test: stroke_test/main.swift $(STROKE_TEST_SRC) | $(BUILD)
	$(SWIFTC) -O $(STROKE_TEST_SRC) stroke_test/main.swift -o $@

test: $(BUILD)/media_test $(BUILD)/erase_test $(BUILD)/place_test $(BUILD)/stroke_test
	$(BUILD)/stroke_test
	OMP_NUM_THREADS=1 $(BUILD)/media_test
	$(BUILD)/erase_test
	$(BUILD)/place_test

run: all
	@for sc in $(SCENARIOS); do \
	    $(BUILD)/strokegen $$sc $(BUILD)/$$sc.dabs || exit 1; \
	    for sf in $(SURFACES); do \
	        $(BUILD)/run $(BUILD)/$$sc.dabs $$sf $(BUILD)/out/$${sc}_s$$sf || exit 1; \
	    done; \
	done
	python3 topng.py $(BUILD)/out

clean:
	rm -rf $(BUILD)
