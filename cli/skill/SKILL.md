---
name: teum-cli
description: "Teum 사용량·리셋 시각을 조회해 Claude Code·Codex(다중 프로필 포함)·AGY Claude/Gemini·Kiro의 작업 예산을 조절한다. 장시간 작업, 병렬 AI 실행, 저잔량·중단·모델 선택을 판단하거나 사용량을 확인할 때 사용한다."
---
# Teum 사용량 연동
실행 파일은 `~/.local/bin/teum-cli`, 앱 배포본의 구현은 `Teum.app/Contents/Resources/cli/teum_cli.py`이며, 소스 설치는 클론 폴더의 `cli/teum_cli.py`를 사용합니다. `teum-cli --help`에서 실제 명령을 확인합니다.

## 현재 세션 판단
자기 호스트·프로필·모델에 해당하는 한도만 봅니다. 다른 계정의 고갈로 현재 작업을 멈추지 않습니다.
```bash
teum-cli budget --host codex --profile work --model gpt-6.1-sol --json
teum-cli budget --host claude --model opus --json
teum-cli budget --host claude --profile team --model opus --json
teum-cli budget --host agy --model gemini-4-argon-medium --json
teum-cli budget --host kiro --model claude-opus-5.5 --json
```
- Claude Code는 `CLAUDE_CONFIG_DIR`로 개인(`~/.claude`)과 팀 시트(`~/.claude-team`, `--profile team`)를 구분합니다. 팀 폴더로 실행한 세션의 훅은 자동으로 팀 한도를 봅니다.
- Codex는 `CODEX_HOME`으로 기본(`~/.codex`)과 추가 프로필(`~/.codex-<이름>`)을 구분합니다. AGY는 실제 모델명으로 Claude/GPT 또는 Gemini 그룹을 선택합니다.
- `fresh:false`·`stage:unknown`이면 `teum-cli refresh` 후 다시 봅니다. 과거 값으로 0%나 100%를 추정하지 않습니다. 조회는 AI 추론을 쓰지 않고 로그인도 전환하지 않습니다.
- `normal`: 현재 작업 유지. `conserve`: 반복·큰 입력을 줄이고 `recommended_model` 검토. `critical`: 가벼운 모델과 마무리·인계 검토. 모든 모드에서 동시 실행 수는 무제한(`max_parallel: null`). `pause`: 새 추론 작업 중지, 현재 상태와 재개 조건을 파일에 남깁니다.
- 장시간 작업은 `poll_seconds` 간격으로 확인합니다. 모델별 한도가 있는 Claude는 `--model`에 실제 모델을 줍니다. 모델을 모르면 공통 한도만 판단됩니다.
- UI의 경고 제외/숨김은 **AI 예산 제외가 아닙니다.** 임계값은 `teum-cli policy show` 또는 `policy set`으로 별도 관리합니다. 사용자가 이번 작업에 준 예산·중단 조건이 우선합니다.

## 새 AI 작업을 실제로 조절
```bash
teum-cli run --host codex --profile work --model gpt-6.1-sol --prompt "범위가 정해진 작업" --dry-run
teum-cli run --host agy --model gemini-4-argon-medium --prompt "범위가 정해진 작업"
```
`run`은 단발 실행용입니다. 새 프로세스의 모델·effort·시작 간격을 적용합니다. 동시 실행 슬롯·대기열 제한은 없습니다. 소진/미확인 상태면 실행하지 않습니다. 실행 중 새로 확인된 소진은 **자기가 시작한 프로세스 그룹에만 SIGINT**를 보내며 강제 종료하지 않습니다. 다른 앱·세션을 종료하거나 전역 기본 모델을 바꾸지 않습니다. 권한·샌드박스 옵션은 추가하지 않습니다.

현재 네이티브 세션에 들어오는 훅은 **권고 문맥**입니다. 훅이 그 세션의 모델·서버 토큰 속도를 이미 바꿨다고 말하지 않습니다. 실제 지원되는 `/model`·호스트 API 또는 새 `run` 실행을 사용하고, 지원하지 않으면 중단·인계 후 사용자가 선택하게 합니다. 이 스킬은 새 하위 에이전트 실행 권한을 부여하지 않습니다.

## 명령과 결과
- `status --json`: 연결된 계정의 값·윈도·freshness. `refresh`: 실제 값 새로 읽기.
- `gate ...`: 사용 가능 0, 소진 75, 미확인 78. `budget`은 상태를 JSON으로 읽는 용도라 성공 시 0.
- 앱 설정 → **AI 실행**에서 전체·계정별 절약·긴축 모드를 켜고 끕니다. CLI는 `policy set --conserve-mode off|on`이며 `--stream`으로 계정별 설정을 바꿉니다. 기준값을 보존하고 전체 끄기가 우선합니다. 끄면 모델·effort·시작 간격의 자동 절약 조절이 중지됩니다. 소진·미확인 실행 확인은 유지합니다.
- `policy set --stream claude --conserve 20 --critical 5 --stop-at 0`: 해당 스트림만 기준 변경. `--auto-switch off`로 자동 모델 변경 해제.
- `doctor`: 수집기·데이터·설치된 연결 확인.
설정·캐시는 `~/Library/Application Support/Teum/`입니다. 인증 토큰을 CLI 출력·스킬·인계 문서에 복사하지 않습니다.

## 합의한 일회성 세션 알림
사용자와 이번 세션의 기준·대응을 합의한 경우에만 등록합니다. 예를 들어 주간 잔여10%에서 인계하고 멈추기로 했을 때:
```bash
teum-cli watch add --host codex --profile work --session "$CODEX_THREAD_ID" --window weekly --below 10 --message "진행 상태를 남기고 새 작업을 멈추기" --hours 12 --json
teum-cli watch list --json
teum-cli watch check --host codex --session "$CODEX_THREAD_ID" --json
teum-cli watch cancel --id 등록결과의ID
```
실제 현재 세션 ID를 사용합니다. 생략 시 TEUM_SESSION_ID / CODEX_THREAD_ID / CLAUDE_SESSION_ID / KIRO_SESSION_ID를 확인합니다. 없으면 현재 호스트의 세션 정보를 확인하며, 임의 ID나 다른 세션 ID로 자동 전달된다고 말하지 않습니다. 호스트 훅의 session_id/conversationId/sessionId와 같아야 합니다. `--host`와 프로필·모델도 자신의 실제 실행 환경에 맞춥니다.

`--window auto`는 해당 모델에 적용되는 가장 낮은 한도, short는 하루 미만, weekly는6~8일 한도, 다른 값은 실제 window ID입니다. 기준 이하는 포함되며 오래된/리셋 전 값으로 발동하지 않습니다. 설치된 훅의 다음 호출 또는 watch check에서 한 번 전달하고 끝납니다. 훅 미지원·기존 세션에서 훅이 다시 로드되지 않았다면 도구 실행·작업 구간 사이에 watch check를 호출합니다. 알림은 합의된 대응을 상기시키며, 프로세스 종료·모델 변경을 자동 실행하지 않습니다. 추론 중 실시간 강제 주입으로 설명하지 않습니다. 기본12시간/최대24시간 만료, 작업이 끝나면 남은 조건을 취소합니다. 앱 설정 ‘세션 알림’에서도 확인·취소할 수 있습니다.

## 멀티 에이전트 오케스트레이션 분배 (`route`)
병렬 서브에이전트 2개 이상이나 무거운 독립 작업을 맡기기 전에 연결된 계정들의 일일 페이스와 가중치를 확인해 배분합니다.
```bash
teum-cli route --role subagent --tier low --count 8 --json   # 경량 작업 (계정별 low 모델로 자동 번역)
teum-cli route --role subagent --tier mid --count 4 --json   # 표준 작업 (기본 모델, --tier 생략 가능)
teum-cli route --role subagent --tier high --count 2 --json  # 고난도 핵심 작업 (상위 모델)
teum-cli route --matrix                                      # 역할별 선택과 페이스(%p/일)
teum-cli route --show-policy                                 # 현재 router-policy.json 확인
```
- **페이스 × 가중치 공식**: `daily_pace` = (주간 잔여 − 예비 10%) ÷ max(0.25일, 리셋까지 일수). 5시간 한도가 25% 미만이면 감점·10% 이하면 제외, 한 계정당 최대 비중 상한(기본 50%)으로 5시간 윈도 과집중을 방지합니다.
- **자동 가중치(기본) + 수동 배수 우선**: Teum의 실측 추정 토큰량(`plan-capacity.json`의 1%p당 환산 토큰)으로 계정 간 상대 크기를 자동 보정하며, 앱 설정(**AI 실행 → 에이전트 분배**)에서 수동 배수를 지정하면 수동 배수가 우선합니다.
- **기본값 (Opt-in)**: 신규 설치 시 자동 분배는 기본 꺼짐(`router_enabled: false`)입니다. 사용자가 Teum 앱의 4번 페이지(**에이전트 배분**)나 설정(**AI 실행 → 에이전트 분배**)에서 켠 경우(`router_enabled: true`)에만 훅 분산 권고·노치 알림·자동 분배를 적용하고, 꺼져 있으면 강제 분산하지 않고 현재 호스트만 사용합니다.
- **실행 방식**: 자체 호스트 슬롯은 네이티브 서브에이전트를 우선하고, 타 호스트 슬롯은 `assignments[].noninteractive_cmd`(예산 관문이 필요하면 `teum_run_cmd`)를 `TEUM_SUBAGENT_DEPTH=1`과 함께 백그라운드로 실행합니다(`TEUM_SUBAGENT_DEPTH>=1` 자식 워커는 재분산 금지).
- **오케스트레이터 3단 모델 등급 분배 권고 (남의 AI 모델명 추측 금지)**: AI마다 모델 ID가 다르므로, 오케스트레이터는 타 호스트 모델명을 직접 외워 적지 말고 **작업 난이도에 따라 `--tier low | mid | high`만 선택**해 Teum이 각 계정의 설정 모델로 번역한 `noninteractive_cmd`를 그대로 사용합니다.
  - **`--tier low` (경량)**: 단순 탐색·파일 검색·로그 요약·정형 추출·대량 반복 스캔 → 각 계정의 경량 모델(`fast_model`, AGY 네이티브는 `flash`/`flash_lite`)
  - **`--tier mid` (표준, 기본)**: 코드 구현·리팩터링·복합 리서치·문서 초안 → 각 계정의 주 사용 모델(`default_model`)
  - **`--tier high` (상위)**: 아키텍처 결정·난제 디버깅·최종 심층 리뷰 등 소수 핵심 워커 → 각 계정의 상위 모델(`high_model`; 단 `manual_only` 전용 계정·모델은 사용자 명시 시에만 사용)
  - **혼합 배치 패턴**: 예) 12개 워커를 띄울 때 전부 같은 등급으로 띄우지 말고, 탐색 8개는 `--tier low --count 8`, 핵심 구현 4개는 `--tier mid --count 4`(또는 난제 2개는 `--tier high --count 2`)로 나눠 호출합니다.
- 앱 설정 → **AI 실행 → 에이전트 분배**에서 계정별 참여(수동 전용), 주 사용 모델, 가중치, 역할별 순서·모델 오버라이드, 노치 배분 알림을 직접 편집하고, 노치/패널 4번 페이지(**에이전트 배분**)에서 실시간 비율과 최근 배분 이력을 확인할 수 있습니다.

`teum-cli plan --json`은 실제 주간 한도와 리셋 일정에 따른 계정별 %p 배분 권고입니다. 미래100%는 예상이고 계정간 토큰/시간 등가나 자동전환을 뜻하지 않습니다.
