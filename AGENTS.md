# 仓库修改说明

1. 修改代码后，更新 `SimpleReader/Resources/Info.plist` 中的构建号（`CFBundleVersion`）。新增功能时同时更新版本号（`CFBundleShortVersionString`）。
2. 每次完成代码修改后，在提交前使用 `mattpocock-skills:code-review` 审查本次改动，检查是否符合仓库规范和任务要求。修复发现的问题后复查相关改动。
3. 审查完成后，将本次代码及配套改动提交到本地 Git。提交前检查暂存区，确保只包含本次任务的改动。

# 项目框架

Simple Reader 是面向 iOS/iPadOS 17+ 的 EPUB/PDF 阅读器，界面使用 SwiftUI，阅读器嵌入 UIKit，EPUB 使用 Readium，PDF 使用 PDFKit。`SimpleReader.xcodeproj` 是应用和 iOS 测试的工程；根目录 `Package.swift` 只编译可在 macOS 上运行的非 UI 逻辑子集，不代表完整应用。

- `SimpleReader/App/SimpleReaderApp.swift` 定义应用入口和 `AppEnvironment`，负责组装书库、网络、导入、下载、OPDS、账号和同步服务。`Views/RootView.swift` 根据尺寸选择标签栏或侧边栏，接收外部文件并触发 Inbox 恢复。
- `SimpleReader/Models/Models.swift`：图书、阅读位置、服务器及应用设置等共享模型。
- `SimpleReader/Views/`：书库、阅读器、在线书库、下载和设置界面；业务服务由 `AppEnvironment` 传入。
- `SimpleReader/Persistence/`：`LibraryStore` 用 Core Data 保存 Codable 图书与设置记录，书籍和封面存于 Application Support 的 `SimpleReader/Books`、`Covers`，导入暂存于 `Staging`。账号密码由 `AccountSettings` 和 `KeychainService` 管理。
- `SimpleReader/Services/` 中，`BookImportService` 处理文件导入、去重和元数据，`DownloadManager` 下载后复用导入流程。`OPDSClient` 请求和解析目录，`OPDSCatalogSession` 管理目录加载、搜索和分页状态。`HTTPClient` 统一网络及凭据策略。`KOReaderSyncClient` 实现同步协议，同文件的 `SyncCoordinator` 负责同步决策。`ReadiumService` 打开 EPUB，`BookHashing` 和 `EPUBSpine` 支持图书识别及位置转换。
- `SimpleReader/Reader/` 中，`ReaderSession` 协调阅读界面与生命周期，`ReaderRenderer` 管理当前渲染器，`ReaderContainerController` 承载 UIKit 阅读器并处理翻页交互。分页 EPUB 使用 Readium navigator，连续 EPUB 由 `ContinuousEPUBController`、`ContinuousEPUBLayout` 和 `ContinuousPublicationServer` 按章节呈现 Web 内容，PDF 由 `PDFReader` 封装 PDFKit。
- `ReaderNavigation` 执行翻页与跳转，`ReaderPositionSession` 管理位置保存和导航检查点，`ReaderRecovery` 负责保护与恢复位置，`ReaderSyncSession` 处理阅读器内的同步流程和冲突提示。`EPUBReadingPosition`、`EPUBPositionBridge` 和 `SimpleReader/Resources/EPUBPositionBridge.js` 连接 Readium locator 与 KOReader XPointer。PDF 页码在本地从 0 开始，协议传输从 1 开始。修改导航、排版或同步时，应同时检查位置恢复与异步操作交错。
- `SimpleReader/Resources/` 包含 Info.plist、资源、英文和简体中文本地化及许可证。修改界面文案时同步检查两种语言。阅读字体由构建脚本下载并校验，首次无缓存构建需要网络，详见 `SimpleReader/Resources/Fonts/README.md`。

# 验证入口

- `swift test` 运行 `Tests/Logic` 中的宿主端逻辑测试；其覆盖范围受 `Package.swift` 的源文件列表限制。
- `Tests/Integration` 包含导入、下载、翻页和阅读位置的 iOS 测试。**所有 iOS 测试与真机验证必须始终使用 vphone（`vphone-launchpad-cli` / `vphone-cli`），禁止使用 Xcode Simulator（`iphonesimulator`、`simctl` 或 `platform=iOS Simulator` destination）。**
- 使用 `python3 Scripts/test_vphone.py [机器名] [xcodebuild 参数...]` 构建并在 vphone 上运行 XCTest，默认机器名为 `iphone-16`（例如指定单个用例可追加 `-only-testing:SimpleReaderTests/BookImportTests`）。脚本采用 vphone 3.3+ 的 USB/IP 方案：先以 `xcodebuild build-for-testing` 构建并对产物做 ad-hoc 重签，再通过 `vphone-launchpad-cli exec vm usbip` + `usbip-macos` 将运行中的虚拟机挂载为 USB 设备，最后执行 `xcodebuild test-without-building -destination "platform=iOS,id=<UDID>"`。
- 运行 vphone XCTest 前提：Launchpad 与虚拟机 Core Bundle 均为 3.3+（且已执行 `--update-environment`）；虚拟机为 `standard` preset 并已在系统设置中开启开发者模式；首次使用需在 Launchpad 点击一次「Connect to This Mac」以安装 `usbip` 客户端并完成配对信任；连接期间保持宿主机 Mac 解锁。
- `Scripts/build_unsigned_ipa.sh` 生成未签名 IPA；它调用 `xcodebuild` 归档。`docs/` 中的架构调研是历史分析，具体实现以当前代码为准。

## vphone 启动与连接故障

1. Codex 沙箱无法访问 Launchpad 控制套接字时，以 `require_escalated` 重跑 `vphone-launchpad-cli status` 和启动命令。
2. 如果 `vphone-launchpad-cli vm log <机器名>` 显示 `AMFI blocked vphone-vm`，用 `vphone-launchpad-cli vm list` 确认该机器的 `bundle` 版本，再以沙箱外权限运行 `vphone-launchpad-cli bundle verify <版本>`。Launchpad 会通过宿主 helper 重新校验该版本，并在需要时按签名授权 `vphone-vm`。
3. 重新运行 `vphone-launchpad-cli vm start <机器名> --headless --wait`。看到 `vphoned answered` 后再跑 XCTest。如果仍报 AMFI 拦截，把启动日志交给宿主机所有者处理。
4. 若 `devicectl` 未发现已挂载设备或提示未配对：先确认 Mac 未锁屏，再运行 `xcrun devicectl manage pair --device <UDID>` 并在虚拟机中点「信任」；异常排查可查看 `.build/vphone-results/run-*/usbip.log` 与 `~/Library/Logs/vphone-launchpad/<机器名>-usb.log`。

## Agent skills

### Issue tracker

在 GitHub Issues 跟踪事项。读取、发布或更新事项前，参阅 `docs/agents/issue-tracker.md`。

### Triage labels

分诊时使用 `docs/agents/triage-labels.md` 中的标签映射。

### Domain docs

本仓库使用单一领域文档布局。调查领域术语或架构决策时，参阅 `docs/agents/domain.md`。
