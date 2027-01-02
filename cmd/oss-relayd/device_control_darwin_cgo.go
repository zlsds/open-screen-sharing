//go:build darwin && cgo

package main

/*
#cgo LDFLAGS: -framework CoreGraphics -framework IOKit -framework CoreFoundation -framework CoreAudio -framework AudioToolbox
#include <dlfcn.h>
#include <libproc.h>
#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <CoreGraphics/CoreGraphics.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <CoreFoundation/CoreFoundation.h>
#include <CoreAudio/CoreAudio.h>
#include <AudioToolbox/AudioToolbox.h>

typedef int (*ds_get_brightness_fn)(uint32_t display, float *brightness);
typedef int (*ds_set_brightness_fn)(uint32_t display, float brightness);

static ds_get_brightness_fn g_ds_get = NULL;
static ds_set_brightness_fn g_ds_set = NULL;
static int g_ds_loaded = 0;

static void oss_load_display_services(void) {
	if (g_ds_loaded) return;
	g_ds_loaded = 1;
	void *handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY);
	if (!handle) return;
	g_ds_get = (ds_get_brightness_fn)dlsym(handle, "DisplayServicesGetBrightness");
	g_ds_set = (ds_set_brightness_fn)dlsym(handle, "DisplayServicesSetBrightness");
}

static int oss_find_brightness_display(uint32_t *outDisplay, float *outBrightness) {
	oss_load_display_services();
	if (!g_ds_get) return -1;

	CGDirectDisplayID mainID = CGMainDisplayID();
	float val = 0.0f;
	if (mainID != 0 && g_ds_get(mainID, &val) == 0) {
		*outDisplay = mainID;
		if (outBrightness) *outBrightness = val;
		return 0;
	}

	CGDirectDisplayID displays[16];
	uint32_t count = 0;
	if (CGGetActiveDisplayList(16, displays, &count) == kCGErrorSuccess) {
		for (uint32_t i = 0; i < count; i++) {
			if (CGDisplayIsBuiltin(displays[i]) && g_ds_get(displays[i], &val) == 0) {
				*outDisplay = displays[i];
				if (outBrightness) *outBrightness = val;
				return 0;
			}
		}
		for (uint32_t i = 0; i < count; i++) {
			if (g_ds_get(displays[i], &val) == 0) {
				*outDisplay = displays[i];
				if (outBrightness) *outBrightness = val;
				return 0;
			}
		}
	}
	return -1;
}

static float oss_get_brightness(void) {
	uint32_t did = 0;
	float val = -1.0f;
	if (oss_find_brightness_display(&did, &val) != 0) {
		return -1.0f;
	}
	return val;
}

static int oss_set_brightness(float val) {
	uint32_t did = 0;
	if (oss_find_brightness_display(&did, NULL) != 0 || !g_ds_set) {
		return -1;
	}
	if (val < 0.0f) val = 0.0f;
	if (val > 1.0f) val = 1.0f;
	return g_ds_set(did, val);
}

static int oss_display_is_asleep(void) {
	CGDirectDisplayID mainID = CGMainDisplayID();
	if (mainID == 0) {
		return -1;
	}
	return CGDisplayIsAsleep(mainID) ? 1 : 0;
}

typedef struct {
	uint32_t display_id;
	int is_main;
	int is_builtin;
	int is_online;
	int is_asleep;
	uint32_t mirror_of;
	int bounds_x;
	int bounds_y;
	int bounds_w;
	int bounds_h;
	int pixel_w;
	int pixel_h;
	double refresh_hz;
} oss_display_entry_t;

static int oss_snapshot_displays(oss_display_entry_t *out, int max_count) {
	if (!out || max_count <= 0) {
		return -1;
	}
	if (max_count > 32) {
		max_count = 32;
	}
	CGDirectDisplayID ids[32];
	uint32_t count = 0;
	if (CGGetActiveDisplayList((uint32_t)max_count, ids, &count) != kCGErrorSuccess) {
		return -1;
	}
	if (count == 0) {
		// When all displays are asleep, CGGetActiveDisplayList returns 0; fall back
		// to CGGetOnlineDisplayList so sleeping physical displays remain observable.
		if (CGGetOnlineDisplayList((uint32_t)max_count, ids, &count) != kCGErrorSuccess) {
			return -1;
		}
	}
	CGDirectDisplayID mainID = CGMainDisplayID();
	for (uint32_t i = 0; i < count; i++) {
		CGDirectDisplayID did = ids[i];
		CGRect bounds = CGDisplayBounds(did);
		oss_display_entry_t *e = &out[i];
		e->display_id = (uint32_t)did;
		e->is_main = (did == mainID) ? 1 : 0;
		e->is_builtin = CGDisplayIsBuiltin(did) ? 1 : 0;
		e->is_online = CGDisplayIsOnline(did) ? 1 : 0;
		e->is_asleep = CGDisplayIsAsleep(did) ? 1 : 0;
		e->mirror_of = (uint32_t)CGDisplayMirrorsDisplay(did);
		e->bounds_x = (int)lround(bounds.origin.x);
		e->bounds_y = (int)lround(bounds.origin.y);
		e->bounds_w = (int)lround(bounds.size.width);
		e->bounds_h = (int)lround(bounds.size.height);
		e->pixel_w = 0;
		e->pixel_h = 0;
		e->refresh_hz = 0.0;
		CGDisplayModeRef mode = CGDisplayCopyDisplayMode(did);
		if (mode != NULL) {
			e->pixel_w = (int)CGDisplayModeGetPixelWidth(mode);
			e->pixel_h = (int)CGDisplayModeGetPixelHeight(mode);
			e->refresh_hz = CGDisplayModeGetRefreshRate(mode);
			CGDisplayModeRelease(mode);
		}
	}
	return (int)count;
}

static int oss_sleep_display(void) {
	io_registry_entry_t reg = IORegistryEntryFromPath(kIOMainPortDefault, "IOService:/IOResources/IODisplayWrangler");
	if (reg == IO_OBJECT_NULL) {
		return -1;
	}
	kern_return_t kr = IORegistryEntrySetCFProperty(reg, CFSTR("IORequestIdle"), kCFBooleanTrue);
	IOObjectRelease(reg);
	return (kr == KERN_SUCCESS) ? 0 : (int)kr;
}

static int oss_find_caffeinate_pids(int own_pid, int *out_pids, int max_pids) {
	if (!out_pids || max_pids <= 0) {
		return -1;
	}
	int est_bytes = proc_listallpids(NULL, 0);
	if (est_bytes <= 0) {
		return -1;
	}
	int cap = (est_bytes / (int)sizeof(pid_t)) + 64;
	pid_t *pids = (pid_t *)malloc((size_t)cap * sizeof(pid_t));
	if (!pids) {
		return -1;
	}
	int actual_bytes = proc_listallpids(pids, cap * (int)sizeof(pid_t));
	if (actual_bytes <= 0) {
		free(pids);
		return -1;
	}
	int total = actual_bytes / (int)sizeof(pid_t);
	int found = 0;
	char name[64];
	for (int i = 0; i < total && found < max_pids; i++) {
		pid_t pid = pids[i];
		if (pid <= 0 || pid == own_pid) {
			continue;
		}
		name[0] = '\0';
		if (proc_name((int)pid, name, sizeof(name)) > 0 && strcmp(name, "caffeinate") == 0) {
			out_pids[found++] = (int)pid;
		}
	}
	free(pids);
	return found;
}

static int oss_read_procargs2(int pid, void *buf, size_t *buflen) {
	if (!buf || !buflen || *buflen == 0) {
		return -1;
	}
	int mib[3] = { CTL_KERN, KERN_PROCARGS2, pid };
	if (sysctl(mib, 3, buf, buflen, NULL, 0) != 0) {
		return -1;
	}
	return 0;
}

static int oss_wake_display(void) {
	IOPMAssertionID id = 0;
	IOReturn ret = IOPMAssertionDeclareUserActivity(
		CFSTR("Open Screen Sharing Display Wake"),
		kIOPMUserActiveLocal,
		&id
	);
	return (ret == kIOReturnSuccess) ? 0 : (int)ret;
}

static int oss_create_caffeinate_assertions(uint32_t *outDisplayID, uint32_t *outSystemID) {
	IOPMAssertionID dispID = 0;
	IOPMAssertionID sysID = 0;
	IOReturn r1 = IOPMAssertionCreateWithName(
		kIOPMAssertionTypePreventUserIdleDisplaySleep,
		kIOPMAssertionLevelOn,
		CFSTR("Open Screen Sharing Caffeinate"),
		&dispID
	);
	if (r1 != kIOReturnSuccess) {
		return (int)r1;
	}
	IOReturn r2 = IOPMAssertionCreateWithName(
		kIOPMAssertionTypePreventUserIdleSystemSleep,
		kIOPMAssertionLevelOn,
		CFSTR("Open Screen Sharing Caffeinate"),
		&sysID
	);
	if (r2 != kIOReturnSuccess) {
		IOPMAssertionRelease(dispID);
		return (int)r2;
	}
	*outDisplayID = (uint32_t)dispID;
	*outSystemID = (uint32_t)sysID;
	return 0;
}

static void oss_release_caffeinate_assertions(uint32_t dispID, uint32_t sysID) {
	if (dispID != 0) {
		IOPMAssertionRelease((IOPMAssertionID)dispID);
	}
	if (sysID != 0) {
		IOPMAssertionRelease((IOPMAssertionID)sysID);
	}
}

static AudioDeviceID oss_default_output_device(void) {
	AudioDeviceID device = kAudioObjectUnknown;
	UInt32 size = sizeof(device);
	AudioObjectPropertyAddress addr = {
		kAudioHardwarePropertyDefaultOutputDevice,
		kAudioObjectPropertyScopeGlobal,
		kAudioObjectPropertyElementMain
	};
	if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &size, &device) != noErr) {
		return kAudioObjectUnknown;
	}
	return device;
}

static int oss_get_volume(float *outVol, int *outMuted) {
	AudioDeviceID device = oss_default_output_device();
	if (device == kAudioObjectUnknown) {
		return -1;
	}

	AudioObjectPropertyAddress volAddr = {
		kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
		kAudioDevicePropertyScopeOutput,
		kAudioObjectPropertyElementMain
	};
	if (!AudioObjectHasProperty(device, &volAddr)) {
		return -1;
	}
	Float32 vol = 0.0f;
	UInt32 volSize = sizeof(vol);
	if (AudioObjectGetPropertyData(device, &volAddr, 0, NULL, &volSize, &vol) != noErr) {
		return -1;
	}
	*outVol = vol;

	UInt32 muted = 0;
	UInt32 mutedSize = sizeof(muted);
	AudioObjectPropertyAddress muteAddr = {
		kAudioDevicePropertyMute,
		kAudioDevicePropertyScopeOutput,
		kAudioObjectPropertyElementMain
	};
	if (AudioObjectHasProperty(device, &muteAddr) &&
		AudioObjectGetPropertyData(device, &muteAddr, 0, NULL, &mutedSize, &muted) == noErr) {
		*outMuted = muted ? 1 : 0;
	} else {
		*outMuted = 0;
	}
	return 0;
}

static int oss_set_volume(float vol, int setVol, int muted, int setMuted) {
	AudioDeviceID device = oss_default_output_device();
	if (device == kAudioObjectUnknown) {
		return -1;
	}
	if (setVol) {
		AudioObjectPropertyAddress volAddr = {
			kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
			kAudioDevicePropertyScopeOutput,
			kAudioObjectPropertyElementMain
		};
		if (!AudioObjectHasProperty(device, &volAddr)) {
			return -1;
		}
		if (vol < 0.0f) vol = 0.0f;
		if (vol > 1.0f) vol = 1.0f;
		Float32 v = vol;
		if (AudioObjectSetPropertyData(device, &volAddr, 0, NULL, sizeof(v), &v) != noErr) {
			return -1;
		}
	}
	if (setMuted) {
		AudioObjectPropertyAddress muteAddr = {
			kAudioDevicePropertyMute,
			kAudioDevicePropertyScopeOutput,
			kAudioObjectPropertyElementMain
		};
		if (!AudioObjectHasProperty(device, &muteAddr)) {
			return -1;
		}
		UInt32 m = muted ? 1 : 0;
		if (AudioObjectSetPropertyData(device, &muteAddr, 0, NULL, sizeof(m), &m) != noErr) {
			return -1;
		}
	}
	return 0;
}
*/
import "C"

import (
	"context"
	"fmt"
	"math"
	"os"
	"time"
	"unsafe"

	"github.com/nekohasekai/open-screen-sharing/internal/rfb/media/relay"
)

type platformDeviceControl struct {
	caffeinateActive bool
	displayAssertID  uint32
	systemAssertID   uint32
}

func (dc *DeviceController) closeLocked() error {
	if dc.plat.caffeinateActive {
		C.oss_release_caffeinate_assertions(C.uint32_t(dc.plat.displayAssertID), C.uint32_t(dc.plat.systemAssertID))
		dc.plat.caffeinateActive = false
		dc.plat.displayAssertID = 0
		dc.plat.systemAssertID = 0
	}
	return nil
}

func findExternalCaffeinatePIDsPlatform(ctx context.Context, ownPID int) (allPIDs []int, standalonePIDs []int) {
	const maxCandidates = 64
	var pids [maxCandidates]C.int
	n := int(C.oss_find_caffeinate_pids(C.int(ownPID), &pids[0], C.int(maxCandidates)))
	if n < 0 {
		return findExternalCaffeinatePIDsShell(ctx, ownPID)
	}
	if n == 0 {
		return nil, nil
	}
	var argBuf [8192]byte
	for i := 0; i < n; i++ {
		pid := int(pids[i])
		bufLen := C.size_t(len(argBuf))
		if C.oss_read_procargs2(C.int(pid), unsafe.Pointer(&argBuf[0]), &bufLen) != 0 {
			// Permission denied or race reading another user's KERN_PROCARGS2:
			// fall back to /bin/ps so we never misclassify `-w` helper processes.
			return findExternalCaffeinatePIDsShell(ctx, ownPID)
		}
		args, ok := parseKernProcArgs2(argBuf[:int(bufLen)])
		if !ok {
			return findExternalCaffeinatePIDsShell(ctx, ownPID)
		}
		allPIDs = append(allPIDs, pid)
		if isStandaloneCaffeinateArgs(args[1:]) {
			standalonePIDs = append(standalonePIDs, pid)
		}
	}
	return allPIDs, standalonePIDs
}

func (dc *DeviceController) readStatus(ctx context.Context) (relay.DeviceControlStatus, error) {
	st := relay.DeviceControlStatus{
		BrightnessPct:   -1,
		VolumePct:       -1,
		CaffeinateState: "off",
		Transport:       "relay",
	}

	guiLoggedIn := hasConsoleGUIUserFn()

	// 1. Brightness: native DisplayServices.framework (only when GUI user logged in) -> fallback m1ddc.
	if guiLoggedIn {
		if b := float64(C.oss_get_brightness()); b >= 0 {
			pct := int(math.Round(b * 100))
			if pct < 0 {
				pct = 0
			} else if pct > 100 {
				pct = 100
			}
			st.BrightnessPct = pct
		}
	}
	if st.BrightnessPct < 0 {
		if pct, ok := getM1DDCBrightness(ctx); ok {
			st.BrightnessPct = pct
		}
	}

	// 2. Volume & Mute: native CoreAudio -> fallback osascript.
	var cVol C.float
	var cMuted C.int
	if C.oss_get_volume(&cVol, &cMuted) == 0 {
		pct := int(math.Round(float64(cVol) * 100))
		if pct < 0 {
			pct = 0
		} else if pct > 100 {
			pct = 100
		}
		st.VolumePct = pct
		st.Muted = cMuted != 0
	} else if vol, muted, ok := osascriptGetVolume(ctx); ok {
		st.VolumePct = vol
		st.Muted = muted
	}

	// 3. Display sleep state: native CoreGraphics (only when GUI user logged in) -> fallback ioreg.
	cgsSleep := -1
	if guiLoggedIn {
		cgsSleep = int(C.oss_display_is_asleep())
	}
	switch cgsSleep {
	case 1:
		st.DisplayAsleep = true
	case 0:
		st.DisplayAsleep = false
	default:
		st.DisplayAsleep = shellDetectDisplayAsleep(ctx)
	}

	// 4. Caffeinate state: lock briefly for OSS assertion flag, then in-process libproc detection.
	dc.mu.Lock()
	ossActive := dc.plat.caffeinateActive
	dc.mu.Unlock()
	if ossActive {
		st.CaffeinateState = "oss"
		st.CaffeinateDetail = "OSS Relay"
	} else if ext, detail := detectExternalCaffeinate(ctx, os.Getpid()); ext {
		st.CaffeinateState = "external"
		st.CaffeinateDetail = detail
	}

	return st, nil
}

func (dc *DeviceController) setBrightness(ctx context.Context, pct int) error {
	if hasConsoleGUIUserFn() && C.oss_set_brightness(C.float(float64(pct)/100.0)) == 0 {
		return nil
	}
	return setM1DDCBrightness(ctx, pct)
}

func (dc *DeviceController) setVolume(ctx context.Context, value *int, muted *bool) error {
	var cVol C.float
	var setVol C.int
	var cMuted C.int
	var setMuted C.int
	if value != nil {
		cVol = C.float(float64(*value) / 100.0)
		setVol = 1
	}
	if muted != nil {
		if *muted {
			cMuted = 1
		}
		setMuted = 1
	}
	if C.oss_set_volume(cVol, setVol, cMuted, setMuted) == 0 {
		return nil
	}
	return osascriptSetVolume(ctx, value, muted)
}

func (dc *DeviceController) setDisplay(ctx context.Context, on bool) error {
	if !on {
		if C.oss_sleep_display() == 0 {
			return nil
		}
		_, err := runCommandTimeout(ctx, 2*time.Second, "/usr/bin/pmset", "displaysleepnow")
		return err
	}
	if C.oss_wake_display() == 0 {
		return nil
	}
	_, err := runCommandTimeout(ctx, 3*time.Second, "/usr/bin/caffeinate", "-u", "-t", "2")
	return err
}

func (dc *DeviceController) setCaffeinate(ctx context.Context, enabled bool) error {
	dc.mu.Lock()
	if enabled {
		if dc.plat.caffeinateActive {
			dc.mu.Unlock()
			return nil
		}
		var dispID, sysID C.uint32_t
		if rc := C.oss_create_caffeinate_assertions(&dispID, &sysID); rc != 0 {
			dc.mu.Unlock()
			return fmt.Errorf("IOPMAssertionCreateWithName failed (code %d)", int(rc))
		}
		dc.plat.displayAssertID = uint32(dispID)
		dc.plat.systemAssertID = uint32(sysID)
		dc.plat.caffeinateActive = true
		dc.mu.Unlock()
		return nil
	}

	if dc.plat.caffeinateActive {
		C.oss_release_caffeinate_assertions(C.uint32_t(dc.plat.displayAssertID), C.uint32_t(dc.plat.systemAssertID))
		dc.plat.caffeinateActive = false
		dc.plat.displayAssertID = 0
		dc.plat.systemAssertID = 0
		dc.mu.Unlock()
		return nil
	}
	dc.mu.Unlock()

	// If no OSS assertion is active, stop standalone external CLI `caffeinate` processes cleanly
	// outside dc.mu so polling does not block other device control calls.
	stopStandaloneExternalCaffeinate(ctx, os.Getpid())
	return nil
}

func (dc *DeviceController) scheduleRestart() error {
	logger := dc.logger
	time.AfterFunc(150*time.Millisecond, func() {
		performMacRestart(logger)
	})
	return nil
}

func snapshotDisplayTopology() DisplayTopologySnapshot {
	if !hasConsoleGUIUserFn() {
		return DisplayTopologySnapshot{Supported: false}
	}
	const maxDisplays = 32
	var entries [maxDisplays]C.oss_display_entry_t
	n := int(C.oss_snapshot_displays(&entries[0], C.int(maxDisplays)))
	if n < 0 {
		return DisplayTopologySnapshot{Supported: false}
	}
	out := make([]DisplayTopologyEntry, 0, n)
	for i := 0; i < n; i++ {
		e := entries[i]
		out = append(out, DisplayTopologyEntry{
			ID:        uint32(e.display_id),
			Main:      e.is_main != 0,
			Builtin:   e.is_builtin != 0,
			Online:    e.is_online != 0,
			Asleep:    e.is_asleep != 0,
			MirrorOf:  uint32(e.mirror_of),
			BoundsX:   int(e.bounds_x),
			BoundsY:   int(e.bounds_y),
			BoundsW:   int(e.bounds_w),
			BoundsH:   int(e.bounds_h),
			PixelW:    int(e.pixel_w),
			PixelH:    int(e.pixel_h),
			RefreshHz: float64(e.refresh_hz),
		})
	}
	return DisplayTopologySnapshot{
		Supported: true,
		Displays:  out,
	}
}
