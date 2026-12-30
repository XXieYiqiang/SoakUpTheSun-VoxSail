#ifndef VOX_RTC_H
#define VOX_RTC_H
#include <stddef.h>
#include <stdint.h>

// No credential, URL or device access belongs to the media engine. The Swift
// side owns the handle until all its readers have released it. Calls to stop
// are idempotent. Destruction is exclusive and never waits for the network.
typedef struct VSConnection VSConnection;
enum {
    VS_RTC_OFFER = 1, VS_RTC_PARTIAL_OFFER, VS_RTC_ROUTE, VS_RTC_CONNECTED,
    VS_RTC_OPEN, VS_RTC_TEXT, VS_RTC_ACCEPTED, VS_RTC_FAILED, VS_RTC_REJECTED,
    VS_RTC_NO_ROUTE, VS_RTC_ICE_GAP, VS_RTC_PEER_GAP, VS_RTC_CHANNEL_LOST
};
// Byte buffers in both directions are valid only during the call. The client
// routes events by a non-reused integer rather than an unretained Swift object.
typedef int32_t (*VSReceive)(uint64_t, int32_t, const uint8_t *, size_t);
VSConnection *vs_rtc_create(uint64_t token, VSReceive callback);
void vs_rtc_stop(const VSConnection *);
void vs_rtc_destroy(VSConnection *);
int32_t vs_rtc_answer(const VSConnection *, const uint8_t *, size_t);
int32_t vs_rtc_confirm(const VSConnection *);
int32_t vs_rtc_message(const VSConnection *, const uint8_t *, size_t);
uint64_t vs_rtc_begin_audio(const VSConnection *);
void vs_rtc_mute(const VSConnection *, uint64_t epoch);
// Positive result is queued media duration in ms. Stale capture, overload or
// network failure returns a negative result. Each call is one 20 ms Opus frame.
int32_t vs_rtc_opus(const VSConnection *, uint64_t epoch, const uint8_t *, size_t);
// Advisory only. -1: a picture is waiting, 0: ready, 1: ready and a
// keyframe is requested. This check does not consume the decoder request.
int32_t vs_rtc_video_ready(const VSConnection *);
int32_t vs_rtc_needs_idr(const VSConnection *);
int32_t vs_rtc_h264(const VSConnection *, const uint8_t *, size_t);
uint64_t vs_rtc_sent(const VSConnection *, int32_t video);
#endif
