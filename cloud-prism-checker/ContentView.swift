import Foundation
import Photos
import SwiftUI
import UIKit

struct ContentView: View {
    @ObservedObject var viewModel: VerifierViewModel

    var body: some View {
        TabView(selection: $viewModel.selectedTab) {
            NavigationStack {
                SettingsTabView(viewModel: viewModel)
            }
            .tabItem {
                Label("설정", systemImage: "gearshape")
            }
            .tag(AppTab.settings)

            NavigationStack {
                SnapshotTabView(viewModel: viewModel)
            }
            .tabItem {
                Label("스냅샷", systemImage: "camera.metering.spot")
            }
            .tag(AppTab.snapshot)

            NavigationStack {
                VerifyTabView(viewModel: viewModel)
            }
            .tabItem {
                Label("검증", systemImage: "checkmark.shield")
            }
            .tag(AppTab.verify)

            NavigationStack {
                ResultsTabView(viewModel: viewModel)
            }
            .tabItem {
                Label("결과", systemImage: "list.bullet.rectangle")
            }
            .badge(viewModel.count(for: .missingOrIncomplete))
            .tag(AppTab.results)
        }
    }
}

// MARK: - Tab 1: Settings

private struct SettingsTabView: View {
    @ObservedObject var viewModel: VerifierViewModel
    @State private var revealAPIKey = false

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Immich 서버 URL")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("http://192.168.1.100:2283", text: $viewModel.serverURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.next)
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Immich API Key")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(revealAPIKey ? "숨기기" : "표시") {
                            revealAPIKey.toggle()
                        }
                        .font(.caption)
                    }

                    if revealAPIKey {
                        TextField("API Key 입력", text: $viewModel.apiKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(.body, design: .monospaced))
                    } else {
                        SecureField("API Key 입력", text: $viewModel.apiKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }

                Button {
                    viewModel.testConnection()
                } label: {
                    HStack {
                        if viewModel.isTestingConnection {
                            ProgressView()
                                .padding(.trailing, 4)
                        } else {
                            Image(systemName: "network")
                        }
                        Text(viewModel.isTestingConnection ? "연결 확인 중..." : "연결 테스트")
                    }
                    .frame(maxWidth: .infinity)
                }
                .disabled(viewModel.isTestingConnection)

                if let message = viewModel.connectionStatusMessage {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: viewModel.connectionSucceeded == true ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                            .foregroundStyle(viewModel.connectionSucceeded == true ? .green : .red)
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(viewModel.connectionSucceeded == true ? .green : .red)
                    }
                }
            } header: {
                Text("0. Immich 연결 설정")
            } footer: {
                Text("서버 URL은 UserDefaults, API Key는 Keychain에 저장됩니다. `GET /api/server/ping` 및 `POST /api/search/metadata`로 연결·인증을 확인합니다.")
            }

            Section("사진 보관함 권한") {
                HStack {
                    Label("현재 권한", systemImage: photoPermissionIcon)
                        .foregroundStyle(photoPermissionColor)
                    Spacer()
                    Text(photoPermissionLabel)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(photoPermissionColor)
                }

                if viewModel.photoAuthStatus == .notDetermined {
                    Button("사진 보관함 접근 허용") {
                        Task { await viewModel.requestPhotoAccess() }
                    }
                } else if viewModel.photoAuthStatus == .limited {
                    Text("일부 사진만 허용된 상태입니다. 모든 복구 항목을 검증하려면 설정에서 '전체 접근'으로 변경하세요.")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                    Button("iOS 설정 열기") {
                        openAppSettings()
                    }
                } else if viewModel.photoAuthStatus == .denied || viewModel.photoAuthStatus == .restricted {
                    Button("iOS 설정 열기") {
                        openAppSettings()
                    }
                }
            }

            Section {
                Button {
                    viewModel.saveSettings()
                    viewModel.selectedTab = .snapshot
                } label: {
                    HStack {
                        Text("다음: 1단계 스냅샷으로 이동")
                        Spacer()
                        Image(systemName: "chevron.right")
                    }
                }
            }
        }
        .navigationTitle("Immich 설정")
        .onDisappear {
            viewModel.saveSettings()
        }
    }

    private var photoPermissionLabel: String {
        switch viewModel.photoAuthStatus {
        case .authorized: return "전체 허용"
        case .limited: return "제한된 접근"
        case .denied: return "거부됨"
        case .restricted: return "제한됨"
        case .notDetermined: return "미요청"
        @unknown default: return "알 수 없음"
        }
    }

    private var photoPermissionIcon: String {
        switch viewModel.photoAuthStatus {
        case .authorized: return "checkmark.circle.fill"
        case .limited: return "exclamationmark.triangle.fill"
        case .denied, .restricted: return "xmark.circle.fill"
        case .notDetermined: return "questionmark.circle"
        @unknown default: return "questionmark.circle"
        }
    }

    private var photoPermissionColor: Color {
        switch viewModel.photoAuthStatus {
        case .authorized: return .green
        case .limited: return .orange
        case .denied, .restricted: return .red
        case .notDetermined: return .secondary
        @unknown default: return .secondary
        }
    }

    private func openAppSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }
}

// MARK: - Tab 2: Snapshot

private struct SnapshotTabView: View {
    @ObservedObject var viewModel: VerifierViewModel
    @State private var showOverwriteAlert = false
    @State private var showDeleteAlert = false

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("권장 작업 순서")
                        .font(.subheadline.weight(.semibold))
                    Label("1. 휴지통 복구 전 현재 보관함 스냅샷 저장", systemImage: "1.circle.fill")
                    Label("2. 사진 앱 '최근 삭제된 항목'에서 항목 복구", systemImage: "2.circle.fill")
                    Label("3. 앱으로 돌아와 새로 나타난 항목만 정밀 검증", systemImage: "3.circle.fill")
                }
                .font(.footnote)
                .padding(.vertical, 4)
            } header: {
                Text("1. 복구 전 기준 스냅샷")
            }

            Section("현재 스냅샷 상태") {
                if let snapshot = viewModel.baselineSnapshot {
                    LabeledContent("저장 시각", value: VerificationUtils.displayDateString(snapshot.createdAt))
                    LabeledContent("기준 장수", value: "\(snapshot.assetIdentifiers.count)건")
                    LabeledContent("현재 보관함", value: "\(viewModel.currentLibraryCount)건")
                    LabeledContent("새로 추가·복구 감지", value: "\(viewModel.pendingDeltaCount)건")
                        .foregroundStyle(viewModel.pendingDeltaCount > 0 ? .blue : .secondary)
                } else {
                    Text("저장된 기준 스냅샷이 없습니다.")
                        .foregroundStyle(.secondary)
                    if viewModel.hasPhotoReadAccess {
                        LabeledContent("현재 보관함", value: "\(viewModel.currentLibraryCount)건")
                    }
                }

                Button {
                    viewModel.refreshLibraryCounts()
                } label: {
                    Label("보관함 장수 새로고침", systemImage: "arrow.clockwise")
                }
                .disabled(!viewModel.hasPhotoReadAccess)
            }

            Section("스냅샷 관리") {
                Button {
                    if viewModel.baselineSnapshot != nil {
                        showOverwriteAlert = true
                    } else {
                        Task { await viewModel.saveCurrentSnapshot() }
                    }
                } label: {
                    HStack {
                        if viewModel.isUpdatingSnapshot {
                            ProgressView()
                                .padding(.trailing, 4)
                        } else {
                            Image(systemName: "square.and.arrow.down")
                        }
                        Text(viewModel.baselineSnapshot == nil ? "현재 보관함 스냅샷 저장" : "스냅샷 재저장 (덮어쓰기)")
                    }
                    .frame(maxWidth: .infinity)
                }
                .disabled(viewModel.isUpdatingSnapshot || viewModel.isScanning)

                if viewModel.baselineSnapshot != nil {
                    Button(role: .destructive) {
                        showDeleteAlert = true
                    } label: {
                        Label("스냅샷 초기화(삭제)", systemImage: "trash")
                    }
                    .disabled(viewModel.isUpdatingSnapshot || viewModel.isScanning)
                }

                if viewModel.photoAuthStatus == .limited {
                    Label("제한된 사진 접근 상태입니다. 복구된 항목이 누락되지 않도록 iOS 설정에서 '전체 접근'으로 변경하세요.", systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }

                if let msg = viewModel.snapshotMessage {
                    Text(msg)
                        .font(.footnote)
                        .foregroundStyle(.green)
                }
                if let err = viewModel.snapshotError {
                    Text(err)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }

            Section {
                Toggle("전체 보관함 대상 검증", isOn: $viewModel.verifyEntireLibrary)
            } footer: {
                Text(viewModel.verifyEntireLibrary
                     ? "주의: 스냅샷을 무시하고 현재 아이폰 사진 보관함 전체를 대상으로 검증합니다."
                     : "기본값: 스냅샷 저장 이후 새로 추가·복구된 항목만 골라서 빠르게 검증합니다.")
            }

            Section {
                Button {
                    viewModel.refreshLibraryCounts()
                    viewModel.selectedTab = .verify
                } label: {
                    HStack {
                        Text("다음: 2·3단계 검증으로 이동")
                        Spacer()
                        Image(systemName: "chevron.right")
                    }
                }
            }
        }
        .navigationTitle("기준 스냅샷")
        .alert("스냅샷을 덮어쓸까요?", isPresented: $showOverwriteAlert) {
            Button("취소", role: .cancel) {}
            Button("덮어쓰기", role: .destructive) {
                Task { await viewModel.saveCurrentSnapshot() }
            }
        } message: {
            Text("기존 스냅샷이 현재 보관함 기준으로 대체됩니다. 이미 복구한 사진이 있다면 기준에 포함될 수 있습니다.")
        }
        .alert("스냅샷을 삭제할까요?", isPresented: $showDeleteAlert) {
            Button("취소", role: .cancel) {}
            Button("삭제", role: .destructive) {
                viewModel.clearSnapshot()
            }
        } message: {
            Text("Documents/baseline_snapshot.json 파일이 삭제됩니다.")
        }
    }
}

// MARK: - Tab 3: Verify

private struct VerifyTabView: View {
    @ObservedObject var viewModel: VerifierViewModel

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                targetSummaryCard

                if viewModel.isScanning {
                    HStack(spacing: 8) {
                        Image(systemName: "sun.max.fill")
                            .foregroundStyle(.orange)
                        Text("검증 진행 중 화면 켜짐 유지 중")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.orange.opacity(0.12), in: Capsule())
                }

                actionButtonsCard

                if viewModel.scanPhase != .idle {
                    progressCard
                }
            }
            .padding()
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("정밀 검증")
    }

    private var targetSummaryCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("검증 대상 요약")
                .font(.headline)

            Divider()

            summaryRow(title: "Immich 서버", value: viewModel.serverURL.isEmpty ? "미설정" : viewModel.serverURL)
            summaryRow(
                title: "검증 범위",
                value: viewModel.verifyEntireLibrary ? "전체 보관함" : "스냅샷 이후 신규·복구 항목"
            )
            summaryRow(title: "예상 대상 건수", value: "\(viewModel.targetCountEstimate)건")

            if viewModel.photoAuthStatus == .limited {
                Label("제한된 사진 접근 상태입니다. 일부 복구 항목이 검증에서 빠질 수 있습니다.", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            if !viewModel.verifyEntireLibrary && viewModel.baselineSnapshot == nil {
                Label("스냅샷 탭에서 기준 스냅샷을 먼저 저장하거나 전체 검증을 켜세요.", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .padding()
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
    }

    private var actionButtonsCard: some View {
        VStack(spacing: 10) {
            if viewModel.isScanning {
                Button(role: .destructive) {
                    viewModel.cancelVerification()
                } label: {
                    Label("검증 중단(취소)", systemImage: "stop.circle.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent)
            } else {
                Button {
                    viewModel.startVerification()
                } label: {
                    Label("검증 시작", systemImage: "play.circle.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!viewModel.canStartVerification)

                if case .completed = viewModel.scanPhase {
                    Button {
                        viewModel.selectedTab = .results
                    } label: {
                        Label("결과 탭에서 확인하기 (\(viewModel.results.count)건)", systemImage: "arrow.right.circle")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
    }

    private var progressCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(phaseHeaderTitle)
                    .font(.headline)
                Spacer()
                if viewModel.isScanning {
                    ProgressView()
                }
            }

            if let indexProgress = viewModel.indexProgress {
                let scannedTotal = indexProgress.scannedImages + indexProgress.scannedVideos
                let elapsedMinutes = indexProgress.elapsedSeconds / 60
                let elapsedRemSeconds = indexProgress.elapsedSeconds % 60
                let elapsedText = String(format: "%02d:%02d", elapsedMinutes, elapsedRemSeconds)

                VStack(alignment: .leading, spacing: 6) {
                    Text("2단계: Immich 활성 인덱스 구축 (병렬 조회)")
                        .font(.subheadline.weight(.medium))
                    Text(indexProgress.phaseLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if let expectedTotal = indexProgress.expectedTotal, expectedTotal > 0 {
                        let clamped = min(scannedTotal, expectedTotal)
                        let percent = min(100, Int((Double(scannedTotal) / Double(expectedTotal)) * 100))
                        ProgressView(value: Double(clamped), total: Double(expectedTotal))
                        HStack {
                            Text("\(scannedTotal) / 약 \(expectedTotal)건 (\(percent)%)")
                            Spacer()
                            Text("경과 \(elapsedText)")
                        }
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    } else {
                        Text("경과 \(elapsedText)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    HStack(spacing: 12) {
                        Label("사진 \(indexProgress.scannedImages)", systemImage: "photo")
                        Label("동영상 \(indexProgress.scannedVideos)", systemImage: "video")
                        Label("제외 \(indexProgress.excludedCount)", systemImage: "trash.slash")
                            .foregroundStyle(.orange)
                    }
                    .font(.caption)
                    if indexProgress.lastPageDurationMs > 0 {
                        Text(String(format: "최근 응답 %.2f초", Double(indexProgress.lastPageDurationMs) / 1000.0))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let summary = viewModel.lastIndexSummary, !summary.warnings.isEmpty {
                ForEach(summary.warnings, id: \.self) { warning in
                    Label(warning, systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            if viewModel.scanPhase == .verifyingPhotos || viewModel.scanPhase == .completed {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Text("3단계: 스트리밍 SHA-1 + 라이브포토 + 메타데이터 검증")
                        .font(.subheadline.weight(.medium))

                    if viewModel.totalTargets > 0 {
                        ProgressView(value: Double(viewModel.processedTargets), total: Double(viewModel.totalTargets))
                        HStack {
                            Text("\(viewModel.processedTargets) / \(viewModel.totalTargets)")
                                .font(.caption.monospacedDigit())
                            Spacer()
                            if !viewModel.currentFilename.isEmpty {
                                Text(viewModel.currentFilename)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    } else {
                        Text("검증 대상 신규·복구 항목이 없습니다.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    liveTallyRow
                }
            }

            if case .failed(let message) = viewModel.scanPhase {
                Divider()
                Label(message, systemImage: "xmark.octagon.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
            } else if case .cancelled = viewModel.scanPhase {
                Divider()
                Label("사용자에 의해 검증이 중단되었습니다.", systemImage: "stop.circle")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
        }
        .padding()
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
    }

    private var liveTallyRow: some View {
        HStack(spacing: 8) {
            ForEach(VerificationCategory.allCases) { category in
                VStack(spacing: 2) {
                    Text("\(viewModel.count(for: category))")
                        .font(.subheadline.bold().monospacedDigit())
                        .foregroundStyle(category.tintColor)
                    Text(category.shortTitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .background(category.tintColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private var phaseHeaderTitle: String {
        switch viewModel.scanPhase {
        case .idle: return "대기 중"
        case .buildingIndex: return "Immich 활성 인덱스 수집 중..."
        case .verifyingPhotos: return "아이폰 항목 검증 중..."
        case .completed: return "검증 완료"
        case .cancelled: return "검증 중단됨"
        case .failed: return "검증 실패"
        }
    }

    private func summaryRow(title: String, value: String) -> some View {
        HStack {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
        }
    }
}

// MARK: - Tab 4: Results

private struct ResultsTabView: View {
    @ObservedObject var viewModel: VerifierViewModel
    @State private var selectedCategory: VerificationCategory = .exactMatch
    @State private var showExactDeleteAlert = false
    @State private var showMetadataFirstAlert = false
    @State private var showMetadataSecondAlert = false
    @State private var showMissingUploadAlert = false
    @State private var showMetadataUploadAlert = false

    private var currentItems: [VerifiedAssetResult] {
        viewModel.results(for: selectedCategory)
    }

    private var metadataDeletionTargetIDs: Set<String> {
        let validIDs = Set(viewModel.results(for: .metadataMatch).map(\.localIdentifier))
        return viewModel.selectedMetadataIDs.intersection(validIDs)
    }

    private var metadataDeletionWarnedCount: Int {
        let targetIDs = metadataDeletionTargetIDs
        return viewModel.results(for: .metadataMatch)
            .filter { targetIDs.contains($0.localIdentifier) && (!$0.visualVerifiedSafe || !$0.guardWarnings.isEmpty) }
            .count
    }

    var body: some View {
        VStack(spacing: 0) {
            if let uploadProgress = viewModel.uploadProgressText {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(uploadProgress)
                        .font(.caption)
                        .foregroundStyle(.blue)
                        .lineLimit(1)
                    Spacer()
                    Button("중단") {
                        viewModel.cancelUpload()
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.red)
                }
                .padding(.horizontal)
                .padding(.vertical, 6)
                .background(Color.blue.opacity(0.1))
            }
            if let msg = viewModel.actionMessage {
                statusBanner(text: msg, color: .green, icon: "checkmark.circle.fill")
            }
            if let err = viewModel.actionError {
                statusBanner(text: err, color: .red, icon: "exclamationmark.triangle.fill")
            }

            if viewModel.results.isEmpty {
                ContentUnavailableView(
                    "검증 결과 없음",
                    systemImage: "photo.stack",
                    description: Text("검증 탭에서 검증을 완료하면 분류별 결과와 안전 정리 버튼이 표시됩니다.")
                )
            } else {
                summaryGrid
                    .padding(.horizontal)
                    .padding(.top, 10)

                Picker("분류", selection: $selectedCategory) {
                    ForEach(VerificationCategory.allCases) { category in
                        Text("\(category.shortTitle) (\(viewModel.count(for: category)))")
                            .tag(category)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 10)

                categoryActionBar

                if currentItems.isEmpty {
                    ContentUnavailableView(
                        "\(selectedCategory.shortTitle) 항목 없음",
                        systemImage: selectedCategory.systemImage,
                        description: Text("이 분류에 해당하는 항목이 없습니다.")
                    )
                } else {
                    List(currentItems) { item in
                        VerifiedAssetRow(
                            item: item,
                            showSelection: selectedCategory == .metadataMatch,
                            isSelected: viewModel.selectedMetadataIDs.contains(item.localIdentifier),
                            onToggleSelection: {
                                viewModel.toggleMetadataSelection(item.localIdentifier)
                            },
                            loadImmichThumbnail: { assetId in
                                await viewModel.loadImmichThumbnail(assetId: assetId)
                            }
                        )
                    }
                    .listStyle(.plain)
                }
            }
        }
        .navigationTitle("검증 결과")
        .toolbar {
            if let reportFile = viewModel.reportFile {
                ToolbarItem(placement: .topBarTrailing) {
                    ShareLink(
                        item: reportFile,
                        preview: SharePreview(reportFile.filename, image: Image(systemName: "doc.text"))
                    ) {
                        Label("JSON 내보내기", systemImage: "square.and.arrow.up")
                    }
                }
            }
        }
        .alert("완전 일치 항목을 삭제할까요?", isPresented: $showExactDeleteAlert) {
            Button("취소", role: .cancel) {}
            Button("휴지통으로 이동", role: .destructive) {
                Task { await viewModel.deleteExactMatches() }
            }
        } message: {
            let exactItems = viewModel.results(for: .exactMatch)
            let count = exactItems.count
            let size = VerificationUtils.formatBytes(viewModel.totalBytes(for: .exactMatch))
            let renderedCount = exactItems.filter(\.matchedViaRenderedVersion).count
            let editedCount = exactItems.filter(\.hasEditedVersion).count
            if renderedCount > 0 {
                Text("Immich 활성·온라인 인덱스에 SHA-1(및 라이브포토 연결 영상) 완전 일치로 확인된 \(count)건(\(size))을 iOS '최근 삭제된 항목'으로 이동합니다.\n\n주의: 이 중 \(renderedCount)건은 최종 렌더링/편집본(.fullSizePhoto/.fullSizeVideo) 기준으로 일치했으며(로컬 편집본 총 \(editedCount)건), 삭제 시 편집 전 베이스(되돌리기용)는 iPhone에 남지 않습니다.")
            } else if editedCount > 0 {
                Text("Immich 활성·온라인 인덱스에 SHA-1(및 라이브포토 연결 영상) 완전 일치로 확인된 \(count)건(\(size))을 iOS '최근 삭제된 항목'으로 이동합니다.\n\n주의: 이 중 \(editedCount)건에는 iOS 사진 앱의 로컬 편집본이 포함되어 있습니다.")
            } else {
                Text("Immich 활성·온라인 인덱스에 SHA-1(및 라이브포토 연결 영상) 완전 일치로 확인된 \(count)건(\(size))을 iOS '최근 삭제된 항목'으로 이동합니다.")
            }
        }
        .confirmationDialog(
            "메타데이터 일치 항목 확인 (1/2)",
            isPresented: $showMetadataFirstAlert,
            titleVisibility: .visible
        ) {
            Button("확인했고 다음 단계로 진행", role: .destructive) {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(350))
                    if !metadataDeletionTargetIDs.isEmpty {
                        showMetadataSecondAlert = true
                    }
                }
            }
            Button("취소", role: .cancel) {}
        } message: {
            let count = metadataDeletionTargetIDs.count
            let warnedCount = metadataDeletionWarnedCount
            if warnedCount > 0 {
                Text("선택된 \(count)건은 SHA-1이 다릅니다. 매칭된 Immich 자산의 파일명·해상도·용량을 직접 눈으로 확인하셨습니까?\n\n주의: 이 중 \(warnedCount)건은 화질 역전·연사 의심·키프레임 차이 등 경고가 있거나 시각 미검증 항목입니다.")
            } else {
                Text("선택된 \(count)건은 SHA-1이 다릅니다. 매칭된 Immich 자산의 파일명·해상도·용량을 직접 눈으로 확인하셨습니까?")
            }
        }
        .alert("최종 삭제 확인 (2/2)", isPresented: $showMetadataSecondAlert) {
            Button("취소", role: .cancel) {}
            Button("휴지통으로 이동", role: .destructive) {
                let ids = metadataDeletionTargetIDs
                Task { await viewModel.deleteMetadataMatches(ids: ids) }
            }
        } message: {
            let count = metadataDeletionTargetIDs.count
            let warnedCount = metadataDeletionWarnedCount
            if warnedCount > 0 {
                Text("선택된 메타데이터 일치 \(count)건을 iOS '최근 삭제된 항목'으로 이동합니다.\n\n주의: 이 중 \(warnedCount)건은 화질 역전·연사 의심·키프레임 차이 등 경고가 있거나 시각 미검증 항목입니다.")
            } else {
                Text("선택된 메타데이터 일치 \(count)건을 iOS '최근 삭제된 항목'으로 이동합니다.")
            }
        }
        .alert("누락 의심 원본을 Immich에 업로드할까요?", isPresented: $showMissingUploadAlert) {
            Button("취소", role: .cancel) {}
            Button("원본 업로드") {
                viewModel.uploadMissingMatchesToImmich()
            }
        } message: {
            let items = viewModel.results(for: .missingOrIncomplete)
            let count = items.count
            let editedCount = items.filter(\.hasEditedVersion).count
            if editedCount > 0 {
                Text("iPhone 원본 바이트(PHAssetResource) \(count)건을 재인코딩 없이 그대로 Immich(POST /api/assets)로 업로드합니다.\n\n참고: 이 중 \(editedCount)건은 편집본이 있는 항목이며, 편집 전 원본 파일(.photo/.video)이 업로드됩니다.\n\n기존 Immich 파일은 삭제되지 않으며, 업로드 후 재검증하면 '완전 일치'로 확인할 수 있습니다. (API Key에 asset.upload 권한 필요)")
            } else {
                Text("iPhone 원본 바이트(PHAssetResource) \(count)건을 재인코딩 없이 그대로 Immich(POST /api/assets)로 업로드합니다.\n\n기존 Immich 파일은 삭제되지 않으며, 업로드 후 재검증하면 '완전 일치'로 확인할 수 있습니다. (API Key에 asset.upload 권한 필요)")
            }
        }
        .alert("선택한 원본을 Immich에 업로드할까요?", isPresented: $showMetadataUploadAlert) {
            Button("취소", role: .cancel) {}
            Button("원본 업로드") {
                let ids = metadataDeletionTargetIDs
                viewModel.uploadMetadataMatchesToImmich(ids: ids)
            }
        } message: {
            let ids = metadataDeletionTargetIDs
            let count = ids.count
            let editedCount = viewModel.results(for: .metadataMatch)
                .filter { ids.contains($0.localIdentifier) && $0.hasEditedVersion }
                .count
            if editedCount > 0 {
                Text("선택된 \(count)건의 iPhone 원본 바이트(PHAssetResource)를 재인코딩 없이 그대로 Immich(POST /api/assets)로 업로드합니다.\n\n참고: 이 중 \(editedCount)건은 편집본이 있는 항목이며, 편집 전 원본 파일(.photo/.video)이 업로드됩니다.\n\n기존 Immich 파일은 삭제되지 않으며, 업로드 후 재검증하면 '완전 일치'로 확인할 수 있습니다. (API Key에 asset.upload 권한 필요)")
            } else {
                Text("선택된 \(count)건의 iPhone 원본 바이트(PHAssetResource)를 재인코딩 없이 그대로 Immich(POST /api/assets)로 업로드합니다.\n\n기존 Immich 파일은 삭제되지 않으며, 업로드 후 재검증하면 '완전 일치'로 확인할 수 있습니다. (API Key에 asset.upload 권한 필요)")
            }
        }
    }

    private var summaryGrid: some View {
        let columns = [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
        return LazyVGrid(columns: columns, spacing: 8) {
            ForEach(VerificationCategory.allCases) { category in
                let isActive = (selectedCategory == category)
                Button {
                    selectedCategory = category
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Image(systemName: category.systemImage)
                                .foregroundStyle(category.tintColor)
                            Text(category.shortTitle)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                            Spacer()
                            Text("\(viewModel.count(for: category))")
                                .font(.headline.monospacedDigit())
                                .foregroundStyle(category.tintColor)
                        }
                        Text(VerificationUtils.formatBytes(viewModel.totalBytes(for: category)))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(10)
                    .background(
                        RoundedRectangle(cornerRadius: 10)
                            .fill(isActive ? category.tintColor.opacity(0.14) : Color(.secondarySystemGroupedBackground))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(isActive ? category.tintColor : Color.clear, lineWidth: 1.5)
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder
    private var categoryActionBar: some View {
        switch selectedCategory {
        case .missingOrIncomplete:
            let count = viewModel.count(for: .missingOrIncomplete)
            if count > 0 {
                actionContainer {
                    VStack(spacing: 8) {
                        Button {
                            Task { await viewModel.createMissingAlbum() }
                        } label: {
                            Label("누락 의심 \(count)건을 iOS 앨범에 모으기", systemImage: "rectangle.stack.badge.plus")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .disabled(viewModel.isPerformingPhotoAction || viewModel.isScanning)

                        Button {
                            showMissingUploadAlert = true
                        } label: {
                            Label("누락 의심 \(count)건 원본 그대로 Immich 업로드", systemImage: "icloud.and.arrow.up")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .tint(.blue)
                        .disabled(viewModel.isPerformingPhotoAction || viewModel.isScanning)
                    }
                }
            }

        case .exactMatch:
            let count = viewModel.count(for: .exactMatch)
            if count > 0 {
                actionContainer {
                    Button(role: .destructive) {
                        showExactDeleteAlert = true
                    } label: {
                        Label("완전 일치 \(count)건 휴지통으로 이동", systemImage: "trash")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .disabled(viewModel.isPerformingPhotoAction || viewModel.isScanning)
                }
            }

        case .metadataMatch:
            let count = viewModel.count(for: .metadataMatch)
            if count > 0 {
                let selectedCount = metadataDeletionTargetIDs.count
                actionContainer {
                    VStack(spacing: 8) {
                        HStack(spacing: 10) {
                            Button("시각 통과만 선택") {
                                viewModel.selectVisuallySafeMetadata()
                            }
                            .font(.caption.weight(.medium))
                            .disabled(viewModel.isScanning || viewModel.isPerformingPhotoAction)
                            Button("전체 선택") {
                                viewModel.selectAllMetadata()
                            }
                            .font(.caption)
                            .disabled(viewModel.isScanning || viewModel.isPerformingPhotoAction)
                            Button("선택 해제") {
                                viewModel.clearMetadataSelection()
                            }
                            .font(.caption)
                            .disabled(selectedCount == 0 || viewModel.isScanning || viewModel.isPerformingPhotoAction)
                            Spacer()
                            if selectedCount > 0 {
                                Text("\(selectedCount)건")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.orange)
                            }
                        }

                        Button(role: .destructive) {
                            showMetadataFirstAlert = true
                        } label: {
                            let title = selectedCount > 0
                                ? "선택된 메타데이터 일치 \(selectedCount)건 휴지통으로 이동"
                                : "삭제할 항목을 먼저 선택하세요"
                            Label(title, systemImage: "trash")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                        .disabled(selectedCount == 0 || viewModel.isPerformingPhotoAction || viewModel.isScanning)

                        Button {
                            showMetadataUploadAlert = true
                        } label: {
                            let title = selectedCount > 0
                                ? "선택된 \(selectedCount)건 원본 그대로 Immich 업로드"
                                : "업로드할 항목을 먼저 선택하세요"
                            Label(title, systemImage: "icloud.and.arrow.up")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .tint(.blue)
                        .disabled(selectedCount == 0 || viewModel.isPerformingPhotoAction || viewModel.isScanning)
                    }
                }
            }

        case .readError:
            actionContainer {
                Label(
                    "읽기 실패 항목은 안전을 위해 삭제할 수 없습니다. 네트워크/iCloud 상태 확인 후 재검증하세요.",
                    systemImage: "lock.shield"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func actionContainer<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack {
            content()
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(Color(.secondarySystemGroupedBackground))
    }

    private func statusBanner(text: String, color: Color, icon: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .foregroundStyle(color)
            Text(text)
                .font(.caption)
                .foregroundStyle(color)
            Spacer()
        }
        .padding(.horizontal)
        .padding(.vertical, 6)
        .background(color.opacity(0.1))
    }
}

// MARK: - Result Row & Thumbnail Loader

private struct VerifiedAssetRow: View {
    let item: VerifiedAssetResult
    let showSelection: Bool
    let isSelected: Bool
    let onToggleSelection: () -> Void
    let loadImmichThumbnail: (String) async -> UIImage?

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            if showSelection {
                Button(action: onToggleSelection) {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(isSelected ? .orange : .secondary)
                }
                .buttonStyle(.plain)
                .padding(.top, 18)
            }

            if showSelection, let matched = item.matchedImmichAsset {
                VStack(spacing: 4) {
                    HStack(spacing: 4) {
                        VStack(spacing: 2) {
                            AssetThumbnailView(localIdentifier: item.localIdentifier)
                                .frame(width: 48, height: 48)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                            Text("iPhone")
                                .font(.system(size: 9))
                                .foregroundStyle(.secondary)
                        }
                        VStack(spacing: 2) {
                            ImmichThumbnailView(assetId: matched.id, loadThumbnail: loadImmichThumbnail)
                                .frame(width: 48, height: 48)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                            Text("Immich")
                                .font(.system(size: 9))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } else {
                AssetThumbnailView(localIdentifier: item.localIdentifier)
                    .frame(width: 60, height: 60)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(item.filename)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    badge(item.mediaKind.title, icon: item.mediaKind.systemImage, color: .blue)
                }

                HStack(spacing: 8) {
                    Text(VerificationUtils.displayDateString(item.creationDate))
                    Text("·")
                    Text(VerificationUtils.formatBytes(item.byteSize))
                }
                .font(.caption2)
                .foregroundStyle(.secondary)

                FlowBadgesView(item: item)

                Text(item.reason)
                    .font(.caption)
                    .foregroundStyle(item.category.tintColor)

                if !item.guardWarnings.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(item.guardWarnings, id: \.self) { warning in
                            Label(warning, systemImage: "shield.lefthalf.filled.badge.checkmark")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                    }
                    .padding(5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                }

                if let matched = item.matchedImmichAsset {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text("Immich:")
                                .fontWeight(.semibold)
                            Text(matched.originalFileName)
                                .lineLimit(1)
                            if matched.isArchived {
                                Text("[보관함]")
                                    .foregroundStyle(.indigo)
                            }
                        }
                        HStack(spacing: 6) {
                            Text(matched.resolutionText)
                            Text("·")
                            Text(matched.fileSizeInBytes.map(VerificationUtils.formatBytes) ?? "용량 미상")
                        }
                        .foregroundStyle(.secondary)
                    }
                    .font(.caption2)
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 6))
                }

                if let errorMessage = item.errorMessage, !errorMessage.isEmpty {
                    Text("오류: \(errorMessage)")
                        .font(.caption2)
                        .foregroundStyle(.red)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func badge(_ text: String, icon: String, color: Color) -> some View {
        Label(text, systemImage: icon)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .foregroundStyle(color)
            .background(color.opacity(0.12), in: Capsule())
    }
}

private struct FlowBadgesView: View {
    let item: VerifiedAssetResult

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                if item.matchedViaRenderedVersion {
                    badge("최종본 일치", icon: "sparkles", color: .teal)
                }
                if item.hasEditedVersion {
                    badge("편집본 존재", icon: "slider.horizontal.3", color: .purple)
                }
                if item.livePhotoVideoMissing {
                    badge("라이브포토 영상 누락", icon: "livephoto.slash", color: .red)
                }
                if item.category == .metadataMatch && item.visualVerifiedSafe && item.guardWarnings.isEmpty {
                    badge("시각 검증 통과", icon: "checkmark.shield.fill", color: .green)
                }
                if let sim = item.visualSimilarityPercent, let dhash = item.dhashDistance {
                    badge(String(format: "%.1f%% · dH %d", sim, dhash), icon: "eye", color: .indigo)
                }
            }
        }
    }

    private func badge(_ text: String, icon: String, color: Color) -> some View {
        Label(text, systemImage: icon)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .foregroundStyle(color)
            .background(color.opacity(0.12), in: Capsule())
    }
}

private struct ImmichThumbnailView: View {
    let assetId: String
    let loadThumbnail: (String) async -> UIImage?
    @State private var image: UIImage?
    @State private var loadedID: String?

    var body: some View {
        Group {
            if let image, loadedID == assetId {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    Color(.tertiarySystemFill)
                    Image(systemName: "server.rack")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .task(id: assetId) {
            if loadedID != assetId {
                image = nil
                loadedID = nil
            }
            let targetID = assetId
            let fetched = await loadThumbnail(targetID)
            guard !Task.isCancelled else { return }
            if let fetched {
                image = fetched
                loadedID = targetID
            }
        }
    }
}

@MainActor
private enum ThumbnailCache {
    static let manager = PHCachingImageManager()
}

private nonisolated final class ThumbnailWaitBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var hasFinished = false
    private var requestID: PHImageRequestID = PHInvalidImageRequestID

    func setRequestID(_ id: PHImageRequestID) {
        lock.lock()
        requestID = id
        lock.unlock()
    }

    func getRequestID() -> PHImageRequestID {
        lock.lock()
        defer { lock.unlock() }
        return requestID
    }

    func install(_ continuation: CheckedContinuation<Void, Never>) {
        lock.lock()
        if hasFinished {
            lock.unlock()
            continuation.resume()
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func finish() {
        lock.lock()
        guard !hasFinished else {
            lock.unlock()
            return
        }
        hasFinished = true
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume()
    }
}

private struct AssetThumbnailView: View {
    let localIdentifier: String
    @State private var image: UIImage?
    @State private var loadedIdentifier: String?
    @State private var requestID: PHImageRequestID = PHInvalidImageRequestID

    var body: some View {
        Group {
            if let image, loadedIdentifier == localIdentifier {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    Color(.tertiarySystemFill)
                    Image(systemName: "photo")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .task(id: localIdentifier) {
            let requestedID = localIdentifier
            if requestID != PHInvalidImageRequestID {
                ThumbnailCache.manager.cancelImageRequest(requestID)
                requestID = PHInvalidImageRequestID
            }
            if loadedIdentifier != requestedID {
                image = nil
                loadedIdentifier = nil
            }

            let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [requestedID], options: nil)
            guard !Task.isCancelled, let asset = fetched.firstObject else { return }

            let options = PHImageRequestOptions()
            options.deliveryMode = .opportunistic
            options.resizeMode = .fast
            options.isNetworkAccessAllowed = false

            let targetSize = CGSize(width: 120, height: 120)
            let waitBox = ThumbnailWaitBox()
            let newID = ThumbnailCache.manager.requestImage(
                for: asset,
                targetSize: targetSize,
                contentMode: .aspectFill,
                options: options
            ) { result, info in
                let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) == true
                let isCancelled = (info?[PHImageCancelledKey] as? Bool) == true
                let hasError = (info?[PHImageErrorKey] != nil)

                Task { @MainActor in
                    let callbackID = waitBox.getRequestID()
                    guard self.localIdentifier == requestedID,
                          callbackID == PHInvalidImageRequestID || self.requestID == callbackID else {
                        return
                    }
                    if let result {
                        self.image = result
                        self.loadedIdentifier = requestedID
                    }
                    if !isDegraded || isCancelled || hasError {
                        self.requestID = PHInvalidImageRequestID
                    }
                }

                if !isDegraded || isCancelled || hasError {
                    waitBox.finish()
                }
            }
            waitBox.setRequestID(newID)
            requestID = newID

            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    waitBox.install(continuation)
                }
            } onCancel: {
                waitBox.finish()
                Task { @MainActor in
                    if self.requestID == newID && newID != PHInvalidImageRequestID {
                        ThumbnailCache.manager.cancelImageRequest(newID)
                        self.requestID = PHInvalidImageRequestID
                    }
                }
            }
        }
    }
}
