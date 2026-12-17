#!/usr/bin/env bash
# 胖虎阅读 iOS 打包脚本（两种路径）
#   1) macOS + Xcode：本机直接出 IPA -> ios/dist/PanghuReader-unsigned.ipa
#   2) Linux/任意机器：用 GITHUB_TOKEN 推分支 + 触发仓库自带 ios-build.yml（macos-26 runner），
#      等构建完成，下载 artifact 并把 IPA 放到 ./dist/
# 用法：
#   bash tools/build-ipa.sh            # 自动：macOS 走本机，其它走 GitHub Actions（需 GITHUB_TOKEN）
#   GITHUB_TOKEN=ghp_xxx bash tools/build-ipa.sh
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE"
REPO="${REPO:-ScantyH/panghu-reader-ios}"
WORKFLOW="ios-build.yml"
BRANCH="${BRANCH:-cay-ui-port}"
OUT="$HERE/dist"

if [[ "$(uname -s)" == "Darwin" ]] && command -v xcodebuild >/dev/null; then
  command -v xcodegen >/dev/null || { echo "缺少 xcodegen：brew install xcodegen"; exit 1; }
  (cd ios && xcodegen generate)
  (cd ios && xcodebuild -project PanghuReader.xcodeproj -scheme PanghuReader \
      -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' \
      -derivedDataPath build CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
      CODE_SIGN_IDENTITY="" build)
  APP="$(find ios/build/Build/Products/Release-iphoneos -maxdepth 1 -name '*.app' -print -quit)"
  VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Info.plist")"
  BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Info.plist")"
  rm -rf "$OUT" && mkdir -p "$OUT/Payload"
  cp -R "$APP" "$OUT/Payload/"
  (cd "$OUT" && zip -qry "PanghuReader-${VERSION}-${BUILD}-unsigned.ipa" Payload)
  mv "$OUT/PanghuReader-${VERSION}-${BUILD}-unsigned.ipa" "$OUT/PanghuReader-unsigned.ipa"
  rm -rf "$OUT/Payload"
  echo "IPA: $OUT/PanghuReader-unsigned.ipa"
  exit 0
fi

: "${GITHUB_TOKEN:?需要 GITHUB_TOKEN（repo 权限：Contents write + Actions read/write）。也可在 macOS 上直接运行本脚本}"
API="https://api.github.com/repos/$REPO"
AUTH=(-H "Authorization: Bearer $GITHUB_TOKEN" -H "Accept: application/vnd.github+json")

echo "== 1/5 提交改动到分支 $BRANCH"
git add -A
git diff --cached --quiet || git commit -m "cay source: 孤岛 UI 与段评/章评移植"
git push "https://x-access-token:${GITHUB_TOKEN}@github.com/${REPO}.git" "HEAD:refs/heads/${BRANCH}" --force

echo "== 2/5 触发 workflow_dispatch ($WORKFLOW @ $BRANCH)"
curl -sS -X POST "${AUTH[@]}" \
  "$API/actions/workflows/$WORKFLOW/dispatches" \
  -d "{\"ref\":\"${BRANCH}\"}"

echo "== 3/5 等待 run 出现并完成"
RUN_ID=""
for _ in $(seq 1 30); do
  RUN_ID="$(curl -sS "${AUTH[@]}" "$API/actions/workflows/$WORKFLOW/runs?branch=$BRANCH&per_page=1" \
    | python3 -c 'import json,sys;d=json.load(sys.stdin);r=d.get("workflow_runs") or [];print(r[0]["id"] if r else "")')"
  [[ -n "$RUN_ID" ]] && break
  sleep 4
done
[[ -n "$RUN_ID" ]] || { echo "没等到 workflow run"; exit 1; }
echo "run id: $RUN_ID  https://github.com/$REPO/actions/runs/$RUN_ID"
for _ in $(seq 1 180); do
  STATUS="$(curl -sS "${AUTH[@]}" "$API/actions/runs/$RUN_ID" \
    | python3 -c 'import json,sys;d=json.load(sys.stdin);print(d.get("status"),d.get("conclusion") or "")')"
  echo "  $STATUS"
  case "$STATUS" in
    completed\ success*) break ;;
    completed\ *) echo "构建失败：https://github.com/$REPO/actions/runs/$RUN_ID"; exit 1 ;;
  esac
  sleep 10
done

echo "== 4/5 下载 artifact"
ARTIFACT_URL="$(curl -sS "${AUTH[@]}" "$API/actions/runs/$RUN_ID/artifacts" \
  | python3 -c 'import json,sys;d=json.load(sys.stdin);a=(d.get("artifacts") or [None])[0];print(a["archive_download_url"] if a else "")')"
[[ -n "$ARTIFACT_URL" ]] || { echo "没有 artifact"; exit 1; }
mkdir -p "$OUT"
curl -sSL "${AUTH[@]}" -o "$OUT/PanghuReader-unsigned-ipa.zip" "$ARTIFACT_URL"

echo "== 5/5 解压 IPA"
python3 - "$OUT/PanghuReader-unsigned-ipa.zip" "$OUT" <<'PY'
import sys, zipfile
src, out = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(src) as z:
    for n in z.namelist():
        if n.endswith(".ipa"):
            target = f"{out}/PanghuReader-unsigned.ipa"
            open(target, "wb").write(z.read(n))
            print("IPA:", target, len(z.read(n)), "bytes")
            break
    else:
        raise SystemExit("zip 里没有 .ipa")
PY
ls -lh "$OUT"
