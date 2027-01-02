# EngKor 협업 규칙

개편(v2) 작업을 셋이 나눠 할 때 지키는 규칙이에요.

## 1. 브랜치

| 브랜치 | 용도 | 직접 커밋 |
|---|---|---|
| `main` | 배포용. 여기에 올라가면 실제 사이트에 반영돼요 | 하지 않음 |
| `v2` | 개편 작업을 모으는 곳 | 하지 않음 (작업 브랜치를 합침) |
| `work/이름-작업` | 각자 작업하는 곳 | 자유롭게 |
| `archive/2026-12-05` | 1달 챌린지 버전 보관본 | 절대 하지 않음 |

작업 브랜치 이름은 영어 소문자와 `-`를 써요.

- `work/hyunho-instant-access`
- `work/jisoo-diary-screen`
- `work/dongeun-ai-feedback`

## 2. 작업 순서

처음 한 번만 해요.

```bash
git clone https://github.com/engkorproject/EngKorProject.git
```

```bash
cd EngKorProject
```

```bash
git switch v2
```

```bash
git config alias.engkor-check '!bash tools/engkor-check.sh'
```

새 작업을 시작할 때 (이름과 작업은 바꿔서):

```bash
git switch v2
```

```bash
git pull
```

```bash
git switch -c work/name-task
```

작업한 뒤 올릴 때:

```bash
git add 바꾼파일
```

```bash
git commit -m "무엇이 바뀌었는지 쉬운 한국어로"
```

```bash
git push -u origin work/name-task
```

그다음 GitHub에서 Pull Request(PR)를 만들어요. 받는 브랜치(base)는 꼭 `v2`로 골라요 (기본값은 `main`이에요).

누가 합치는지는 바꾼 내용에 따라 달라요.

| 바꾼 내용 | 합치는 사람 |
|---|---|
| DB(`supabase/` 폴더 포함), 접근 권한, 로그인·가입·계정 삭제 | 현호가 확인하고 합쳐요 |
| 화면 문구, 디자인처럼 위에 해당하지 않는 변경 | PR을 만든 사람이 바로 합쳐요 |

- 위의 두 종류가 섞여 있거나 헷갈리면 현호에게 확인받아요.
- 합칠 때 충돌이 나면 혼자 억지로 풀지 말고, 같은 부분을 고친 사람과 같이 확인해요.
- 화면 코드가 `index.html` 한 파일에 몰려 있어요. 작업을 작게 나눠서 자주 합쳐요.

작업 중에 `v2`가 바뀌었으면 내 작업 브랜치에서 가져와요.

```bash
git pull origin v2 --no-rebase
```

## 3. 커밋 메시지

- 제목은 한국어로, 개발자가 아니어도 무엇이 바뀌었는지 알 수 있게 써요.
- "버그 수정", "기능 개선"처럼 뭉뚱그리지 않아요.
- 본문은 버그의 원인, 중요한 동작 변화, 그렇게 만든 이유가 필요할 때만 한두 문장으로 써요.
- 한 커밋에는 한 가지 변경을 담아요.

좋은 예: `새 계정이 결제 없이 일기를 쓸 수 있게 함`

## 4. 상태 확인: engkor-check

작업을 시작할 때와 올린 뒤에 실행해요.

```bash
git engkor-check
```

설정 전이거나 안 될 때:

```bash
bash tools/engkor-check.sh
```

- Mac의 터미널에서 실행해요.
- 브랜치, 커밋 안 한 파일, GitHub와의 차이, `v2`의 새 작업, 실제 사이트 상태를 보여줘요.
- 아무것도 수정하지 않아요 (GitHub의 최신 정보만 받아와요).
- 결과는 `정상` / `확인` / `오류` 세 단계예요. `오류`가 나오면 팀에 알려요.
- `tools/` 폴더는 지금 `v2`와 작업 브랜치에만 있어요.

## 5. 하지 말아야 할 것

- **이 저장소는 누구나 볼 수 있어요.** 비밀번호, API 키, `service_role` 키, 접속 토큰, 회원 이메일 같은 개인정보를 커밋하지 않아요.
- `git push --force`를 쓰지 않아요.
- 다른 사람 이름의 폴더(`Jisoo/`, `hyunho/`)는 본인에게 확인하고 고쳐요.

## 6. Supabase (DB)

웹과 앱, 개발 중인 `v2`와 실제 서비스가 **같은 Supabase**를 써요. 브랜치와 상관없이 DB를 바꾸면 바로 실제 서비스에 적용돼요.

- 테이블, 권한, 함수, 예약 작업을 바꾸기 전에 팀에 먼저 알려요.
- 저장해 둘 구조 변경 SQL에는 번호를 붙여요. 번호를 쓰기 전에 Supabase에 저장된 최신 번호를 확인해요. 한 번만 쓰는 조회나 수정에는 번호를 붙이지 않아요.
- 조회 결과에는 키가 섞일 수 있어요 (특히 트리거 정의). 결과 파일을 저장소나 채팅에 올리지 않아요.
- 구조를 바꾼 SQL은 실행한 뒤 `supabase/sql/`에 남겨요. 이미 실행한 파일이라 **다시 실행하지 않아요.**

### v2 DB 구조 (SQL 43~48)

| 표 | 용도 |
|---|---|
| `diaries`, `diary_photos` | 일기 글과 사진 경로. 사진 파일은 Cloudflare R2에 있고 본인만 봐요 |
| `ai_corrections` | AI 교정 결과. 하루 1회, 일기당 1회 |
| `feedback_requests`, `mentor_feedback` | 멘토 피드백 요청(요청 시점의 글 복사본)과 답변(질문 답변, 문장별 교정, 총평) |
| `mentor_settings` | 멘토 배정 순서 |
| `subscriptions`, `subscription_payments`, `payment_events` | 구독과 결제 기록 |
| `newsletter_issues`, `journal_topics` | 뉴스레터, 오늘의 주제 |
| `app_settings`, `kr_holidays` | 가격과 쿠폰 수 같은 설정값, 한국 공휴일 |

화면에서는 표에 직접 쓰지 말고 이 함수를 써요 (일기 글과 사진은 직접 저장해요).

| 누가 | 함수 |
|---|---|
| 회원 | `my_coupons`, `next_feedback_due`, `request_mentor_feedback`, `cancel_feedback_request`, `mark_feedback_seen`, `is_paid`, `record_my_consent`(가입 동의), `set_my_ai_consent`(AI 동의와 철회) |
| 멘토 | `my_mentor_requests`, `send_mentor_feedback` |
| AI 서버 함수만 | `start_ai_correction`(교정할 글과 모델을 받아요), `finish_ai_correction`(결과를 저장해요. 실패하면 결과를 `null`로 보내요) |

- 요청한 뒤에는 `notify-submission`, 답변한 뒤에는 `notify-feedback`을 `{ requestId }`로 불러요. 요청과 답변마다 메일은 한 번만 가요.
- 쿠폰은 결제할 때마다 새로 채워져요.
- 구독 결제, 해지, 환불은 서버 함수 `paypal` 하나가 처리해요. `subscriptions`와 `subscription_payments`를 손으로 고치지 않아요.
- 결제는 `app_settings`의 `payments_open`이 `on`일 때만 열려요. EU와 영국에서 접속했거나 국가를 알 수 없으면 결제할 수 없어요. 가격은 `price_usd`를 바꾸면 새로 구독하는 회원부터 적용돼요.
- AI 교정 결과(`finish_ai_correction`)는 이 모양의 JSON으로 저장해요. 고칠 것이 없으면 `corrections`를 빈 목록으로 보내요. 이 모양이면 일기 상세 화면에 바로 나와요.

  ```json
  { "corrections": [{ "before": "맛있은 떡볶이를 먹었어요.", "after": "맛있는 떡볶이를 먹었어요.", "note": "맛있다 becomes 맛있는 before a noun." }] }
  ```

- 뉴스레터는 `newsletter_issues`에 넣으면 화면에 나와요. 본문은 일반 글이고, 빈 줄은 새 문단, `## `로 시작하는 줄은 소제목이에요. 표지는 `images/`에 올린 파일의 경로(`images/파일이름.webp`)를 `cover_path`에 적어요.
- 일기는 서버 함수 `media`의 `delete-diary`로만 지워요. 사진 파일까지 함께 지워져요.
- 멘토는 회원의 이름, 이메일, 일기 표를 볼 수 없어요. 요청받은 글만 `my_mentor_requests`로 받아요.
- 유료 여부, 쿠폰 수, 하루 횟수는 DB 함수가 확인해요. 화면에서만 막지 않아요.

## 7. 버전

- 배포한 버전은 태그로 남겨요. 개편 첫 웹 오픈이 `v2.0.0`이에요.
- 버그 수정은 셋째 자리(`v2.0.1`), 새 기능은 둘째 자리(`v2.1.0`), 구조 개편은 첫째 자리(`v3.0.0`)를 올려요.
- 이전 버전은 `archive/2026-12-05` 브랜치와 `v2026.12.05`, `v1.0.0` 태그에서 볼 수 있어요.
