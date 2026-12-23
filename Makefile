# Singularity for macOS (Apple silicon): static recompilation build.
#
#   make gen        translate the game's executable and DLLs to C, and make the changed menu package in
#                   build/Override (needs the game folder, see GAME)
#   make            compile the translated code and the runtime, and link build/Singularity
#   make app        package build/Singularity.app
#
# The translated code, everything linked from it and build/Override contain the game's code and data: never
# distribute them.

GAME    ?= ..
PYTHON  ?= python3
PHYSX   ?= build/physx
GEN     := build/gen
# game files that the runtime opens instead of the game's own files (runtime/files.c); they contain game data
OVERRIDE := build/Override
OBJ     := build/obj
CC      := clang
# the oldest macOS that the app runs on: the code and the MTSR2.2 shaders. The targets app and release stop when
# LSMinimumSystemVersion of runtime/Info.plist or release/Info.plist is a different value (PLIST_MIN_CHECK).
MACOS_MIN := 27.0
PLIST_MIN_CHECK = @test "$$(plutil -extract LSMinimumSystemVersion raw $(1))" = "$(MACOS_MIN)" || \
    { echo "Error: LSMinimumSystemVersion of $(1) is not $(MACOS_MIN) (MACOS_MIN of the Makefile)."; exit 1; }
# the macOS version in the texts for the player: each "macOS <number>" of these files must be the version of MACOS_MIN.
# The targets app and release run this check too.
MACOS_TEXTS := README.md runtime/launcher.m release/first_run.m install.sh
MACOS_TEXT_CHECK = @! grep -nE 'macOS [0-9]+' $(MACOS_TEXTS) | grep -vE 'macOS $(basename $(MACOS_MIN))([^0-9]|$$)' || \
    { echo "Error: the lines above name a macOS version that is not $(basename $(MACOS_MIN)) (MACOS_MIN of the Makefile)."; exit 1; }
ARCH    := -arch arm64 -mmacosx-version-min=$(MACOS_MIN)

GEN_CFLAGS := $(ARCH) -O2 -std=gnu11 -ffp-contract=off -fno-math-errno -Iruntime -Wall \
              -Wno-unused-label -Wno-unused-variable -Wno-unused-but-set-variable
RT_CFLAGS  := $(ARCH) -O2 -g -std=gnu11 -ffp-contract=off -Iruntime -Wall -Wextra -Wno-unused-parameter \
              -Wno-sign-compare -Wno-missing-field-initializers
RT_OBJCFLAGS := $(RT_CFLAGS) -fobjc-arc
# MTSR2.2 (third_party/mtsr2.2): C++23 and Objective-C++ (d3d9_mtsr.mm)
CXX     := clang++
RT_CXXFLAGS := $(ARCH) -O2 -g -std=c++23 -Iruntime -Wall -Wextra \
               -Wno-unused-parameter -Wno-sign-compare -Wno-missing-field-initializers

TRANSLATED := binkw32.dll,vorbisfile.dll,vorbis.dll,ogg.dll,physxextensions.dll,physxloader.dll,physxcore.dll,physxcooking.dll,nxcooking.dll,physxdevice.dll

GEN_SRC := $(wildcard $(GEN)/*/code_*.c) $(wildcard $(GEN)/*/tables.c)
GEN_OBJ := $(patsubst $(GEN)/%.c,$(OBJ)/gen/%.o,$(GEN_SRC))

RT_C    := $(wildcard runtime/*.c)
RT_M    := $(wildcard runtime/*.m)
RT_MM   := $(wildcard runtime/*.mm)
RT_OBJ  := $(patsubst runtime/%.c,$(OBJ)/rt/%.o,$(RT_C)) $(patsubst runtime/%.m,$(OBJ)/rt/%.o,$(RT_M)) \
           $(patsubst runtime/%.mm,$(OBJ)/rt/%.o,$(RT_MM))
METAL   := $(wildcard runtime/*.metal)

FRAMEWORKS := -framework Cocoa -framework Metal -framework MetalFX -framework QuartzCore -framework CoreAudio \
              -framework AudioToolbox -framework GameController -framework CoreHaptics -framework IOKit -framework CoreFoundation -framework CoreText

all: build/Singularity

$(OBJ)/gen/%.o: $(GEN)/%.c runtime/cpu.h runtime/module.h
	@mkdir -p $(dir $@)
	@$(CC) $(GEN_CFLAGS) -c $< -o $@

$(OBJ)/rt/%.o: runtime/%.c runtime/*.h
	@mkdir -p $(dir $@)
	$(CC) $(RT_CFLAGS) -c $< -o $@

# the game folder of the build: the launcher window shows it when the folder of the last Play cannot be used (main.m)
# (the shell, not $(abspath): a game folder path can have spaces)
GAME_ABS := $(shell cd "$(GAME)" 2>/dev/null && pwd)
$(OBJ)/rt/main.o: RT_OBJCFLAGS += -DSING_BUILD_GAME_DIR='"$(GAME_ABS)"'

# LOGGING=1 makes a development build: the runtime writes ~/Library/Logs/SingularityMac.log and stderr.
# The default (0) writes no log: the builds of the players. local.mk (not in git) can set LOGGING on a
# development Mac. The stamp file makes a change of LOGGING compile the files that use it again.
LOGGING ?= 0
-include local.mk
LOG_USERS := $(OBJ)/rt/rt.o $(OBJ)/rt/files.o $(OBJ)/rt/launcher.o
LOG_STAMP := $(OBJ)/logging-$(LOGGING)
$(LOG_STAMP):
	@mkdir -p $(OBJ)
	@rm -f $(OBJ)/logging-*
	@touch $@
$(LOG_USERS): $(LOG_STAMP)
$(LOG_USERS): RT_CFLAGS += -DSING_LOGGING=$(LOGGING)
$(OBJ)/rt/launcher.o: RT_OBJCFLAGS += -DSING_LOGGING=$(LOGGING)

# The stamp file makes a change of MACOS_MIN compile all objects again, so that no object of an earlier minimum is
# linked.
MACOS_STAMP := $(OBJ)/macos-$(MACOS_MIN)
$(MACOS_STAMP):
	@mkdir -p $(OBJ)
	@rm -f $(OBJ)/macos-*
	@touch $@
$(GEN_OBJ) $(RT_OBJ): $(MACOS_STAMP)

$(OBJ)/rt/%.o: runtime/%.m runtime/*.h
	@mkdir -p $(dir $@)
	$(CC) $(RT_OBJCFLAGS) -c $< -o $@

$(OBJ)/rt/%.o: runtime/%.mm runtime/*.h
	@mkdir -p $(dir $@)
	$(CXX) $(RT_CXXFLAGS) -fobjc-arc -c $< -o $@

# MTSR2.2 (third_party/mtsr2.2, NeonUpscaler): libNeonUpscaler.a holds its code and its compiled Metal shaders, so the
# app needs no metallib file. The library is in git, because the Macs of the players may not have the Metal compiler.
# "make mtsr" makes the library again from the source files in third_party/mtsr2.2/src (it needs the Metal compiler of
# Xcode). The build of the game does not depend on the source files, so a checkout never starts the Metal compiler.
MTSR_DIR := third_party/mtsr2.2
MTSR_LIB := $(MTSR_DIR)/libNeonUpscaler.a
MTSR_OBJ := $(OBJ)/mtsr2.2
$(OBJ)/rt/d3d9_mtsr.o: $(MTSR_DIR)/include/NeonUpscaler.h
$(OBJ)/rt/d3d9_mtsr.o: RT_CXXFLAGS += -I$(MTSR_DIR)/include
# MTSR_COMPILE(dir): compile the source files of MTSR2.2 to dir/NeonUpscaler.o, with the flags of build.sh of MTSR2.2.
# -Wno-c23-extensions: NeonUpscaler.mm uses #embed for the shaders (a C23 feature that clang also supports in C++23).
define MTSR_COMPILE
	@mkdir -p $(1)
	xcrun -sdk macosx metal -std=metal4.1 -ffast-math -Werror -mmacosx-version-min=$(MACOS_MIN) -c $(MTSR_DIR)/src/NeonUpscaler.metal -o $(1)/NeonUpscaler.air
	xcrun -sdk macosx metallib $(1)/NeonUpscaler.air -o $(1)/NeonUpscaler.metallib
	$(CXX) $(ARCH) -std=c++23 -O3 -fobjc-arc -Wall -Wextra -Wno-unused-parameter -Wno-c23-extensions \
	       -DNEON_METALLIB_FILE='"$(CURDIR)/$(1)/NeonUpscaler.metallib"' -c $(MTSR_DIR)/src/NeonUpscaler.mm -o $(1)/NeonUpscaler.o
endef
mtsr:
	$(call MTSR_COMPILE,$(MTSR_OBJ))
	rm -f $(MTSR_LIB)
	ar rcs $(MTSR_LIB) $(MTSR_OBJ)/NeonUpscaler.o

# mtsr-check stops when libNeonUpscaler.a is not the compiled source files of third_party/mtsr2.2 (an edit of the
# source files without "make mtsr", or the library of another minimum macOS). make release runs it.
MTSR_CHECK := $(OBJ)/mtsr2.2-check
mtsr-check:
	rm -rf $(MTSR_CHECK)
	$(call MTSR_COMPILE,$(MTSR_CHECK))
	@mkdir -p $(MTSR_CHECK)/lib
	@cd $(MTSR_CHECK)/lib && ar x "$(CURDIR)/$(MTSR_LIB)" NeonUpscaler.o
	@cmp -s $(MTSR_CHECK)/NeonUpscaler.o $(MTSR_CHECK)/lib/NeonUpscaler.o || { echo "$(MTSR_LIB) is not the compiled source files of $(MTSR_DIR). Run \"make mtsr\" and commit the library."; exit 1; }
	@echo "$(MTSR_LIB) is the compiled source files of $(MTSR_DIR)"

.PHONY: mtsr mtsr-check

build/libgame.a: $(GEN_OBJ)
	@rm -f $@
	@echo "archive $(words $(GEN_OBJ)) translated objects"
	@libtool -static -o $@ $(GEN_OBJ) 2>/dev/null

build/Singularity: build/libgame.a $(RT_OBJ) $(MTSR_LIB)
	$(CC) $(ARCH) -o $@ $(RT_OBJ) $(MTSR_LIB) -Wl,-all_load build/libgame.a $(FRAMEWORKS) -lc++

gen:
	"$(PYTHON)" tools/translate.py "$(GAME)"/Binaries/Singularity.exe Singularity.exe $(GEN)/singularity --translated-dlls $(TRANSLATED) --hooks hooks.txt
	"$(PYTHON)" tools/patch_ui.py "$(GAME)"/RvGame/CookedPC/UI_SinglePlayer_SF.xxx $(OVERRIDE)/RvGame/CookedPC/UI_SinglePlayer_SF.xxx
	"$(PYTHON)" tools/translate.py "$(GAME)"/Binaries/binkw32.dll binkw32.dll $(GEN)/binkw32 --base 18000000 --translated-dlls $(TRANSLATED)
	"$(PYTHON)" tools/translate.py "$(GAME)"/Binaries/ogg.dll ogg.dll $(GEN)/ogg --base 10900000 --translated-dlls $(TRANSLATED)
	"$(PYTHON)" tools/translate.py "$(GAME)"/Binaries/vorbis.dll vorbis.dll $(GEN)/vorbis --base 10A00000 --translated-dlls $(TRANSLATED)
	"$(PYTHON)" tools/translate.py "$(GAME)"/Binaries/vorbisfile.dll vorbisfile.dll $(GEN)/vorbisfile --base 10B00000 --translated-dlls $(TRANSLATED)
	"$(PYTHON)" tools/translate.py "$(GAME)"/Binaries/PhysXExtensions.dll PhysXExtensions.dll $(GEN)/physxextensions --base 10700000 --translated-dlls $(TRANSLATED)
	"$(PYTHON)" tools/translate.py "$(GAME)"/Binaries/NxCooking.dll NxCooking.dll $(GEN)/nxcooking --base 10800000 --translated-dlls $(TRANSLATED)
	"$(PYTHON)" tools/translate.py "$(PHYSX)"/PhysXLoader.dll PhysXLoader.dll $(GEN)/physxloader --base 10000000 --translated-dlls $(TRANSLATED)
	"$(PYTHON)" tools/translate.py "$(PHYSX)"/PhysXCore.dll PhysXCore.dll $(GEN)/physxcore --base 10200000 --translated-dlls $(TRANSLATED)
	"$(PYTHON)" tools/translate.py "$(PHYSX)"/PhysXCooking.dll PhysXCooking.dll $(GEN)/physxcooking --base 10600000 --translated-dlls $(TRANSLATED)
	"$(PYTHON)" tools/translate.py "$(PHYSX)"/PhysXDevice.dll PhysXDevice.dll $(GEN)/physxdevice --base 10C00000 --translated-dlls $(TRANSLATED)

genobj: $(GEN_OBJ)

# The app bundle for this Mac. It contains the game's code and art: do not distribute it.
# The art comes from the game folder (GAME): the icon of the GOG release is the app icon (AppIcon.icns), and the
# splash image of the game is the logo of the launcher window (Splash.bmp, launcher.m).
# A development build (LOGGING=1) also gets the Info.plist key MetalCaptureEnabled, so that the Metal debugger and
# gpucapture can record its frames. The builds of the players do not have the key.
APP := build/Singularity.app
GAME_ICON := $(GAME)/goggame-1207659239.ico
GAME_SPLASH := $(GAME)/RvGame/Splash/PC/Splash.bmp
# the first prerequisite of app: the problems that need no build stop make before the long compile
app-check:
	@test -f "$(GAME_ICON)" || { echo "Error: the file $(GAME_ICON) (the icon of the GOG release) does not exist."; exit 1; }
	@test -f "$(GAME_SPLASH)" || { echo "Error: the file $(GAME_SPLASH) (the splash image of the game) does not exist."; exit 1; }
	$(call PLIST_MIN_CHECK,runtime/Info.plist)
	$(MACOS_TEXT_CHECK)
app: app-check build/Singularity runtime/Info.plist $(OVERRIDE)/RvGame/CookedPC/UI_SinglePlayer_SF.xxx
	rm -rf $(APP)
	mkdir -p $(APP)/Contents/MacOS
	cp build/Singularity $(APP)/Contents/MacOS/Singularity
	cp runtime/Info.plist $(APP)/Contents/Info.plist
ifeq ($(LOGGING),1)
	plutil -insert MetalCaptureEnabled -bool true $(APP)/Contents/Info.plist
endif
	mkdir -p $(APP)/Contents/Resources
	cp -R $(OVERRIDE) $(APP)/Contents/Resources/Override
	sips -s format png "$(GAME_ICON)" --out build/AppIcon.png >/dev/null
	sips -s format icns build/AppIcon.png --out $(APP)/Contents/Resources/AppIcon.icns >/dev/null
	cp "$(GAME_SPLASH)" $(APP)/Contents/Resources/Splash.bmp
	plutil -lint $(APP)/Contents/Info.plist
	codesign --force --sign - $(APP)

clean:
	rm -rf $(OBJ) build/libgame.a build/Singularity build/Singularity.app build/AppIcon.png build/rt_tests build/first_run_tests

.PHONY: all gen genobj app app-check clean

# Automated tests (make test): test-install tests the installer checks, tests/first_run_tests.m tests the installer app of
# a release, tests/rt_tests.c tests the runtime, and tests/xlat_cases.py makes its test cases of the x86 translator. The tests need no game files and no translated game code. The test program links the runtime
# without main.m, and with a copy of rt.c that writes no log. PYTHON must have the package capstone.
TEST_OBJ := $(filter-out $(OBJ)/rt/main.o $(OBJ)/rt/rt.o,$(RT_OBJ)) $(OBJ)/test/rt.o $(OBJ)/test/rt_tests.o \
            $(OBJ)/test/xlat_cases.o $(OBJ)/test/mtsr_tests.o
$(TEST_OBJ): $(MACOS_STAMP)
$(OBJ)/test/rt.o: runtime/rt.c runtime/*.h
	@mkdir -p $(dir $@)
	$(CC) $(RT_CFLAGS) -DSING_LOGGING=0 -c $< -o $@
$(OBJ)/test/rt_tests.o: tests/rt_tests.c tests/xlat_cases.h runtime/*.h
	@mkdir -p $(dir $@)
	$(CC) $(RT_CFLAGS) -Itests -c $< -o $@
$(OBJ)/test/xlat_cases.c: tests/xlat_cases.py tools/xlat.py
	@mkdir -p $(dir $@)
	"$(PYTHON)" tests/xlat_cases.py $@
$(OBJ)/test/xlat_cases.o: $(OBJ)/test/xlat_cases.c tests/xlat_cases.h runtime/cpu.h
	$(CC) $(GEN_CFLAGS) -Itests -c $< -o $@
$(OBJ)/test/mtsr_tests.o: tests/mtsr_tests.mm runtime/*.h $(MTSR_DIR)/include/NeonUpscaler.h
	@mkdir -p $(dir $@)
	$(CXX) $(RT_CXXFLAGS) -fobjc-arc -I$(MTSR_DIR)/include -c $< -o $@
build/rt_tests: $(TEST_OBJ) $(MTSR_LIB)
	$(CC) $(ARCH) -o $@ $(TEST_OBJ) $(MTSR_LIB) $(FRAMEWORKS) -lc++
# tests/first_run_tests.m: Quit and Cancel in the installer app of a release
build/first_run_tests: tests/first_run_tests.m release/first_run.m
	@mkdir -p $(dir $@)
	$(CC) $(ARCH) -O2 -std=gnu11 -Wall -Wextra -fobjc-arc -o $@ tests/first_run_tests.m -framework Cocoa
test: test-install build/first_run_tests build/rt_tests
	build/first_run_tests
	build/rt_tests

# the checks that must stop before the long build: a missing destination (install.sh) and a game folder without the icon
# and the splash image (app-check). Each one must fail with a line that starts with "Error:", before any build step.
# MUST_FAIL(command, name, text of the error)
MUST_FAIL = @if out="$$($(1) 2>&1)"; then echo "FAILED  $(2): no error"; exit 1; fi; \
    case "$$out" in *"==> "*) echo "FAILED  $(2): a step started"; exit 1;; esac; \
    printf '%s\n' "$$out" | grep -q '^Error: .*$(3)' || { echo "FAILED  $(2): $$out"; exit 1; }; echo "ok      $(2)"
test-install:
	$(call MUST_FAIL,bash install.sh --dest /nonexistent-destination /nonexistent-game,installer: missing destination,/nonexistent-destination)
	$(call MUST_FAIL,$(MAKE) app-check GAME=/nonexistent-game,app: missing game icon,goggame)
	$(MACOS_TEXT_CHECK)
	@echo "ok      macOS version in the texts"

.PHONY: test test-install

# The app of a GitHub release (release/first_run.m): no game code and no game files, only the source code of this
# repository (git ls-files) in Contents/Resources/Source. On the first start it asks for the game folder of the player
# and runs install.sh with it, which makes the game app on that Mac. The target stops when the checkout has changes or
# files that are not in git, because the release holds only committed files. It also stops when the copied source code
# cannot start a build. Contents/Resources/SourceRevision.txt holds the commit of the source code: first_run.m makes the
# game app again when the commit of a new release is different.
RELEASE := build/release
RELEASE_APP := $(RELEASE)/Singularity.app
RELEASE_ZIP := $(RELEASE)/Singularity-Mac-ARM64.zip
# RELEASE_PACK(dir): make the zip file of dir/Singularity.app. Without --norsrc and --noextattr, ditto writes the extended
# attributes of macOS as files with the name ._*. The command unzip extracts these files into the app, and its signature
# is then broken. The test extracts the zip file with unzip to dir/unzip-test and checks the signature.
define RELEASE_PACK
	cd $(1) && ditto -c -k --norsrc --noextattr --keepParent Singularity.app Singularity-Mac-ARM64.zip
	unzip -q $(1)/Singularity-Mac-ARM64.zip -d $(1)/unzip-test
	@codesign --verify --deep --strict $(1)/unzip-test/Singularity.app || { echo "Error: the signature of the app is broken after unzip."; exit 1; }
endef
release: mtsr-check release/first_run.m release/Info.plist
	@test -z "$$(git status --porcelain)" || { echo "The release needs a clean checkout. Commit or remove these files first:"; git status --short; exit 1; }
	$(call PLIST_MIN_CHECK,release/Info.plist)
	$(call PLIST_MIN_CHECK,runtime/Info.plist)
	$(MACOS_TEXT_CHECK)
	rm -rf $(RELEASE)
	mkdir -p $(RELEASE_APP)/Contents/MacOS $(RELEASE_APP)/Contents/Resources/Source
	$(CC) $(ARCH) -O2 -std=gnu11 -Wall -Wextra -fobjc-arc -o $(RELEASE_APP)/Contents/MacOS/Singularity release/first_run.m -framework Cocoa
	cp release/Info.plist $(RELEASE_APP)/Contents/Info.plist
	git ls-files -z | xargs -0 -I{} rsync -R "{}" $(RELEASE_APP)/Contents/Resources/Source/
	git rev-parse HEAD > $(RELEASE_APP)/Contents/Resources/SourceRevision.txt
	@$(MAKE) -n -C $(RELEASE_APP)/Contents/Resources/Source build/Singularity >/dev/null || { echo "The source code of the release cannot start a build (the message before this one gives the cause). A file that the build needs is not in git."; exit 1; }
	@test -f $(RELEASE_APP)/Contents/Resources/Source/$(MTSR_LIB) || { echo "The source code of the release has no $(MTSR_LIB). The file is not in git."; exit 1; }
	plutil -lint $(RELEASE_APP)/Contents/Info.plist
	codesign --force --sign - $(RELEASE_APP)
	$(call RELEASE_PACK,$(RELEASE))

.PHONY: release
