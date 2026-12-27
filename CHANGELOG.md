# Changelog

이 프로젝트의 주요 변경사항은 [Keep a Changelog](https://keepachangelog.com/ko/1.1.0/) 형식을 따르며, 버전 관리는 [Semantic Versioning](https://semver.org/lang/ko/)을 따릅니다.

## [Unreleased]

## [1.2.0] - 2026-12-27

### Added
- 내장 로컬 HTTP (Streamable HTTP) MCP 서버 추가 (`http://127.0.0.1:41923/mcp`, `127.0.0.1` 로컬 전용 및 `Host`/`Origin` 검증)
- MCP 도구 7종(`list_notes`, `get_note`, `create_note`, `update_note`, `toggle_task`, `delete_note`, `set_desktop_window`) 및 리소스(`paperlet://notes`, `paperlet://notes/<uuid>`) 제공
- macOS 설정 창(`⌘,`)에 MCP 서버 ON/OFF, 포트 설정, 실행 상태 표시 및 T3 Code·Codex·Antigravity용 원클릭 설정 복사 버튼 추가
- 메모 보드 하단 상태 바에 `MCP` 실행 상태 표시 및 앱 메뉴 `MCP 서버 설정…` 추가

## [1.1.0] - 2026-12-14

### Added
- 앱 버전 표기(`v1.1.0`) 및 업데이트 알림 버튼 추가 (메모 보드 하단 상태 바)
- macOS 설정 창(`⌘,`) 및 앱 메뉴 `업데이트 확인…` 추가
- GitHub Releases 기반 macOS OTA 자동 업데이트 기능 추가 (자동/수동 확인, SHA-256 무결성 검증, DMG 다운로드 후 자동 교체 및 재시작)

### Changed
- OTA 자동 업데이트(네트워크 조회 및 앱 번들 교체)를 위해 App Sandbox 비활성화

## [1.0.0] - 2026-12-14

### Added
- 5가지 색상의 포스트잇 메모 작성, 검색, 정렬 및 보드 상단 고정 기능
- 마크다운(제목, 목록, 체크리스트, 인용구, 인라인 서식) 렌더링 및 할 일 체크박스 토글
- 메모를 바탕화면 개별 스티키 창으로 분리, 항상 위 고정 및 편집 잠금 기능
- 전체 / 고정한 메모 / 할 일 메모 / 바탕화면에 열린 메모 및 색상별 필터
- 릴리즈 자동화 스크립트(`scripts/release.sh`) 및 GitHub Actions 릴리즈 워크플로우 추가
