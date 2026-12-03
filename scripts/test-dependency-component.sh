#!/bin/bash
# 复用当前 worktree 标准 build-appstore 的依赖对象，不链接 App 入口或运行 XCTest host。
# 在全新目录运行；空白环境 + OS 文件和网络限制，防止组件回退到用户数据路径。
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
source "$root/scripts/lib/debug-build-environment.sh"
starcat_select_stable_xcode
dd="$root/build/DerivedData-Sandbox"
products="$dd/Build/Products/Debug"
fixture="$(mktemp -d /private/tmp/starcat-dep.XXXXXX)"
trap 'rm -rf "$fixture"' EXIT
mkdir "$fixture/home" "$fixture/tmp"
case "$1" in
  zip)
    package=ZIPFoundation
    sources=("$root"/Starcat/Shared/Services/RepoContextPacker/{,Internal/,Models/,Protocols/,Rules/}*.swift)
    sources+=("$root/scripts/tests/ZipContextSmoke.swift")
    flags=(-lcompression)
    ;;
  grdb)
    package=GRDB.swift
    sources=("$root/Starcat/Core/Database/Migrations/DatabaseMigrationsV1.swift"
             "$root/Starcat/Core/Cache/CacheJSONCodec.swift" "$root/Starcat/Core/Models/GitHubStarListAIAutoIgnoredRepo.swift"
             "$root/Starcat/Core/Database/Models/AwesomeRecords.swift" "$root/scripts/tests/GRDBMigrationSmoke.swift")
    flags=(-I "$dd/SourcePackages/checkouts/GRDB.swift/Sources/GRDBSQLite" -lsqlite3)
    ;;
  *) exit 2 ;;
esac
checkout="$dd/SourcePackages/checkouts/$package"
revision="$(python3 -I -c 'import json,sys; print(next(p["state"]["revision"] for p in json.load(open(sys.argv[1]))["pins"] if p["identity"] == sys.argv[2].lower()))' "$root/Configs/SwiftPackages.resolved" "$package")"
[[ "$(git -C "$checkout" rev-parse HEAD)" == "$revision" ]] || { printf '先执行 make build-appstore 以匹配受控锁\n' >&2; exit 1; }
xcrun swiftc -parse-as-library -target arm64-apple-macos15 -I "$products" "${flags[@]}" "${sources[@]}" "$products/${package%.swift}.o" -o "$fixture/smoke"
profile="$root/scripts/tests/component-fixture.sb"
cd "$fixture"
env -i PATH=/usr/bin:/bin HOME="$fixture/home" CFFIXED_USER_HOME="$fixture/home" TMPDIR="$fixture/tmp" \
  /usr/bin/sandbox-exec -D ROOT="$fixture" -f "$profile" "$fixture/smoke" "$fixture"
