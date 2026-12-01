# 源码构建说明 / Build from source

本候选对应 CarWithin **1.0.6（18）**。应用版本与构建号仅来自 `App/Info.plist`。

需要 Xcode，最低部署目标为 iOS/iPadOS 16.0。项目包含中英文界面资源、浏览器接收页、支持名单资源及完整第三方许可。请从同一版本的标签或源码附件构建，不混用其他版本的 Swift 文件和资源。

```sh
python3 Tools/generate_project.py
xcodebuild -project TDSCarKit.xcodeproj -scheme TDSCarKit \
  -configuration Release -sdk iphoneos CODE_SIGNING_ALLOWED=NO \
  -derivedDataPath build/source
```

用于自己的设备时，在 Xcode 设置自己的开发团队与 Bundle ID 并签名。生成脚本保留本地选择，也可用 `TDS_DEVELOPMENT_TEAM` 与 `TDS_BUNDLE_IDENTIFIER` 配置。源码的开发团队为空，不包含 Apple 签名材料。

本分支（`CarWithin-ios15`）为免安装后手动导入，已把从公开 IPA 提取的配件认证资源 `certificate.p7b`、`leaf.cer`、`private.x963` 放进 `App/BundledIdentity/` 并随工程打包；`Tools/generate_project.py` 会把该目录下的文件复制到 App 根目录，启动时 `AccessoryIdentityStore.loadFromBundle()` 会自动载入并通过 ECDSA 自检，因此 CI 产出的 IPA 开箱即可用。这些资源由上游公开 IPA 提供，不属于代码许可证的授权范围；也可以删掉该目录，改用 `Documents/IdentityImport` 手动导入 Keychain。

English: use the same source revision and bundled resources. Run the commands above for an unsigned arm64 Release build, or configure your own team and bundle identifier for device signing. This fork intentionally commits the accessory identity extracted from the public IPA under `App/BundledIdentity/`; the generator copies it to the app bundle root so `AccessoryIdentityStore.loadFromBundle()` can load it on first launch. Delete that directory and import `certificate.p7b`, `leaf.cer`, `private.x963` through `Documents/IdentityImport` if you prefer a per-device Keychain import.

The combined distribution is AGPL-3.0-only. See `LICENSE`, `THIRD_PARTY_NOTICES.txt`, `LICENSES`, `ThirdParty`, `App/KCP-LICENSE.txt` and `App/ANTBMS-LICENSE.txt`.

Public unsigned builds must specify PRODUCT_BUNDLE_IDENTIFIER=com.hanlinzhou.SameDeviceCarPlayPoC. The maintainer device build uses com.xmz28.SameDeviceCarPlayPoC independently; App/Info.plist remains the sole version source.
