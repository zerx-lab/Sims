--!strict
-- lib/android.luau against a scripted file system and scripted sdkmanager / avdmanager / adb:
-- detection, AVDs on disk, running emulators, package and device listings, create / start / stop
-- and the long jobs (package install, command-line tools download).

local F = require("./fake_tern")
local harness = require("./harness")

local function eq(a: any, b: any, msg: string?)
	if a ~= b then
		error(`{msg or "eq"}: expected {tostring(b)}, got {tostring(a)}`, 2)
	end
end

local function ok(out: string?): any
	return { status = 0, stdout = out or "", stderr = "", timed_out = false }
end

local function bad(stderr: string, status: number?, stdout: string?): any
	return { status = status or 1, stdout = stdout or "", stderr = stderr, timed_out = false }
end

local function joined(argv: { string }): string
	return table.concat(argv, " ")
end

local HOME = "/home/test"
local SDK = HOME .. "/Library/Android/sdk"
local AVD_HOME = HOME .. "/.android/avd"
local STUDIO = "/Applications/Android Studio.app"
local JBR = STUDIO .. "/Contents/jbr/Contents/Home"
local JAVA = JBR .. "/bin/java"
local SDKMANAGER = SDK .. "/cmdline-tools/latest/bin/sdkmanager"
local AVDMANAGER = SDK .. "/cmdline-tools/latest/bin/avdmanager"
local EMULATOR = SDK .. "/emulator/emulator"
local ADB = SDK .. "/platform-tools/adb"
local RUNNING = HOME .. "/Library/Caches/TemporaryItems/avd/running"

type Handler = (argv: { string }, opts: any) -> any

local function merge(...: { [string]: string }): { [string]: string }
	local out: { [string]: string } = {}
	local lists: { { [string]: string } } = { ... }
	for _, files in lists do
		for k, v in files do
			out[k] = v
		end
	end
	return out
end

-- A fresh fake runtime (macOS, Apple Silicon layout) with `files` on disk, `vars` in the environment
-- and `handler(argv, opts)` answering every process; returns the env and the module.
local function setup(files: { [string]: string }?, vars: { [string]: string }?, handler: Handler?): (any, any)
	local envvars: { [string]: string } = { HOME = HOME, PATH = "/usr/bin:/bin" }
	local extra: { [string]: string } = vars or {}
	for k, v in extra do
		envvars[k] = v
	end
	local env = F.new({ env = envvars })
	local on_disk: { [string]: string } = files or {}
	for k, v in on_disk do
		env.files[k] = v
	end
	env.process = function(argv: { string }, o: any): any
		if handler then
			return handler(argv, o)
		end
		return ok()
	end
	harness.fresh(env)
	return env, require("../lib/android")
end

-- The files of a complete SDK under `root`: emulator 37.1.11, platform-tools 37.0.1, cmdline-tools 24.0
-- (native sdkmanager, Java avdmanager).
local function sdk_files(root: string): { [string]: string }
	return {
		[root .. "/emulator/emulator"] = "",
		[root .. "/emulator/source.properties"] = "Pkg.UserSrc=false\nPkg.Revision=37.1.11\nPkg.Path=emulator\n",
		[root .. "/emulator/qemu/darwin-aarch64/qemu-system-aarch64"] = "",
		[root .. "/platform-tools/adb"] = "",
		[root .. "/platform-tools/source.properties"] = "Pkg.UserSrc=false\nPkg.Revision=37.0.1\n",
		[root .. "/cmdline-tools/latest/bin/sdkmanager"] = '#!/bin/sh\nexec "$SCRIPT_DIR/android" sdk "$@"\n',
		[root .. "/cmdline-tools/latest/bin/avdmanager"] = '#!/usr/bin/env sh\nJAVACMD="$JAVA_HOME/bin/java"\nexec "$JAVACMD" "$@"\n',
		[root .. "/cmdline-tools/latest/source.properties"] = "Pkg.Revision=24.0\nPkg.Path=cmdline-tools;24.0\n",
	}
end

-- Android Studio 2026.2.1 with its JBR (Java 25).
local function studio_files(): { [string]: string }
	return {
		[STUDIO .. "/Contents/Info.plist"] = '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict>\n<key>CFBundleName</key>\n<string>Android Studio</string>\n<key>CFBundleShortVersionString</key>\n<string>2026.2.1</string>\n</dict></plist>\n',
		[JAVA] = "",
		[JBR .. "/release"] = 'IMPLEMENTOR="JetBrains s.r.o."\nJAVA_VERSION="25.0.3"\nLIBC="default"\n',
	}
end

-- A system image folder as sdkmanager leaves it.
local function image_files(api: string, tag: string, abi: string, display: string): { [string]: string }
	return {
		[`{SDK}/system-images/android-{api}/{tag}/{abi}/source.properties`] = `Pkg.Revision=9\nSystemImage.TagDisplay={display}\nSystemImage.Abi={abi}\n`,
		[`{SDK}/system-images/android-{api}/{tag}/{abi}/system.img`] = "",
	}
end

-- Everything installed: SDK, Studio and a Google Play image.
local function full_files(): { [string]: string }
	return merge(sdk_files(SDK), studio_files(), image_files("35", "google_apis_playstore", "arm64-v8a", "Google Play"))
end

local PIXEL_9_CONFIG = [=[avd.ini.encoding=UTF-8
abi.type=arm64-v8a
hw.cpu.arch=arm64
hw.device.name=pixel_9
image.sysdir.1=system-images/android-35/google_apis_playstore/arm64-v8a/
tag.id=google_apis_playstore
tag.display=Google Play
hw.lcd.width=1080
hw.lcd.height=2424
hw.lcd.density=420
hw.ramSize=2048
disk.dataPartition.size=6442450944
hw.keyboard=yes
hw.gpu.enabled=yes
hw.gpu.mode=auto
fastboot.forceColdBoot=yes
hw.mainKeys=no
]=]

-- Trimmed `sdkmanager --list` of this Mac (cmdline-tools 24.0, native format, Apple Silicon host):
-- the installed section as is, then a selection of the available packages across APIs, tags, both
-- ABIs, minor releases, betas and canary builds.
local LIST = [=[Installed packages:
  build-tools/35.0.0                                                                      35.0.0                                        Android SDK Build-Tools 35
  build-tools/36.0.0                                                                      36.0.0                                        Android SDK Build-Tools 36
  build-tools/37.0.0                                                                      37.0.0                                        Android SDK Build-Tools 37
  cmake/3.22.1                                                                            3.22.1                                        CMake 3.22.1
  cmdline-tools/latest                                                                    unknown              ->        24.0.0         Android SDK Command-line Tools (latest)
  emulator                                                                                37.1.11              ->        37.3.10        Android Emulator
  ndk/28.2.13676358                                                                       28.2.13676358                                 NDK (Side by side) 28.2.13676358
  ndk/30.0.16138531                                                                       30.0.16138531-rc.3                            NDK (Side by side) 30.0.16138531
  ndk/30.0.16248370                                                                       unknown              ->        30.0.16248370  NDK (Side by side) 30.0.16248370
  platform-tools                                                                          37.0.1               ->        37.0.3         Android SDK Platform-Tools
  platforms/android-34                                                                    3.0.0                                         Android SDK Platform 34
  platforms/android-35                                                                    2.0.0                                         Android SDK Platform 35
  platforms/android-36                                                                    2.0.0                                         Android SDK Platform 36
  platforms/android-37.0                                                                  2.0.0                                         Android SDK Platform 37.0
  sources/android-37.0                                                                    2.0.0                                         Sources for Android 37.0
  system-images/android-26/google_apis/arm64-v8a                                          3.0.0                                         Google APIs ARM 64 v8a System Image
Available packages:
  add-ons/addon-google_apis-google-24                                                     1.0.0                                         Google APIs
  build-tools/36.0.0                                                                      36.0.0                                        Android SDK Build-Tools 36
  emulator                                                                                37.3.10                                       Android Emulator
  platforms/android-36                                                                    2.0.0                                         Android SDK Platform 36
  system-images/android-34/google_apis_playstore/arm64-v8a                                14.0.0                                        Google Play ARM 64 v8a System Image
  system-images/android-35-ext15/google_apis_playstore/arm64-v8a                          1.0.0                                         Google Play ARM 64 v8a System Image
  system-images/android-35/default/arm64-v8a                                              2.0.0                                         ARM 64 v8a System Image
  system-images/android-35/default/x86_64                                                 2.0.0                                         Intel x86_64 Atom System Image
  system-images/android-35/google_apis/arm64-v8a                                          9.0.0                                         Google APIs ARM 64 v8a System Image
  system-images/android-35/google_apis/x86_64                                             9.0.0                                         Google APIs Intel x86_64 Atom System Image
  system-images/android-35/google_apis_playstore/arm64-v8a                                9.0.0                                         Google Play ARM 64 v8a System Image
  system-images/android-35/google_apis_playstore/x86_64                                   9.0.0                                         Google Play Intel x86_64 Atom System Image
  system-images/android-35/google_apis_playstore_ps16k/arm64-v8a                          5.0.0                                         16 KB Page Size Google Play ARM 64 v8a System Image
  system-images/android-35/google_apis_playstore_ps16k/x86_64                             5.0.0                                         16 KB Page Size Google Play Intel x86_64 Atom System Image
  system-images/android-35/google_apis_playstore_tablet/arm64-v8a                         9.0.0                                         Google Play Tablet ARM 64 v8a System Image
  system-images/android-35/google_apis_playstore_tablet/x86_64                            9.0.0                                         Google Play Tablet Intel x86_64 Atom System Image
  system-images/android-36.1/android-automotive/arm64-v8a                                 2.0.0                                         Android Automotive with Google APIs arm64-v8a System Image
  system-images/android-36.1/google_apis_playstore/arm64-v8a                              4.0.0                                         Google Play ARM 64 v8a System Image
  system-images/android-36/android-tv/arm64-v8a                                           4.0.0                                         Android TV ARM 64 v8a System Image
  system-images/android-36/android-wear-signed/arm64-v8a                                  1.0.0                                         Wear OS 6.0 ARM 64 v8a System Image (signed)
  system-images/android-36/google_apis/arm64-v8a                                          7.0.0                                         Google APIs ARM 64 v8a System Image
  system-images/android-36/google_apis_playstore/arm64-v8a                                7.0.0                                         Google Play ARM 64 v8a System Image
  system-images/android-36/google_apis_playstore/x86_64                                   7.0.0                                         Google Play Intel x86_64 Atom System Image
  system-images/android-37.0/google_apis/arm64-v8a                                        8.0.0                                         Google APIs ARM 64 v8a System Image
  system-images/android-37.0/google_apis/x86_64                                           8.0.0                                         Google APIs Intel x86_64 Atom System Image
  system-images/android-37.0/google_apis_playstore/arm64-v8a                              8.0.0                                         Google Play ARM 64 v8a System Image
  system-images/android-37.0/google_apis_playstore/x86_64                                 8.0.0                                         Google Play Intel x86_64 Atom System Image
  system-images/android-37.1/google_apis_playstore_ps16k/arm64-v8a                        9.0.0                                         16 KB Page Size Google Play ARM 64 v8a System Image
  system-images/android-37.2-beta3/google_apis_playstore_ps16k/arm64-v8a                  3.0.0                                         16 KB Page Size Google Play ARM 64 v8a System Image
  system-images/android-CANARY/google_apis_playstore_ps16k/arm64-v8a                      15.0.0                                        16 KB Page Size Google Play ARM 64 v8a System Image
  system-images/android-canary-20261104/google_apis_ps16k/arm64-v8a                       18.0.0                                        16 KB Page Size Google APIs ARM 64 v8a System Image
]=]

-- Trimmed `avdmanager list device` (same tools): a phone, a foldable, a tablet-less generic, TV,
-- Wear OS, automotive, AI glasses and old-style ids with spaces.
local DEVICES = [=[Available devices definitions:
id: 0 or "ai_glasses_displayless"
    Name: Audio Glasses
    OEM : Google
    Tag : ai-glasses
---------
id: 1 or "automotive_1024p_landscape"
    Name: Automotive (1024p landscape)
    OEM : Google
    Tag : android-automotive-playstore
---------
id: 17 or "medium_phone"
    Name: Medium Phone
    OEM : Generic
---------
id: 25 or "Nexus 7 2013"
    Name: Nexus 7
    OEM : Google
---------
id: 33 or "pixel_10_pro_fold"
    Name: Pixel 10 Pro Fold
    OEM : Google
---------
id: 55 or "pixel_9"
    Name: Pixel 9
    OEM : Google
---------
id: 69 or "tv_4k"
    Name: Television (4K)
    OEM : Google
    Tag : android-tv
---------
id: 73 or "wearos_small_round"
    Name: Wear OS Small Round
    OEM : Google
    Tag : android-wear
---------
id: 91 or "6.7in Foldable"
    Name: 6.7" Horizontal Fold-in
    OEM : Generic
]=]

do -- version_name
	local _, android = setup()
	eq(android.version_name(35), "Android 15")
	eq(android.version_name(36), "Android 16")
	eq(android.version_name(26), "Android 8.0")
	eq(android.version_name(27), "Android 8.1")
	eq(android.version_name(35, "android-35"), "Android 15")
	eq(android.version_name(36, "36.1"), "Android 16 QPR2")
	eq(android.version_name(36, "36.2"), "Android 16 (API 36.2)")
	eq(android.version_name(34, "34-ext10"), "Android 14 (ext 10)")
	eq(android.version_name(37, "37.0"), "Android 17")
	eq(android.version_name(37, "37.2-beta3"), "Android 17 (API 37.2) beta 3")
	eq(android.version_name(36, "Baklava"), "Android Baklava")
	eq(android.version_name(0, "CANARY"), "Android Canary")
	eq(android.version_name(0, "canary-20261104"), "Android Canary 20261104")
	eq(android.version_name(99), "Android API 99")
end

do -- detect: root order is override, ANDROID_HOME, ANDROID_SDK_ROOT, Android Studio, default location
	local function dirs(env: any, list: { string })
		for _, d in list do
			env.dirs[d] = true
		end
	end
	local function root_of(vars: { [string]: string }, make: { string }, override: string?, files: { [string]: string }?): (string?, string?)
		local env, android = setup(files, vars)
		dirs(env, make)
		local sdk = android.detect(override)
		return sdk.root, sdk.root_source
	end

	local root, source = root_of({ ANDROID_HOME = "/h", ANDROID_SDK_ROOT = "/r" }, { "/h", "/r", HOME .. "/custom/sdk", SDK }, "~/custom/sdk")
	eq(root, HOME .. "/custom/sdk", "override")
	eq(source, "设置")

	root, source = root_of({ ANDROID_HOME = "/h", ANDROID_SDK_ROOT = "/r" }, { "/h", "/r", SDK }, "/missing")
	eq(root, "/h", "a missing override falls through to ANDROID_HOME")
	eq(source, "ANDROID_HOME")

	root, source = root_of({ ANDROID_HOME = "/gone", ANDROID_SDK_ROOT = "/r" }, { "/r", SDK }, nil)
	eq(root, "/r", "ANDROID_HOME must exist")
	eq(source, "ANDROID_SDK_ROOT")

	root, source = root_of({ ANDROID_HOME = "" }, { SDK }, "   ")
	eq(root, SDK, "blank override and empty variables are ignored")
	eq(source, "默认位置")

	-- Android Studio's setting: the newest settings folder wins; $USER_HOME$ and XML entities expand.
	local base = HOME .. "/Library/Application Support/Google"
	local function xml(value: string): string
		return `<application>\n<component name="AndroidSdkPathStore">\n<option name="androidSdkAbsolutePath" value="{value}" />\n</component>\n</application>`
	end
	local studio = {
		[base .. "/AndroidStudio2026.1.3/options/android.sdk.path.xml"] = xml("$USER_HOME$/old-sdk"),
		[base .. "/AndroidStudio2026.2.1/options/android.sdk.path.xml"] = xml("$USER_HOME$/new &amp; sdk"),
		[base .. "/AndroidStudio2026.10/options/colors.scheme.xml"] = "<application/>",
	}
	root, source = root_of({}, { HOME .. "/old-sdk", HOME .. "/new & sdk", SDK }, nil, studio)
	eq(root, HOME .. "/new & sdk", "newest Studio settings")
	eq(source, "Android Studio")

	root, source = root_of({}, { HOME .. "/old-sdk", SDK }, nil, studio)
	eq(root, HOME .. "/old-sdk", "the newest setting points at a missing folder: use the older one")
	eq(source, "Android Studio")

	root, source = root_of({}, { SDK }, nil, studio)
	eq(root, SDK, "Studio settings that point nowhere leave the default location")
	eq(source, "默认位置")

	-- Nothing found.
	local env, android = setup()
	local sdk = android.detect()
	eq(sdk.root, nil)
	eq(sdk.root_source, nil)
	eq(sdk.emulator, nil)
	eq(sdk.adb, nil)
	eq(sdk.sdkmanager, nil)
	eq(sdk.avdmanager, nil)
	eq(sdk.java, nil)
	eq(sdk.studio, nil)
	eq(next(sdk.versions), nil)
	eq(sdk.abi, "x86_64")
	eq(sdk.avd_home, AVD_HOME)
	eq(#env.calls, 0, "detect runs no process")
end

do -- detect: tools, versions, Studio, JBR and the host ABI
	local env, android = setup(full_files())
	env.dirs[SDK] = true
	local sdk = android.detect()
	eq(sdk.root, SDK)
	eq(sdk.root_source, "默认位置")
	eq(sdk.emulator, EMULATOR)
	eq(sdk.adb, ADB)
	eq(sdk.sdkmanager, SDKMANAGER)
	eq(sdk.avdmanager, AVDMANAGER)
	eq(sdk.versions.emulator, "37.1.11")
	eq(sdk.versions["platform-tools"], "37.0.1")
	eq(sdk.versions["cmdline-tools"], "24.0")
	eq(sdk.studio.app, STUDIO)
	eq(sdk.studio.version, "2026.2.1")
	eq(sdk.studio.jbr, JBR)
	eq(sdk.java, JAVA, "Studio's JBR is the Java")
	eq(sdk.abi, "arm64-v8a", "the emulator package is built for the host")
	eq(#env.calls, 0)

	-- An x86_64 emulator wins over Apple Silicon hints (Rosetta machines).
	local files = sdk_files(SDK)
	files[SDK .. "/emulator/qemu/darwin-aarch64/qemu-system-aarch64"] = nil
	files[SDK .. "/emulator/qemu/darwin-x86_64/qemu-system-x86_64"] = ""
	files["/opt/homebrew/bin/brew"] = ""
	local _, a2 = setup(files)
	eq(a2.detect(SDK).abi, "x86_64")

	-- Without an emulator: Homebrew's prefix means Apple Silicon; Studio's launcher architecture too.
	local _, a3 = setup({ ["/opt/homebrew/bin/brew"] = "" })
	eq(a3.detect().abi, "arm64-v8a")
	local _, a4 = setup({ [STUDIO .. "/Contents/Resources/product-info.json"] = '{"launch":[{"os":"macOS","arch":"aarch64"}]}' })
	eq(a4.detect().abi, "arm64-v8a")
end

do -- detect: command-line tools folders (latest, newest numbered, legacy tools) and adb on PATH
	local files = {
		[SDK .. "/cmdline-tools/9.0/bin/sdkmanager"] = "",
		[SDK .. "/cmdline-tools/9.0/bin/avdmanager"] = "",
		[SDK .. "/cmdline-tools/9.0/source.properties"] = "Pkg.Revision=9.0\n",
		[SDK .. "/cmdline-tools/10.0/bin/sdkmanager"] = "",
		[SDK .. "/cmdline-tools/10.0/bin/avdmanager"] = "",
		[SDK .. "/cmdline-tools/10.0/source.properties"] = "Pkg.Revision=10.0\n",
		[SDK .. "/tools/bin/sdkmanager"] = "",
		["/opt/homebrew/bin/adb"] = "",
	}
	local _, android = setup(files)
	local sdk = android.detect(SDK)
	eq(sdk.sdkmanager, SDK .. "/cmdline-tools/10.0/bin/sdkmanager", "10.0 is newer than 9.0")
	eq(sdk.avdmanager, SDK .. "/cmdline-tools/10.0/bin/avdmanager")
	eq(sdk.versions["cmdline-tools"], "10.0")
	eq(sdk.adb, "/opt/homebrew/bin/adb", "no platform-tools: adb from PATH")
	eq(sdk.versions["platform-tools"], nil)

	local _, a2 = setup({ [SDK .. "/tools/bin/sdkmanager"] = "", [SDK .. "/tools/bin/avdmanager"] = "", [SDK .. "/tools/source.properties"] = "Pkg.Revision=26.1.1\n" })
	local legacy = a2.detect(SDK)
	eq(legacy.sdkmanager, SDK .. "/tools/bin/sdkmanager")
	eq(legacy.versions["cmdline-tools"], "26.1.1")
end

do -- detect: Java is Studio's JBR, then $JAVA_HOME, Homebrew and system JDKs; Java older than 17 is skipped
	local function java_of(files: { [string]: string }, vars: { [string]: string }?): string?
		local _, android = setup(files, vars)
		return android.detect().java
	end
	local jdk17 = { ["/jdk17/bin/java"] = "", ["/jdk17/release"] = 'JAVA_VERSION="17.0.9"\n' }
	eq(java_of(merge(jdk17, studio_files()), { JAVA_HOME = "/jdk17" }), JAVA, "JBR first")
	eq(java_of(jdk17, { JAVA_HOME = "/jdk17" }), "/jdk17/bin/java")
	eq(java_of({ ["/jdk8/bin/java"] = "", ["/jdk8/release"] = 'JAVA_VERSION="1.8.0_345"\n' }, { JAVA_HOME = "/jdk8" }), nil, "Java 8")
	eq(java_of({ ["/jdk11/bin/java"] = "", ["/jdk11/release"] = 'JAVA_VERSION="11.0.2"\n' }, { JAVA_HOME = "/jdk11" }), nil, "Java 11")
	eq(java_of({ ["/opt/homebrew/opt/openjdk@17/bin/java"] = "", ["/opt/homebrew/opt/openjdk@21/bin/java"] = "" }), "/opt/homebrew/opt/openjdk@21/bin/java", "newest Homebrew keg")
	eq(java_of({ ["/opt/homebrew/opt/openjdk/bin/java"] = "", ["/opt/homebrew/opt/openjdk@21/bin/java"] = "" }), "/opt/homebrew/opt/openjdk/bin/java", "the unversioned keg is the newest")
	eq(java_of({ ["/Library/Java/JavaVirtualMachines/zulu-21.jdk/Contents/Home/bin/java"] = "" }), "/Library/Java/JavaVirtualMachines/zulu-21.jdk/Contents/Home/bin/java")
	eq(java_of({ ["/jdk11/bin/java"] = "", ["/jdk11/release"] = 'JAVA_VERSION="11.0.2"\n', ["/opt/homebrew/opt/openjdk@21/bin/java"] = "" }, { JAVA_HOME = "/jdk11" }), "/opt/homebrew/opt/openjdk@21/bin/java", "Java 11 is skipped for the next candidate")
end

do -- detect: AVD folder
	local function avd_home(vars: { [string]: string }): string
		local _, android = setup(nil, vars)
		return android.detect().avd_home
	end
	eq(avd_home({}), AVD_HOME)
	eq(avd_home({ ANDROID_USER_HOME = "/u/.android" }), "/u/.android/avd")
	eq(avd_home({ ANDROID_USER_HOME = "/u/.android", ANDROID_AVD_HOME = "~/avds" }), HOME .. "/avds", "ANDROID_AVD_HOME wins")
	eq(avd_home({ ANDROID_SDK_HOME = "/sdkhome" }), "/sdkhome/.android/avd", "legacy ANDROID_SDK_HOME")
end

do -- installed_images: source.properties or package.xml; folders without a description don't count
	local files = merge(
		image_files("35", "google_apis_playstore", "arm64-v8a", "Google Play"),
		image_files("35", "google_apis_playstore", "x86_64", "Google Play Intel x86_64 Atom System Image"),
		{
			[SDK .. "/system-images/android-36.1/google_apis/arm64-v8a/package.xml"] = '<?xml version="1.0"?><ns2:repository><localPackage path="system-images;android-36.1;google_apis;arm64-v8a"><type-details><api-level>36</api-level><tag><id>google_apis</id><display>Google APIs</display></tag></type-details><revision><major>4</major></revision></localPackage></ns2:repository>',
			[SDK .. "/system-images/android-34/default/arm64-v8a/system.img"] = "",
			[SDK .. "/system-images/android-Baklava/google_apis_playstore_ps16k/arm64-v8a/source.properties"] = "Pkg.Revision=3\nSystemImage.TagDisplay=16 KB Page Size Google Play\n",
		}
	)
	local _, android = setup(files)
	local images = android.installed_images(android.detect(SDK))
	eq(#images, 4)
	local by_id: { [string]: any } = {}
	for _, img in images do
		by_id[img.id] = img
	end
	local play = by_id["system-images;android-35;google_apis_playstore;arm64-v8a"]
	eq(play.api, 35)
	eq(play.api_str, "35")
	eq(play.tag, "google_apis_playstore")
	eq(play.tag_display, "Google Play")
	eq(play.abi, "arm64-v8a")
	eq(play.version, "Android 15")
	eq(play.installed, true)
	eq(play.path, SDK .. "/system-images/android-35/google_apis_playstore/arm64-v8a")
	eq(play.revision, "9")
	eq(play.family, "phone")
	eq(by_id["system-images;android-35;google_apis_playstore;x86_64"].tag_display, "Google Play Intel x86_64 Atom System Image")
	local minor = by_id["system-images;android-36.1;google_apis;arm64-v8a"]
	eq(minor.api, 36)
	eq(minor.version, "Android 16 QPR2")
	eq(minor.tag_display, "Google APIs")
	eq(minor.revision, "4")
	local preview = by_id["system-images;android-Baklava;google_apis_playstore_ps16k;arm64-v8a"]
	eq(preview.api, 36)
	eq(preview.version, "Android Baklava")
	eq(android.is_preview(preview), true)
	eq(android.is_preview(play), false)
	eq(by_id["system-images;android-34;default;arm64-v8a"], nil, "no package description")
	eq(#android.installed_images({ avd_home = AVD_HOME, versions = {}, abi = "x86_64" }), 0, "no SDK")
end

do -- avds: every .ini, config.ini parsed, unavailable images and configs explained
	local files = merge(full_files(), {
		[AVD_HOME .. "/Pixel_9_API_35.ini"] = `avd.ini.encoding=UTF-8\npath={AVD_HOME}/Pixel_9_API_35.avd\npath.rel=avd/Pixel_9_API_35.avd\ntarget=android-35\n`,
		[AVD_HOME .. "/Pixel_9_API_35.avd/config.ini"] = PIXEL_9_CONFIG,
		-- Image not installed; the display name lives in the .ini.
		[AVD_HOME .. "/Fold_Test.ini"] = `path={AVD_HOME}/Fold_Test.avd\navd.ini.displayname=Fold Test\ntarget=android-36\n`,
		[AVD_HOME .. "/Fold_Test.avd/config.ini"] = "abi.type=arm64-v8a\nhw.device.name=pixel_10_pro_fold\nimage.sysdir.1=system-images/android-36/google_apis_playstore/arm64-v8a/\ntag.id=google_apis_playstore\ntag.display=Google Play\nhw.lcd.width=1008\nhw.lcd.height=2244\nhw.lcd.density=390\n",
		-- A tablet that sets its own display name; family comes from the hardware profile.
		[AVD_HOME .. "/tab.ini"] = `path={AVD_HOME}/tab.avd\n`,
		[AVD_HOME .. "/tab.avd/config.ini"] = "avd.ini.displayname=My Tablet\nabi.type=arm64-v8a\nhw.device.name=pixel_tablet\nimage.sysdir.1=system-images/android-35/google_apis_playstore/arm64-v8a/\ntag.id=google_apis_playstore\nhw.lcd.width=2560\nhw.lcd.height=1600\nhw.lcd.density=320\n",
		-- Family from the image tag.
		[AVD_HOME .. "/tv_one.ini"] = `path={AVD_HOME}/tv_one.avd\n`,
		[AVD_HOME .. "/tv_one.avd/config.ini"] = "abi.type=arm64-v8a\nhw.device.name=tv_1080p\nimage.sysdir.1=system-images/android-35/google_apis_playstore/arm64-v8a/\ntag.id=android-tv\n",
		-- Home folder moved: the absolute path is stale, path.rel still leads there.
		[AVD_HOME .. "/moved.ini"] = "path=/Users/old/.android/avd/moved.avd\npath.rel=avd/moved.avd\n",
		[AVD_HOME .. "/moved.avd/config.ini"] = "hw.device.name=Custom Phone\nimage.sysdir.1=system-images/android-35/google_apis_playstore/arm64-v8a/\nhw.lcd.width=720\nhw.lcd.height=1280\nhw.lcd.density=320\n",
		-- .ini without a folder, and files that aren't AVDs.
		[AVD_HOME .. "/no_cfg.ini"] = "path=/gone/no_cfg.avd\ntarget=android-34\n",
		[AVD_HOME .. "/notes.txt"] = "x",
	})
	local env, android = setup(files)
	env.dirs[SDK] = true
	local sdk = android.detect()
	local list = android.avds(sdk)
	local by_id: { [string]: any } = {}
	for _, d in list do
		by_id[d.id] = d
	end
	eq(#list, 6)

	local p = by_id["android:Pixel_9_API_35"]
	eq(p.platform, "android")
	eq(p.name, "Pixel 9 API 35", "name with _ as spaces")
	eq(p.state, "off")
	eq(p.os, "Android 15")
	eq(p.api, 35)
	eq(p.model, "Pixel 9")
	eq(p.family, "phone")
	eq(p.abi, "arm64-v8a")
	eq(p.tag, "Google Play")
	eq(p.screen.w, 1080)
	eq(p.screen.h, 2424)
	eq(p.screen.dpi, 420)
	eq(p.path, AVD_HOME .. "/Pixel_9_API_35.avd")
	eq(p.available, true)
	eq(p.error, nil)
	eq(p.last_used, nil)
	eq(p.size, nil)

	local f = by_id["android:Fold_Test"]
	eq(f.name, "Fold Test", "displayname from the .ini")
	eq(f.os, "Android 16")
	eq(f.model, "Pixel 10 Pro Fold")
	eq(f.family, "phone", "foldables are phones")
	eq(f.available, false)
	eq(f.error, "缺少系统镜像 system-images;android-36;google_apis_playstore;arm64-v8a")

	local t = by_id["android:tab"]
	eq(t.name, "My Tablet")
	eq(t.model, "Pixel Tablet")
	eq(t.family, "tablet")
	eq(t.screen.w, 2560)

	eq(by_id["android:tv_one"].family, "tv")
	eq(by_id["android:tv_one"].tag, "Android TV", "tag.display missing: derived from the tag")

	local m = by_id["android:moved"]
	eq(m.path, AVD_HOME .. "/moved.avd", "path.rel")
	eq(m.model, "Custom Phone", "unknown hardware names stay")
	eq(m.family, "phone", "720x1280 at 320 dpi is a phone")
	eq(m.available, true)

	local n = by_id["android:no_cfg"]
	eq(n.name, "no cfg")
	eq(n.path, nil)
	eq(n.available, false)
	eq(n.error, "缺少 AVD 配置 config.ini")
	eq(n.os, "Android 14", "API from the .ini target")
	eq(n.api, 34)

	-- No SDK at all: AVDs are listed, none can start.
	local no_sdk: { [string]: string } = {}
	for k, v in files do
		if string.sub(k, 1, #SDK) ~= SDK then
			no_sdk[k] = v
		end
	end
	local _, a2 = setup(no_sdk)
	local d2 = a2.avds(a2.detect())
	eq(#d2, 6)
	for _, d in d2 do
		eq(d.available, false)
	end
	eq(d2[1].error, "未找到 Android SDK")
	eq(#a2.avds({ avd_home = "/nowhere", versions = {}, abi = "x86_64" }), 0)
end

do -- running: emulator discovery files
	local files = {
		[RUNNING .. "/pid_72422.ini"] = "avd.id=fd_api26\nport.serial=5554\nport.adb=5555\navd.name=fd_api26\navd.dir=/Users/zero/.android/avd/fd_api26.avd\ngrpc.port=8554\ngrpc.token=SUYIEC99VWFkOWGmb0iiHqAdivDfl2W1fTs8a2tnVRGWKg2yW1u0bBPmQroGqLs60RJCVa11YAFaGvH6xx3f9g==\ncmdline=\"/Users/zero/Library/Android/sdk/emulator/qemu/darwin-aarch64/qemu-system-aarch64\" \"-avd\" \"fd_api26\"\n",
		[RUNNING .. "/72422/jwks/7a53334c.jwk"] = "{}",
		-- A second file for the same AVD (a stale one): the newer pid wins.
		[RUNNING .. "/pid_100.ini"] = "avd.name=fd_api26\nport.serial=5560\n",
		-- No gRPC, avd.id only.
		[RUNNING .. "/pid_9000.ini"] = "avd.id=Pixel_9\nport.serial=5556\n",
		-- Tokenless gRPC.
		[RUNNING .. "/pid_9001.ini"] = "avd.name=tv\nport.serial=5558\ngrpc.port=8558\ngrpc.token=\n",
		-- Junk: no AVD, no console port, not a pid file, binary noise.
		[RUNNING .. "/pid_5.ini"] = "port.serial=5562\n",
		[RUNNING .. "/pid_6.ini"] = "avd.name=nope\n",
		[RUNNING .. "/pid_x.ini"] = "avd.name=nope2\nport.serial=5564\n",
		[RUNNING .. "/notes.txt"] = "avd.name=nope3\nport.serial=5566\n",
		[RUNNING .. "/pid_7.ini"] = "\0\1\2 not an ini",
	}
	local _, android = setup(files)
	local running = android.running(android.detect())
	local names: { string } = {}
	for name in running do
		table.insert(names, name)
	end
	table.sort(names)
	eq(table.concat(names, ","), "Pixel_9,fd_api26,tv")
	local r = running.fd_api26
	eq(r.serial, "emulator-5554")
	eq(r.pid, 72422)
	eq(r.console, 5554)
	eq(r.grpc.port, 8554)
	eq(r.grpc.token, "SUYIEC99VWFkOWGmb0iiHqAdivDfl2W1fTs8a2tnVRGWKg2yW1u0bBPmQroGqLs60RJCVa11YAFaGvH6xx3f9g==")
	eq(running.Pixel_9.serial, "emulator-5556")
	eq(running.Pixel_9.grpc, nil)
	eq(running.tv.grpc.port, 8558)
	eq(running.tv.grpc.token, nil, "an empty token is no token")

	local _, none = setup()
	eq(next(none.running(none.detect())), nil, "no discovery folder")
end

do -- running: Linux looks in $XDG_RUNTIME_DIR and /tmp/android-$USER
	local env = F.new({ env = { HOME = HOME, PATH = "/usr/bin", XDG_RUNTIME_DIR = "/run/user/1000", USER = "zero" } })
	env.tern.runtime.os = "linux"
	env.files["/run/user/1000/avd/running/pid_11.ini"] = "avd.name=a\nport.serial=5554\n"
	env.files["/tmp/android-zero/avd/running/pid_12.ini"] = "avd.name=b\nport.serial=5556\n"
	harness.fresh(env)
	local android = require("../lib/android")
	local running = android.running(android.detect())
	eq(running.a.serial, "emulator-5554")
	eq(running.b.serial, "emulator-5556")
end

-- The images of `available_images` as a list of ids.
local function ids(images: { any }): { string }
	local out: { string } = {}
	for _, img in images do
		table.insert(out, img.id)
	end
	return out
end

local function recommended(images: { any }): { string }
	local out: { string } = {}
	for _, img in images do
		if img.recommended then
			table.insert(out, img.id)
		end
	end
	return out
end

do -- available_images: native sdkmanager --list, ABI filter, newest first, one recommendation, merged with the disk
	local files = merge(
		full_files(),
		image_files("26", "google_apis", "arm64-v8a", "Google APIs"),
		-- Installed but absent from the list (offline-only image).
		image_files("33", "google_apis", "arm64-v8a", "Google APIs")
	)
	local env, android = setup(files, nil, function(argv: { string }): any
		return ok(LIST)
	end)
	env.dirs[SDK] = true
	local sdk = android.detect()
	local got: any, err: any
	android.available_images(sdk, function(images, e)
		got, err = images, e
	end)
	env.drain()
	eq(err, nil)
	eq(joined(env.calls[1].argv), `{SDKMANAGER} --list --sdk_root={SDK}`)
	eq(env.calls[1].opts.env.JAVA_HOME, JBR)
	eq(env.calls[1].opts.env.ANDROID_AVD_HOME, AVD_HOME)
	for _, img in got do
		eq(img.abi, "arm64-v8a", "only the host ABI")
	end
	local order = ids(got)
	eq(order[1], "system-images;android-37.2-beta3;google_apis_playstore_ps16k;arm64-v8a", "newest first")
	eq(order[2], "system-images;android-37.1;google_apis_playstore_ps16k;arm64-v8a")
	eq(order[3], "system-images;android-37.0;google_apis_playstore;arm64-v8a", "Google Play before Google APIs within an API")
	eq(order[4], "system-images;android-37.0;google_apis;arm64-v8a")
	eq(order[5], "system-images;android-36.1;google_apis_playstore;arm64-v8a", "36.1 is newer than 36")
	eq(order[6], "system-images;android-36.1;android-automotive;arm64-v8a")
	eq(order[7], "system-images;android-36;google_apis_playstore;arm64-v8a")
	eq(order[8], "system-images;android-36;google_apis;arm64-v8a")
	eq(order[9], "system-images;android-36;android-tv;arm64-v8a")
	eq(order[10], "system-images;android-36;android-wear-signed;arm64-v8a")
	eq(order[11], "system-images;android-35-ext15;google_apis_playstore;arm64-v8a", "an extension level is newer than its base")
	eq(table.concat({ table.unpack(order, 12, 16) }, " "), table.concat({
		"system-images;android-35;google_apis_playstore;arm64-v8a",
		"system-images;android-35;google_apis;arm64-v8a",
		"system-images;android-35;default;arm64-v8a",
		"system-images;android-35;google_apis_playstore_tablet;arm64-v8a",
		"system-images;android-35;google_apis_playstore_ps16k;arm64-v8a",
	}, " "), "tag order within API 35")
	eq(order[17], "system-images;android-34;google_apis_playstore;arm64-v8a")
	eq(order[18], "system-images;android-33;google_apis;arm64-v8a", "an installed image the list lacks")
	eq(order[19], "system-images;android-26;google_apis;arm64-v8a")
	eq(order[20], "system-images;android-CANARY;google_apis_playstore_ps16k;arm64-v8a", "canary builds last")
	eq(order[21], "system-images;android-canary-20261104;google_apis_ps16k;arm64-v8a")
	eq(#order, 21)

	eq(table.concat(recommended(got), ","), "system-images;android-37.0;google_apis_playstore;arm64-v8a", "newest stable Google Play image, not a beta or 16 KB one")

	local by_id: { [string]: any } = {}
	for _, img in got do
		by_id[img.id] = img
	end
	local play36 = by_id["system-images;android-36;google_apis_playstore;arm64-v8a"]
	eq(play36.installed, false)
	eq(play36.path, nil)
	eq(play36.revision, "7.0.0")
	eq(play36.version, "Android 16")
	eq(play36.tag_display, "Google Play")
	eq(play36.family, "phone")
	local installed35 = by_id["system-images;android-35;google_apis_playstore;arm64-v8a"]
	eq(installed35.installed, true, "installed on disk, listed as available")
	eq(installed35.path, SDK .. "/system-images/android-35/google_apis_playstore/arm64-v8a")
	local on26 = by_id["system-images;android-26;google_apis;arm64-v8a"]
	eq(on26.installed, true)
	eq(on26.revision, "3.0.0")
	eq(by_id["system-images;android-33;google_apis;arm64-v8a"].installed, true)
	eq(by_id["system-images;android-36;android-tv;arm64-v8a"].family, "tv")
	eq(by_id["system-images;android-36;android-wear-signed;arm64-v8a"].family, "wear")
	eq(by_id["system-images;android-36.1;android-automotive;arm64-v8a"].family, "auto")
	eq(by_id["system-images;android-37.1;google_apis_playstore_ps16k;arm64-v8a"].tag_display, "Google Play (16 KB)")
	eq(by_id["system-images;android-37.2-beta3;google_apis_playstore_ps16k;arm64-v8a"].version, "Android 17 (API 37.2) beta 3")
	eq(android.is_preview(by_id["system-images;android-37.2-beta3;google_apis_playstore_ps16k;arm64-v8a"]), true)
	eq(android.is_preview(by_id["system-images;android-CANARY;google_apis_playstore_ps16k;arm64-v8a"]), true)
	eq(android.is_preview(by_id["system-images;android-37.1;google_apis_playstore_ps16k;arm64-v8a"]), false)
	eq(android.is_preview(by_id["system-images;android-35-ext15;google_apis_playstore;arm64-v8a"]), false)
	eq(by_id["system-images;android-35;default;x86_64"], nil)

	-- An Intel host sees the x86_64 images only.
	local env2, a2 = setup(files, nil, function(): any
		return ok(LIST)
	end)
	env2.dirs[SDK] = true
	local sdk2 = a2.detect()
	sdk2.abi = "x86_64"
	local got2: any
	a2.available_images(sdk2, function(images)
		got2 = images
	end)
	env2.drain()
	for _, img in got2 do
		eq(img.abi, "x86_64")
	end
	eq(got2[1].id, "system-images;android-37.0;google_apis_playstore;x86_64")
	eq(table.concat(recommended(got2), ","), "system-images;android-37.0;google_apis_playstore;x86_64")
	eq(#got2, 8)
end

do -- available_images: Java-style sdkmanager output, Google APIs recommended without a Play image
	local java_list = [=[Loading local repository...
[=========                              ] 25% Loading local repository...
Installed packages:
  Path                                        | Version | Description                         | Location
  -------                                     | ------- | -------                             | -------
  emulator                                    | 33.1.24 | Android Emulator                    | emulator
  system-images;android-33;google_apis;arm64-v8a | 7    | Google APIs ARM 64 v8a System Image | system-images/android-33/google_apis/arm64-v8a

Available Packages:
  Path                                              | Version | Description
  -------                                           | ------- | -------
  platforms;android-34                              | 3       | Android SDK Platform 34
  system-images;android-34;default;arm64-v8a        | 3       | ARM 64 v8a System Image
  system-images;android-34;google_apis;arm64-v8a    | 13      | Google APIs ARM 64 v8a System Image
  system-images;android-34;google_apis;x86_64       | 13      | Google APIs Intel x86_64 Atom System Image
  system-images;android-UpsideDownCake;google_apis;arm64-v8a | 1 | Google APIs ARM 64 v8a System Image

Available Updates:
  ID                | Installed | Available
  -------           | -------   | -------
  emulator          | 33.1.24   | 34.1.9
]=]
	local env, android = setup(merge(sdk_files(SDK), { ["/opt/homebrew/opt/openjdk@21/bin/java"] = "" }), nil, function(): any
		return ok(java_list)
	end)
	env.dirs[SDK] = true
	local sdk = android.detect()
	-- The Java launcher: it needs the java found above.
	env.files[SDKMANAGER] = '#!/bin/sh\nJAVACMD="$JAVA_HOME/bin/java"\n'
	local got: any, err: any
	android.available_images(sdk, function(images, e)
		got, err = images, e
	end)
	env.drain()
	eq(err, nil)
	eq(env.calls[1].opts.env.JAVA_HOME, "/opt/homebrew/opt/openjdk@21")
	eq(table.concat(ids(got), " "), "system-images;android-34;google_apis;arm64-v8a system-images;android-34;default;arm64-v8a system-images;android-33;google_apis;arm64-v8a system-images;android-UpsideDownCake;google_apis;arm64-v8a")
	-- Codename-only API: sorts last (unknown build), and is never the recommendation.
	eq(table.concat(recommended(got), ","), "system-images;android-34;google_apis;arm64-v8a", "no Play image: Google APIs")
	eq(got[1].installed, false)
	eq(got[3].installed, true)
	eq(got[3].revision, "7")
	eq(got[4].api, 34)
	eq(got[4].version, "Android UpsideDownCake")

	-- Only previews: nothing to recommend.
	local env2, a2 = setup(merge(sdk_files(SDK), studio_files()), nil, function(): any
		return ok("Available packages:\n  system-images/android-CANARY/google_apis_playstore_ps16k/arm64-v8a   15.0.0   16 KB Page Size Google Play ARM 64 v8a System Image\n  system-images/android-37.2-beta3/google_apis/arm64-v8a   3.0.0   Google APIs ARM 64 v8a System Image\n")
	end)
	env2.dirs[SDK] = true
	local got2: any
	a2.available_images(a2.detect(), function(images)
		got2 = images
	end)
	env2.drain()
	eq(#got2, 2)
	eq(#recommended(got2), 0)
end

do -- available_images: tools missing or failing still return what is installed, with the reason
	local installed = merge(image_files("35", "google_apis_playstore", "arm64-v8a", "Google Play"), { [SDK .. "/emulator/qemu/darwin-aarch64/qemu-system-aarch64"] = "" })

	-- No sdkmanager.
	local env, android = setup(merge(installed, { [ADB] = "" }))
	env.dirs[SDK] = true
	local got: any, err: any
	android.available_images(android.detect(), function(images, e)
		got, err = images, e
	end)
	eq(err, "未安装 sdkmanager，请先安装命令行工具")
	eq(#got, 1, "answered at once, without a process")
	eq(got[1].installed, true)
	eq(got[1].recommended, true)
	eq(#env.calls, 0)

	-- A Java sdkmanager without Java.
	local env2, a2 = setup(merge(installed, { [SDKMANAGER] = 'JAVACMD="$JAVA_HOME/bin/java"' }))
	env2.dirs[SDK] = true
	local err2: any
	a2.available_images(a2.detect(), function(_, e)
		err2 = e
	end)
	eq(err2, "未找到 Java 17+（sdkmanager 需要）")
	eq(#env2.calls, 0)

	-- sdkmanager fails (offline): what it printed still counts, the error says why.
	local env3, a3 = setup(merge(installed, sdk_files(SDK)), nil, function(): any
		return bad("Warning: Unable to download the manifest\njava.net.UnknownHostException: dl.google.com", 1)
	end)
	env3.dirs[SDK] = true
	local got3: any, err3: any
	a3.available_images(a3.detect(), function(images, e)
		got3, err3 = images, e
	end)
	env3.drain()
	eq(err3, "获取系统镜像列表失败：Warning: Unable to download the manifest\njava.net.UnknownHostException: dl.google.com")
	eq(#got3, 1)

	-- Output nobody can read.
	local env4, a4 = setup(merge(installed, sdk_files(SDK)), nil, function(): any
		return ok("something else entirely\n")
	end)
	env4.dirs[SDK] = true
	local err4: any
	a4.available_images(a4.detect(), function(_, e)
		err4 = e
	end)
	env4.drain()
	eq(err4, "无法解析 sdkmanager 的输出")
end

do -- profiles: avdmanager list device merged with the built-in metadata
	local env, android = setup(full_files(), nil, function(): any
		return ok(DEVICES)
	end)
	env.dirs[SDK] = true
	local got: any, err: any
	android.profiles(android.detect(), function(profiles, e)
		got, err = profiles, e
	end)
	env.drain()
	eq(err, nil)
	eq(joined(env.calls[1].argv), `{AVDMANAGER} list device`)
	eq(env.calls[1].opts.env.JAVA_HOME, JBR)
	local by_id: { [string]: any } = {}
	for _, p in got do
		by_id[p.id] = p
	end
	eq(#got, 9)
	-- Featured profiles first, in the curated order.
	eq(got[1].id, "pixel_10_pro_fold")
	eq(got[2].id, "pixel_9")
	eq(got[3].id, "medium_phone")
	eq(got[4].id, "wearos_small_round")
	eq(got[5].id, "tv_4k")
	eq(got[6].id, "automotive_1024p_landscape")
	eq(got[1].featured, true)
	eq(by_id["Nexus 7 2013"].featured, nil)

	local p9 = by_id.pixel_9
	eq(p9.name, "Pixel 9")
	eq(p9.oem, "Google")
	eq(p9.family, "phone")
	eq(p9.screen.w, 1080)
	eq(p9.screen.h, 2424)
	eq(p9.screen.dpi, 420)
	eq(p9.screen.inches, 6.24)
	eq(p9.play, true)
	eq(by_id.pixel_10_pro_fold.family, "foldable")
	eq(by_id.medium_phone.oem, "Generic")
	eq(by_id.wearos_small_round.family, "wear")
	eq(by_id.tv_4k.family, "tv")
	eq(by_id.tv_4k.name, "Television (4K)", "names are avdmanager's")
	eq(by_id.automotive_1024p_landscape.family, "auto")
	eq(by_id.automotive_1024p_landscape.play, true)
	eq(by_id["6.7in Foldable"].family, "foldable")
	eq(by_id["6.7in Foldable"].name, '6.7" Horizontal Fold-in')
	eq(by_id["Nexus 7 2013"].name, "Nexus 7")
	eq(by_id["Nexus 7 2013"].family, "tablet")
	eq(by_id["Nexus 7 2013"].screen.w, 1200)
	eq(by_id.ai_glasses_displayless.family, "xr")
end

do -- profiles: devices the table doesn't know keep what avdmanager says
	local listing = [=[Available devices definitions:
id: 0 or "acme_fold_x"
    Name: Acme Fold X
    OEM : Acme
---------
id: 1 or "acme_slate"
    Name: Acme Slate Tablet
    OEM : Acme
---------
id: 2 or "acme_tv"
    Name: Acme TV Box
    OEM : Acme
    Tag : android-tv
---------
id: 3 or "plain"
    Name: Plain
]=]
	local env, android = setup(full_files(), nil, function(): any
		return ok(listing)
	end)
	env.dirs[SDK] = true
	local got: any
	android.profiles(android.detect(), function(profiles)
		got = profiles
	end)
	env.drain()
	local by_id: { [string]: any } = {}
	for _, p in got do
		by_id[p.id] = p
	end
	eq(#got, 4)
	eq(by_id.acme_fold_x.family, "foldable")
	eq(by_id.acme_fold_x.oem, "Acme")
	eq(by_id.acme_fold_x.screen, nil)
	eq(by_id.acme_slate.family, "tablet")
	eq(by_id.acme_tv.family, "tv")
	eq(by_id.plain.family, "phone")
	eq(by_id.plain.oem, "Generic")
end

do -- profiles: without avdmanager, or when it fails, the built-in table with the reason
	local env, android = setup(merge(studio_files(), { [ADB] = "" }))
	env.dirs[SDK] = true
	local got: any, err: any
	android.profiles(android.detect(), function(profiles, e)
		got, err = profiles, e
	end)
	eq(err, "未安装 avdmanager，请先安装命令行工具，显示内置设备列表")
	eq(#env.calls, 0)
	eq(got[1].id, "pixel_10")
	local ids_seen: { [string]: boolean } = {}
	for _, p in got do
		ids_seen[p.id] = true
		eq(p.screen ~= nil and p.screen.w > 0, true, p.id)
	end
	for _, want in { "pixel_9", "pixel_9_pro", "pixel_9_pro_xl", "pixel_9_pro_fold", "pixel_8", "pixel_8_pro", "pixel_8a", "pixel_7a", "pixel_fold", "pixel_tablet", "medium_phone", "small_phone", "medium_tablet", "resizable", "wearos_large_round", "wearos_small_round", "tv_1080p", "tv_4k", "automotive_1024p_landscape", "automotive_1080p_landscape" } do
		eq(ids_seen[want], true, "built-in " .. want)
	end

	-- avdmanager needs Java.
	local env2, a2 = setup(sdk_files(SDK))
	env2.dirs[SDK] = true
	local err2: any
	a2.profiles(a2.detect(), function(_, e)
		err2 = e
	end)
	eq(err2, "未找到 Java 17+（avdmanager 需要），显示内置设备列表")

	-- avdmanager fails or prints nothing usable.
	local env3, a3 = setup(full_files(), nil, function(): any
		return bad("Exception in thread \"main\" java.lang.UnsupportedClassVersionError", 1)
	end)
	env3.dirs[SDK] = true
	local got3: any, err3: any
	a3.profiles(a3.detect(), function(profiles, e)
		got3, err3 = profiles, e
	end)
	env3.drain()
	eq(err3, "Exception in thread \"main\" java.lang.UnsupportedClassVersionError，显示内置设备列表")
	eq(got3[1].id, "pixel_10")
	local env4, a4 = setup(full_files(), nil, function(): any
		return ok("\n")
	end)
	env4.dirs[SDK] = true
	local err4: any
	a4.profiles(a4.detect(), function(_, e)
		err4 = e
	end)
	env4.drain()
	eq(err4, "无法解析 avdmanager 的输出，显示内置设备列表")
end

do -- validate_name
	local files = merge(full_files(), {
		[AVD_HOME .. "/Pixel_9.ini"] = "",
		[AVD_HOME .. "/Half_Made.avd/config.ini"] = "",
	})
	local _, android = setup(files)
	local sdk = android.detect(SDK)
	eq(android.validate_name(sdk, ""), "请输入虚拟设备名称")
	eq(android.validate_name(sdk, "my pixel"), "AVD 名称只能包含字母、数字、. _ -")
	eq(android.validate_name(sdk, "a/b"), "AVD 名称只能包含字母、数字、. _ -")
	eq(android.validate_name(sdk, "../x"), "AVD 名称只能包含字母、数字、. _ -")
	eq(android.validate_name(sdk, ".."), "AVD 名称只能包含字母、数字、. _ -")
	eq(android.validate_name(sdk, "名称"), "AVD 名称只能包含字母、数字、. _ -")
	eq(android.validate_name(sdk, "Pixel_9"), "已有同名虚拟设备")
	eq(android.validate_name(sdk, "pixel_9"), "已有同名虚拟设备", "case-insensitive: APFS")
	eq(android.validate_name(sdk, "Half_Made"), "已有同名虚拟设备", "a leftover .avd folder")
	eq(android.validate_name(sdk, "Pixel_9.1-b"), nil)
	eq(android.validate_name(sdk, "Pixel_10"), nil)
end

-- What avdmanager leaves behind for a new AVD.
local function avdmanager_creates(env: any, name: string)
	env.files[`{AVD_HOME}/{name}.ini`] = `avd.ini.encoding=UTF-8\npath={AVD_HOME}/{name}.avd\npath.rel=avd/{name}.avd\ntarget=android-35\n`
	env.files[`{AVD_HOME}/{name}.avd/config.ini`] = PIXEL_9_CONFIG
end

do -- create: avdmanager argv with the "no" answer, then the plugin's defaults patched into config.ini
	local env: any
	local android: any
	env, android = setup(full_files(), nil, function(argv: { string }): any
		if argv[2] == "create" then
			avdmanager_creates(env, argv[5])
		end
		return ok("Auto-selecting single ABI arm64-v8a\n")
	end)
	env.dirs[SDK] = true
	local sdk = android.detect()
	local result: any = "pending"
	android.create(sdk, {
		name = "my_pixel",
		display = "我的 Pixel",
		image = "system-images;android-35;google_apis_playstore;arm64-v8a",
		device = "pixel_9",
		ram_mb = 3072,
		storage_gb = 16,
	}, function(err)
		result = err
	end)
	env.drain()
	eq(result, nil)
	local call = env.calls[1]
	eq(joined(call.argv), `{AVDMANAGER} create avd -n my_pixel -k system-images;android-35;google_apis_playstore;arm64-v8a -d pixel_9`)
	eq(call.opts.stdin, "no\n", "declines the custom hardware profile")
	eq(call.opts.env.JAVA_HOME, JBR)
	eq(call.opts.env.ANDROID_HOME, SDK)
	eq(call.opts.env.ANDROID_AVD_HOME, AVD_HOME)
	eq(#env.calls, 1)
	local cfg = android.config(sdk, "my_pixel")
	eq(cfg["avd.ini.displayname"], "我的 Pixel")
	eq(cfg["hw.keyboard"], "yes")
	eq(cfg["hw.gpu.enabled"], "yes")
	eq(cfg["hw.gpu.mode"], "auto")
	eq(cfg["hw.ramSize"], "3072")
	eq(cfg["disk.dataPartition.size"], "16G")
	eq(cfg["showDeviceFrame"], "no")
	eq(cfg["fastboot.forceColdBoot"], "no", "replaced in place")
	eq(cfg["hw.lcd.width"], "1080", "what avdmanager wrote stays")
	local text = env.files[`{AVD_HOME}/my_pixel.avd/config.ini`]
	local _, count = string.gsub(text, "fastboot%.forceColdBoot=", "")
	eq(count, 1, "no duplicate key")
	_, count = string.gsub(text, "hw%.ramSize=", "")
	eq(count, 1)

	-- No display name, no RAM or storage: the name with spaces; avdmanager's sizes are kept.
	local result2: any = "pending"
	android.create(sdk, {
		name = "second_one",
		image = "system-images;android-35;google_apis_playstore;arm64-v8a",
		device = "pixel_9",
	}, function(err)
		result2 = err
	end)
	env.drain()
	eq(result2, nil)
	local cfg2 = android.config(sdk, "second_one")
	eq(cfg2["avd.ini.displayname"], "second one")
	eq(cfg2["hw.ramSize"], "2048")
	eq(cfg2["disk.dataPartition.size"], "6442450944")
end

do -- create: refusals never start a process
	local env, android = setup(merge(full_files(), { [AVD_HOME .. "/taken.ini"] = "" }))
	env.dirs[SDK] = true
	local sdk = android.detect()
	local image = "system-images;android-35;google_apis_playstore;arm64-v8a"
	local function create(spec: any): any
		local got: any = "pending"
		android.create(sdk, spec, function(err)
			got = err
		end)
		env.drain()
		return got
	end
	eq(create({ name = "taken", image = image, device = "pixel_9" }), "已有同名虚拟设备")
	eq(create({ name = "bad name", image = image, device = "pixel_9" }), "AVD 名称只能包含字母、数字、. _ -")
	eq(create({ name = "x", image = "platforms;android-35", device = "pixel_9" }), "系统镜像无效：platforms;android-35")
	eq(create({ name = "x", image = "system-images;android-34;google_apis;arm64-v8a", device = "pixel_9" }), "系统镜像尚未安装：system-images;android-34;google_apis;arm64-v8a")
	eq(create({ name = "x", image = image, device = "" }), "硬件配置无效")
	eq(create({ name = "x", image = image, device = "-d" }), "硬件配置无效")
	eq(#env.calls, 0)

	local env2, a2 = setup(merge(studio_files(), image_files("35", "google_apis_playstore", "arm64-v8a", "Google Play")))
	env2.dirs[SDK] = true
	local got2: any
	a2.create(a2.detect(), { name = "x", image = image, device = "pixel_9" }, function(err)
		got2 = err
	end)
	eq(got2, "未安装 avdmanager，请先安装命令行工具")

	local env3, a3 = setup(merge(sdk_files(SDK), image_files("35", "google_apis_playstore", "arm64-v8a", "Google Play")))
	env3.dirs[SDK] = true
	local got3: any
	a3.create(a3.detect(), { name = "x", image = image, device = "pixel_9" }, function(err)
		got3 = err
	end)
	eq(got3, "未找到 Java 17+（avdmanager 需要）")
	eq(#env3.calls, 0)
end

do -- create: avdmanager errors are reported; a config that can't be patched says the AVD exists
	local image = "system-images;android-35;google_apis_playstore;arm64-v8a"
	local env, android = setup(full_files(), nil, function(): any
		return bad("Error: Unknown device 'pixel_99'\nValid devices are: pixel_9", 1, "Available devices\n")
	end)
	env.dirs[SDK] = true
	local got: any
	android.create(android.detect(), { name = "x", image = image, device = "pixel_99" }, function(err)
		got = err
	end)
	env.drain()
	eq(got, "创建失败：Error: Unknown device 'pixel_99'\nValid devices are: pixel_9")

	-- avdmanager reports success but wrote no AVD where we look.
	local env2, a2 = setup(full_files())
	env2.dirs[SDK] = true
	local got2: any
	a2.create(a2.detect(), { name = "ghost", image = image, device = "pixel_9" }, function(err)
		got2 = err
	end)
	env2.drain()
	eq(got2, "虚拟设备已创建，但写入配置失败：未找到虚拟设备 ghost")
end

do -- config, update_config, set_display_name
	local files = merge(full_files(), {
		[AVD_HOME .. "/p.ini"] = `path={AVD_HOME}/p.avd\n`,
		[AVD_HOME .. "/p.avd/config.ini"] = PIXEL_9_CONFIG,
	})
	local _, android = setup(files)
	local sdk = android.detect(SDK)
	eq(android.config(sdk, "p")["hw.ramSize"], "2048")
	eq(android.config(sdk, "nope"), nil)
	eq(android.config(sdk, "../p"), nil, "not an AVD name")
	eq(android.update_config(sdk, "p", { ["hw.ramSize"] = "4096", ["hw.mainKeys"] = "", ["hw.camera.back"] = "emulated" }), nil)
	local cfg = android.config(sdk, "p")
	eq(cfg["hw.ramSize"], "4096")
	eq(cfg["hw.mainKeys"], nil, "empty value removes the key")
	eq(cfg["hw.camera.back"], "emulated")
	eq(cfg["hw.device.name"], "pixel_9")
	eq(android.update_config(sdk, "nope", { a = "b" }), "未找到虚拟设备 nope")
	eq(android.update_config(sdk, "a/b", { a = "b" }), "AVD 名称无效")
	eq(android.set_display_name(sdk, "p", "  工作机  "), nil)
	eq(android.config(sdk, "p")["avd.ini.displayname"], "工作机")
	eq(android.set_display_name(sdk, "p", "   "), "名称不能为空")
	eq(android.set_display_name(sdk, "p", "a\nb"), "名称不能包含换行或控制字符")
	eq(android.config(sdk, "p")["avd.ini.displayname"], "工作机")
end

do -- delete: avdmanager first, direct removal when it can't or doesn't
	local files = merge(full_files(), {
		[AVD_HOME .. "/gone.ini"] = `path={AVD_HOME}/gone.avd\n`,
		[AVD_HOME .. "/gone.avd/config.ini"] = PIXEL_9_CONFIG,
		[AVD_HOME .. "/gone.avd/userdata-qemu.img"] = "x",
		[AVD_HOME .. "/keep.ini"] = `path={AVD_HOME}/keep.avd\n`,
		[AVD_HOME .. "/keep.avd/config.ini"] = PIXEL_9_CONFIG,
	})
	local env: any
	local android: any
	env, android = setup(files, nil, function(argv: { string }): any
		if argv[2] == "delete" then
			env.files[`{AVD_HOME}/{argv[5]}.ini`] = nil
			env.tern.fs.remove(`{AVD_HOME}/{argv[5]}.avd`)
		end
		return ok("AVD deleted\n")
	end)
	env.dirs[SDK] = true
	local sdk = android.detect()
	local got: any = "pending"
	android.delete(sdk, "gone", function(err)
		got = err
	end)
	env.drain()
	eq(got, nil)
	eq(joined(env.calls[1].argv), `{AVDMANAGER} delete avd -n gone`)
	eq(env.files[AVD_HOME .. "/gone.ini"], nil)
	eq(env.files[AVD_HOME .. "/gone.avd/config.ini"], nil)
	eq(env.files[AVD_HOME .. "/keep.ini"] ~= nil, true)

	-- avdmanager says no: the files are removed directly.
	local env2, a2 = setup(files, nil, function(): any
		return bad("Error: boom", 1)
	end)
	env2.dirs[SDK] = true
	local got2: any = "pending"
	a2.delete(a2.detect(), "gone", function(err)
		got2 = err
	end)
	env2.drain()
	eq(got2, nil)
	eq(env2.files[AVD_HOME .. "/gone.ini"], nil)
	eq(env2.files[AVD_HOME .. "/gone.avd/userdata-qemu.img"], nil)
	eq(env2.files[AVD_HOME .. "/keep.avd/config.ini"] ~= nil, true)

	-- No avdmanager: no process either.
	local env3, a3 = setup(merge(files, { [SDKMANAGER] = "" }))
	env3.dirs[SDK] = true
	env3.files[AVDMANAGER] = nil
	local got3: any = "pending"
	a3.delete(a3.detect(), "gone", function(err)
		got3 = err
	end)
	eq(got3, nil)
	eq(#env3.calls, 0)
	eq(env3.files[AVD_HOME .. "/gone.ini"], nil)

	-- A running AVD stays; so do bad names.
	local env4, a4 = setup(merge(files, { [RUNNING .. "/pid_1.ini"] = "avd.name=gone\nport.serial=5554\n" }))
	env4.dirs[SDK] = true
	local got4: any
	a4.delete(a4.detect(), "gone", function(err)
		got4 = err
	end)
	eq(got4, "虚拟设备正在运行，请先关闭")
	eq(env4.files[AVD_HOME .. "/gone.ini"] ~= nil, true)
	a4.delete(a4.detect(), "../gone", function(err)
		got4 = err
	end)
	eq(got4, "AVD 名称无效")
	eq(#env4.calls, 0)
end

do -- wipe: user data, cache, snapshots and locks go; the configuration stays
	local dir = AVD_HOME .. "/w.avd"
	local files = merge(full_files(), {
		[AVD_HOME .. "/w.ini"] = `path={dir}\n`,
		[dir .. "/config.ini"] = PIXEL_9_CONFIG,
		[dir .. "/hardware-qemu.ini"] = "x",
		[dir .. "/sdcard.img"] = "x",
		[dir .. "/userdata-qemu.img"] = "x",
		[dir .. "/userdata-qemu.img.qcow2"] = "x",
		[dir .. "/cache.img"] = "x",
		[dir .. "/cache.img.qcow2"] = "x",
		[dir .. "/multiinstance.lock/pid"] = "123",
		[dir .. "/hardware-qemu.ini.lock"] = "x",
		[dir .. "/snapshots/default_boot/snapshot.pb"] = "x",
		[dir .. "/snapshots/default_boot/ram.bin"] = "x",
	})
	local env, android = setup(files)
	env.dirs[SDK] = true
	local sdk = android.detect()
	local got: any = "pending"
	android.wipe(sdk, "w", function(err)
		got = err
	end)
	eq(got, nil)
	local left: { string } = {}
	for k in env.files do
		if string.sub(k, 1, #dir) == dir then
			table.insert(left, string.sub(k, #dir + 2))
		end
	end
	table.sort(left)
	eq(table.concat(left, ","), "config.ini,hardware-qemu.ini,sdcard.img")
	eq(#env.calls, 0)

	local got2: any
	android.wipe(sdk, "missing", function(err)
		got2 = err
	end)
	eq(got2, "未找到虚拟设备 missing")
	android.wipe(sdk, "a b", function(err)
		got2 = err
	end)
	eq(got2, "AVD 名称无效")

	local env3, a3 = setup(merge(files, { [RUNNING .. "/pid_1.ini"] = "avd.name=w\nport.serial=5554\n" }))
	env3.dirs[SDK] = true
	a3.wipe(a3.detect(), "w", function(err)
		got2 = err
	end)
	eq(got2, "虚拟设备正在运行，请先关闭")
	eq(env3.files[dir .. "/cache.img"], "x")
end

do -- start: detached launch argv for every option combination, log truncated first
	local files = merge(full_files(), {
		[AVD_HOME .. "/fd_api26.ini"] = `path={AVD_HOME}/fd_api26.avd\n`,
		[AVD_HOME .. "/fd_api26.avd/config.ini"] = PIXEL_9_CONFIG,
		["/data/logs/fd_api26.log"] = "old output from the previous run\n",
	})
	local function launch(opts: any): (any, any, any)
		local env, android = setup(files)
		env.dirs[SDK] = true
		local got: any = "pending"
		android.start(android.detect(), "fd_api26", opts, function(err)
			got = err
		end)
		env.drain()
		return got, env, android
	end
	local function argv_of(opts: any): string
		local _, env = launch(opts)
		eq(#env.calls, 1)
		return joined(env.calls[1].argv)
	end
	local script = 'nohup "$@" >>/data/logs/fd_api26.log 2>&1 </dev/null &'
	local prefix = `/bin/sh -c {script} sh {EMULATOR} -avd fd_api26 -grpc-use-token`

	local got, env, android = launch(nil)
	eq(got, nil)
	eq(#env.calls, 1)
	eq(env.calls[1].argv[3], script)
	eq(joined(env.calls[1].argv), prefix .. " -qt-hide-window", "no window by default")
	eq(env.files["/data/logs/fd_api26.log"], "", "log truncated")
	eq(env.dirs["/data/logs"], true)
	eq(android.log_path("fd_api26"), "/data/logs/fd_api26.log")
	eq(env.calls[1].opts.env.JAVA_HOME, JBR)
	eq(env.calls[1].opts.env.ANDROID_AVD_HOME, AVD_HOME)

	eq(argv_of({}), prefix .. " -qt-hide-window")
	eq(argv_of({ window = true }), prefix, "window")
	eq(argv_of({ cold = true }), prefix .. " -qt-hide-window -no-snapshot-load")
	eq(argv_of({ wipe = true }), prefix .. " -qt-hide-window -wipe-data")
	eq(argv_of({ cold = true, wipe = true, window = true }), prefix .. " -no-snapshot-load -wipe-data")
end

do -- start: refusals and failures
	local files = merge(full_files(), {
		[AVD_HOME .. "/a.ini"] = `path={AVD_HOME}/a.avd\n`,
		[AVD_HOME .. "/a.avd/config.ini"] = PIXEL_9_CONFIG,
	})
	local function start(f: { [string]: string }, name: string, handler: Handler?): (any, any)
		local env, android = setup(f, nil, handler)
		env.dirs[SDK] = true
		local got: any = "pending"
		android.start(android.detect(), name, {}, function(err)
			got = err
		end)
		env.drain()
		return got, env
	end
	local got, env = start(files, "nope")
	eq(got, "未找到虚拟设备 nope")
	eq(#env.calls, 0)
	got, env = start(files, "a b")
	eq(got, "AVD 名称无效")
	got, env = start(merge(files, { [RUNNING .. "/pid_1.ini"] = "avd.name=a\nport.serial=5554\n" }), "a")
	eq(got, "该虚拟设备已在运行")
	eq(#env.calls, 0)
	local no_emulator = merge(files, {})
	no_emulator[EMULATOR] = nil
	got, env = start(no_emulator, "a")
	eq(got, "未找到 emulator，请先安装模拟器组件")
	eq(#env.calls, 0)
	got = start(files, "a", function(): any
		return bad("sh: nohup: command not found", 127)
	end)
	eq(got, "启动失败：sh: nohup: command not found")
end

do -- stop: adb emu kill, then the process
	local function stop(files: { [string]: string }, serial: string, pid: number?, handler: Handler?): (any, any)
		local env, android = setup(files, nil, handler)
		env.dirs[SDK] = true
		local got: any = "pending"
		android.stop(android.detect(), serial, pid, function(err)
			got = err
		end)
		env.drain()
		return got, env
	end
	local got, env = stop(full_files(), "emulator-5554", 72422)
	eq(got, nil)
	eq(#env.calls, 1)
	eq(joined(env.calls[1].argv), `{ADB} -s emulator-5554 emu kill`)

	got, env = stop(full_files(), "emulator-5554", 72422, function(argv: { string }): any
		if argv[1] == ADB then
			return bad("error: device offline", 1)
		end
		return ok()
	end)
	eq(got, nil, "adb failed, SIGTERM worked")
	eq(joined(env.calls[2].argv), "/bin/sh -c kill \"$1\" sh 72422")

	got = stop(full_files(), "emulator-5554", 72422, function(argv: { string }): any
		return if argv[1] == ADB then bad("error: device offline", 1) else bad("sh: kill: (72422) - No such process", 1)
	end)
	eq(got, "无法结束进程 72422：sh: kill: (72422) - No such process")

	got = stop(full_files(), "emulator-5554", nil, function(): any
		return bad("error: device offline", 1)
	end)
	eq(got, "error: device offline", "nothing more to try without a pid")

	got, env = stop(sdk_files(SDK), "emulator-5554; reboot", nil)
	eq(got, "设备序列号无效")
	eq(#env.calls, 0)

	local no_adb = sdk_files(SDK)
	no_adb[ADB] = nil
	got, env = stop(no_adb, "emulator-5554", nil)
	eq(got, "未找到 adb，请先安装 Platform-Tools")
end

do -- adb helpers: argv and replies
	local function run(files: { [string]: string }, handler: Handler?, fn: (sdk: any, android: any, cb: (...any) -> ()) -> ()): (any, any)
		local env, android = setup(files, nil, handler)
		env.dirs[SDK] = true
		local got: any = "pending"
		fn(android.detect(), android, function(r: any)
			got = r
		end)
		env.drain()
		return got, env
	end
	local files = full_files()

	local got, env = run(files, function(): any
		return ok("1\n")
	end, function(sdk, android, cb)
		android.boot_completed(sdk, "emulator-5554", cb)
	end)
	eq(got, true)
	eq(joined(env.calls[1].argv), `{ADB} -s emulator-5554 shell getprop sys.boot_completed`)
	got = run(files, function(): any
		return ok("\n")
	end, function(sdk, android, cb)
		android.boot_completed(sdk, "emulator-5554", cb)
	end)
	eq(got, false, "still booting")
	got = run(files, function(): any
		return bad("error: device offline", 1)
	end, function(sdk, android, cb)
		android.boot_completed(sdk, "emulator-5554", cb)
	end)
	eq(got, false)
	got = run(sdk_files(SDK), nil, function(sdk, android, cb)
		android.boot_completed(sdk, "bad serial", cb)
	end)
	eq(got, false)

	got, env = run(files, function(): any
		return ok("Performing Streamed Install\nSuccess\n")
	end, function(sdk, android, cb)
		android.install_apk(sdk, "emulator-5554", "/tmp/app.apk", cb)
	end)
	eq(got, nil)
	eq(joined(env.calls[1].argv), `{ADB} -s emulator-5554 install -r /tmp/app.apk`)
	got = run(files, function(): any
		return bad("", 1, "Performing Streamed Install\nadb: failed to install /tmp/app.apk: Failure [INSTALL_FAILED_OLDER_SDK: Dependent package requires a newer SDK]\n")
	end, function(sdk, android, cb)
		android.install_apk(sdk, "emulator-5554", "/tmp/app.apk", cb)
	end)
	eq(got, "安装失败：Performing Streamed Install\nadb: failed to install /tmp/app.apk: Failure [INSTALL_FAILED_OLDER_SDK: Dependent package requires a newer SDK]")

	got, env = run(files, nil, function(sdk, android, cb)
		android.screenshot(sdk, "emulator-5554", "/data/shots/a.png", cb)
	end)
	eq(got, nil)
	eq(env.dirs["/data/shots"], true)
	eq(joined(env.calls[1].argv), `/bin/sh -c out=$1; shift; exec "$@" >"$out" sh /data/shots/a.png {ADB} -s emulator-5554 exec-out screencap -p`)
	got = run(merge(files, { ["/data/shots/b.png"] = "half" }), function(): any
		return bad("error: closed", 1)
	end, function(sdk, android, cb)
		android.screenshot(sdk, "emulator-5554", "/data/shots/b.png", cb)
	end)
	eq(got, "截图失败：error: closed")
	got = run(sdk_files(SDK), nil, function(sdk, android, cb)
		sdk.adb = nil
		android.screenshot(sdk, "emulator-5554", "/x.png", cb)
	end)
	eq(got, "未找到 adb，请先安装 Platform-Tools")

	got, env = run(files, function(): any
		return ok("Starting: Intent { act=android.intent.action.VIEW dat=https://example.com/ }\n")
	end, function(sdk, android, cb)
		android.open_url(sdk, "emulator-5554", "example.com", cb)
	end)
	eq(got, nil)
	eq(joined(env.calls[1].argv), `{ADB} -s emulator-5554 shell am start -a android.intent.action.VIEW -d https://example.com`)
	got, env = run(files, nil, function(sdk, android, cb)
		android.open_url(sdk, "emulator-5554", "http://a.test/?x=1&y=2", cb)
	end)
	eq(env.calls[1].argv[#env.calls[1].argv], "'http://a.test/?x=1&y=2'", "quoted for the device's shell")
	got = run(files, function(): any
		return ok("Error: Activity not started, unable to resolve Intent { act=android.intent.action.VIEW dat=foo:bar }\n")
	end, function(sdk, android, cb)
		android.open_url(sdk, "emulator-5554", "foo:bar", cb)
	end)
	eq(got, "无法打开网址：Error: Activity not started, unable to resolve Intent { act=android.intent.action.VIEW dat=foo:bar }")
	got = run(files, nil, function(sdk, android, cb)
		android.open_url(sdk, "emulator-5554", "  ", cb)
	end)
	eq(got, "请输入网址")

	got, env = run(files, nil, function(sdk, android, cb)
		android.set_dark(sdk, "emulator-5554", true, cb)
	end)
	eq(got, nil)
	eq(joined(env.calls[1].argv), `{ADB} -s emulator-5554 shell cmd uimode night yes`)
	got, env = run(files, function(): any
		return bad("cmd: Can't find service: uimode", 20)
	end, function(sdk, android, cb)
		android.set_dark(sdk, "emulator-5554", false, cb)
	end)
	eq(joined(env.calls[1].argv), `{ADB} -s emulator-5554 shell cmd uimode night no`)
	eq(got, "切换深色模式失败：cmd: Can't find service: uimode")
end

-- Hooks that record progress, lines and the (single) done.
local function recorder(): (any, any)
	local rec: any = { progress = {}, lines = {}, dones = {} }
	local hooks = {
		progress = function(p: number?, msg: string?)
			table.insert(rec.progress, { p = p, msg = msg })
		end,
		line = function(text: string)
			table.insert(rec.lines, text)
		end,
		done = function(err: string?)
			table.insert(rec.dones, err or "ok")
		end,
	}
	return hooks, rec
end

do -- install_package: argv, progress from percentages, noise dropped, lines kept
	local env, android = setup(full_files())
	env.dirs[SDK] = true
	local hooks, rec = recorder()
	android.install_package(android.detect(), { "emulator", "system-images;android-35;google_apis_playstore;arm64-v8a" }, hooks)
	eq(#env.spawns, 1)
	local child = env.spawns[1]
	eq(joined(child.argv), `{SDKMANAGER} --sdk_root={SDK} --install emulator system-images;android-35;google_apis_playstore;arm64-v8a`)
	eq(child.opts.split, "chunks")
	eq(child.opts.env.JAVA_HOME, JBR)
	eq(child.opts.env.ANDROID_HOME, SDK)
	eq(rec.progress[1].p, nil)
	eq(rec.progress[1].msg, "正在安装 emulator、system-images;android-35;google_apis_playstore;arm64-v8a")

	-- The new sdkmanager draws a bar with carriage returns, in arbitrary chunks.
	child.err("WARNING: The SDK Manager CLI tool (sdkmanager) is deprecated. Android CLI will be used instead.\n")
	child.out("Tip: For the best experience using Android CLI with agents, run android init to install the skills.\n")
	child.out("[=====                                  ] 12% Downloading emulator-darwin_aarch64-14000000.zip\r")
	child.out("[=======================                ] 60% Downloading emulator-darwin_aarch64-14000000.zip\r[=========================== ] 100% Downloading emulator-darwin_aarch64-14000000.zip\r")
	child.out("Unzipping emulator...\n")
	eq(#rec.progress, 4)
	eq(rec.progress[2].p, 0.12)
	eq(rec.progress[2].msg, "12% Downloading emulator-darwin_aarch64-14000000.zip")
	eq(rec.progress[3].p, 0.6)
	eq(rec.progress[4].p, 1)
	eq(table.concat(rec.lines, "|"), "Unzipping emulator...", "plain lines reach `line`, the Android CLI chatter does not")
	eq(#child.written, 0, "no license question, no answer")
	child.finish(0)
	child.finish(0)
	eq(#rec.dones, 1)
	eq(rec.dones[1], "ok")
end

do -- install_package: license questions get "y", also across chunk boundaries and only once each
	local env, android = setup(full_files())
	env.dirs[SDK] = true
	local hooks, rec = recorder()
	android.install_package(android.detect(), { "platform-tools" }, hooks)
	local child = env.spawns[1]
	child.out("Warning: File /home/test/.android/repositories.cfg could not be loaded.\n")
	child.out("Review licenses that have not been accepted (y/N)? ")
	eq(#child.written, 1)
	eq(child.written[1], "y\n")
	child.out("\nAccept? (y")
	eq(#child.written, 1)
	child.out("/N): ")
	eq(#child.written, 2, "a prompt split across two chunks")
	child.out("All SDK package licenses accepted.\n")
	eq(#child.written, 2)
	child.out("Accept? [y/N]: ")
	eq(#child.written, 3)
	child.finish(0)
	eq(rec.dones[1], "ok")
end

do -- install_package: failures say why; cancel kills the child and reports once
	local env, android = setup(full_files())
	env.dirs[SDK] = true
	local sdk = android.detect()
	local hooks, rec = recorder()
	android.install_package(sdk, { "emulator" }, hooks)
	env.spawns[1].err("Warning: Failed to find package 'emulatorx'\n")
	env.spawns[1].err("Error: Failed to install the following SDK components:\n")
	env.spawns[1].err("    emulator Android Emulator\n")
	env.spawns[1].err("The package is not available for your host.\n")
	env.spawns[1].finish(1)
	eq(rec.dones[1], "安装失败：Error: Failed to install the following SDK components:\nemulator Android Emulator\nThe package is not available for your host.")
	local hooks2, rec2 = recorder()
	android.install_package(sdk, { "emulator" }, hooks2)
	env.spawns[2].finish(137)
	eq(rec2.dones[1], "安装失败（退出码 137）")

	local hooks3, rec3 = recorder()
	local cancel = android.install_package(sdk, { "emulator" }, hooks3)
	eq(env.spawns[3].killed, nil)
	cancel()
	eq(env.spawns[3].killed, "terminate")
	eq(#rec3.dones, 0, "done waits for the process to end")
	cancel()
	env.spawns[3].finish(143)
	env.spawns[3].finish(0)
	eq(#rec3.dones, 1)
	eq(rec3.dones[1], "已取消")

	-- Cancelling a finished install does nothing.
	local hooks4, rec4 = recorder()
	local cancel4 = android.install_package(sdk, { "emulator" }, hooks4)
	env.spawns[4].finish(0)
	cancel4()
	eq(env.spawns[4].killed, nil)
	eq(rec4.dones[1], "ok")
	eq(#rec4.dones, 1)
end

do -- install_package: refusals start nothing
	local env, android = setup(full_files())
	env.dirs[SDK] = true
	local sdk = android.detect()
	local function install(s: any, packages: { string }): any
		local hooks, rec = recorder()
		android.install_package(s, packages, hooks)
		eq(#rec.dones, 1)
		return rec.dones[1]
	end
	eq(install(sdk, {}), "没有要安装的组件")
	eq(install(sdk, { "-all" }), "组件名无效：-all")
	eq(install(sdk, { "emulator", "a b" }), "组件名无效：a b")
	eq(install(sdk, { "x;y\nz" }), "组件名无效：x;y\nz")
	eq(#env.spawns, 0)

	local no_tools = android.detect()
	no_tools.sdkmanager = nil
	eq(install(no_tools, { "emulator" }), "未安装 sdkmanager，请先安装命令行工具")

	-- Java sdkmanager, no Java.
	local env2, a2 = setup(sdk_files(SDK))
	env2.dirs[SDK] = true
	env2.files[SDKMANAGER] = 'JAVACMD="$JAVA_HOME/bin/java"'
	local hooks2, rec2 = recorder()
	a2.install_package(a2.detect(), { "emulator" }, hooks2)
	eq(rec2.dones[1], "未找到 Java 17+（sdkmanager 需要）")
	eq(#env2.spawns, 0)

	-- The process can't be started.
	local env3, a3 = setup(full_files())
	env3.dirs[SDK] = true
	env3.tern.process.spawn = function(): any
		error("spawn failed: No such file or directory")
	end
	local hooks3, rec3 = recorder()
	a3.install_package(a3.detect(), { "emulator" }, hooks3)
	eq(string.sub(rec3.dones[1], 1, #"无法启动 sdkmanager：") , "无法启动 sdkmanager：")
	eq(#rec3.dones, 1)
end

-- The real repository2-3.xml entry of `cmdline-tools;latest` (24.0), whitespace as served.
local MANIFEST = [=[<?xml version="1.0" ?>
<ns2:repository xmlns:ns2="http://schemas.android.com/repository/android/common/02">
  <remotePackage path="cmdline-tools;24.0">
    <revision><major>24</major><minor>0</minor></revision>
    <archives>
      <archive><complete><size>1</size><checksum type="sha1">0000000000000000000000000000000000000000</checksum><url>commandlinetools-mac-24_old.zip</url></complete><host-os>macosx</host-os></archive>
    </archives>
  </remotePackage>
  <remotePackage path="cmdline-tools;latest">
    <type-details xsi:type="generic:genericDetailsType"/>
    <revision>
      <major>24</major>
      <minor>0</minor>
    </revision>
    <display-name>Android SDK Command-line Tools (latest)</display-name>
    <uses-license ref="android-sdk-license"/>
    <channelRef ref="channel-0"/>
    <archives>
      <archive>
        <complete>
          <size>172115615</size>
          <checksum type="sha1">004febf4fc1c08a429c3a8bb9811ce5b48c69652</checksum>
          <url>commandlinetools-linux-17093898_latest.zip</url>
        </complete>
        <host-os>linux</host-os>
      </archive>
      <archive>
        <complete>
          <size>149016571</size>
          <checksum type="sha1">cb496b3939f2e07eb999cf766d5201641c485d2f</checksum>
          <url>commandlinetools-mac_x86_64-17093898_latest.zip</url>
        </complete>
        <host-os>macosx</host-os>
        <host-arch>x64</host-arch>
      </archive>
      <archive>
        <complete>
          <size>148818148</size>
          <checksum type="sha1">5b48dd166df0f8c1fd468a2420f1b763df069a9c</checksum>
          <url>commandlinetools-mac_arm64-17093898_latest.zip</url>
        </complete>
        <host-os>macosx</host-os>
        <host-arch>aarch64</host-arch>
      </archive>
      <archive>
        <complete>
          <size>148405829</size>
          <checksum type="sha1">967ec3b35648fec8bb5720e2745b04073767a1ce</checksum>
          <url>commandlinetools-win-17093898_latest.zip</url>
        </complete>
        <host-os>windows</host-os>
      </archive>
    </archives>
  </remotePackage>
</ns2:repository>
]=]
local MANIFEST_URL = "https://dl.google.com/android/repository/repository2-3.xml"
local ARM_ZIP = "https://dl.google.com/android/repository/commandlinetools-mac_arm64-17093898_latest.zip"
local ARM_SHA1 = "5b48dd166df0f8c1fd468a2420f1b763df069a9c"
local TMP = "/data/tmp"
local ZIP = TMP .. "/cmdline-tools.zip"
local UNPACKED = TMP .. "/cmdline-tools-unpacked"

-- A fake machine for install_cmdline_tools: `arm` answers the architecture query, the manifest is
-- served, and shasum / unzip / the final move are carried out on the in-memory files.
type CmdlineOpts = { arm: string?, sha1: string?, manifest: string?, os: string?, unzip_empty: boolean?, sha_status: number? }

local function cmdline_env(opts: CmdlineOpts?): (any, any)
	local o: CmdlineOpts = opts or {}
	local env: any
	local android: any
	env, android = setup({ ["/usr/bin/curl"] = "" }, nil, function(argv: { string }): any
		if argv[1] == "/usr/sbin/sysctl" then
			return ok((o.arm or "1") .. "\n")
		elseif argv[1] == "/usr/bin/uname" then
			return ok((o.arm or "x86_64") .. "\n")
		elseif argv[1] == "shasum" then
			if o.sha_status then
				return bad("sh: shasum: command not found", o.sha_status)
			end
			return ok(`{o.sha1 or ARM_SHA1}  {argv[4]}\n`)
		elseif argv[1] == "sha1sum" then
			return ok(`{o.sha1 or ARM_SHA1}  {argv[2]}\n`)
		elseif argv[1] == "unzip" then
			if not o.unzip_empty then
				env.files[`{argv[6]}/cmdline-tools/bin/sdkmanager`] = "#!/bin/sh\n"
				env.files[`{argv[6]}/cmdline-tools/bin/avdmanager`] = "#!/bin/sh\n"
				env.files[`{argv[6]}/cmdline-tools/source.properties`] = "Pkg.Revision=24.0\n"
			end
			return ok()
		elseif argv[1] == "/bin/sh" then
			-- The move: sh -c script sh <from> <to>.
			local from, to = argv[5], argv[6]
			for k, v in table.clone(env.files) :: { [string]: string } do
				if string.sub(k, 1, #from + 1) == from .. "/" then
					env.files[to .. string.sub(k, #from + 1)] = v
					env.files[k] = nil
				end
			end
			return ok()
		end
		return ok()
	end)
	env.fetch = function(_url: string, _opts: any): any
		return { status = 200, headers = {}, body = o.manifest or MANIFEST, timed_out = false }
	end
	if o.os then
		env.tern.runtime.os = o.os
	end
	return env, android
end

do -- install_cmdline_tools: manifest, curl download with progress, SHA-1, unzip, move into <root>/cmdline-tools/latest
	local env, android = cmdline_env()
	local sdk = android.detect()
	eq(sdk.root, nil)
	local hooks, rec = recorder()
	android.install_cmdline_tools(sdk, hooks)
	env.drain()
	eq(#env.fetches, 1)
	eq(env.fetches[1].url, MANIFEST_URL)
	eq(env.calls[1].argv[1], "/usr/sbin/sysctl")
	eq(#env.spawns, 1)
	local curl = env.spawns[1]
	eq(joined(curl.argv), `/usr/bin/curl -fL --progress-bar -o {ZIP} {ARM_ZIP}`, "Apple Silicon archive")
	eq(curl.opts.split, "chunks")
	eq(env.dirs[TMP], true)
	eq(env.dirs[SDK], true, "the default SDK folder is created")
	curl.err("##########                                            18.5%\r")
	curl.err("######################################################## 100.0%\n")
	curl.finish(0)
	env.drain()
	eq(joined(env.calls[2].argv), `shasum -a 1 {ZIP}`)
	eq(joined(env.calls[3].argv), `unzip -q -o {ZIP} -d {UNPACKED}`)
	eq(env.calls[4].argv[1], "/bin/sh")
	eq(env.calls[4].argv[5], UNPACKED .. "/cmdline-tools")
	eq(env.calls[4].argv[6], SDK .. "/cmdline-tools/latest")
	eq(table.concat(rec.dones, ","), "ok")
	eq(env.files[SDK .. "/cmdline-tools/latest/bin/sdkmanager"], "#!/bin/sh\n")
	eq(env.files[SDK .. "/cmdline-tools/latest/source.properties"], "Pkg.Revision=24.0\n")
	eq(env.files[UNPACKED .. "/cmdline-tools/bin/sdkmanager"], nil, "temporary files removed")

	-- Progress: starts unknown, follows curl's percentage inside the first 85%, ends at 1.
	eq(rec.progress[1].p, nil)
	local seen_download = false
	local last = -1
	for _, step in rec.progress do
		if step.p ~= nil then
			eq(step.p >= last, true, "progress never goes back")
			last = step.p
			if step.msg == "正在下载命令行工具 18%" then
				seen_download = true
				eq(math.abs(step.p - 0.185 * 0.85) < 1e-9, true)
			end
		end
	end
	eq(seen_download, true)
	eq(last, 1)

	-- The result is what detect() finds afterwards.
	local after = android.detect()
	eq(after.root, SDK)
	eq(after.sdkmanager, SDK .. "/cmdline-tools/latest/bin/sdkmanager")
	eq(after.versions["cmdline-tools"], "24.0")
end

do -- install_cmdline_tools: the archive follows the host (Intel Mac, Linux)
	local env, android = cmdline_env({ arm = "0", sha1 = "cb496b3939f2e07eb999cf766d5201641c485d2f" })
	local hooks, rec = recorder()
	android.install_cmdline_tools(android.detect(), hooks)
	env.drain()
	eq(env.spawns[1].argv[#env.spawns[1].argv], "https://dl.google.com/android/repository/commandlinetools-mac_x86_64-17093898_latest.zip")
	env.spawns[1].finish(0)
	env.drain()
	eq(rec.dones[1], "ok")

	local env2, a2 = cmdline_env({ os = "linux", arm = "aarch64", sha1 = "004febf4fc1c08a429c3a8bb9811ce5b48c69652" })
	local hooks2, rec2 = recorder()
	a2.install_cmdline_tools(a2.detect(), hooks2)
	env2.drain()
	eq(env2.calls[1].argv[1], "/usr/bin/uname")
	eq(env2.spawns[1].argv[#env2.spawns[1].argv], "https://dl.google.com/android/repository/commandlinetools-linux-17093898_latest.zip")
	env2.spawns[1].finish(0)
	env2.drain()
	eq(rec2.dones[1], "ok")
	eq(env2.files[HOME .. "/Android/Sdk/cmdline-tools/latest/bin/sdkmanager"], "#!/bin/sh\n", "Linux default SDK folder")
end

do -- install_cmdline_tools: installs into the SDK that exists, replacing the old tools folder
	local env, android = cmdline_env()
	for k, v in sdk_files("/opt/sdk") do
		env.files[k] = v
	end
	local sdk = android.detect("/opt/sdk")
	eq(sdk.root, "/opt/sdk")
	local hooks, rec = recorder()
	android.install_cmdline_tools(sdk, hooks)
	env.drain()
	env.spawns[1].finish(0)
	env.drain()
	eq(rec.dones[1], "ok")
	eq(env.calls[4].argv[6], "/opt/sdk/cmdline-tools/latest")
	eq(env.dirs[SDK], nil, "the default folder is not touched")
end

do -- install_cmdline_tools: every failure is a message and leaves nothing behind
	local function run(opts: any, fetch: ((string, any) -> any)?, after_spawn: ((child: any) -> ())?): (any, any)
		local env, android = cmdline_env(opts)
		if fetch then
			env.fetch = fetch
		end
		local hooks, rec = recorder()
		android.install_cmdline_tools(android.detect(), hooks)
		env.drain()
		if after_spawn and env.spawns[1] then
			after_spawn(env.spawns[1])
			env.drain()
		end
		eq(#rec.dones, 1, "done exactly once")
		return rec.dones[1], env
	end
	local got = run(nil, function(): any
		return { status = 0, headers = {}, body = "", error = "dns error: failed to lookup address", timed_out = false }
	end)
	eq(got, "无法获取下载清单：dns error: failed to lookup address")
	got = run(nil, function(): any
		return { status = 503, headers = {}, body = "", timed_out = false }
	end)
	eq(got, "无法获取下载清单（HTTP 503）")
	got = run({ manifest = "<repository/>" }, nil)
	eq(got, "下载清单里没有适合本机的命令行工具")

	got = run(nil, nil, function(child)
		child.err("curl: (22) The requested URL returned error: 404\n")
		child.finish(22)
	end)
	eq(got, "下载失败：curl: (22) The requested URL returned error: 404")
	got = run(nil, nil, function(child)
		child.finish(6)
	end)
	eq(got, "下载失败：curl 退出码 6")
	got = run({ sha1 = "ffffffffffffffffffffffffffffffffffffffff" }, nil, function(child)
		child.finish(0)
	end)
	eq(got, "下载文件校验失败，请重试")
	got = run({ unzip_empty = true }, nil, function(child)
		child.finish(0)
	end)
	eq(got, "压缩包里没有 cmdline-tools 目录")

	-- No shasum: coreutils' sha1sum verifies; neither: a clear message.
	got = run({ sha_status = 127 }, nil, function(child)
		child.finish(0)
	end)
	eq(got, "ok")

	local env2, a2 = cmdline_env({ sha_status = 127 })
	local base = env2.process
	env2.process = function(argv: { string }, o: any): any
		if argv[1] == "sha1sum" then
			return bad("sh: sha1sum: command not found", 127)
		end
		return base(argv, o)
	end
	local hooks2, rec2 = recorder()
	a2.install_cmdline_tools(a2.detect(), hooks2)
	env2.drain()
	env2.spawns[1].finish(0)
	env2.drain()
	eq(rec2.dones[1], "无法校验下载文件：缺少 shasum")
end

do -- install_cmdline_tools: cancel during the manifest request and during the download
	local env, android = cmdline_env()
	env.fetch = function(): any
		return false
	end
	local hooks, rec = recorder()
	local cancel = android.install_cmdline_tools(android.detect(), hooks)
	env.drain()
	eq(#env.deferred, 1)
	cancel()
	env.deferred[1].cb({ status = 200, headers = {}, body = MANIFEST, timed_out = false })
	env.drain()
	eq(#env.spawns, 0, "nothing downloaded after cancel")
	eq(table.concat(rec.dones, ","), "已取消")

	local env2, a2 = cmdline_env()
	local hooks2, rec2 = recorder()
	local cancel2 = a2.install_cmdline_tools(a2.detect(), hooks2)
	env2.drain()
	env2.spawns[1].err("###   9.0%\r")
	cancel2()
	eq(env2.spawns[1].killed, "terminate")
	eq(#rec2.dones, 0)
	env2.spawns[1].finish(143)
	env2.drain()
	eq(table.concat(rec2.dones, ","), "已取消")
	eq(#env2.calls, 1, "no checksum after a cancelled download")
end

do -- setup: the environment checklist
	local env, android = setup(full_files())
	env.dirs[SDK] = true
	local rows = android.setup(android.detect())
	local want = { "sdk", "studio", "java", "cmdline-tools", "platform-tools", "emulator" }
	eq(#rows, 6)
	for i, id in want do
		eq(rows[i].id, id)
		eq(rows[i].ok, true, id)
		eq(rows[i].action, nil, id)
	end
	eq(rows[1].label, "Android SDK")
	eq(rows[1].detail, "~/Library/Android/sdk（默认位置）")
	eq(rows[2].label, "Android Studio")
	eq(rows[2].detail, "2026.2.1")
	eq(rows[3].label, "Java")
	eq(rows[3].detail, `Java 25.0.3 · Android Studio 内置 JBR · {JAVA}`)
	eq(rows[4].label, "命令行工具 cmdline-tools")
	eq(rows[4].detail, "版本 24.0")
	eq(rows[5].detail, "版本 37.0.1")
	eq(rows[6].label, "模拟器 emulator")
	eq(rows[6].detail, "版本 37.1.11")

	-- Nothing installed: Studio is optional, everything else points at its fix.
	local _, a2 = setup()
	local empty = a2.setup(a2.detect())
	eq(empty[1].ok, false)
	eq(empty[1].detail, "未找到；安装命令行工具时会创建 ~/Library/Android/sdk")
	eq(empty[2].ok, true, "Android Studio is not required")
	eq(empty[2].detail, "未安装")
	eq(empty[3].ok, false)
	eq(empty[4].ok, false)
	eq(empty[4].action, "cmdline-tools")
	eq(empty[5].ok, false)
	eq(empty[5].action, "platform-tools")
	eq(empty[5].detail, "未安装；需要先安装命令行工具")
	eq(empty[6].action, "emulator")
	eq(empty[6].detail, "未安装；需要先安装命令行工具")

	-- Command-line tools present, the rest missing: packages install through sdkmanager.
	local files = {
		[SDKMANAGER] = "",
		[AVDMANAGER] = "",
		["/opt/homebrew/opt/openjdk@21/bin/java"] = "",
		["/opt/homebrew/opt/openjdk@21/release"] = 'JAVA_VERSION="21.0.5"\n',
	}
	local _, a3 = setup(files, { JAVA_HOME = "/opt/homebrew/opt/openjdk@21" })
	local partial = a3.setup(a3.detect(SDK))
	eq(partial[3].ok, true)
	eq(partial[3].detail, "Java 21.0.5 · JAVA_HOME · /opt/homebrew/opt/openjdk@21/bin/java")
	eq(partial[4].ok, true)
	eq(partial[4].detail, "已安装", "version unknown")
	eq(partial[5].detail, "未安装")
	eq(partial[5].action, "platform-tools")
	eq(partial[6].detail, "未安装")
end

print("test_android ok")
