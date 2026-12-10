#!/usr/bin/env python3
"""核对主 App 的 CloudKit 签名，或准备 Direct Production 的签名权限。

检查模式从已签名的 .app 取证，准备模式从本机 profile 和发布模板生成 entitlement。
报告不含描述文件内容、证书、设备列表或账号标识。
"""

from __future__ import annotations

import argparse
import plistlib
import re
import subprocess
import tempfile
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path


APP_IDENTIFIER = "com.apple.application-identifier"
SANDBOX = "com.apple.security.app-sandbox"
CLOUD_SERVICES = "com.apple.developer.icloud-services"
CLOUD_ENVIRONMENT = "com.apple.developer.icloud-container-environment"
PRODUCTION_CONTAINERS = "com.apple.developer.icloud-container-identifiers"
DEVELOPMENT_CONTAINERS = "com.apple.developer.icloud-container-development-container-identifiers"
BUSINESS_CONTAINER = "STARCAT_ICLOUD_BUSINESS_CONTAINER"
BUSINESS_ENVIRONMENT = "STARCAT_ICLOUD_BUSINESS_ENVIRONMENT"
DIRECT_BUNDLE_ID = "com.starcat.app.direct"


@dataclass(frozen=True)
class SignedApp:
    """保留门禁所需的签名资料。原始键值留在进程内，不写入报告。"""

    info: dict
    authority: str
    team: str
    signature_valid: bool
    entitlements: dict
    profile: dict | None
    signer_certificate: bytes | None = None


def run_tool(*command: str) -> subprocess.CompletedProcess:
    """把系统诊断留在进程内，避免将完整证书名称或 profile 内容传到终端。"""
    return subprocess.run(command, capture_output=True, timeout=30, check=False)


def read_plist(data: bytes) -> dict:
    """拒绝无法解码或结构异常的证据，避免把解析错误当作缺少某个普通字段。"""
    value = plistlib.loads(data)
    if not isinstance(value, dict):
        raise ValueError("expected a property-list dictionary")
    return value


def read_profile(path: Path) -> dict:
    """通过系统 CMS 解码读取本机或 App 内嵌的描述文件。"""
    result = run_tool("/usr/bin/security", "cms", "-D", "-i", str(path))
    if result.returncode:
        raise ValueError("无法解码 provisioning profile")
    return read_plist(result.stdout)


def inspect_app(app: Path, *, verify_profile_certificate: bool) -> SignedApp:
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
    profile_path = contents / "embedded.provisionprofile"
    profile = read_profile(profile_path) if profile_path.is_file() else None
    signer_certificate = None
    if verify_profile_certificate and profile is not None:
        # 同一 Team 可有多张 Developer ID 证书，签名完整性通过也不能代替 profile 授权。
        with tempfile.TemporaryDirectory() as temp:
            prefix = Path(temp) / "certificate"
            result = run_tool("/usr/bin/codesign", "-d", f"--extract-certificates={prefix}", str(app))
            leaf = Path(f"{prefix}0")
            if not result.returncode and leaf.is_file():
                signer_certificate = leaf.read_bytes()
    return SignedApp(info, authority, team, signature.returncode == 0, entitlements, profile, signer_certificate)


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


def profile_issues(profile: dict, app_identifier: str, channel: str, container: str, environment: str) -> list[str]:
    """复用描述文件校验，分别覆盖签名前准备与最终签名检查。"""
    entitlements = profile.get("Entitlements")
    if not isinstance(entitlements, dict):
        return ["profile 缺少 entitlement 字典"]
    issues = []
    if not app_identifier or entitlements.get(APP_IDENTIFIER) != app_identifier:
        issues.append("profile 与签入的 App ID 不匹配")
    expiration = profile.get("ExpirationDate")
    if isinstance(expiration, datetime) and expiration.tzinfo is None:
        expiration = expiration.replace(tzinfo=timezone.utc)
    if not isinstance(expiration, datetime) or expiration <= datetime.now(timezone.utc):
        issues.append("profile 已过期或缺少有效期限")
    if environment == "Production":
        if channel == "direct" and profile.get("ProvisionsAllDevices") is not True:
            issues.append("Direct Production 需要 Developer ID provisioning profile")
        if channel == "store" and ("ProvisionsAllDevices" in profile or "ProvisionedDevices" in profile):
            issues.append("App Store Production 需要未绑定设备的分发 profile")
    return issues + cloudkit_issues(entitlements, container, environment, profile=True)


def prepare_direct_entitlements(profile_path: Path, template: Path, output: Path, container: str) -> list[str]:
    """保留模板中的 App Groups，仅加入最终发布需要的 CloudKit 权限。"""
    profile = read_profile(profile_path)
    profile_entitlements = profile.get("Entitlements")
    app_identifier = profile_entitlements.get(APP_IDENTIFIER) if isinstance(profile_entitlements, dict) else None
    if not isinstance(app_identifier, str):
        return ["profile 缺少 Direct App ID"]
    team, _, bundle = app_identifier.partition(".")
    if not team or team not in strings(profile.get("TeamIdentifier")) or bundle != DIRECT_BUNDLE_ID:
        return ["profile 的 App ID 与 Direct Release 不匹配"]
    issues = profile_issues(profile, app_identifier, "direct", container, "Production")
    if issues:
        return issues

    entitlements = read_plist(template.read_bytes())
    # profile 可使用通配服务或列举多个容器，签名只声明本次 App 使用的值。
    entitlements.update({
        APP_IDENTIFIER: app_identifier,
        CLOUD_SERVICES: ["CloudKit"],
        CLOUD_ENVIRONMENT: "Production",
        PRODUCTION_CONTAINERS: [container],
    })
    output.write_bytes(plistlib.dumps(entitlements))
    return []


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
    # 业务客户端从这两个键选择容器；历史 Development 探针按原有签名契约验证。
    if channel == "direct" and not debug:
        if app.info.get(BUSINESS_CONTAINER) != container:
            issues.append("Info.plist 的业务容器缺失或不匹配")
        if app.info.get(BUSINESS_ENVIRONMENT) != environment:
            issues.append("Info.plist 的业务环境缺失或不匹配")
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
    issues.extend(profile_issues(app.profile, app_identifier, channel, container, environment))
    if channel == "direct" and not debug:
        certificates = app.profile.get("DeveloperCertificates")
        if not app.signer_certificate or not isinstance(certificates, list) or app.signer_certificate not in certificates:
            issues.append("Developer ID 签名证书与 profile 不匹配")
    return issues


def main(argv: list[str] | None = None) -> int:
    """输出签名权限准备或最终签名静态检查的结果。"""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--store-app", type=Path, help="已签名的 Store 主 App")
    parser.add_argument("--direct-app", type=Path, help="已签名的 Direct 主 App")
    parser.add_argument(
        "--prepare-direct-entitlements", type=Path, nargs=3, metavar=("PROFILE", "TEMPLATE", "OUTPUT"),
        help="校验 Direct Production profile 并生成主 App 签名权限",
    )
    parser.add_argument("--container", required=True, help="获准检查的完整 iCloud 容器 ID")
    parser.add_argument("--environment", choices=["Development", "Production"], required=True)
    args = parser.parse_args(argv)
    if not re.fullmatch(r"iCloud\.[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*", args.container):
        parser.error("--container 必须为显式 iCloud 容器 ID")

    if args.prepare_direct_entitlements:
        if args.direct_app or args.store_app or args.environment != "Production":
            parser.error("准备签名权限只适用于 Direct Production，须独立于 App 检查执行")
        try:
            issues = prepare_direct_entitlements(*args.prepare_direct_entitlements, args.container)
        except (OSError, ValueError, plistlib.InvalidFileException, subprocess.TimeoutExpired):
            issues = ["无法读取描述文件或生成 Direct 签名权限"]
        for issue in issues:
            print(f"  - {issue}")
        return int(bool(issues))
    if not args.direct_app and not args.store_app:
        parser.error("请至少提供 --direct-app 或 --store-app")

    failed = False
    teams = set()
    for channel, path in (("store", args.store_app), ("direct", args.direct_app)):
        if path is None:
            continue
        try:
            app = inspect_app(
                path.resolve(), verify_profile_certificate=channel == "direct" and args.environment == "Production",
            )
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
