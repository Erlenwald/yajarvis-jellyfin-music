"""Offline upgrade and transport check against the YaJarvis v0.11.9 tag."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
from zipfile import ZipFile

ROOT = Path(__file__).resolve().parents[1]
CORE = ROOT.parent / "YaJarvis"
VERSIONS = ("0.1.6", "0.1.9", "0.2.0")


def source(repo, tag, name):
    return subprocess.check_output(["git", "-C", repo, "show", f"{tag}:{name}"], text=True)


def main():
    with tempfile.TemporaryDirectory(dir=ROOT / "dist") as temp:
        work = Path(temp)
        with ZipFile(ROOT / "dist/jarvis-plugin.zip") as archive:
            assert sorted(archive.namelist()) == ["main.lua", "plugin.json"]
            manifest = json.loads(archive.read("plugin.json"))
            assert manifest == json.loads((ROOT / "plugin.json").read_text())
            assert archive.read("main.lua") == (ROOT / "main.lua").read_bytes()
            (work / "new.lua").write_bytes(archive.read("main.lua"))
        for version in VERSIONS:
            old = json.loads(source(ROOT, "v"+version, "plugin.json"))
            for key in ("id", "kind", "api", "min_core", "permissions", "provides", "network_allow"):
                assert old[key] == manifest[key], key
            (work / f"{version}.lua").write_text(source(ROOT, "v"+version, "main.lua"))

        # Compile the actual switch decision and stop-before-start branch.
        # No checkout, Cargo build, network requests or changes in the host repo.
        rust = source(CORE, "v0.11.9", "jarvis/core/src/music.rs")
        start = rust.index("let switch_active =", rust.index("pub async fn call_provider("))
        decision = rust[start:rust.index("self.call_resolved(", start)]
        inner = rust.index("async fn call_resolved_inner(")
        start = rust.index("if switch_active {", inner)
        switch = rust[start:rust.index("let swipe =", start)]
        assert 'prev.runtime.request(' in switch and 'self.leave(&prev_id)' in switch
        code = (ROOT / "tests/player_switch.rs").read_text()
        start = rust.index("if !self.state().active {", rust.index("pub async fn control("))
        gate = rust[start:rust.index("let (op, args, answer) = command?", start)]
        start = rust.index('if matches!(t.as_str(), "продолжи"')
        end = rust.index('return simple("resume"',start)
        resume = rust[start:rust.index("}",end)+1]
        code = code.replace("// ROUTING", decision + switch).replace("// VOICE_RESUME", gate + resume)
        (work / "player.rs").write_text(code)
        subprocess.run(["rustc", "--edition=2024", "player.rs"], cwd=work, check=True)
        yandex = source(CORE, "v0.11.9", "jarvis/core/src/plugins/testdata/yandex-music/main.lua")
        (work / "yandex.lua").write_text(yandex)
        for version in VERSIONS:
            subprocess.run(["./player", os.environ.get("LUA", "lua"), ROOT / "tests/release.lua",
                            version, manifest["version"]], check=True, cwd=work, timeout=15)


if __name__ == "__main__":
    main()
