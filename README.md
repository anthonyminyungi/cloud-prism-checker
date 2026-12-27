# ImmichPhotoVerifier (`cloud-prism-checker`)

[cloud-prism](https://github.com/anthonyminyungi/cloud-prism)의 **iOS 동반 유틸리티 앱**입니다.  
iPhone 사진 앱(특히 "최근 삭제된 항목" 복구 항목)의 사진·동영상·라이브포토가 내 셀프호스팅 Immich 서버에 **활성·온라인 상태(휴지통/오프라인 제외)**로 온전히 존재하는지 정밀 검증하고, 안전하게 정리하거나 원본 바이트 그대로 재업로드할 수 있습니다.

> 외부 서드파티 패키지 없이 Apple 기본 프레임워크(`SwiftUI`, `Photos`, `CryptoKit`, `CoreGraphics`, `ImageIO`, `Security`, `UniformTypeIdentifiers`)만 사용합니다.

## `cloud-prism`과의 관계

- [cloud-prism](https://github.com/anthonyminyungi/cloud-prism)의 중복 판별 및 안전 가드 로직을 iOS/Swift로 포팅해 반영했습니다:
  - 지각적 시각 유사도 검증(마스크 dHash, 16×16 정규화 RGB 상관관계, 색차/국소 패치 MAE, `p98` 휘도 차이, 종횡비 차이) 및 EXIF 1~8 방향 정규화 (`VisualVerifier.swift`)
  - 화질/해상도/재생시간/용량 역전 가드 및 연사(Burst) 오매칭 방지
  - Immich v1/v2 및 v3+ API 호환 (`duration` 문자열/밀리초 정규화, `visibility` 필터 폴백)

## 주요 기능 (4단계 UI)

0. **설정**
   - Immich 서버 URL(`UserDefaults`) 및 API Key(`Keychain`) 저장
   - `GET /api/server/ping` + `POST /api/search/metadata` 연결·인증 테스트
1. **복구 전 기준 스냅샷**
   - `PHAsset.localIdentifier` 집합을 `Documents/baseline_snapshot.json`에 저장해, 복구 이후 새로 나타난 항목만 검증 가능 (전체 보관함 검증 토글 지원)
2. **Immich 활성 라이브러리 인덱스 구축 (Fail-Closed)**
   - 휴지통 자산을 중복으로 취급하는 `bulk-upload-check`를 사용하지 않고, `POST /api/search/metadata`로 활성 자산(`IMAGE` + `VIDEO`, `archive`/`hidden` 포함)만 병렬 수집
   - `isTrashed != false` 또는 `isOffline == true` 항목은 원천 제외
3. **정밀 검증 (스트리밍 SHA-1 + 라이브포토 + 시각 비교)**
   - 메모리 안전한 스트리밍 SHA-1 계산 (`PHAssetResourceManager` → `CryptoKit.Insecure.SHA1`, 0바이트 오류 Fail-Closed 처리)
   - Pass 1A(원본 `.photo`/`.video`), Pass 1B(최종 렌더링본 `.fullSizePhoto`/`.fullSizeVideo`) SHA-1 완전 일치 확인
   - 라이브포토 연결 영상 교차 검증 (`livePhotoVideoId`, `.pairedVideo` SHA-1, `.fullSizePairedVideo` SHA-1, 단건 `GET /api/assets/{id}` Fail-Closed 조회)
   - Pass 2 시각 유사도 + 화질/연사/키프레임 차이 가드
4. **결과 확인 · 안전 정리 · 원본 업로드**
   - 4단계 분류(`완전 일치`, `메타 일치`, `누락 의심`, `읽기 실패`) 및 JSON 리포트 내보내기
   - 자동 삭제 없음: 누락 의심 항목 전용 iOS 앨범(`Immich_누락의심_YYYYMMDD`) 생성, `완전 일치` 확인 후 삭제, `메타 일치` 개별 선택 + 2단계 확인 삭제
   - `누락 의심` / 선택한 `메타 일치` 항목의 **재인코딩 0% 원본 스트리밍 업로드 (`POST /api/assets`)**

## 요구 사항

- iOS 17.0+
- Xcode (Swift 5 / Swift Concurrency)
- 셀프호스팅 Immich 서버 (v1/v2/v3+)

## 로컬 빌드 및 실기기 사이드로딩

1. 저장소를 클론한 뒤 개인 서명 설정 파일을 생성합니다:
   ```bash
   cp LocalSigning.xcconfig.example LocalSigning.xcconfig
   ```
2. `LocalSigning.xcconfig`에 본인의 Apple Team ID와 Bundle ID를 입력합니다 (`LocalSigning.xcconfig`는 `.gitignore`에 포함되어 커밋되지 않습니다):
   ```xcconfig
   DEVELOPMENT_TEAM = YOUR_APPLE_TEAM_ID
   PRODUCT_BUNDLE_IDENTIFIER = com.yourname.ImmichPhotoVerifier
   ```
   *(또는 Xcode의 `Signing & Capabilities`에서 직접 Team/Bundle ID를 선택해도 됩니다.)*
3. Xcode에서 `cloud-prism-checker.xcodeproj`를 열고 아이폰을 연결해 `Cmd + R`로 실행합니다.

## 필요한 Immich API Key 권한

- 검증 및 썸네일 비교: `asset.read` (필수)
- 앱 내 **「원본 그대로 Immich 업로드」** 버튼 사용 시: `asset.upload` (추가 필요)

## 네트워크/권한 설정 안내 (`Info.plist`)

- `NSPhotoLibraryUsageDescription`: 사진 보관함 검증 및 선택 정리
- `NSLocalNetworkUsageDescription`: 로컬 네트워크/Tailscale Immich 서버 연결
- `NSAppTransportSecurity`: 셀프호스팅 LAN/Tailscale HTTP 통신을 위해 `NSAllowsLocalNetworking = true`, `NSAllowsArbitraryLoads = true`가 설정되어 있습니다. HTTPS 환경만 사용하는 경우 필요에 맞게 축소하세요.

## 라이선스

[MIT](LICENSE)
