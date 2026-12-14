# Relay CI 与发布

## 自动版本号

`/scripts/ci-version.sh` 使用完整 Git 历史计算提交数：

- 普通分支提交：版本为 `0.1.<提交总数>`，例如 `0.1.42`。
- `vX.Y.Z` 标签构建：版本使用标签去掉 `v` 后的值，例如 `v1.2.0` 生成 `1.2.0`。
- `CFBundleVersion` 始终使用提交数，作为单调递增的构建号。
- 可通过 `RELAY_VERSION` 覆盖营销版本；可通过 `RELAY_VERSION_PREFIX` 修改普通提交的主/次版本前缀。

版本计算依赖完整 Git 历史，因此 GitHub Actions 使用 `fetch-depth: 0`。

## GitHub Actions

`.github/workflows/build.yml` 在以下场景运行：

- `main` 分支 push：构建并上传 macOS Apple Silicon zip artifact，构建成功后自动创建 `v0.1.<提交数>` 标签并发布 GitHub Release。
- Pull Request：构建验证，不发布 Release。
- 推送 `vX.Y.Z` 标签：构建并发布对应 GitHub Release，附带带版本号的 zip 包和构建元数据文件。
- 手动运行：执行一次构建验证，不发布 Release。

如果同一个版本的 Release 已存在，发布 job 会幂等退出，不会覆盖已有附件。需要重发时应增加提交或推送新的显式版本标签。

ZIP 和 DMG 包含同一份 ad-hoc 签名的 `Relay.app`。当前设计没有 Developer ID 证书或公证流程；这与项目的 GitHub Releases 首期发布决策一致。用户首次打开时可能需要在 macOS 的“隐私与安全性”中手动允许。

CI 构建使用 GitHub Actions 的 `xcode-27` arm64 runner，因为 `Package.swift` 的最低 macOS 部署目标为 27.0；`macos-26` 的 SDK 无法满足该目标。

## 应用图标

正式图标为「接力」默认外观的静态 `Resources/AppIcon.icns`，含 16、32、128、256、512 pt 的 1×/2× 图像。`Resources/AppIcon.png` 是 1024×1024 透明底母图，不随应用分发。`scripts/package-app.sh` 检查 ICNS 格式，将图标复制到 `Relay.app/Contents/Resources/AppIcon.icns`，并写入 `CFBundleIconFile=AppIcon.icns`，随后对完整应用包签名。应用图标不替换菜单栏按钮或页面内的功能图标。

DMG 文件本身使用同一正式图标的精简副本。`scripts/set-dmg-icon.swift` 用 `iconutil` 保留 16、32、128、256 pt 的 1×/2× 图像（最高 512 像素），再通过 `hdiutil udifrez` 将 `icns`（ID `-16455`）嵌入 UDIF 文件内容。脚本读回比对精简副本并确认既有磁盘资源未改变，不依赖文件扩展属性或本机 Finder 资源分叉。应用内仍为完整 ICNS。嵌入失败会停止打包，最终 ZIP/DMG 校验值在图标嵌入完成后生成。已发布的旧 DMG 不会因此自动改变。

`scripts/test-dmg-icon.sh` 创建临时 DMG，按文件字节复制模拟发布下载，确认图标仍匹配、映像校验通过，非法图标输入被拒绝且映像未改变；CI 在打包前运行。本项不代替 Finder 的实际显示验收。现有 hdiutil 路线沿用打包工具；macOS 27 提示其已弃用，但当前系统仍提供这些命令。

测试镜像与正式 DMG 统一通过 `scripts/create-dmg.sh` 创建。遇到明确的 `hdiutil: create failed - Resource busy` 时最多尝试 5 次，间隔 2/4/6/8 秒；每次使用独立临时文件，仅成功后交付目标路径，失败清理临时文件。其他错误立即终止，持续占用仍阻止发布；图标与 SHA-256 校验继续执行。CI 先运行 `bash scripts/test-dmg-creation.sh` 验证恢复、重试上限、其他错误、残留清理及已有文件保护。

## 本地打包

在 macOS 上执行：

```bash
scripts/package-app.sh
```

默认产物写入 `.build/package/`。需要 Swift 和 macOS 的 `strip`、`lipo`、`codesign`、`ditto`、`hdiutil`、`iconutil` 工具。

只构建 `arm64`，发现其他架构或通用二进制时停止打包。默认 Release 使用 `-Osize`，在签名前仅剥离打包副本的调试和本地符号，保留 SwiftPM 构建目录中的原始可执行文件和 dSYM。`SWIFT_CONFIGURATION=debug` 不执行这两项优化。脚本验证签名后生成 ZIP 和 ULMO（LZMA）DMG，并输出可执行文件、ZIP 和 DMG 的字节数；比较体积时使用同一种产物。

Release 附件命名示例：

```text
Relay-1.2.3-macos-arm64.zip
Relay-1.2.3-macos-arm64.dmg
Relay-1.2.3-metadata.txt
Relay-1.2.3-sha256.txt
```

其中 DMG 内同时包含 `Relay.app` 和指向 `/Applications` 的快捷入口，适合普通用户打开后拖动安装；ZIP 保留给脚本、开发者和更新器使用。


## 离线回归验证

在 macOS 上执行：

```bash
scripts/test-regressions.sh
```

脚本使用当前 macOS SDK 和 `swiftc` 编译独立检查程序，不需要 XCTest、第三方依赖或供应商凭据。编译产物、测试 JSON 和模拟凭据只写入随机临时目录，正常结束或测试失败时清理。CI 在打包前运行相同检查，失败会阻止打包/发布。

覆盖范围：

- 凭据文件损坏/未知版本后不可被后续保存覆盖；加载可重试；写入/删除失败时缓存和磁盘保持一致；目录/文件权限为 0700/0600。
- 账号元数据、快照、每日历史、设置、删除标记及同步合并的失败写入不污染 repository 内存。
- 导入账号可补录本机凭据；编辑失败恢复旧凭据或删除本次新凭据；回滚失败单独报错。
- 两个独立本地仓库交替读取、合并和写回共享文件，保留远端新增与删除；损坏和未知版本的同步文件不被覆盖。
- 等时间记录确定性合并、删除优先、偏好时间戳兼容，以及保留本机同步开关。
- 启用账号缺快照时汇总不完整；跨日/时区失效不依赖网络；保留旧余额且不把未知消费转为零。

`NSFileCoordinator` 需要系统文件协调服务；部分嵌套沙箱会拒绝协调临时文件，需在允许该服务的 macOS 环境运行。该测试不替代真实双 Mac iCloud 冲突/下载验证、GUI 验收或真实 GitHub Release 发布。

## 同步兼容说明

- 每次导出均在同一文件协调范围内先读、合并、再写回；所有冲突版本校验完成后才修改本地数据，成功写回后才标记冲突已解决。
- 本地与同步 JSON 新增可选 `settingsUpdatedAt`，缺字段的旧文件仍可读取。仅共享偏好实际变化时更新时间，同步开关仍属于本机，不被远端开关覆盖。
- 延续原有秒级 ISO8601 格式；同秒编辑使用确定性内容比较，删除与编辑同秒时删除优先。旧版本客户端不具备新的合并行为，多设备应一并更新。
- 发布 job 使用 `gh release create --repo "$GITHUB_REPOSITORY"`，不依赖下载产物目录中存在 Git checkout。

## 应用内检查更新

Relay 通过右键菜单“检查更新…”或“偏好设置 → 应用更新”读取
`DavisDing/Relay` 的 GitHub Releases API。仅将版本高于当前 `CFBundleShortVersionString`
且包含 `macos-arm64.dmg` 或 `macos-arm64.zip` 的 Release 视为可更新版本。更新器优先下载 DMG，
没有 DMG 时回退到 ZIP。用户确认后，安装包下载到当前用户的 `~/Downloads`，不会覆盖正在运行的应用；
下载完成后由用户退出 Relay，并从 DMG 拖入 `Relay.app`，或解压 ZIP 后替换到 `/Applications`
（或用户实际安装位置）。

当前 Release 使用 ad-hoc 签名，没有 Developer ID 签名与公证，因此暂不做静默替换或自动重启。
2026-10-09 用户明确不使用 Developer ID 或公证，继续“用户确认下载、用户手动安装”。

更新器重新读取精确 Release tag 并绑定版本化文件名/路径，优先校验资产 SHA-256 digest，缺失时读取同 Release 的 `Relay-<version>-sha256.txt`。畸形、缺失或不匹配的校验值、长度不一致或错误来源会阻止文件进入 Downloads，并清理暂存。旧 Release 若没有 digest/checksum，应用内下载被阻止，手动安装不受影响。

GitHub API 限流时，更新器在冷却期使用官方公开 Release 路径：通过同仓库 `/releases/latest` 的 HEAD 跳转发现正式 tag，再从该 tag 的版本化 checksum 获取安装包和摘要。下载再次核对已选 tag 的 checksum；此路径必须发布 checksum 资产，不依赖 API digest/文件长度，仍校验完整文件 SHA-256。普通 HTTP/网络错误、来源变化及畸形 API 数据不启用回退。冷却时间采用 `Retry-After`/`X-RateLimit-Reset`，没有有效头时至少 60 秒。

这些同源未签名校验用于完整性核对，不提供独立发布者身份认证。打包时生成并复算 checksum，构建 job 上传该文件，发布 job 下载后再次复算，再与 ZIP/DMG/metadata 一起发布。

CI 还执行 `scripts/test-contracts.sh` 和 `scripts/test-window-navigation.sh --build-only`；后者仅证明编译成功，真实 GUI 导航仍需有效图形会话，skipped/77 不等于通过。
