# Paperlet

마크다운을 지원하는 macOS 포스트잇 메모 앱입니다. 보드에서 메모를 모아보거나 바탕화면에 개별 스티키 창으로 띄워둘 수 있습니다.

![Paperlet](docs/images/main.jpg)

## 기능

- 5가지 색상의 메모 작성, 검색, 정렬 및 보드 상단 고정
- 마크다운 문법(제목, 목록, 체크리스트, 인용구, 인라인 서식) 렌더링 및 할 일 체크박스 토글
- 메모를 바탕화면 개별 창으로 분리, 항상 위 고정 및 편집 잠금
- 전체 / 고정한 메모 / 할 일 메모 / 바탕화면에 열린 메모 및 색상별 필터
- AES-256-GCM 자동 암호화 저장 (암호화 키는 macOS 키체인에 이 기기 전용으로 보관, 기존 평문 메모 자동 마이그레이션)
- 내장 로컬 HTTP MCP 서버 (`http://127.0.0.1:41923/mcp`) — Paperlet 실행 중 T3 Code, Codex, Antigravity 등 AI 에이전트에서 메모 조회·검색·생성·수정·체크리스트 토글·바탕화면 창 제어 지원

## MCP 연결

Paperlet이 실행 중일 때 `설정 (⌘,)`에서 MCP 서버 상태와 포트를 관리하고 설정을 바로 복사할 수 있습니다.

- **Endpoint (Streamable HTTP)**: `http://127.0.0.1:41923/mcp`
- **Codex CLI**: `codex mcp add paperlet --url http://127.0.0.1:41923/mcp`
- **T3 Code / Antigravity**: `url`에 `http://127.0.0.1:41923/mcp` 등록

## 실행 방법

```sh
git clone https://github.com/INT31302/Paperlet.git
cd Paperlet
open 'Untitled Project.xcodeproj'
```

Xcode에서 **MyApp** 스킴과 **My Mac**을 선택해 실행합니다.

## 구조

- `MyApp/` — 메모 보드, 마크다운 파서·편집기, 바탕화면 스티키 윈도우 관리
