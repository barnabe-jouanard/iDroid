// SPDX-License-Identifier: GPL-3.0-or-later

#ifndef IDROID_TELEPHONY_PROTOCOL_H
#define IDROID_TELEPHONY_PROTOCOL_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Synthetic device node exposed by ikernel (kernel/bsd.cpp), bridged to Android's
// <home>/telephony.sock with SO_PEERCRED UID verification.
#define IDTL_DEVICE_PATH "/dev/idroid-telephony"

// Little-endian wire magic 'IDTL'.
#define IDTL_MAGIC 0x4C544449u
#define IDTL_PROTOCOL_VERSION 1u
#define IDTL_MAX_PAYLOAD (256u * 1024u)

// Domain masks (type & 0xFF00).
#define IDTL_DOMAIN_MASK 0xFF00u
#define IDTL_DOMAIN_SESSION 0x0000u
#define IDTL_DOMAIN_STATUS 0x0100u

// Length-prefixed frame header on telephony.sock (12 bytes, little-endian).
// All payloads in v1 are UTF-8 JSON objects.
struct __attribute__((packed)) idtl_header {
  uint32_t magic;   // IDTL_MAGIC
  uint16_t type;    // enum idtl_msg_type
  uint16_t flags;   // reserved (0 in v1)
  uint32_t length;  // payload length in bytes (<= IDTL_MAX_PAYLOAD)
};

_Static_assert(sizeof(struct idtl_header) == 12, "idtl_header must be 12 bytes");

enum idtl_msg_type {
  // 0x00xx: Session / control
  IDTL_MSG_HELLO = 0x0001,            // Guest -> Host: {"version":1,"capabilities":["status"]}
  IDTL_MSG_REQUEST_SNAPSHOT = 0x0002, // Guest -> Host: {}

  // 0x01xx: Cellular status (Host -> Guest; never carries real subscriber phone numbers or ICCIDs)
  // SIM_STATE: {"present":bool,"ready":bool,"slot":1,"dataReady":bool,
  //   "carrierName":"...","operatorName":"...","mcc":"...","mnc":"...","isoCountry":"..."}
  IDTL_MSG_SIM_STATE = 0x0101,
  // SIGNAL_STATE: {"bars":-1..4,"maxBars":4,"dbm":-95,"inService":bool,"emergencyOnly":bool,
  //   "roaming":bool,"airplaneMode":bool}  (bars = -1 when unknown, 0..4 when measured)
  IDTL_MSG_SIGNAL_STATE = 0x0102,
  // DATA_STATUS: {"attached":bool,"cellularDataPossible":bool,"mobileDataEnabled":bool,
  //   "networkType":"5G+"|"5G"|"LTE"|"4G"|"3G"|"E"|"GPRS"|"NONE",
  //   "androidNetworkType":int,"overrideNetworkType":int,"roaming":bool}
  IDTL_MSG_DATA_STATUS = 0x0103,
};

// Sends a framed message to the Android host over /dev/idroid-telephony.
bool idroid_telephony_send_frame(uint16_t type, uint16_t flags, const void *payload, uint32_t length);
bool idroid_telephony_send_json(uint16_t type, const char *utf8_json);

// Current SIM status snapshot maintained by ct_xpc_service.m (read-only for other modules).
struct idtl_sim_state {
  bool present;
  bool ready;
  bool data_ready;
  int slot;
  char carrier_name[128];
  char operator_name[128];
  char mcc[16];
  char mnc[16];
  char iso_country[16];
};

void idroid_telephony_get_sim_state(struct idtl_sim_state *out);

struct idtl_cell_state {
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
};

void idroid_telephony_get_cell_state(struct idtl_cell_state *out);

// Internal hooks for CoreTelephony status XPC modules (ct_xpc_service.m & ct_status_xpc.m).
void idroid_ct_xpc_init(void);
void idroid_ct_xpc_handle_frame(uint16_t type, uint16_t flags, const uint8_t *payload, uint32_t length);
void idroid_ct_xpc_on_disconnect(void);
void idroid_ct_status_xpc_init(void);

#ifdef __cplusplus
}
#endif

#endif  // IDROID_TELEPHONY_PROTOCOL_H
