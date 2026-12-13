import io
import unittest
import wave
from unittest.mock import patch

import numpy as np

from diarize import cluster_embeddings, diarize, speech_audio, SAMPLE_RATE, WavClips


class DiarizationTests(unittest.TestCase):
    def test_short_fragments_do_not_create_new_speakers(self):
        # 네 사람이 반복해서 말하고, 짧은 독립 잡음 55개가 섞인 회의.
        vectors = np.eye(59)[[0, 1, 2, 3] * 3 + list(range(4, 59))]
        labels, _ = cluster_embeddings(vectors, [3] * 12 + [0.8] * 55)
        self.assertEqual(len(set(labels[:12])), 4)
        np.testing.assert_array_equal(labels[12:], 0)

    def test_long_isolated_outliers_are_not_new_people(self):
        vectors = np.eye(57)[[0, 1] * 3 + list(range(2, 57))]
        labels, _ = cluster_embeddings(vectors, [3] * len(vectors))
        self.assertEqual(len(set(labels[:6])), 2)
        np.testing.assert_array_equal(labels[6:], 0)

    def test_short_response_matches_voice_not_adjacent_person(self):
        vectors = [[1, 0], [1, 0], [0, 1], [0, 1], [1, 0]]
        labels, _ = cluster_embeddings(vectors, [3, 3, 3, 3, 0.7])
        self.assertEqual(labels[0], labels[-1])
        self.assertNotEqual(labels[3], labels[-1])

    def test_ambiguous_and_invalid_vectors_remain_unknown(self):
        vectors = [[1, 0], [1, 0], [0, 1], [0, 1], [1, 1], [0, 0], [np.nan, 1]]
        labels, _ = cluster_embeddings(vectors, [3] * 7)
        np.testing.assert_array_equal(labels[4:], 0)

    def test_cap_does_not_force_outliers_into_known_people(self):
        vectors = [[1, 0], [1, 0], [0, 1], [0, 1]]
        labels, messages = cluster_embeddings(vectors, [4, 4, 3, 3], max_speakers=1)
        np.testing.assert_array_equal(labels, [1, 1, 0, 0])
        self.assertTrue(messages)

    def test_upper_bound_does_not_invent_extra_people(self):
        labels, _ = cluster_embeddings([[1, 0], [1, 0]], [3, 3], max_speakers=5)
        np.testing.assert_array_equal(labels, [1, 1])

    def test_empty_and_insufficient_audio(self):
        labels, _ = cluster_embeddings([], [])
        self.assertEqual(len(labels), 0)
        labels, messages = cluster_embeddings([[1, 0]], [0.8])
        np.testing.assert_array_equal(labels, [0])
        self.assertTrue(messages)

    def test_silence_and_bounds(self):
        silence = np.zeros(SAMPLE_RATE * 3, dtype=np.float32)
        self.assertEqual(len(speech_audio(silence, {'start': 0, 'end': 10})), 0)
        tone = np.sin(np.arange(SAMPLE_RATE) * 0.1).astype(np.float32) * 0.1
        self.assertEqual(len(speech_audio(tone, {'start': -3, 'end': 10})), SAMPLE_RATE)
        self.assertEqual(len(speech_audio(tone, {'start': 10, 'end': 12})), 0)
        self.assertEqual(len(speech_audio(tone, {'start': 1, 'end': 0})), 0)

    def test_output_keeps_input_order_but_numbers_by_first_appearance(self):
        segments = [{'start': 20, 'end': 30}, {'start': 0, 'end': 6},
                    {'start': 10, 'end': 10.2}]
        audio = np.ones(SAMPLE_RATE * 30, dtype=np.float32) * 0.1
        with patch('diarize.embed', side_effect=[np.eye(192)[0], np.eye(192)[1]]):
            result = diarize(audio, segments, None, None)
        self.assertEqual(result['labels'], [2, 1, 0])
        self.assertEqual(result['speakers'], 2)
        self.assertTrue(result['warnings'])

    def test_wav_reader_bounds_each_clip_and_supports_seeking(self):
        data = io.BytesIO()
        with wave.open(data, 'wb') as out:
            out.setparams((1, 2, SAMPLE_RATE, 0, 'NONE', ''))
            out.writeframes(np.full(SAMPLE_RATE * 20, 8192, dtype='<i2').tobytes())
        data.seek(0)
        with wave.open(data, 'rb') as stream:
            audio = WavClips(stream)
            clip = speech_audio(audio, dict(start=3, end=20))
            self.assertEqual(len(clip), SAMPLE_RATE * 15)
            self.assertEqual(stream.tell(), SAMPLE_RATE * 18)
            np.testing.assert_allclose(clip, 0.25)
            self.assertEqual(len(speech_audio(audio, dict(start=0, end=1))), SAMPLE_RATE)

    def test_bounded_clustering_assigns_other_segments(self):
        with patch('diarize.MAX_ANCHORS', 4):
            labels, messages = cluster_embeddings([[1, 0]] * 10, [3] * 10)
        np.testing.assert_array_equal(labels, np.ones(10))
        self.assertTrue(messages)

    def test_empty_recording_does_not_invent_a_speaker(self):
        result = diarize(np.empty(0), [], None, None)
        self.assertEqual(result, {'labels': [], 'speakers': 0, 'warnings': []})


if __name__ == '__main__':
    unittest.main()
