# 本地漫画阅读器（iOS 自签版）

原生 SwiftUI App，全部在手机本地运行，不依赖任何服务器。支持 iOS 16 及以上。

## 功能

- **整站抓取**：贴漫画站首页网址，顺着分类、书库、分页、sitemap 和每本漫画的详情页抓全站目录，可搜索、暂停/继续，目录实时保存；点开任意一本看全部章节，点章节直接读，也可加入书架。
- **书架**：封面网格、章节列表、阅读进度自动记住（读到哪话哪页）。
- **阅读器**：条漫下滑 / 逐页翻页两种模式，墨黑 / 宣纸底色，上一话 / 下一话；读过的页面图片缓存在手机里，翻页不再依赖原站，断网也能看。
- **导入**：贴单话链接抓一话加入书架；或从相册多选本地图片拼成一本漫画。
- 有反爬或需要登录的站整站抓取会抓不到（App 里会明确提示），那种站改用「导入」逐话抓链接。

## 怎么装到 iPhone（AltStore / SideStore 自签）

自签需要先有一个 **未签名 IPA**，再由 AltStore / SideStore 用你自己的 Apple ID 签名安装。拿 IPA 有两条路，任选一条：

### 路线 A：不用 Mac，用 GitHub 云端打包（推荐）

1. 注册/登录 GitHub，新建一个仓库（私有也可以），把本文件夹里的全部文件上传到仓库根目录（注意 `.github/workflows/build-ipa.yml` 这个隐藏文件夹也要传上去；网页上传时把整个文件夹拖进去即可）。
2. 打开仓库的 **Actions** 标签页，点 **Build unsigned IPA** → **Run workflow**。
3. 等几分钟跑完，点进这次运行记录，在底部 **Artifacts** 下载 `ComicReader-ipa`，解压得到 `ComicReader.ipa`。
4. 把 IPA 传到 iPhone（隔空投送、微信文件、iCloud 云盘都行），在 SideStore / AltStore 里点 **+** 选择这个 IPA，用你的 Apple ID 签名安装。

### 路线 B：有 Mac

1. 双击 `ComicReader.xcodeproj` 用 Xcode 打开（或终端运行 `./build-ipa.sh` 直接生成 `ComicReader.ipa`）。
2. 生成的 IPA 同样传到 iPhone，用 SideStore / AltStore 安装；
   也可以在 Xcode 里选你的 Apple ID 团队后直接连线装到手机。

## 自签须知

- 免费 Apple ID 签的 App **7 天过期**，过期前在 AltStore / SideStore 里点一下刷新（Refresh）即可续期，数据不会丢；SideStore 配合本地 VPN 可自动续期。
- 免费账号同一时间最多装 **3 个**自签 App（AltStore/SideStore 本身也占一个）。
- Bundle ID 默认是 `com.ob.comicreader`，一般不用改；如果和已有 App 冲突，在 Xcode 的 Signing & Capabilities 里改一下，或让打包时改 `PRODUCT_BUNDLE_IDENTIFIER`。

## 工程结构

- `ComicReader/`：SwiftUI 源码（书架、整站抓取、阅读器、导入、解析器、本地存储）
- `ComicReader.xcodeproj`：Xcode 工程
- `build-ipa.sh`：Mac 上一键生成未签名 IPA
- `.github/workflows/build-ipa.yml`：GitHub Actions 云端打包

<!-- 耄耄漫画构建：2026-12-28 -->
