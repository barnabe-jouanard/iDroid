// SPDX-License-Identifier: GPL-3.0-or-later

// iOS guest cellular status daemon (/usr/libexec/idroid-telephonyd).
//
// Bridges Android's live cellular state over /dev/idroid-telephony (<home>/telephony.sock) to:
//   1. com.apple.commcenter.coretelephony.xpc (ct_xpc_service.m): CoreTelephony NSXPC
//      service and SystemStatus STTelephonyStatusDomainPublisher feeding SpringBoard's
//      Status Bar (signal bars, 5G/LTE indicator, carrier name).
//   2. com.apple.commcenter.xpc (ct_status_xpc.m): Raw XPC status handler answering
//      CTServerConnection registration, SIM, and cellular-data queries for Control Center.
//   3. CallKit com.apple.coretelephony CXProvider (ct_callkit.m): native Phone / InCallService
//      bridging via unmodified callservicesd.
#import <Foundation/Foundation.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "protocol.h"

static pthread_mutex_t gSendLock = PTHREAD_MUTEX_INITIALIZER;
static int gHostFd = -1;

static bool write_all(int fd, const uint8_t *buf, size_t len) {
  size_t off = 0;
  while (off < len) {
    ssize_t n = write(fd, buf + off, len - off);
    if (n < 0) {
      if (errno == EINTR) continue;
      return false;
    }
    if (n == 0) return false;
    off += (size_t)n;
  }
  return true;
}

static bool read_all(int fd, uint8_t *buf, size_t len) {
  size_t off = 0;
  while (off < len) {
    ssize_t n = read(fd, buf + off, len - off);
    if (n < 0) {
      if (errno == EINTR) continue;
      return false;
    }
    if (n == 0) return false;
    off += (size_t)n;
  }
  return true;
}

bool idroid_telephony_send_frame(uint16_t type, uint16_t flags, const void *payload, uint32_t length) {
  if (length > IDTL_MAX_PAYLOAD) return false;
  struct idtl_header hdr;
  hdr.magic = IDTL_MAGIC;
  hdr.type = type;
  hdr.flags = flags;
  hdr.length = length;

  pthread_mutex_lock(&gSendLock);
  int fd = gHostFd;
  bool ok = false;
  if (fd >= 0) {
    ok = write_all(fd, (const uint8_t *)&hdr, sizeof(hdr));
    if (ok && length > 0 && payload != NULL) {
      ok = write_all(fd, (const uint8_t *)payload, length);
    }
  }
  pthread_mutex_unlock(&gSendLock);
  return ok;
}

bool idroid_telephony_send_json(uint16_t type, const char *utf8_json) {
  const char *s = utf8_json ? utf8_json : "{}";
  size_t len = strlen(s);
  if (len > IDTL_MAX_PAYLOAD) return false;
  return idroid_telephony_send_frame(type, 0, s, (uint32_t)len);
}

static void dispatch_host_frame(uint16_t type, uint16_t flags, const uint8_t *payload, uint32_t length) {
  uint16_t domain = type & IDTL_DOMAIN_MASK;
  switch (domain) {
    case IDTL_DOMAIN_STATUS:
      idroid_ct_xpc_handle_frame(type, flags, payload, length);
      break;
    case IDTL_DOMAIN_CALL:
      idroid_callkit_handle_frame(type, flags, payload, length);
      break;
    default:
      NSLog(@"idroid-telephonyd: ignoring unknown frame type=0x%04x len=%u", type, length);
      break;
  }
}

static void *host_bridge_thread(void *arg) {
  (void)arg;
  for (;;) {
    @autoreleasepool {
      int fd = open(IDTL_DEVICE_PATH, O_RDWR | O_CLOEXEC);
      if (fd < 0) {
        if (errno == EACCES) {
          NSLog(@"idroid-telephonyd: %s not permitted on this device; exiting", IDTL_DEVICE_PATH);
          _exit(0);
        }
        static int logged_err = 0;
        if (errno != logged_err) {
          NSLog(@"idroid-telephonyd: waiting for %s (%s)", IDTL_DEVICE_PATH, strerror(errno));
          logged_err = errno;
        }
        sleep(1);
        continue;
      }

      NSLog(@"idroid-telephonyd: connected to %s (fd=%d)", IDTL_DEVICE_PATH, fd);
      pthread_mutex_lock(&gSendLock);
      gHostFd = fd;
      pthread_mutex_unlock(&gSendLock);

      // Announce capabilities and request full host snapshot on every (re)connect.
      idroid_telephony_send_json(
          IDTL_MSG_HELLO,
          "{\"version\":1,\"capabilities\":[\"status\",\"calls\"]}");
      idroid_telephony_send_json(IDTL_MSG_REQUEST_SNAPSHOT, "{}");

      for (;;) {
        struct idtl_header hdr;
        if (!read_all(fd, (uint8_t *)&hdr, sizeof(hdr))) break;
        if (hdr.magic != IDTL_MAGIC || hdr.length > IDTL_MAX_PAYLOAD) {
          NSLog(@"idroid-telephonyd: malformed frame magic=0x%08x len=%u", hdr.magic, hdr.length);
          break;
        }
        uint8_t *buf = NULL;
        if (hdr.length > 0) {
          buf = (uint8_t *)malloc(hdr.length + 1);
          if (!buf) break;
          if (!read_all(fd, buf, hdr.length)) {
            free(buf);
            break;
          }
          buf[hdr.length] = '\0';
        }
        @autoreleasepool {
          dispatch_host_frame(hdr.type, hdr.flags, buf, hdr.length);
        }
        free(buf);
      }

      NSLog(@"idroid-telephonyd: host link disconnected, reconnecting...");
      pthread_mutex_lock(&gSendLock);
      if (gHostFd == fd) gHostFd = -1;
      pthread_mutex_unlock(&gSendLock);
      close(fd);

      @autoreleasepool {
        idroid_callkit_on_disconnect();
      }
      sleep(1);
    }
  }
  return NULL;
}

int main(int argc, char **argv) {
  (void)argc;
  (void)argv;
  signal(SIGPIPE, SIG_IGN);

  @autoreleasepool {
    NSLog(@"idroid-telephonyd: starting CoreTelephony status / CallKit daemon");

    // 1. Start com.apple.commcenter.coretelephony.xpc NSXPC service (+ SystemStatus publisher).
    idroid_ct_xpc_init();

    // 2. Start com.apple.commcenter.xpc raw XPC status listener for Control Center.
    idroid_ct_status_xpc_init();

    // 3. Initialize native CallKit CXProvider module (com.apple.coretelephony).
    idroid_callkit_init(idroid_telephony_send_frame);

    // 4. Connect to Android's TelephonyLink over /dev/idroid-telephony.
    pthread_t tid;
    if (pthread_create(&tid, NULL, host_bridge_thread, NULL) != 0) {
      NSLog(@"idroid-telephonyd: failed to start host bridge thread");
      return 1;
    }
    pthread_detach(tid);

    dispatch_main();
  }
  return 0;
}
