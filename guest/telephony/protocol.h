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
#define IDTL_DOMAIN_CALL 0x0300u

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
  IDTL_MSG_HELLO = 0x0001,            // Guest -> Host: {"version":1,"capabilities":["status","calls"]}
  IDTL_MSG_REQUEST_SNAPSHOT = 0x0002, // Guest -> Host: {}

  // 0x01xx: Cellular status (Host -> Guest)
  // SIM_STATE: {"present":bool,"ready":bool,"slot":1,"voiceReady":bool,"dataReady":bool,
  //   "carrierName":"...","operatorName":"...","mcc":"...","mnc":"...",
  //   "isoCountry":"...","phoneNumber":"...","iccid":"..."}
  IDTL_MSG_SIM_STATE = 0x0101,
  // SIGNAL_STATE: {"bars":0..4,"maxBars":4,"dbm":-95,"inService":bool,"emergencyOnly":bool,
  //   "roaming":bool,"airplaneMode":bool}
  IDTL_MSG_SIGNAL_STATE = 0x0102,
  // DATA_STATUS: {"attached":bool,"cellularDataPossible":bool,
  //   "networkType":"5G+"|"5G"|"LTE"|"4G"|"3G"|"E"|"GPRS"|"NONE",
  //   "androidNetworkType":int,"overrideNetworkType":int,"roaming":bool}
  IDTL_MSG_DATA_STATUS = 0x0103,

  // 0x03xx: Voice calls (Bidirectional, shared with CallKit module)
  // Host -> Guest:
  // CALL_SNAPSHOT: {"calls":[{"uuid":"...","handle":"...","displayName":"...",
  //   "direction":"incoming"|"outgoing","state":"ringing"|"dialing"|"active"|"holding"|"disconnected",
  //   "connectedAtMs":int64}]}
  IDTL_MSG_CALL_SNAPSHOT = 0x0300,
  // CALL_INCOMING: {"uuid":"...","handle":"...","displayName":"...","hasVideo":false}
  IDTL_MSG_CALL_INCOMING = 0x0301,
  // CALL_STATE: {"uuid":"...","state":"dialing"|"ringing"|"active"|"holding"|"disconnected",
  //   "handle":"...","displayName":"...","cause":int,
  //   "reason":"remote"|"local"|"unanswered"|"declined"|"failed"}
  IDTL_MSG_CALL_STATE = 0x0302,
  // AUDIO_ENDPOINTS: {"muted":bool,"activeId":"...","endpoints":[
  //   {"id":"...","name":"...","type":"earpiece"|"speaker"|"bluetooth"|"wired"}]}
  IDTL_MSG_AUDIO_ENDPOINTS = 0x0303,

  // Guest -> Host:
  // CALL_DIAL: {"uuid":"...","handle":"...","displayName":"..."}
  IDTL_MSG_CALL_DIAL = 0x0310,
  // CALL_ANSWER: {"uuid":"..."}
  IDTL_MSG_CALL_ANSWER = 0x0311,
  // CALL_REJECT: {"uuid":"..."}
  IDTL_MSG_CALL_REJECT = 0x0312,
  // CALL_END: {"uuid":"..."}
  IDTL_MSG_CALL_END = 0x0313,
  // CALL_HOLD: {"uuid":"...","held":bool}
  IDTL_MSG_CALL_HOLD = 0x0314,
  // CALL_MUTE: {"uuid":"...","muted":bool}
  IDTL_MSG_CALL_MUTE = 0x0315,
  // CALL_DTMF: {"uuid":"...","digit":"0".."9"|"*"|"#","start":bool}
  IDTL_MSG_CALL_DTMF = 0x0316,
  // CALL_SET_AUDIO_ENDPOINT: {"endpointId":"...","type":"earpiece"|"speaker"|"bluetooth"|"wired"}
  IDTL_MSG_CALL_SET_AUDIO_ENDPOINT = 0x0317,
  // CALL_SILENCE_RINGER: {"uuid":"..."}
  IDTL_MSG_CALL_SILENCE_RINGER = 0x0318,
};

// Shared send callback implemented by idroid-telephonyd.m.
typedef bool (*idtl_send_fn)(uint16_t type, uint16_t flags, const void *payload, uint32_t length);

// Sends a framed message to the Android host over /dev/idroid-telephony.
bool idroid_telephony_send_frame(uint16_t type, uint16_t flags, const void *payload, uint32_t length);
bool idroid_telephony_send_json(uint16_t type, const char *utf8_json);

// Current SIM snapshot maintained by ct_xpc_service.m (read-only for other modules).
struct idtl_sim_state {
  bool present;
  bool ready;
  bool voice_ready;
  bool data_ready;
  int slot;
  char carrier_name[128];
  char operator_name[128];
  char mcc[16];
  char mnc[16];
  char iso_country[16];
  char phone_number[64];
  char iccid[32];
};

void idroid_telephony_get_sim_state(struct idtl_sim_state *out);

struct idtl_cell_state {
  int bars;
  int max_bars;
  int dbm;
  bool in_service;
  bool emergency_only;
  bool roaming;
  bool airplane_mode;
  bool data_attached;
  bool cellular_data_possible;
  char network_type[32];
};

void idroid_telephony_get_cell_state(struct idtl_cell_state *out);

// CallKit module hooks implemented by ct_callkit.m (linked into idroid-telephonyd).
void idroid_callkit_init(idtl_send_fn send_fn);
void idroid_callkit_handle_frame(uint16_t type, uint16_t flags, const uint8_t *payload, uint32_t length);
void idroid_callkit_on_disconnect(void);

// Internal hooks for CoreTelephony status XPC modules (ct_xpc_service.m & ct_status_xpc.m).
void idroid_ct_xpc_init(void);
void idroid_ct_xpc_handle_frame(uint16_t type, uint16_t flags, const uint8_t *payload, uint32_t length);
void idroid_ct_status_xpc_init(void);

#ifdef __cplusplus
}
#endif

#endif  // IDROID_TELEPHONY_PROTOCOL_H
