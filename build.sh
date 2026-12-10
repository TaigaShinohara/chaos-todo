#!/bin/bash
# カオスtodo ビルド入口（依存はローカルミラー経由・Gradleはプロジェクト専用ホーム）
# ビルド直列化ルールに従い with-build-lock.sh 経由で実行する。
set -e
cd "$(dirname "$0")"
source .local-build/env.sh
exec ~/workspace/tools/with-build-lock.sh flutter build apk --release "$@"
