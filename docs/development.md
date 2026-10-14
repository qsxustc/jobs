# 开发指南

## 环境

- macOS 14 或更高版本。
- Swift 6 工具链；可使用 Xcode 16 或更新版本提供的工具链。
- 已配置的 Xcode 命令行工具，可通过 `swift --version` 和 `xcode-select -p` 检查。

项目使用 Swift Package Manager，`Package.swift` 声明可执行产物 `AutumnJobs`，源代码采用 Swift 5 语言模式。包清单没有声明外部包依赖。

## 常用命令

在仓库根目录执行：

```bash
# 编译开发版本
swift build --disable-sandbox

# 启动应用
swift run --disable-sandbox

# 运行测试
swift test --disable-sandbox

# 生成 release 应用包
./Scripts/build_app.sh
```

`--disable-sandbox` 是 SwiftPM 的构建选项，与 macOS 应用的 App Sandbox 权限机制不同。开发启动使用实际的用户数据目录；对导入、迁移和恢复进行手工测试前，请先备份自己的数据。

构建脚本使用 `.build-app/` 存放 release 构建产物，使用 `.build-cache/` 存放模块缓存，再将可执行文件、`Info.plist`、应用图标和许可证组装到 `dist/秋招助手.app`。每次执行会重建该输出应用包，并使用 ad hoc 签名。可分发版本所需的 Developer ID 签名与 Apple 公证不在此脚本范围内。

GitHub Actions 在 macOS 上运行单元测试和应用打包，配置见 `.github/workflows/ci.yml`。工作流只验证构建，不发布应用。

## 目录结构

| 路径 | 内容 |
| --- | --- |
| `Sources/AutumnJobsApp/Models/` | 投递、日程、邮箱和 AI 数据模型 |
| `Sources/AutumnJobsApp/Services/` | 本地存储、备份、CSV、邮件协议与识别服务 |
| `Sources/AutumnJobsApp/Views/` | SwiftUI 页面与交互组件 |
| `Tests/AutumnJobsAppTests/` | 业务逻辑、交互状态、邮件和 AI 服务测试 |
| `Resources/` | 应用包元信息与图标 |
| `Scripts/` | 应用打包脚本 |
| `docs/` | 使用、开发、数据说明与路线图 |

## 修改与验证

- 调整数据模型或备份格式时，检查旧数据的解码和迁移、备份恢复以及关联记录的有效性。
- 调整投递字段时，同时检查编辑页、详情页、重复记录合并和 CSV 导入导出。
- 调整邮箱或 AI 请求时，使用模拟传输和固定响应验证边界；测试不应依赖私人邮箱或真实 API 密钥。
- 调整页面交互时，手工检查筛选、选中状态、导航和窗口关闭后的行为。
- 修改核心业务后运行相关测试；交付应用包前再运行完整测试和 release 构建，并检查新生成的应用。

测试数量和通过结果应以当前执行结果为准，不将历史测试计数作为版本质量声明。

## 数据与凭据

单元测试可通过 `AppStore`、`MailInboxStore` 的自定义存储路径及相关依赖注入使用临时目录和模拟服务。测试夹具、演示数据及截图应使用虚构内容。

不要提交自己的 `job-data.json`、`mail-inbox.json`、备份、邮箱授权码或 API 密钥。问题反馈和调试输出也需要脱敏。运行时存储与网络传输边界见[数据与隐私说明](privacy.md)。
