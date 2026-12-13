"""로컬 음성 조각을 목소리별로 묶는다. label 0은 화자 미확인.

사용: python diarize.py <16kHz 모노 wav> <조각 json> <ECAPA ckpt>
                      [--max-speakers N]
입력: [{"start": 초, "end": 초}, ...]
출력: {"labels": [1, 0, 2, ...], "speakers": 2, "warnings": [...]}
상한은 인원을 강제로 채우지 않는다. 번호는 먼저 말한 순서다.
"""

import argparse
import json
import warnings
import wave

import numpy as np
from scipy.cluster.hierarchy import fcluster, linkage

SAMPLE_RATE = 16_000
MIN_SECONDS = 0.6
ANCHOR_SECONDS = 2.0
MIN_CLUSTER_SECONDS = 6.0
MAX_SECONDS = 15.0
THRESHOLD = 0.6
ASSIGN_SIMILARITY = 1 - THRESHOLD
ASSIGN_MARGIN = 0.05
DEFAULT_MAX_SPEAKERS = 10
MAX_ANCHORS = 2048


class WavClips:
    """현재 발화에 필요한 최대 15초만 읽는다."""
    def __init__(self, stream):
        if (stream.getframerate(), stream.getnchannels(), stream.getsampwidth()) != (SAMPLE_RATE, 1, 2):
            raise ValueError("16kHz 모노 PCM16 WAV가 필요합니다.")
        self.stream = stream

    def __len__(self):
        return self.stream.getnframes()

    def __getitem__(self, span):
        self.stream.setpos(span.start)
        data = self.stream.readframes(span.stop - span.start)
        return np.frombuffer(data, dtype="<i2").astype(np.float32) / 32768


def load_model(ckpt):
    import torch
    from speechbrain.lobes.models.ECAPA_TDNN import ECAPA_TDNN

    # speechbrain/spkrec-ecapa-voxceleb의 hyperparams.yaml과 같은 구성.
    model = ECAPA_TDNN(
        input_size=80,
        channels=[1024, 1024, 1024, 1024, 3072],
        kernel_sizes=[5, 3, 3, 3, 1],
        dilations=[1, 2, 3, 4, 1],
        attention_channels=128,
        lin_neurons=192,
    )
    model.load_state_dict(torch.load(ckpt, map_location="cpu", weights_only=True))
    return model.eval()


def embed(model, fbank, audio):
    import torch

    with torch.inference_mode():
        feats = fbank(torch.from_numpy(audio).unsqueeze(0))
        feats = feats - feats.mean(dim=1, keepdim=True)
        vector = model(feats).squeeze().numpy()
    return vector / (np.linalg.norm(vector) + 1e-9)


def speech_audio(audio, segment):
    """범위를 제한하고 무음 프레임을 제외한다. 에너지 검사는 겹침 검출이 아니다."""
    start = max(0, min(len(audio), int(segment["start"] * SAMPLE_RATE)))
    end = max(start, min(len(audio), int(segment["end"] * SAMPLE_RATE),
                         start + int(MAX_SECONDS * SAMPLE_RATE)))
    clip = audio[start:end]
    frame_size = SAMPLE_RATE // 50
    frames = clip[:len(clip) // frame_size * frame_size].reshape(-1, frame_size)
    if not len(frames):
        return np.empty(0, dtype=np.float32)
    rms = np.sqrt(np.mean(frames ** 2, axis=1))
    # 아주 낮은 신호도 허용하되 완전한 무음과 상대적으로 작은 배경음은 제외한다.
    active = rms > max(1e-5, float(np.percentile(rms, 90)) * 0.1)
    return frames[active].reshape(-1)


def cluster_embeddings(vectors, durations, max_speakers=DEFAULT_MAX_SPEAKERS):
    """긴 발화로 화자를 찾고 짧은 발화/고립된 군집은 검증된 중심에만 배정한다.

    각 행은 입력 조각 하나에 대응한다. 사용할 수 없는 특징은 영벡터로 둔다.
    시간상 가깝다는 이유만으로 짧은 대답을 앞사람에게 붙이지 않는다.
    """
    if max_speakers < 1:
        raise ValueError("최대 화자 수는 1 이상이어야 합니다.")
    vectors = np.asarray(vectors, dtype=float)
    durations = np.asarray(durations, dtype=float)
    labels = np.zeros(len(durations), dtype=int)
    if not len(durations):
        return labels, []
    norms = np.linalg.norm(vectors, axis=1)
    valid = np.isfinite(vectors).all(axis=1) & (norms > 1e-6) & (durations >= MIN_SECONDS)
    normalized = np.zeros_like(vectors)
    normalized[valid] = vectors[valid] / norms[valid, None]
    anchors = np.flatnonzero(valid & (durations >= ANCHOR_SECONDS))
    if not len(anchors):
        return labels, ["충분한 길이의 발화가 없어 화자를 확인하지 못했습니다."]
    messages = []
    # 계층 군집화의 거리 행렬은 발화 수의 제곱에 비례한다. 나머지 발화도 아래에서 모두 배정한다.
    if len(anchors) > MAX_ANCHORS:
        anchors = anchors[np.linspace(0, len(anchors) - 1, MAX_ANCHORS, dtype=int)]
        messages.append(f"긴 녹음에서 발화 {MAX_ANCHORS}개를 고르게 뽑아 화자 후보를 찾았습니다.")
    clusters = (fcluster(linkage(normalized[anchors], method="average", metric="cosine"),
                         THRESHOLD, "distance") if len(anchors) > 1 else np.ones(1, dtype=int))
    groups = [anchors[clusters == c] for c in np.unique(clusters)]
    # 한두 마디의 흔들린 특징이 별도 인물로 늘어나는 것을 막는다.
    groups = [g for g in groups if durations[g].sum() >= MIN_CLUSTER_SECONDS]
    groups.sort(key=lambda g: (-float(durations[g].sum()), int(g[0])))
    if len(groups) > max_speakers:
        messages.append(f"화자 후보가 상한 {max_speakers}명을 넘었습니다. 불확실한 발화는 미확인으로 남겼습니다.")
    groups = groups[:max_speakers]
    if not groups:
        return labels, ["반복되거나 충분히 긴 발화를 찾지 못해 화자를 확인하지 못했습니다."]
    # 군집의 대표 발화를 쓴다. 겹치는 말 하나가 평균을 끌어당겨 별도 화자를
    # 흡수하지 않도록, 다른 발화들과 가장 일관된 실제 특징을 선택한다.
    centers = np.stack([normalized[g[np.argmax(
        normalized[g] @ (normalized[g].T @ durations[g]))]] for g in groups])
    scores = normalized @ centers.T
    for i in np.flatnonzero(valid):
        ranked = np.argsort(scores[i])
        best = ranked[-1]
        margin = scores[i, best] - scores[i, ranked[-2]] if len(ranked) > 1 else 1
        if scores[i, best] >= ASSIGN_SIMILARITY and margin >= ASSIGN_MARGIN:
            labels[i] = best + 1
    return labels, messages


def diarize(audio, segments, model, fbank, max_speakers=DEFAULT_MAX_SPEAKERS):
    vectors = np.zeros((len(segments), 192), dtype=np.float32)
    durations = np.zeros(len(segments))
    for i, segment in enumerate(segments):
        clip = speech_audio(audio, segment)
        durations[i] = len(clip) / SAMPLE_RATE
        if durations[i] >= MIN_SECONDS:
            vectors[i] = embed(model, fbank, clip)
    labels, messages = cluster_embeddings(vectors, durations, max_speakers)
    order = {}
    for i in sorted(range(len(segments)), key=lambda k: segments[k]["start"]):
        if labels[i] and labels[i] not in order:
            order[labels[i]] = len(order) + 1
    result = [order.get(label, 0) for label in labels]
    unknown = result.count(0)
    if unknown:
        messages.append(f"{unknown}개 발화의 화자를 확인하지 못했습니다. 짧은 말·겹치는 말은 원음을 확인해 주세요.")
    return {"labels": result, "speakers": len(order), "warnings": messages}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("wav")
    parser.add_argument("segments")
    parser.add_argument("checkpoint")
    parser.add_argument("--max-speakers", type=int, default=DEFAULT_MAX_SPEAKERS)
    args = parser.parse_args()
    if args.max_speakers < 1:
        parser.error("--max-speakers는 1 이상이어야 합니다.")
    warnings.filterwarnings("ignore")
    import torch
    from speechbrain.lobes.features import Fbank

    torch.set_num_threads(1)
    torch.set_num_interop_threads(1)
    with open(args.segments, encoding="utf-8") as f:
        segments = json.load(f)
    with wave.open(args.wav, "rb") as stream:
        result = diarize(WavClips(stream), segments, load_model(args.checkpoint), Fbank(n_mels=80), args.max_speakers)
    print(json.dumps(result, ensure_ascii=False))


if __name__ == "__main__":
    main()
