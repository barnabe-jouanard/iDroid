// SPDX-License-Identifier: GPL-3.0-or-later

// Clean-room NSXPC implementation of com.apple.commcenter.coretelephony.xpc plus
// SystemStatus STTelephonyStatusDomainPublisher updates.
//
// Feeds live Android cellular status (from CellStatusMonitor via 0x01xx frames) into
// SpringBoard's STTelephonyStateProvider and SystemStatus so the Status Bar and Control
// Center reflect live signal bars, radio access technology (5G+/5G/LTE/4G/3G/E/GPRS),
// carrier name, mobile data setting, and airplane-mode / no-service transitions.
//
// Private interface assumptions (verified on iOS 27.2.1 / 24B156; all looked up dynamically
// via NSClassFromString / NSProtocolFromString / respondsToSelector: so missing symbols
// degrade quietly without crashing):
//   - CoreTelephony.framework: NSXPC Mach service "com.apple.commcenter.coretelephony.xpc",
//     protocols CTXPCServiceInterface & CoreTelephonyClientDelegateProxyInterface, model
//     classes CTXPCServiceSubscriptionContext, CTXPCServiceSubscriptionInfo, CTXPCContextInfo,
//     CTXPCContexts, CTServiceDescriptor, CTSignalStrengthInfo, CTDataStatus,
//     CTRegistrationDisplayStatus, CTIMSRegistrationTransportInfo, CTMobileEquipmentInfoList,
//     CTMobileEquipmentInfo, CTBootstrapState.
//   - SystemStatus.framework: STTelephonyStatusDomainPublisher, STTelephonyStatusDomain,
//     STMutableTelephonyStatusDomainData, STMutableTelephonyStatusDomainSIMInfo, and
//     STTelephonyStatusDomainServiceStateDescription (probed at startup to avoid hardcoding
//     service-state enum values across firmware updates).
//   - Privacy boundary: subscriber phone numbers and ICCIDs are never read from Android;
//     synthetic placeholders are used only where CoreTelephony structs require non-nil fields.
#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <errno.h>
#include <pthread.h>
#include <string.h>
#include <time.h>

#include "protocol.h"

// Runtime helper in libclosure/libSystem returning the ObjC type encoding of any block
// created with BLOCK_HAS_SIGNATURE (always true for NSXPCConnection reply blocks).
extern const char *_Block_signature(void *aBlock) __attribute__((weak_import));

// NSXPCListener / NSXPCConnection / NSXPCInterface exist in iOS Foundation at runtime
// (used by CoreTelephony and SpringBoard) but are hidden from public iOS SDK headers.
@interface IDroidXPCInterface : NSObject
+ (instancetype)interfaceWithProtocol:(Protocol *)protocol;
@end

@interface IDroidXPCConnection : NSObject
@property(nonatomic, strong) id exportedInterface;
@property(nonatomic, strong) id exportedObject;
@property(nonatomic, strong) id remoteObjectInterface;
@property(nonatomic, copy) void (^invalidationHandler)(void);
@property(nonatomic, copy) void (^interruptionHandler)(void);
@property(nonatomic, readonly) int processIdentifier;
- (id)remoteObjectProxyWithErrorHandler:(void (^)(NSError *error))handler;
- (void)resume;
@end

@interface IDroidXPCListener : NSObject
@property(nonatomic, weak) id delegate;
- (instancetype)initWithMachServiceName:(NSString *)name;
- (void)resume;
@end

// ---------------------------------------------------------------------------
// Shared mutable cellular state (protected by gStateQueue)
// ---------------------------------------------------------------------------

typedef struct {
  struct idtl_sim_state sim;
  int bars; // -1 = unknown, 0..4 = measured
  int max_bars;
  int dbm;
  bool in_service;
  bool emergency_only;
  bool roaming;
  bool airplane_mode;
  bool data_attached;
  bool cellular_data_possible;
  bool mobile_data_enabled;
  char network_type[32];
  int android_net_type;
  int override_net_type;
  bool has_snapshot;
} CellState;

static NSString *const kSyntheticIccid = @"89000000000000000001";
static NSString *const kSyntheticImei = @"350000000000001";

static dispatch_queue_t gStateQueue;
static dispatch_queue_t gStatusPublishQueue; // Dedicated queue for SystemStatus XPC (never blocks gStateQueue)
static pthread_mutex_t gPublishSlotLock = PTHREAD_MUTEX_INITIALIZER;
static id gPendingPublishData;
static BOOL gPendingPublishForce;
static BOOL gPublishScheduled;
static CellState gState;
static NSUUID *gSimUUID;
static NSMutableSet<IDroidXPCConnection *> *gClients;
static IDroidXPCListener *gCTListener;
static id gStatusDomainPublisher; // STTelephonyStatusDomainPublisher (loaded via dlopen)
static id gStatusDomainObserver;  // STTelephonyStatusDomain (observes SpringBoard overwrites)
static void *gCTHandle;
static NSUInteger gStSvcNoService = 0;   // 0=No Service
static NSUInteger gStSvcRegistered = 2;  // 2=Service
static NSUInteger gStSvcEmergency = 3;   // 3=Emergency Only Service

static NSString *ct_const(const char *sym, NSString *fallback) {
  if (gCTHandle) {
    void **p = (void **)dlsym(gCTHandle, sym);
    if (p && *p) return (__bridge NSString *)(*p);
  }
  return fallback;
}

static NSString *ct_reg_status_locked(void) {
  if (gState.airplane_mode) {
    return ct_const("kCTRegistrationStatusNotRegistered", @"kCTRegistrationStatusNotRegistered");
  }
  if (gState.emergency_only) {
    return ct_const("kCTRegistrationStatusEmergencyOnly", @"kCTRegistrationStatusEmergencyOnly");
  }
  if (gState.in_service) {
    return gState.roaming
               ? ct_const("kCTRegistrationStatusRegisteredRoaming", @"kCTRegistrationStatusRegisteredRoaming")
               : ct_const("kCTRegistrationStatusRegisteredHome", @"kCTRegistrationStatusRegisteredHome");
  }
  return ct_const("kCTRegistrationStatusNotRegistered", @"kCTRegistrationStatusNotRegistered");
}

static NSString *ct_sim_status_locked(void) {
  return gState.sim.ready
             ? ct_const("kCTSIMSupportSIMStatusReady", @"kCTSIMSupportSIMStatusReady")
             : ct_const("kCTSIMSupportSIMStatusNotInserted", @"kCTSIMSupportSIMStatusNotInserted");
}

void idroid_telephony_get_sim_state(struct idtl_sim_state *out) {
  if (!out) return;
  if (!gStateQueue) {
    memset(out, 0, sizeof(*out));
    return;
  }
  dispatch_sync(gStateQueue, ^{
    *out = gState.sim;
  });
}

void idroid_telephony_get_cell_state(struct idtl_cell_state *out) {
  if (!out) return;
  memset(out, 0, sizeof(*out));
  if (!gStateQueue) return;
  dispatch_sync(gStateQueue, ^{
    out->bars = gState.bars;
    out->max_bars = gState.max_bars > 0 ? gState.max_bars : 4;
    out->dbm = gState.dbm;
    out->in_service = gState.in_service;
    out->emergency_only = gState.emergency_only;
    out->roaming = gState.roaming;
    out->airplane_mode = gState.airplane_mode;
    out->data_attached = gState.data_attached;
    out->cellular_data_possible = gState.cellular_data_possible;
    out->mobile_data_enabled = gState.mobile_data_enabled;
    strlcpy(out->network_type, gState.network_type, sizeof(out->network_type));
  });
}

static NSError *enotsup_error(NSString *detail) {
  NSDictionary *info = detail ? @{ NSLocalizedDescriptionKey: detail } : nil;
  return [NSError errorWithDomain:NSPOSIXErrorDomain code:ENOTSUP userInfo:info];
}

// ---------------------------------------------------------------------------
// Safe KVC / runtime helpers for CoreTelephony & SystemStatus model classes
// ---------------------------------------------------------------------------

static void safe_set_obj(id obj, NSString *selName, id val) {
  if (!obj) return;
  SEL sel = NSSelectorFromString(selName);
  if ([obj respondsToSelector:sel]) {
    ((void (*)(id, SEL, id))objc_msgSend)(obj, sel, val);
  }
}

static void safe_set_bool(id obj, NSString *selName, BOOL val) {
  if (!obj) return;
  SEL sel = NSSelectorFromString(selName);
  if ([obj respondsToSelector:sel]) {
    ((void (*)(id, SEL, BOOL))objc_msgSend)(obj, sel, val);
  }
}

static void safe_set_int(id obj, NSString *selName, NSInteger val) {
  if (!obj) return;
  SEL sel = NSSelectorFromString(selName);
  if ([obj respondsToSelector:sel]) {
    ((void (*)(id, SEL, NSInteger))objc_msgSend)(obj, sel, val);
  }
}

static void safe_set_uint(id obj, NSString *selName, NSUInteger val) {
  if (!obj) return;
  SEL sel = NSSelectorFromString(selName);
  if ([obj respondsToSelector:sel]) {
    ((void (*)(id, SEL, NSUInteger))objc_msgSend)(obj, sel, val);
  }
}

static NSString *cstr_to_ns(const char *s, NSString *fallback) {
  if (s && s[0]) return [NSString stringWithUTF8String:s];
  return fallback;
}

// Builds a CTXPCServiceSubscriptionContext for slot 1 from gState (call on gStateQueue).
static id build_subscription_context_locked(void) {
  Class cls = NSClassFromString(@"CTXPCServiceSubscriptionContext");
  if (!cls) return nil;
  id ctx = nil;
  SEL factorySel = NSSelectorFromString(@"contextWithUUID:andAccountID:andSlot:");
  SEL initUuidSlot = NSSelectorFromString(@"initWithUUID:andSlot:");
  SEL initSlot = NSSelectorFromString(@"initWithSlot:");
  if ([cls respondsToSelector:factorySel]) {
    ctx = ((id (*)(id, SEL, id, id, NSInteger))objc_msgSend)(
        cls, factorySel, gSimUUID, gSimUUID.UUIDString, 1);
  } else if ([cls instancesRespondToSelector:initUuidSlot]) {
    ctx = ((id (*)(id, SEL, id, NSInteger))objc_msgSend)([cls alloc], initUuidSlot, gSimUUID, 1);
  } else if ([cls instancesRespondToSelector:initSlot]) {
    ctx = ((id (*)(id, SEL, NSInteger))objc_msgSend)([cls alloc], initSlot, 1);
  } else {
    ctx = [cls new];
    safe_set_int(ctx, @"setSlotID:", 1);
  }
  if (!ctx) return nil;

  // Defensive safety net: uuid is readonly on iOS 27.2.1; ensure it is never nil.
  SEL uuidSel = NSSelectorFromString(@"uuid");
  id curUuid = [ctx respondsToSelector:uuidSel] ? ((id (*)(id, SEL))objc_msgSend)(ctx, uuidSel) : nil;
  if (!curUuid) {
    Ivar iv = class_getInstanceVariable(cls, "_uuid");
    if (iv) object_setIvar(ctx, iv, gSimUUID);
  }

  safe_set_obj(ctx, @"setLabelID:", gSimUUID.UUIDString);
  safe_set_obj(ctx, @"setLabel:", cstr_to_ns(gState.sim.carrier_name, @"Primary"));
  safe_set_obj(ctx, @"setUserDefaultVoice:", @YES);
  safe_set_obj(ctx, @"setUserDataPreferred:", @YES);
  safe_set_bool(ctx, @"setIsSimPresent:", gState.sim.present ? YES : NO);
  safe_set_bool(ctx, @"setIsSimGood:", gState.sim.ready ? YES : NO);
  safe_set_bool(ctx, @"setIsSimHidden:", NO);
  safe_set_bool(ctx, @"setIsSimDataOnly:", NO);
  safe_set_bool(ctx, @"setIsBootstrap:", NO);
  safe_set_bool(ctx, @"setBootstrap:", NO);

  static BOOL loggedOnce = NO;
  if (!loggedOnce) {
    loggedOnce = YES;
    NSLog(@"idroid-telephonyd: built subscription context: %@", ctx);
  }
  return ctx;
}

static id build_subscription_info_locked(void) {
  Class cls = NSClassFromString(@"CTXPCServiceSubscriptionInfo");
  if (!cls) return nil;
  id info = [cls new];
  id ctx = gState.sim.present ? build_subscription_context_locked() : nil;
  NSArray *arr = ctx ? @[ ctx ] : @[];
  safe_set_obj(info, @"setSubscriptions:", arr);
  safe_set_obj(info, @"setSubscriptionsInUse:", arr);
  safe_set_obj(info, @"setSubscriptionsValid:", arr);
  return info;
}

// Builds a CTXPCContextInfo for slot 1 (element type of CTXPCContexts.subscriptions).
static id build_context_info_locked(void) {
  Class cls = NSClassFromString(@"CTXPCContextInfo");
  if (!cls) return nil;
  id info = nil;
  SEL factorySel = NSSelectorFromString(@"contextWithUUID:andAccountID:andSlot:");
  SEL initSel = NSSelectorFromString(@"initWithUUID:andAccountID:andSlot:");
  if ([cls respondsToSelector:factorySel]) {
    info = ((id (*)(id, SEL, id, id, NSInteger))objc_msgSend)(
        cls, factorySel, gSimUUID, gSimUUID.UUIDString, 1);
  } else if ([cls instancesRespondToSelector:initSel]) {
    info = ((id (*)(id, SEL, id, id, NSInteger))objc_msgSend)(
        [cls alloc], initSel, gSimUUID, gSimUUID.UUIDString, 1);
  } else {
    info = [cls new];
  }
  if (!info) return nil;

  safe_set_obj(info, @"setLabelID:", gSimUUID.UUIDString);
  safe_set_obj(info, @"setLabel:", cstr_to_ns(gState.sim.carrier_name, @"Primary"));
  safe_set_bool(info, @"setIsSimPresent:", gState.sim.present ? YES : NO);
  safe_set_bool(info, @"setIsSimGood:", gState.sim.ready ? YES : NO);
  safe_set_bool(info, @"setIsSimHidden:", NO);
  safe_set_bool(info, @"setIsSimDataOnly:", NO);
  safe_set_bool(info, @"setIsBootstrap:", NO);
  safe_set_bool(info, @"setBootstrap:", NO);

  static BOOL loggedInfoOnce = NO;
  if (!loggedInfoOnce) {
    loggedInfoOnce = YES;
    NSLog(@"idroid-telephonyd: built context info: %@", info);
  }
  return info;
}

static id build_active_contexts_locked(void) {
  Class cls = NSClassFromString(@"CTXPCContexts");
  if (!cls) return nil;
  id contexts = [cls new];
  id info = gState.sim.present ? build_context_info_locked() : nil;
  NSArray *arr = info ? @[ info ] : @[];
  safe_set_obj(contexts, @"setSubscriptions:", arr);
  if (info) {
    safe_set_obj(contexts, @"setDataPreferred:", gSimUUID);
    safe_set_obj(contexts, @"setVoicePreferred:", gSimUUID);
  }
  static BOOL loggedCtxsOnce = NO;
  if (!loggedCtxsOnce && info) {
    loggedCtxsOnce = YES;
    NSLog(@"idroid-telephonyd: built active contexts: %@", contexts);
  }
  return contexts;
}

static id build_service_descriptor_locked(void) {
  Class cls = NSClassFromString(@"CTServiceDescriptor");
  if (!cls) return nil;
  SEL sel = NSSelectorFromString(@"telephonyDescriptorWithInstance:");
  if ([cls respondsToSelector:sel]) {
    return ((id (*)(id, SEL, id))objc_msgSend)(cls, sel, @(1));
  }
  id desc = [cls new];
  safe_set_int(desc, @"setDomain:", 1);
  safe_set_obj(desc, @"setInstance:", @(1));
  return desc;
}

static id build_signal_strength_locked(void) {
  Class cls = NSClassFromString(@"CTSignalStrengthInfo");
  if (!cls) return nil;
  id info = [cls new];
  int bars = (gState.in_service && gState.bars >= 0) ? gState.bars : 0;
  int maxBars = gState.max_bars > 0 ? gState.max_bars : 4;
  safe_set_obj(info, @"setBars:", @(bars));
  safe_set_obj(info, @"setDisplayBars:", @(bars));
  safe_set_obj(info, @"setMaxDisplayBars:", @(maxBars));
  return info;
}

// Maps Android RAT string to CoreTelephony CTDataStatus indicator / radioTechnology ints.
static void map_ct_data_indicators(const char *netType, int *outIndicator,
                                   int *outOverride, int *outRadioTech) {
  // CoreTelephony CTDataStatus indicator values (verified across iOS 15-27):
  //   0=Unknown, 1=GPRS, 2=EDGE, 3=3G, 4=3G+, 5=4G, 6=LTE, 7=5GE, 8=5G, 9=5G+, 10=5GUW
  *outIndicator = 0;
  *outOverride = 0;
  *outRadioTech = 0;
  if (!netType || !netType[0] || !strcmp(netType, "NONE")) return;
  if (!strcmp(netType, "5G+")) {
    *outIndicator = 9;  // 5G+
    *outOverride = 1;
    *outRadioTech = 10; // NR
  } else if (!strcmp(netType, "5G")) {
    *outIndicator = 8;  // 5G
    *outRadioTech = 10; // NR
  } else if (!strcmp(netType, "LTE")) {
    *outIndicator = 6;  // LTE
    *outRadioTech = 7;  // LTE
  } else if (!strcmp(netType, "4G")) {
    *outIndicator = 5;  // 4G
    *outRadioTech = 5;  // HSDPA/HSPA+
  } else if (!strcmp(netType, "3G")) {
    *outIndicator = 3;  // 3G
    *outRadioTech = 3;  // WCDMA
  } else if (!strcmp(netType, "E")) {
    *outIndicator = 2;  // EDGE
    *outRadioTech = 2;
  } else if (!strcmp(netType, "GPRS")) {
    *outIndicator = 1;  // GPRS
    *outRadioTech = 1;
  }
}

static id build_data_status_locked(void) {
  Class cls = NSClassFromString(@"CTDataStatus");
  if (!cls) return nil;
  id ds = [cls new];
  int ind = 0, ovr = 0, rat = 0;
  bool dataPossible = gState.in_service && !gState.airplane_mode && gState.mobile_data_enabled &&
                      gState.cellular_data_possible;
  bool dataAttached = dataPossible && gState.data_attached;
  if (dataAttached) {
    map_ct_data_indicators(gState.network_type, &ind, &ovr, &rat);
  }
  safe_set_bool(ds, @"setAttached:", dataAttached ? YES : NO);
  safe_set_bool(ds, @"setCellularDataPossible:", dataPossible ? YES : NO);
  safe_set_bool(ds, @"setRoamAllowed:", YES);
  safe_set_bool(ds, @"setInHomeCountry:", gState.roaming ? NO : YES);
  safe_set_int(ds, @"setIndicator:", ind);
  safe_set_int(ds, @"setIndicatorOverride:", ovr);
  safe_set_int(ds, @"setRadioTechnology:", rat);
  safe_set_int(ds, @"setDataMode:", dataAttached ? 2 : 0);
  safe_set_bool(ds, @"setDataSim:", YES);
  safe_set_bool(ds, @"setIsBootstrap:", NO);
  safe_set_bool(ds, @"setBootstrap:", NO);
  safe_set_uint(ds, @"setActiveContexts:", dataAttached ? 1 : 0);
  static BOOL loggedDsOnce = NO;
  if (!loggedDsOnce && dataAttached) {
    loggedDsOnce = YES;
    NSLog(@"idroid-telephonyd: built CTDataStatus: %@", ds);
  }
  return ds;
}

static id build_registration_display_status_locked(void) {
  Class cls = NSClassFromString(@"CTRegistrationDisplayStatus");
  if (!cls) return nil;
  id st = [cls new];
  NSString *disp = ct_reg_status_locked();
  safe_set_obj(st, @"setRegistrationDisplayStatus:", disp);
  safe_set_bool(st, @"setIsInHomeCountry:", gState.roaming ? NO : YES);
  safe_set_bool(st, @"setIsRegistrationForcedHome:", NO);
  safe_set_bool(st, @"setChangedDueToSimRemoval:", NO);
  safe_set_bool(st, @"setIsBootstrap:", NO);
  safe_set_bool(st, @"setBootstrap:", NO);
  static BOOL loggedRegOnce = NO;
  if (!loggedRegOnce && gState.in_service) {
    loggedRegOnce = YES;
    NSLog(@"idroid-telephonyd: built CTRegistrationDisplayStatus: %@", st);
  }
  return st;
}

static id build_ims_transport_info_locked(void) {
  Class cls = NSClassFromString(@"CTIMSRegistrationTransportInfo");
  if (!cls) return nil;
  id info = [cls new];
  safe_set_bool(info, @"setIsRegistered:", gState.in_service ? YES : NO);
  safe_set_int(info, @"setContextType:", 0);
  safe_set_int(info, @"setTransportType:", 0);
  return info;
}

static id build_mobile_equipment_info_list_locked(void) {
  Class listCls = NSClassFromString(@"CTMobileEquipmentInfoList");
  Class infoCls = NSClassFromString(@"CTMobileEquipmentInfo");
  if (!listCls || !infoCls) return nil;
  id info = [infoCls new];
  NSString *imsi = [NSString stringWithFormat:@"%@%@0000000001",
                    cstr_to_ns(gState.sim.mcc, @"310"), cstr_to_ns(gState.sim.mnc, @"410")];
  safe_set_int(info, @"setSlotId:", 1);
  safe_set_obj(info, @"setCurrentMobileId:", kSyntheticImei);
  safe_set_obj(info, @"setCurrentSubscriberId:", imsi);
  safe_set_obj(info, @"setIMEI:", kSyntheticImei);
  safe_set_obj(info, @"setICCID:", kSyntheticIccid);
  safe_set_obj(info, @"setEffectiveICCID:", kSyntheticIccid);
  safe_set_obj(info, @"setIMSI:", imsi);
  id list = [listCls new];
  safe_set_obj(list, @"setMeInfoList:", @[ info ]);
  return list;
}

// ---------------------------------------------------------------------------
// SystemStatus STTelephonyStatusDomainPublisher direct push + overwrite guard
// ---------------------------------------------------------------------------

static NSUInteger map_st_data_network_type(const char *netType) {
  // STTelephonyStatusDomainDataNetworkType (verified against iOS 27.2.1 SystemStatus.framework):
  //   0=noConnection, 1=1x, 2=gprs, 3=edge, 4=umts, 5=hsdpa, 6=4GOverride,
  //   7=lte, 8=lteA, 9=ltePlus, 10=5GE, 11=5G, 12=5GPlus, 13=5GUWB, 14=5GUC
  if (!netType || !netType[0] || !strcmp(netType, "NONE")) return 0;
  if (!strcmp(netType, "5G+")) return 12;
  if (!strcmp(netType, "5G")) return 11;
  if (!strcmp(netType, "LTE")) return 7;
  if (!strcmp(netType, "4G")) return 6;
  if (!strcmp(netType, "3G")) return 4;
  if (!strcmp(netType, "E")) return 3;
  if (!strcmp(netType, "GPRS")) return 2;
  return 0;
}

static void probe_system_status_service_states(void *stHandle) {
  typedef NSString *(*DescFn)(NSUInteger);
  DescFn descFn = stHandle ? (DescFn)dlsym(stHandle, "STTelephonyStatusDomainServiceStateDescription") : NULL;
  Class simCls = NSClassFromString(@"STMutableTelephonyStatusDomainSIMInfo");
  id probe = simCls ? [simCls new] : nil;
  if (!descFn && !probe) return;

  NSMutableString *summary = [NSMutableString string];
  BOOL foundNoSvc = NO, foundReg = NO, foundEmerg = NO;
  for (NSUInteger v = 0; v <= 5; v++) {
    NSString *val = nil;
    if (descFn) {
      val = descFn(v);
    } else if (probe) {
      safe_set_uint(probe, @"setServiceState:", v);
      NSString *desc = [probe description] ?: @"";
      for (NSString *part in [desc componentsSeparatedByString:@"\n"]) {
        NSRange eq = [part rangeOfString:@"serviceState = "];
        if (eq.location != NSNotFound) {
          val = [part substringFromIndex:NSMaxRange(eq)];
          val = [val stringByTrimmingCharactersInSet:
                         [NSCharacterSet characterSetWithCharactersInString:@" \t\r\n;"]];
          break;
        }
      }
    }
    if (!val) continue;
    [summary appendFormat:@"[%lu=%@] ", (unsigned long)v, val];
    NSString *lower = val.lowercaseString;
    if (!foundNoSvc && ([lower isEqualToString:@"notregistered"] ||
                        [lower isEqualToString:@"noservice"] ||
                        [lower isEqualToString:@"no service"])) {
      gStSvcNoService = v;
      foundNoSvc = YES;
    } else if (!foundEmerg && ([lower isEqualToString:@"emergencyonly"] ||
                               [lower isEqualToString:@"limited"] ||
                               [lower isEqualToString:@"sos"] ||
                               [lower containsString:@"emergency"])) {
      gStSvcEmergency = v;
      foundEmerg = YES;
    } else if (!foundReg && ([lower isEqualToString:@"registered"] ||
                             [lower isEqualToString:@"service"] ||
                             [lower isEqualToString:@"full"] ||
                             [lower isEqualToString:@"fullservice"])) {
      gStSvcRegistered = v;
      foundReg = YES;
    }
  }
  NSLog(@"idroid-telephonyd: SystemStatus serviceState probe: %@ -> noSvc=%lu reg=%lu emerg=%lu",
        summary, (unsigned long)gStSvcNoService, (unsigned long)gStSvcRegistered,
        (unsigned long)gStSvcEmergency);
}

static void push_system_status_locked(BOOL forceReplace);

static void init_system_status_publisher(void) {
  Class pubCls = NSClassFromString(@"STTelephonyStatusDomainPublisher");
  if (!pubCls) {
    NSLog(@"idroid-telephonyd: STTelephonyStatusDomainPublisher unavailable (using CoreTelephony XPC only)");
    return;
  }
  gStatusDomainPublisher = [pubCls new];
  NSLog(@"idroid-telephonyd: initialized STTelephonyStatusDomainPublisher=%@", gStatusDomainPublisher);

  // Observe the telephony status domain and reassert live Android cellular status if
  // SpringBoard overwrites it with SOS / Emergency Only / bootstrap=YES / 0 bars.
  Class domCls = NSClassFromString(@"STTelephonyStatusDomain");
  SEL obsSel = NSSelectorFromString(@"observeDataWithBlock:");
  if (domCls && [domCls instancesRespondToSelector:obsSel]) {
    gStatusDomainObserver = [domCls new];
    void (^obsBlock)(id) = ^(id domainData) {
      if (!domainData) return;
      dispatch_async(gStateQueue, ^{
        static int logCount = 0;
        if (logCount < 8) {
          logCount++;
          NSLog(@"idroid-telephonyd: observed STTelephonyStatusDomainData (#%d): %@",
                logCount, domainData);
        }
        if (!gState.has_snapshot || !gState.in_service || gState.emergency_only || gState.airplane_mode) return;
        SEL simOneSel = NSSelectorFromString(@"SIMOneInfo");
        id simOne = [domainData respondsToSelector:simOneSel]
                        ? ((id (*)(id, SEL))objc_msgSend)(domainData, simOneSel)
                        : nil;
        SEL stSel = NSSelectorFromString(@"serviceState");
        SEL barsSel = NSSelectorFromString(@"signalStrengthBars");
        SEL bootSel = NSSelectorFromString(@"isBootstrap");
        SEL bootSel2 = NSSelectorFromString(@"bootstrap");
        NSUInteger curSvc = (simOne && [simOne respondsToSelector:stSel])
                                ? ((NSUInteger (*)(id, SEL))objc_msgSend)(simOne, stSel)
                                : 0;
        NSUInteger curBars = (simOne && [simOne respondsToSelector:barsSel])
                                 ? ((NSUInteger (*)(id, SEL))objc_msgSend)(simOne, barsSel)
                                 : 0;
        BOOL curBootstrap = NO;
        if (simOne && [simOne respondsToSelector:bootSel]) {
          curBootstrap = ((BOOL (*)(id, SEL))objc_msgSend)(simOne, bootSel);
        } else if (simOne && [simOne respondsToSelector:bootSel2]) {
          curBootstrap = ((BOOL (*)(id, SEL))objc_msgSend)(simOne, bootSel2);
        }
        BOOL barsDegraded = (gState.bars > 0 && curBars == 0);
        if (curSvc != gStSvcRegistered || barsDegraded || curBootstrap) {
          static uint64_t lastReassertNs = 0;
          uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
          if (now - lastReassertNs > 500000000ULL) {
            lastReassertNs = now;
            NSLog(@"idroid-telephonyd: force-reasserting live telephony status over degraded domain (svc=%lu bars=%lu bootstrap=%d)",
                  (unsigned long)curSvc, (unsigned long)curBars, curBootstrap ? 1 : 0);
            push_system_status_locked(YES);
          }
        }
      });
    };
    ((void (*)(id, SEL, id))objc_msgSend)(gStatusDomainObserver, obsSel, obsBlock);
  }
}

static id build_telephony_domain_data_locked(void) {
  Class dataCls = NSClassFromString(@"STMutableTelephonyStatusDomainData");
  Class simCls = NSClassFromString(@"STMutableTelephonyStatusDomainSIMInfo");
  if (!dataCls || !simCls) return nil;

  BOOL simPresent = gState.sim.present ? YES : NO;
  BOOL airplane = gState.airplane_mode ? YES : NO;
  BOOL emergency = (!airplane && gState.emergency_only) ? YES : NO;
  BOOL inService = (!airplane && !emergency && gState.in_service) ? YES : NO;
  NSUInteger bars = (NSUInteger)((inService && gState.bars >= 0) ? gState.bars : 0);
  NSUInteger maxBars = (NSUInteger)(gState.max_bars > 0 ? gState.max_bars : 4);
  NSUInteger dataNet = (inService && gState.mobile_data_enabled && gState.data_attached)
                           ? map_st_data_network_type(gState.network_type)
                           : 0;
  NSString *carrier = cstr_to_ns(gState.sim.carrier_name, @"");
  NSString *shortLbl = carrier.length > 0 ? [carrier substringToIndex:1] : @"P";
  NSUInteger svcState = emergency ? gStSvcEmergency : (inService ? gStSvcRegistered : gStSvcNoService);

  id mutableData = [dataCls new];
  safe_set_bool(mutableData, @"setCellularRadioCapabilityEnabled:", YES);
  safe_set_bool(mutableData, @"setDualSIMEnabled:", NO);
  safe_set_bool(mutableData, @"setRadioModuleDead:", NO);
  safe_set_bool(mutableData, @"setUsingStewieForSOS:", NO);
  safe_set_bool(mutableData, @"setInactiveSOSEnabled:", NO);

  id simInfo = [simCls new];
  safe_set_bool(simInfo, @"setSIMPresent:", simPresent);
  safe_set_bool(simInfo, @"setBootstrap:", NO);
  safe_set_obj(simInfo, @"setLabel:", carrier);
  safe_set_obj(simInfo, @"setShortLabel:", shortLbl);
  safe_set_uint(simInfo, @"setServiceState:", svcState);
  safe_set_uint(simInfo, @"setCellularServiceState:", svcState);
  safe_set_obj(simInfo, @"setServiceDescription:", carrier);
  safe_set_obj(simInfo, @"setSecondaryServiceDescription:", carrier);
  safe_set_obj(simInfo, @"setServiceCrossfadeDescription:", carrier);
  safe_set_uint(simInfo, @"setSignalStrengthBars:", bars);
  safe_set_uint(simInfo, @"setMaxSignalStrengthBars:", maxBars);
  safe_set_uint(simInfo, @"setDataNetworkType:", dataNet);
  safe_set_bool(simInfo, @"setRegisteredWithoutCellular:", NO);
  safe_set_bool(simInfo, @"setPreferredForDataConnections:", YES);
  safe_set_bool(simInfo, @"setProvidingDataConnection:", dataNet != 0);
  safe_set_obj(mutableData, @"setSIMOneInfo:", simInfo);

  static BOOL loggedSimOnce = NO;
  if (!loggedSimOnce && inService && bars > 0) {
    loggedSimOnce = YES;
    NSLog(@"idroid-telephonyd: published STTelephonyStatusDomainSIMInfo: %@", simInfo);
  }
  return mutableData;
}

static void drain_system_status_publish(void) {
  for (;;) {
    id freshData = nil;
    BOOL forceReplace = NO;
    pthread_mutex_lock(&gPublishSlotLock);
    freshData = gPendingPublishData;
    forceReplace = gPendingPublishForce;
    gPendingPublishData = nil;
    gPendingPublishForce = NO;
    if (!freshData) {
      gPublishScheduled = NO;
      pthread_mutex_unlock(&gPublishSlotLock);
      return;
    }
    pthread_mutex_unlock(&gPublishSlotLock);

    if (!gStatusDomainPublisher) continue;

    SEL setDataSel = NSSelectorFromString(@"setData:");
    SEL updateSel = NSSelectorFromString(@"updateDataWithBlock:");

    // When forceReplace is YES (SpringBoard overwrote systemstatusd's server state while our
    // publisher's local cache still matches freshData), clear local cache with nil first so
    // setData: unconditionally transmits freshData over XPC to systemstatusd.
    if ([gStatusDomainPublisher respondsToSelector:setDataSel]) {
      if (forceReplace) {
        ((void (*)(id, SEL, id))objc_msgSend)(gStatusDomainPublisher, setDataSel, nil);
      }
      ((void (*)(id, SEL, id))objc_msgSend)(gStatusDomainPublisher, setDataSel, freshData);
      continue;
    }

    if ([gStatusDomainPublisher respondsToSelector:updateSel]) {
      void (^block)(id) = ^(id mutableData) {
        if (!mutableData) return;
        id simOne = [freshData valueForKey:@"SIMOneInfo"];
        safe_set_bool(mutableData, @"setCellularRadioCapabilityEnabled:", YES);
        safe_set_bool(mutableData, @"setDualSIMEnabled:", NO);
        safe_set_bool(mutableData, @"setRadioModuleDead:", NO);
        safe_set_obj(mutableData, @"setSIMOneInfo:", simOne);
      };
      ((void (*)(id, SEL, id))objc_msgSend)(gStatusDomainPublisher, updateSel, block);
    }
  }
}

static void push_system_status_locked(BOOL forceReplace) {
  id freshData = build_telephony_domain_data_locked();
  if (!freshData || !gStatusPublishQueue) return;

  // Coalesce and dispatch SystemStatus XPC asynchronously onto gStatusPublishQueue so
  // gStateQueue never blocks on a synchronous SystemStatus round-trip while SpringBoard
  // is calling into CoreTelephony XPC during boot.
  BOOL schedule = NO;
  pthread_mutex_lock(&gPublishSlotLock);
  gPendingPublishData = freshData;
  if (forceReplace) gPendingPublishForce = YES;
  if (!gPublishScheduled) {
    gPublishScheduled = YES;
    schedule = YES;
  }
  pthread_mutex_unlock(&gPublishSlotLock);

  if (schedule) {
    dispatch_async(gStatusPublishQueue, ^{
      @autoreleasepool {
        drain_system_status_publish();
      }
    });
  }
}

// ---------------------------------------------------------------------------
// Broadcast CoreTelephonyClientDelegate callbacks to all connected clients
// ---------------------------------------------------------------------------

static void for_each_client_proxy_locked(void (^fn)(id proxy)) {
  for (IDroidXPCConnection *conn in [gClients copy]) {
    id proxy = [conn remoteObjectProxyWithErrorHandler:^(NSError *err) {
      (void)err;
    }];
    if (proxy) fn(proxy);
  }
}

static void send_status_to_proxy_locked(id p, BOOL simChanged, BOOL sigChanged, BOOL dataChanged) {
  id ctx = build_subscription_context_locked();
  if (!ctx || !p) return;

  if (simChanged) {
    NSString *simStatus = ct_sim_status_locked();
    NSString *opName = cstr_to_ns(gState.sim.operator_name, @"");
    id regDisp = build_registration_display_status_locked();

    SEL s1 = NSSelectorFromString(@"subscriptionInfoDidChange");
    if ([p respondsToSelector:s1]) ((void (*)(id, SEL))objc_msgSend)(p, s1);

    SEL s2 = NSSelectorFromString(@"activeSubscriptionsDidChange");
    if ([p respondsToSelector:s2]) ((void (*)(id, SEL))objc_msgSend)(p, s2);

    SEL s3 = NSSelectorFromString(@"simStatusDidChange:status:");
    if ([p respondsToSelector:s3]) ((void (*)(id, SEL, id, id))objc_msgSend)(p, s3, ctx, simStatus);

    SEL s4 = NSSelectorFromString(@"operatorNameChanged:name:");
    if ([p respondsToSelector:s4]) ((void (*)(id, SEL, id, id))objc_msgSend)(p, s4, ctx, opName);

    SEL s5 = NSSelectorFromString(@"displayStatusChanged:status:");
    if (regDisp && [p respondsToSelector:s5]) {
      ((void (*)(id, SEL, id, id))objc_msgSend)(p, s5, ctx, regDisp);
    }
  }

  if (sigChanged) {
    id sig = build_signal_strength_locked();
    id regDisp = build_registration_display_status_locked();
    NSString *opName = cstr_to_ns(gState.sim.operator_name, @"");
    SEL s1 = NSSelectorFromString(@"signalStrengthChanged:info:");
    if (sig && [p respondsToSelector:s1]) {
      ((void (*)(id, SEL, id, id))objc_msgSend)(p, s1, ctx, sig);
    }
    SEL s2 = NSSelectorFromString(@"displayStatusChanged:status:");
    if (regDisp && [p respondsToSelector:s2]) {
      ((void (*)(id, SEL, id, id))objc_msgSend)(p, s2, ctx, regDisp);
    }
    SEL s3 = NSSelectorFromString(@"operatorNameChanged:name:");
    if ([p respondsToSelector:s3]) {
      ((void (*)(id, SEL, id, id))objc_msgSend)(p, s3, ctx, opName);
    }
    SEL s4 = NSSelectorFromString(@"servingNetworkChanged:");
    if ([p respondsToSelector:s4]) {
      ((void (*)(id, SEL, id))objc_msgSend)(p, s4, ctx);
    }
  }

  if (dataChanged) {
    id ds = build_data_status_locked();
    SEL s1 = NSSelectorFromString(@"dataStatus:dataStatusInfo:");
    if (ds && [p respondsToSelector:s1]) {
      ((void (*)(id, SEL, id, id))objc_msgSend)(p, s1, ctx, ds);
    }
  }
}

static void broadcast_status_locked(BOOL simChanged, BOOL sigChanged, BOOL dataChanged) {
  for_each_client_proxy_locked(^(id p) {
    send_status_to_proxy_locked(p, simChanged, sigChanged, dataChanged);
  });
}

// ---------------------------------------------------------------------------
// CTXPCServiceInterface exported handler (with graceful unhandled-selector logging)
// ---------------------------------------------------------------------------

static struct objc_method_description find_protocol_method(Protocol *proto, SEL sel) {
  struct objc_method_description empty = {NULL, NULL};
  if (!proto) return empty;
  struct objc_method_description desc = protocol_getMethodDescription(proto, sel, YES, YES);
  if (desc.name) return desc;
  desc = protocol_getMethodDescription(proto, sel, NO, YES);
  if (desc.name) return desc;
  unsigned int count = 0;
  Protocol *__unsafe_unretained *adopted = protocol_copyProtocolList(proto, &count);
  for (unsigned int i = 0; i < count; i++) {
    desc = find_protocol_method(adopted[i], sel);
    if (desc.name) break;
  }
  free(adopted);
  return desc;
}

static id default_carrier_bundle_value(NSString *key) {
  if (!key) return nil;
  if ([key isEqualToString:@"CarrierName"]) {
    __block NSString *name = nil;
    dispatch_sync(gStateQueue, ^{
      name = cstr_to_ns(gState.sim.carrier_name, @"Carrier");
    });
    return name;
  }
  return nil;
}

@interface IDroidCTXPCService : NSObject
@property(nonatomic, strong) Protocol *serviceProtocol;
@property(nonatomic, strong) Protocol *delegateProtocol;
@end

@implementation IDroidCTXPCService

- (void)ping:(void (^)(NSError *))completion {
  if (completion) completion(nil);
}

- (void)sendRequest:(id)request completionHandler:(void (^)(id, NSError *))completion {
  NSString *reqClass = request ? NSStringFromClass([request class]) : @"(nil)";
  static NSMutableSet<NSString *> *loggedReqs;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    loggedReqs = [NSMutableSet set];
  });

  if (!request) {
    if (completion) completion(nil, enotsup_error(@"nil CTXPCRequestMessage"));
    return;
  }

  // Many iOS 27 CoreTelephony CTXPCRequestMessage subclasses implement
  // performRequestWithHandler:completionHandler: and dispatch onto CTXPCServiceInterface.
  // Wrap in @try/@catch and never return (nil, nil) so callers never crash indexing nil.
  SEL performSel = NSSelectorFromString(@"performRequestWithHandler:completionHandler:");
  if ([request respondsToSelector:performSel]) {
    __block BOOL completed = NO;
    void (^wrapped)(id, NSError *) = ^(id response, NSError *error) {
      if (completed) return;
      completed = YES;
      if (!completion) return;
      if (!response && !error) {
        completion(nil, enotsup_error(reqClass));
      } else {
        completion(response, error);
      }
    };
    @try {
      ((void (*)(id, SEL, id, id))objc_msgSend)(request, performSel, self, wrapped);
      return;
    } @catch (NSException *ex) {
      @synchronized(loggedReqs) {
        if (![loggedReqs containsObject:reqClass]) {
          [loggedReqs addObject:reqClass];
          NSLog(@"idroid-telephonyd: sendRequest %@ threw %@ (%@) -> ENOTSUP",
                reqClass, ex.name, ex.reason);
        }
      }
      wrapped(nil, enotsup_error(reqClass));
      return;
    }
  }

  @synchronized(loggedReqs) {
    if (![loggedReqs containsObject:reqClass]) {
      [loggedReqs addObject:reqClass];
      NSLog(@"idroid-telephonyd: UNHANDLED sendRequest class=%@", reqClass);
    }
  }
  if (completion) completion(nil, enotsup_error(reqClass));
}

- (void)isUnconditionalCallForwardingActive:(id)context completion:(void (^)(BOOL, NSError *))completion {
  (void)context;
  if (completion) completion(NO, nil);
}

- (void)getStewieSupport:(void (^)(id, NSError *))completion {
  if (completion) completion(nil, enotsup_error(@"Stewie unsupported"));
}

- (void)getPhoneServicesDeviceInfo:(void (^)(id, NSError *))completion {
  if (completion) completion(nil, enotsup_error(@"PhoneServices unsupported"));
}

- (void)getPhoneServicesDeviceList:(void (^)(id, NSError *))completion {
  if (completion) completion(nil, enotsup_error(@"PhoneServices unsupported"));
}

- (void)getUserDefaultVoiceSubscriptionContext:(void (^)(id, NSError *))completion {
  dispatch_async(gStateQueue, ^{
    id ctx = gState.sim.present ? build_subscription_context_locked() : nil;
    if (completion) completion(ctx, nil);
  });
}

- (void)copyRadioAccessTechnology:(id)context completion:(void (^)(NSString *, NSError *))completion {
  (void)context;
  dispatch_async(gStateQueue, ^{
    NSString *rat = nil;
    if (gState.in_service && !gState.airplane_mode && gState.mobile_data_enabled && gState.data_attached) {
      if (!strcmp(gState.network_type, "5G+") || !strcmp(gState.network_type, "5G")) {
        rat = @"CTRadioAccessTechnologyNR";
      } else if (!strcmp(gState.network_type, "LTE")) {
        rat = @"CTRadioAccessTechnologyLTE";
      } else if (!strcmp(gState.network_type, "4G")) {
        rat = @"CTRadioAccessTechnologyHSDPA";
      } else if (!strcmp(gState.network_type, "3G")) {
        rat = @"CTRadioAccessTechnologyWCDMA";
      } else if (!strcmp(gState.network_type, "E")) {
        rat = @"CTRadioAccessTechnologyEdge";
      } else if (!strcmp(gState.network_type, "GPRS")) {
        rat = @"CTRadioAccessTechnologyGPRS";
      }
    }
    if (completion) completion(rat, nil);
  });
}

- (void)getShortLabel:(id)context completion:(void (^)(NSString *, NSError *))completion {
  (void)context;
  dispatch_async(gStateQueue, ^{
    NSString *carrier = cstr_to_ns(gState.sim.carrier_name, @"P");
    NSString *shortLbl = carrier.length > 0 ? [carrier substringToIndex:1] : @"P";
    if (completion) completion(shortLbl, nil);
  });
}

- (void)getSubscriptionUserFacingName:(id)context completion:(void (^)(NSString *, NSError *))completion {
  (void)context;
  dispatch_async(gStateQueue, ^{
    if (completion) completion(cstr_to_ns(gState.sim.carrier_name, @"Primary"), nil);
  });
}

- (void)getBootstrapState:(void (^)(id, NSError *))completion {
  Class cls = NSClassFromString(@"CTBootstrapState");
  id st = cls ? [cls new] : nil;
  if (st) {
    safe_set_int(st, @"setBootstrapStatus:", 0); // CTBootstrapNotAvailable
  }
  if (completion) completion(st, st ? nil : enotsup_error(@"CTBootstrapState unavailable"));
}

- (void)copyPostponementStatus:(void (^)(NSDictionary *, NSError *))completion {
  NSString *kStatus = ct_const("kCTPostponementStatus", @"kCTPostponementStatus");
  NSString *kReady = ct_const("kCTPostponementStatusReady", @"kCTPostponementStatusReady");
  NSString *kSim1Boot = ct_const("kCTPostponementInfoSim1IsBootstrap", @"SIM1IsBootstrap");
  NSString *kSim2Boot = ct_const("kCTPostponementInfoSim2IsBootstrap", @"SIM2IsBootstrap");
  NSDictionary *dict = @{
    kStatus: kReady,
    kSim1Boot: @NO,
    kSim2Boot: @NO,
  };
  if (completion) completion(dict, nil);
}

- (void)isNetworkReselectionNeeded:(id)context completion:(void (^)(BOOL, NSError *))completion {
  (void)context;
  if (completion) completion(NO, nil);
}

- (void)copyRejectCauseCode:(id)context completion:(void (^)(NSNumber *, NSError *))completion {
  (void)context;
  if (completion) completion(@(0), nil);
}

- (void)smartDataMode:(id)context completion:(void (^)(BOOL, NSError *))completion {
  (void)context;
  if (completion) completion(YES, nil);
}

- (void)getSlicingStatusUIString:(id)context completion:(void (^)(NSString *, NSError *))completion {
  (void)context;
  if (completion) completion(@"", nil);
}

- (void)registerForNotifications:(NSArray *)events completion:(void (^)(NSError *))completion {
  (void)events;
  if (completion) completion(nil);
}

- (void)getSubscriptionInfo:(void (^)(id, NSError *))completion {
  dispatch_async(gStateQueue, ^{
    id info = build_subscription_info_locked();
    if (completion) completion(info, nil);
  });
}

- (void)getActiveContexts:(void (^)(id, NSError *))completion {
  dispatch_async(gStateQueue, ^{
    id ctxs = build_active_contexts_locked();
    if (completion) completion(ctxs, nil);
  });
}

- (void)getCurrentDataSubscriptionContext:(void (^)(id, NSError *))completion {
  dispatch_async(gStateQueue, ^{
    id ctx = gState.sim.present ? build_subscription_context_locked() : nil;
    if (completion) completion(ctx, nil);
  });
}

- (void)getCurrentDataServiceDescriptor:(void (^)(id, NSError *))completion {
  dispatch_async(gStateQueue, ^{
    id desc = gState.sim.present ? build_service_descriptor_locked() : nil;
    if (completion) completion(desc, nil);
  });
}

- (void)getDualSimCapability:(void (^)(NSInteger, NSError *))completion {
  if (completion) completion(1, nil); // single active SIM
}

- (void)getSIMStatus:(id)context completion:(void (^)(NSString *, NSError *))completion {
  (void)context;
  dispatch_async(gStateQueue, ^{
    if (completion) completion(ct_sim_status_locked(), nil);
  });
}

- (void)getSIMTrayStatus:(void (^)(NSString *, NSError *))completion {
  dispatch_async(gStateQueue, ^{
    NSString *st = gState.sim.present
                       ? ct_const("kCTSIMSupportSIMTrayInsertedWithSIM", @"kCTSIMSupportSIMTrayInsertedWithSIM")
                       : ct_const("kCTSIMSupportSIMTrayInsertedNoSIM", @"kCTSIMSupportSIMTrayInsertedNoSIM");
    if (completion) completion(st, nil);
  });
}

- (void)getSignalStrengthInfo:(id)context completion:(void (^)(id, NSError *))completion {
  (void)context;
  dispatch_async(gStateQueue, ^{
    id sig = build_signal_strength_locked();
    if (completion) completion(sig, nil);
  });
}

- (void)getPublicSignalStrength:(id)context completion:(void (^)(id, NSError *))completion {
  [self getSignalStrengthInfo:context completion:completion];
}

- (void)getDataStatus:(id)context completion:(void (^)(id, NSError *))completion {
  (void)context;
  dispatch_async(gStateQueue, ^{
    id ds = build_data_status_locked();
    if (completion) completion(ds, nil);
  });
}

- (void)copyIsDataAttached:(id)context completion:(void (^)(BOOL, NSError *))completion {
  (void)context;
  dispatch_async(gStateQueue, ^{
    BOOL attached = (gState.in_service && !gState.airplane_mode &&
                     gState.mobile_data_enabled && gState.data_attached)
                        ? YES
                        : NO;
    if (completion) completion(attached, nil);
  });
}

- (void)copyOperatorName:(id)context completion:(void (^)(NSString *, NSError *))completion {
  (void)context;
  dispatch_async(gStateQueue, ^{
    if (completion) completion(cstr_to_ns(gState.sim.operator_name, @""), nil);
  });
}

- (void)copyLocalizedOperatorName:(id)context completion:(void (^)(NSString *, NSError *))completion {
  [self copyOperatorName:context completion:completion];
}

- (void)copyAbbreviatedOperatorName:(id)context completion:(void (^)(NSString *, NSError *))completion {
  [self copyOperatorName:context completion:completion];
}

- (void)getEnglishCarrierNameFor:(id)context completion:(void (^)(NSString *, NSError *))completion {
  [self copyOperatorName:context completion:completion];
}

- (void)copyRegistrationStatus:(id)context completion:(void (^)(NSString *, NSError *))completion {
  (void)context;
  dispatch_async(gStateQueue, ^{
    if (completion) completion(ct_reg_status_locked(), nil);
  });
}

- (void)copyRegistrationDisplayStatus:(id)context completion:(void (^)(id, NSError *))completion {
  (void)context;
  dispatch_async(gStateQueue, ^{
    id st = build_registration_display_status_locked();
    if (completion) completion(st, nil);
  });
}

- (void)copyRegistrationIMSTransportInfo:(id)context completion:(void (^)(id, NSError *))completion {
  (void)context;
  dispatch_async(gStateQueue, ^{
    id info = build_ims_transport_info_locked();
    if (completion) completion(info, nil);
  });
}

- (void)copyMobileEquipmentInfo:(void (^)(id, NSError *))completion {
  dispatch_async(gStateQueue, ^{
    id list = build_mobile_equipment_info_list_locked();
    if (completion) completion(list, list ? nil : enotsup_error(@"CTMobileEquipmentInfoList unavailable"));
  });
}

- (void)context:(id)context
    getCapability:(NSString *)capability
       completion:(void (^)(BOOL, NSDictionary *, NSError *))completion {
  (void)context;
  dispatch_async(gStateQueue, ^{
    NSString *kTurnOff = ct_const("kCTCapabilityTurnOffCellular", @"kCTCapabilityTurnOffCellular");
    NSString *kSat = ct_const("kCTCapabilitySatellite", @"kCTCapabilitySatellite");
    NSString *kStatus = ct_const("kCTCapabilityStatus", @"kCTCapabilityStatus");
    NSString *kCanSet = ct_const("kCTCapabilityCanSet", @"kCTCapabilityCanSet");
    BOOL enabled = gState.in_service && gState.sim.ready;
    if (capability && ([capability isEqualToString:kTurnOff] || [capability isEqualToString:kSat])) {
      enabled = NO;
    }
    NSDictionary *info = @{
      kStatus: @(enabled),
      kCanSet: @YES,
    };
    if (completion) completion(enabled, info, nil);
  });
}

- (void)copyIsInHomeCountry:(id)context completion:(void (^)(BOOL, NSError *))completion {
  (void)context;
  dispatch_async(gStateQueue, ^{
    if (completion) completion(gState.roaming ? NO : YES, nil);
  });
}

- (void)copyMobileCountryCode:(id)context completion:(void (^)(NSString *, NSError *))completion {
  (void)context;
  dispatch_async(gStateQueue, ^{
    if (completion) completion(cstr_to_ns(gState.sim.mcc, @"310"), nil);
  });
}

- (void)copyLastKnownMobileCountryCode:(id)context completion:(void (^)(NSString *, NSError *))completion {
  [self copyMobileCountryCode:context completion:completion];
}

- (void)copyMobileNetworkCode:(id)context completion:(void (^)(NSString *, NSError *))completion {
  (void)context;
  dispatch_async(gStateQueue, ^{
    if (completion) completion(cstr_to_ns(gState.sim.mnc, @"410"), nil);
  });
}

- (void)copyMobileSubscriberCountryCode:(id)context completion:(void (^)(NSString *, NSError *))completion {
  [self copyMobileCountryCode:context completion:completion];
}

- (void)copyMobileSubscriberNetworkCode:(id)context completion:(void (^)(NSString *, NSError *))completion {
  [self copyMobileNetworkCode:context completion:completion];
}

- (void)copyMobileSubscriberIsoCountryCode:(NSString *)mcc completion:(void (^)(NSString *, NSError *))completion {
  (void)mcc;
  dispatch_async(gStateQueue, ^{
    if (completion) completion(cstr_to_ns(gState.sim.iso_country, @"us"), nil);
  });
}

- (void)copySIMIdentity:(id)context completion:(void (^)(NSString *, NSError *))completion {
  (void)context;
  if (completion) completion(kSyntheticIccid, nil);
}

- (void)getPhoneNumber:(id)context completion:(void (^)(id, NSError *))completion {
  (void)context;
  if (completion) completion(nil, enotsup_error(@"Phone number unavailable"));
}

- (void)getPhoneNumberWithCompletion:(id)context completion:(void (^)(id, NSError *))completion {
  [self getPhoneNumber:context completion:completion];
}

- (void)copyCarrierBundleValue:(id)context
                           key:(NSString *)key
                    bundleType:(id)bundleType
                    completion:(void (^)(id, NSError *))completion {
  (void)context;
  (void)bundleType;
  if (completion) completion(default_carrier_bundle_value(key), nil);
}

- (void)copyCarrierBundleValue:(id)context
                  keyHierarchy:(NSArray<NSString *> *)hierarchy
                    bundleType:(id)bundleType
                    completion:(void (^)(id, NSError *))completion {
  (void)context;
  (void)bundleType;
  NSString *leaf = hierarchy.lastObject;
  if (completion) completion(default_carrier_bundle_value(leaf), nil);
}

- (void)copyCarrierBundleValueWithDefault:(id)context
                                      key:(NSString *)key
                               bundleType:(id)bundleType
                               completion:(void (^)(id, NSError *))completion {
  [self copyCarrierBundleValue:context key:key bundleType:bundleType completion:completion];
}

- (void)copyCarrierBundleValueWithDefault:(id)context
                             keyHierarchy:(NSArray<NSString *> *)hierarchy
                               bundleType:(id)bundleType
                               completion:(void (^)(id, NSError *))completion {
  [self copyCarrierBundleValue:context keyHierarchy:hierarchy bundleType:bundleType completion:completion];
}

// Dynamic fallback: logs any unimplemented CTXPCServiceInterface selector and safely invokes
// trailing reply blocks with ENOTSUP/zeroed args so clients never hang.
- (BOOL)respondsToSelector:(SEL)aSelector {
  if ([super respondsToSelector:aSelector]) return YES;
  if (self.serviceProtocol) {
    struct objc_method_description d = find_protocol_method(self.serviceProtocol, aSelector);
    if (d.name != NULL) return YES;
  }
  return NO;
}

- (NSMethodSignature *)methodSignatureForSelector:(SEL)aSelector {
  NSMethodSignature *sig = [super methodSignatureForSelector:aSelector];
  if (sig) return sig;
  if (self.serviceProtocol) {
    struct objc_method_description d = find_protocol_method(self.serviceProtocol, aSelector);
    if (d.types) return [NSMethodSignature signatureWithObjCTypes:d.types];
  }
  return nil;
}

// Safely invokes an arbitrary NSXPC completion block using its exact runtime _Block_signature
// (so we never mismatch argument count or register types and never leave x2/x3/x4 uninitialized).
static void invoke_unhandled_reply_block(id rawBlock, NSString *selName) {
  if (!rawBlock) return;
  const char *bsig = _Block_signature ? _Block_signature((__bridge void *)rawBlock) : NULL;
  if (!bsig || !bsig[0]) {
    NSLog(@"idroid-telephonyd: no _Block_signature for %@; skipping reply to avoid ABI mismatch", selName);
    return;
  }
  NSMethodSignature *ms = nil;
  @try {
    ms = [NSMethodSignature signatureWithObjCTypes:bsig];
  } @catch (NSException *ex) {
    (void)ex;
    NSLog(@"idroid-telephonyd: invalid block signature '%s' for %@", bsig, selName);
    return;
  }
  if (!ms || ms.numberOfArguments < 1) return;

  NSUInteger nargs = ms.numberOfArguments - 1; // index 0 is the block itself (@?)
  if (nargs > 4) {
    NSLog(@"idroid-telephonyd: %@ reply block has %lu args ('%s'); skipping",
          selName, (unsigned long)nargs, bsig);
    return;
  }
  for (NSUInteger i = 1; i <= nargs; i++) {
    const char *t = [ms getArgumentTypeAtIndex:i];
    if (!t || t[0] == '{' || t[0] == '(' || t[0] == '[' || t[0] == 'f' || t[0] == 'd') {
      NSLog(@"idroid-telephonyd: %@ reply block has non-integer arg %lu ('%s'); skipping",
            selName, (unsigned long)i, t ? t : "");
      return;
    }
  }

  BOOL lastIsObj = NO;
  if (nargs >= 1) {
    const char *lt = [ms getArgumentTypeAtIndex:nargs];
    lastIsObj = (lt && lt[0] == '@' && lt[1] != '?');
  }
  NSError *err = lastIsObj ? enotsup_error(selName) : nil;

  // All casts invoke via ObjC block syntax so clang emits arm64e PAC-authenticated calls.
  switch (nargs) {
    case 0: {
      void (^r0)(void) = (void (^)(void))rawBlock;
      r0();
      break;
    }
    case 1: {
      if (lastIsObj) {
        void (^r1)(id) = (void (^)(id))rawBlock;
        r1(err);
      } else {
        void (^r1)(uintptr_t) = (void (^)(uintptr_t))rawBlock;
        r1(0);
      }
      break;
    }
    case 2: {
      if (lastIsObj) {
        void (^r2)(uintptr_t, id) = (void (^)(uintptr_t, id))rawBlock;
        r2(0, err);
      } else {
        void (^r2)(uintptr_t, uintptr_t) = (void (^)(uintptr_t, uintptr_t))rawBlock;
        r2(0, 0);
      }
      break;
    }
    case 3: {
      if (lastIsObj) {
        void (^r3)(uintptr_t, uintptr_t, id) = (void (^)(uintptr_t, uintptr_t, id))rawBlock;
        r3(0, 0, err);
      } else {
        void (^r3)(uintptr_t, uintptr_t, uintptr_t) =
            (void (^)(uintptr_t, uintptr_t, uintptr_t))rawBlock;
        r3(0, 0, 0);
      }
      break;
    }
    case 4: {
      if (lastIsObj) {
        void (^r4)(uintptr_t, uintptr_t, uintptr_t, id) =
            (void (^)(uintptr_t, uintptr_t, uintptr_t, id))rawBlock;
        r4(0, 0, 0, err);
      } else {
        void (^r4)(uintptr_t, uintptr_t, uintptr_t, uintptr_t) =
            (void (^)(uintptr_t, uintptr_t, uintptr_t, uintptr_t))rawBlock;
        r4(0, 0, 0, 0);
      }
      break;
    }
    default:
      break;
  }
}

- (void)forwardInvocation:(NSInvocation *)anInvocation {
  NSString *selName = NSStringFromSelector(anInvocation.selector);
  static NSMutableSet<NSString *> *loggedSels;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    loggedSels = [NSMutableSet set];
  });
  @synchronized(loggedSels) {
    if (![loggedSels containsObject:selName]) {
      [loggedSels addObject:selName];
      NSLog(@"idroid-telephonyd: UNHANDLED CTXPC selector: %@", selName);
    }
  }

  NSMethodSignature *sig = anInvocation.methodSignature;
  NSUInteger argc = sig.numberOfArguments;
  if (argc >= 3) {
    const char *lastType = [sig getArgumentTypeAtIndex:argc - 1];
    if (lastType && lastType[0] == '@' && lastType[1] == '?') {
      __unsafe_unretained id rawBlock = nil;
      [anInvocation getArgument:&rawBlock atIndex:(NSInteger)(argc - 1)];
      invoke_unhandled_reply_block(rawBlock, selName);
    }
  }
}

// NSXPCListenerDelegate
- (BOOL)listener:(IDroidXPCListener *)listener shouldAcceptNewConnection:(IDroidXPCConnection *)conn {
  (void)listener;
  Class ifaceCls = NSClassFromString(@"NSXPCInterface");
  if (self.serviceProtocol && ifaceCls) {
    conn.exportedInterface = [ifaceCls interfaceWithProtocol:self.serviceProtocol];
  }
  conn.exportedObject = self;
  if (self.delegateProtocol && ifaceCls) {
    conn.remoteObjectInterface = [ifaceCls interfaceWithProtocol:self.delegateProtocol];
  }

  __weak IDroidXPCConnection *weakConn = conn;
  conn.invalidationHandler = ^{
    dispatch_async(gStateQueue, ^{
      IDroidXPCConnection *strong = weakConn;
      if (strong) [gClients removeObject:strong];
    });
  };
  conn.interruptionHandler = ^{
    dispatch_async(gStateQueue, ^{
      IDroidXPCConnection *strong = weakConn;
      if (strong) [gClients removeObject:strong];
    });
  };

  dispatch_async(gStateQueue, ^{
    [gClients addObject:conn];
    if (gState.has_snapshot) {
      id proxy = [conn remoteObjectProxyWithErrorHandler:^(NSError *err) {
        (void)err;
      }];
      send_status_to_proxy_locked(proxy, YES, YES, YES);
    }
  });
  [conn resume];
  NSLog(@"idroid-telephonyd: accepted CoreTelephony XPC client pid=%d", conn.processIdentifier);
  return YES;
}

@end

static IDroidCTXPCService *gServiceObj;

static void copy_json_str(NSDictionary *d, NSString *key, char *dst, size_t dstSize) {
  id v = d[key];
  if ([v isKindOfClass:[NSString class]]) {
    strlcpy(dst, [(NSString *)v UTF8String], dstSize);
  }
}

static void reset_state_unavailable_locked(void) {
  memset(&gState, 0, sizeof(gState));
  gState.sim.slot = 1;
  gState.bars = -1;
  gState.max_bars = 4;
  strlcpy(gState.sim.iso_country, "us", sizeof(gState.sim.iso_country));
  strlcpy(gState.network_type, "NONE", sizeof(gState.network_type));
}

void idroid_ct_xpc_init(void) {
  gStateQueue = dispatch_queue_create("dev.idroid.telephonyd.ct", DISPATCH_QUEUE_SERIAL);
  gStatusPublishQueue = dispatch_queue_create("dev.idroid.telephonyd.sysstatus", DISPATCH_QUEUE_SERIAL);
  gSimUUID = [[NSUUID alloc] initWithUUIDString:@"D27A0001-0001-4000-8000-000000000001"];
  gClients = [NSMutableSet set];

  // Start unavailable until Android sends an authorized status snapshot so permission-denied
  // launches never report a ready SIM or active mobile data.
  reset_state_unavailable_locked();

  gCTHandle = dlopen("/System/Library/Frameworks/CoreTelephony.framework/CoreTelephony", RTLD_NOW);
  NSLog(@"idroid-telephonyd: CT consts regHome='%@' simReady='%@'",
        ct_const("kCTRegistrationStatusRegisteredHome", @"(fallback)"),
        ct_const("kCTSIMSupportSIMStatusReady", @"(fallback)"));
  // Load SystemStatus framework and probe local serviceState enum descriptions synchronously
  // (no XPC), then initialize the XPC publisher/observer on gStatusPublishQueue so gStateQueue
  // never blocks on SystemStatus XPC during SpringBoard startup.
  void *stHandle = dlopen("/System/Library/PrivateFrameworks/SystemStatus.framework/SystemStatus", RTLD_LAZY);
  probe_system_status_service_states(stHandle);
  dispatch_async(gStatusPublishQueue, ^{
    init_system_status_publisher();
    dispatch_async(gStateQueue, ^{
      if (gState.has_snapshot) push_system_status_locked(NO);
    });
  });

  gServiceObj = [IDroidCTXPCService new];
  gServiceObj.serviceProtocol = NSProtocolFromString(@"CTXPCServiceInterface");
  gServiceObj.delegateProtocol = NSProtocolFromString(@"CoreTelephonyClientDelegateProxyInterface");
  NSLog(@"idroid-telephonyd: CTXPCServiceInterface=%p delegateProtocol=%p",
        gServiceObj.serviceProtocol, gServiceObj.delegateProtocol);

  Class listenerCls = NSClassFromString(@"NSXPCListener");
  if (!listenerCls) {
    NSLog(@"idroid-telephonyd: NSXPCListener class unavailable");
    return;
  }
  gCTListener = [[listenerCls alloc] initWithMachServiceName:@"com.apple.commcenter.coretelephony.xpc"];
  gCTListener.delegate = gServiceObj;
  [gCTListener resume];
  NSLog(@"idroid-telephonyd: listening on com.apple.commcenter.coretelephony.xpc");
}

void idroid_ct_xpc_on_disconnect(void) {
  dispatch_async(gStateQueue, ^{
    if (!gState.has_snapshot && !gState.sim.present && !gState.in_service) return;
    reset_state_unavailable_locked();
    gState.has_snapshot = true;
    push_system_status_locked(YES);
    broadcast_status_locked(YES, YES, YES);
  });
}

void idroid_ct_xpc_handle_frame(uint16_t type, uint16_t flags, const uint8_t *payload, uint32_t length) {
  (void)flags;
  if (!payload || length == 0) return;
  NSData *data = [NSData dataWithBytes:payload length:length];
  NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  if (![json isKindOfClass:[NSDictionary class]]) return;

  dispatch_async(gStateQueue, ^{
    gState.has_snapshot = true;
    BOOL simChg = NO, sigChg = NO, dataChg = NO;

    if (type == IDTL_MSG_SIM_STATE) {
      gState.sim.present = [json[@"present"] boolValue];
      gState.sim.ready = [json[@"ready"] boolValue];
      gState.sim.data_ready = [json[@"dataReady"] boolValue];
      gState.sim.slot = [json[@"slot"] intValue] ?: 1;
      copy_json_str(json, @"carrierName", gState.sim.carrier_name, sizeof(gState.sim.carrier_name));
      copy_json_str(json, @"operatorName", gState.sim.operator_name, sizeof(gState.sim.operator_name));
      copy_json_str(json, @"mcc", gState.sim.mcc, sizeof(gState.sim.mcc));
      copy_json_str(json, @"mnc", gState.sim.mnc, sizeof(gState.sim.mnc));
      copy_json_str(json, @"isoCountry", gState.sim.iso_country, sizeof(gState.sim.iso_country));
      simChg = YES;
      NSLog(@"idroid-telephonyd: SIM present=%d ready=%d carrier='%s' mcc=%s mnc=%s",
            gState.sim.present, gState.sim.ready, gState.sim.carrier_name,
            gState.sim.mcc, gState.sim.mnc);
    } else if (type == IDTL_MSG_SIGNAL_STATE) {
      id barsVal = json[@"bars"];
      gState.bars = [barsVal isKindOfClass:[NSNumber class]] ? [barsVal intValue] : -1;
      gState.max_bars = [json[@"maxBars"] intValue] ?: 4;
      gState.dbm = [json[@"dbm"] intValue];
      gState.airplane_mode = [json[@"airplaneMode"] boolValue];
      bool rawEmergency = [json[@"emergencyOnly"] boolValue];
      bool rawInService = [json[@"inService"] boolValue];
      if (gState.airplane_mode) {
        gState.emergency_only = false;
        gState.in_service = false;
      } else if (rawEmergency) {
        gState.emergency_only = true;
        gState.in_service = false;
      } else {
        gState.emergency_only = false;
        gState.in_service = rawInService;
      }
      gState.roaming = gState.in_service && [json[@"roaming"] boolValue];
      sigChg = YES;
    } else if (type == IDTL_MSG_DATA_STATUS) {
      gState.data_attached = [json[@"attached"] boolValue];
      gState.cellular_data_possible = [json[@"cellularDataPossible"] boolValue];
      gState.mobile_data_enabled = [json[@"mobileDataEnabled"] boolValue];
      gState.roaming = gState.in_service && [json[@"roaming"] boolValue];
      gState.android_net_type = [json[@"androidNetworkType"] intValue];
      gState.override_net_type = [json[@"overrideNetworkType"] intValue];
      copy_json_str(json, @"networkType", gState.network_type, sizeof(gState.network_type));
      dataChg = YES;
    }

    push_system_status_locked(NO);
    broadcast_status_locked(simChg, sigChg, dataChg);
  });
}
