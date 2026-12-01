#!/usr/bin/env python3
"""只读核对两渠道主 App 的 CloudKit 签名和嵌入描述文件。

输入为待测的已签名 .app。工具只输出渠道、环境与检查结果，不输出描述文件、
证书、设备列表或账号标识。签名检查通过后仍需以测试账号双向实测读写。
"""

from __future__ import annotations

import argparse
import plistlib
import re
import subprocess
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path


APP_IDENTIFIER = "com.apple.application-identifier"
SANDBOX = "com.apple.security.app-sandbox"
CLOUD_SERVICES = "com.apple.developer.icloud-services"
CLOUD_ENVIRONMENT = "com.apple.developer.icloud-container-environment"
PRODUCTION_CONTAINERS = "com.apple.developer.icloud-container-identifiers"
DEVELOPMENT_CONTAINERS = "com.apple.developer.icloud-container-development-container-identifiers"


@dataclass(frozen=True)
class SignedApp:
    """保留门禁所需的签名资料。原始键值留在进程内，不写入报告。"""

    info: dict
    authority: str
    team: str
    signature_valid: bool
    entitlements: dict
    profile: dict | None


def run_tool(*command: str) -> subprocess.CompletedProcess:
    """把系统诊断留在进程内，避免将完整证书名称或 profile 内容传到终端。"""
    return subprocess.run(command, capture_output=True, timeout=30, check=False)


def read_plist(data: bytes) -> dict:
    """拒绝无法解码或结构异常的证据，避免把解析错误当作缺少某个普通字段。"""
    value = plistlib.loads(data)
    if not isinstance(value, dict):
        raise ValueError("expected a property-list dictionary")
    return value


def inspect_app(app: Path) -> SignedApp:
    """从最终 .app 的签名、封装与嵌入 profile 取证，不构建或运行样本。"""
    contents = app / "Contents"
    info = read_plist((contents / "Info.plist").read_bytes())
    identity = run_tool("/usr/bin/codesign", "-dvv", str(app))
    if identity.returncode:
        raise ValueError("无法读取 App 签名")
    identity_lines = identity.stderr.decode(errors="replace").splitlines()
    authority = next(
        (line.removeprefix("Authority=").partition(":")[0] for line in identity_lines
         if line.startswith("Authority=")),
        "",
    )
    team = next(
        (line.removeprefix("TeamIdentifier=") for line in identity_lines if line.startswith("TeamIdentifier=")),
        "",
    )
    signature = run_tool("/usr/bin/codesign", "--verify", "--deep", "--strict", str(app))
    signed_entitlements = run_tool("/usr/bin/codesign", "-d", "--entitlements", ":-", str(app))
    if signed_entitlements.returncode:
        raise ValueError("无法读取签入的 entitlement")
    entitlements = read_plist(signed_entitlements.stdout) if signed_entitlements.stdout else {}
    profile = None
    profile_path = contents / "embedded.provisionprofile"
    if profile_path.is_file():
        signed_profile = run_tool("/usr/bin/security", "cms", "-D", "-i", str(profile_path))
        if signed_profile.returncode:
            raise ValueError("无法解码嵌入的 provisioning profile")
        profile = read_plist(signed_profile.stdout)
    return SignedApp(info, authority, team, signature.returncode == 0, entitlements, profile)


def strings(value: object) -> list[str]:
    """profile 可以用数组列举许可环境，最终签入的环境则是单个字符串。"""
    if isinstance(value, str):
        return [value]
    if isinstance(value, list) and all(isinstance(item, str) for item in value):
        return value
    return []


def cloudkit_issues(entitlements: dict, container: str, environment: str, *, profile: bool) -> list[str]:
    """检查每份证据显式授权了所选容器和环境，避免把两套环境误当成同一个库。"""
    scope = "profile" if profile else "签名"
    allowed_containers = entitlements.get(PRODUCTION_CONTAINERS)
    if environment == "Development":
        allowed_containers = entitlements.get(DEVELOPMENT_CONTAINERS, allowed_containers)
    environments = entitlements.get(CLOUD_ENVIRONMENT)
    environment_matches = environments == environment
    if profile:
        environment_matches = environment in strings(environments)
    issues = []
    services = entitlements.get(CLOUD_SERVICES)
    # Apple 的 profile 可用 "*" 许可服务，App 的最终签名仍须显式声明 CloudKit。
    if "CloudKit" not in strings(services) and not (profile and services == "*"):
        issues.append(f"{scope}缺少 CloudKit 服务")
    if container not in strings(allowed_containers):
        issues.append(f"{scope}不包含指定容器")
    if not environment_matches:
        issues.append(f"{scope}未显式授权 {environment} 环境")
    return issues


def signing_issues(app: SignedApp, channel: str, container: str, environment: str) -> list[str]:
    """Development 使用渠道 Debug 身份；Production 使用各自最终分发签名。"""
    debug = environment == "Development"
    expected_bundle = f"com.starcat.app.{channel}" + (".debug" if debug else "")
    expected_authority = "Apple Development" if debug else {
        "store": "Apple Distribution",
        "direct": "Developer ID Application",
    }[channel]
    issues = []
    if app.info.get("CFBundleIdentifier") != expected_bundle:
        issues.append(f"需要 Bundle ID {expected_bundle}")
    if app.authority != expected_authority:
        issues.append(f"需要 {expected_authority} 签名")
    if not app.signature_valid:
        issues.append("App 代码签名完整性检查失败")
    if app.entitlements.get(SANDBOX, False) != (channel == "store"):
        issues.append("App Sandbox 与渠道不符")
    app_identifier = app.entitlements.get(APP_IDENTIFIER)
    if not app.team or app_identifier != f"{app.team}.{expected_bundle}":
        issues.append("签入的 App ID 与 Team 或 Bundle ID 不匹配")
    issues.extend(cloudkit_issues(app.entitlements, container, environment, profile=False))
    if app.profile is None:
        return issues + ["缺少嵌入的 provisioning profile"]
    entitlements = app.profile.get("Entitlements")
    if not isinstance(entitlements, dict):
        return issues + ["profile 缺少 entitlement 字典"]
    if not app_identifier or entitlements.get(APP_IDENTIFIER) != app_identifier:
        issues.append("profile 与签入的 App ID 不匹配")
    expiration = app.profile.get("ExpirationDate")
    if isinstance(expiration, datetime) and expiration.tzinfo is None:
        expiration = expiration.replace(tzinfo=timezone.utc)
    if not isinstance(expiration, datetime) or expiration <= datetime.now(timezone.utc):
        issues.append("profile 已过期或缺少有效期限")
    if not debug:
        if channel == "direct" and app.profile.get("ProvisionsAllDevices") is not True:
            issues.append("Direct Production 需要 Developer ID provisioning profile")
        if channel == "store" and ("ProvisionsAllDevices" in app.profile or "ProvisionedDevices" in app.profile):
            issues.append("App Store Production 需要未绑定设备的分发 profile")
    return issues + cloudkit_issues(entitlements, container, environment, profile=True)


def main(argv: list[str] | None = None) -> int:
    """输出签名预检的结果，退出 0 仅表示两份静态证据满足本关的签名前置条件。"""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--store-app", type=Path, required=True, help="已签名的 Store 主 App")
    parser.add_argument("--direct-app", type=Path, required=True, help="已签名的 Direct 主 App")
    parser.add_argument("--container", required=True, help="获准检查的完整 iCloud 容器 ID")
    parser.add_argument("--environment", choices=["Development", "Production"], required=True)
    args = parser.parse_args(argv)
    if not re.fullmatch(r"iCloud\.[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*", args.container):
        parser.error("--container 必须为显式 iCloud 容器 ID")

    failed = False
    teams = set()
    for channel, path in (("store", args.store_app), ("direct", args.direct_app)):
        try:
            app = inspect_app(path.resolve())
            issues = signing_issues(app, channel, args.container, args.environment)
            teams.add(app.team)
        except (OSError, ValueError, plistlib.InvalidFileException, subprocess.TimeoutExpired):
            issues = ["无法读取或解析已签名 App 的本地证据"]
        if issues:
            failed = True
            print(f"{channel} {args.environment}：阻断")
            for issue in issues:
                print(f"  - {issue}")
        else:
            print(f"{channel} {args.environment}：签名预检通过")
    if len(teams) > 1:
        failed = True
        print("两渠道签名 Team 不一致")
    print("CloudKit 私有容器运行时双向读写：本工具未执行")
    return int(failed)


if __name__ == "__main__":
    raise SystemExit(main())
