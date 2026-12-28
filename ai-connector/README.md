# FocusFense AI 연결 서버

MCP 도구로 집중 계획, 세션 시작·종료, 기록, 요약, 프리셋을 관리합니다. 이 서버의 기록은 D1에 저장됩니다. 기존 Flutter 앱의 로컬 기록 및 Windows 차단 설정과는 아직 동기화되지 않습니다. 세션 시작은 서버에 시작 시각을 기록하며 기기 타이머나 차단 기능을 실행하지 않습니다.

## 개발 확인

Node 24에서 이 폴더에서 npm test를 실행합니다. 테스트는 SQLite와 테스트 JWT 서명을 사용합니다.

## 운영 설정

운영 배포에는 별도 승인이 필요합니다. Cloudflare Worker에 worker.js를 연결하고 schema.sql을 적용한 D1을 DB로 바인딩합니다. PUBLIC_ORIGIN, OAUTH_ISSUER, OAUTH_AUDIENCE, OAUTH_JWKS_URL을 설정합니다. OAuth 서버는 리소스 대상이 일치하는 RS256 JWT 액세스 토큰과 focus:read, focus:write 범위를 발급해야 합니다. 예시는 인증 서버를 포함하지 않습니다. 공개 메타데이터는 /.well-known/oauth-protected-resource에 있습니다.

GPT 및 Claude의 사용자 지정 원격 MCP 연결에 HTTPS /mcp와 OAuth 발급자를 등록합니다. Gemini API 클라이언트에서는 MCP tools/list 결과를 gemini.mjs의 geminiDeclarations에 전달하고 callFocus로 실행합니다. 쓰기 작업은 호스트의 사용자 승인 UI를 거쳐야 합니다. 토큰은 모델이나 로그에 노출하지 마세요.

실제 AI 계정 연결, Cloudflare 배포, 앱 동기화는 검증되지 않았습니다.
