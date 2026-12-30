//! Session-scoped WebRTC adapter. One queue per media clock, no access to
//! capture devices or to the authenticated request used to exchange SDP.
use bytes::Bytes;
use std::{
    sync::{
        atomic::{AtomicBool, AtomicU64, AtomicU8, Ordering::*},
        Arc, OnceLock,
    },
    time::Instant,
};
use tokio::{
    runtime::Runtime,
    sync::{mpsc, Notify},
};

mod peer;
mod uplink;

type Sink = extern "C" fn(u64, i32, *const u8, usize) -> i32;
type Result<T> = std::result::Result<T, Box<dyn std::error::Error + Send + Sync>>;

#[repr(i32)]
enum Event {
    Offer = 1,
    Partial,
    Route,
    Connected,
    Open,
    Text,
    Accepted,
    Failed,
    Rejected,
    NoRoute,
    IceGap,
    PeerGap,
    ChannelLost,
}

const CONNECTED: u8 = 1;
const CHANNEL: u8 = 2;
const ANSWER: u8 = 4;
const APPROVED: u8 = 8;
const LINK: u8 = CONNECTED | CHANNEL | ANSWER;

struct State {
    token: u64,
    sink: Sink,
    flags: AtomicU8,
    finished: AtomicBool,
    local_close: AtomicBool,
    wake: Notify,
    capture: AtomicU64,
    next_capture: AtomicU64,
    refresh: AtomicBool,
    speech_sent: AtomicU64,
    frames_sent: AtomicU64,
}

impl State {
    fn deliver(&self, event: Event, data: &[u8]) -> bool {
        (self.sink)(self.token, event as i32, data.as_ptr(), data.len()) != 0
    }

    fn notify(&self, event: Event, contents: &[u8]) {
        if !self.finished.load(Acquire) && !self.deliver(event, contents) {
            self.stop(Some(Event::Failed));
        }
    }

    fn mark(&self, flag: u8, event: Event) {
        if self.flags.fetch_or(flag, AcqRel) & flag == 0 {
            self.notify(event, &[]);
        }
    }

    fn stop(&self, error: Option<Event>) {
        if !self.finished.swap(true, AcqRel) {
            self.capture.store(0, Release);
            self.local_close.store(error.is_none(), Release);
            self.wake.notify_one();
            if let Some(event) = error {
                self.deliver(event, &[]);
            }
        }
    }

    fn live(&self) -> bool {
        self.flags.load(Acquire) == (LINK | APPROVED) && !self.finished.load(Acquire)
    }

    fn owns(&self, id: u64) -> bool {
        id != 0 && self.capture.load(Acquire) == id && self.live()
    }
}

struct Voice {
    id: u64,
    data: Bytes,
    added: Instant,
}

struct Picture {
    data: Bytes,
    sampled: Instant,
}

struct Input {
    answer: mpsc::Receiver<String>,
    events: mpsc::Receiver<String>,
    audio: mpsc::Receiver<Voice>,
    video: mpsc::Receiver<Picture>,
}

pub struct Connection {
    state: Arc<State>,
    answered: AtomicBool,
    answer: mpsc::Sender<String>,
    events: mpsc::Sender<String>,
    audio: mpsc::Sender<Voice>,
    video: mpsc::Sender<Picture>,
}

fn scheduler() -> Option<&'static Runtime> {
    static SHARED: OnceLock<Option<Runtime>> = OnceLock::new();
    SHARED
        .get_or_init(|| {
            tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2)
                .thread_name("VoxSail media")
                .enable_all()
                .build()
                .ok()
        })
        .as_ref()
}

#[no_mangle]
pub extern "C" fn vs_rtc_create(token: u64, sink: Option<Sink>) -> *mut Connection {
    let (Some(runtime), Some(sink)) = (scheduler(), sink) else {
        return std::ptr::null_mut();
    };
    let state = Arc::new(State {
        token,
        sink,
        flags: AtomicU8::new(0),
        finished: AtomicBool::new(false),
        local_close: AtomicBool::new(false),
        wake: Notify::new(),
        capture: AtomicU64::new(0),
        next_capture: AtomicU64::new(1),
        refresh: AtomicBool::new(true),
        speech_sent: AtomicU64::new(0),
        frames_sent: AtomicU64::new(0),
    });
    let (answer, sdp) = mpsc::channel(1);
    let (events, text) = mpsc::channel(32);
    let (audio, sound) = mpsc::channel(50);
    let (video, image) = mpsc::channel(2);
    let input = Input {
        answer: sdp,
        events: text,
        audio: sound,
        video: image,
    };
    runtime.spawn(peer::run(state.clone(), input));
    Box::into_raw(Box::new(Connection {
        state,
        answered: AtomicBool::new(false),
        answer,
        events,
        audio,
        video,
    }))
}

// All handles below are shared borrows for the duration of one synchronous
// Swift method. No task holds a handle. Worker tasks own their channels.
#[no_mangle]
pub extern "C" fn vs_rtc_stop(link: &Connection) {
    link.state.stop(None);
}

/// # Safety
/// The caller must destroy exactly one owned pointer returned by vs_rtc_create
/// after its last operation. No callback borrows that pointer.
#[no_mangle]
pub unsafe extern "C" fn vs_rtc_destroy(link: *mut Connection) {
    if !link.is_null() {
        let owner = unsafe { Box::from_raw(link) };
        owner.state.stop(None);
    }
}

unsafe fn copy(ptr: *const u8, size: usize, max: usize) -> Option<Bytes> {
    if ptr.is_null() || size == 0 || size > max {
        return None;
    }
    Some(Bytes::copy_from_slice(unsafe {
        std::slice::from_raw_parts(ptr, size)
    }))
}

#[no_mangle]
pub unsafe extern "C" fn vs_rtc_answer(link: &Connection, ptr: *const u8, size: usize) -> i32 {
    if link.state.finished.load(Acquire) || link.state.flags.load(Acquire) & ANSWER != 0 {
        return 0;
    }
    let Some(data) = (unsafe { copy(ptr, size, 260_000) }) else {
        return 0;
    };
    let Ok(sdp) = std::str::from_utf8(&data) else {
        return 0;
    };
    if link.answered.swap(true, AcqRel) {
        return 0;
    }
    link.answer.try_send(sdp.into()).is_ok() as i32
}

#[no_mangle]
pub extern "C" fn vs_rtc_confirm(link: &Connection) -> i32 {
    if link
        .state
        .flags
        .compare_exchange(LINK, LINK | APPROVED, AcqRel, Acquire)
        .is_err()
    {
        return 0;
    }
    link.state.live() as i32
}

#[no_mangle]
pub unsafe extern "C" fn vs_rtc_message(link: &Connection, ptr: *const u8, size: usize) -> i32 {
    if !link.state.live() {
        return 0;
    }
    let Some(data) = (unsafe { copy(ptr, size, 180_000) }) else {
        return 0;
    };
    let Ok(text) = std::str::from_utf8(&data) else {
        return 0;
    };
    link.events.try_send(text.into()).is_ok() as i32
}

#[no_mangle]
pub extern "C" fn vs_rtc_begin_audio(link: &Connection) -> u64 {
    if !link.state.live() {
        return 0;
    }
    let id = link.state.next_capture.fetch_add(1, Relaxed);
    link.state.capture.store(id, Release);
    if link.state.owns(id) {
        id
    } else {
        0
    }
}

#[no_mangle]
pub extern "C" fn vs_rtc_mute(link: &Connection, id: u64) {
    let _ = link.state.capture.compare_exchange(id, 0, AcqRel, Acquire);
}

#[no_mangle]
pub unsafe extern "C" fn vs_rtc_opus(
    link: &Connection,
    id: u64,
    ptr: *const u8,
    size: usize,
) -> i32 {
    if !link.state.owns(id) {
        return -1;
    }
    let Some(data) = (unsafe { copy(ptr, size, 1160) }) else {
        return -2;
    };
    let Ok(slot) = link.audio.try_reserve() else {
        return -3;
    };
    let ms = ((link.audio.max_capacity() - link.audio.capacity()) * 20) as i32;
    slot.send(Voice {
        id,
        data,
        added: Instant::now(),
    });
    ms
}

// Check before scaling pixels or making an inter-frame prediction. A pending
// PLI/FIR stays latched while an older frame is waiting for the writer.
#[no_mangle]
pub extern "C" fn vs_rtc_video_ready(link: &Connection) -> i32 {
    if link.video.capacity() < link.video.max_capacity() {
        return -1;
    }
    link.state.refresh.load(Acquire) as i32
}

#[no_mangle]
pub extern "C" fn vs_rtc_needs_idr(link: &Connection) -> i32 {
    link.state.refresh.swap(false, AcqRel) as i32
}

#[no_mangle]
pub unsafe extern "C" fn vs_rtc_h264(link: &Connection, ptr: *const u8, size: usize) -> i32 {
    if !link.state.live() || ptr.is_null() || size == 0 || size > 4_194_304 {
        return -1;
    }
    match link.video.try_reserve() {
        Ok(slot) => {
            let sampled = Instant::now();
            let data = Bytes::copy_from_slice(unsafe { std::slice::from_raw_parts(ptr, size) });
            slot.send(Picture { data, sampled });
            1
        }
        Err(mpsc::error::TrySendError::Full(_)) => {
            // The next inter-frame prediction would refer to a discarded
            // picture. Request a new independent frame instead.
            link.state.refresh.store(true, Release);
            0
        }
        Err(_) => -1,
    }
}

#[no_mangle]
pub extern "C" fn vs_rtc_sent(link: &Connection, video: i32) -> u64 {
    if video == 0 {
        link.state.speech_sent.load(Acquire)
    } else {
        link.state.frames_sent.load(Acquire)
    }
}
