# iOS 15 兼容改造与出包说明

本目录是在上游 `xmz28/CarWithin`（Swift，v1.0.6，2026-11-27）源码基础上做的 **iOS 15 兼容改造**。
目标：`IPHONEOS_DEPLOYMENT_TARGET` 从 16.0 降到 15.0，且不再强依赖 iOS 16 才有的 API。

## 1. 改了什么

| 文件 | 改动 |
| --- | --- |
| `TDSCarKit.xcodeproj/project.pbxproj` | `IPHONEOS_DEPLOYMENT_TARGET` 16.0 → **15.0**（Debug / Release 两处） |
| `App/ReceiverViewController.swift` | `setNeedsUpdateOfSupportedInterfaceOrientations()`（iOS 16+）与 `windowScene.requestGeometryUpdate(...)`（iOS 16+）改用 `if #available(iOS 16.0, *)` 包裹；iOS 15 走 `UIViewController.attemptRotationToDeviceOrientation()` 兜底（共 2 处调用点） |
| `App/ReceiverViewController.swift` | 版本历史 / 版本详情弹窗的 `NavigationStack`（iOS 16+）抽出 `versionSheetContainer(_:)`：iOS 16+ 仍用 `NavigationStack`，iOS 15 退回 `NavigationView` + `.stack` 样式 |
| `.github/workflows/ios-unsigned-ipa.yml` | 新增：在 GitHub 的 macOS runner 上编译并产出**未签名 IPA** 的 Artifact |
| `scripts/build-unsigned-ipa.sh` | 新增：本机 macOS 一条命令出包 |

除此之外没有改动业务逻辑、协议实现和资源文件。

## 2. 为什么必须在 macOS 上编译

iOS App 需要 Xcode 自带的 iOS SDK、`swiftc`（arm64-apple-ios 目标）、`actool`、资源编译器等，
Windows / Linux 上无法安装，也没有任何“模拟环境”能替代。能出 iOS 包的环境只有三种：

1. 一台 Mac（装 Xcode 15 及以上）；
2. GitHub Actions 的 `macos-*` runner（免费额度即可，**推荐**）；
3. 其他 macOS 云主机 / 你自己的 Xcode Cloud。

## 3. 出包方式 A：GitHub Actions（不需要自己有 Mac）

1. 把本目录推到你的 GitHub 仓库（fork 或新建仓库均可）；
2. 仓库 → **Actions** → 左侧 `Build unsigned IPA (iOS 15+)` → **Run workflow**；
3. 跑完后在该次运行的 **Artifacts** 里下载 `CarWithin-unsigned-ipa`，解压即得 `CarWithin-unsigned.ipa`。

工作流等价于在 macOS 上执行（编译期已关闭签名）：

```bash
xcodebuild -project TDSCarKit.xcodeproj -scheme TDSCarKit -configuration Release \
  -sdk iphoneos -destination 'generic/platform=iOS' -derivedDataPath build \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" build
```

## 4. 出包方式 B：本机 Mac

```bash
bash scripts/build-unsigned-ipa.sh
# 产物：./CarWithin-unsigned.ipa
```

## 5. 验证与已知边界

- 已做静态检查：除上表 4 处外，源码中未再发现未加 `#available` 的 iOS 16+ 专属 API；
  源码里本来就有的 `#available(iOS 17.0/17.4, *)` 分支在 iOS 15 上会自然跳过。
- **未在本机编译**：当前环境是 Windows，没有 Xcode / iOS SDK，无法执行 `xcodebuild`。
  首次在 Mac 或 CI 上编译时若报某 API 需要 iOS 16，按报错位置补 `if #available(iOS 16.0, *)` 即可。
- 产出的 IPA 是**未签名**包：必须用 TrollStore、轻松签、Sideloadly 等重签后安装；
  iPad 全屏自动转屏在 iOS 15 上退化为“提示用户手动旋转”，这是系统能力差异，不是 bug。

## 6. 内置 MFi 身份（本 fork）

为省去装机后手动导入，本 fork 把从公开 1.0.5 IPA 提取的 `certificate.p7b`、`leaf.cer`、`private.x963`
放在 `App/BundledIdentity/` 并写入工程资源（`PBXResourcesBuildPhase`）。构建时它们被复制到 `TDSCarKit.app/`
根目录，App 启动时 `AccessoryIdentityStore.loadFromBundle()` 会自动载入并做 ECDSA 自检，
所以本仓库 CI 产出的未签名 IPA 已经是“带 MFi 身份”的版本，不需要再向 IPA 里补文件。

- 只保留一个身份：Keychain 里已有身份时仍优先用 Keychain（`Documents/IdentityImport` 导入的会覆盖内置身份）。
- 这些认证材料来自上游公开 IPA，不属于 AGPL 源码授权范围；介意公开仓库带私钥的话，删掉 `App/BundledIdentity/`
  并重新生成工程即可回到“需手动导入”的状态。
