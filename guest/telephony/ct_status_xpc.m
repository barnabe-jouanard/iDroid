// SPDX-License-Identifier: GPL-3.0-or-later

// Raw XPC status listener for com.apple.commcenter.xpc (CTServerConnection).
//
// Answers read-only cellular data, registration, SIM, and carrier status queries used by
// SpringBoard and Control Center (such as the Cellular Data button state) from the live
// Android cellular snapshot maintained by ct_xpc_service.m.
//
// Private interface assumptions (verified on iOS 27.2.1 / 24B156):
//   - Mach service name: "com.apple.commcenter.xpc" (libxpc dictionary messages keyed by
//     "kRequest", returning a reply dictionary via xpc_dictionary_create_reply).
//   - Request/reply keys handled here are the read-only status probes observed from
//     SpringBoard / Control Center: kPacketGetProperty (kCellularDataEnabled/Capable/etc.),
//     kRegistrationGetProperty, kRegistrationProviderName, kGetDataStatus,
//     kSubscriberGetSimState, kSubscriberGetDualSimCapability, kSubscriberGetProperty,
//     kCarrierSettingsIsUimRequired, and kPacketSetPropertyWithReply.
//   - Unknown kRequest names are logged once and answered with kError=0 so future firmware
//     probes do not stall callers. Subscriber identifiers (ICCID) are strictly synthetic
//     and phone numbers are never exposed.
#import <Foundation/Foundation.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <xpc/xpc.h>

#include "protocol.h"

// xpc_connection_create_mach_service exists in iOS libxpc at runtime (see guest/dns/idroid-dns.c)
// but is marked unavailable in the public iOS SDK headers.
extern xpc_connection_t idroid_xpc_mach_listener(const char *name, dispatch_queue_t targetq, uint64_t flags)
    __asm__("_xpc_connection_create_mach_service");

static const char kSyntheticIccid[] = "89000000000000000001";

static dispatch_queue_t gStatusQueue;
static xpc_connection_t gCommCenterListener;

static const char *registration_status_str(const struct idtl_cell_state *cell) {
  if (cell->airplane_mode) return "kCTRegistrationStatusNotRegistered";
  if (cell->emergency_only) return "kCTRegistrationStatusEmergencyOnly";
  if (cell->in_service) {
    return cell->roaming ? "kCTRegistrationStatusRegisteredRoaming"
                         : "kCTRegistrationStatusRegisteredHome";
  }
  return "kCTRegistrationStatusNotRegistered";
}

static void handle_registration_get_property(xpc_object_t reply) {
  struct idtl_sim_state sim;
  struct idtl_cell_state cell;
  idroid_telephony_get_sim_state(&sim);
  idroid_telephony_get_cell_state(&cell);

  const char *status = registration_status_str(&cell);
  bool dataAttached = !cell.airplane_mode && cell.in_service && cell.mobile_data_enabled && cell.data_attached;
  int displayBars = (cell.in_service && cell.bars >= 0) ? cell.bars : 0;

  xpc_dictionary_set_string(reply, "kRegistrationStatus", status);
  xpc_dictionary_set_string(reply, "kRegistrationDisplayStatus", status);
  xpc_dictionary_set_string(reply, "kRegistrationOperatorName",
                            sim.operator_name[0] ? sim.operator_name : sim.carrier_name);
  xpc_dictionary_set_string(reply, "kRegistrationProviderName",
                            sim.carrier_name[0] ? sim.carrier_name : sim.operator_name);
  xpc_dictionary_set_string(reply, "kRegistrationMCC", sim.mcc[0] ? sim.mcc : "310");
  xpc_dictionary_set_string(reply, "kRegistrationMNC", sim.mnc[0] ? sim.mnc : "410");
  xpc_dictionary_set_string(reply, "kRegistrationISOForMCC",
                            sim.iso_country[0] ? sim.iso_country : "us");
  xpc_dictionary_set_bool(reply, "kRegistrationEmergencyCallBackMode", false);
  xpc_dictionary_set_string(reply, "kRegistrationRAT", dataAttached ? cell.network_type : "NONE");
  xpc_dictionary_set_bool(reply, "kRegistrationIsDataAttached", dataAttached);
  xpc_dictionary_set_bool(reply, "kRegistrationIsInHomeCountry", !cell.roaming);
  xpc_dictionary_set_int64(reply, "kRegistrationSignalStrengthDisplayValue", displayBars);
  xpc_dictionary_set_int64(reply, "kRegistrationSignalStrengthMaxDisplayValue", cell.max_bars);
}

static void handle_commcenter_xpc_message(xpc_connection_t peer, xpc_object_t msg) {
  if (xpc_get_type(msg) != XPC_TYPE_DICTIONARY) return;
  const char *reqName = xpc_dictionary_get_string(msg, "kRequest");
  xpc_object_t reply = xpc_dictionary_create_reply(msg);
  if (!reply) return;

  if (reqName) {
    if (!strcmp(reqName, "kPacketGetProperty")) {
      struct idtl_sim_state sim;
      struct idtl_cell_state cell;
      idroid_telephony_get_sim_state(&sim);
      idroid_telephony_get_cell_state(&cell);
      bool dataEnabled = !cell.airplane_mode && cell.in_service && cell.mobile_data_enabled;
      xpc_dictionary_set_bool(reply, "kCellularDataEnabled", dataEnabled);
      xpc_dictionary_set_bool(reply, "kCellularDataCapable", sim.present && sim.ready);
      xpc_dictionary_set_bool(reply, "kCellularDataDisallow", false);
      xpc_dictionary_set_bool(reply, "kCellularDataHideIndicator", false);
      xpc_dictionary_set_bool(reply, "kCellularDataHideRatIndicator", false);
      xpc_dictionary_set_bool(reply, "kAirplaneMode", cell.airplane_mode);
      xpc_dictionary_set_int64(reply, "kError", 0);
    } else if (!strcmp(reqName, "kRegistrationGetProperty") ||
               !strcmp(reqName, "kRegistrationProviderName")) {
      handle_registration_get_property(reply);
    } else if (!strcmp(reqName, "kGetDataStatus")) {
      struct idtl_cell_state cell;
      idroid_telephony_get_cell_state(&cell);
      bool dataActive = !cell.airplane_mode && cell.in_service && cell.mobile_data_enabled && cell.data_attached;
      xpc_dictionary_set_bool(reply, "kCTRegistrationDataAttached", dataActive);
      xpc_dictionary_set_bool(reply, "kCTRegistrationDataActive", dataActive);
      xpc_dictionary_set_string(reply, "kCTRegistrationRadioAccessTechnology",
                                dataActive ? cell.network_type : "NONE");
    } else if (!strcmp(reqName, "kSubscriberGetSimState")) {
      struct idtl_sim_state sim;
      idroid_telephony_get_sim_state(&sim);
      xpc_dictionary_set_string(reply, "kSubscriberSimState",
                                sim.ready ? "kCTSIMSupportSIMStatusReady"
                                          : "kCTSIMSupportSIMStatusNotInserted");
    } else if (!strcmp(reqName, "kSubscriberGetDualSimCapability")) {
      xpc_dictionary_set_int64(reply, "kSubscriberDualSimCapability", 1);
    } else if (!strcmp(reqName, "kSubscriberGetProperty")) {
      struct idtl_sim_state sim;
      idroid_telephony_get_sim_state(&sim);
      xpc_dictionary_set_string(reply, "kSubscriberMCC", sim.mcc[0] ? sim.mcc : "310");
      xpc_dictionary_set_string(reply, "kSubscriberMNC", sim.mnc[0] ? sim.mnc : "410");
      xpc_dictionary_set_string(reply, "kSubscriberICCID", kSyntheticIccid);
    } else if (!strcmp(reqName, "kCarrierSettingsIsUimRequired")) {
      xpc_dictionary_set_bool(reply, "kCarrierSettingsUimRequired", false);
      xpc_dictionary_set_int64(reply, "kError", 0);
    } else if (!strcmp(reqName, "kPacketSetPropertyWithReply")) {
      xpc_dictionary_set_int64(reply, "kError", 0);
    } else {
      static NSMutableSet<NSString *> *loggedReqs;
      static dispatch_once_t once;
      dispatch_once(&once, ^{
        loggedReqs = [NSMutableSet set];
      });
      NSString *rn = [NSString stringWithUTF8String:reqName];
      if (![loggedReqs containsObject:rn]) {
        [loggedReqs addObject:rn];
        NSLog(@"idroid-telephonyd: UNHANDLED com.apple.commcenter.xpc kRequest='%s'", reqName);
      }
      xpc_dictionary_set_int64(reply, "kError", 0);
    }
  } else {
    char *desc = xpc_copy_description(msg);
    NSLog(@"idroid-telephonyd: com.apple.commcenter.xpc dict without kRequest: %s",
          desc ? desc : "(null)");
    free(desc);
  }

  xpc_connection_send_message(peer, reply);
}

void idroid_ct_status_xpc_init(void) {
  gStatusQueue = dispatch_queue_create("dev.idroid.telephonyd.status", DISPATCH_QUEUE_SERIAL);
  gCommCenterListener = idroid_xpc_mach_listener(
      "com.apple.commcenter.xpc", gStatusQueue, XPC_CONNECTION_MACH_SERVICE_LISTENER);
  if (!gCommCenterListener) {
    NSLog(@"idroid-telephonyd: failed to create com.apple.commcenter.xpc listener");
    return;
  }

  xpc_connection_set_event_handler(gCommCenterListener, ^(xpc_object_t event) {
    if (xpc_get_type(event) != XPC_TYPE_CONNECTION) return;
    xpc_connection_t peer = (xpc_connection_t)event;
    xpc_connection_set_target_queue(peer, gStatusQueue);
    xpc_connection_set_event_handler(peer, ^(xpc_object_t msg) {
      if (xpc_get_type(msg) == XPC_TYPE_DICTIONARY) {
        @autoreleasepool {
          handle_commcenter_xpc_message(peer, msg);
        }
      }
    });
    xpc_connection_resume(peer);
  });
  xpc_connection_resume(gCommCenterListener);
  NSLog(@"idroid-telephonyd: listening on com.apple.commcenter.xpc");
}
