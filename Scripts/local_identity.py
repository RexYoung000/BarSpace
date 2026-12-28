"""Select an existing local signing identity. No key export, creation, or portal access."""
from datetime import datetime
from pathlib import Path
import os
import re
import subprocess
import sys

LOCAL_CONFIG = Path(__file__).resolve().parents[1] / "Config/Local.xcconfig"


def configured_team(config, env_team):
    """Use the same literal team as Xcode. Never let a stale shell override it."""
    if env_team is not None and not re.fullmatch(r"[A-Z0-9]{10}", env_team):
        raise ValueError("BARSPACE_TEAM 必须是十位开发团队 ID")
    if not os.path.lexists(config):
        return env_team
    lines = [line.partition("//")[0].strip() for line in config.read_text().splitlines()]
    entries = [line for line in lines if re.match(r"DEVELOPMENT_TEAM\b", line)]
    match = re.fullmatch(r"DEVELOPMENT_TEAM\s*=\s*([A-Z0-9]{10})", entries[0]) if len(entries) == 1 else None
    if not match:
        raise ValueError("Config/Local.xcconfig 需要一条明确的 DEVELOPMENT_TEAM 设置")
    if env_team is not None and env_team != match[1]:
        raise ValueError("BARSPACE_TEAM 与本机开发团队不一致，已停止签名")
    return match[1]


def output(*args, **kwargs):
    return subprocess.check_output(args, text=True, stderr=subprocess.DEVNULL, **kwargs)


def find_identity(team_hint, *, distribution=False):
    kind = "Developer ID Application" if distribution else "Apple Development"
    available = output("/usr/bin/security", "find-identity", "-v", "-p", "codesigning")
    candidates = output("/usr/bin/security", "find-certificate", "-a", "-c", kind + ":", "-p")
    valid = []
    for pem in re.findall("-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----", candidates, re.S):
        info = output("/usr/bin/openssl", "x509", "-noout", "-subject", "-enddate",
                      "-fingerprint", "-sha1", input=pem)
        team = re.search(r"\bOU\s*=\s*([A-Z0-9]{10})\b", info)
        fingerprint = re.search(r"(?i)fingerprint=([:0-9a-f]+)", info)
        expiration = re.search(r"notAfter=(.+)", info)
        if not (team and fingerprint and expiration):
            continue
        if team_hint and team[1] != team_hint:
            continue
        sha1 = fingerprint[1].replace(":", "").upper()
        if not re.search(rf'{sha1}\s+"{re.escape(kind)}: ', available):
            continue
        expires = datetime.strptime(expiration[1], "%b %d %H:%M:%S %Y GMT")
        valid.append((expires, team[1], sha1))
    if not valid:
        raise ValueError(f"未找到匹配团队的有效 {kind} 身份，请检查团队、证书和私钥")
    if len({team for _, team, _ in valid}) > 1:
        raise ValueError("存在多个开发团队，请在 Config/Local.xcconfig 或 BARSPACE_TEAM 中指定团队")
    return max(valid)[1:]


if __name__ == "__main__":
    try:
        if sys.argv[1:] not in ([], ["--github"]):
            raise ValueError("未知签名参数")
        team = configured_team(LOCAL_CONFIG, os.environ.get("BARSPACE_TEAM"))
        if sys.argv[1:] and not team:
            raise ValueError("发行构建必须指定签名团队")
        print(*find_identity(team, distribution=bool(sys.argv[1:])))
    except ValueError as exc:
        sys.exit(str(exc) + "。可用 Scripts/build --standalone 构建不带共享存储的版本。")
    except (OSError, subprocess.CalledProcessError):
        sys.exit("无法读取本机签名配置或钥匙串，已停止签名。")
