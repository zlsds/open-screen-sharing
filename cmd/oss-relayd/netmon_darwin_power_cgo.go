//go:build darwin && cgo

package main

/*
#cgo LDFLAGS: -framework IOKit -framework CoreFoundation
#include <stdlib.h>
#include <stdint.h>
#include <unistd.h>
#include <dispatch/dispatch.h>
#include <IOKit/IOMessage.h>
#include <IOKit/pwr_mgt/IOPMLib.h>

typedef struct {
	io_connect_t root_port;
	IONotificationPortRef notify_port;
	io_object_t notifier;
	dispatch_queue_t queue;
	int notify_fd;
	int stopped;
} oss_power_mon_t;

static void oss_power_cb(void *refcon, io_service_t service, uint32_t message_type, void *message_arg) {
	(void)service;
	oss_power_mon_t *ctx = (oss_power_mon_t *)refcon;
	if (!ctx) return;
	switch (message_type) {
	case kIOMessageCanSystemSleep:
		IOAllowPowerChange(ctx->root_port, (intptr_t)message_arg);
		break;
	case kIOMessageSystemWillSleep:
		IOAllowPowerChange(ctx->root_port, (intptr_t)message_arg);
		break;
	case kIOMessageSystemHasPoweredOn:
		if (!ctx->stopped && ctx->notify_fd >= 0) {
			uint8_t b = 'W';
			ssize_t ignored = write(ctx->notify_fd, &b, 1);
			(void)ignored;
		}
		break;
	default:
		break;
	}
}

static void oss_power_mark_stopped(void *arg) {
	oss_power_mon_t *ctx = (oss_power_mon_t *)arg;
	if (ctx) {
		ctx->stopped = 1;
	}
}

static void oss_power_barrier(void *arg) {
	(void)arg;
}

static void *oss_power_monitor_start(int notify_fd) {
	oss_power_mon_t *ctx = (oss_power_mon_t *)calloc(1, sizeof(oss_power_mon_t));
	if (!ctx) return NULL;
	ctx->notify_fd = notify_fd;
	ctx->queue = dispatch_queue_create("com.oss.relay.powermon", DISPATCH_QUEUE_SERIAL);
	if (!ctx->queue) {
		free(ctx);
		return NULL;
	}
	ctx->root_port = IORegisterForSystemPower(ctx, &ctx->notify_port, oss_power_cb, &ctx->notifier);
	if (ctx->root_port == 0 || ctx->notify_port == NULL) {
		dispatch_release(ctx->queue);
		free(ctx);
		return NULL;
	}
	IONotificationPortSetDispatchQueue(ctx->notify_port, ctx->queue);
	return ctx;
}

static void oss_power_monitor_stop(void *handle) {
	if (!handle) return;
	oss_power_mon_t *ctx = (oss_power_mon_t *)handle;
	dispatch_sync_f(ctx->queue, ctx, oss_power_mark_stopped);
	IODeregisterForSystemPower(&ctx->notifier);
	IONotificationPortDestroy(ctx->notify_port);
	IOServiceClose(ctx->root_port);
	dispatch_sync_f(ctx->queue, NULL, oss_power_barrier);
	dispatch_release(ctx->queue);
	free(ctx);
}
*/
import "C"

import (
	"sync"
	"unsafe"
)

type cgoSystemPowerMonitor struct {
	once   sync.Once
	handle unsafe.Pointer
}

func startSystemPowerMonitor(notifyFD int) systemPowerMonitor {
	h := C.oss_power_monitor_start(C.int(notifyFD))
	if h == nil {
		return nil
	}
	return &cgoSystemPowerMonitor{handle: h}
}

func (m *cgoSystemPowerMonitor) Stop() {
	if m == nil {
		return
	}
	m.once.Do(func() {
		if m.handle != nil {
			C.oss_power_monitor_stop(m.handle)
			m.handle = nil
		}
	})
}
