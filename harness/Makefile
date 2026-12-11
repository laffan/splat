# Verification harness for the Splat paint engine (Linux, clang + Swift).
#
#   make check     strict syntax/type check of Kernels.metal against a mock
#                  metal_stdlib (catches C++-level mistakes, not Metal-only rules)
#   make psd       PSD reader and writer: round trip, damaged files, and a
#                  cross-check with ImageMagick when it is installed
#   make pencil    a test sheet of the pencil's grades (build/out)
#   make stamp     a test sheet of rubber stamp prints (build/out)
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

.PHONY: all check test run clean psd pencil stamp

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

$(BUILD)/pencil_preview: pencil_preview.cpp engine.cpp engine.h $(SHADERS)/SplatCore.h $(SHADERS)/SplatCompat.h $(SHADERS)/SplatTypes.h | $(BUILD)
	$(CXX) $(CXXFLAGS) pencil_preview.cpp engine.cpp -o $@

# The pencil's grades side by side (8B to 6H, and the pencil before
# grades) on cold-press and smooth paper: build/out/pencil_sheet_*.png
pencil: $(BUILD)/pencil_preview
	mkdir -p $(BUILD)/out
	$(BUILD)/pencil_preview $(BUILD)/out 2
	$(BUILD)/pencil_preview $(BUILD)/out 0
	python3 topng.py $(BUILD)/out

$(BUILD)/stamp_preview: stamp_preview.cpp engine.cpp engine.h $(SHADERS)/SplatCore.h $(SHADERS)/SplatCompat.h $(SHADERS)/SplatTypes.h | $(BUILD)
	$(CXX) $(CXXFLAGS) stamp_preview.cpp engine.cpp -o $@

# Rubber stamps pressed with little, some and full ink, three faces, on
# smooth, graph and cold-press paper: build/out/stamp_s*.png
stamp: $(BUILD)/stamp_preview
	mkdir -p $(BUILD)/out
	python3 stamp_faces.py $(BUILD)/out
	for sf in 0 1 2; do $(BUILD)/stamp_preview $(BUILD)/out $$sf || exit 1; done
	python3 topng.py $(BUILD)/out

$(BUILD)/stroke_test: stroke_test/main.swift $(STROKE_TEST_SRC) | $(BUILD)
	$(SWIFTC) -O $(STROKE_TEST_SRC) stroke_test/main.swift -o $@

PSD_SRC := ../Splat/Engine/PSDCodec.c ../Splat/Engine/PSDCodec.h

# The PSD reader and writer, with the address and undefined-behaviour
# sanitizers where the compiler has them (gcc does here; clang's runtime
# may be missing).
$(BUILD)/psd_test: psd_test/main.c $(PSD_SRC) | $(BUILD)
	gcc -std=gnu11 -O1 -g -fsanitize=address,undefined -Wall -Wextra -Wno-unused-parameter \
	    -I../Splat/Engine ../Splat/Engine/PSDCodec.c psd_test/main.c -lz -lm -o $@ 2>/dev/null || \
	clang -std=gnu11 -O1 -g -Wall -Wextra -Wno-unused-parameter \
	    -I../Splat/Engine ../Splat/Engine/PSDCodec.c psd_test/main.c -lz -lm -o $@

psd: $(BUILD)/psd_test
	$(BUILD)/psd_test
	psd_test/crosscheck.sh $(BUILD)/psd_test

test: $(BUILD)/media_test $(BUILD)/erase_test $(BUILD)/place_test $(BUILD)/stroke_test psd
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
