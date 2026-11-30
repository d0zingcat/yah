# YaH iOS TestFlight 发布流程

当前 iOS 应用使用 `dev.d0zingcat.yah`。键盘和实时活动的标识分别为 `dev.d0zingcat.yah.keyboard` 和 `dev.d0zingcat.yah.liveactivity`。Build 1–25 属于旧应用 `local.yah.ios`。发布历史见 [更新日志](CHANGELOG.md)。

## 1. 确认源码、应用和构建号

在仓库根目录运行。Mac 上需要 Xcode、可用的项目依赖、团队签名配置、已登录的 `asc` 和 `jq`。命令速查见 [ASC.md](ASC.md)。

```sh
git status --short
git rev-parse --short HEAD
xcodebuild -version
asc auth status
asc apps list --bundle-id dev.d0zingcat.yah --output table
```

确认应用记录为 YaH 输入法，App Store Connect ID 为 `6840618094`，Apple Developer Team ID 为 `8ZT5SZDD42`。

```sh
app_id=6840618094
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Host/Info.plist)
asc builds next-build-number --app "$app_id" --version "$version" --platform IOS
```

把 `nextBuildNumber` 赋给 `build_number`，并同步更新主应用、键盘扩展和实时活动扩展的 `CFBundleVersion`。若调整营销版本，同步三个 plist 的 `CFBundleShortVersionString`。把本次用户可见的改动写入 [更新日志](CHANGELOG.md)，使用 `### 版本号 (构建号)` 作为标题，每条说明以 `- ` 开头。预览生成的 TestFlight 文案后再归档。

```sh
for plist in Host/Info.plist Keyboard/Info.plist YahLiveActivity/Info.plist; do
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $build_number" "$plist"
done
plutil -lint Host/Info.plist Keyboard/Info.plist YahLiveActivity/Info.plist
Tools/testflight-notes.sh --print "$version" "$build_number"

artifact_dir=".asc/artifacts/Yah-build-$build_number"
mkdir -p "$artifact_dir"
```

## 2. 归档并导出 IPA

用 `YaH` scheme 归档 iOS 真机 Release 产物。主应用和键盘扩展的签名描述文件需要包含项目 entitlements 中的语音共享组。

```sh
asc xcode archive --project YaH.xcodeproj --scheme YaH \
  --configuration Release --destination generic/platform=iOS \
  --archive-path "$artifact_dir/Yah.xcarchive" \
  --xcodebuild-flag=DEVELOPMENT_TEAM=8ZT5SZDD42 \
  --xcodebuild-flag=CODE_SIGN_STYLE=Automatic \
  > "$artifact_dir/archive.json" 2> "$artifact_dir/archive.log"
```

Build 6 的自动分发签名通过现有 App Store Connect API 密钥完成。以下三个变量对应本机私有目录中的 `.p8` 路径及 Apple 提供的 Key ID、Issuer ID。凭据保存在仓库之外。

```sh
asc xcode export --archive-path "$artifact_dir/Yah.xcarchive" \
  --ipa-path "$artifact_dir/Yah.ipa" \
  --xcodebuild-flag=-allowProvisioningUpdates \
  --xcodebuild-flag=-authenticationKeyPath \
  --xcodebuild-flag="$YAH_ASC_KEY_PATH" \
  --xcodebuild-flag=-authenticationKeyID \
  --xcodebuild-flag="$YAH_ASC_KEY_ID" \
  --xcodebuild-flag=-authenticationKeyIssuerID \
  --xcodebuild-flag="$YAH_ASC_ISSUER_ID" \
  > "$artifact_dir/export.json" 2> "$artifact_dir/export.log"
```

若导出日志出现 `No Accounts` 或 `No signing certificate "iOS Distribution" found`，检查 Xcode 登录或上述 API 密钥能否访问该团队的签名服务。若报 App Groups entitlement 不匹配，在 Apple Developer 中核对主应用及键盘扩展的共享组，刷新描述文件后重新归档。

验证 IPA 的版本、构建号、签名及内嵌资源。Build 6 还解包运行了 `codesign --verify --deep --strict`，确认主应用和扩展通过签名校验，并检查扩展签名中包含语音共享组。

```sh
asc ipa-info --path "$artifact_dir/Yah.ipa" --include-entitlements \
  --verify-signature --output json > "$artifact_dir/ipa-info.json"
unzip -Z1 "$artifact_dir/Yah.ipa" | rg 'Keyboard.appex/Keyboard$'
```

## 3. 上传、同步更新说明并验证分发

```sh
asc publish testflight --app "$app_id" --ipa "$artifact_dir/Yah.ipa" \
  --upload-only --wait --timeout 25m --output json \
  > "$artifact_dir/upload.json" 2> "$artifact_dir/upload.log"
```

等 Apple 返回 `VALID`，从 `upload.json` 取出 `buildId`。如果命令在 Apple 已接收后超时，先按版本和构建号查询，确认处理状态再决定是否重传。

```sh
build_id=$(jq -er '.buildId' "$artifact_dir/upload.json")
version=$(jq -er '.version' "$artifact_dir/ipa-info.json")
build_number=$(jq -er '.buildNumber' "$artifact_dir/ipa-info.json")
Tools/testflight-notes.sh "$version" "$build_number"
asc builds info --build-id "$build_id" --include buildBetaDetail --output json
asc testflight groups list --app "$app_id" --paginate --output table
```

脚本从 changelog 取出对应构建的说明，写入简体中文「测试内容」（What to Test），再从 App Store Connect 回读核对。请在添加测试组、通知测试员或提交外部测试审核之前完成同步。已上传的构建可以用同一条命令补填说明。[Apple 的 TestFlight 外部测试流程](https://developer.apple.com/help/app-store-connect/test-a-beta-version/invite-external-testers/)

若构建显示 `MISSING_EXPORT_COMPLIANCE`，按该版本及其依赖实际使用的加密确认分类。只有确认适用且已获授权时，才执行 `asc builds update --build-id "$build_id" --uses-non-exempt-encryption=false`。[Apple 加密合规说明](https://developer.apple.com/documentation/Security/complying-with-encryption-export-regulations)

从上一步的组列表确认本次目标组，将该组的 ID 赋给 `group_id`，再添加构建并检查返回的状态。

```sh
asc builds add-groups --build-id "$build_id" \
  --group "$group_id"
asc builds info --build-id "$build_id" --include buildBetaDetail,betaGroups --output json
```

当 `internalBuildState` 为 `IN_BETA_TESTING` 且 `betaGroups` 包含目标内部测试组时，组内成员可在 TestFlight 安装或更新。真机安装和输入验收见 [设计与执行手册](DESIGN-AND-EXECUTION.md)。

## 4. 清理构建产物（必做）

确认构建已 `VALID` 且完成分发后，立即删除体积较大的 `.xcarchive` 和 `.ipa`（仅保留体积很小的 `.json`/`.log` 回执与导出配置），并清理本次验证产生的临时 DerivedData 或 `.xcresult`：

```sh
rm -rf "$artifact_dir/Yah.xcarchive" "$artifact_dir/Yah.ipa"
du -sh .asc/artifacts/* /tmp/yah-* 2>/dev/null || true
```

## 历史打包记录

2026 年 11 月 27 日，从 `fe6937e` 对应的工作区为旧应用重新归档 `0.1 (6)`。Xcode 27.2 导出约 109 MiB 的 IPA，主应用和键盘扩展均通过签名验证。提交仅使用豁免加密的声明后，构建分发到 **Yah Internal**，最终状态为 `VALID` 和 `IN_BETA_TESTING`。[App Store Connect 构建记录](https://appstoreconnect.apple.com/apps/6839642767/testflight/ios/1de3c409-1abc-4f91-893c-b649004d5776)
