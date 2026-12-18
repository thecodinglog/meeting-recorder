# 회의 녹음기 · Meeting Recorder

<img src="Resources/AppIcon.png" width="96" alt="회의 녹음기 아이콘" align="right" />

macOS 메뉴바에서 회의를 녹음하고, 이 Mac 안에서 한국어로 전사한 뒤, Codex·Claude로 회의록을 정리하는 앱입니다.

![녹음 → 전사 → 회의록 흐름](docs/images/workflow.svg)

## 주요 기능

- **녹음**: 시스템 오디오와 마이크를 따로 저장하고 하나의 M4A로 합칩니다. Teams·Zoom·NAVER WORKS 회의나 전화 통화를 감지하면 녹음을 시작합니다.
- **화면 캡처**: ⌃⌥⌘C로 회의 창을 캡처합니다. 슬라이드가 바뀔 때마다 자동으로 캡처할 수도 있습니다.
- **전사**: Whisper(whisper.cpp)나 Cohere Transcribe 2(CrispASR) 중 고른 모델로 한국어를 전사하고, 원하면 화자를 구분합니다. 전사문은 직접 고치거나 교정 사전으로 한꺼번에 바꿀 수 있습니다.
- **회의록**: 이미 쓰고 있는 ChatGPT·Claude 구독으로 회의록을 작성합니다. 보내기 전에 개인정보를 가리고, 이전 버전과 비교할 수 있으며, PDF·Word·Markdown으로 내보냅니다.
- **재생·편집**: 문장을 누르면 그 시점부터 들을 수 있습니다. 배속 재생과 파형 편집을 지원하고, 편집 전 원본은 ZIP으로 백업합니다.
- **일괄 처리**: 여러 녹음이나 외부 음성·영상 파일을 큐에 넣어 차례로 처리합니다. 앱을 다시 열면 남은 작업을 이어서 합니다.
- **안전장치**: 무음, 저장 공간 부족, 장치 변경을 알려 줍니다. 외장 디스크가 분리되거나 녹음이 중단돼도 복구할 수 있습니다.

> [!IMPORTANT]
> 녹음 전에 참석자에게 알리고 동의를 받으세요.

## 요구 사항

| 용도 | 필요한 것 |
| --- | --- |
| 빌드·녹음 | macOS 15 이상, Xcode 16 이상 |
| 전사 (선택) | `whisper-cli`와 Whisper 모델, 또는 `crispasr`와 Cohere 모델 |
| 화자 구분 (선택) | Python 3.12, ECAPA 모델 |
| 회의록 (선택) | `codex` 또는 `claude` CLI 로그인 |

Apple Silicon에서 검증했습니다. 전사 도구가 없어도 녹음과 편집은 됩니다.

## 설치

```sh
git clone https://github.com/thecodinglog/meeting-recorder.git
cd meeting-recorder
./build.sh
open build/MeetingRecorder.app
```

- 처음 녹음할 때 **마이크**와 **시스템 오디오 녹음** 권한을 허용합니다. 창 캡처에는 **화면 녹화** 권한도 필요합니다.
- `build.sh`는 Apple Development 인증서가 있으면 그것으로 서명하고, 없으면 임시 서명합니다. 임시 서명 빌드는 다시 빌드할 때마다 권한을 새로 허용해야 할 수 있습니다. 인증서는 `CODE_SIGN_IDENTITY`로 직접 지정할 수 있습니다.
- 공증을 거친 배포본은 아닙니다.

### 전사 (선택)

```sh
brew install whisper.cpp
mkdir -p ~/models
curl -fL -o ~/models/ggml-large-v3-turbo.bin \
  https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo.bin
curl -fL -o ~/models/ggml-silero-v5.1.2.bin \
  https://huggingface.co/ggml-org/whisper-vad/resolve/main/ggml-silero-v5.1.2.bin
```

Whisper 모델은 약 1.6GB이고, 두 번째 VAD 모델은 무음 구간을 건너뛰는 데 씁니다. 설치한 뒤 앱의 **도움말 → 구성 요소 상태**에서 확인하세요.

#### Cohere Transcribe 2 (선택)

Whisper 대신 고를 수 있는 전사 모델입니다. 영어 용어와 고유명사를 더 잘 알아듣고 더 빠릅니다. 실행 도구는 [CrispASR](https://github.com/CrispStrobe/CrispASR) 릴리스를 씁니다.

```sh
MR_ASR="$HOME/Library/Application Support/MeetingRecorder"
mkdir -p "$MR_ASR"
curl -fL -o /tmp/crispasr.tar.gz \
  https://github.com/CrispStrobe/CrispASR/releases/latest/download/crispasr-macos-arm64.tar.gz
tar -xzf /tmp/crispasr.tar.gz -C "$MR_ASR" && mv "$MR_ASR/crispasr-macos-arm64" "$MR_ASR/crispasr"
curl -fL -o ~/models/cohere-transcribe-2-q8_0.gguf \
  https://huggingface.co/cstr/cohere-transcribe-2.0-GGUF/resolve/main/cohere-transcribe-2-q8_0.gguf
```

모델은 약 2.3GB입니다. 설치한 뒤 녹음의 **음성 전사** 설정이나 앱 설정의 **전사 모델**에서 고릅니다. 고른 모델은 앱 전체에 적용됩니다.

### 화자 구분 (선택)

저장소 루트에서 실행합니다.

```sh
brew install python@3.12
MR_VENV="$HOME/Library/Application Support/MeetingRecorder/venv"
"$(brew --prefix python@3.12)/bin/python3.12" -m venv "$MR_VENV"
"$MR_VENV/bin/python" -m pip install -r diarize/requirements.txt
mkdir -p ~/models/speaker-ecapa-voxceleb
curl -fL -o ~/models/speaker-ecapa-voxceleb/embedding_model.ckpt \
  https://huggingface.co/speechbrain/spkrec-ecapa-voxceleb/resolve/main/embedding_model.ckpt
```

pyannote Community-1 모델도 쓸 수 있습니다. Python 환경은 `~/Library/Application Support/MeetingRecorder/community1-venv`에, 모델은 `~/models/speaker-diarization-community-1`에 둡니다. 모델은 Hugging Face에서 이용 동의를 한 뒤 받아야 합니다.

도구를 다른 위치에 설치했다면 앱을 종료한 뒤 경로를 지정합니다.

```sh
defaults write local.cothe.MeetingRecorder transcription.whisperPath -string "/절대/경로/whisper-cli"
defaults write local.cothe.MeetingRecorder transcription.crispasrPath -string "/절대/경로/crispasr"
defaults write local.cothe.MeetingRecorder transcription.modelsFolder -string "/절대/경로/models"
defaults write local.cothe.MeetingRecorder transcription.pythonPath -string "/절대/경로/venv/bin/python"
```

### 회의록 (선택)

`codex login` 또는 `claude auth login`으로 한 번 로그인해 두면, 앱이 그 계정을 그대로 사용합니다.

## 사용법

1. 메뉴바 아이콘을 열고 **녹음 시작**을 누릅니다. 회의 앱이 마이크를 쓰기 시작하면 앱이 먼저 녹음을 제안합니다.
2. 회의가 끝나면 **녹음 정지**를 누르고, **1. 음성 전사**에서 **전사 시작**을 누릅니다.
3. **2. 회의록 작성**에서 화자 이름을 입력하고 Codex 또는 Claude를 고릅니다. **전송 내용 미리보기**로 보낼 내용을 확인한 뒤 요청합니다.

자세한 사용법과 문제 해결은 앱의 **도움말**에 있습니다.

## 데이터와 개인정보

녹음은 기본적으로 `~/Documents/회의녹음`에 저장되고, 위치는 설정에서 바꿀 수 있습니다. 녹음마다 폴더가 하나씩 생깁니다.

```
회의녹음/
└── 2026-12-18_10-30-00/
    ├── 전체.m4a            시스템 + 마이크 합본
    ├── 시스템.m4a, 마이크.m4a
    ├── 전사.txt
    ├── 회의록.md
    ├── 캡처 …png
    └── 백업/               편집 전 원본 ZIP (30일 후 자동 삭제)
```

- 녹음, 전사, 화자 구분은 모두 이 Mac 안에서 처리합니다.
- 회의록을 요청할 때만 미리보기에서 확인한 전사와 캡처가 선택한 AI 서비스로 전송됩니다. 음성 파일은 보내지 않습니다.
- 캡처 이미지 속 개인정보는 자동으로 가려지지 않습니다. 보낼 캡처는 미리보기에서 직접 고르세요.
- 앱은 파일을 따로 암호화하지 않습니다.

보안 문제 제보는 [SECURITY.md](SECURITY.md)를 참고하세요.

## 개발

```sh
swift test
```

기여 방법은 [CONTRIBUTING.md](CONTRIBUTING.md)에 정리했습니다.

## 라이선스

[MIT](LICENSE). 선택해서 설치하는 도구와 모델의 라이선스는 [THIRD_PARTY.md](THIRD_PARTY.md)에 있습니다.
