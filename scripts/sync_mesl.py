# /// script
# requires-python = ">=3.10"
# dependencies = ["ruamel-yaml>=0.19.1"]
# ///

"""从本机 MESL 订阅缓存同步节点映射和专用 DNS。"""

from __future__ import annotations

import argparse
import http.client
import ipaddress
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from urllib.parse import urlsplit

from ruamel.yaml import YAML
from ruamel.yaml.error import YAMLError

import generate_config as gen


POLICY = "proxy-server-nameserver-policy"
STATE = "x-mesl-sync"
DOMAIN = re.compile(r"[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)+")


def data_directory() -> Path:
    if os.name == "nt":
        return Path(os.environ["ProgramData"]) / "mihomo"
    prefix = subprocess.check_output(["brew", "--prefix"], text=True).strip()
    return Path(prefix) / "etc" / "mihomo"


def read_subscription(cache: Path) -> tuple[dict[str, str], list[str]]:
    if not cache.is_file():
        raise ValueError("未找到订阅缓存，请先在 Mihomo 中更新 mesl 订阅。")
    subscription = YAML(typ="safe").load(cache)
    if not isinstance(subscription, dict) or not isinstance(subscription.get("proxies"), list):
        raise ValueError("订阅缺少 proxies 列表。")
    hosts = subscription.get("hosts", {})
    if not isinstance(hosts, dict):
        raise ValueError("无法识别订阅的 hosts。")

    servers = {}
    for node in subscription["proxies"]:
        server = node.get("server") if isinstance(node, dict) else None
        if not isinstance(server, str) or not server:
            raise ValueError("订阅节点缺少 server。")
        target = hosts.get(server, server)
        try:
            ipaddress.ip_address(target)
        except ValueError:
            pass
        else:
            if target != server:
                raise ValueError("hosts 指向 IP 地址，无法生成域名映射。")
            continue
        if not isinstance(target, str) or not DOMAIN.fullmatch(target) or not DOMAIN.fullmatch(server):
            raise ValueError("无法识别节点域名或 hosts 映射。")
        if hosts.get(target, target) != target:
            raise ValueError("订阅包含多级 hosts 映射，请检查订阅格式。")
        servers[server] = target
    if not servers:
        raise ValueError("订阅中没有可同步的节点域名。")

    dns = subscription.get("dns")
    urls = dns.get("nameserver") if isinstance(dns, dict) else None
    if not isinstance(urls, list) or not urls:
        raise ValueError("订阅缺少 dns.nameserver 列表。")
    nameservers = []
    for url in urls:
        if not isinstance(url, str) or any(char.isspace() for char in url):
            raise ValueError("订阅的 DNS 地址无效。")
        try:
            parsed = urlsplit(url)
            port = parsed.port
        except ValueError:
            raise ValueError("订阅的 DNS 地址无效。") from None
        if (
            parsed.scheme != "https" or not parsed.hostname or port == 0
            or parsed.username is not None or parsed.fragment not in ("", "DIRECT")
        ):
            raise ValueError("仅支持可直连的 HTTPS DNS 地址。")
        nameservers.append(parsed._replace(fragment="DIRECT").geturl())
    return dict(sorted(servers.items())), nameservers


def expressions(servers: dict[str, str]) -> list[str]:
    return [
        f'(select(.server == "{server}") | .server) = "{target}"'
        for server, target in servers.items()
        if server != target
    ]


def update_local(local, servers: dict[str, str], nameservers: list[str]) -> None:
    provider = local["proxy-providers"]["mesl"]
    override = provider.setdefault("override", {})
    rules = override.setdefault("override-expr", [])
    policy = local.setdefault("dns", {}).setdefault(POLICY, {})

    # 记录上一次的输入，避免误删用户已有的表达式或其他提供商的策略。
    previous = provider.get(STATE)
    if previous:
        old = previous["servers"]
        for rule in expressions(old):
            if rule not in rules:
                raise ValueError("上次生成的 MESL 覆写已被修改，请检查本地配置。")
            rules.remove(rule)
        for domain in set(old.values()):
            if policy.get(domain) != previous["nameservers"]:
                raise ValueError("上次生成的 MESL DNS 策略已被修改，请检查本地配置。")
            del policy[domain]

    for domain in sorted(set(servers.values())):
        if domain in policy:
            raise ValueError("节点域名与已有自定义 DNS 策略冲突，请检查本地配置。")
        policy[domain] = nameservers.copy()
    for rule in expressions(servers):
        if rule in rules:
            raise ValueError("节点映射与已有覆写重复，请检查本地配置。")
        rules.append(rule)
    if not rules:
        del override["override-expr"]
    provider[STATE] = {"servers": servers, "nameservers": nameservers}


def controller(config, method: str, path: Path | None = None):
    host, _, port = config["external-controller"].rpartition(":")
    if host != "127.0.0.1" or not port.isdigit():
        raise ValueError("同步需要监听 127.0.0.1 的 Mihomo 控制器。")
    headers = {"Content-Type": "application/json"}
    if config.get("secret"):
        headers["Authorization"] = "Bearer " + config["secret"]
    connection = http.client.HTTPConnection(host, int(port), timeout=30)
    try:
        body = json.dumps({"path": str(path)}) if path else None
        connection.request(method, "/configs", body, headers)
        response = connection.getresponse()
        if method == "GET" and response.status == 200:
            return json.load(response)
        if method != "PUT" or response.status != 204:
            raise RuntimeError(f"Mihomo 控制器请求失败，HTTP {response.status}。")
    finally:
        connection.close()


def deploy(files: dict[Path, Path], installed, runtime: Path) -> None:
    # 临时文件与各自的目标位于同一文件系统。写入或重载失败时恢复原文件。
    backups = {}
    try:
        for dest, candidate in files.items():
            backup = None
            if dest.exists():
                backup = candidate.with_suffix(".bak")
                shutil.copy2(dest, backup)
            if os.name != "nt":
                candidate.chmod(0o600)
            candidate.replace(dest)
            backups[dest] = backup
        controller(installed, "PUT", runtime)
    except Exception:
        for dest, backup in backups.items():
            if backup is None:
                dest.unlink(missing_ok=True)
            else:
                backup.replace(dest)
        raise


def sync(data_dir: Path, dry_run: bool) -> None:
    yaml = gen.build_yaml()
    local = gen.load_yaml(yaml, gen.DEFAULT_LOCAL)
    provider = local.get("proxy-providers", {}).get("mesl")
    if not provider or provider.get("type") != "http" or not provider.get("path"):
        raise ValueError("config.local.yaml 需要名为 mesl 且设置了 path 的 HTTP 订阅。")
    config_path = data_dir / "config.yaml"
    installed = gen.load_yaml(yaml, config_path)
    active = installed.get("proxy-providers", {}).get("mesl", {})
    if active.get("url") != provider.get("url") or active.get("path") != provider["path"]:
        raise ValueError("本地与已安装的 MESL 订阅不一致，请先运行安装脚本。")

    servers, nameservers = read_subscription(data_dir / provider["path"])
    update_local(local, servers, nameservers)
    template = gen.load_yaml(yaml, gen.DEFAULT_TEMPLATE)
    merged = gen.deep_merge(template, local)
    gen.validate_config(merged)
    print(
        f"MESL 共 {len(servers)} 个入口域名，{len(expressions(servers))} 条映射，"
        f"{len(nameservers)} 个 DNS 上游。"
    )
    if merged == installed and gen.load_yaml(yaml, gen.DEFAULT_LOCAL) == local:
        print("映射和配置没有变化，跳过重载。")
        return

    if os.name == "nt":
        kernel = Path(os.environ["ProgramFiles"]) / "mihomo" / "mihomo-windows-amd64.exe"
    else:
        kernel = "mihomo"
    with (
        tempfile.TemporaryDirectory(dir=gen.REPO_ROOT) as repo_tmp,
        tempfile.TemporaryDirectory(dir=data_dir) as data_tmp,
    ):
        overlay = Path(repo_tmp) / "local.yaml"
        output = Path(repo_tmp) / "generated.yaml"
        candidate = Path(data_tmp) / "config.yaml"
        gen.write_yaml(yaml, overlay, local)
        gen.write_yaml(yaml, output, merged)
        shutil.copyfile(output, candidate)
        check = subprocess.run([kernel, "-t", "-d", data_dir, "-f", candidate], capture_output=True)
        if check.returncode:
            raise RuntimeError("Mihomo 配置校验失败，未更新文件。")
        if dry_run:
            print("配置校验通过，预览模式未修改配置。")
            return

        # 仅热重载时沿用控制器当前的 TUN 和模式，磁盘保留启动默认值。
        current = controller(installed, "GET")
        merged["tun"]["enable"] = current["tun"]["enable"]
        merged["mode"] = current["mode"]
        runtime = Path(data_tmp) / "runtime.yaml"
        gen.write_yaml(yaml, runtime, merged)
        files = {gen.DEFAULT_LOCAL: overlay, gen.DEFAULT_OUTPUT: output, config_path: candidate}
        deploy(files, installed, runtime)
    print("已同步 MESL 本地配置，生成运行配置并热重载 Mihomo。")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--data-dir", type=Path, help="指定 Mihomo 数据目录")
    parser.add_argument("--dry-run", action="store_true", help="仅检查变更并校验候选配置")
    args = parser.parse_args()
    try:
        sync((args.data_dir or data_directory()).absolute(), args.dry_run)
    except YAMLError:
        # 解析错误可能包含订阅凭据。
        print("MESL 同步失败，请检查本地配置和订阅缓存的 YAML 格式。", file=sys.stderr)
        return 1
    except Exception as exc:
        message = type(exc).__name__
        if type(exc) in (ValueError, RuntimeError, FileNotFoundError, PermissionError):
            message = str(exc)
        elif isinstance(exc, ConnectionError):
            message = "无法连接 Mihomo 控制器，请确认内核已启动。"
        print(f"MESL 同步失败，{message}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
