use super::*;
use std::time::Duration;
use tokio::time::timeout;
use webrtc::{
    api::{
        interceptor_registry::register_default_interceptors,
        media_engine::{MediaEngine, MIME_TYPE_H264, MIME_TYPE_OPUS},
        setting_engine::SettingEngine,
        APIBuilder,
    },
    data_channel::RTCDataChannel,
    ice::candidate::CandidatePairState,
    ice_transport::ice_connection_state::RTCIceConnectionState as Ice,
    peer_connection::{
        peer_connection_state::RTCPeerConnectionState as Status,
        sdp::session_description::RTCSessionDescription, RTCPeerConnection,
    },
    rtp_transceiver::{
        rtp_codec::{RTCRtpCodecCapability, RTCRtpCodecParameters, RTPCodecType},
        rtp_transceiver_direction::RTCRtpTransceiverDirection as Direction,
        RTCRtpTransceiverInit,
    },
    stats::StatsReportType,
    track::track_local::{
        track_local_static_rtp::TrackLocalStaticRTP,
        track_local_static_sample::TrackLocalStaticSample,
    },
};

// Advertise only encodings that the two native Mac encoders can actually
// produce. In particular, WebRTC advertises Opus at 48 kHz even for 24 kHz mono.
fn codecs() -> [RTCRtpCodecParameters; 2] {
    [
        RTCRtpCodecParameters {
            payload_type: 111,
            capability: RTCRtpCodecCapability {
                mime_type: MIME_TYPE_OPUS.into(),
                clock_rate: 48_000,
                channels: 2,
                sdp_fmtp_line: "minptime=10;stereo=0".into(),
                ..Default::default()
            },
            ..Default::default()
        },
        RTCRtpCodecParameters {
            payload_type: 107,
            capability: RTCRtpCodecCapability {
                mime_type: MIME_TYPE_H264.into(),
                clock_rate: 90_000,
                sdp_fmtp_line:
                    "packetization-mode=1;profile-level-id=42e01f;level-asymmetry-allowed=1".into(),
                ..Default::default()
            },
            ..Default::default()
        },
    ]
}

pub(super) async fn create(settings: SettingEngine) -> Result<RTCPeerConnection> {
    let mut formats = MediaEngine::default();
    let [audio, video] = codecs();
    formats.register_codec(audio, RTPCodecType::Audio)?;
    formats.register_codec(video, RTPCodecType::Video)?;
    let streams = register_default_interceptors(Default::default(), &mut formats)?;
    let api = APIBuilder::new()
        .with_media_engine(formats)
        .with_setting_engine(settings)
        .with_interceptor_registry(streams)
        .build();
    Ok(api.new_peer_connection(Default::default()).await?)
}

fn observe(pc: &RTCPeerConnection, channel: &RTCDataChannel, state: &Arc<State>) {
    let link = state.clone();
    pc.on_ice_connection_state_change(Box::new(move |phase| {
        match phase {
            Ice::Connected | Ice::Completed => link.notify(Event::Route, &[]),
            Ice::Disconnected => link.notify(Event::IceGap, &[]),
            Ice::Failed | Ice::Closed => link.stop(Some(Event::Failed)),
            _ => {}
        }
        Box::pin(async {})
    }));
    let link = state.clone();
    pc.on_peer_connection_state_change(Box::new(move |phase| {
        match phase {
            // Readiness is latched for the initial handshake. The host also
            // needs later positive transitions to resume the capture lease.
            Status::Connected => {
                link.flags.fetch_or(CONNECTED, AcqRel);
                link.notify(Event::Connected, &[]);
            }
            Status::Disconnected => link.notify(Event::PeerGap, &[]),
            Status::Failed | Status::Closed => link.stop(Some(Event::Failed)),
            _ => {}
        }
        Box::pin(async {})
    }));
    // Operator sessions use captions. Drain the optional return track
    // without opening a playback device or feeding it back to the microphone.
    pc.on_track(Box::new(|remote, _, _| {
        // The WebRTC dispatcher serializes callback futures across tracks.
        // Drain off-callback so additional tracks never wait on this one.
        tokio::spawn(async move { while remote.read_rtp().await.is_ok() {} });
        Box::pin(async {})
    }));
    let link = state.clone();
    channel.on_open(Box::new(move || {
        link.mark(CHANNEL, Event::Open);
        Box::pin(async {})
    }));
    let link = state.clone();
    channel.on_close(Box::new(move || {
        link.stop(Some(Event::ChannelLost));
        Box::pin(async {})
    }));
    let link = state.clone();
    channel.on_error(Box::new(move |_| {
        link.stop(Some(Event::ChannelLost));
        Box::pin(async {})
    }));
    let link = state.clone();
    channel.on_message(Box::new(move |message| {
        if message.data.len() >= 180_000 || std::str::from_utf8(&message.data).is_err() {
            link.stop(Some(Event::Failed));
        } else if !message.data.is_empty() {
            link.notify(Event::Text, &message.data);
        }
        Box::pin(async {})
    }));
}

fn accepts_media(answer: &RTCSessionDescription) -> bool {
    let Ok(description) = answer.unmarshal() else {
        return false;
    };
    let sections = description.media_descriptions;
    if sections.len() != 3 {
        return false;
    }
    for (name, encoding) in [
        ("audio", "opus/48000"),
        ("video", "h264/90000"),
        ("application", ""),
    ] {
        let Some(section) = sections.iter().find(|s| s.media_name.media == name) else {
            return false;
        };
        if section.media_name.port.value == 0 {
            return false;
        }
        if name == "application" {
            continue;
        }
        if !section.attributes.iter().any(|a| {
            a.key == "rtpmap"
                && a.value.as_ref().is_some_and(|v| {
                    v.split_whitespace().nth(1).is_some_and(|codec| {
                        let codec = codec.to_ascii_lowercase();
                        codec == encoding || (name == "audio" && codec == "opus/48000/2")
                    })
                })
        }) {
            return false;
        }
    }
    true
}

// A passive ICE-lite answer cannot initiate new connectivity checks. For a
// fully gathered offer, only end early when *all* pairs have exhausted their
// checks without a single response. An empty or changing report is inconclusive.
#[derive(Default)]
struct RouteSnapshot {
    failed: usize,
    attempts: u64,
    active: bool,
}

impl RouteSnapshot {
    fn observe(&mut self, failed_silently: bool, attempts: u64) {
        if !failed_silently || attempts == 0 {
            self.active = true;
        } else {
            self.failed += 1;
            self.attempts = self.attempts.saturating_add(attempts);
        }
    }

    fn exhausted(&self) -> Option<(usize, u64)> {
        (!self.active && self.failed > 0).then_some((self.failed, self.attempts))
    }
}

async fn watch_routes(pc: &RTCPeerConnection, state: &State) {
    let mut last = None;
    // Allow the regular ICE checklist to run. This observer never sends checks.
    tokio::time::sleep(Duration::from_secs(3)).await;
    while pc.ice_connection_state() == Ice::Checking {
        let mut snapshot = RouteSnapshot::default();
        for report in pc.get_stats().await.reports.values() {
            if let StatsReportType::CandidatePair(pair) = report {
                snapshot.observe(
                    pair.state == CandidatePairState::Failed
                        && !pair.nominated
                        && pair.responses_received == 0
                        && pair.requests_received == 0
                        && pair.packets_received == 0,
                    pair.requests_sent,
                );
            }
        }
        let exhausted = snapshot.exhausted();
        if exhausted.is_some() && last == exhausted {
            if pc.ice_connection_state() == Ice::Checking && state.flags.load(Acquire) == ANSWER {
                state.stop(Some(Event::NoRoute));
            }
            return;
        }
        last = exhausted;
        tokio::time::sleep(Duration::from_millis(750)).await;
    }
}

async fn exchange(
    pc: &RTCPeerConnection,
    mut input: Input,
    state: &Arc<State>,
    close_channel: &mut Option<Arc<RTCDataChannel>>,
) -> Result<()> {
    let [voice, frame] = codecs();
    let audio = Arc::new(TrackLocalStaticSample::new(
        voice.capability,
        "voice".into(),
        "voxsail".into(),
    ));
    let video = Arc::new(TrackLocalStaticRTP::new(
        frame.capability,
        "display".into(),
        "voxsail".into(),
    ));
    let stream = |direction| {
        Some(RTCRtpTransceiverInit {
            direction,
            send_encodings: Vec::new(),
        })
    };
    let mic = pc
        .add_transceiver_from_track(audio.clone(), stream(Direction::Sendrecv))
        .await?;
    let display = pc
        .add_transceiver_from_track(video.clone(), stream(Direction::Sendonly))
        .await?;
    let channel = pc.create_data_channel("oai-events", None).await?;
    observe(pc, &channel, state);
    *close_channel = Some(channel.clone());
    let offer = pc.create_offer(None).await?;
    let mut candidates = pc.gathering_complete_promise().await;
    pc.set_local_description(offer).await?;
    let complete = timeout(Duration::from_millis(1800), candidates.recv())
        .await
        .is_ok();
    let local = pc.local_description().await.ok_or("no description")?;
    if local.sdp.len() >= 120_000 {
        return Err("bad description".into());
    }
    state.notify(
        if complete {
            Event::Offer
        } else {
            Event::Partial
        },
        local.sdp.as_bytes(),
    );
    let sdp = input.answer.recv().await.ok_or("abandoned offer")?;
    let passive = complete && sdp.lines().any(|line| line == "a=ice-lite");
    let answer = RTCSessionDescription::answer(sdp)?;
    if !accepts_media(&answer) {
        state.stop(Some(Event::Rejected));
        return Ok(());
    }
    pc.set_remote_description(answer).await?;
    if !mic.current_direction().has_send() || display.current_direction() != Direction::Sendonly {
        state.stop(Some(Event::Rejected));
        return Ok(());
    }
    state.mark(ANSWER, Event::Accepted);
    let outgoing = async {
        while let Some(text) = input.events.recv().await {
            if !state.live() || channel.buffered_amount().await > 512 * 1024 {
                break;
            }
            timeout(Duration::from_secs(4), channel.send_text(text)).await??;
        }
        Ok(())
    };
    // No shared FIFO between screen frames and voice. Dropping this future
    // tears down all pumps together, including backpressure and RTCP waits.
    let mic_sender = mic.sender().await;
    let display_sender = display.sender().await;
    let route_watch = async {
        watch_routes(pc, state).await;
        // Leaving Checking normally must not tear down the media pumps.
        std::future::pending::<()>().await
    };
    tokio::select! {
        _ = route_watch, if passive => Ok(()),
        r = uplink::sound(input.audio, audio, state) => r,
        r = uplink::picture(input.video, video, state) => r,
        r = uplink::feedback(mic_sender, None) => r,
        r = uplink::feedback(display_sender, Some(state)) => r,
        r = outgoing => r,
    }
}

pub(super) async fn run(state: Arc<State>, input: Input) {
    let mut settings = SettingEngine::default();
    settings.set_ice_timeouts(
        Some(Duration::from_secs(6)),
        Some(Duration::from_secs(14)),
        Some(Duration::from_secs(2)),
    );
    let Ok(pc) = create(settings).await else {
        state.stop(Some(Event::Failed));
        return;
    };
    let mut close_channel = None;
    tokio::select! {
        biased;
        _ = state.wake.notified() => {},
        _ = exchange(&pc,input,&state,&mut close_channel) => state.stop(Some(Event::Failed)),
    }
    // Audio and video have already stopped. Only a locally closed, fully
    // established stream can send the protocol's terminal control message.
    if state.local_close.load(Acquire) && state.flags.load(Acquire) == LINK | APPROVED {
        if let Some(channel) = close_channel {
            let _ = timeout(
                Duration::from_millis(140),
                channel.send_text(r#"{"type":"session.close"}"#),
            )
            .await;
        }
    }
    let _ = timeout(Duration::from_secs(3), pc.close()).await;
}
