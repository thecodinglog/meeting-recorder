# 회의 녹음기 · Meeting Recorder

macOS 메뉴바에서 시스템 오디오와 마이크를 녹음하고, 로컬 모델로 한국어를 전사하고 Codex·Claude로 회의록을 정리하는 앱입니다. SwiftUI와 Core Audio로 구현했습니다.

<img src="Resources/AppIcon.png" width="128" alt="회의 녹음기 아이콘" />

## 할 수 있는 일

- 시스템 오디오와 마이크를 별도 트랙으로 저장하고 하나의 M4A로 합치기
- Teams·NAVER WORKS·Zoom 등의 마이크 사용을 감지해 녹음 시작·정지 제안
- 전화 앱의 통화 감지 시 자동 녹음하는 설정(기본 켜짐)
- 녹음 중 자동 잠자기 방지 설정(기본 켜짐)과 화면 켜 두기 설정(기본 꺼짐), 설정 유지
- 녹음 목록, 재생, 파형 탐색, 이름 변경, 구간 자르기와 원본 ZIP 백업
- whisper.cpp로 한국어 전사, 선택적으로 ECAPA 모델로 화자 구분
- 여러 녹음의 전사·회의록 작성을 작업 큐에서 순차 처리
- 녹음 저장 위치 변경, 기존 위치의 녹음 열기, 로그인 시 실행 설정

녹음 전에 참석자에게 알리고 동의를 받으세요. 회의 봇이나 참석자 알림은 제공하지 않습니다. 시스템 오디오에는 회의 외의 알림음·음악도 포함될 수 있습니다.

## 요구 사항

| 기능 | 필요한 것 |
| --- | --- |
| 빌드·녹음·편집 | macOS 15 이상, Xcode 16 이상(Swift 6 포함) |
| 한국어 전사 | `whisper-cli`, Whisper 모델 |
| 여러 명의 화자 구분 | Python 3.12, `diarize/requirements.txt`의 패키지, ECAPA 모델 |

Swift 패키지에는 외부 의존성이 없습니다. 전사·화자 구분은 선택 사항이며, 설치하지 않아도 녹음과 편집은 가능합니다. 개발 검증 환경은 Apple Silicon입니다. Intel Mac과 모든 회의 앱·오디오 장치 조합에서의 동작을 보장하지 않습니다.

## 소스에서 실행

Xcode를 설치하고 처음 실행해 필요한 구성 요소 설치를 마칩니다. 활성 개발 도구는 `xcode-select -p`, Swift 버전은 `swift --version`으로 확인합니다.

```sh
git clone https://github.com/thecodinglog/meeting-recorder.git
cd meeting-recorder
swift test
./build.sh
open build/MeetingRecorder.app
```

`build/MeetingRecorder.app`을 `/Applications`로 옮겨 사용할 수 있습니다. 빌드는 현재 Mac의 아키텍처용입니다. `swift run` 대신 앱 번들을 실행해야 권한 설명과 포함된 화자 구분 스크립트를 사용할 수 있습니다.

`build.sh`는 로컬 Apple Development 인증서가 있으면 사용하고, 없으면 임시 서명(ad-hoc)을 합니다. 서명을 직접 지정하려면 `CODE_SIGN_IDENTITY="인증서 이름 또는 SHA-1" ./build.sh`, 임시 서명을 강제하려면 `CODE_SIGN_IDENTITY=- ./build.sh`를 사용합니다. 임시 서명으로 다시 빌드하면 녹음 권한을 다시 허용해야 할 수 있습니다. 이 빌드는 Developer ID 공증을 거친 배포본이 아닙니다.

처음 녹음할 때 **마이크**, **시스템 오디오 녹음**, 저장 위치 접근 권한을 허용합니다. 화면 영상은 녹화하지 않습니다. 시스템 오디오 권한을 허용한 뒤 앱을 다시 실행해야 할 수 있습니다. 로그인 시 자동 실행은 첫 일반 실행에서 등록을 시도하며, 앱 설정에서 끌 수 있습니다.

## 기본 사용

1. 메뉴바 아이콘을 열고 필요하면 **설정 → 녹음**에서 녹음 옵션을 바꿉니다. 마이크 함께 녹음과 잠자기 방지는 기본 켜짐, 화면 켜 두기와 자동 전사는 기본 꺼짐이며 선택은 다음 실행에도 유지됩니다.
2. **녹음 시작**을 누릅니다. 마이크를 함께 녹음할 때는 패널의 **내 마이크** 스위치로 내 목소리를 잠시 제외하거나 다시 포함할 수 있습니다. 회의 소리는 계속 녹음됩니다. 끝나면 **녹음 정지**를 누릅니다.
3. **녹음 목록 · 재생과 편집**에서 재생하거나 필요한 구간을 자릅니다. 높은 비트레이트의 녹음에 **용량 줄이기**가 표시됩니다. 누르면 같은 폴더에 공유용 `용량 줄인 버전.m4a`를 추가합니다.
4. **1. 음성 전사**에서 **전체·마이크·시스템** 중 전사할 트랙을 고르고 **전사 시작**을 누릅니다. 여러 녹음을 선택하면 공통으로 있는 트랙을 고를 수 있습니다. 다시 전사하면 해당 녹음의 전사 문서가 갱신됩니다. 기존 `회의록.txt`도 전사로 읽습니다.
5. **2. 회의록 작성**에서 발화를 듣고 화자 이름·역할을 입력합니다. 설치된 **Codex / Claude**와 모델을 선택하고 **회의록 작성**을 누릅니다.

왼쪽 검색창에서 녹음 이름·날짜, 전사, 회의록 내용을 검색합니다. 띄어쓰기 차이와 오타를 고려해 가까운 결과부터 표시하며, 각 결과에서 일치한 위치를 확인할 수 있습니다. 문서 아이콘을 누르면 해당 전사나 회의록이 열립니다.

### 여러 녹음 전사·회의록 작성하기

녹음 목록에서 **⌘ 클릭**으로 여러 항목을 고르거나 **⇧ 클릭**으로 연속된 항목을 선택하세요. **선택한 녹음 전사 시작** 또는 **선택한 녹음 회의록 작성**을 누르면 녹음별 작업을 큐에 넣습니다. 회의록에 필요한 전사가 없으면 먼저 전사합니다. 새 회의를 녹음하는 동안에도 저장된 녹음의 작업은 계속됩니다.

메뉴바의 **파일·폴더 골라서 전사하기…**에서 여러 파일이나 녹음 폴더를 선택하고 **큐에 추가**를 누릅니다. **작업 큐** 창에서 파일별 대기·처리 중·완료·실패 상태를 확인할 수 있습니다. **파일·폴더 추가…**로 작업을 더 추가할 수 있으며, 한 번에 하나씩 처리합니다. 같은 녹음의 같은 작업은 대기·처리 중에 한 번만 등록됩니다.

대기 항목은 **대기 취소**, 실패 항목은 **재시도**, 완료 항목에서는 결과 문서를 열 수 있습니다. 한 파일이 실패해도 다음 파일을 계속 처리합니다. 화자 구분 설정은 처음 큐에 추가했을 때의 값을 사용하며, 재시도에도 유지됩니다. 큐 기록은 앱을 종료할 때까지 유지되며, **처리 기록 비우기**는 완료·실패 목록만 지웁니다. 전사 중 앱의 **종료**를 누르면 남은 큐 처리를 마친 뒤 종료합니다.

외부 파일은 오디오를 앱 저장 폴더의 개별 녹음으로 가져옵니다. M4A는 복사하고 다른 음성·영상 형식은 오디오를 M4A로 저장합니다. 외부 녹음 폴더는 녹음 트랙과 관련 문서를 복사하며, 선택한 원본은 유지합니다. 가져온 항목은 **녹음 목록 · 재생과 편집**에 남고, 전사 후 화자 이름·역할을 입력해 AI 회의록을 작성할 수 있습니다. 큐의 **회의록 작성…** 버튼은 이 화면을 엽니다. 같은 원본을 다시 선택하면 기존 항목의 전사를 갱신하고, 원음이 수정된 경우 새 항목으로 가져옵니다. 전사와 회의록은 가져온 녹음 폴더 안에 저장됩니다.

### AI 회의록

설치된 공식 CLI의 로그인 상태를 조회해 기존 ChatGPT 또는 Claude 구독 계정을 사용합니다. 인증 파일을 직접 읽거나 복사하지 않습니다. API 키 로그인을 구독으로 간주하거나 다른 제공자로 자동 전환하지 않습니다. CLI가 없거나 로그인이 끊기면 연결 상태를 표시합니다. 로그인은 각 프로그램에서 `codex login` 또는 `claude auth login`으로 진행하세요.

AI는 전사를 요약해 개요·주요 논의·결정·후속 작업·확인 사항을 `회의록.md`로 만듭니다. 화자 이름과 역할을 반영하고, 불명확한 담당자·기한은 미정으로 남깁니다. 긴 전사는 나누어 정리합니다. 파일·셸·웹·MCP 도구 사용과 대화 저장은 비활성화합니다. 결과의 사실관계는 원음과 함께 확인하세요. 취소하거나 AI 연결이 실패하면 기존 회의록을 유지합니다.

모델은 드롭다운에서 선택합니다. Codex는 공식 `model/list` 목록을 조회하고, Claude는 Sonnet·Opus·Haiku를 제공합니다. **기본 모델 (자동)**은 CLI 기본값을 사용하며, **직접 입력**도 가능합니다. 설치 경로는 PATH, Homebrew, `~/.local/bin`, nvm, Codex 앱 번들에서 찾습니다. 다른 경로는 `defaults write local.cothe.MeetingRecorder minutes.codex.path -string "/absolute/path/to/codex"` 또는 `minutes.claude.path`로 지정할 수 있습니다.

회의 감지는 기본적으로 제안 창을 띄우며, 응답하지 않으면 녹음을 시작하지 않습니다. **설정 → 전화 자동 녹음**의 **전화 통화 감지 시 바로 녹음**은 기본 켜짐이며, 확인 창 없이 시작·정지합니다. 설정에서 끌 수 있고 선택은 다음 실행에도 유지됩니다. 통화 소리가 Mac에서 재생되어야 하며, Phone과 FaceTime이 함께 실행되면 자동 감지가 제한될 수 있습니다. 전화 앱의 제공 여부는 macOS 버전에 따라 다릅니다.

**설정 → 녹음**에서 **녹음 중 화면 꺼짐·잠자기 방지**(기본 켜짐)를 바꿀 수 있습니다. 녹음 중 변경은 즉시 반영되고 선택은 다음 실행에도 유지됩니다. 녹음이 끝나면 방지가 해제됩니다. 덮개를 닫거나 직접 잠자기를 선택하는 동작은 막지 않습니다.

## 전사 설치(선택)

[Homebrew](https://brew.sh/)가 설치되어 있는 환경에서 실행합니다. 모델 다운로드에는 인터넷 연결과 저장 공간이 필요합니다. 앱은 모델을 자동 다운로드하지 않습니다.

```sh
brew install whisper.cpp
mkdir -p "$HOME/models"
curl -fL --retry 3 \
  https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo.bin \
  -o "$HOME/models/ggml-large-v3-turbo.bin"
curl -fL --retry 3 \
  https://huggingface.co/ggml-org/whisper-vad/resolve/main/ggml-silero-v5.1.2.bin \
  -o "$HOME/models/ggml-silero-v5.1.2.bin"
```

Whisper 모델은 약 1.6GB입니다. VAD 모델은 선택 사항이며 무음 구간의 잘못된 전사를 줄이는 데 사용합니다. 다운로드 실패 시 명령을 다시 실행해 완전한 파일을 받으세요. 설치 후 앱을 다시 열고 **도움말 → 구성 요소 상태**를 확인합니다. 전사 언어는 현재 한국어(`ko`)로 고정되어 있습니다.

설치 방식은 [Homebrew 패키지 안내](https://formulae.brew.sh/formula/whisper.cpp), 모델은 [whisper.cpp 문서](https://github.com/ggml-org/whisper.cpp)를 참고하세요.

### 화자 구분 설치(선택, Apple Silicon)

전사 트랙의 기본값은 **전체**입니다. 자동 전사는 **설정 → 녹음 → 자동 전사 트랙**에서 선택합니다. 전사 화면에서 **기존 ECAPA**(기본) 또는 **Community-1**을 선택하고, 필요하면 **전체 화자 수 상한**을 지정하세요. 방식 변경은 다음 전사부터 적용되며, 현재 결과에 사용한 방식은 회의록 작성 화면에서 확인할 수 있습니다.

화자 옆 재생 버튼은 비교적 긴 대표 발화를 최대 8초, 해당 발화가 끝나는 시점까지만 재생합니다. 재생 행은 강조되고 화자명·진행 시간·정지 버튼을 표시합니다. 같은 버튼을 다시 누르거나 다른 구간을 탐색하면 샘플 재생이 종료됩니다.

Community-1 전용 Python 환경의 기본 위치는 `~/Library/Application Support/MeetingRecorder/community1-venv/bin/python`, 모델은 `~/models/speaker-diarization-community-1`입니다. 모델 폴더에는 `config.yaml`, `segmentation`, `embedding`, `plda`가 필요합니다. 다운로드 시 Hugging Face 이용 동의·인증이 필요하며, 앱은 설치된 모델만 오프라인으로 읽습니다. 사용 통계 전송도 끕니다. `transcription.communityPythonPath`, `transcription.communityModelFolder` 설정으로 위치를 바꿀 수 있습니다.

Community-1의 자동 모드는 아래 ECAPA의 10명 상한을 사용하지 않습니다. UI에서 인원 상한을 선택하면 Community-1의 `max_speakers` 옵션에 전달합니다. 화자 구분 실행이 실패하면 경고를 표시하고 번호 없는 기본 화자로 전사를 보존합니다.

아래는 기존 ECAPA 설치 방법입니다.

```sh
brew install python@3.12
MR_VENV="$HOME/Library/Application Support/MeetingRecorder/venv"
"$(brew --prefix python@3.12)/bin/python3.12" -m venv "$MR_VENV"
"$MR_VENV/bin/python" -m pip install -r diarize/requirements.txt
mkdir -p "$HOME/models/speaker-ecapa-voxceleb"
curl -fL --retry 3 \
  https://huggingface.co/speechbrain/spkrec-ecapa-voxceleb/resolve/main/embedding_model.ckpt \
  -o "$HOME/models/speaker-ecapa-voxceleb/embedding_model.ckpt"
```

위 명령은 소스 저장소 루트에서 실행합니다. 가상환경은 저장소 밖에 만들어지므로 소스 폴더를 옮겨도 유지됩니다. 의존성 목록은 주요 패키지 버전을 지정하지만 전체 하위 의존성을 고정한 잠금 파일은 아닙니다. 모델의 용도와 조건은 [SpeechBrain 모델 카드](https://huggingface.co/speechbrain/spkrec-ecapa-voxceleb)를 확인하세요.

화자 번호는 먼저 말한 순서대로 붙이며 실제 신원을 식별하지 않습니다. 충분한 길이의 발화로 화자를 먼저 찾고, 짧은 발화는 목소리가 일치할 때만 배정합니다. 불확실한 구간은 `화자(미확인)`으로 표시합니다. ECAPA 자동 구분은 전체 녹음에서 최대 10명까지 찾습니다. 상한만큼 사람을 강제로 만들지는 않습니다. 기존 결과는 **다시 전사**해야 반영됩니다.

겹치는 말, 짧은 발화, 비슷한 목소리에서는 잘못 나누거나 미확인으로 남을 수 있습니다. 미확인 구간은 여러 사람일 수 있어 이름·역할 입력 목록에서 제외합니다. 구성 요소가 없거나 화자 구분이 실패하면 번호 없는 기본 화자로 전사를 계속하며, 실행 실패는 경고로 표시합니다.

### 경로를 직접 지정하려면

기본 탐색 위치는 Apple Silicon의 `/opt/homebrew/bin/whisper-cli`, Intel의 `/usr/local/bin/whisper-cli`, `~/models`, 위의 앱 전용 가상환경입니다. 기존 `~/projects/meeting-recorder/.venv`도 마지막 대체 경로로 지원합니다.

다른 위치를 사용하려면 앱을 종료한 뒤 필요한 항목만 지정합니다. 값에는 실제 절대 경로를 넣습니다.

```sh
defaults write local.cothe.MeetingRecorder transcription.whisperPath -string "/absolute/path/to/whisper-cli"
defaults write local.cothe.MeetingRecorder transcription.modelsFolder -string "/absolute/path/to/models"
defaults write local.cothe.MeetingRecorder transcription.pythonPath -string "/absolute/path/to/venv/bin/python"
```

모델 폴더 안의 파일명·하위 폴더 구조는 위 예시와 같아야 합니다. 지정값을 해제하려면 해당 키에 `defaults delete local.cothe.MeetingRecorder transcription.pythonPath`와 같은 명령을 사용하고 앱을 다시 실행합니다.

## 저장 파일과 개인정보

기본 저장 위치는 `~/Documents/회의녹음`이며 설정에서 바꿀 수 있습니다. 기존 녹음은 자동 이동하지 않습니다.

| 파일 | 내용 |
| --- | --- |
| `전체.m4a` | 시스템·마이크를 합친 오디오. 이름 변경 가능 |
| `시스템.m4a`, `마이크.m4a` | 분리된 원본 트랙. 마이크를 끄면 마이크 파일 없음 |
| `전사.txt`, `.transcript.json` | 시간·화자가 있는 전사와 구조화 원본 (`회의록.txt`는 이전 버전 전사) |
| `.speakers.json` | 사용자가 입력한 화자 이름·역할 |
| `회의록.md`, `.minutes.json` | AI가 정리한 회의록과 생성 정보 |
| `.tracks.json`, `.recording.json` | 트랙 시간차와 편집·표시 정보 |
| `백업/` | 편집 전 원본 ZIP과 백업 정보 |

편집 전 원본을 ZIP으로 보관하며, 앱이 만든 백업은 **30일 후 자동 삭제**합니다. 별도 장기 보관이 필요하면 다른 위치에 복사하세요. 녹음·전사·화자 구분은 로컬에서 처리합니다. **회의록 작성 버튼을 누르면 전사와 화자 정보가 선택한 Codex·Claude 서비스로 전달됩니다.** 음성 파일은 AI 요약에 보내지 않습니다. 다만 저장 위치를 iCloud·Dropbox 등 동기화 폴더로 선택하면 해당 서비스가 동기화할 수 있습니다. 파일은 앱이 별도로 암호화하지 않습니다.

실제 녹음, 회의록, 개인 이름·경로가 담긴 로그는 이슈나 PR에 첨부하지 마세요. 자세한 제보 방법은 [SECURITY.md](SECURITY.md)에 있습니다.

## 개발·기여

[CONTRIBUTING.md](CONTRIBUTING.md)에 테스트와 기여 방법을 정리했습니다. 자동 검사는 합성 오디오와 임시 폴더를 사용합니다. 실제 장치의 권한·Bluetooth·통화 녹음은 별도 수동 검증이 필요합니다.

## 라이선스

이 저장소의 코드는 [MIT License](LICENSE)로 공개합니다. 선택적으로 설치하는 도구·라이브러리·모델의 조건은 [THIRD_PARTY.md](THIRD_PARTY.md)를 참고하세요.

전사에 잘못된 UTF-8 문자가 있으면 해당 문자만 `�`로 표시하고 계속 읽습니다. 원본 JSON·로그는 로컬 진단 폴더에 보존합니다. JSON 구조 오류는 정상 결과로 취급하지 않습니다.
