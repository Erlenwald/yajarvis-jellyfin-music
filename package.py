"""Build the YaJarvis catalog ZIP or a local package for a single origin."""
import argparse
import hashlib
import json
import re
from pathlib import Path
from urllib.parse import urlsplit
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

root = Path(__file__).resolve().parent
manifest = json.loads((root / "plugin.json").read_text(encoding="utf-8"))
server = next(s for s in manifest["settings"] if s["key"] == "server")
parser = argparse.ArgumentParser(description="Собрать плагин Jellyfin для YaJarvis")
mode = parser.add_mutually_exclusive_group()
mode.add_argument("--server", help="Персональная сборка для одного адреса Jellyfin")
mode.add_argument("--release-tag", help="Проверить тег перед публикацией")
args = parser.parse_args()
if args.server is not None:
    address = args.server.rstrip("/")
    parsed = urlsplit(address)
    if (parsed.scheme not in ("http", "https") or not parsed.hostname
            or re.search(r"[\s@?#\\*]", address) or "%" in parsed.netloc
            or parsed.netloc.endswith(":") or parsed.port == 0):
        parser.error("Нужен адрес HTTP(S) без пароля и параметров")
    server["default"] = address
    server["hint"] = "В этой сборке разрешён только указанный при сборке сервер."
    manifest["network_allow"] = [f"{parsed.scheme}://{parsed.netloc}"]
else:
    if server.get("default") or set(manifest["network_allow"]) != {"192.168.0.0/16", "10.0.0.0/8", "172.16.0.0/12"}:
        parser.error("Публичная сборка должна использовать частные IPv4-сети без адреса по умолчанию")
    if args.release_tag is not None and args.release_tag != "v" + manifest["version"]:
        parser.error("Тег должен совпадать с версией из plugin.json")
if f'Version="{manifest["version"]}"' not in (root / "main.lua").read_text(encoding="utf-8"):
    parser.error("Версия клиента в main.lua отличается от plugin.json")
files = {
    "plugin.json": (json.dumps(manifest, ensure_ascii=False, indent=2) + "\n").encode(),
    "main.lua": (root / "main.lua").read_bytes(),
}
assert len(files["main.lua"]) <= 512 * 1024
target = root / "dist" / "jarvis-plugin.zip"
target.parent.mkdir(exist_ok=True)
with ZipFile(target, "w") as archive:
    for name, data in files.items():
        entry = ZipInfo(name)
        entry.external_attr = 0o100644 << 16
        archive.writestr(entry, data, compress_type=ZIP_DEFLATED)
with ZipFile(target) as archive:
    assert archive.testzip() is None
    assert {name: archive.read(name) for name in archive.namelist()} == files
digest = hashlib.sha256(target.read_bytes()).hexdigest()
target.with_name("SHA256SUMS").write_bytes(f"{digest}  {target.name}\n".encode("ascii"))
print(target)
