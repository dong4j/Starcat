"""验证 CloudKit 签名预检的真实 CLI 路径和失败原因，系统命令使用本地替身。"""

from __future__ import annotations

import importlib.util
import io
import plistlib
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from datetime import datetime
from pathlib import Path
from unittest.mock import patch


SCRIPTS = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("cloudkit_signing", SCRIPTS / "check-cloudkit-signing.py")
signing = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = signing
SPEC.loader.exec_module(signing)

CONTAINER = "iCloud.com.example.starcat-probe"


class CloudKitSigningTests(unittest.TestCase):
    """构造两个渠道的独立 .app 夹具，覆盖授权、隔离和报告脱敏。"""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.fixtures = {}
        self.command = patch.object(signing, "run_tool", side_effect=self.run_tool)
        self.command.start()
        self.addCleanup(self.command.stop)

    def make_app(self, channel, environment="Production", team="TEAM000001"):
        """按指定渠道和环境建立显式 App ID 及模拟 profile。"""
        debug = environment == "Development"
        bundle_id = f"com.starcat.app.{channel}" + (".debug" if debug else "")
        app = self.root / f"{channel}.app"
        contents = app / "Contents"
        contents.mkdir(parents=True)
        (contents / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": bundle_id}))
        (contents / "embedded.provisionprofile").touch()
        authority = "Apple Development" if debug else {
            "store": "Apple Distribution",
            "direct": "Developer ID Application",
        }[channel]
        containers_key = signing.DEVELOPMENT_CONTAINERS if debug else signing.PRODUCTION_CONTAINERS
        entitlements = {
            signing.APP_IDENTIFIER: f"{team}.{bundle_id}",
            signing.SANDBOX: channel == "store",
            signing.CLOUD_SERVICES: ["CloudKit"],
            signing.CLOUD_ENVIRONMENT: environment,
            containers_key: [CONTAINER],
        }
        profile = {
            "Name": "private-profile-name",
            "ExpirationDate": datetime(2099, 1, 1),
            "Entitlements": {**entitlements, signing.CLOUD_ENVIRONMENT: [environment]},
        }
        if not debug and channel == "direct":
            profile["ProvisionsAllDevices"] = True
        self.fixtures[channel] = {
            "team": team, "authority": authority, "entitlements": entitlements, "profile": profile,
        }
        return self.fixtures[channel]

    def run_tool(self, *command):
        """模拟 macOS 的只读查询，并用敏感样本确认输出脱敏。"""
        tool, operation, *arguments = command
        path = Path(arguments[-1])
        app = path.parents[1] if tool == "/usr/bin/security" else path
        fixture = self.fixtures[app.stem]
        if tool == "/usr/bin/security" and operation == "cms":
            return subprocess.CompletedProcess(command, 0, plistlib.dumps(fixture["profile"]), b"")
        if operation == "-dvv":
            details = f"Authority={fixture['authority']}: private-certificate-name\nTeamIdentifier={fixture['team']}\n"
            return subprocess.CompletedProcess(command, 0, b"", details.encode())
        if operation == "-d":
            return subprocess.CompletedProcess(command, 0, plistlib.dumps(fixture["entitlements"]), b"")
        if operation == "--verify":
            return subprocess.CompletedProcess(command, int(fixture.get("invalid_signature", False)), b"", b"")
        self.fail(f"unexpected command {command}")

    def check(self, environment="Production"):
        """走真实入口，断言报告只包含必要的检查信息。"""
        output = io.StringIO()
        with redirect_stdout(output):
            status = signing.main([
                "--store-app", str(self.root / "store.app"),
                "--direct-app", str(self.root / "direct.app"),
                "--container", CONTAINER,
                "--environment", environment,
            ])
        report = output.getvalue()
        for private in ("private-profile-name", "private-certificate-name", CONTAINER, str(self.root)):
            self.assertNotIn(private, report)
        self.assertIn("私有容器运行时双向读写：本工具未执行", report)
        return status, report

    def test_production_checks_both_distribution_signatures(self):
        self.make_app("store")
        self.make_app("direct")
        status, report = self.check()
        self.assertEqual(status, 0)
        self.assertEqual(report.count("签名预检通过"), 2)

    def test_development_samples_do_not_pass_as_production(self):
        self.make_app("store", "Development")
        self.make_app("direct", "Development")
        self.assertEqual(self.check("Development")[0], 0)
        status, report = self.check()
        self.assertEqual(status, 1)
        self.assertIn("需要 Developer ID Application 签名", report)
        self.assertIn("签名未显式授权 Production 环境", report)

    def test_development_profile_accepts_apple_service_wildcard(self):
        store = self.make_app("store", "Development")
        direct = self.make_app("direct", "Development")
        for app in (store, direct):
            app["profile"]["Entitlements"][signing.CLOUD_SERVICES] = "*"
        status, report = self.check("Development")
        self.assertEqual(status, 0)
        self.assertEqual(report.count("签名预检通过"), 2)

    def test_service_wildcard_in_profile_still_requires_cloudkit_in_app_signatures(self):
        store = self.make_app("store", "Development")
        direct = self.make_app("direct", "Development")
        for app in (store, direct):
            app["profile"]["Entitlements"][signing.CLOUD_SERVICES] = "*"
        del store["entitlements"][signing.CLOUD_SERVICES]
        direct["entitlements"][signing.CLOUD_SERVICES] = "*"
        status, report = self.check("Development")
        self.assertEqual(status, 1)
        self.assertEqual(report.count("签名缺少 CloudKit 服务"), 2)
        self.assertNotIn("profile缺少 CloudKit 服务", report)

    def test_wrong_container_in_profile_blocks_even_when_signed_entitlement_matches(self):
        self.make_app("store")
        direct = self.make_app("direct")
        direct["profile"]["Entitlements"][signing.PRODUCTION_CONTAINERS] = ["iCloud.com.example.other"]
        status, report = self.check()
        self.assertEqual(status, 1)
        self.assertIn("profile不包含指定容器", report)

    def test_mismatched_teams_block_the_pair(self):
        self.make_app("store")
        self.make_app("direct", team="TEAM000002")
        status, report = self.check()
        self.assertEqual(status, 1)
        self.assertIn("两渠道签名 Team 不一致", report)

    def test_absent_developer_id_profile_blocks_direct(self):
        self.make_app("store")
        self.make_app("direct")
        (self.root / "direct.app" / "Contents" / "embedded.provisionprofile").unlink()
        status, report = self.check()
        self.assertEqual(status, 1)
        self.assertIn("缺少嵌入的 provisioning profile", report)

    def test_expired_profile_and_invalid_signature_are_reported(self):
        store = self.make_app("store")
        self.make_app("direct")
        store["invalid_signature"] = True
        store["profile"]["ExpirationDate"] = datetime(2000, 1, 1)
        status, report = self.check()
        self.assertEqual(status, 1)
        self.assertIn("App 代码签名完整性检查失败", report)
        self.assertIn("profile 已过期", report)


if __name__ == "__main__":
    unittest.main()
