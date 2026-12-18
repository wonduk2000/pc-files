# 회사 PC 자료 (PC자료)

휴대폰에서 회사 PC의 파일을 찾아 메일로 보내는 앱입니다.

- **앱 화면**: `docs/` 폴더 → GitHub Pages로 배포됩니다. 휴대폰에서 "홈 화면에 추가"하면 앱처럼 쓸 수 있습니다.
- **PC 서버**: `server.ps1` (PowerShell, 추가 설치 없음). [Tailscale](https://tailscale.com)의 `tailscale serve` 를 통해 https로만 접속합니다.
- **업데이트**: 코드가 바뀌면 `publish.ps1`이 버전을 올리고 GitHub에 푸시합니다. 휴대폰 앱은 새 `version.json`을 보면 스스로 새로고침합니다. PC 서버는 `server.ps1`이 바뀌면 스스로 재시작합니다.

## 파일
| 파일 | 역할 |
|---|---|
| `docs/` | 앱 화면 (index.html, manifest, service worker, 아이콘) |
| `server.ps1` | PC에서 파일 목록·검색·다운로드·ZIP·절전 API 제공 |
| `run.ps1` | 서버를 계속 실행 (자동 재시작) |
| `setup.ps1`, `설치.bat` | 비밀번호 설정, 부팅 시 자동 실행 등록 |
| `제거.bat` | 자동 실행 해제 |
| `publish.ps1` | 버전 갱신 + GitHub 푸시 |

비밀번호(해시), 로그인 세션, 로그, PC 주소 같은 정보는 저장소에 올라가지 않습니다(`.gitignore`).
