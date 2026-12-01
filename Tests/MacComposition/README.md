# macOS 组合输入回归

先构建 `YaHMac`，然后以构建用的 SourcePackages 目录和 app 内的
`Contents/Resources/RimeData` 目录运行：

```sh
bash Tests/MacComposition/run.sh /path/to/SourcePackages /path/to/YaHMac.app/Contents/Resources/RimeData
```

测试使用真实 Rime 和 macOS 控制器，将模拟客户端接收的 marked text、
分段撤回、最终上屏及取消结果与预期比较。Rime 用户数据和测试文件仅写入
worktree 内的 `.mac-composition-test`，退出时删除；不安装或切换输入源。
