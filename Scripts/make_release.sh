#!/usr/bin/env bash
# 发布新版本：构建+签名+公证 DMG → 生成 Sparkle appcast → 部署到 Cloudflare Pages（fornow.liveby.app）。
#
# 用法：
#   NOTARY_PROFILE=ForNowNotary ./Scripts/make_release.sh
#
# 前置（一次性，见 README「发布新版本」）：
#   - Keychain 中已有 Sparkle EdDSA 私钥（generate_keys 生成，公钥在 app Info.plist 的 SUPublicEDKey）
#   - wrangler 已登录（npx wrangler whoami），Pages 项目 fornow 绑定 fornow.liveby.app
#   - 已安装 node；产品站点源码在 ~/AI projects/fornow_site/（可用 SITE_SRC 覆盖），其中
#     tools/prepare-site.mjs 负责组装部署目录、deploy.sh <目录> 负责部署
#     （本脚本只做机械替换，changelog 新条目需人工添加）
#
# 铁律：
#   - 永不删除 updates/ 里的历史 DMG（增量更新 .delta 依赖它们）
#   - appcast.xml 只由本脚本生成，不做手工修改
#   - 同名版本只发布一次（版本号只升不降）
set -euo pipefail
cd "$(dirname "$0")/.."

APP_NAME="ForNow"
SITE_SRC="${SITE_SRC:-$HOME/AI projects/fornow_site}"
SITE_URL="https://fornow.liveby.app"
SPARKLE_VERSION="2.9.5"
# 工具目录路径必须稳定：Keychain 授权（ACL）绑定二进制路径，换路径会重新弹授权框。
TOOLS_DIR="$HOME/Library/Caches/ForNow/sparkle-${SPARKLE_VERSION}"

# 预检：构建+公证要跑几分钟，依赖缺失必须在那之前报错。
[ -d "$SITE_SRC" ] || { echo "error: 未找到站点源码 $SITE_SRC"; exit 1; }
command -v node >/dev/null || { echo "error: 未找到 node（组装站点需要）"; exit 1; }
[ -f "$SITE_SRC/tools/prepare-site.mjs" ] || { echo "error: 未找到 $SITE_SRC/tools/prepare-site.mjs"; exit 1; }
[ -x "$SITE_SRC/deploy.sh" ] || { echo "error: 未找到可执行的 $SITE_SRC/deploy.sh"; exit 1; }

# ── 1. 准备 Sparkle 工具（幂等：已存在则跳过）────────────────────────────
ZIP_URL="https://github.com/sparkle-project/Sparkle/releases/download/${SPARKLE_VERSION}/Sparkle-for-Swift-Package-Manager.zip"
EXPECTED_SHA="34b9b2071f3de0012eca3faa3a9290bb94e62131e9a74f6dc91514a000097a6c"
if [ ! -x "$TOOLS_DIR/bin/generate_appcast" ]; then
  echo "==> 下载 Sparkle 工具 ${SPARKLE_VERSION}"
  mkdir -p "$TOOLS_DIR"
  curl -fL "$ZIP_URL" -o "$TOOLS_DIR/sparkle.zip"
  echo "$EXPECTED_SHA  $TOOLS_DIR/sparkle.zip" | shasum -a 256 -c - >/dev/null
  unzip -qo "$TOOLS_DIR/sparkle.zip" -d "$TOOLS_DIR"
  rm "$TOOLS_DIR/sparkle.zip"
fi

# ── 2. 构建 + 签名 + 公证（复用 make_dmg.sh）─────────────────────────────
"$PWD/Scripts/make_dmg.sh"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' \
  "build/Build/Products/Release/${APP_NAME}.app/Contents/Info.plist")"
DMG="dist/${APP_NAME}-${VERSION}.dmg"
[ -f "$DMG" ] || { echo "error: 未找到 $DMG"; exit 1; }
# 保险：正式发布必须已公证。
spctl -a -t open --context context:primary-signature -vv "$DMG" >/dev/null \
  || { echo "error: DMG 未通过公证，发布中止（请带 NOTARY_PROFILE 重跑）"; exit 1; }

# ── 3. 组装部署目录（临时目录，站点源码 + updates，不污染源目录）───────────
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
# 与官网部署共用资产清单，保留统计页面、Worker 和历史更新包。
node "$SITE_SRC/tools/prepare-site.mjs" "$STAGE"
# 不依赖资产清单是否带出这两个目录（全新检出时可能还没有）。
mkdir -p "$STAGE/updates" "$STAGE/downloads"
[ -f "$STAGE/index.html" ] || { echo "error: 部署目录缺少 index.html，prepare-site 未按预期输出到 $STAGE"; exit 1; }

# ── 4. 放入新 DMG + 发布说明（与 DMG 同名、.md，自动嵌入 appcast）──────────
cp "$DMG" "$STAGE/updates/"
NOTES="${1:-}"
if [ -z "$NOTES" ] && [ -f "$SITE_SRC/updates/${APP_NAME}-${VERSION}.md" ]; then
  NOTES="$SITE_SRC/updates/${APP_NAME}-${VERSION}.md"
fi
if [ -z "$NOTES" ] || [ ! -f "$NOTES" ]; then
  NOTES="$STAGE/updates/${APP_NAME}-${VERSION}.md"
  cat > "$NOTES" <<EOF
## ForNow ${VERSION}

- 更新内容待补充（发布前编辑 $SITE_SRC/updates/${APP_NAME}-${VERSION}.md 后重新运行本脚本）
EOF
fi
cp "$NOTES" "$STAGE/updates/${APP_NAME}-${VERSION}.md"

# 最新 DMG 复制一份到 downloads/，供首页下载按钮（updates/ 是 Sparkle 更新源）。
cp "$DMG" "$STAGE/downloads/${APP_NAME}-${VERSION}.dmg"

# ── 5. 生成 appcast（在 updates 目录内跑；私钥自动从 Keychain 读取）───────
echo "==> 生成 appcast（首次会弹 Keychain 授权框，请选“始终允许”）"
"$TOOLS_DIR/bin/generate_appcast" \
  --download-url-prefix "$SITE_URL/updates/" \
  --link "$SITE_URL/" \
  --full-release-notes-url "$SITE_URL/#update" \
  "$STAGE/updates"

# ── 6. 更新首页的下载链接与版本文案（机械替换两个模式）────────────────────
sed -i '' "s|downloads/${APP_NAME}-[0-9.]*\.dmg|downloads/${APP_NAME}-${VERSION}.dmg|g" "$STAGE/index.html"
sed -i '' "s|下载 ForNow [0-9.]*|下载 ForNow ${VERSION}|g" "$STAGE/index.html"

# ── 7. 把更新产物落回站点源目录（updates/ 与 downloads/，供下次发布延续）───
# 先落回再部署：站点源目录始终包含即将上线的安装包与 appcast，
# 部署中断后重跑、或单独运行站点部署，都不会发布缺少本版本的更新源。
mkdir -p "$SITE_SRC/updates" "$SITE_SRC/downloads"
cp -R "$STAGE/updates/." "$SITE_SRC/updates/"
cp "$DMG" "$SITE_SRC/downloads/${APP_NAME}-${VERSION}.dmg"

# ── 8. 部署到 Cloudflare Pages ───────────────────────────────────────────
# 部署由站点仓库的 deploy.sh 负责（生产分支与项目名在其中维护），这里只传入组装好的目录。
echo "==> 部署到 Cloudflare Pages"
"$SITE_SRC/deploy.sh" "$STAGE"

# ── 9. 验证线上 appcast 已包含本版本 ─────────────────────────────────────
# 只看请求成功不够：旧 appcast 同样能取到。必须确认其中出现了本次的安装包。
echo "==> 验证线上更新源"
echo "    appcast: $SITE_URL/updates/appcast.xml"
echo "    DMG:     $SITE_URL/downloads/${APP_NAME}-${VERSION}.dmg"
for attempt in 1 2 3 4 5 6; do
  if curl -fsSL "$SITE_URL/updates/appcast.xml" | grep -q "${APP_NAME}-${VERSION}.dmg"; then
    echo "==> 完成：线上 appcast 已包含 ${VERSION}"
    exit 0
  fi
  echo "    线上 appcast 尚未出现 ${VERSION}（第 ${attempt}/6 次，20 秒后重试）"
  sleep 20
done
echo "error: 线上 appcast 仍不包含 ${APP_NAME}-${VERSION}.dmg。"
echo "       可能是 CDN 缓存，也可能是 deploy.sh 没有部署传入的目录；请检查后再确认发布结果。"
exit 1
