# 메모탭 잠금화면 카드 릴레이 서버

잠금화면 카드(Live Activity)는 시작 후 8시간이 지나면 iOS가 끝내버립니다.
이 서버는 약 7시간 반마다(시간표 카드일 때는 자정 직후에도) APNs로 "새 카드 시작" 푸시를 보내
카드가 하루 종일 이어지게 합니다. 새 카드가 뜨면 앱이 잠깐 깨어나 실제 메모를 채우고 예전 카드를 정리합니다.

- **메모 내용은 서버로 보내지 않습니다.** 서버가 아는 건 푸시 토큰, 랜덤 설치 ID, 시간대, 카드 종류, 언어뿐입니다.
- 구성: Lambda 함수 URL(앱 등록) + EventBridge Scheduler(설치마다 일회성 예약 1개) + APNs. DB 없음.
- 비용: Lambda·Scheduler 무료 한도 안에서 동작하도록 설계했습니다 (API Gateway, Secrets Manager 미사용).

> ⚠️ 이 저장소는 공개 저장소입니다. `.p8` 키, 키 ID 같은 값은 **절대 커밋하지 말고** Lambda 환경 변수에만 넣으세요.

---

## 1. Apple Developer — APNs 인증 키 발급

1. [Certificates, Identifiers & Profiles → Keys](https://developer.apple.com/account/resources/authkeys/list) → **+**
2. 이름 입력 → **Apple Push Notifications service (APNs)** 체크 → Configure에서 환경 **Sandbox & Production** 선택 → 저장
3. `AuthKey_XXXXXXXXXX.p8` 다운로드 (**한 번만** 받을 수 있으니 안전한 곳에 보관) → **Key ID**(10자리) 메모
4. 터미널에서 키를 base64 한 줄로 복사:
   ```bash
   base64 -i ~/Downloads/AuthKey_XXXXXXXXXX.p8 | pbcopy
   ```

## 2. Xcode — Push Notifications 기능 추가

Tapst 타깃 → **Signing & Capabilities** → **+ Capability** → **Push Notifications**.
(위젯 타깃에는 필요 없습니다.)

## 3. AWS — 리전은 서울(ap-northeast-2) 기준

아래 `<ACCOUNT_ID>`는 본인 AWS 계정 ID(12자리)로 바꿔 넣으세요.

### 3-1. Scheduler용 역할

IAM → 역할 → 역할 생성 → **사용자 지정 신뢰 정책**에 `iam/scheduler-trust.json` 붙여넣기
→ 이름 `tapst-relay-scheduler-role` → 생성 후 인라인 정책으로 `iam/scheduler-policy.json` 추가.

### 3-2. Lambda 함수

1. Lambda → 함수 생성 → 이름 **`tapst-live-relay`**, 런타임 **Node.js 22.x**, 아키텍처 arm64
2. 코드 탭에서 기본 파일을 지우고 **`index.mjs`** 내용을 그대로 붙여넣기 → Deploy
3. 구성 → 일반 구성: 메모리 128MB, 제한 시간 **15초**
4. 구성 → 환경 변수:

   | 키 | 값 |
   |---|---|
   | `APNS_KEY_ID` | 1단계의 Key ID |
   | `APNS_TEAM_ID` | `C24GVMX59M` |
   | `APNS_PRIVATE_KEY_BASE64` | 1단계에서 복사한 base64 한 줄 |
   | `SCHEDULER_ROLE_ARN` | `arn:aws:iam::<ACCOUNT_ID>:role/tapst-relay-scheduler-role` |

5. 구성 → 권한 → 실행 역할 클릭 → 인라인 정책으로 `iam/lambda-policy.json` 추가
6. 구성 → **함수 URL** → 생성 → 인증 유형 **NONE** → 저장 후 나온 URL 복사
7. (권장) 구성 → 동시성 → 예약된 동시성 **5** (악용 시 비용 상한. 계정 한도가 낮아 설정이 안 되면 건너뛰어도 됩니다)

### 3-3. 과금 알림 (권장)

Billing → Budgets → 예산 생성 → 월 **$1** 초과 시 이메일 알림. (예산 2개까지 무료)

## 4. 앱에 서버 주소 넣기

`Tapst/TapstLiveRelay.swift`의 `endpoint`에 3-2에서 복사한 함수 URL을 넣고 빌드합니다.
비어 있으면 릴레이 기능은 완전히 꺼진 상태로, 앱은 예전과 똑같이 동작합니다.

## 5. 테스트

1. 실기기에 Xcode로 설치(Debug 빌드 → sandbox APNs 사용)하고 앱을 한 번 엽니다.
2. Lambda 환경 변수에 `RELAY_INTERVAL_MINUTES` = `10` 을 임시로 추가 → 앱을 다시 열어 카드 갱신
   (이후 예약은 10분 간격으로 걸립니다).
3. 10분 뒤 확인할 것:
   - 알림과 함께 새 카드가 뜨는지, 잠시 뒤 실제 메모로 채워지는지
   - 잠금화면에 카드가 **한 장만** 남는지 (예전 카드 정리)
   - 알림이 소리 없이 조용히 오는지, 화면이 켜지는지
4. Lambda → 모니터링 → CloudWatch 로그에서 `retry`/`stop` 로그가 없는지 확인
5. 확인이 끝나면 **`RELAY_INTERVAL_MINUTES`를 반드시 삭제**하세요 (기본 7.5시간).

## 실기기 테스트 결과 (2026-12-12)

- 10분 간격으로 밤새 끊김 없이 카드가 교체됨, 실제 메모가 채워진 카드 **한 장만** 남음
- 교체 알림은 무음(`relay_silence.caf`)으로 소리 없음. 단, **화면 켜짐/사용 중 배너는 남음**
- `RELAY_ALERT=off`(알림 없이 시작)는 **카드가 뜨지 않음** → Apple 문서대로 알림 필수. 이 변수는 넣지 마세요.
- 배너를 줄이는 장치: 앱을 열 때 카드가 2시간 이상 지났으면 알림 없이 새 카드로 교체하고 서버 예약도 7.5시간 뒤로 미룸

## 동작 메모

- 성공: 다음 예약 = 7.5시간 뒤 (시간표 모드면 현지 자정 직후 중 더 이른 쪽)
- APNs 410 / `BadDeviceToken`: 앱 삭제 등으로 판단 → 예약 삭제
- 그 외 실패: 15분 뒤 재시도
- 앱에서 카드가 사라지면(예: '할 일이 없으면 숨기기') 앱이 서버에 중지 요청 → 예약 삭제
