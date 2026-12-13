import unittest
from community1 import label_turns


class CommunityAlignmentTests(unittest.TestCase):
    def test_turn_change_inside_sentence_remains_unknown(self):
        result = label_turns([{'start': 0, 'end': 4}],
                             [{'start': 0, 'end': 2, 'speaker': 'a'},
                              {'start': 2, 'end': 4, 'speaker': 'b'}])
        self.assertEqual(result['labels'], [0])
        self.assertTrue(result['warnings'])

    def test_untranscribed_speaker_does_not_break_app_label_validation(self):
        turns = [{'start': 0, 'end': 3, 'speaker': 'untranscribed'},
                 {'start': 10, 'end': 14, 'speaker': 'b'},
                 {'start': 20, 'end': 25, 'speaker': 'a'}]
        result = label_turns([{'start': 20, 'end': 25}, {'start': 10, 'end': 14},
                              {'start': 30, 'end': 35}], turns)
        self.assertEqual(result['labels'], [2, 1, 0])
        self.assertEqual(result['speakers'], 2)

    def test_dominant_voice_and_empty_input(self):
        result = label_turns([{'start': 0, 'end': 4}],
                            [{'start': 0, 'end': 3, 'speaker': 'a'},
                             {'start': 3, 'end': 4, 'speaker': 'b'}])
        self.assertEqual(result['labels'], [1])
        self.assertEqual(label_turns([], []), {'labels': [], 'speakers': 0, 'warnings': []})

    def test_unsorted_overlapping_segments_and_skipped_turns(self):
        segments = [dict(start=20, end=24), dict(start=0, end=4), dict(start=1, end=3)]
        turns = [dict(start=20, end=25, speaker='b'), dict(start=0, end=5, speaker='a'),
                 dict(start=5, end=19, speaker='c')]
        self.assertEqual(label_turns(segments, turns)['labels'], [2, 1, 1])
