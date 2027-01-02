"""Measure Jellyfin music reporting in a fresh network namespace, without a speaker.

Run as described in docs/playback-matrix.md. Stdout is JSON Lines. No login,
token, path, session key or item ID is included in the measurements.
"""
import argparse
import contextlib
import http.client
import json
import os
from pathlib import Path
import secrets
import select
import shutil
import socket
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
TICKS = 10_000_000
SECONDS = (180, 1200)
CASES = ("full", "skip", "pause", "seek", "half", "repeat_start", "reopen")
FFMPEG = Path("/usr/lib/jellyfin-ffmpeg/ffmpeg")


def emit(**row):
    print(json.dumps(row, ensure_ascii=False), flush=True)


class Client:
    def __init__(self, device):
        self.device = device
        self.auth = (f'MediaBrowser Client="Playback test", Device="{device}", '
                     f'DeviceId="{device}", Version="1.0"')

    @contextlib.contextmanager
    def response(self, path, body=None):
        headers = {"Authorization": self.auth, "Content-Type": "application/json"}
        conn = http.client.HTTPConnection("127.0.0.1", 8096, timeout=10)
        try:
            if body is None:
                conn.request("GET", path, headers=headers)
            else:
                conn.request("POST", path, json.dumps(body).encode(), headers)
            with conn.getresponse() as response:
                if response.status >= 300:
                    raise RuntimeError(f"{path.split('?')[0]} returned HTTP {response.status}")
                yield response
        finally:
            conn.close()

    def request(self, path, body=None, raw=False):
        with self.response(path, body) as response:
            data = response.read()
        if raw:
            return data
        return json.loads(data) if data else {}

    @contextlib.contextmanager
    def stream(self, item, session, position):
        path = (f"/Audio/{item}/stream.mp3?playSessionId={session}&deviceId={self.device}"
                "&audioCodec=mp3&audioBitRate=192000&audioChannels=2&allowAudioStreamCopy=false"
                f"&startTimeTicks={position * TICKS}")
        with self.response(path) as response:
            if response.headers.get_content_type() != "audio/mpeg" or len(response.read(16384)) != 16384:
                raise RuntimeError("Expected an MP3 stream")
            yield

    def login(self, password):
        response = self.request("/Users/AuthenticateByName", {"Username": "test", "Pw": password})
        self.auth += ', Token="' + response["AccessToken"] + '"'
        self.user = response["User"]["Id"]

    def observe(self, item, speaker):
        sessions = self.request("/Sessions")
        active = next((s for s in sessions if s["DeviceId"] == speaker.device), {})
        playing = active.get("NowPlayingItem") or {}
        state = active.get("PlayState") or {}
        if playing and playing["Id"] != item:
            raise RuntimeError("Speaker is reporting a different track")
        user = self.request(f"/Items/{item}?userId={self.user}")["UserData"]
        resume = self.request(f"/UserItems/Resume?userId={self.user}&mediaTypes=Audio&limit=100")
        return {
            "live_s": state["PositionTicks"] / TICKS if playing else None,
            "paused": state.get("IsPaused") if playing else None,
            "count": user["PlayCount"], "played": user["Played"],
            "last_played": bool(user.get("LastPlayedDate")),
            "saved_s": user["PlaybackPositionTicks"] / TICKS,
            "resumable": any(row["Id"] == item for row in resume["Items"]),
        }


def fixtures(folder):
    folder.mkdir(parents=True)
    for seconds in SECONDS:
        for case in CASES:
            name = f"{seconds}-{case}"
            subprocess.run([
                FFMPEG, "-loglevel", "error", "-f", "lavfi", "-i", "anullsrc=r=16000:cl=mono",
                "-t", str(seconds), "-metadata", "artist=Test", "-metadata", "album=Matrix",
                "-metadata", f"title={name}", folder / f"{name}.flac",
            ], check=True)


@contextlib.contextmanager
def server(root):
    # Keep Jellyfin's data, settings, logs, caches and any helper files disposable.
    env = dict(PATH=os.environ["PATH"], HOME=str(root), TMPDIR=str(root), DOTNET_CLI_HOME=str(root),
               XDG_CONFIG_HOME=str(root / "config"), XDG_CACHE_HOME=str(root / "cache"),
               XDG_DATA_HOME=str(root / "data"), DOTNET_EnableDiagnostics="0")
    process = subprocess.Popen([
        "jellyfin", "--nowebclient", "--nonetchange", "--ffmpeg", FFMPEG,
        "-d", root / "data", "-C", root / "cache", "-c", root / "config", "-l", root / "log",
    ], cwd=root, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        boot = Client("matrix-speaker")
        for _ in range(180):
            if process.poll() is not None:
                raise RuntimeError("Jellyfin exited during startup")
            try:
                if boot.request("/health", raw=True) == b"Healthy":
                    info = boot.request("/System/Info/Public")
                    if info.get("Version"):
                        break
            except (OSError, RuntimeError, http.client.HTTPException):
                pass
            time.sleep(.25)
        else:
            raise TimeoutError("Jellyfin startup")
        yield boot, info
    finally:
        if process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=15)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()


def setup(boot, password, folder):
    boot.request("/Startup/Configuration", {
        "UICulture": "en-US", "MetadataCountryCode": "US", "PreferredMetadataLanguage": "en"})
    boot.request("/Startup/User")
    boot.request("/Startup/User", {"Name": "test", "Password": password})
    boot.request("/Startup/RemoteAccess", {"EnableRemoteAccess": False, "EnableAutomaticPortMapping": False})
    boot.request("/Startup/Complete", {})
    boot.login(password)
    config = boot.request("/System/Configuration")
    emit(settings={k: v for k, v in config.items() if "resume" in k.lower()})
    boot.request("/Library/VirtualFolders?name=Test&collectionType=music&refreshLibrary=false",
                 {"LibraryOptions": {"PathInfos": [{"Path": str(folder)}],
                                     "EnableInternetProviders": False, "EnableRealtimeMonitor": False}})
    boot.request("/Library/Refresh", {})
    expected = {f"{s}-{c}": s * TICKS for s in SECONDS for c in CASES}
    for _ in range(160):
        rows = boot.request("/Items?recursive=true&includeItemTypes=Audio&userId=" + boot.user)["Items"]
        if {r["Name"]: r.get("RunTimeTicks") for r in rows} == expected:
            if not any(t.get("Key") == "RefreshLibrary" and t["State"] == "Running"
                       for t in boot.request("/ScheduledTasks")):
                return {r["Name"]: r["Id"] for r in rows}
        time.sleep(.25)
    raise TimeoutError("Missing or incomplete audio metadata")


def steps(case, length):
    yield "start", 0
    if case == "skip":
        yield "stop", 5
        return
    yield "progress", 15
    if case == "pause":
        yield "pause", 70
        yield "resume", 70
    elif case == "seek":
        yield "forward", length * 3 // 4
        yield "back", length // 4
        yield "stop", length // 4
        return
    yield "progress", length // 2
    yield "stop", length if case in ("full", "pause") else length // 2


def run_case(speaker, observer, item, case, length, check):
    name = f"{length}-{case}"
    starts = 0

    def observe(event, **details):
        state = observer.observe(item, speaker)
        emit(track=name, event=event, **details, **state)
        if check:
            expected = dict(count=starts, played=bool(starts), last_played=bool(starts),
                            saved_s=0, resumable=False)
            if any(state[k] != v for k, v in expected.items()):
                raise RuntimeError(f"{name}/{event}: user data differs from the 12.4.0 baseline")
        return state

    before = observe("before")
    if any(before.values()) or before["live_s"] is not None:
        raise RuntimeError("Expected a fresh track and an idle speaker")
    session = secrets.token_hex(16)

    def report(event, pos):
        nonlocal starts
        body = {"ItemId": item, "MediaSourceId": item, "PlaySessionId": session,
                "PositionTicks": pos * TICKS}
        if event == "stop":
            body["Failed"] = False
            endpoint = "/Stopped"
        else:
            body.update(CanSeek=True, IsPaused=event == "pause", PlayMethod="Transcode")
            endpoint = "" if event == "start" else "/Progress"
        speaker.request("/Sessions/Playing" + endpoint, body)
        if event == "start":
            starts += 1
        result = observe(event, sent_s=pos)
        if event == "stop":
            if result["live_s"] is not None:
                raise RuntimeError("Stopped item still active")
        elif result["live_s"] != pos or result["paused"] != body["IsPaused"]:
            raise RuntimeError("Session state differs from report")
        return result

    if case == "reopen":
        with speaker.stream(item, session, 0):
            if observe("stream_only")["live_s"] is not None and check:
                raise RuntimeError("Opening the stream alone activated playback")
            report("start", 0)
            report("progress", 70)
        report("pause", 70)
        session = secrets.token_hex(16)
        with speaker.stream(item, session, 70):
            state = observe("new_stream")
            if check and (not state["paused"] or state["live_s"] != 70):
                raise RuntimeError("Opening a second stream changed the paused session")
            report("resume", 70)
            report("progress", 85)
        return report("stop", 85)

    for event, pos in steps(case, length):
        result = report(event, pos)
        if case == "repeat_start" and event == "start":
            report("start", pos)
    return result


def run_plugin(speaker, observer, item, other):
    """Run main.lua with simulated audio callbacks and real Jellyfin reports."""
    with subprocess.Popen(["lua", "tests/playback.lua", "--live"], cwd=ROOT, bufsize=0,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE) as lua:
        def read():
            if not select.select([lua.stdout], [], [], 5)[0]:
                raise TimeoutError("Lua player stalled")
            return lua.stdout.readline().decode().strip()

        try:
            lua.stdin.write((item + "\n" + other + "\n").encode())
            for index in range(9):
                if index in (3, 7):
                    query = read()
                    if not query.startswith("GET /Items?"):
                        raise RuntimeError("Missing restore query")
                    result = speaker.request(query[4:].replace("userId=" + "a"*32, "userId=" + speaker.user))
                    keys = [v["Id"] for v in result["Items"] if v["Type"] == "Audio"]
                    if sorted(keys) != sorted([item, other]):
                        raise RuntimeError("Unexpected restore result")
                    lua.stdin.write((",".join(keys) + "\n").encode())
                path, payload = read().split(" ", 1)
                body = json.loads(payload)
                if path not in ("/Sessions/Playing", "/Sessions/Playing/Progress", "/Sessions/Playing/Stopped"):
                    raise RuntimeError("Unexpected report path")
                if index == 0:
                    # The pause must return before we deliver the delayed start response.
                    start = time.monotonic()
                    if read() != "paused" or time.monotonic() - start >= 2:
                        raise RuntimeError("Pause waited for the server")
                speaker.request(path, body)
                state = observer.observe(item, speaker)
                emit(event=path, **state)
                expected = None if path.endswith("/Stopped") else body["PositionTicks"] / TICKS
                if state["count"] != 1 or state["live_s"] != expected or state["paused"] != body.get("IsPaused"):
                    raise RuntimeError("Unexpected playback state or duplicate listen")
                if index == 0:
                    time.sleep(2)
                lua.stdin.write(b"ok\n")
            if lua.wait(timeout=5) or read():
                raise RuntimeError("Lua contract failed or emitted extra reports")
        finally:
            if lua.poll() is None:
                lua.kill()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="Compare with the Jellyfin 12.4.0 observations")
    parser.add_argument("--plugin", action="store_true", help="Test main.lua instead of the API matrix")
    args = parser.parse_args()
    if [name for _, name in socket.if_nameindex()] != ["lo"]:
        raise SystemExit("Use a fresh loopback-only network namespace (see docs/playback-matrix.md)")
    if not FFMPEG.is_file() or not shutil.which("jellyfin"):
        raise SystemExit("Install Jellyfin Server and jellyfin-ffmpeg")
    (ROOT / "dist").mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=ROOT / "dist") as temp:
        root = Path(temp)
        for directory in ("config", "cache", "data", "log"):
            (root / directory).mkdir()
        fixtures(root / "music" / "Test" / "Matrix")
        password = secrets.token_hex(20)
        with server(root) as (speaker, info):
            if info.get("StartupWizardCompleted") is not False:
                raise RuntimeError("Expected an unconfigured server")
            emit(version=info["Version"])
            items = setup(speaker, password, root / "music")
            observer = Client("matrix-observer")
            observer.login(password)
            devices = {s["DeviceId"]: s["Id"] for s in observer.request("/Sessions")
                       if s.get("UserId") == speaker.user}
            if speaker.user != observer.user or devices[speaker.device] == devices[observer.device]:
                raise RuntimeError("Expected two clients of the same profile")
            if args.plugin:
                run_plugin(speaker, observer, items["180-full"], items["180-skip"])
                return
            results = {}
            for length in SECONDS:
                for case in CASES:
                    name = f"{length}-{case}"
                    results[name] = run_case(speaker, observer, items[name], case, length, args.check)
        with server(root) as (boot, info):
            observer = Client("matrix-after-restart")
            observer.login(password)
            for name, old in results.items():
                state = observer.observe(items[name], boot)
                emit(track=name, event="restart", **state)
                if old != state:
                    raise RuntimeError(f"{name} changed after restart")


if __name__ == "__main__":
    main()
