"""Community-1 로컬 화자 분리. diarize.py와 같은 입출력을 사용한다.

python community1.py <16kHz mono PCM16 WAV> <segments.json> <local model folder>
                     [--max-speakers N]
모델은 미리 내려받아야 하며 앱 실행 중에는 네트워크에 접근하지 않는다.
"""
import argparse
from contextlib import redirect_stdout
import json
import os
from pathlib import Path
import sys
import wave


def label_turns(segments, turns):
    """전사 구간에 가장 많이 겹친 화자를 연결한다. 교대가 불명확하면 0."""
    raw = [None] * len(segments)
    turns = sorted(turns, key=lambda turn: turn['start'])
    indices = sorted(range(len(segments)), key=lambda k: segments[k]['start'])
    first = 0
    for i in indices:
        segment = segments[i]
        coverage = {}
        while first < len(turns) and turns[first]['end'] <= segment['start']:
            first += 1
        for j in range(first, len(turns)):
            turn = turns[j]
            if turn['start'] >= segment['end']:
                break
            duration = max(0, min(segment['end'], turn['end']) - max(segment['start'], turn['start']))
            if duration:
                speaker = turn['speaker']
                coverage[speaker] = coverage.get(speaker, 0) + duration
        best = max(coverage, key=coverage.get) if coverage else None
        if best is not None and coverage[best] >= 0.6 * sum(coverage.values()):
            raw[i] = best
    order = {}
    for i in indices:
        if raw[i] is not None and raw[i] not in order:
            order[raw[i]] = len(order) + 1
    labels = [order.get(speaker, 0) for speaker in raw]
    warnings = []
    if 0 in labels:
        warnings.append(f'{labels.count(0)}개 발화는 화자 교대 또는 음성 부족으로 미확인입니다. 원음을 확인해 주세요.')
    return {'labels': labels, 'speakers': len(order), 'warnings': warnings}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('wav')
    parser.add_argument('segments')
    parser.add_argument('model_folder')
    parser.add_argument('--max-speakers', type=int)
    args = parser.parse_args()
    if args.max_speakers is not None and args.max_speakers < 1:
        parser.error('--max-speakers는 1 이상이어야 합니다.')
    with open(args.segments, encoding='utf-8') as f:
        segments = json.load(f)
    if not segments:
        print(json.dumps(label_turns([], [])))
        return
    model_folder = Path(args.model_folder).resolve()
    if not (model_folder / 'config.yaml').is_file():
        parser.error('Community-1 로컬 모델이 설치되어 있지 않습니다.')

    os.environ['HF_HUB_OFFLINE'] = '1'
    os.environ['HF_HUB_DISABLE_TELEMETRY'] = '1'
    os.environ['PYANNOTE_METRICS_ENABLED'] = '0'
    os.environ.setdefault('PYTORCH_ENABLE_MPS_FALLBACK', '1')
    os.environ.setdefault('MPLCONFIGDIR', str(Path.home() / 'Library/Caches/MeetingRecorder/matplotlib'))
    with redirect_stdout(sys.stderr):
        import numpy as np
        import torch
        from pyannote.audio import Pipeline

        torch.set_num_threads(1)
        torch.set_num_interop_threads(1)
        with wave.open(args.wav, 'rb') as stream:
            if (stream.getframerate(), stream.getnchannels(), stream.getsampwidth()) != (16000, 1, 2):
                raise ValueError('16kHz 모노 PCM16 WAV가 필요합니다.')
            # 파이프라인에 필요한 단일 배열에 작은 블록으로 채운다.
            samples = np.empty(stream.getnframes(), dtype=np.float32)
            for start in range(0, len(samples), 160_000):
                block = samples[start:start + 160_000]
                data = stream.readframes(len(block))
                if len(data) != 2 * len(block):
                    raise ValueError('오디오 파일이 중간에 끊어졌습니다.')
                np.multiply(np.frombuffer(data, dtype='<i2'), 1 / 32768, out=block)
        pipeline = Pipeline.from_pretrained(str(model_folder))
        device = torch.device('mps' if torch.backends.mps.is_available() else 'cpu')
        pipeline.to(device)
        options = {'max_speakers': args.max_speakers} if args.max_speakers is not None else {}
        result = pipeline({'waveform': torch.from_numpy(samples).unsqueeze(0), 'sample_rate': 16000}, **options)
        turns = [{'start': turn.start, 'end': turn.end, 'speaker': speaker}
                 for turn, _, speaker in result.exclusive_speaker_diarization.itertracks(yield_label=True)]
    print(json.dumps(label_turns(segments, turns), ensure_ascii=False))


if __name__ == '__main__':
    main()
