// SPDX-License-Identifier: GPL-3.0-or-later

// Lightweight DYLD_INSERT_LIBRARIES adapter injected solely into callservicesd
// (kernel/proc.cpp), following the same clean-room pattern as guest/maps/MapSnapshot.m
// and guest/panel/Motion.m.
//
// Two focused responsibilities:
// 1. Report cellular calling capability to CSDCallCapabilities / CSDCTCallCapabilities
//    based on Android's live SIM voice readiness (since the DeviceTree baseband node is
//    intentionally absent on iDroid).
// 2. Mirror Android Telecom's live CallEndpoints (earpiece, speaker, Bluetooth, wired)
//    into CSDRouteController so unmodified InCallService.app's Audio picker displays real
//    hardware routes and forwards route selection / mute toggles back through
//    idroid-telephonyd (dev.idroid.telephony.audio).
#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <string.h>
#include <xpc/xpc.h>

#import "ct_callkit.h"

extern xpc_connection_t idtl_xpc_mach_connect(const char *name, dispatch_queue_t q, uint64_t flags)
    __asm__("_xpc_connection_create_mach_service");

typedef const char *(*BlockSignatureFn)(void *);

static const char *blockSignatureString(id block) {
  if (!block) return NULL;
  static BlockSignatureFn fn = NULL;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    fn = (BlockSignatureFn)dlsym(RTLD_DEFAULT, "_Block_signature");
  });
  return fn ? fn((__bridge void *)block) : NULL;
}

static NSUInteger blockArgCount(id block) {
  const char *sigStr = blockSignatureString(block);
  if (!sigStr || !*sigStr) return NSNotFound;
  @try {
    NSMethodSignature *sig = [NSMethodSignature signatureWithObjCTypes:sigStr];
    return sig ? sig.numberOfArguments : NSNotFound;
  } @catch (NSException *ignored) {
    return NSNotFound;
  }
}

static void invokeRouteHandlerSafely(const char *label, id handler, id controller, id payload) {
  if (!handler) return;
  NSUInteger argc = blockArgCount(handler);
  @try {
    if (argc == 1) {
      void (^blk)(void) = handler;
      blk();
    } else if (argc == 2) {
      void (^blk)(id) = handler;
      blk(payload);
    } else if (argc == 3) {
      void (^blk)(id, id) = handler;
      blk(controller, payload);
    } else {
      const char *sigStr = blockSignatureString(handler);
      NSLog(@"idroid-callservices-shim: skipping %s with unexpected signature '%s' (argc=%lu)",
            label, sigStr ? sigStr : "null", (unsigned long)argc);
    }
  } @catch (NSException *ex) {
    NSLog(@"idroid-callservices-shim: caught exception in %s (argc=%lu): %@",
          label, (unsigned long)argc, ex);
  }
}

static dispatch_queue_t gShimQueue;
static xpc_connection_t gShimConn;
static BOOL gVoiceReady = YES;  // updated live from idroid-telephonyd
static NSArray<NSDictionary *> *gEndpoints = nil;
static NSString *gActiveEndpointId = nil;
static NSHashTable *gRouteControllers = nil;
static NSHashTable *gCallCapabilities = nil;

// Original IMPs saved before replacement.
static id (*gOrigRoutesByUID)(id, SEL) = NULL;
static id (*gOrigFetchRoutesSync)(id, SEL) = NULL;
static void (*gOrigPickRoute)(id, SEL, NSString *, BOOL, NSInteger) = NULL;
static void (*gOrigSetRoutesDidChange)(id, SEL, id) = NULL;
static BOOL (*gOrigSetUplinkMutedBool)(id, SEL, BOOL) = NULL;
static void (*gOrigSetUplinkMutedVoid)(id, SEL, BOOL) = NULL;

static void connectToDaemon(void);

static void sendXpcCommand(xpc_object_t msg) {
  dispatch_async(gShimQueue, ^{
    if (!gShimConn) connectToDaemon();
    if (gShimConn) xpc_connection_send_message(gShimConn, msg);
  });
}

static id buildRouteObject(NSDictionary *ep, NSString *activeId) {
  NSString *uid = [ep[@"id"] isKindOfClass:[NSString class]] ? ep[@"id"] : nil;
  NSString *name = [ep[@"name"] isKindOfClass:[NSString class]] ? ep[@"name"] : nil;
  NSString *type = [ep[@"type"] isKindOfClass:[NSString class]] ? ep[@"type"] : @"earpiece";
  if (uid.length == 0) return nil;
  if (name.length == 0) {
    if ([type isEqualToString:@"speaker"]) name = @"Speaker";
    else if ([type isEqualToString:@"bluetooth"]) name = @"Bluetooth";
    else if ([type isEqualToString:@"wired"]) name = @"Headphones";
    else name = @"iPhone";
  }

  Class routeCls = objc_lookUpClass("TUMutableRoute");
  if (!routeCls) routeCls = objc_lookUpClass("TURoute");
  if (!routeCls) return nil;

  SEL initSel = sel_registerName("initWithUniqueIdentifier:name:");
  if (![routeCls instancesRespondToSelector:initSel]) return nil;
  id route = ((id (*)(id, SEL, NSString *, NSString *))objc_msgSend)([routeCls alloc], initSel, uid, name);
  if (!route) return nil;

  BOOL picked = activeId.length > 0 && [uid isEqualToString:activeId];
  BOOL isSpeaker = [type isEqualToString:@"speaker"];
  BOOL isReceiver = [type isEqualToString:@"earpiece"];
  BOOL isBluetooth = [type isEqualToString:@"bluetooth"];
  BOOL isWired = [type isEqualToString:@"wired"];

  @try {
    if ([route respondsToSelector:sel_registerName("setCurrentlyPicked:")])
      ((void (*)(id, SEL, BOOL))objc_msgSend)(route, sel_registerName("setCurrentlyPicked:"), picked);
    if ([route respondsToSelector:sel_registerName("setSpeaker:")])
      ((void (*)(id, SEL, BOOL))objc_msgSend)(route, sel_registerName("setSpeaker:"), isSpeaker);
    if ([route respondsToSelector:sel_registerName("setReceiver:")])
      ((void (*)(id, SEL, BOOL))objc_msgSend)(route, sel_registerName("setReceiver:"), isReceiver);
    if ([route respondsToSelector:sel_registerName("setDefaultRoute:")])
      ((void (*)(id, SEL, BOOL))objc_msgSend)(route, sel_registerName("setDefaultRoute:"), isReceiver);
    if ([route respondsToSelector:sel_registerName("setBluetooth:")])
      ((void (*)(id, SEL, BOOL))objc_msgSend)(route, sel_registerName("setBluetooth:"), isBluetooth);
    if ([route respondsToSelector:sel_registerName("setWirelessHeadset:")])
      ((void (*)(id, SEL, BOOL))objc_msgSend)(route, sel_registerName("setWirelessHeadset:"), isBluetooth);
    if ([route respondsToSelector:sel_registerName("setWiredHeadset:")])
      ((void (*)(id, SEL, BOOL))objc_msgSend)(route, sel_registerName("setWiredHeadset:"), isWired);
    if ([route respondsToSelector:sel_registerName("setWiredHeadphones:")])
      ((void (*)(id, SEL, BOOL))objc_msgSend)(route, sel_registerName("setWiredHeadphones:"), isWired);
    if ([route respondsToSelector:sel_registerName("setSupportsRelay:")])
      ((void (*)(id, SEL, BOOL))objc_msgSend)(route, sel_registerName("setSupportsRelay:"), NO);
  } @catch (NSException *ignored) {
  }
  return route;
}

static NSDictionary<NSString *, id> *synthesizedRoutesDictionary(NSString **outActiveId) {
  __block NSArray<NSDictionary *> *eps = nil;
  __block NSString *activeId = nil;
  dispatch_sync(gShimQueue, ^{
    eps = [gEndpoints copy];
    activeId = [gActiveEndpointId copy];
  });
  if (outActiveId) *outActiveId = activeId;
  if (eps.count == 0) return nil;
  NSMutableDictionary<NSString *, id> *dict = [NSMutableDictionary dictionaryWithCapacity:eps.count];
  for (NSDictionary *ep in eps) {
    id route = buildRouteObject(ep, activeId);
    NSString *uid = ep[@"id"];
    if (route && [uid isKindOfClass:[NSString class]]) {
      dict[uid] = route;
    }
  }
  return dict.count > 0 ? dict : nil;
}

static dispatch_queue_t targetQueueForObject(id obj) {
  SEL qSel = sel_registerName("queue");
  if (obj && [obj respondsToSelector:qSel]) {
    id q = ((id (*)(id, SEL))objc_msgSend)(obj, qSel);
    if (q) return (dispatch_queue_t)q;
  }
  return dispatch_get_main_queue();
}

static void notifyRouteControllers(void) {
  NSString *activeId = nil;
  NSDictionary<NSString *, id> *routes = synthesizedRoutesDictionary(&activeId);
  if (!routes) return;
  id picked = activeId.length > 0 ? routes[activeId] : nil;

  NSArray *controllers = nil;
  @synchronized(gRouteControllers) {
    controllers = gRouteControllers.allObjects;
  }
  for (id rc in controllers) {
    dispatch_queue_t q = targetQueueForObject(rc);
    dispatch_async(q, ^{
      SEL routesHandlerSel = sel_registerName("routesDidChangeHandler");
      if ([rc respondsToSelector:routesHandlerSel]) {
        id handler = ((id (*)(id, SEL))objc_msgSend)(rc, routesHandlerSel);
        invokeRouteHandlerSafely("routesDidChangeHandler", handler, rc, routes);
      }
      SEL pickedHandlerSel = sel_registerName("pickedRouteDidChangeHandler");
      if (picked && [rc respondsToSelector:pickedHandlerSel]) {
        id handler = ((id (*)(id, SEL))objc_msgSend)(rc, pickedHandlerSel);
        invokeRouteHandlerSafely("pickedRouteDidChangeHandler", handler, rc, picked);
      }
    });
  }
}

static void notifyCapabilitiesChanged(void) {
  NSArray *caps = nil;
  @synchronized(gCallCapabilities) {
    caps = gCallCapabilities.allObjects;
  }
  SEL updateSel = sel_registerName("updateState");
  for (id cap in caps) {
    if (![cap respondsToSelector:updateSel]) continue;
    dispatch_queue_t q = targetQueueForObject(cap);
    dispatch_async(q, ^{
      ((void (*)(id, SEL))objc_msgSend)(cap, updateSel);
    });
  }
}

static void applyDaemonEvent(xpc_object_t msg) {
  if (!msg || xpc_get_type(msg) != XPC_TYPE_DICTIONARY) return;
  BOOL ready = xpc_dictionary_get_bool(msg, "voiceReady");
  BOOL readyChanged = (ready != gVoiceReady);
  gVoiceReady = ready;

  const char *epJson = xpc_dictionary_get_string(msg, "audioEndpoints");
  BOOL routesUpdated = NO;
  if (epJson && *epJson) {
    NSData *data = [NSData dataWithBytes:epJson length:strlen(epJson)];
    id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if ([parsed isKindOfClass:[NSDictionary class]]) {
      NSDictionary *d = (NSDictionary *)parsed;
      NSArray *eps = [d[@"endpoints"] isKindOfClass:[NSArray class]] ? d[@"endpoints"] : nil;
      NSString *active = [d[@"activeId"] isKindOfClass:[NSString class]] ? d[@"activeId"] : nil;
      if (eps) {
        gEndpoints = [eps copy];
        gActiveEndpointId = [active copy];
        routesUpdated = YES;
      }
    }
  }

  if (readyChanged) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
      notifyCapabilitiesChanged();
    });
  }
  if (routesUpdated) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
      notifyRouteControllers();
    });
  }
}

static void sendQueryStateOn(xpc_connection_t conn) {
  if (!conn) return;
  xpc_object_t q = xpc_dictionary_create(NULL, NULL, 0);
  xpc_dictionary_set_string(q, "cmd", "query_state");
  xpc_connection_send_message_with_reply(conn, q, gShimQueue, ^(xpc_object_t reply) {
    if (xpc_get_type(reply) == XPC_TYPE_DICTIONARY) {
      applyDaemonEvent(reply);
    }
  });
}

static void connectToDaemon(void) {
  if (gShimConn) {
    xpc_connection_cancel(gShimConn);
    gShimConn = NULL;
  }
  xpc_connection_t conn = idtl_xpc_mach_connect(IDTL_AUDIO_ROUTE_SERVICE, gShimQueue, 0);
  if (!conn) return;
  gShimConn = conn;
  xpc_connection_set_event_handler(conn, ^(xpc_object_t event) {
    xpc_type_t t = xpc_get_type(event);
    if (t == XPC_TYPE_DICTIONARY) {
      applyDaemonEvent(event);
    } else if (t == XPC_TYPE_ERROR) {
      if (event == XPC_ERROR_CONNECTION_INVALID) {
        if (gShimConn == conn) gShimConn = NULL;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), gShimQueue, ^{
          if (!gShimConn) connectToDaemon();
        });
      } else if (event == XPC_ERROR_CONNECTION_INTERRUPTED) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), gShimQueue, ^{
          if (gShimConn == conn) sendQueryStateOn(conn);
        });
      }
    }
  });
  xpc_connection_resume(conn);
  sendQueryStateOn(conn);
}

#pragma mark - Swizzled methods

static BOOL shimSupportsTelephony(id self, SEL cmd) {
  (void)cmd;
  @synchronized(gCallCapabilities) {
    [gCallCapabilities addObject:self];
  }
  return gVoiceReady;
}

static BOOL shimAlwaysYes(id self, SEL cmd) {
  (void)self;
  (void)cmd;
  return YES;
}

static id shimRoutesByUniqueIdentifier(id self, SEL cmd) {
  @synchronized(gRouteControllers) {
    [gRouteControllers addObject:self];
  }
  NSDictionary *synth = synthesizedRoutesDictionary(NULL);
  if (synth) return synth;
  return gOrigRoutesByUID ? gOrigRoutesByUID(self, cmd) : @{};
}

static id shimFetchRoutesSynchronously(id self, SEL cmd) {
  @synchronized(gRouteControllers) {
    [gRouteControllers addObject:self];
  }
  NSDictionary *synth = synthesizedRoutesDictionary(NULL);
  if (synth) return synth;
  return gOrigFetchRoutesSync ? gOrigFetchRoutesSync(self, cmd) : @{};
}

static void shimSetRoutesDidChangeHandler(id self, SEL cmd, id handler) {
  @synchronized(gRouteControllers) {
    [gRouteControllers addObject:self];
  }
  if (gOrigSetRoutesDidChange) gOrigSetRoutesDidChange(self, cmd, handler);
}

static void shimPickRoute(id self, SEL cmd, NSString *uid, BOOL waitUntilAvail, NSInteger provenance) {
  @synchronized(gRouteControllers) {
    [gRouteControllers addObject:self];
  }
  if (uid.length > 0) {
    __block NSString *matchedType = nil;
    dispatch_sync(gShimQueue, ^{
      for (NSDictionary *ep in gEndpoints) {
        if ([ep[@"id"] isEqualToString:uid]) {
          matchedType = ep[@"type"];
          gActiveEndpointId = [uid copy];
          break;
        }
      }
    });
    if (!matchedType) {
      NSString *lower = uid.lowercaseString;
      if ([lower containsString:@"speaker"]) matchedType = @"speaker";
      else if ([lower containsString:@"receiver"] || [lower containsString:@"earpiece"]) matchedType = @"earpiece";
      else if ([lower containsString:@"bluetooth"] || [lower containsString:@"bt"]) matchedType = @"bluetooth";
      else if ([lower containsString:@"wired"] || [lower containsString:@"head"]) matchedType = @"wired";
    }
    xpc_object_t msg = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_string(msg, "cmd", "pick_route");
    xpc_dictionary_set_string(msg, "endpointId", uid.UTF8String);
    if (matchedType) xpc_dictionary_set_string(msg, "type", matchedType.UTF8String);
    sendXpcCommand(msg);

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
      notifyRouteControllers();
    });
  }
  if (gOrigPickRoute) gOrigPickRoute(self, cmd, uid, waitUntilAvail, provenance);
}

static BOOL shimSetUplinkMutedBool(id self, SEL cmd, BOOL muted) {
  xpc_object_t msg = xpc_dictionary_create(NULL, NULL, 0);
  xpc_dictionary_set_string(msg, "cmd", "set_mute");
  xpc_dictionary_set_bool(msg, "muted", muted);
  sendXpcCommand(msg);
  return gOrigSetUplinkMutedBool ? gOrigSetUplinkMutedBool(self, cmd, muted) : YES;
}

static void shimSetUplinkMutedVoid(id self, SEL cmd, BOOL muted) {
  xpc_object_t msg = xpc_dictionary_create(NULL, NULL, 0);
  xpc_dictionary_set_string(msg, "cmd", "set_mute");
  xpc_dictionary_set_bool(msg, "muted", muted);
  sendXpcCommand(msg);
  if (gOrigSetUplinkMutedVoid) gOrigSetUplinkMutedVoid(self, cmd, muted);
}

static IMP replaceIfEncoding(Class cls, const char *selName, const char *expectedEncoding, IMP replacement) {
  if (!cls) return NULL;
  Method m = class_getInstanceMethod(cls, sel_registerName(selName));
  if (!m) return NULL;
  const char *enc = method_getTypeEncoding(m);
  if (!enc || strcmp(enc, expectedEncoding) != 0) {
    NSLog(@"idroid-callservices-shim: skipping %s.%s (encoding %s != %s)",
          class_getName(cls), selName, enc ? enc : "null", expectedEncoding);
    return NULL;
  }
  return method_setImplementation(m, replacement);
}

__attribute__((constructor)) static void installCallServicesShim(void) {
  const char *prog = getprogname();
  if (!prog || strcmp(prog, "callservicesd") != 0) return;

  @autoreleasepool {
    gShimQueue = dispatch_queue_create("dev.idroid.callservices.shim", DISPATCH_QUEUE_SERIAL);
    gRouteControllers = [NSHashTable weakObjectsHashTable];
    gCallCapabilities = [NSHashTable weakObjectsHashTable];

    // 1. Cellular telephony capability hooks (verified iOS 27.2.1 encodings).
    Class capCls = objc_lookUpClass("CSDCallCapabilities");
    replaceIfEncoding(capCls, "_supportsPrimaryCalling", "B16@0:8", (IMP)shimSupportsTelephony);
    replaceIfEncoding(capCls, "_supportsBasebandCalling", "B16@0:8", (IMP)shimSupportsTelephony);
    replaceIfEncoding(capCls, "_supportsCellularData", "B16@0:8", (IMP)shimSupportsTelephony);
    replaceIfEncoding(capCls, "_supportsDisplayingTelephonyCalls", "B16@0:8", (IMP)shimSupportsTelephony);

    Class ctCapCls = objc_lookUpClass("CSDCTCallCapabilities");
    replaceIfEncoding(ctCapCls, "isCSCallingAvailable", "B16@0:8", (IMP)shimSupportsTelephony);
    replaceIfEncoding(ctCapCls, "isVoLTECallingAvailable", "B16@0:8", (IMP)shimSupportsTelephony);

    Class telCapCls = objc_lookUpClass("CSDTelephonyCallCapabilities");
    replaceIfEncoding(telCapCls, "areCapabilitiesValid", "B16@0:8", (IMP)shimAlwaysYes);

    // 2. Audio route picker hooks (verified iOS 27.2.1 CSDRouteController encodings).
    Class rcCls = objc_lookUpClass("CSDRouteController");
    gOrigRoutesByUID = (id (*)(id, SEL))replaceIfEncoding(
        rcCls, "routesByUniqueIdentifier", "@16@0:8", (IMP)shimRoutesByUniqueIdentifier);
    gOrigFetchRoutesSync = (id (*)(id, SEL))replaceIfEncoding(
        rcCls, "fetchRoutesSynchronously", "@16@0:8", (IMP)shimFetchRoutesSynchronously);
    gOrigSetRoutesDidChange = (void (*)(id, SEL, id))replaceIfEncoding(
        rcCls, "setRoutesDidChangeHandler:", "v24@0:8@?16", (IMP)shimSetRoutesDidChangeHandler);
    gOrigPickRoute = (void (*)(id, SEL, NSString *, BOOL, NSInteger))replaceIfEncoding(
        rcCls, "pickRouteWithUniqueIdentifier:shouldWaitUntilAvailable:routeSelectionProvenance:",
        "v36@0:8@16B24q28", (IMP)shimPickRoute);

    // 3. Optional belt-and-suspenders mute hook on TUAudioSystemController.
    dlopen("/System/Library/PrivateFrameworks/TelephonyUtilities.framework/TelephonyUtilities",
           RTLD_LAZY | RTLD_LOCAL);
    Class audioSysCls = objc_lookUpClass("TUAudioSystemController");
    if (audioSysCls) {
      Method m = class_getInstanceMethod(audioSysCls, sel_registerName("setUplinkMuted:"));
      if (m) {
        const char *enc = method_getTypeEncoding(m);
        if (enc && strcmp(enc, "B20@0:8B16") == 0) {
          gOrigSetUplinkMutedBool = (BOOL (*)(id, SEL, BOOL))method_setImplementation(m, (IMP)shimSetUplinkMutedBool);
        } else if (enc && strcmp(enc, "v20@0:8B16") == 0) {
          gOrigSetUplinkMutedVoid = (void (*)(id, SEL, BOOL))method_setImplementation(m, (IMP)shimSetUplinkMutedVoid);
        }
      }
    }

    dispatch_async(gShimQueue, ^{
      connectToDaemon();
    });
    NSLog(@"idroid-callservices-shim: installed");
  }
}
