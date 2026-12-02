# Light build: one clang call per file, no parallel jobs needed.
CC = clang
# ENGINE_DEFS: build-time engine settings for experiments, such as ENGINE_DEFS=-DHV_TLB_BITS=12 (core/cpu.h).
ENGINE_DEFS ?= -DHV_TLB_BITS=13
CFLAGS = -std=c11 -Wall -Wextra -O3 -g -Icore -Ihost -Idevices $(ENGINE_DEFS)
B = build

CORE = $(B)/classify.o $(B)/operands.o $(B)/translate.o $(B)/dispatch.o $(B)/mmu.o $(B)/memop.o \
       $(B)/exception.o $(B)/sysreg.o $(B)/machine.o $(B)/window.o
HOST = $(B)/jit_region.o $(B)/enter.o $(B)/disk.o
DEV = $(B)/pvg_lite.o $(B)/pvg_metal.o $(B)/gicv3.o $(B)/timer.o $(B)/pl011.o $(B)/pl031.o $(B)/cfg.o $(B)/bdif.o $(B)/pcie.o \
      $(B)/virtio.o $(B)/virtio_blk.o $(B)/virtio_net.o $(B)/virtio_input.o $(B)/virtio_snd.o $(B)/virtio_usb.o $(B)/virtio_balloon.o $(B)/xhci.o $(B)/vmapple.o $(B)/aes.o $(B)/pl061.o $(B)/metallib.o $(B)/fdt.o $(B)/linuxvirt.o $(B)/virtio_gpu.o $(B)/vgpu_virgl.o $(B)/vgpu_metal.o
ENGINE = $(CORE) $(HOST)
METAL_LIBS = -framework Foundation -framework QuartzCore -framework Metal -framework IOSurface -framework CoreGraphics -framework ImageIO -framework UniformTypeIdentifiers

TESTS = $(B)/test_classify $(B)/test_jit_region $(B)/test_operands $(B)/test_jit $(B)/test_mem \
        $(B)/test_mmu $(B)/test_exc $(B)/test_devices $(B)/test_shutdown

all: $(TESTS) $(B)/hengevm $(B)/hengevm-ref $(B)/hvsparse

# Mac-only test tool: the same machine with the CPU on Hypervisor.framework, for comparing runs.
$(B)/hengevm-ref: host/hvf_ref.c host/hvf_ref.entitlements $(ENGINE) $(DEV)
	$(CC) $(CFLAGS) host/hvf_ref.c $(ENGINE) $(DEV) -framework Hypervisor $(METAL_LIBS) -o $@
	codesign -s - -f --entitlements host/hvf_ref.entitlements $@

# Mac-only graphics device (ParavirtualizedGraphics.framework, as QEMU uses it).
# Built for an older deployment target: the framework's memory callbacks are
# marked obsolete in macOS 27 without a documented replacement.
$(B)/pvg_metal.o: devices/pvg_metal.m devices/*.h core/*.h host/*.h | $(B)
	$(CC) $(CFLAGS) -fobjc-arc -Wno-unused-parameter -Wno-deprecated-declarations -c $< -o $@
$(B)/vgpu_metal.o: devices/vgpu_metal.m devices/*.h core/*.h host/*.h | $(B)
	$(CC) $(CFLAGS) -fobjc-arc -Wno-unused-parameter -Wno-deprecated-declarations -c $< -o $@
$(B)/pvg_mac.o: devices/pvg_mac.m devices/*.h core/*.h host/*.h | $(B)
	$(CC) -fobjc-arc -O3 -g -Wall -mmacosx-version-min=15.2 -Icore -Ihost -Idevices -c $< -o $@

# User-mode NAT for the NIC: Homebrew's libslirp (brew install libslirp).
SLIRP_CFLAGS = $(shell pkg-config --cflags slirp)
SLIRP_LIBS = $(shell pkg-config --libs slirp)
$(B)/net_slirp.o: host/net_slirp.c host/*.h devices/*.h core/*.h | $(B)
	$(CC) $(CFLAGS) $(SLIRP_CFLAGS) -c $< -o $@
$(B)/dns_proxy.o: host/dns_proxy.c host/dns_proxy.h core/machine.h | $(B)
	$(CC) $(CFLAGS) -c $< -o $@

RB = $(B)/restore
RESTORE_PKGS = libplist-2.0 libusbmuxd-2.0 libimobiledevice-1.0 libimobiledevice-glue-1.0 libtatsu-1.0 libzip libcurl
RESTORE_CFLAGS = -O3 -w -DHAVE_CONFIG_H -Ithird_party/restore_config -Ithird_party -Ithird_party/libusb-1.0 \
                 -Ithird_party/libirecovery/include $(shell pkg-config --cflags $(RESTORE_PKGS) 2>/dev/null)
RESTORE_LIBS = $(shell pkg-config --libs $(RESTORE_PKGS) 2>/dev/null) -lz
IRECV_SRC = third_party/libirecovery/src/libirecovery.c
MUXD_SRC = $(wildcard third_party/usbmuxd/src/*.c)
IDR_SRC = $(wildcard third_party/idevicerestore/src/*.c)
RESTORE_OBJ = $(patsubst third_party/%.c,$(RB)/%.o,$(IRECV_SRC) $(MUXD_SRC) $(IDR_SRC))

# The helper that runs inside macOS on a virtual Mac (share.c serves it to the guest).
$(B)/henge-agent: tools/henge-agent.m
	@mkdir -p $(B)
	env -u SDKROOT -u IPHONEOS_DEPLOYMENT_TARGET xcrun --sdk macosx clang -arch arm64 -mmacosx-version-min=12.0 -fobjc-arc -Wall -Wextra -O3 -framework AppKit $< -o $@
	codesign -f -s - $@

# Compressed in the app: tools that sign an IPA would try to sign a bare Mach-O too.
# The terminal's shell and developer tools, which the app puts in the user's Toolchain (ios/Henge/ProjectMaker.swift):
# raw deflate of JSON, name to base64. Packed: a loose program in the app would have to be signed.
$(B)/henge-tools.z: tools/phone-kit/sh.c tools/phone-kit/devtools.py | $(B)
	env -u SDKROOT xcrun --sdk iphoneos clang -w -O1 -target arm64-apple-ios17.0 tools/phone-kit/sh.c -o $(B)/kit-sh
	python3 tools/phone-kit/devtools.py --names > $(B)/kit-names
	python3 -I -c 'import base64,json,sys,zlib; o=zlib.compressobj(9,zlib.DEFLATED,-15); d=json.dumps({n: base64.b64encode(open(f,"rb").read()).decode() for n,f in zip(("sh","devtools.py","devtools.names"),sys.argv[2:])},sort_keys=True).encode(); open(sys.argv[1],"wb").write(o.compress(d)+o.flush())' $@ $(B)/kit-sh tools/phone-kit/devtools.py $(B)/kit-names
$(B)/henge-agent.gz: $(B)/henge-agent
	gzip -9 -n -c $< > $@

$(B)/share.o: host/share.c host/share.h
	$(CC) $(CFLAGS) -c $< -o $@

$(B)/hengevm: host/main.c $(ENGINE) $(DEV) $(B)/pvg_mac.o $(B)/net_slirp.o $(B)/dns_proxy.o $(B)/share.o $(B)/audio_mac.o $(B)/vm.o $(B)/snapshot.o $(B)/usb_host.o $(B)/mac-restore/libhengerestore.a
	$(CC) $(CFLAGS) host/main.c $(ENGINE) $(DEV) $(B)/pvg_mac.o $(B)/net_slirp.o $(B)/dns_proxy.o $(B)/share.o $(B)/audio_mac.o $(B)/vm.o $(B)/snapshot.o $(B)/usb_host.o $(B)/mac-restore/libhengerestore.a -lz -lcompression -framework Foundation -framework CFNetwork -framework Security -framework SystemConfiguration -framework IOKit $(SLIRP_LIBS) -framework AudioToolbox -framework ParavirtualizedGraphics -framework Metal -framework IOSurface \
	    -framework Foundation -framework CoreGraphics -framework ImageIO -framework UniformTypeIdentifiers -framework CoreFoundation \
	    -framework AppKit -framework QuartzCore -o $@

# mmu.c and window.c (which its TLB drops call): no SIMD (hv_tlb_refill runs with the guest's SIMD registers live).
$(B)/mmu.o: core/mmu.c core/*.h host/*.h | $(B)
	$(CC) $(CFLAGS) -mgeneral-regs-only -c $< -o $@
$(B)/window.o: core/window.c core/*.h host/*.h | $(B)
	$(CC) $(CFLAGS) -mgeneral-regs-only -c $< -o $@
$(B)/%.o: core/%.c core/*.h host/*.h | $(B)
	$(CC) $(CFLAGS) -c $< -o $@
$(B)/%.o: host/%.c host/*.h core/*.h devices/*.h | $(B)
	$(CC) $(CFLAGS) -c $< -o $@
$(B)/%.o: host/%.S | $(B)
	$(CC) -c $< -o $@
$(B)/%.o: devices/%.c devices/*.h core/*.h host/*.h | $(B)
	$(CC) $(CFLAGS) $(MAC_SAN) -c $< -o $@

$(B)/test_classify: tests/test_classify.c tests/classify_cases.s $(B)/classify.o
	$(CC) $(CFLAGS) $^ -o $@
$(B)/test_jit_region: tests/test_jit_region.c $(B)/jit_region.o
	$(CC) $(CFLAGS) $^ -o $@
$(B)/test_operands: tests/test_operands.c tests/operand_cases.s $(B)/operands.o
	$(CC) $(CFLAGS) $^ -o $@
$(B)/test_mmu: tests/test_mmu.c $(ENGINE)
	$(CC) $(CFLAGS) tests/test_mmu.c $(ENGINE) -o $@
$(B)/test_revive: tests/test_revive.c $(ENGINE)
	$(CC) $(CFLAGS) tests/test_revive.c $(ENGINE) -o $@

# Translated-code density on real arm64 binaries (nothing runs): build/density <mach-o>...
$(B)/density: tests/density.c $(ENGINE)
	$(CC) $(CFLAGS) tests/density.c $(ENGINE) -o $@

$(B)/test_shutdown: tests/test_shutdown.c $(ENGINE)
	$(CC) $(CFLAGS) $^ -o $@

# Native app lifecycle with real devices and networking; no restore assets.
$(B)/test_dns_lifecycle: tests/test_dns_lifecycle.c $(B)/dns_proxy.o
	$(CC) $(CFLAGS) $^ -o $@

$(B)/test_vm_lifecycle: tests/test_vm_lifecycle.c ios/Henge/Native/henge-vm.c $(ENGINE) $(DEV) $(B)/vm.o $(B)/snapshot.o $(B)/audio_mac.o $(B)/net_slirp.o $(B)/dns_proxy.o $(B)/share.o $(B)/usb_host.o
	$(CC) $(CFLAGS) -Iios/Henge/Native $^ $(SLIRP_LIBS) $(METAL_LIBS) -framework AudioToolbox -lcompression -o $@

test-vm-lifecycle: $(B)/test_vm_lifecycle
	$(B)/test_vm_lifecycle
.PHONY: test-vm-lifecycle

$(B)/test_pvg_lifecycle: tests/test_pvg_lifecycle.m $(ENGINE) $(DEV)
	$(CC) $(CFLAGS) -fobjc-arc $^ $(METAL_LIBS) -o $@

$(B)/hvsparse: tools/hvsparse_main.c host/hvsparse.c host/diskgrow.c host/hvsparse.h | $(B)
	$(CC) $(CFLAGS) -fblocks tools/hvsparse_main.c host/hvsparse.c host/diskgrow.c -lz -lcompression -o $@

# Block-level tests: test_X.c plus X_programs.S, run natively and through the JIT.
$(B)/test_devices: tests/test_devices.c tests/devices_programs.S tests/harness.S tests/harness.h $(ENGINE) $(DEV)
	$(CC) $(CFLAGS) -Itests tests/test_devices.c tests/devices_programs.S tests/harness.S $(ENGINE) $(DEV) $(METAL_LIBS) -o $@
$(B)/test_%: tests/test_%.c tests/%_programs.S tests/harness.S tests/harness.h $(ENGINE)
	$(CC) $(CFLAGS) -Itests tests/test_$*.c tests/$*_programs.S tests/harness.S $(ENGINE) -o $@

# HV_EL0_WINDOW (core/window.c), once per setting of its knobs. Not part of `make test`: the feature is off unless asked for.
test-window: $(B)/test_window
	@for e in "" "HV_WINDOW_PAGES=64" "HV_WINDOW_PAGES=64 HV_WINDOW_EVICT=0" "HV_WINDOW_AROUND=0" "HV_WINDOW_AROUND=4 HV_WINDOW_PAGES=256" "HV_WINDOW_PAGES=65536"; do \
	    echo "== test_window $$e"; env $$e $(B)/test_window || exit 1; done
.PHONY: test-window

test: all
	@ulimit -s 65520; for t in $(TESTS); do echo "== $$t"; $$t || exit 1; done # a test keeps a whole HvCpu (2 MB of TLB and more) on its stack

$(B):
	mkdir -p $(B)

clean:
	rm -rf $(B)

.PHONY: all test clean

# ---- iOS: the engine as a static library for the Henge app (ios/) ----
# make ios-lib -> build/ios/libhengevm.a. Networking links the arm64 iOS builds
# of libslirp and glib from Husk's sysroot (scripts there make them); see ios/README.md.
IOS_SDK = $(shell xcrun --sdk iphoneos --show-sdk-path)
IOS_CC = xcrun --sdk iphoneos clang -arch arm64 -miphoneos-version-min=17.0 -isysroot $(IOS_SDK)
# ios/deps/include/slirp first when it holds libslirp's headers (they are all the engine takes from there).
IOS_DEPS ?= $(if $(wildcard ios/deps/include/slirp/libslirp.h),$(CURDIR)/ios/deps,$(HOME)/Documents/Coding/Husk/build/ios-arm64/sysroot)
IOS_CFLAGS = -std=c11 -Wall -Wextra -O3 -g -Icore -Ihost -Idevices -I$(IOS_DEPS)/include/slirp $(ENGINE_DEFS)
IB = build/ios
# The Linux machine's 3D (devices/vgpu_virgl.c) when the GPU libraries were built (ios/scripts/build-gpu-deps.sh):
# virglrenderer on ANGLE, loaded at run time from the app's frameworks.
ifneq ($(wildcard ios/deps-gpu/include/virgl/virglrenderer.h),)
IOS_CFLAGS += -DHV_VIRGL -DHV_VIRGL_ANGLE -DHV_VIRGL_DLOPEN -Iios/deps-gpu/include/virgl -Iios/deps-gpu/include
endif
IOS_SRC = $(wildcard core/*.c) host/prof_ios.c host/fault_bench.c host/jit_region.c host/disk.c host/vm.c host/snapshot.c host/net_slirp.c host/dns_proxy.c host/share.c host/audio_mac.c host/hvsparse.c host/diskgrow.c host/usb_host.c \
          $(filter-out devices/pvg_mac.m,$(wildcard devices/*.c))
IOS_OBJ = $(patsubst %.c,$(IB)/%.o,$(IOS_SRC)) $(IB)/host/enter.o $(IB)/devices/pvg_metal.o $(IB)/devices/vgpu_metal.o

$(IB)/core/mmu.o: core/mmu.c core/*.h host/*.h devices/*.h
	@mkdir -p $(dir $@)
	$(IOS_CC) $(IOS_CFLAGS) -mgeneral-regs-only -c $< -o $@
$(IB)/core/window.o: core/window.c core/*.h host/*.h devices/*.h
	@mkdir -p $(dir $@)
	$(IOS_CC) $(IOS_CFLAGS) -mgeneral-regs-only -c $< -o $@
$(IB)/%.o: %.c core/*.h host/*.h devices/*.h
	@mkdir -p $(dir $@)
	$(IOS_CC) $(IOS_CFLAGS) -c $< -o $@
$(IB)/devices/pvg_metal.o: devices/pvg_metal.m devices/*.h core/*.h host/*.h
	@mkdir -p $(dir $@)
	$(IOS_CC) $(IOS_CFLAGS) -fobjc-arc -Wno-unused-parameter -Wno-deprecated-declarations -c $< -o $@
$(IB)/devices/vgpu_metal.o: devices/vgpu_metal.m devices/*.h core/*.h host/*.h
	@mkdir -p $(dir $@)
	$(IOS_CC) $(IOS_CFLAGS) -fobjc-arc -Wno-unused-parameter -Wno-deprecated-declarations -c $< -o $@
$(IB)/host/enter.o: host/enter.S
	@mkdir -p $(dir $@)
	$(IOS_CC) -c $< -o $@
$(IB)/libhengevm.a: $(IOS_OBJ)
	rm -f $@
	xcrun --sdk iphoneos libtool -static -o $@ $(IOS_OBJ)
# The translation layer (tl/) for the app's experimental Mac apps: its loader and disk-image reader, not the toy AppKit.
TL_SRC = tl/loader/tl_loader.c tl/loader/tl_bundle.m tl/loader/tl_stubs.m tl/loader/tl_cout.cpp tl/loader/tl_tlv.S tl/dmg/udif.c tl/dmg/volume.c tl/dmg/hfsplus.c tl/dmg/apfs.c tl/dmg/appinfo.c tl/dmg/archive.c
TL_IOS_OBJ = $(patsubst %,$(IB)/%.o,$(TL_SRC))
# Henge's AppKit, for Mac apps with windows, and the table of its C symbols (made from these objects).
TL_SHIM = $(wildcard tl/shim/appkit/*.m)
TL_SHIM_IOS_OBJ = $(patsubst %,$(IB)/%.o,$(TL_SHIM))
$(IB)/tl/%.o: tl/% tl/loader/*.h tl/dmg/*.h tl/shim/appkit/*.h
	@mkdir -p $(dir $@)
	$(IOS_CC) -O3 -g -Wall -Wno-unused-parameter -fblocks $(if $(filter %.m,$<),-fobjc-arc) -c $< -o $@
$(IB)/tl/shim/hk_symbols.c: $(TL_SHIM_IOS_OBJ) tl/shim/tools/hk_symbols.sh
	@mkdir -p $(dir $@)
	tl/shim/tools/hk_symbols.sh $@ $(TL_SHIM_IOS_OBJ)
$(IB)/tl/shim/hk_symbols.o: $(IB)/tl/shim/hk_symbols.c
	$(IOS_CC) -c $< -o $@
$(IB)/libhengetl.a: $(TL_IOS_OBJ) $(TL_SHIM_IOS_OBJ) $(IB)/tl/shim/hk_symbols.o
	rm -f $@
	xcrun --sdk iphoneos libtool -static -o $@ $(TL_IOS_OBJ) $(TL_SHIM_IOS_OBJ) $(IB)/tl/shim/hk_symbols.o
ios-lib: $(IB)/libhengevm.a $(IB)/libhengetl.a
.PHONY: ios-lib

# ENGINE_DEFS can change the HvCpu layout, so every engine object is rebuilt when it changes: mixing objects
# built under two settings links without complaint and breaks at run time.
DEFS_STAMP = $(B)/engine-defs.stamp
$(shell mkdir -p $(B); [ -f $(DEFS_STAMP) ] && [ "$$(cat $(DEFS_STAMP))" = "$(ENGINE_DEFS)" ] || printf '%s' "$(ENGINE_DEFS)" > $(DEFS_STAMP))
$(ENGINE) $(DEV) $(IOS_OBJ): $(DEFS_STAMP)

# The app's glue to it (ios/Henge/Native/henge-tl.c) on the Mac: import a disk image, describe what it holds, run a program.
$(B)/tl_cout.o: tl/loader/tl_cout.cpp | $(B)
	$(CXX) -O2 -g -std=c++17 -c $< -o $@
$(B)/libtool_swift_args.dylib: ios/Henge/ToolSwiftArgs.swift | $(B)
	xcrun --sdk macosx swiftc -emit-library $< -Xlinker -undefined -Xlinker dynamic_lookup -Xlinker -install_name -Xlinker @rpath/libtool_swift_args.dylib -o $@
$(B)/test_tl_glue: tests/test_tl_glue.c ios/Henge/Native/henge-tl.c $(TL_SRC) host/jit_region.c $(B)/tl_cout.o $(B)/libtool_swift_args.dylib | $(B)
	$(CC) $(CFLAGS) -fblocks -Iios/Henge/Native tests/test_tl_glue.c ios/Henge/Native/henge-tl.c $(filter-out %.m %.cpp,$(TL_SRC)) $(B)/tl_cout.o host/jit_region.c \
	  -x objective-c -fobjc-arc tl/loader/tl_bundle.m tl/loader/tl_stubs.m -framework Foundation -lc++ -lz -lbz2 -lcompression -L$(B) -ltool_swift_args -Wl,-rpath,@executable_path -o $@
# The terminal for command-line Mac programs (ios/Henge/Native/henge-tl-term.c) on the Mac.
$(B)/test_tl_term: tests/test_tl_term.c ios/Henge/Native/henge-tl-term.c ios/Henge/Native/henge-tl.c $(TL_SRC) host/jit_region.c $(B)/tl_cout.o $(B)/libtool_swift_args.dylib | $(B)
	$(CC) $(CFLAGS) -fblocks -Iios/Henge/Native tests/test_tl_term.c ios/Henge/Native/henge-tl-term.c ios/Henge/Native/henge-tl.c $(filter-out %.m %.cpp,$(TL_SRC)) $(B)/tl_cout.o host/jit_region.c \
	  -x objective-c -fobjc-arc tl/loader/tl_bundle.m tl/loader/tl_stubs.m -framework Foundation -lc++ -lz -lbz2 -lcompression -L$(B) -ltool_swift_args -Wl,-rpath,@executable_path -o $@
$(B)/test_tl_throw: tests/test_tl_throw.c tests/tl/throw.cpp tests/tl/category.m tests/tl/exit3.c ios/Henge/Native/henge-tl-term.c ios/Henge/Native/henge-tl.c $(TL_SRC) tl/loader/tl_tool.h host/jit_region.c $(B)/tl_cout.o $(B)/libtool_swift_args.dylib | $(B)
	$(CC) -target arm64-apple-macos13 -O1 tests/tl/exit3.c -o $(B)/tl-exit3
	$(CC) -fobjc-arc -dynamiclib -target arm64-apple-macos13 tests/tl/category.m -framework Foundation -framework Metal -o $(B)/tl-throw-category.dylib
	c++ -x objective-c++ -std=c++17 -fblocks -target arm64-apple-macos13 tests/tl/throw.cpp -framework Foundation -o $(B)/tl-throw
	$(CC) $(CFLAGS) -fblocks -Iios/Henge/Native tests/test_tl_throw.c ios/Henge/Native/henge-tl-term.c ios/Henge/Native/henge-tl.c $(filter-out %.m %.cpp,$(TL_SRC)) $(B)/tl_cout.o host/jit_region.c \
	  -x objective-c -fobjc-arc tl/loader/tl_bundle.m tl/loader/tl_stubs.m -framework Foundation -lc++ -lz -lbz2 -lcompression -L$(B) -ltool_swift_args -Wl,-rpath,@executable_path -o $@
test-tl-throw: $(B)/test_tl_throw
	$(B)/test_tl_throw $(CURDIR)/$(B)/tl-exit3 $(CURDIR)/$(B)/tl-throw
.PHONY: test-tl-throw
# The build and search tools the terminal offers (ios/Henge/ProjectBuilder.swift, ToolServer.swift) on the Mac.
$(B)/test_project: tests/test_project.swift tests/test_project.c tests/test_project.h ios/Henge/ProjectBuilder.swift ios/Henge/ProjectMaker.swift ios/Henge/ProjectTools.swift ios/Henge/ToolServer.swift ios/Henge/ToolSwiftArgs.swift ios/Henge/Native/henge-tl-term.c ios/Henge/Native/henge-tl.c $(TL_SRC) tl/loader/tl_tool.h host/jit_region.c $(B)/tl_cout.o | $(B)
	$(CC) $(CFLAGS) -fblocks -Iios/Henge/Native -Itests -dynamiclib -undefined dynamic_lookup -install_name @rpath/libtest_project.dylib tests/test_project.c ios/Henge/Native/henge-tl-term.c ios/Henge/Native/henge-tl.c $(filter-out %.m %.cpp,$(TL_SRC)) $(B)/tl_cout.o host/jit_region.c \
	  -x objective-c -fobjc-arc tl/loader/tl_bundle.m tl/loader/tl_stubs.m -framework Foundation -lc++ -lz -lbz2 -lcompression -o $(B)/libtest_project.dylib
	cp tests/test_project.swift $(B)/main.swift
	swiftc -O -swift-version 5 -import-objc-header tests/test_project.h -Xcc -Iios/Henge/Native -Xcc -Icore -Xcc -Ihost ios/Henge/ProjectBuilder.swift ios/Henge/ProjectMaker.swift ios/Henge/ProjectTools.swift ios/Henge/ToolServer.swift ios/Henge/ToolSwiftArgs.swift $(B)/main.swift -L$(B) -ltest_project -Xlinker -rpath -Xlinker @executable_path -o $@

# The glue for Mac apps with windows (ios/Henge/Native/henge-tl-app.m) on the Mac, against Henge's AppKit as tl/
# builds it: test_tl_app APP SNAPDIR [SECONDS] runs the app and draws its windows to PNG files.
$(B)/test_tl_app: tests/test_tl_app.m ios/Henge/Native/henge-tl-app.m ios/Henge/Native/henge-tl.c $(TL_SRC) host/jit_region.c tl/shim/appkit/*.m tl/shim/appkit/*.h $(B)/libtool_swift_args.dylib | $(B)
	$(MAKE) -C tl build/tlios
	$(CC) $(CFLAGS) -fblocks -Iios/Henge/Native tests/test_tl_app.m -x objective-c -fobjc-arc ios/Henge/Native/henge-tl-app.m -x none \
	  ios/Henge/Native/henge-tl.c $(filter-out %.m %.cpp,$(TL_SRC)) $(B)/tl_cout.o host/jit_region.c -x objective-c -fobjc-arc tl/loader/tl_bundle.m tl/loader/tl_stubs.m -x none \
	  tl/build/shim/*.o tl/build/shim/hk_symbols.c -framework Foundation -framework QuartzCore -framework Metal -framework CoreGraphics \
	  -framework CoreText -framework ImageIO -framework IOSurface -framework CoreVideo -framework UniformTypeIdentifiers \
	  -lz -lbz2 -lcompression -L$(B) -ltool_swift_args -Wl,-rpath,@executable_path -o $@
# Sample Mac programs for the app's Mac apps screen, as a disk image (read by the same import path as anyone's).
$(B)/tl-samples.dmg: tests/tl/exit3.c tl/tests/hello.c tl/tests/fnd.m tl/tests/swifty.swift tl/tests/cxx.cpp tl/tests/fw.m tl/tests/fwapp.m | $(B)
	env -u SDKROOT -u IPHONEOS_DEPLOYMENT_TARGET make -C tl build/hello build/fnd build/swifty build/cxx build/FW.app/Contents/MacOS/fwapp
	rm -rf $(B)/tl-samples $@ && mkdir -p $(B)/tl-samples
	cp tl/build/hello "$(B)/tl-samples/Hello (C)"
	cp tl/build/fnd "$(B)/tl-samples/Foundation sample"
	cp tl/build/swifty "$(B)/tl-samples/Swift sample"
	cp tl/build/cxx "$(B)/tl-samples/C++ sample"
	ditto tl/build/FW.app "$(B)/tl-samples/Framework sample.app"
	for i in 1 2 3 4 5; do rm -f $@; hdiutil create -quiet -srcfolder $(B)/tl-samples -volname "Henge Samples" -fs HFS+ -format UDZO $@ && break; echo "hdiutil failed (try $$i), again"; sleep 5; done; test -f $@
	xattr -c $@ # codesign refuses an app holding a file with Finder information

$(B)/tl-exit3: tests/tl/exit3.c | $(B)
	$(CC) -target arm64-apple-macos13 -O1 $< -o $@
test-tl-glue: $(B)/test_tl_glue $(B)/tl-exit3
	env -u SDKROOT -u IPHONEOS_DEPLOYMENT_TARGET make -C tl all test-dmg >/dev/null
	$(B)/test_tl_glue
	$(B)/test_tl_glue exit3
.PHONY: test-tl-glue

# The restore stack, built from the same sources and with the same stand-ins as iOS.
$(B)/mac-restore/libhengerestore.a: tools/build_ios_restore.sh host/libusb_shim.c host/install.c host/curl_shim.m $(wildcard third_party/*/src/*.c) $(wildcard third_party/libirecovery/src/*.c)
	nice -n 10 tools/build_ios_restore.sh mac

# The installer: libirecovery, usbmuxd and idevicerestore (third_party, vendored
# sources) linked against host/libusb_shim.c, so they restore the virtual Mac
# through its USB port the way Virtualization.framework's installer does.
# Mac build: the libraries they need come from Homebrew (libimobiledevice,
# libtatsu, libplist, libzip).
$(RB)/libirecovery/%.o: third_party/libirecovery/%.c
	@mkdir -p $(dir $@)
	$(CC) $(RESTORE_CFLAGS) -DPACKAGE_VERSION='"1.3.1-henge"' -c $< -o $@
$(RB)/usbmuxd/%.o: third_party/usbmuxd/%.c
	@mkdir -p $(dir $@)
	$(CC) $(RESTORE_CFLAGS) -DPACKAGE_NAME='"usbmuxd"' -DPACKAGE_VERSION='"1.1.1-henge"' -Dmain=usbmuxd_main -Dlog_level=usbmuxd_log_level -c $< -o $@
$(RB)/idevicerestore/%.o: third_party/idevicerestore/%.c
	@mkdir -p $(dir $@)
	$(CC) $(RESTORE_CFLAGS) -Ithird_party/idevicerestore/src -DIDEVICERESTORE_NOMAIN -DPACKAGE_NAME='"idevicerestore"' -DPACKAGE_VERSION='"1.0.0-henge"' -c $< -o $@
$(B)/libusb_shim.o: host/libusb_shim.c host/*.h devices/*.h | $(B)
	$(CC) $(CFLAGS) -Ithird_party -c $< -o $@
$(B)/install.o: host/install.c host/*.h devices/*.h | $(B)
	$(CC) $(CFLAGS) $(RESTORE_CFLAGS) -c $< -o $@
restore-objs: $(RESTORE_OBJ)
.PHONY: restore-objs

# Session-owned display routing, independent of JIT, Metal and a connected monitor.
$(B)/test_display_targets: ios/Henge/DisplayTargetSelection.swift tests/test_display_targets.swift | $(B)
	xcrun --sdk macosx swiftc $^ -o $@

# The router's hand-off to the engine, with the engine call recorded instead of made.
$(B)/test_display_router: ios/Henge/DisplayRouter.swift ios/Henge/DisplayTargetSelection.swift tests/test_display_router.swift tests/display_engine_stub.h | $(B)
	xcrun --sdk macosx swiftc -import-objc-header tests/display_engine_stub.h $(filter %.swift,$^) -o $@

# Which external screen shows the Mac before iOS 27, for any order of session and plug events.
$(B)/test_external_screen_plan: ios/Henge/ExternalScreenPlan.swift tests/test_external_screen_plan.swift | $(B)
	xcrun --sdk macosx swiftc $^ -o $@

# The glue: fake screens and a real router, to check what each screen is told and what the engine draws.
$(B)/test_legacy_external_display: ios/Henge/LegacyExternalDisplay.swift ios/Henge/ExternalScreenPlan.swift ios/Henge/MacPresentation.swift ios/Henge/DisplayRouter.swift ios/Henge/DisplayTargetSelection.swift tests/test_legacy_external_display.swift tests/display_engine_stub.h | $(B)
	xcrun --sdk macosx swiftc -import-objc-header tests/display_engine_stub.h $(filter %.swift,$^) -o $@

# Info.plist must declare the external display scene role with ExternalDisplaySceneDelegate, or iOS 17-26 never offer the display.
$(B)/test_scene_manifest: tests/test_scene_manifest.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-display-routing: $(B)/test_display_targets $(B)/test_display_router $(B)/test_external_screen_plan $(B)/test_legacy_external_display $(B)/test_scene_manifest
	$(B)/test_display_targets
	$(B)/test_display_router
	$(B)/test_external_screen_plan
	$(B)/test_legacy_external_display
	$(B)/test_scene_manifest ios/Henge/Info.plist ios/Henge/ExternalDisplaySceneDelegate.swift
.PHONY: test-display-routing

# What the JIT setup tells the user and when it retries by itself, for each kind of network path and helper error.
$(B)/test_jit_advice: ios/Henge/JIT/JITNetworkAdvice.swift tests/test_jit_advice.swift | $(B)
	xcrun --sdk macosx swiftc $^ -o $@

test-jit-advice: $(B)/test_jit_advice
	$(B)/test_jit_advice
.PHONY: test-jit-advice

# Click language: the shipped GestureEngine.swift compiled unchanged,
# exercised headlessly over the click arbitration streams.
$(B)/test_gesture_engine: ios/Henge/GestureEngine.swift tests/test_gesture_engine.swift | $(B)
	xcrun --sdk macosx swiftc $^ -o $@

test-gesture-engine: $(B)/test_gesture_engine
	$(B)/test_gesture_engine
.PHONY: test-gesture-engine

# Linux machine (devices/linuxvirt.c) test tool, built for an arm64 Linux host:
# natively there, or on an x86 host with a cross compiler, run under qemu-aarch64:
#   make linux-test   (LXCC=aarch64-linux-gnu-gcc by default)
#   qemu-aarch64 -cpu max build/linux/hengelinux --kernel Image --initrd initrd.gz
# host/linux/ stands in for the few Mach and Apple headers the engine includes.
# LX_VIRGL=1 adds 3D for virtio-gpu through the host's virglrenderer (linked dynamically then: EGL, Mesa).
LXCC ?= aarch64-linux-gnu-gcc
LXB = $(B)/linux
LX_SAN ?=
LXFLAGS = -std=gnu11 -O2 -g -Wall -Wno-unused-parameter -Ihost/linux -include host/linux/compat.h -Icore -Ihost -Idevices $(LX_DBG)
LX_SRC = $(filter-out core/window.c,$(wildcard core/*.c)) host/linux/window_stub.c host/jit_region.c host/disk.c host/linux/ulock.c devices/gicv3.c devices/timer.c \
         devices/pl011.c devices/pl031.c devices/pcie.c devices/virtio.c devices/virtio_blk.c devices/virtio_net.c \
         devices/virtio_input.c devices/virtio_snd.c devices/xhci.c devices/fdt.c devices/linuxvirt.c devices/virtio_gpu.c devices/vgpu_virgl.c tools/hengelinux.c
LX_OBJ = $(patsubst %.c,$(LXB)/%.o,$(LX_SRC)) $(LXB)/enter.o
ifeq ($(LX_VIRGL),1)
LXFLAGS += -DHV_VIRGL $(shell pkg-config --cflags virglrenderer egl)
LX_LINK = $(shell pkg-config --libs virglrenderer egl)
else
LX_LINK = -static
endif
$(LXB)/devices/%.o: LXFLAGS += $(LX_SAN)
$(LXB)/tools/%.o: LXFLAGS += $(LX_SAN)
$(LXB)/%.o: %.c core/*.h host/*.h devices/*.h host/linux/*.h host/linux/*/*.h
	@mkdir -p $(dir $@)
	$(LXCC) $(LXFLAGS) -c $< -o $@
# enter.S names its symbols the Mach-O way (_hv_enter); ELF has no leading underscore.
$(LXB)/enter.o: host/enter.S
	@mkdir -p $(LXB)
	sed 's/\b_hv_/hv_/g' $< > $(LXB)/enter.S
	$(LXCC) -c $(LXB)/enter.S -o $@
$(LXB)/hengelinux: $(LX_OBJ)
	$(LXCC) $(LX_SAN) $(if $(LX_SAN),,$(filter -static,$(LX_LINK))) -o $@ $(LX_OBJ) -lpthread -latomic $(filter-out -static,$(LX_LINK))
linux-test: $(LXB)/hengelinux
.PHONY: linux-test

# tests/test_window.c on a Linux host: the engine with core/window.c itself (its second mappings are mremap's
# there), not the stub hengelinux has. Natively on arm64, or: qemu-aarch64 build/linux/test_window
LXT_SRC = $(wildcard core/*.c) host/jit_region.c host/linux/ulock.c
LXT_OBJ = $(patsubst %.c,$(LXB)/%.o,$(LXT_SRC)) $(LXB)/enter.o
$(LXB)/test_window: tests/test_window.c tests/window_programs.S $(LXT_OBJ)
	$(LXCC) -c tests/window_programs.S -o $(LXB)/window_programs.o
	$(LXCC) $(LXFLAGS) -Itests tests/test_window.c $(LXB)/window_programs.o $(LXT_OBJ) -static -lpthread -latomic -o $@
linux-test-window: $(LXB)/test_window
.PHONY: linux-test-window
# tests/test_revive.c (HV_REVIVE) the same way: qemu-aarch64 build/linux/test_revive, with HV_REVIVE=1 and without.
$(LXB)/test_revive: tests/test_revive.c $(LXT_OBJ)
	$(LXCC) $(LXFLAGS) -Itests tests/test_revive.c $(LXT_OBJ) -static -lpthread -latomic -o $@
linux-test-revive: $(LXB)/test_revive
.PHONY: linux-test-revive
# tests/test_mmu.c the same way: qemu-aarch64 -s 268435456 build/linux/test_mmu
$(LXB)/test_mmu: tests/test_mmu.c $(LXT_OBJ)
	$(LXCC) $(LXFLAGS) -Itests tests/test_mmu.c $(LXT_OBJ) -static -lpthread -latomic -o $@
linux-test-mmu: $(LXB)/test_mmu
.PHONY: linux-test-mmu

# The same tool on a Mac host (Apple silicon), where Mach's headers are the real ones: a Linux machine on Darwin,
# with the system's allocator and tools. No 3D yet: there are no GPU libraries built for a Mac host.
#   make mac-linux-test                                           build/hengelinux
#   make mac-linux-test B=build/san MAC_SAN=-fsanitize=address    the device layer and the tool with a sanitizer
# MAC_SAN (and LX_SAN for the Linux host: make linux-test LX_VIRGL=1 LX_SAN=-fsanitize=address LXB=build/linux-asan)
# leaves core/ as it is: translated code enters it with the guest's registers live. The app's use after free of
# builds 85 to 97 (devices/vgpu_virgl.c) is the kind of thing this is for: the sanitizer reports the read.
MAC_SAN ?=
MACLX_OBJ = $(patsubst %,$(B)/%.o,gicv3 timer pl011 pl031 pcie virtio virtio_blk virtio_net virtio_input virtio_snd xhci fdt linuxvirt \
              virtio_gpu vgpu_virgl)
$(B)/hengelinux: tools/hengelinux.c $(ENGINE) $(MACLX_OBJ)
	$(CC) $(CFLAGS) $(MAC_SAN) tools/hengelinux.c $(ENGINE) $(MACLX_OBJ) -o $@
mac-linux-test: $(B)/hengelinux
.PHONY: mac-linux-test
