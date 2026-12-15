// SPDX-License-Identifier: GPL-3.0-or-later

// Native iOS CallKit provider bridge running inside idroid-telephonyd.
//
// Signed with application-identifier = com.apple.coretelephony and CallKit private
// provider entitlements, this module registers a CXProvider with unmodified Apple
// callservicesd (com.apple.callkit.callsourcehost) as the native telephony call source.
// Incoming and active calls therefore present through unmodified InCallService.app
// (full-screen / banner / Dynamic Island) and log to callhistoryd, while outgoing calls
// dialed from unmodified MobilePhone.app / Contacts / tel: URLs arrive here as
// CXStartCallAction and are forwarded over /dev/idroid-telephony to Android Telecom.
#import <CallKit/CallKit.h>
#import <Foundation/Foundation.h>
#include <dispatch/dispatch.h>
#include <os/log.h>
#include <string.h>
#include <xpc/xpc.h>

#import "ct_callkit.h"

extern xpc_connection_t idtl_xpc_mach_listener(const char *name, dispatch_queue_t q, uint64_t flags)
    __asm__("_xpc_connection_create_mach_service");

@interface IDroidCallRecord : NSObject
@property(nonatomic, strong) NSUUID *uuid;
@property(nonatomic, copy) NSString *handle;
@property(nonatomic, copy) NSString *displayName;
@property(nonatomic, copy) NSString *direction;  // "incoming" or "outgoing"
@property(nonatomic, copy) NSString *state;      // "ringing", "dialing", "active", "holding", "disconnected"
@property(nonatomic) BOOL startedConnecting;
@property(nonatomic) BOOL reportedConnected;
@property(nonatomic) BOOL held;
@property(nonatomic) BOOL muted;
@property(nonatomic) BOOL suppressAnswerSend;
@property(nonatomic) BOOL suppressHoldSend;
@property(nonatomic) BOOL suppressMuteSend;
@property(nonatomic) BOOL suppressEndSend;
@end

@implementation IDroidCallRecord
@end

@interface IDroidCallKitBridge : NSObject <CXProviderDelegate>
@property(nonatomic, strong) dispatch_queue_t queue;
@property(nonatomic, strong) CXProvider *provider;
@property(nonatomic, strong) CXCallController *callController;
@property(nonatomic, strong) NSMutableDictionary<NSUUID *, IDroidCallRecord *> *calls;
@property(nonatomic, copy) NSString *lastAudioEndpointsJson;
@property(nonatomic) BOOL voiceReady;
@end

static idtl_send_fn gSendFn = NULL;
static IDroidCallKitBridge *gBridge = nil;
static xpc_connection_t gAudioXpcListener = NULL;
static NSMutableArray *gAudioXpcPeers = nil;  // holds xpc_connection_t (bridged via __bridge_retained/id under ARC)

static void sendJsonDict(uint16_t type, NSDictionary *dict) {
  if (!dict) return;
  NSError *err = nil;
  NSData *data = [NSJSONSerialization dataWithJSONObject:dict options:0 error:&err];
  if (!data) {
    NSLog(@"idroid-telephonyd[callkit]: JSON encode failed for 0x%04x: %@", type, err);
    return;
  }
  if (gSendFn) {
    gSendFn(type, 0, data.bytes, (uint32_t)data.length);
  } else {
    idroid_telephony_send_frame(type, 0, data.bytes, (uint32_t)data.length);
  }
}

static NSDictionary *parseJsonObject(const uint8_t *payload, uint32_t length) {
  if (!payload || length == 0) return nil;
  NSData *data = [NSData dataWithBytes:payload length:length];
  id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  return [obj isKindOfClass:[NSDictionary class]] ? (NSDictionary *)obj : nil;
}

static NSString *nonEmptyString(id val) {
  if (![val isKindOfClass:[NSString class]]) return nil;
  NSString *s = (NSString *)val;
  return s.length > 0 ? s : nil;
}

static CXCallEndedReason mapEndedReason(NSString *reason) {
  if ([reason isEqualToString:@"unanswered"]) return CXCallEndedReasonUnanswered;
  if ([reason isEqualToString:@"declined"]) return CXCallEndedReasonDeclinedElsewhere;
  if ([reason isEqualToString:@"failed"]) return CXCallEndedReasonFailed;
  if ([reason isEqualToString:@"answeredElsewhere"]) return CXCallEndedReasonAnsweredElsewhere;
  return CXCallEndedReasonRemoteEnded;
}

static void pushAudioStateToPeer(xpc_connection_t peer) {
  if (!peer || !gBridge) return;
  xpc_object_t msg = xpc_dictionary_create(NULL, NULL, 0);
  xpc_dictionary_set_string(msg, "event", "state");
  xpc_dictionary_set_bool(msg, "voiceReady", gBridge.voiceReady);
  if (gBridge.lastAudioEndpointsJson.length > 0) {
    xpc_dictionary_set_string(msg, "audioEndpoints", gBridge.lastAudioEndpointsJson.UTF8String);
  }
  xpc_connection_send_message(peer, msg);
}

static void broadcastAudioStateToShims(void) {
  if (!gBridge) return;
  for (id peerObj in [gAudioXpcPeers copy]) {
    xpc_connection_t peer = (xpc_connection_t)peerObj;
    pushAudioStateToPeer(peer);
  }
}

static void startAudioRouteXpcServer(dispatch_queue_t queue) {
  gAudioXpcPeers = [NSMutableArray array];
  gAudioXpcListener = idtl_xpc_mach_listener(IDTL_AUDIO_ROUTE_SERVICE, queue, XPC_CONNECTION_MACH_SERVICE_LISTENER);
  if (!gAudioXpcListener) {
    NSLog(@"idroid-telephonyd[callkit]: failed to listen on %s", IDTL_AUDIO_ROUTE_SERVICE);
    return;
  }
  xpc_connection_set_event_handler(gAudioXpcListener, ^(xpc_object_t peerObj) {
    if (xpc_get_type(peerObj) != XPC_TYPE_CONNECTION) return;
    xpc_connection_t peer = (xpc_connection_t)peerObj;
    [gAudioXpcPeers addObject:(id)peer];
    xpc_connection_set_target_queue(peer, queue);
    xpc_connection_set_event_handler(peer, ^(xpc_object_t req) {
      xpc_type_t t = xpc_get_type(req);
      if (t == XPC_TYPE_ERROR) {
        [gAudioXpcPeers removeObject:(id)peer];
        xpc_connection_cancel(peer);
        return;
      }
      if (t != XPC_TYPE_DICTIONARY) return;
      const char *cmd = xpc_dictionary_get_string(req, "cmd");
      if (!cmd) return;
      if (strcmp(cmd, "query_state") == 0) {
        xpc_object_t reply = xpc_dictionary_create_reply(req);
        if (reply) {
          xpc_dictionary_set_bool(reply, "voiceReady", gBridge.voiceReady);
          if (gBridge.lastAudioEndpointsJson.length > 0) {
            xpc_dictionary_set_string(reply, "audioEndpoints", gBridge.lastAudioEndpointsJson.UTF8String);
          }
          xpc_connection_send_message(peer, reply);
        }
        pushAudioStateToPeer(peer);
      } else if (strcmp(cmd, "pick_route") == 0) {
        const char *endpointId = xpc_dictionary_get_string(req, "endpointId");
        const char *routeType = xpc_dictionary_get_string(req, "type");
        NSMutableDictionary *body = [NSMutableDictionary dictionary];
        if (endpointId && *endpointId) body[@"endpointId"] = @(endpointId);
        if (routeType && *routeType) body[@"type"] = @(routeType);
        NSLog(@"idroid-telephonyd[callkit]: shim pick_route id=%s type=%s",
              endpointId ? endpointId : "", routeType ? routeType : "");
        sendJsonDict(IDTL_MSG_CALL_SET_AUDIO_ENDPOINT, body);
      } else if (strcmp(cmd, "set_mute") == 0) {
        BOOL muted = xpc_dictionary_get_bool(req, "muted");
        NSUUID *activeUuid = nil;
        for (NSUUID *u in gBridge.calls) {
          IDroidCallRecord *rec = gBridge.calls[u];
          if ([rec.state isEqualToString:@"active"] || [rec.state isEqualToString:@"dialing"] ||
              [rec.state isEqualToString:@"holding"]) {
            activeUuid = u;
            break;
          }
        }
        NSMutableDictionary *body = [NSMutableDictionary dictionaryWithObject:@(muted) forKey:@"muted"];
        if (activeUuid) body[@"uuid"] = activeUuid.UUIDString;
        sendJsonDict(IDTL_MSG_CALL_MUTE, body);
      }
    });
    xpc_connection_resume(peer);
    pushAudioStateToPeer(peer);
  });
  xpc_connection_resume(gAudioXpcListener);
  NSLog(@"idroid-telephonyd[callkit]: listening on %s", IDTL_AUDIO_ROUTE_SERVICE);
}

@implementation IDroidCallKitBridge

- (instancetype)init {
  self = [super init];
  if (!self) return nil;
  _queue = dispatch_queue_create("dev.idroid.telephony.callkit", DISPATCH_QUEUE_SERIAL);
  _calls = [NSMutableDictionary dictionary];

  struct idtl_sim_state sim;
  idroid_telephony_get_sim_state(&sim);
  _voiceReady = sim.voice_ready || sim.ready || sim.present;

  CXProviderConfiguration *cfg = [[CXProviderConfiguration alloc] init];
  cfg.supportsVideo = NO;
  cfg.maximumCallGroups = 2;
  cfg.maximumCallsPerCallGroup = 5;
  cfg.supportedHandleTypes = [NSSet setWithObject:@(CXHandleTypePhoneNumber)];
  cfg.includesCallsInRecents = YES;
  // Set localizedName defensively on builds that still expose the writable property.
  if ([cfg respondsToSelector:@selector(setLocalizedName:)]) {
    @try {
      [cfg setValue:@"Phone" forKey:@"localizedName"];
    } @catch (NSException *ignored) {
    }
  }

  _provider = [[CXProvider alloc] initWithConfiguration:cfg];
  [_provider setDelegate:self queue:_queue];
  _callController = [[CXCallController alloc] initWithQueue:_queue];

  startAudioRouteXpcServer(_queue);
  NSLog(@"idroid-telephonyd[callkit]: CXProvider registered (voiceReady=%d)", _voiceReady ? 1 : 0);
  return self;
}

- (CXCallUpdate *)callUpdateForHandle:(NSString *)handle displayName:(NSString *)displayName hasVideo:(BOOL)hasVideo {
  CXCallUpdate *update = [[CXCallUpdate alloc] init];
  NSString *num = handle.length > 0 ? handle : @"Unknown";
  update.remoteHandle = [[CXHandle alloc] initWithType:CXHandleTypePhoneNumber value:num];
  if (displayName.length > 0 && ![displayName isEqualToString:num]) {
    update.localizedCallerName = displayName;
  }
  update.hasVideo = hasVideo;
  update.supportsHolding = YES;
  update.supportsDTMF = YES;
  update.supportsGrouping = NO;
  update.supportsUngrouping = NO;
  return update;
}

- (void)handleIncomingCall:(NSDictionary *)json {
  NSString *uuidStr = nonEmptyString(json[@"uuid"]);
  NSUUID *uuid = uuidStr ? [[NSUUID alloc] initWithUUIDString:uuidStr] : [NSUUID UUID];
  if (!uuid) uuid = [NSUUID UUID];
  NSString *handle = nonEmptyString(json[@"handle"]) ?: @"Unknown";
  NSString *displayName = nonEmptyString(json[@"displayName"]);
  BOOL hasVideo = [json[@"hasVideo"] boolValue];

  IDroidCallRecord *rec = self.calls[uuid];
  if (rec) {
    rec.handle = handle;
    rec.displayName = displayName;
    CXCallUpdate *update = [self callUpdateForHandle:handle displayName:displayName hasVideo:hasVideo];
    [self.provider reportCallWithUUID:uuid updated:update];
    return;
  }

  rec = [[IDroidCallRecord alloc] init];
  rec.uuid = uuid;
  rec.handle = handle;
  rec.displayName = displayName;
  rec.direction = @"incoming";
  rec.state = @"ringing";
  self.calls[uuid] = rec;

  CXCallUpdate *update = [self callUpdateForHandle:handle displayName:displayName hasVideo:hasVideo];
  NSLog(@"idroid-telephonyd[callkit]: reporting incoming call uuid=%@ handle=%@", uuid.UUIDString, handle);
  [self.provider reportNewIncomingCallWithUUID:uuid
                                        update:update
                                    completion:^(NSError *error) {
                                      if (error) {
                                        NSLog(@"idroid-telephonyd[callkit]: reportNewIncomingCall failed for %@: %@",
                                              uuid.UUIDString, error);
                                      }
                                    }];
}

- (void)handleCallState:(NSDictionary *)json {
  NSString *uuidStr = nonEmptyString(json[@"uuid"]);
  if (!uuidStr) return;
  NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:uuidStr];
  if (!uuid) return;

  NSString *state = nonEmptyString(json[@"state"]) ?: @"";
  NSString *handle = nonEmptyString(json[@"handle"]);
  NSString *displayName = nonEmptyString(json[@"displayName"]);
  NSString *reason = nonEmptyString(json[@"reason"]) ?: @"remote";

  IDroidCallRecord *rec = self.calls[uuid];

  if ([state isEqualToString:@"ringing"]) {
    [self handleIncomingCall:json];
    return;
  }

  if ([state isEqualToString:@"disconnected"]) {
    if (!rec) return;
    // performEndCallAction already removes uuid from self.calls, so any disconnected
    // frame where rec is still tracked means the call ended outside CallKit (e.g. from
    // remote party, Bluetooth headset, Android notification, or FallbackCallActivity).
    BOOL wasRinging = [rec.direction isEqualToString:@"incoming"] && [rec.state isEqualToString:@"ringing"];
    [self.calls removeObjectForKey:uuid];
    CXCallEndedReason cxReason = ([reason isEqualToString:@"local"] && wasRinging)
        ? CXCallEndedReasonDeclinedElsewhere
        : mapEndedReason(reason);
    NSLog(@"idroid-telephonyd[callkit]: reporting call ended uuid=%@ reason=%@ (%ld)",
          uuid.UUIDString, reason, (long)cxReason);
    [self.provider reportCallWithUUID:uuid endedAtDate:[NSDate date] reason:cxReason];
    return;
  }

  if (!rec) {
    // An outgoing call placed outside iOS (e.g. from Android or Bluetooth redial) appeared.
    rec = [[IDroidCallRecord alloc] init];
    rec.uuid = uuid;
    rec.handle = handle ?: @"Unknown";
    rec.displayName = displayName;
    rec.direction = @"outgoing";
    rec.state = state;
    self.calls[uuid] = rec;

    if ([state isEqualToString:@"dialing"] || [state isEqualToString:@"active"] ||
        [state isEqualToString:@"holding"]) {
      CXHandle *cxHandle = [[CXHandle alloc] initWithType:CXHandleTypePhoneNumber value:rec.handle];
      CXStartCallAction *startAction = [[CXStartCallAction alloc] initWithCallUUID:uuid handle:cxHandle];
      startAction.contactIdentifier = displayName;
      rec.suppressAnswerSend = YES;  // prevent re-dial loop in performStartCallAction
      CXTransaction *tx = [[CXTransaction alloc] initWithAction:startAction];
      [self.callController requestTransaction:tx
                                   completion:^(NSError *error) {
                                     if (error) {
                                       NSLog(@"idroid-telephonyd[callkit]: sync external outgoing call %@ failed: %@",
                                             uuid.UUIDString, error);
                                     }
                                   }];
    }
  } else {
    BOOL metadataChanged = NO;
    if (handle.length > 0 && ![handle isEqualToString:rec.handle]) {
      rec.handle = handle;
      metadataChanged = YES;
    }
    if (displayName.length > 0 && ![displayName isEqualToString:rec.displayName]) {
      rec.displayName = displayName;
      metadataChanged = YES;
    }
    if (metadataChanged) {
      CXCallUpdate *update = [self callUpdateForHandle:rec.handle displayName:rec.displayName hasVideo:NO];
      [self.provider reportCallWithUUID:uuid updated:update];
    }
  }

  NSString *prevState = rec.state;
  rec.state = state;

  if ([state isEqualToString:@"dialing"]) {
    if ([rec.direction isEqualToString:@"outgoing"] && !rec.startedConnecting) {
      rec.startedConnecting = YES;
      [self.provider reportOutgoingCallWithUUID:uuid startedConnectingAtDate:[NSDate date]];
    }
  } else if ([state isEqualToString:@"active"]) {
    if ([rec.direction isEqualToString:@"outgoing"]) {
      if (!rec.startedConnecting) {
        rec.startedConnecting = YES;
        [self.provider reportOutgoingCallWithUUID:uuid startedConnectingAtDate:[NSDate date]];
      }
      if (!rec.reportedConnected) {
        rec.reportedConnected = YES;
        [self.provider reportOutgoingCallWithUUID:uuid connectedAtDate:[NSDate date]];
      }
    } else if ([prevState isEqualToString:@"ringing"]) {
      // Incoming call was answered externally (e.g., Bluetooth headset button).
      rec.suppressAnswerSend = YES;
      CXAnswerCallAction *ans = [[CXAnswerCallAction alloc] initWithCallUUID:uuid];
      [self.callController requestTransaction:[[CXTransaction alloc] initWithAction:ans]
                                   completion:^(NSError *error) {
                                     if (error) {
                                       NSLog(@"idroid-telephonyd[callkit]: sync external answer failed: %@", error);
                                     }
                                   }];
    }
    if (rec.held) {
      rec.held = NO;
      rec.suppressHoldSend = YES;
      CXSetHeldCallAction *unhold = [[CXSetHeldCallAction alloc] initWithCallUUID:uuid onHold:NO];
      [self.callController requestTransaction:[[CXTransaction alloc] initWithAction:unhold]
                                   completion:^(NSError *ignored) { (void)ignored; }];
    }
  } else if ([state isEqualToString:@"holding"]) {
    if (!rec.held) {
      rec.held = YES;
      rec.suppressHoldSend = YES;
      CXSetHeldCallAction *hold = [[CXSetHeldCallAction alloc] initWithCallUUID:uuid onHold:YES];
      [self.callController requestTransaction:[[CXTransaction alloc] initWithAction:hold]
                                   completion:^(NSError *ignored) { (void)ignored; }];
    }
  }
}

- (void)handleCallSnapshot:(NSDictionary *)json {
  NSArray *items = [json[@"calls"] isKindOfClass:[NSArray class]] ? json[@"calls"] : @[];
  NSMutableSet<NSUUID *> *seen = [NSMutableSet set];
  for (id entry in items) {
    if (![entry isKindOfClass:[NSDictionary class]]) continue;
    NSDictionary *d = (NSDictionary *)entry;
    NSString *uuidStr = nonEmptyString(d[@"uuid"]);
    NSUUID *uuid = uuidStr ? [[NSUUID alloc] initWithUUIDString:uuidStr] : nil;
    if (uuid) [seen addObject:uuid];
    NSString *state = nonEmptyString(d[@"state"]) ?: @"";
    if ([state isEqualToString:@"ringing"]) {
      [self handleIncomingCall:d];
    } else {
      [self handleCallState:d];
    }
  }
  for (NSUUID *existing in [self.calls.allKeys copy]) {
    if (![seen containsObject:existing]) {
      [self.calls removeObjectForKey:existing];
      [self.provider reportCallWithUUID:existing endedAtDate:[NSDate date] reason:CXCallEndedReasonRemoteEnded];
    }
  }
}

- (void)handleAudioEndpointsPayload:(const uint8_t *)payload length:(uint32_t)length {
  if (!payload || length == 0) return;
  NSString *raw = [[NSString alloc] initWithBytes:payload length:length encoding:NSUTF8StringEncoding];
  if (!raw) return;
  self.lastAudioEndpointsJson = raw;
  broadcastAudioStateToShims();

  NSDictionary *json = parseJsonObject(payload, length);
  if ([json[@"muted"] isKindOfClass:[NSNumber class]]) {
    BOOL muted = [json[@"muted"] boolValue];
    for (NSUUID *uuid in self.calls) {
      IDroidCallRecord *rec = self.calls[uuid];
      if (rec.muted != muted && ([rec.state isEqualToString:@"active"] || [rec.state isEqualToString:@"holding"])) {
        rec.muted = muted;
        rec.suppressMuteSend = YES;
        CXSetMutedCallAction *muteAction = [[CXSetMutedCallAction alloc] initWithCallUUID:uuid muted:muted];
        [self.callController requestTransaction:[[CXTransaction alloc] initWithAction:muteAction]
                                     completion:^(NSError *ignored) { (void)ignored; }];
      }
    }
  }
}

- (void)handleDisconnect {
  for (NSUUID *uuid in [self.calls.allKeys copy]) {
    [self.calls removeObjectForKey:uuid];
    [self.provider reportCallWithUUID:uuid endedAtDate:[NSDate date] reason:CXCallEndedReasonFailed];
  }
}

#pragma mark - CXProviderDelegate

- (void)providerDidReset:(CXProvider *)provider {
  NSLog(@"idroid-telephonyd[callkit]: providerDidReset");
  [self.calls removeAllObjects];
}

- (void)provider:(CXProvider *)provider performStartCallAction:(CXStartCallAction *)action {
  NSUUID *uuid = action.callUUID;
  NSString *handle = action.handle.value ?: @"";
  NSString *displayName = action.contactIdentifier ?: @"";

  IDroidCallRecord *existing = self.calls[uuid];
  if (existing && existing.suppressAnswerSend) {
    existing.suppressAnswerSend = NO;
    [action fulfill];
    return;
  }

  IDroidCallRecord *rec = [[IDroidCallRecord alloc] init];
  rec.uuid = uuid;
  rec.handle = handle;
  rec.displayName = displayName;
  rec.direction = @"outgoing";
  rec.state = @"dialing";
  rec.startedConnecting = YES;
  self.calls[uuid] = rec;

  NSLog(@"idroid-telephonyd[callkit]: performStartCallAction uuid=%@ handle=%@", uuid.UUIDString, handle);
  sendJsonDict(IDTL_MSG_CALL_DIAL, @{
    @"uuid": uuid.UUIDString,
    @"handle": handle,
    @"displayName": displayName,
  });

  CXCallUpdate *update = [self callUpdateForHandle:handle displayName:displayName hasVideo:NO];
  [provider reportCallWithUUID:uuid updated:update];
  [provider reportOutgoingCallWithUUID:uuid startedConnectingAtDate:[NSDate date]];
  [action fulfill];
}

- (void)provider:(CXProvider *)provider performAnswerCallAction:(CXAnswerCallAction *)action {
  NSUUID *uuid = action.callUUID;
  IDroidCallRecord *rec = self.calls[uuid];
  if (rec && rec.suppressAnswerSend) {
    rec.suppressAnswerSend = NO;
    rec.state = @"active";
    [action fulfill];
    return;
  }
  if (rec) rec.state = @"active";
  NSLog(@"idroid-telephonyd[callkit]: performAnswerCallAction uuid=%@", uuid.UUIDString);
  sendJsonDict(IDTL_MSG_CALL_ANSWER, @{ @"uuid": uuid.UUIDString });
  [action fulfill];
}

- (void)provider:(CXProvider *)provider performEndCallAction:(CXEndCallAction *)action {
  NSUUID *uuid = action.callUUID;
  IDroidCallRecord *rec = self.calls[uuid];
  BOOL wasRinging = rec && [rec.direction isEqualToString:@"incoming"] && [rec.state isEqualToString:@"ringing"];
  BOOL suppress = rec && rec.suppressEndSend;
  [self.calls removeObjectForKey:uuid];

  if (!suppress) {
    NSLog(@"idroid-telephonyd[callkit]: performEndCallAction uuid=%@ reject=%d", uuid.UUIDString, wasRinging ? 1 : 0);
    sendJsonDict(wasRinging ? IDTL_MSG_CALL_REJECT : IDTL_MSG_CALL_END, @{ @"uuid": uuid.UUIDString });
  }
  [action fulfill];
}

- (void)provider:(CXProvider *)provider performSetHeldCallAction:(CXSetHeldCallAction *)action {
  NSUUID *uuid = action.callUUID;
  IDroidCallRecord *rec = self.calls[uuid];
  if (rec) {
    rec.held = action.isOnHold;
    if (rec.suppressHoldSend) {
      rec.suppressHoldSend = NO;
      [action fulfill];
      return;
    }
  }
  sendJsonDict(IDTL_MSG_CALL_HOLD, @{
    @"uuid": uuid.UUIDString,
    @"held": @(action.isOnHold),
  });
  [action fulfill];
}

- (void)provider:(CXProvider *)provider performSetMutedCallAction:(CXSetMutedCallAction *)action {
  NSUUID *uuid = action.callUUID;
  IDroidCallRecord *rec = self.calls[uuid];
  if (rec) {
    rec.muted = action.isMuted;
    if (rec.suppressMuteSend) {
      rec.suppressMuteSend = NO;
      [action fulfill];
      return;
    }
  }
  sendJsonDict(IDTL_MSG_CALL_MUTE, @{
    @"uuid": uuid.UUIDString,
    @"muted": @(action.isMuted),
  });
  [action fulfill];
}

- (void)provider:(CXProvider *)provider performPlayDTMFCallAction:(CXPlayDTMFCallAction *)action {
  NSUUID *uuid = action.callUUID;
  NSString *digits = action.digits ?: @"";
  if (digits.length > 0) {
    NSString *digit = [digits substringToIndex:1];
    sendJsonDict(IDTL_MSG_CALL_DTMF, @{
      @"uuid": uuid.UUIDString,
      @"digit": digit,
      @"start": @YES,
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(180 * NSEC_PER_MSEC)), self.queue, ^{
      sendJsonDict(IDTL_MSG_CALL_DTMF, @{
        @"uuid": uuid.UUIDString,
        @"digit": digit,
        @"start": @NO,
      });
    });
  }
  [action fulfill];
}

- (void)provider:(CXProvider *)provider didActivateAudioSession:(AVAudioSession *)audioSession {
  NSLog(@"idroid-telephonyd[callkit]: didActivateAudioSession");
}

- (void)provider:(CXProvider *)provider didDeactivateAudioSession:(AVAudioSession *)audioSession {
  NSLog(@"idroid-telephonyd[callkit]: didDeactivateAudioSession");
}

@end

void idroid_callkit_init(idtl_send_fn send_fn) {
  gSendFn = send_fn;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    @autoreleasepool {
      gBridge = [[IDroidCallKitBridge alloc] init];
    }
  });
}

void idroid_callkit_notify_sim_state(bool voice_ready) {
  if (!gBridge) return;
  dispatch_async(gBridge.queue, ^{
    gBridge.voiceReady = voice_ready ? YES : NO;
    broadcastAudioStateToShims();
  });
}

void idroid_callkit_handle_frame(uint16_t type, uint16_t flags, const uint8_t *payload, uint32_t length) {
  (void)flags;
  if (!gBridge) return;
  NSData *copy = (payload && length > 0) ? [NSData dataWithBytes:payload length:length] : [NSData data];
  dispatch_async(gBridge.queue, ^{
    @autoreleasepool {
      const uint8_t *bytes = (const uint8_t *)copy.bytes;
      uint32_t len = (uint32_t)copy.length;
      switch (type) {
        case IDTL_MSG_SIM_STATE: {
          NSDictionary *j = parseJsonObject(bytes, len);
          if (j) {
            BOOL ready = [j[@"voiceReady"] boolValue] || [j[@"ready"] boolValue] || [j[@"present"] boolValue];
            gBridge.voiceReady = ready;
            broadcastAudioStateToShims();
          }
          break;
        }
        case IDTL_MSG_CALL_SNAPSHOT: {
          NSDictionary *j = parseJsonObject(bytes, len);
          if (j) [gBridge handleCallSnapshot:j];
          break;
        }
        case IDTL_MSG_CALL_INCOMING: {
          NSDictionary *j = parseJsonObject(bytes, len);
          if (j) [gBridge handleIncomingCall:j];
          break;
        }
        case IDTL_MSG_CALL_STATE: {
          NSDictionary *j = parseJsonObject(bytes, len);
          if (j) [gBridge handleCallState:j];
          break;
        }
        case IDTL_MSG_AUDIO_ENDPOINTS:
          [gBridge handleAudioEndpointsPayload:bytes length:len];
          break;
        default:
          break;
      }
    }
  });
}

void idroid_callkit_on_disconnect(void) {
  if (!gBridge) return;
  dispatch_async(gBridge.queue, ^{
    @autoreleasepool {
      [gBridge handleDisconnect];
    }
  });
}
