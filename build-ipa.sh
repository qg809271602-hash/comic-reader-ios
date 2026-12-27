#!/bin/bash
# 在 Mac 上运行：生成未签名 IPA，之后用 AltStore / SideStore 自签安装。
set -e
cd "$(dirname "$0")"
rm -rf build Payload ComicReader.ipa
xcodebuild -project ComicReader.xcodeproj -scheme ComicReader \
  -configuration Release -sdk iphoneos \
  -archivePath build/ComicReader.xcarchive archive \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO
mkdir -p Payload
cp -R build/ComicReader.xcarchive/Products/Applications/ComicReader.app Payload/
zip -qr ComicReader.ipa Payload
rm -rf Payload
echo "完成：$(pwd)/ComicReader.ipa"
echo "把这个 IPA 传到 iPhone，用 AltStore / SideStore 打开安装即可。"
