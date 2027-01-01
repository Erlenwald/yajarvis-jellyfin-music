"""Install this community plugin through the YaJarvis panel API, without a local ZIP."""
import argparse
import getpass
import http.client
import ipaddress
import json
from http.cookies import SimpleCookie

REPO = "Erlenwald/yajarvis-jellyfin-music"
PLUGIN = "jellyfin-music"


def local_ip(value):
    ip = ipaddress.IPv4Address(value)
    if not any(ip in ipaddress.ip_network(net)
               for net in ("192.168.0.0/16", "10.0.0.0/8", "172.16.0.0/12")):
        raise argparse.ArgumentTypeError("Укажите локальный IPv4-адрес колонки.")
    return str(ip)


def install(host, port, password):
    # Connect directly to the chosen station. No redirects, proxies or cookie files.
    conn = http.client.HTTPConnection(host, port, timeout=90)
    headers = {"Content-Type": "application/json", "X-Jarvis": "1"}

    def post(path, fields):
        conn.request("POST", path, json.dumps(fields).encode(), headers)
        response = conn.getresponse()
        body = json.loads(response.read())
        if response.status != 200 or body.get("error"):
            raise SystemExit(body.get("error") or f"HTTP {response.status}")
        return response, body

    try:
        login, _ = post("/api/login", {"password": password})
        cookies = SimpleCookie(login.getheader("Set-Cookie", ""))
        if not cookies:
            raise SystemExit("Панель не вернула сеанс. Установка отменена.")
        headers["Cookie"] = cookies.output(header="", sep=";", attrs=[]).strip()
        _, result = post("/api/plugins/install", {"repo": REPO, "id": PLUGIN})
        plugin = result.get("plugin", {})
        if not result.get("ok") or plugin.get("id") != PLUGIN:
            raise SystemExit("Проверьте результат установки в панели YaJarvis.")
        return plugin["version"]
    finally:
        conn.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("station", type=local_ip, help="Локальный IPv4-адрес колонки")
    parser.add_argument("--port", type=int, default=8080)
    args = parser.parse_args()
    if not 1 <= args.port <= 65535:
        parser.error("Неверный порт панели.")
    url = f"http://{args.station}:{args.port}"
    print(f"Установка последнего релиза {REPO} на {url}.")
    print("Права плагина — команды, локальная сеть, хранилище и таймеры.")
    print("Проверьте адрес. HTTP без шифрования, используйте только доверенную домашнюю сеть.")
    try:
        secret = getpass.getpass("Пароль панели YaJarvis (Enter для отмены) — ")
        if not secret:
            raise SystemExit("Установка отменена.")
        version = install(args.station, args.port, secret)
        print(f"Установлен Jellyfin {version}. Настройки — {url}/plugins/{PLUGIN}")
    except (OSError, http.client.HTTPException, ValueError) as error:
        raise SystemExit("Проверьте адрес и доступность панели YaJarvis.") from error
