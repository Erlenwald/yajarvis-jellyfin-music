// Offline test adapter. release.py inserts the YaJarvis routing and resume checks.
// The Lua process handles the commands and reports the active audio source.
use std::{future::Future, io::{BufRead, BufReader, Write}, process::{Command, Stdio},
          sync::Mutex, task::{Context, Poll, Waker}, time::Duration};

struct Runtime<'a>(&'a str);
struct Provider<'a> { id: String, runtime: Runtime<'a> }
struct Host;
impl Host {
    fn music_provider<'a>(&self, id: &'a str) -> Option<Provider<'a>> {
        Some(Provider { id: id.into(), runtime: Runtime(id) })
    }
}
impl Runtime<'_> {
    async fn request(&self, _: &str, op: &str, _: Duration) {
        send(self.0, op);
    }
}
fn send(id: &str, op: &str) -> String {
    let mut child = CHILD.lock().unwrap();
    let child = child.as_mut().unwrap();
    writeln!(child.stdin.as_mut().unwrap(), "{id} {op}").unwrap();
    let mut response = String::new();
    BufReader::new(child.stdout.as_mut().unwrap()).read_line(&mut response).unwrap();
    assert!(!response.is_empty(), "Lua did not acknowledge {id} {op}");
    response.trim().into()
}
static CHILD: Mutex<Option<std::process::Child>> = Mutex::new(None);
macro_rules! json { ({"op": "stop", "args": Value::Null}) => { "stop" }; }
mod tokio { pub mod time {
    pub async fn timeout(_: std::time::Duration, f: impl std::future::Future) { f.await; }
}}
struct Alice;
impl Alice { fn playing(&self) -> bool { false } }
enum Value { Null }
#[derive(Default)]
struct Remote;
struct Snapshot { active: bool }
impl Snapshot {
    fn state(&self) -> &Self { self }
    fn voice_resume(&self, text: &str) -> Option<&'static str> {
        let t = text.to_lowercase();
        let starts = |s: &[&str]| s.iter().any(|p| t.starts_with(p));
        let simple = |op, _: &str| Some(op);
        // VOICE_RESUME
        None
    }
}
struct Player { active_provider: Mutex<Option<String>>, alice: Mutex<Alice> }
impl Player {
    fn active_provider_id(&self) -> Option<String> { self.active_provider.lock().unwrap().clone() }
    async fn alice_control(&self, _: &str, _: &Value) { unreachable!() }
    fn leave(&self, id: &str) { assert_eq!(self.active_provider_id().as_deref(), Some(id)); }
    fn set_remote(&self, _: Remote) {}
    async fn call(&self, id: &str, op: &str) {
        let host = Host;
        let target = host.music_provider(id).unwrap();
        // ROUTING
        let active = send(&target.id, op);
        assert_eq!(active, if op == "stop" { "idle" } else { id });
        *self.active_provider.lock().unwrap() = (active != "idle").then_some(active);
    }
}
fn main() {
    let mut args = std::env::args().skip(1);
    let lua = args.next().unwrap();
    let args: Vec<_> = args.collect();
    let child = Command::new(lua).args(&args)
        .stdin(Stdio::piped()).stdout(Stdio::piped()).spawn().unwrap();
    *CHILD.lock().unwrap() = Some(child);
    if args[1] == "0.2.0" {
        let old = Snapshot { active: send("legacy", "snapshot") == "paused" };
        assert_eq!(old.voice_resume("Продолжи музыку"), None);
        let new = Snapshot { active: send("candidate", "snapshot") == "paused" };
        assert_eq!(new.voice_resume("Продолжим"), None);
        let op = new.voice_resume("Продолжи музыку").expect("resume blocked");
        assert_eq!(send("candidate", op), "playing");
    }
    let player = Player { active_provider: Mutex::new(None), alice: Mutex::new(Alice) };
    for (id, op) in [("yandex-music","play_id"), ("jellyfin-music","play_liked"),
                     ("jellyfin-music","next"), ("yandex-music","play_id"),
                     ("jellyfin-music","resume_saved"), ("jellyfin-music","stop")] {
        let mut future = std::pin::pin!(player.call(id, op));
        assert_eq!(future.as_mut().poll(&mut Context::from_waker(Waker::noop())), Poll::Ready(()));
    }
    let mut child = CHILD.lock().unwrap().take().unwrap();
    drop(child.stdin.take());
    assert!(child.wait().unwrap().success());
}
