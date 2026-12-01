# Kingfisher-PhotoSelector 开发约定

- `main` 自 v2.0 起只维护轻量对比筛选。保留双模块的代码位于 `full-photo-selection`。仅在用户明确要求时重新整合「照片筛选」。
- 对比筛选的交互、会话及文件安全约定见 [App/Comparison/AGENTS.md](App/Comparison/AGENTS.md)。
- 软件名及应用包名为 Kingfisher-PhotoSelector。Bundle ID 保持 `local.workbuddy.photoselector`，以保留现有偏好和系统授权。快捷键键名、会话日志格式和缓存路径变更须考虑已发布版本的兼容性。
- 每次修改后运行 `./build.sh` 验证。只在用户明确要求时提交、推送或发布。避免跳过 hook 或改动无关代码。
- 发布时提升 App/Info.plist 的版本和构建号，重新构建，校验签名及 arm64 架构，用 `ditto -c -k --sequesterRsrc --keepParent` 打包，再上传 `Kingfisher-PhotoSelector-vX-arm64.zip` 和中文发布说明。功能变化同步更新 README。
