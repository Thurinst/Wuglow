#!/bin/bash
# 数据层单元测试（macOS）：编译 Data/*.swift + 测试入口并运行。
# p3m CI retrigger 2 after runner not acquired
set +e
cd "$(dirname "$0")/.."
export MACOSX_DEPLOYMENT_TARGET=15.0
# GitHub macOS runner 偶发默认 Xcode 工具链不可用（swiftc exit 127）：
# 优先固定到已验证的 Xcode 16.4，其次任一已安装 Xcode，避免依赖 runner 默认值。
if [ -d /Applications/Xcode_16.4.app/Contents/Developer ]; then
  export DEVELOPER_DIR=/Applications/Xcode_16.4.app/Contents/Developer
elif [ -d /Applications/Xcode.app/Contents/Developer ]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
echo "DEVELOPER_DIR=${DEVELOPER_DIR:-<default>}"
command -v swiftc || true
swiftc --version || true
swiftc -o /tmp/glide-datalayer-tests \
  TranslateApp/Data/Database.swift \
  TranslateApp/Data/Schema.swift \
  TranslateApp/Data/Repositories.swift \
  TranslateApp/Data/EventCollector.swift \
  TranslateApp/Data/DataLayer.swift \
  TranslateApp/Data/StatisticsService.swift \
  TranslateApp/Data/MemoryService.swift \
  TranslateApp/Data/MemoryMarkdown.swift \
  TranslateApp/Data/MemoryInjection.swift \
  TranslateApp/Data/UILogic.swift \
  TranslateApp/Data/KeychainStore.swift \
  TranslateApp/Data/LexiconService.swift \
  TranslateApp/Data/LocalBackup.swift \
  TranslateApp/Data/CloudSyncClient.swift \
  TranslateApp/HistoryStore.swift \
  TranslateApp/InteractionSafety.swift \
  Tests/main.swift \
  -lsqlite3 -framework Security 2>&1 | tee /tmp/glide-compile.log
compile_status=${PIPESTATUS[0]}
if [ "$compile_status" -ne 0 ]; then
  grep -E "error:" /tmp/glide-compile.log | head -20 | while IFS= read -r line; do
    echo "::error::$line"
  done
  exit "$compile_status"
fi
# 失败行转 GitHub annotation，日志不可见时也能定位（本地运行无副作用）
/tmp/glide-datalayer-tests 2>&1 | tee /tmp/glide-datalayer-tests.log
status=${PIPESTATUS[0]}
if [ "$status" -ne 0 ]; then
  grep -E "^FAIL" /tmp/glide-datalayer-tests.log | head -20 | while IFS= read -r line; do
    echo "::error::$line"
  done
fi


# 临时诊断：整包 swiftc 编译错误转 annotation
swiftc -O -o /tmp/Glide-diag TranslateApp/main.swift TranslateApp/TranslationService.swift TranslateApp/SelectionMonitor.swift TranslateApp/PopupWindow.swift TranslateApp/SpeechService.swift TranslateApp/SettingsView.swift TranslateApp/HistoryStore.swift TranslateApp/HotkeyManager.swift TranslateApp/PopButton.swift TranslateApp/ScreenshotOCR.swift TranslateApp/DesignSystem.swift TranslateApp/MainWindow.swift TranslateApp/Updater.swift TranslateApp/Data/Database.swift TranslateApp/Data/Schema.swift TranslateApp/Data/Repositories.swift TranslateApp/Data/EventCollector.swift TranslateApp/Data/DataLayer.swift TranslateApp/Data/KeychainStore.swift TranslateApp/Data/StatisticsService.swift TranslateApp/Data/MemoryService.swift TranslateApp/Data/MemoryMarkdown.swift TranslateApp/Data/MemoryInjection.swift TranslateApp/Data/UILogic.swift TranslateApp/Data/LexiconService.swift TranslateApp/Data/LocalBackup.swift TranslateApp/Data/CloudSyncClient.swift TranslateApp/DeleteGuardUI.swift TranslateApp/SoulIdentityViews.swift TranslateApp/MemoryPanelWindow.swift TranslateApp/InteractionSafety.swift TranslateApp/StatisticsWindow.swift -lsqlite3 -framework AppKit -framework AVFoundation -framework Vision -framework ServiceManagement -framework ScreenCaptureKit -framework CoreVideo -framework Security > /tmp/glide-diag.log 2>&1
if [ $? -ne 0 ]; then grep -E "error:" /tmp/glide-diag.log | head -30 | while IFS= read -r line; do echo "::error::DIAG $line"; done; fi
exit "$status"

# retrigger 2026-12-28 diag
# retrigger2

# p3g retrigger after runner cancellation

# p3h retrigger after CI compile-list fix (9792bcd)

# p3h retrigger after runner cancellation run 52432182352

# p3h retrigger after runner cancellation run 52434921925

# p3h retrigger after runner cancellation run 52437879724

# p3i retrigger after runner cancellation run 52506479858

# p3i retrigger after runner cancellation run 52509859155

# p3i retrigger after runner cancellation run 52517294322

# p3i retrigger after runner cancellation run 52527441328

# p3i retrigger after runner cancellation run 52534055974

# p3j retrigger after runner cancellation run 52561011939

# p3j retrigger after runner cancellation run 52565768706

# p3k retrigger after runner cancellation run 52766617455

# p3k retrigger after runner cancellation run 52769404849

# p3k retrigger after runner cancellation run 52772531312

# p3k retrigger after runner cancellation run 52775891702

# p3n retrigger after runner cancellation run 52804127245

# p3n retrigger 2 after runner cancellation run 52807646871
