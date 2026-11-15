# iCloud 동기화 충돌 억제와 데이터 공유 설계

작성: 2026-11-15 · 대상: iOS/iPadOS/Mac Catalyst 앱 (`ios/todo.xcodeproj`)

## 1. 현재 구조 요약

| 항목 | 현재 구현 | 근거 |
| --- | --- | --- |
| 전송 계층 | SwiftData `ModelConfiguration(cloudKitDatabase: .private(...))` → 내부적으로 `NSPersistentCloudKitContainer` | `FullCloudSyncService.prepareCloudStore` |
| 와이어 모델 | `CloudDataRevision` append-only 리비전 (itemKey, logicalClock, installationID, contentDigest, payload) | `FullCloudSyncEngine.swift` |
| 안정적 레코드 ID | `Entity/<uuid>` 또는 base64url 문자열 identity. 메일 액션 Todo는 `deterministicTodoID` | `CloudModelCodec`, `EmailAnalysisContract` |
| 순서 결정 | wall clock 미사용. 논리 시계 → installationID → revisionID 순 (`CloudRevisionOrder`) | 기기 간 시계 차이에 영향 없음 |
| 서버 변경 토큰 | `NSPersistentCloudKitContainer`가 소유 (직접 `CKServerChangeToken` 관리 안 함) | 플랫폼 소유 |
| 오프라인/재시작 | write-ahead journal (`pendingApplies`, `pendingPublications`) | `CloudSyncJournal` |
| 충돌 검토 | `modelConflicts` → 보류 → `ICloudConflictReviewView`에서 선택, 원본은 `CloudSyncConflictArchive`에 보존 | |

### 컨테이너와 "여러 앱"

- entitlements: `iCloud.$(PRODUCT_BUNDLE_IDENTIFIER)`.
- iPhone · iPad · Mac Catalyst는 같은 번들 ID(`pieroot.sift-todo`)이므로 **같은 컨테이너**를 공유합니다. 실제 다중 기기 충돌은 여기서 생깁니다.
- QA(`pieroot.sift-todo.qa`)와 정식 빌드는 **컨테이너가 분리**되어 있어 서로 충돌하지도, 공유하지도 않습니다.
- **결정: QA↔정식 공유는 하지 않습니다(현행 유지).** QA 빌드가 실사용자 데이터에 새 스키마로 쓰는 위험이 이득보다 큽니다. 필요해지면 별도 승인 항목입니다.

## 2. 충돌 발생 지점 (변경 전)

1. **두 기기가 서로 다른 필드를 동시에 편집**
   - 같은 논리 시계로 publish되면 `competingPeers`가 되어 수동 검토로 갔습니다.
   - 한쪽이 먼저 동기화되면 `concurrent`가 되어 역시 수동 검토로 갔습니다.
   - 실제로 겹친 변경이 없어도 검토가 필요했습니다.
2. **오프라인 편집 후 재연결**
   - 그 사이 다른 기기가 publish했다면 위와 같은 `concurrent` 검토로 갔습니다.
3. **같은 안정 ID의 중복 생성**
   - 예: 두 기기가 같은 메일 액션을 각자 수집한 경우입니다.
   - 동시에 publish하면 내용이 사실상 같아도 `createdAt`/`updatedAt` 차이 때문에 검토가 필요했습니다.
   - 순차적이면 원격본으로 조용히 덮어썼습니다.

## 3. 적용한 충돌 억제 (1단계, 이번 변경)

### 3.1 base 없는 필드 단위 병합

- **허용 엔티티:** `Todo`, `Persona`, `Memo`만 대상입니다.
  - `EmailMessage`는 기존 분석 수렴 경로를 씁니다.
  - `MeetingRecord`는 파일과 삭제 fence에 의존하므로 제외합니다.
- **LWW와 수동 검토의 경계:** `CloudModelCodec.mergePolicies`가 정합니다.

| 규칙 | 필드 | 동작 |
| --- | --- | --- |
| user (기본값) | 정책에 없는 모든 필드: title, notes, tags, dueDate, isCompleted 등 | 모든 버전에서 **같아야** 합니다. 하나라도 다르면 **수동 검토** |
| newest (결정적 LWW) | `computedPriorityScore`, `priorityReason`, `ai*` | 논리 리비전 순서상 최신 후보를 씁니다. 로컬 미발행본이 최신입니다. wall clock은 쓰지 않습니다 |
| 날짜 결합 | `createdAt` 최소, `updatedAt` 최대, `completedAt` 최소 (양쪽 모두 완료일 때만) | 대칭적이며, 어떤 편집이 이길지 결정하지 않습니다 |

**왜 base 없는 병합인가 (설계 결정):**
- 처음에는 로컬 sidecar에 공통 조상을 두는 3-way 병합을 구현했습니다.
- 독립 리뷰에서 두 경로가 발견됐습니다. 둘 다 사용자 편집이 조용히 되돌려질 수 있는 경로입니다.
  - (H1) 자기 publish 후 base가 낡는 경우입니다. 이때 원격의 의도적 되돌림이 사라지거나, 두 기기가 서로 다른 병합 결과를 내며 무한히 반복됩니다.
  - (H2) 논리 시계가 key 전체에서 공유되는 경우입니다. 시계 값이 더 크다는 사실만으로는 그 리비전이 base에서 파생됐다는 증거가 되지 않습니다.
- 와이어 리비전에 ancestry 정보가 없으므로 어떤 로컬 버전도 공통 조상임을 증명할 수 없습니다.
- 그래서 1단계는 **편집 주체를 가릴 필요가 없는 경우만** 자동으로 합칩니다. 이 경우는 모든 사용자 필드가 이미 같아 파생 값과 시간만 다릅니다.
- 진짜 3-way 병합은 ancestry 필드가 생기는 2단계(5장)로 미룹니다.
- 이 방식은 사용자 필드를 버리지 않습니다. 따라서 병합 전 버전을 보관하는 백스톱과 sidecar 저장소가 필요 없습니다. 디스크, 아카이브, 크래시 상태가 늘지 않습니다.

**억제되는 충돌:**
- 같은 사용자 동작을 한 뒤 각 기기가 AI 우선순위나 `updatedAt`만 따로 갱신해 같은 논리 시계에서 경쟁하는 경우
- 두 기기가 같은 작업을 완료한 경우 (완료 시각이 서로 다름)
- 같은 안정 ID를 두 기기가 독립적으로 생성한 경우 (메일 액션 Todo, 기본 Persona 등)

**계속 수동 검토로 가는 경우:**
- 서로 다른 사용자 필드를 동시에 편집한 경우
- 같은 필드를 다르게 편집한 경우
- 편집과 삭제가 맞선 경우

어느 경우든 데이터는 버려지지 않습니다.

### 3.2 안전장치

- **판정 일원화:** 검토 판정(`modelConflicts`)과 수행(`reconcile`)이 같은 헬퍼 `automaticMerge`를 씁니다.
- **경합 보류 (리뷰 H3 수정):**
  - 대상: 같은 패스에서 검토 판정이 이미 실행된 뒤, `reconcile` 시점에 경쟁·동시 편집 상태가 된 병합 대상 key입니다.
  - 동작: 병합할 수 없으면 `deferredKeys`로 보류하고, 다음 패스에서 검토로 넘깁니다. 로컬본을 publish해 원격 분기를 지우지 않습니다.
  - 예외: 검토 없이 엔진만 호출하는 경로는 기존 fallback을 유지합니다.
- **편집 없는 기기의 로컬본 (리뷰 R1 수정):** 로컬 사본은 실제 미발행 편집(baseline과 다름)이거나 독립 생성(baseline 없음)일 때만 후보에 넣습니다. 편집하지 않은 세 번째 기기가 낡은 파생 값을 다시 publish하지 않게 하기 위해서입니다.
- **결정성:** 후보는 `CloudRevisionOrder`로 정렬하고, 출력은 canonical 바이트로 냅니다. 두 기기가 동시에 병합해도 같은 digest가 나옵니다.
- **크래시 안전:** 병합 결과의 publication intent를 미리 journal에 쓰지 않습니다.
  - apply 후 publish 전에 중단되면, 재시작 뒤 같은 병합을 다시 계산합니다. 결과가 로컬과 같으므로 그대로 publish합니다.
  - 그 사이 병합할 수 없는 분기가 도착했다면 보류합니다.
- **중복 생성의 기존 경로:** 원격 asset이 아직 없으면(`missingPayload`) 기존 held-apply intent로 남깁니다.

### 3.3 마이그레이션·롤백

- 스키마 변경, 새 파일, 데이터 삭제가 모두 없습니다. `CloudDataRevision`도 그대로입니다.
- 구버전으로 롤백하면 병합 결과는 일반 리비전으로 받아집니다.

### 3.4 테스트

**`ios/todoTests/CloudSyncMergeTests.swift`**

| 시나리오 | 테스트 |
| --- | --- |
| 두 기기 동시 편집 (같은 논리 시계, 10년 시계 차이): 같은 완료와 각자 다른 AI 재계산 → 자동 수렴 | `simultaneousEquivalentEditsConverge` |
| 두 기기 동시 편집: 서로 다른 사용자 필드 → 검토, 양쪽 보존 | `disjointUserEditsStayReviewed` |
| 다른 기기의 되돌림을 되살리지 않음 (리뷰 H1 회귀) | `revertedRenameIsNotResurrected` |
| 오프라인 후 재연결 (원격 연속 publish 2회) → 수렴 / 사용자 편집 충돌 → 보류 | `offlineEquivalentEditReconnects`, `offlineDivergentEditIsHeld` |
| 패스 도중 분기 도착 → 보류 (리뷰 H3 회귀) | `peerArrivingMidPassIsHeld` |
| 편집 없는 세 번째 기기 → 검토 없이 같은 병합 결과 (리뷰 R1 회귀) | `uneditedThirdDeviceTakesMerge` |
| 병합 apply 후 publish 전 중단 → 재시작 replay | `interruptedMergeReplays` |
| 중복 생성 (동시/순차) 수렴, 내용이 다른 중복은 검토 | `duplicateCreationConverges`, `divergentDuplicateCreationIsReviewed` |
| 코덱 대칭성·실패 폐쇄 | `codecMergeContract` |

**`ios/todoTests/CanonicalFileURLTests.swift`**
- 기기 전용 `/private/var` 경로 정규화 회귀를 다룹니다 (7장).

## 4. 남은 갭

- **G1. 서로 다른 사용자 필드의 동시 편집:** 여전히 수동 검토입니다. 2단계 ancestry가 생기면 자동 병합할 수 있습니다.
- **G2. 로컬 무편집 fork:** A가 L을 publish했는데, 이를 보지 못한 B가 더 큰 논리 시계로 R을 publish하는 경우입니다. A는 R을 그대로 적용합니다(레코드 단위 LWW). 이는 기존 동작이며 2단계에서 다룹니다.
- **G3. 순차 중복 생성에서 사용자 텍스트가 다른 경우:** 기존처럼 원격본을 적용합니다. 동시 publish된 경우에는 검토로 갑니다. 2단계에서 다룹니다.
- **G4. 로컬 미발행 파생 값이 원격의 재계산보다 오래된 경우:** `newest` 규칙은 로컬을 최신으로 취급합니다. 예를 들어 로컬은 `updatedAt`만 바뀌었는데 원격은 AI를 다시 계산했다면, 원격의 새 AI 값 대신 로컬 값이 남습니다. 사용자 필드는 영향을 받지 않고, 파생 값은 다음 재계산 때 갱신됩니다.
- **G5. 병합 대상이 아닌 엔티티:** 검토 이후 도착한 분기 경합은 기존 동작 그대로입니다.

## 5. 2단계 제안 (승인 필요): 리비전 ancestry와 3-way 병합

- **방식:**
  - `CloudDataRevision`에 version vector 필드를 추가합니다. 예: `versionVector: String = ""`, `{installationID: clock}` JSON.
  - 분기의 공통 조상을 증명할 수 있을 때만 필드 단위 3-way 병합을 합니다.
  - 공통 조상 = 두 vector의 성분별 최솟값에 해당하는 로컬 보관 버전입니다.
  - 결합 필드는 그룹 단위로 다룹니다. 예: 완료 여부와 완료 시각, 일정 묶음, 캘린더 연결 묶음.
- **해결 범위:** G1·G2·G3를 해결합니다.
- 추가형 변경이지만 다음 이유로 **별도 승인**이 필요합니다.
  - CloudKit production 스키마에 넣은 필드는 **삭제할 수 없습니다**.
  - 스키마를 먼저 production에 배포하지 않고 이 필드를 쓰는 빌드를 내보내면 export가 거부되어 동기화가 멈춥니다.
  - 새 속성으로 마이그레이션된 `full_cloud_<account>.store`를 구버전 번들이 열지 못할 수 있어 롤백 비용이 생깁니다. 배포 전에 검증해야 합니다.
- **배포 순서:**
  1. dev 스키마에서 검증합니다.
  2. production 스키마를 배포합니다.
  3. 읽기만 하는 빌드(빈 vector 허용)를 배포합니다.
  4. 쓰는 빌드를 배포합니다.

## 6. 데이터 공유 설계

### 같은 Apple ID의 여러 기기

private database 하나로 충분합니다. 현재 구조 그대로이며 CKShare가 필요 없습니다.

### 사용자 간 공유: 결정과 단계

- **플랫폼 제약**
  - SwiftData의 `cloudKitDatabase`는 private 스코프만 지원합니다. Apple DTS 포럼 답변 기준이며, 오래된 답변이라 구현 전에 재확인해야 합니다.
  - Core Data `NSPersistentCloudKitContainer`는 iOS 15부터 `.shared` 스코프 스토어를 지원합니다. `share(_:to:)`로 `CKShare`를 만들고, zone 단위 공유도 가능합니다(WWDC21 "Build apps that share data through CloudKit and Core Data").
- **현재 아키텍처와 맞지 않는 점**
  - 전체 데이터가 account에 묶인 단일 journal/archive와 append-only 리비전 스토어로 흐릅니다.
  - 메일 본문과 회의 전사 같은 민감 데이터가 함께 있습니다.
  - 그래서 기존 private 동기화에 공유를 섞으면 안 됩니다.
- **결정:** 공유는 **별도 shared-scope 스토어**로 분리하고, 항목 단위 명시적 opt-in으로 합니다.
  1. **2-a 범위 정의:** 공유 대상(예: 공유 Todo 리스트)과 제외 대상(메일·회의·건강)을 확정합니다. 제품 결정이 필요합니다.
  2. **2-b 스택:** 공유 전용 Core Data `NSPersistentCloudKitContainer`를 둡니다. private 스토어와 `.shared` 스토어 두 개를 쓰고, 공유 대상만 별도 엔티티로 둡니다. 기존 SwiftData 전체 동기화는 손대지 않습니다.
  3. **2-c 공유 수락:** `UICloudSharingController`(Catalyst 포함)와 `userDidAcceptCloudKitShareWith`를 연결합니다. 참가자 권한(읽기/쓰기)을 매핑합니다.
  4. **2-d 충돌:** 공유 엔티티에는 1단계 필드 정책을 재사용합니다(정책은 entity 이름 기준).
  5. **2-e 마이그레이션:** 기존 Todo를 공유로 옮길 때는 **복사 후 원본 유지**를 원칙으로 합니다. 원본 삭제는 별도 승인 항목입니다.

## 7. 기기 전용 경로 정규화 결함 (함께 수정)

- **증상:** 실기기에서만 회의 파일 동기화 관련 `FullCloudSyncTests` 5개가 `.invalidPath`로 실패했습니다.
- **원인:** `resolvingSymlinksInPath()`/`standardizedFileURL`은 **경로가 존재할 때만** 앞의 `/private`를 떼어 냅니다.
  - 기기의 컨테이너는 `/private/var` 아래에 있고 `/var`는 그 심볼릭 링크입니다.
  - 그래서 생성 전에 정규화한 root는 `/private/var/…`로 남습니다.
  - 나중에 만든 하위 경로는 `/var/…`가 되어 접두사·동일성 검사가 실패했습니다.
  - 호스트에서도 `/private/tmp`로 재현됩니다.
  - 실제 회의 오디오와 복구 마커 동기화에도 영향을 줄 수 있는 결함입니다.
- **수정:** `URL.canonicalFileURL`을 추가했습니다(`CanonicalFileURL.swift`). 가장 깊은 존재하는 조상만 해석하고, 아직 없는 구성요소는 다시 붙입니다.
  - 적용 위치: `CloudFileStore`, `MeetingDeletionFence`, `MeetingCaptureRecoveryStore`, `MeetingOfflineTranscriptionService`, `MeetingAudioExporter`, `MeetingFLACPartWriter`의 root 정규화
  - 심볼릭 링크 거부 검사는 그대로입니다.
- **검증:**
  - 시뮬레이터에서는 `/private/tmp` root로 회귀 테스트를 돌렸고 통과했습니다.
  - **실기기 재실행은 아직 안 했습니다.**

## 8. 실제 기기 검증 (남은 작업)

- 서명하지 않은 빌드는 `CKContainer(identifier:)`에서 entitlement 누락으로 크래시합니다. 다음 확인에는 **서명된 빌드**가 필요합니다.
  - 실제 iPhone과 Mac Catalyst 사이의 동시 완료 수렴
  - 7장 수정의 실기기 재실행
- 단위 테스트는 엔진과 코덱을 실제 SwiftData in-memory 스토어로 검증합니다. CloudKit 전송 자체는 검증하지 않습니다.
