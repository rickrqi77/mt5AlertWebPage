# 在 Xcode 里看GoldAlert的画面

1. 打开 `MyPreview.xcodeproj`（本目录，工程名 GoldAlert）
2. Xcode 顶部选一个 iPhone 模拟器（如 iPhone 18 Pro），或选自己的 iPhone
3. 按 ▶ Run：app 跑起来，画面、动画都能直接看
4. 模拟器里是空数据，和真机数据分开

改完代码重新 Run 即可。这个工程只用于 Xcode 预览/调试；
正式打包仍走原来的脚本，两边互不影响。

工程由 project.yml 生成（XcodeGen 在 ~/opt/xcodegen）。
