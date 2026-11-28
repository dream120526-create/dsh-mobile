# 手机端改造记录

这个仓库 fork 自 [everettjf/dsh-ios](https://github.com/everettjf/dsh-ios)（GPL-3.0），
目标是让 DeepSeek Harness 在 iPhone 竖屏上真的可用，而不只是"能打开"。

## 相对上游的改动

1. **构建可复现**：新增 `.github/workflows/build-ipa.yml`，macos-15 + Xcode 26.3，
   跑完产出未签名 ipa（SHA256 一并上传）。不做签名，证书不进云端。
2. **换行符**：新增 `.gitattributes` 强制 LF，并重规范了整个树。
   Windows 上 checkout 再提交会把 `.sh` 写成 CRLF，macOS 上表现为
   `xcode-meson.sh: Permission denied`，且 VDSO 检测静默退化到 stub——guest 直接跑不起来。
3. **CI 依赖**：额外装 `libarchive`。缺它时 `tools/meson.build` 里 `fakefsify` 整个不构建，
   `make rootfs` 在第一步就死。
4. **`kernel/uname.c`**：`strcpy(uts->hostname, hostname)` 改成 `strncpy(..., 64)`。
   CI 主机名超过 guest 的 65 字节字段，撞 FORTIFY 的 `__chk_fail_overflow`，
   宿主 SIGTRAP 崩在 `sys_uname` 里，guest 一个字节都没起。
5. **手机端视口**：`rootfs/overlay/usr/local/bin/dsh-serve` 在启动前把
   `dsh-web-frontend/dist/index.html` 的 viewport 补成
   `interactive-widget=resizes-content`，并把 `mobile.css` 复制进 dist 后插入 `<link>`。
   幂等，不动 npm 包本体，dsh 升级后依然生效。

## 已知事实（读上游文档 + 本地验证）

- 官方 UI 已有响应式：`SIDEBAR_DRAWER_BREAKPOINT = 768`，`CENTER_MIN = 400`。
  390px 竖屏下侧栏走抽屉、右栏不占轨，布局本身不是"三栏硬挤"。
- 真正缺的是三样：`viewport-fit=cover` 缺失导致安全区全是 0；
  字号/密度按桌面尺寸走；`index.html` 的 viewport meta 太裸。
- App 内 `Info.plist` 三个方向都支持，没有锁横屏。
- `DSH.entitlements` 里声明了 `com.apple.developer.private-cloud-compute`，
  **普通描述文件里没有这一项**，签名时必须去掉，否则装完被拒。

## 装完要验的四件事

1. 冷启动到 `dsh web` 状态栏绿点的耗时（A14 上大概率贴着 30 秒）。
2. 键盘弹起时输入框是否仍在可视区。
3. 390px 下侧栏抽屉能否拉出、右栏（文件/终端）能否用。
4. 连续使用十几分钟的内存与发热，以及切后台回来是否被杀。

## 待办（按优先级）

- [ ] 真机反馈回来后，按实际痛点决定改布局还是只调样式
- [ ] 若键盘问题仍在，接 `visualViewport` 的 resize 事件改容器高度
- [ ] 竖屏字号/触控目标（44pt）整体上调一档
- [ ] 安全区：确认 `viewport-fit=cover` 与 WKWebView 安全区的关系后再开
- [ ] 自定 App 图标与显示名（当前沿用上游 `DSHIOS`，勿用官方品牌资源）
- [ ] 设置页：插件列表（只读 + 开关）、按需 `apk add` 包组入口

## 未验证的部分

- 手机端视口补丁没有任何真机数据支撑，是按 `index.html` 的实际内容推的。
- `games`/`node-pty` 等 guest 侧原生模块在 A14 上的实际开销没测过。
