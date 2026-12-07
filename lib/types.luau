--!strict
-- Shared shapes of the plugin's model: devices of both platforms, what creates them (Android
-- system images and hardware profiles, iOS runtimes and device types), the environment each
-- platform's tools were found in, and the hooks long-running operations report through.
-- Types only; requiring this module returns an empty table.

export type Platform = "android" | "ios"

-- off: shut down; booting: starting, not yet usable; on: booted and usable; stopping: shutting down.
export type DeviceState = "off" | "booting" | "on" | "stopping"

-- One virtual device: an Android Virtual Device (AVD) or an iOS simulator.
export type Device = {
	-- "android:<avd name>" or "ios:<udid>"; stable across restarts.
	id: string,
	platform: Platform,
	-- What people call it: the AVD's display name (avd.ini.displayname, else the name with "_" as
	-- spaces) or the simulator's name.
	name: string,
	state: DeviceState,
	-- "Android 15" / "iOS 27.2".
	os: string,
	-- Android API level (35); nil for iOS.
	api: number?,
	-- The hardware it imitates: "Pixel 8", "iPhone 18 Pro".
	model: string,
	-- phone | tablet | tv | wear | auto | desktop | watch | vision
	family: string,
	-- Android only: CPU ABI ("arm64-v8a") and image flavour ("Google Play", "Google APIs", "AOSP").
	abi: string?,
	tag: string?,
	-- Screen in device pixels and density (dpi), when known.
	screen: { w: number, h: number, dpi: number? }?,
	-- Bytes on disk, when known.
	size: number?,
	-- The AVD folder or the simulator's data folder.
	path: string?,
	-- Android, running: adb serial ("emulator-5554"), process id, and the emulator's gRPC endpoint
	-- (port and token from its discovery file; token nil when it doesn't use token auth).
	serial: string?,
	pid: number?,
	grpc: { port: number, token: string? }?,
	-- iOS: the simulator's UDID and runtime identifier.
	udid: string?,
	runtime: string?,
	-- False when the device can't start here: its system image or runtime is missing.
	available: boolean,
	-- Why it isn't available, or another problem worth showing (config unreadable, ...).
	error: string?,
	-- Unix seconds of the last boot, when known (sorting and "used 3 days ago").
	last_used: number?,
}

-- An Android system image, installed or downloadable.
export type Image = {
	-- sdkmanager package path: "system-images;android-35;google_apis_playstore;arm64-v8a".
	id: string,
	-- API level as a number (35; 36.1 → 36) and as the path writes it ("35", "36.1", "Baklava").
	api: number,
	api_str: string,
	-- "android-35" etc. part after "system-images;" up to the tag.
	-- tag: google_apis_playstore | google_apis | default | android-tv | google-tv | android-wear | android-automotive | ...
	tag: string,
	-- "Google Play", "Google APIs", "AOSP", "Android TV", "Wear OS", ...
	tag_display: string,
	abi: string,
	-- "Android 15"; previews keep their codename ("Android Baklava").
	version: string,
	installed: boolean,
	-- Where it is installed (system-images/android-35/google_apis_playstore/arm64-v8a).
	path: string?,
	-- Download size in bytes, when the listing says.
	size: number?,
	revision: string?,
	-- Recommended choice for a new phone: newest stable API, Google Play (else Google APIs), host ABI.
	recommended: boolean?,
	-- Family of devices it targets: phone (also tablets/foldables), tv, wear, auto, desktop.
	family: string,
}

-- An Android hardware profile (avdmanager's device definitions).
export type Profile = {
	-- avdmanager id: "pixel_8", "medium_phone", "pixel_tablet".
	id: string,
	-- "Pixel 8".
	name: string,
	-- "Google", "Generic", ...
	oem: string,
	-- phone | tablet | foldable | tv | wear | auto | desktop
	family: string,
	-- Screen size in pixels and density, and the diagonal in inches, when known.
	screen: { w: number, h: number, dpi: number?, inches: number? }?,
	-- Has Google Play support (Play Store images allowed).
	play: boolean?,
	-- Shown first in the picker.
	featured: boolean?,
}

-- What a new AVD is made of.
export type AvdSpec = {
	-- AVD name: [A-Za-z0-9._-]+, unique.
	name: string,
	-- Display name ("Pixel 8 API 35"); nil derives it from the name.
	display: string?,
	-- System image package id.
	image: string,
	-- Hardware profile id.
	device: string,
	-- RAM in MB and internal storage in GB; nil keeps the profile's defaults.
	ram_mb: number?,
	storage_gb: number?,
}

-- Where the Android tools are and what they are.
export type Sdk = {
	-- SDK folder; nil when none was found.
	root: string?,
	-- Where `root` came from: "ANDROID_HOME", "ANDROID_SDK_ROOT", "Android Studio", "默认位置", "设置".
	root_source: string?,
	-- Android Studio's app bundle, version ("2026.2") and bundled JDK home, when installed.
	studio: { app: string, version: string, jbr: string? }?,
	-- A Java 17+ `java` binary for the command-line tools (Studio's JBR, $JAVA_HOME, /usr/libexec/java_home), nil when none.
	java: string?,
	-- Folder holding <name>.ini and <name>.avd/ ($ANDROID_AVD_HOME, else ~/.android/avd).
	avd_home: string,
	-- Executables, nil when missing.
	emulator: string?,
	adb: string?,
	sdkmanager: string?,
	avdmanager: string?,
	-- Installed package revisions, when known: emulator, platform-tools, cmdline-tools.
	versions: { [string]: string },
	-- The host's preferred system-image ABI: "arm64-v8a" on arm64, else "x86_64".
	abi: string,
}

-- An iOS (or other Apple platform) simulator runtime.
export type Runtime = {
	-- "com.apple.CoreSimulator.SimRuntime.iOS-27-2".
	id: string,
	-- "iOS 27.2".
	name: string,
	-- "iOS" | "watchOS" | "tvOS" | "visionOS" | "xrOS"
	platform: string,
	-- "27.2" and build "24B8117".
	version: string,
	build: string?,
	available: boolean,
	error: string?,
	-- Bytes on disk, when known.
	size: number?,
	-- Device type ids this runtime supports.
	types: { string },
}

-- An iOS device type (simctl list devicetypes).
export type DeviceType = {
	-- "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro".
	id: string,
	-- "iPhone 18 Pro".
	name: string,
	-- iphone | ipad | watch | tv | vision
	family: string,
	model: string?,
}

-- Xcode / simulator tooling on this Mac.
export type Xcode = {
	-- Developer dir (`xcode-select -p`), nil when none.
	developer: string?,
	-- "Xcode 27.2" / build "27B52".
	version: string?,
	build: string?,
	-- Whether `xcrun simctl` answers.
	simctl: boolean,
	-- The app that shows simulators: DeviceHub.app (Xcode 27+) or Simulator.app.
	viewer: string?,
	-- AXe CLI (live screen and input for the iOS screen bridge), path and version.
	axe: string?,
	axe_version: string?,
	-- Homebrew, for installing AXe.
	brew: string?,
}

-- Callbacks of a long-running operation (download, install, boot). `progress` is 0..1 or nil
-- when unknown; `line` gets each output line worth showing; `done` runs once.
export type Hooks = {
	progress: ((p: number?, msg: string?) -> ())?,
	line: ((text: string) -> ())?,
	done: (err: string?) -> (),
}

-- Cancels a running operation (kills its process); no effect once done.
export type Cancel = () -> ()

return {}
