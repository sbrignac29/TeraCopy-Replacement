#!/bin/bash
# Compiles the real QueueViewModel/TransferJob and Visual Ingest sources against
# VeriCopyCore and runs the headless ingest test: temporary folders stand in for
# camera cards and drives.
set -euo pipefail
cd "$(dirname "$0")/.."

OUT="build/ingest-test"
rm -rf "$OUT"
mkdir -p "$OUT"

swiftc -O -parse-as-library \
    -emit-module -module-name VeriCopyCore \
    -emit-module-path "$OUT/VeriCopyCore.swiftmodule" \
    -emit-library -o "$OUT/libVeriCopyCore.dylib" \
    Sources/VeriCopyCore/*.swift

swiftc -O -parse-as-library \
    -I "$OUT" -L "$OUT" -lVeriCopyCore \
    -Xlinker -rpath -Xlinker "@executable_path" \
    Sources/VeriCopy/TransferJob.swift \
    Sources/VeriCopy/JobRun.swift \
    Sources/VeriCopy/Ingest/CardReread.swift \
    Sources/VeriCopy/JobPersistence.swift \
    Sources/VeriCopy/AppVersion.swift \
    Sources/VeriCopy/QueueViewModel.swift \
    Sources/VeriCopy/JobHistory.swift \
    Sources/VeriCopy/API/APIModels.swift \
    Sources/VeriCopy/NotificationChannel.swift \
    Sources/VeriCopy/PowerController.swift \
    Sources/VeriCopy/Ingest/IngestModel.swift \
    Sources/VeriCopy/Ingest/CardCensus.swift \
    Sources/VeriCopy/Ingest/IngestSettings.swift \
    Sources/VeriCopy/Ingest/ProjectCoordinator.swift \
    Sources/VeriCopy/Ingest/IngestStatus.swift \
    Sources/VeriCopy/Ingest/OffloadReport.swift \
    Sources/VeriCopy/StatusStyle.swift \
    Scripts/ingest_test.swift \
    Scripts/ingest_brand_test.swift \
    Scripts/ingest_resume_test.swift \
    Scripts/ingest_concurrency_test.swift \
    -o "$OUT/ingest-test"

"$OUT/ingest-test"
