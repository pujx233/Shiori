"""Run with the local OCR virtual environment's Python."""
import base64
from pathlib import Path
import unittest
import tempfile
import sys
import threading
import time
import json
import os
import subprocess
from concurrent.futures import Future
from types import SimpleNamespace
from unittest.mock import patch
from concurrent.futures import ThreadPoolExecutor

import cv2
import numpy as np

sys.path.insert(0, str(Path(sys.prefix).parent/'ctd-0.2.5'))
source = Path(__file__).resolve().parents[1] / 'Resources/ocr_worker.py'
worker = {'__name__': 'worker_test'}
exec(compile(source.read_text(), str(source), 'exec'), worker)
replacement_patch = worker['replacement_patch']


def decode(value):
    return cv2.imdecode(np.frombuffer(base64.b64decode(value), np.uint8), cv2.IMREAD_UNCHANGED)


class DecoderTests(unittest.TestCase):
    def test_opening_is_short_ordered_and_excludes_unverified_lettering(self):
        blocks = [dict(id=str(i), text='みんな'+str(i),
                       bounds=dict(x=i*50, y=20, width=40, height=40),
                       textStyle='outlinedDark' if i==1 else None) for i in range(8)]
        opening = worker['opening_blocks']
        self.assertEqual(opening(blocks[:3]), [])
        self.assertEqual([b['id'] for b in opening(blocks[:4])], ['0', '2', '3'])
        self.assertEqual([b['id'] for b in opening(blocks)], ['0', '2', '3', '4'])
        self.assertEqual(len(blocks), 8)

    def test_footer_captions_inside_the_printed_page_even_on_wide_spreads(self):
        image = np.full((600, 1200, 3), 45, np.uint8)
        image[:558, 80:1120] = 255
        mask = np.zeros(image.shape[:2], np.uint8)
        blocks = []
        for x in (92, 570):
            for offset in (0, 18, 36):
                mask[566:579, x+offset:x+offset+12] = 255
            blocks.append(SimpleNamespace(xyxy=[x, 566, x+48, 579], font_size=14, language='ja'))
        image[mask > 0] = 255
        self.assertEqual(worker['reader_footer'](image[:, :, 0]), 600)
        # A real button outside the page does not invalidate the two captions.
        image[567:584, 1140:1170] = 230
        self.assertEqual(worker['reader_footer'](image[:, :, 0]), 558)
        blocks.append(SimpleNamespace(xyxy=[1140, 567, 1170, 584], font_size=16, language='ja'))
        class Detector:
            def __call__(self, _):
                return mask, mask, blocks
        class Reader:
            def read(self, images):
                return ['みんな']*len(images)
        hints = [dict(text='みんな', confidence=.97, box=b.xyxy) for b in blocks]
        with tempfile.TemporaryDirectory() as folder:
            directory = Path(folder)
            (directory/'hints.json').write_text(json.dumps(hints))
            worker['recognize_page'](directory, image, Detector(), Reader(), None, None, None, 'cpu',
                                     False, time.monotonic(), {}, make_patches=False)
            page = json.loads((directory/'state.json').read_text())['page']
            self.assertEqual(len(page['blocks']), 2)
            self.assertEqual(page['regions']['excluded']['controls'], 1)
            self.assertTrue(all(b['bounds']['x'] < 900 for b in page['blocks']))

    def test_footer_requires_page_boundary_and_separate_controls_on_matte(self):
        spread = np.full((600, 1200), 45, np.uint8)
        spread[:570, 190:1010] = 255
        spread[580:590, 580:620] = 200
        self.assertEqual(worker['reader_footer'](spread), 600)
        spread[580:590, 1100:1140] = 220
        self.assertEqual(worker['reader_footer'](spread), 570)
        spread[:, :180] = 255
        self.assertEqual(worker['reader_footer'](spread), 600)
        self.assertEqual(worker['reader_footer'](spread.T), 1200)

    def test_scrollbar_is_not_a_button_and_toolbar_labels_are_not_dialogue(self):
        spread = np.full((600, 1200), 45, np.uint8)
        spread[:564, 150:1050] = 255
        spread[:, -12:] = 245
        spread[575:585, 220:267] = 228  # actual footer lettering
        def button(x):
            spread[574:588, x:x+14] = 230
            spread[577:585, x+20:x+45] = 125
        button(590)
        self.assertEqual(worker['reader_footer'](spread), 600)
        button(1110)
        edges, controls = [], []
        self.assertEqual(worker['reader_footer'](spread, edges, controls), 564)
        self.assertEqual(edges, [150, 1050])
        self.assertEqual(controls, [(590, 634), (1110, 1154)])

    def test_low_luminance_contrast_letters_still_split_in_the_space(self):
        # Both colours are gray level 149. The centre of the crop is ink.
        crop = np.full((24, 240, 3), (16, 177, 145), np.uint8)
        crop[4:-4, 5:125] = (101, 138, 190)
        crop[4:-4, 129:-5] = (101, 138, 190)
        for array in (crop, crop.transpose(1, 0, 2)):
            first, last = worker['ocr_segments'](array)
            self.assertIn(max(first.shape), range(125, 130))
            self.assertEqual(max(first.shape) + max(last.shape), 240)

    def test_saturated_decoder_keeps_equal_brightness_coloured_columns(self):
        from PIL import Image
        pixels = np.full((80, 80, 3), (220, 130, 90), np.uint8)
        pixels[5:75, 4:32] = (65, 190, 150)
        pixels[5:75, 48:76] = (110, 155, 220)
        right, left = worker['subdivide_text'](Image.fromarray(pixels))
        self.assertEqual(right.getpixel((20, 40)), (110, 155, 220))
        self.assertEqual(left.getpixel((20, 40)), (65, 190, 150))

    def test_slanted_caption_avoids_adjacent_label_without_truncating_the_last_glyph(self):
        crop = np.full((110, 260, 3), [211, 155, 198], np.uint8)
        cv2.line(crop, (12, 86), (245, 16), (20, 25, 30), 8)
        crop[78:98, 185:220] = (1, 250, 60)
        rect = [100, 40, 360, 150]
        line = [[110, 115], [310, 55], [317, 78], [117, 138]]
        result = worker['straighten_caption'](crop, rect, line)
        self.assertGreater(result.shape[1], 260, 'rotating a slanted line increases its width')
        self.assertLess(result.shape[0], 50)
        self.assertFalse((result[:, :, 1] > 200).any(), 'neighbouring caption')
        self.assertTrue((result[:, 237:, 0] < 30).any(), 'the line extends past its polygon')
        flat = [[110, 60], [310, 60], [310, 80], [110, 80]]
        self.assertIs(worker['straighten_caption'](crop, rect, flat), crop)

    def test_one_reader_preserves_order_for_partial_and_multiple_batches(self):
        reader = worker['PageReader'].__new__(worker['PageReader'])
        calls = []
        def batch(images):
            calls.append(len(images))
            return [str(image) for image in images]
        reader.batch = batch
        self.assertEqual(reader.read([]), [])
        self.assertEqual(reader.read(list(range(27))), list(map(str, range(27))))
        self.assertEqual(calls, [16, 11])

    def test_reader_prepares_only_once_and_defers_cached_models_until_reading(self):
        with tempfile.TemporaryDirectory() as root, patch('subprocess.Popen') as spawn:
            root = Path(root)
            first = worker['PageReader'](root, helper='reader')
            self.assertEqual(spawn.call_count, 1)  # allow first-time compilation
            first.start()
            self.assertEqual(spawn.call_count, 1)
            first.close()
            (first.folder / 'reader.mlmodelc').mkdir(parents=True)
            later = worker['PageReader'](root, helper='reader')
            self.assertIsNone(later.process)
            later.start()
            later.start()
            self.assertEqual(spawn.call_count, 2)
            self.assertEqual(spawn.call_args.args[0], ['reader', later.folder])
            spawn.return_value.stdin.write.assert_not_called()
            later.close()

    def test_preflight_reuses_cached_reader_without_sending_a_page(self):
        with tempfile.TemporaryDirectory() as root, patch('subprocess.Popen') as spawn:
            folder = Path(root) / 'models/nar-small-81ff4f3'
            (folder / 'reader.mlmodelc').mkdir(parents=True)
            reader = worker['PageReader'](Path(root), helper='reader', prepare=True)
            reader.start()
            spawn.assert_called_once()
            self.assertEqual(spawn.call_args.args[0], ['reader', folder, '--prepare'])
            spawn.return_value.stdin.write.assert_not_called()
            spawn.return_value.stdout.readline.assert_not_called()
            reader.close()

    def test_failed_optional_preflight_retries_normally_on_first_crop(self):
        from PIL import Image
        with tempfile.TemporaryDirectory() as root, patch('subprocess.Popen') as spawn:
            spawn.side_effect = [OSError('preflight failed'), spawn.return_value]
            spawn.return_value.stdout.readline.return_value = b'["ok"]\n'
            reader = worker['PageReader'](Path(root), helper='reader', prepare=True)
            self.assertIsNone(reader.process)
            self.assertEqual(reader.read([Image.new('RGB', (32, 16))]), ['ok'])
            self.assertEqual(spawn.call_args.args[0], ['reader', reader.folder])
            reader.close()

    def test_one_reader_rejects_bad_packets_and_restarts_on_next_job(self):
        from PIL import Image
        import io
        reader = worker['PageReader'].__new__(worker['PageReader'])
        def process(data):
            return SimpleNamespace(stdin=io.BytesIO(), stdout=io.BytesIO(data), kill=lambda: None,
                                   wait=lambda: None, poll=lambda: 0)
        image = Image.new('RGB', (32, 16))
        for payload in (b'', b'bad', b'[]', b'[123]', b'["a","b"]'):
            reader.process = process(payload)
            with self.assertRaises(RuntimeError):
                reader.read([image])
            self.assertIsNone(reader.process)
        reader.start = lambda: setattr(reader, 'process', process(b'["ok"]\n'))
        self.assertEqual(reader.read([image]), ['ok'])
        reader.close()

    def test_split_only_saturated_crops_in_reading_order(self):
        from PIL import Image
        reader = worker['PageReader'].__new__(worker['PageReader'])
        for axis in [0, 1]:
            data = np.full((80, 80), 255, dtype=np.uint8)
            data[4:76, 4:32] = 70
            data[4:76, 48:76] = 30
            crop = Image.fromarray(data if axis == 0 else data.T)
            sequence = []
            def batch(images):
                if len(images) == 1:
                    return [None]
                sequence.extend(int(np.asarray(image).min()) for image in images)
                return ['一', '二']
            reader.batch = batch
            self.assertEqual(reader.read([crop]), ['一二'])
            self.assertEqual(sequence, [30, 70] if axis == 0 else [70, 30])
            inverted = Image.fromarray(255 - np.asarray(crop))
            parts = worker['subdivide_text'](inverted)
            self.assertEqual([255 - int(np.asarray(part).max()) for part in parts], sequence)
        reader.batch = lambda images: [None] * len(images)
        self.assertEqual(reader.read([crop, Image.new('RGB', (48, 36))]), [None, None])

    def test_partial_line_does_not_hide_a_missing_segment_or_consume_the_next_box(self):
        image = np.full((48, 360, 3), 255, np.uint8)
        boxes = [(1, [0, 0, 360, 24]), (2, [0, 24, 360, 48])]
        with tempfile.TemporaryDirectory() as folder:
            for gap in ('', '　', None):
                outputs = iter(['今日は', gap, 'です', 'また', '明日', '！'])
                reader = SimpleNamespace(read=lambda images: [next(outputs) for _ in images])
                values = list(worker['recognized_boxes'](reader, image, boxes, {1: {'ja'}, 2: {'ja'}},
                                                         {1: 16, 2: 16}, Path(folder), 2))
                self.assertEqual([(v[1], v[3]) for v in values], [(1, None), (2, 'また明日！')])

    def test_recheck_only_dense_mixed_repeats_in_separate_vertical_columns(self):
        image = np.full((56, 64, 3), 255, np.uint8)
        for x in (4, 24, 44):
            image[4:52, x:x+14] = x
        gray = image[:, :, 0]
        args = (image, gray, gray < 175, (0, 0, 64, 56), 14)
        review = worker['review_vertical_columns']
        for text in ('ここからここまでゆっくり行こう', 'ああああああああああああ', 'パパママここ'):
            self.assertEqual(review(None, *args, text, [1]), (text, []))
        text = '明日の朝は駅駅前前でで会いましょう'
        columns = ['明日の朝は', '駅前で', '会いましょう']
        def read(images):
            self.assertEqual([int(np.min(im)) for im in images], [44, 24, 4])
            return columns
        budget = [1]
        self.assertEqual(review(SimpleNamespace(read=read), *args, text, budget), (''.join(columns), []))
        self.assertEqual(budget, [0])
        disputed = (text, ['駅駅前前でで'])
        self.assertEqual(review(None, *args, text, budget), disputed)
        for middle in (None, '', '　', '駅駅前前でで', '誰も知らない別の場所'):
            columns[1] = middle
            self.assertEqual(review(SimpleNamespace(read=read), *args, text, [1]), disputed)

    def test_model_input_handles_portrait_landscape_and_very_long_crops(self):
        from PIL import Image
        import struct
        for shape in [(1, 1), (600, 45), (40, 50), (500, 16), (12, 6000)]:
            value = worker['reader_input'](Image.new('RGB', shape, (25, 33, 60)))
            h, w = struct.unpack('<HH', value[:4])
            self.assertTrue(0 < h*w <= 324)
            self.assertEqual(len(value), 4 + h*w*588)
            self.assertEqual(value[4:4+588], b'\x19'*196 + b'\x21'*196 + b'\x3c'*196)

    def test_detector_padding_never_cuts_into_resized_image(self):
        for resolution in (1024, 1536):
            for length in range(1, 2601):
                size = worker['detector_extent'](length, 2600, resolution)
                self.assertEqual(size % 128, 0)
                self.assertGreaterEqual(size, min(resolution, round(resolution*length/2600)+128))
                self.assertLessEqual(size, resolution)

    def test_rejects_implausible_novel_on_a_tiny_sign(self):
        plausible = worker['plausible_crop_text']
        self.assertFalse(plausible('あ'*21, (0, 0, 57, 29), 21))
        self.assertTrue(plausible('あ'*21, (0, 0, 57, 100), 21))
        self.assertTrue(plausible('音楽室', (0, 0, 57, 29), 21))
        self.assertTrue(plausible('あ'*21, (0, 0, 57, 29), 8))


class UncertainFragmentTests(unittest.TestCase):
    def test_weak_rows_need_local_and_full_readings_before_correction(self):
        image = np.full((80, 100, 3), 255, np.uint8)
        hints = [dict(text=line, confidence=.3, box=[0, y, 100, y+20])
                 for line, y in [('図奢委員', 0), ('高校性', 25), ('本屋き', 50)]]
        retry = [['図書委員'], ['高校生'], ['本好き'], ['図書委員 高校生 音楽部']]
        repairs, remaining = {}, [4]
        with tempfile.TemporaryDirectory() as folder, patch.dict(worker, recognize_crops=lambda *_: retry.pop(0)):
            uncertain = worker['confirm_fragments'](None, image, [0, 0, 100, 80], '図奢委員 高校性 本屋き',
                '図書委員', hints, Path(folder), remaining, repairs)
        self.assertEqual(repairs, {'図奢委員': '図書委員', '高校性': '高校生'})
        self.assertEqual(uncertain, ['本屋き'])
        self.assertEqual(remaining, [0])

    def run_reading(self, original, retry='未確認', budget=4):
        image = np.full((40, 100, 3), 255, np.uint8)
        hint = {'text': '文化祭', 'confidence': .4, 'box': [10, 5, 80, 30]}
        calls = []
        previous = worker['recognize_crops']
        worker['recognize_crops'] = lambda ocr, crops: calls.append(crops[0].shape) or [retry]
        try:
            with tempfile.TemporaryDirectory() as folder:
                remaining = [budget]
                result = worker['confirm_fragments'](None, image, [0, 0, 100, 40], '文化祭の準備', original,
                    [hint], Path(folder), remaining)
                return result, calls, remaining
        finally:
            worker['recognize_crops'] = previous

    def test_independent_agreement_clears_low_confidence_without_another_decode(self):
        result, calls, remaining = self.run_reading('文化祭の準備')
        self.assertEqual((result, calls, remaining), ([], [], [4]))

    def test_only_the_doubtful_line_is_retried(self):
        result, calls, remaining = self.run_reading('文代祭の準備', retry='文化祭')
        self.assertEqual((result, calls, remaining), ([], [(25, 70, 3)], [3]))

    def test_disagreement_and_budget_exhaustion_keep_uncertainty(self):
        self.assertEqual(self.run_reading('文代祭')[0], ['文化祭'])
        self.assertEqual(self.run_reading('文代祭', retry=None)[0], ['文化祭'])
        result, calls, remaining = self.run_reading('文代祭', retry='文化祭', budget=0)
        self.assertEqual((result, calls, remaining), (['文化祭'], [], [0]))

    def reconcile(self, text='揖川先生！？', retry='指川先生', confidence=.99, budget=4, shape=(100, 40)):
        image = np.full((*shape, 3), 255, np.uint8)
        hint = {'text': '指川先生', 'confidence': confidence, 'box': [5, 5, shape[1]-5, shape[0]-5]}
        calls, previous = [], worker['recognize_crops']
        worker['recognize_crops'] = lambda ocr, crops: calls.append(crops[0].shape) or [retry]
        try:
            with tempfile.TemporaryDirectory() as folder:
                remaining = [budget]
                result = worker['reconcile_fragments'](None, image, [0, 0, shape[1], shape[0]], text,
                    [hint], Path(folder), remaining)
                return result, calls, remaining
        finally:
            worker['recognize_crops'] = previous

    def test_vertical_and_horizontal_local_agreement_correct_only_disputed_glyph(self):
        for shape in [(100, 40), (40, 100)]:
            result, calls, budget = self.reconcile(shape=shape)
            self.assertEqual(result, ('指川先生！？', []))
            self.assertEqual(calls, [(shape[0]-10, shape[1]-10, 3)])
            self.assertEqual(budget, [3])

    def test_strong_hint_does_not_override_confirmed_original_or_guess_a_third_reading(self):
        self.assertEqual(self.reconcile(retry='揖川先生')[0], ('揖川先生！？', []))
        self.assertEqual(self.reconcile(retry='梶川先生')[0], ('揖川先生！？', ['揖川先生']))
        self.assertEqual(self.reconcile(retry=None)[0], ('揖川先生！？', ['揖川先生']))

    def test_matching_weak_ambiguous_and_over_budget_hints_do_not_redecode(self):
        for arguments in [dict(text='指川先生！？'), dict(confidence=.9), dict(budget=0),
                          dict(text='揖川先生と梶川先生'), dict(text='まったく違う話です')]:
            self.assertEqual(self.reconcile(**arguments)[1], [])


class TextHandoffTests(unittest.TestCase):
    def test_split_effect_is_preserved_as_a_whole_without_suppressing_adjacent_dialogue(self):
        bounds = {'x': 10, 'y': 10, 'width': 50, 'height': 80}
        blocks = [dict(self.block('effect-a'), text='ドン', textStyle='outlinedDark', bounds=bounds),
                  dict(self.block('effect-b'), text='ザッ', textStyle='outlinedDark',
                       bounds=dict(bounds, y=60)),
                  dict(self.block('other'), text='ほっ', textStyle='outlinedDark',
                       bounds=dict(bounds, x=200)),
                  dict(self.block('dialogue'), text='こんにちは', bounds=bounds)]
        patches = {}
        for block in blocks:
            future = Future(); future.set_result(None if block['id'] == 'effect-a' else 'verified-patch')
            patches[block['id']] = future
        with tempfile.TemporaryDirectory() as folder:
            worker['finish_page'](Path(folder), blocks, 0, patches, time.monotonic())
            self.assertFalse((Path(folder)/'open.json').exists(), 'all patches ready at completion')
            page = json.loads((Path(folder)/'state.json').read_text())['page']
            result = {block['id']: block for block in page['blocks']}
            self.assertFalse(result['effect-a']['replacementAllowed'])
            self.assertFalse(result['effect-b']['replacementAllowed'])
            self.assertIsNone(result['effect-b']['replacementPNG'])
            self.assertTrue(result['other']['replacementAllowed'])
            self.assertTrue(result['dialogue']['replacementAllowed'])

    @staticmethod
    def block(identifier='b1'):
        return {'id': identifier, 'text': 'おはよう', 'textStyle': None,
                'bounds': {'x': 0, 'y': 0, 'width': 100, 'height': 100}}

    def test_failed_closed_repair_cannot_enable_legacy_erasure(self):
        with tempfile.TemporaryDirectory() as folder:
            repair = Future(); repair.set_result(None)
            worker['finish_page'](Path(folder), [self.block()], 0, {'b1': repair}, time.monotonic())
            page = json.loads((Path(folder)/'state.json').read_text())['page']
            self.assertFalse(page['blocks'][0]['replacementAllowed'])
            self.assertIsNone(page['blocks'][0]['replacementPNG'])

    def test_text_is_available_before_repairs_and_final_retains_identical_ids(self):
        with tempfile.TemporaryDirectory() as folder:
            directory, pending = Path(folder), Future()
            task = threading.Thread(target=worker['finish_page'], args=(directory,
                [self.block()], 2, {'b1': pending}, time.monotonic()))
            task.start()
            deadline = time.monotonic()+1
            while not (directory / 'text.json').exists() and time.monotonic() < deadline:
                time.sleep(.005)
            draft = json.loads((directory / 'text.json').read_text())
            self.assertTrue(task.is_alive())
            self.assertEqual(draft['review'], 'complete')
            self.assertEqual(draft['skippedCount'], 2)
            self.assertFalse(draft['blocks'][0]['replacementAllowed'])
            self.assertIsNone(draft['blocks'][0]['replacementPNG'])
            pending.set_result('verified-patch')
            task.join(1)
            final = json.loads((directory / 'state.json').read_text())
            self.assertEqual(final['phase'], 'done')
            self.assertEqual([b['id'] for b in final['page']['blocks']], [b['id'] for b in draft['blocks']])
            self.assertEqual(final['page']['blocks'][0]['replacementPNG'], 'verified-patch')
            self.assertEqual(json.loads((directory / 'text.json').read_text()), draft)

    def test_text_only_completion_needs_neither_erasure_futures_nor_a_patch_snapshot(self):
        with tempfile.TemporaryDirectory() as folder:
            directory = Path(folder)
            worker['finish_page'](directory, [self.block()], 0, {}, time.monotonic(), make_patches=False)
            result = json.loads((directory / 'state.json').read_text())
            self.assertEqual(result['phase'], 'done')
            self.assertEqual(result['page']['review'], 'complete')
            self.assertTrue(result['page']['textOnly'])
            self.assertIsNone(result['page']['blocks'][0].get('replacementPNG'))
            self.assertFalse((directory / 'text.json').exists())

    def test_cancel_during_repair_does_not_wait_for_future_or_publish_done(self):
        with tempfile.TemporaryDirectory() as folder:
            directory, pending = Path(folder), Future()
            task = threading.Thread(target=worker['finish_page'], args=(directory,
                [self.block()], 0, {'b1': pending}, time.monotonic()))
            task.start()
            deadline = time.monotonic()+1
            while not (directory / 'text.json').exists() and time.monotonic() < deadline:
                time.sleep(.005)
            (directory / 'cancel').touch()
            task.join(.5)
            self.assertFalse(task.is_alive())
            self.assertEqual(json.loads((directory / 'state.json').read_text())['phase'], 'cancelled')
            self.assertFalse(pending.done())

    def test_finished_closed_patch_is_ready_while_open_background_is_pending(self):
        with tempfile.TemporaryDirectory() as folder:
            directory, ready, pending, open_ready = Path(folder), Future(), Future(), Future()
            ready.set_result('verified-closed-png'); open_ready.set_result('verified-open-png')
            closed = self.block()
            other = dict(self.block('b2'), text='こんにちは')
            opened = dict(self.block('b3'), text='ざわざわ', textStyle='outlinedDark')
            task = threading.Thread(target=worker['finish_page'], args=(directory,
                [closed, other, opened], 1, {'b1': ready, 'b2': pending, 'b3': open_ready}, time.monotonic()))
            task.start()
            deadline = time.monotonic()+1
            while not (directory / 'text.json').exists() and time.monotonic() < deadline:
                time.sleep(.005)
            draft = json.loads((directory / 'text.json').read_text())
            self.assertTrue(task.is_alive())
            self.assertEqual([b['replacementAllowed'] for b in draft['blocks']], [True, False, False])
            self.assertEqual([b['replacementPNG'] for b in draft['blocks']], ['verified-closed-png', None, None])
            pending.set_result('second-closed-png'); task.join(1)
            final = json.loads((directory / 'state.json').read_text())['page']
            self.assertEqual([b['id'] for b in final['blocks']], [b['id'] for b in draft['blocks']])
            self.assertEqual([b['replacementPNG'] for b in final['blocks']],
                             ['verified-closed-png', 'second-closed-png', 'verified-open-png'])
            self.assertEqual(final['skippedCount'], 1)

    def test_late_closed_patches_arrive_before_an_earlier_open_effect(self):
        with tempfile.TemporaryDirectory() as folder:
            directory = Path(folder)
            opened = dict(self.block('effect'), text='ドン', textStyle='outlinedDark')
            skipped = dict(self.block('manual'), text='', readingOrder=1)
            patches = {key: Future() for key in ('effect', 'b1', 'manual')}
            task = threading.Thread(target=worker['finish_page'], args=(directory, [opened, self.block()],
                1, patches, time.monotonic()), kwargs={'skipped_blocks': [skipped]})
            task.start()
            def read(name, required=None):
                path = directory / name
                deadline = time.monotonic()+2
                while time.monotonic() < deadline:
                    if path.exists():
                        value = json.loads(path.read_text())
                        if required is None or required in value:
                            return value
                    time.sleep(.005)
                self.fail(f'{name} did not deliver {required}')
            try:
                draft = read('text.json')
                self.assertFalse(draft['blocks'][1]['replacementAllowed'])
                self.assertFalse(draft['skippedBlocks'][0]['replacementAllowed'])
                patches['b1'].set_result('safe-png')
                self.assertEqual(read('closed.json'), {'b1': 'safe-png'})
                patches['manual'].set_result('edit-png')
                self.assertEqual(read('closed.json', 'manual'), {'b1': 'safe-png', 'manual': 'edit-png'})
                self.assertEqual(read('text.json'), draft)
                self.assertEqual(read('state.json')['phase'], 'repairing')
            finally:
                patches['effect'].set_result('open-png')
                if not patches['b1'].done():
                    (directory/'cancel').touch()
                task.join(1)
            final = read('state.json')['page']
            self.assertEqual([b['id'] for b in final['blocks']], ['effect', 'b1'])
            self.assertEqual(final['skippedBlocks'][0]['replacementPNG'], 'edit-png')

    def test_all_closed_page_publishes_first_patch_then_coalesces_a_burst_before_last(self):
        # Drive completion times explicitly so even a busy test host checks
        # the first handoff, the 120 ms timer and the terminal fast path.
        blocks = [dict(self.block(key), text='文字'+key) for key in ('ready', 'last', 'a', 'b', 'c', 'failed')]
        futures = {b['id']: Future() for b in blocks}
        futures['ready'].set_result('in-text')
        events = [(1.01, 'a'), (1.02, 'b'), (1.03, 'c'), (1.04, 'failed'), (1.45, 'last')]
        now = 1.
        writes = []
        write = worker['write_json']
        def record(directory, name, value):
            if name == 'closed':
                writes.append((now, dict(value)))
            write(directory, name, value)
        def advance(pending, timeout, return_when):
            nonlocal now
            moment, key = events[0]
            if now+timeout < moment:
                now += timeout
                return
            events.pop(0)
            now = moment
            self.assertIn(futures[key], pending)
            if key == 'failed':
                futures[key].set_exception(ValueError('unrecoverable'))
            else:
                futures[key].set_result('png-'+key)
        with tempfile.TemporaryDirectory() as folder, patch.dict(worker, {
                'wait': advance, 'time': SimpleNamespace(monotonic=lambda: now), 'write_json': record}):
            directory = Path(folder)
            worker['finish_page'](directory, blocks, 0, futures, now)
            draft = json.loads((directory/'text.json').read_text())
            self.assertEqual(draft['blocks'][0]['replacementPNG'], 'in-text')
            self.assertEqual(len(writes), 2)
            self.assertEqual(writes[0], (1.01, {'a': 'png-a'}))
            self.assertAlmostEqual(writes[1][0], 1.13)
            self.assertEqual(writes[1][1], dict(a='png-a', b='png-b', c='png-c'))
            self.assertEqual(json.loads((directory/'closed.json').read_text()), writes[1][1])
            self.assertFalse((directory/'open.json').exists() or (directory/'closed.tmp').exists())
            final = json.loads((directory/'state.json').read_text())['page']
            self.assertEqual([b['replacementPNG'] for b in final['blocks']],
                             ['in-text', 'png-last', 'png-a', 'png-b', 'png-c', None])

    def test_closed_updates_stop_on_cancel_without_releasing_pending_artwork(self):
        blocks = [dict(self.block(key), text='文字'+key) for key in ('first', 'later', 'slow')]
        futures = {b['id']: Future() for b in blocks}
        write = worker['write_json']
        def cancel_after_first(directory, name, value):
            write(directory, name, value)
            if name == 'text':
                futures['first'].set_result('first-png')
            elif name == 'closed':
                (directory/'cancel').touch()
                futures['later'].set_result('too late')
        def check_cancelled(*args, **kwargs):
            self.assertTrue((directory/'cancel').exists(), 'first patch must precede waiting for another')
        with tempfile.TemporaryDirectory() as folder, patch.dict(worker, {
                'write_json': cancel_after_first, 'wait': check_cancelled}):
            directory = Path(folder)
            worker['finish_page'](directory, blocks, 0, futures, time.monotonic())
            self.assertEqual(json.loads((directory/'closed.json').read_text()), {'first': 'first-png'})
            self.assertFalse(futures['slow'].done())
            self.assertEqual(json.loads((directory/'state.json').read_text()), {'phase': 'cancelled'})

    def test_clearing_the_job_does_not_recreate_files_for_late_closed_repair(self):
        with tempfile.TemporaryDirectory() as folder:
            directory = Path(folder)/'pending'
            directory.mkdir()
            futures = {'b1': Future(), 'b2': Future()}
            def clear(*args, **kwargs):
                for item in directory.iterdir():
                    item.unlink()
                directory.rmdir()
                futures['b1'].set_result('cleared')
            with patch.dict(worker, {'wait': clear}):
                blocks = [self.block(), dict(self.block('b2'), text='こんにちは')]
                worker['finish_page'](directory, blocks, 0, futures, time.monotonic())
            self.assertFalse(directory.exists())
            self.assertFalse(futures['b2'].done())

    def test_skipped_repairs_never_delay_the_page_or_enable_a_missing_patch(self):
        with tempfile.TemporaryDirectory() as folder:
            directory, ready, missing = Path(folder), Future(), Future()
            ready.set_result('safe-edit')
            skipped = [dict(self.block(key), text='') for key in ('manual', 'missing')]
            task = threading.Thread(target=worker['finish_page'], args=(directory, [], 2,
                {'manual': ready, 'missing': missing}, time.monotonic()), kwargs={'skipped_blocks': skipped})
            task.start()
            task.join(1)
            if task.is_alive():
                (directory/'cancel').touch()
                task.join(1)
                self.fail('skipped repair blocked the page')
            for page in (json.loads((directory/'text.json').read_text()),
                         json.loads((directory/'state.json').read_text())['page']):
                self.assertEqual([b['replacementPNG'] for b in page['skippedBlocks']], ['safe-edit', None])
                self.assertFalse(page['skippedBlocks'][1]['replacementAllowed'])
            self.assertFalse((directory/'closed.json').exists())

    def test_deduplication_is_identical_before_and_after_repair(self):
        with tempfile.TemporaryDirectory() as folder:
            directory, ready = Path(folder), Future()
            ready.set_result(None)
            worker['finish_page'](directory, [self.block(), self.block('b2')], 0, {'b1': ready}, time.monotonic())
            draft = json.loads((directory / 'text.json').read_text())
            final = json.loads((directory / 'state.json').read_text())['page']
            self.assertEqual([b['id'] for b in draft['blocks']], ['b1'])
            self.assertEqual([b['id'] for b in final['blocks']], ['b1'])

    def test_geometry_id_collision_does_not_duplicate_an_open_region(self):
        block = dict(self.block('t1_2_3_4'), textStyle='outlinedDark')
        self.assertEqual(len(worker['unique_blocks']([block, dict(block)])), 1)

    def test_failed_repair_preserves_original_without_losing_recognized_text(self):
        with tempfile.TemporaryDirectory() as folder:
            directory = Path(folder)
            failed = Future(); failed.set_exception(TimeoutError('repair failed'))
            worker['finish_page'](directory, [self.block()], 0, {'b1': failed}, time.monotonic())
            state = json.loads((directory/'state.json').read_text())
            self.assertEqual(state['phase'], 'done')
            self.assertEqual(state['page']['blocks'][0]['text'], self.block()['text'])
            self.assertFalse(state['page']['blocks'][0]['replacementAllowed'])


class OpenPatchHandoffTests(unittest.TestCase):
    def start_page(self, positions, missed=(), **kwargs):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.directory = directory = Path(folder.name)
        blocks = [dict(id=key, text=key, textStyle='outlinedDark',
                       bounds=dict(x=x, y=0, width=100, height=100)) for key, x in positions.items()]
        patches = {key: Future() for key in positions}
        skipped = [dict(b, text='') for b in blocks if b['id'] in missed]
        result = [b for b in blocks if b['id'] not in missed]
        self.task = threading.Thread(target=worker['finish_page'],
            args=(directory, result, len(skipped), patches, time.monotonic()),
            kwargs=dict(skipped_blocks=skipped, **kwargs))
        self.task.start()
        def stop():
            if self.task.is_alive():
                (directory/'cancel').touch()
                self.task.join(1)
        self.addCleanup(stop)
        self.draft = self.read('text')
        return patches

    def read(self, name, required=()):
        path = self.directory / (name+'.json')
        deadline = time.monotonic()+2
        while time.monotonic() < deadline:
            if path.exists():
                value = json.loads(path.read_text())
                if all(key in value for key in required):
                    return value
            time.sleep(.005)
        self.fail(f'{name} did not contain {required} before the next repair')

    def finish(self):
        self.task.join(1)
        self.assertFalse(self.task.is_alive())
        self.assertEqual(self.read('text'), self.draft)
        state = self.read('state')
        self.assertEqual(state['phase'], 'done')
        return {b['id']: b for b in state['page']['blocks']}

    def test_ready_patch_does_not_wait_for_earlier_slow_job_and_final_pixels_match(self):
        futures = self.start_page(dict(slow=0, first=180, second=340))
        image = np.full((150, 150, 3), 243, np.uint8)
        mask = np.zeros(image.shape[:2], np.uint8)
        mask[46:98, 65:78] = 255
        image[mask > 0] = 0
        png = replacement_patch(image, mask, [25, 25, 125, 125], open_text=True, font_size=24)
        self.assertTrue(png)
        futures['first'].set_result(png)
        self.assertEqual(self.read('open'), {'first': png})
        futures['second'].set_result(png)
        # The coalescing timer must flush while the only other job is blocked.
        early = self.read('open', ['second'])
        self.assertEqual(early, dict(first=png, second=png))
        self.assertEqual(self.read('state')['phase'], 'repairing')
        self.assertTrue(all(not b['replacementAllowed'] for b in self.draft['blocks']))
        futures['slow'].set_result(png)
        final = self.finish()
        self.assertEqual(self.read('open'), early, 'last patch goes straight to the terminal page')
        for key, patch in early.items():
            self.assertTrue(final[key]['replacementAllowed'])
            np.testing.assert_array_equal(decode(patch), decode(final[key]['replacementPNG']))
        self.assertTrue(final['slow']['replacementAllowed'])
        self.assertFalse((self.directory/'open.tmp').exists())

    def test_failed_and_skipped_neighbours_keep_the_entire_chain_out_of_previews(self):
        futures = self.start_page(dict(left=0, middle=70, right=140, safe=300, near=450,
                                       tiny=520, later=680, slow=840), missed=['tiny'])
        for key in ('left', 'middle', 'near', 'tiny', 'safe'):
            futures[key].set_result(key)
        self.assertEqual(self.read('open'), {'safe': 'safe'})
        futures['right'].set_exception(TimeoutError('artwork repair failed'))
        futures['later'].set_result('another')
        self.assertEqual(self.read('open', ['later']), dict(safe='safe', later='another'))
        futures['slow'].cancel()
        final = self.finish()
        for key in ('left', 'middle', 'right', 'near', 'slow'):
            self.assertFalse(final[key]['replacementAllowed'])
            self.assertIsNone(final[key]['replacementPNG'])
        self.assertIsNone(self.read('state')['page']['skippedBlocks'][0]['replacementPNG'])

    def test_overlapping_successes_are_released_together_without_mutating_the_final_blocks(self):
        futures = self.start_page(dict(left=0, middle=70, right=140, safe=300, slow=470))
        for key in ('left', 'middle', 'safe'):
            futures[key].set_result(key)
        self.assertEqual(self.read('open'), dict(safe='safe'))
        futures['right'].set_result('right')
        chain = self.read('open', ['left'])
        self.assertEqual(chain, {key: key for key in ('left', 'middle', 'right', 'safe')})
        futures['slow'].set_result(None)
        final = self.finish()
        self.assertEqual({key: b['replacementPNG'] for key, b in final.items() if b['replacementAllowed']}, chain)

    def test_open_stream_uses_the_same_actual_ink_overlap_check_as_the_terminal_page(self):
        mask = np.zeros((100, 100), np.uint8)
        mask[2:8, 11:15] = 255
        futures = self.start_page(dict(first=0, tiny=70, slow=300), missed=['tiny'],
                                  text_mask=mask, source_boxes={'tiny': [7, 0, 17, 10]})
        futures['first'].set_result('clear')
        self.assertEqual(self.read('open'), dict(first='clear'))
        futures['slow'].set_result(None)
        self.assertTrue(self.finish()['first']['replacementAllowed'])
        self.assertFalse(futures['tiny'].done())

    def test_cancellation_does_not_publish_further_open_patches_or_a_terminal_page(self):
        futures = self.start_page(dict(first=0, later=200, slow=400))
        futures['first'].set_result('safe')
        self.assertEqual(self.read('open'), dict(first='safe'))
        (self.directory/'cancel').touch()
        futures['later'].set_result('too late')
        self.task.join(.5)
        self.assertFalse(self.task.is_alive())
        self.assertEqual(self.read('state')['phase'], 'cancelled')
        self.assertEqual(self.read('open'), dict(first='safe'))
        self.assertFalse(futures['slow'].done())


class WholePageRecognitionTests(unittest.TestCase):
    def test_complete_horizontal_caption_keeps_negation_when_vision_reads_only_prefix(self):
        image = np.full((128, 320, 3), 255, np.uint8)
        image[26:42, 26:130] = 0
        image[26:42, 154:266] = 0
        mask = np.zeros(image.shape[:2], np.uint8)
        def detector(_):
            return mask, mask, [SimpleNamespace(xyxy=[26, 26, 266, 42], language='ja', font_size=14, vertical=False)]
        reader = SimpleNamespace(read=lambda images: ['明日は早く帰っていい', 'わけではない'])
        with tempfile.TemporaryDirectory() as folder:
            directory = Path(folder)
            worker['write_json'](directory, 'hints', [dict(box=[26, 26, 155, 42], confidence=.99, text='明日は早く帰っていい')])
            worker['recognize_page'](directory, image, detector, reader, None, None, None,
                                     'cpu', True, time.monotonic(), {}, make_patches=False)
            page = json.loads((directory/'state.json').read_text())['page']
            self.assertEqual([b['text'] for b in page['blocks']], ['明日は早く帰っていいわけではない'])

    def test_partial_vertical_line_stays_editable_even_with_a_matching_vision_prefix(self):
        image = np.full((320, 128, 3), 255, np.uint8)
        image[26:130, 26:42] = 0
        image[154:266, 26:42] = 0
        mask = np.zeros(image.shape[:2], np.uint8)
        def detector(_):
            return mask, mask, [SimpleNamespace(xyxy=[26, 26, 42, 266], language='ja', font_size=14, vertical=True)]
        reader = SimpleNamespace(read=lambda images: ['今日は行か', ''])
        with tempfile.TemporaryDirectory() as folder, ThreadPoolExecutor(1) as repairs:
            directory = Path(folder)
            worker['write_json'](directory, 'hints', [dict(box=[26, 26, 42, 130], confidence=.99, text='今日は行か')])
            worker['recognize_page'](directory, image, detector, reader, None, repairs, None,
                                     'cpu', True, time.monotonic(), {})
            for page in (json.loads((directory/'text.json').read_text()),
                         json.loads((directory/'state.json').read_text())['page']):
                self.assertEqual(page['blocks'], [])
                self.assertEqual(page['skippedCount'], 1)
                self.assertEqual(page['regions']['excluded']['unreadable'], 1)
                self.assertEqual([b['id'] for b in page['skippedBlocks']], ['t22_22_46_270'])
                self.assertFalse(page['skippedBlocks'][0]['replacementAllowed'])

    def test_same_row_survives_one_pixel_shift_across_former_grid_boundary(self):
        for shift in (-1, 0, 1, 39):
            groups = {1: [30, 79+shift, 100, 160+shift], 2: [450, 80+shift, 520, 170+shift],
                      3: [200, 180+shift, 280, 230+shift]}
            self.assertEqual([key for key, _ in worker['page_order'](groups, 720, 1000)], [2, 1, 3])

    def test_wide_single_page_with_center_dialogue_reads_across_each_row(self):
        boxes = [[1772, 245, 2156, 315], [1151, 252, 1443, 309], [483, 246, 785, 315],
                 [1807, 789, 2116, 855], [1148, 789, 1446, 851], [478, 785, 788, 856]]
        groups = dict(reversed(list(enumerate(boxes))))
        self.assertEqual([key for key, _ in worker['page_order'](groups, 2600, 1106)], list(range(6)))

    def test_shorter_middle_caption_overlaps_neighbours_at_different_baselines(self):
        boxes = [[1338,457,1658,517], [791,480,1003,519], [180,455,413,516]]
        self.assertEqual([k for k, _ in worker['page_order'](dict(enumerate(boxes)), 1800, 1000)], [0, 1, 2])

    def test_sloped_colour_boundary_has_no_glyph_but_single_strokes_survive(self):
        test = worker['simple_color_boundary']
        image = np.full((77,67,3), (87,49,64), np.uint8)
        y, x = np.indices(image.shape[:2])
        image[x < y] = (169,119,142)
        self.assertTrue(test(image, [0,0,67,77]))
        for axis in [0, 1]:
            letter = image.copy()
            letter[30:33, 10:55] = (88,48,64)
            self.assertFalse(test(np.swapaxes(letter, 0, axis), [0,0,60,60]))

    def test_spread_and_stacked_lines_retain_their_own_order(self):
        groups = {1: [100, 4, 140, 50], 2: [1000, 500, 1200, 524], 3: [1300, 530, 1550, 550],
                  4: [850, 900, 980, 980]}
        self.assertEqual([key for key, _ in worker['page_order'](groups, 1600, 1000)], [2, 3, 4, 1])

    def test_hint_order_uses_geometry_instead_of_dividing_by_each_lines_height(self):
        def hint(text, box):
            return dict(text=text, confidence=.99, box=box)
        vertical = [hint('です', [10, 99, 33, 145]), hint('今日は', [45, 100, 65, 165]),
                    hint('晴れ', [46, 175, 64, 210])]
        read = worker['reliable_hint']
        self.assertEqual(read([0, 80, 80, 220], vertical), '今日は 晴れ です')
        horizontal = [hint('ですね', [120, 124, 200, 150]), hint('朝から', [12, 100, 90, 117]),
                      hint('雨', [92, 101, 112, 121])]
        self.assertEqual(read([0, 80, 220, 170], horizontal, horizontal=True), '朝から 雨 ですね')

    def test_resolution_history_needs_consistent_small_text_in_the_same_session(self):
        history = worker['ResolutionHistory']()
        predict = lambda: history.predict('reader', 1500, 920)
        self.assertFalse(predict())
        history.observe(True)
        self.assertFalse(predict())
        history.observe(True)
        self.assertTrue(predict())
        history.observe(False)
        self.assertFalse(predict())
        history.observe(True); history.observe(True)
        self.assertFalse(history.predict('reader', 1500, 921))
        history.observe(True); history.observe(True)
        self.assertFalse(history.predict('other', 1500, 921))
        self.assertFalse(history.predict(None, 1500, 921))

    def test_delayed_vision_supplements_all_detected_balloons_before_handoff(self):
        image = np.full((720, 750, 3), 220, np.uint8)
        detected = []
        for index in range(10):
            x, y = (index % 3)*250+20, (index // 3)*180+20
            cv2.rectangle(image, (x, y), (x+200, y+130), (0, 0, 0), 2)
            cv2.rectangle(image, (x+2, y+2), (x+198, y+128), (255, 255, 255), -1)
            if index < 9:
                detected.append(SimpleNamespace(xyxy=[x+60, y+25, x+120, y+100],
                                                language='ja', font_size=16, vertical=True))

        class Detector:
            input_size = None

            def __call__(self, value):
                mask = np.zeros(value.shape[:2], np.uint8)
                return mask, mask, detected

        for outcome in ['ready', 'unavailable', 'cancelled']:
            with self.subTest(outcome=outcome):
                decoded, all_detected = [], threading.Event()

                def recognized(ocr, image, boxes, languages, fonts, directory, batch, mask, open_lines=None, unmasked=()):
                    for index, (component, box) in enumerate(boxes):
                        decoded.append((component, tuple(box), fonts[component]))
                        if len(decoded) == 9:
                            all_detected.set()
                        yield index, component, box, 'おはよう'

                replacements = {
                    'recover_candidates': lambda *args: [], 'separate_caption_lines': lambda found: found,
                    'recognized_boxes': recognized, 'reliable_hint': lambda *args, **kwargs: None,
                    'restore_voicing': lambda text, *args: text,
                    'reconcile_fragments': lambda ocr, image, box, text, *args: (text, []),
                    'confirm_fragments': lambda *args: [],
                    'replacement_patch': lambda *args, **kwargs: 'closed-png',
                }
                with tempfile.TemporaryDirectory() as folder, ThreadPoolExecutor(max_workers=1) as repairs, patch.dict(worker, replacements):
                    directory, errors = Path(folder), []

                    def run():
                        try:
                            worker['recognize_page'](directory, image, Detector(), None, None, repairs, None,
                                'mps', True, time.monotonic(), {})
                        except Exception as error:
                            errors.append(error)

                    task = threading.Thread(target=run)
                    task.start()
                    try:
                        self.assertTrue(all_detected.wait(2), 'all detector crops decode while Vision is pending')
                        self.assertFalse((directory/'text.json').exists(), 'provisional text never starts translation')
                        if outcome == 'cancelled':
                            (directory/'cancel').touch()
                        else:
                            hints = None if outcome == 'unavailable' else [
                                {'text': 'こんにちは', 'confidence': .9, 'box': [80, 585, 140, 660]}]
                            worker['write_json'](directory, 'hints', hints)
                        task.join(2)
                        self.assertFalse(task.is_alive()); self.assertFalse(errors)
                        state = json.loads((directory/'state.json').read_text())
                        if outcome == 'cancelled':
                            self.assertEqual(state['phase'], 'cancelled')
                            self.assertNotIn('page', state)
                        else:
                            page = state['page']
                            expected = 10 if outcome == 'ready' else 9
                            self.assertEqual(len(page['blocks']), expected)
                            self.assertEqual(len(decoded), expected, 'unchanged crops decode once')
                            self.assertEqual(len(set(decoded)), expected)
                            self.assertEqual(page['review'], 'complete' if outcome == 'ready' else 'unavailable')
                            self.assertEqual(len(json.loads((directory/'text.json').read_text())['blocks']), expected)
                    finally:
                        (directory/'cancel').touch()
                        task.join(2)

    def test_identifiers_do_not_depend_on_reading_order_or_open_group_index(self):
        identity = worker['block_identifier']
        self.assertEqual(identity(23, [1, 2, 3, 4]), identity(23, [1, 2, 5, 6]))
        self.assertEqual(identity(-1, [1, 2, 3, 4]), identity(-7, [1, 2, 3, 4]))
        self.assertNotEqual(identity(-1, [1, 2, 3, 4]), identity(-1, [1, 2, 3, 5]))


class SelectedBubbleTests(unittest.TestCase):
    def test_overflow_reads_a_long_row_left_to_right_but_columns_right_to_left(self):
        reader = worker['PageReader'].__new__(worker['PageReader'])
        def batch(images):
            if len(images) == 1:
                return [None]
            return ['左' if np.asarray(part).min() == 70 else '右' for part in images]
        reader.batch = batch
        with tempfile.TemporaryDirectory() as folder:
            for width, height, expected in [(1600, 24, '左右'), (80, 80, '右左')]:
                image = np.full((height, width, 3), 255, np.uint8)
                image[4:-4, 4:width//2-8] = 70
                image[4:-4, width//2+8:-4] = 30
                self.assertEqual(worker['recognize_bubble'](reader, image, Path(folder)), expected)

    def test_overflow_with_one_unreadable_column_cannot_become_a_partial_selection(self):
        image = np.full((80, 80, 3), 255, np.uint8)
        image[4:76, 4:32] = 70
        image[4:76, 48:76] = 30
        reader = worker['PageReader'].__new__(worker['PageReader'])
        with tempfile.TemporaryDirectory() as folder:
            for gap in (None, '', '　'):
                replies = iter([[None], ['行か', gap]])
                reader.batch = lambda images: next(replies)
                self.assertIsNone(worker['recognize_bubble'](reader, image, Path(folder)))

    def test_equal_luminance_coloured_text_reaches_manual_ocr_but_dither_does_not(self):
        image = np.full((40, 110, 3), (16, 177, 145), np.uint8)
        image[4:-4, 20:60] = (101, 138, 190)
        self.assertEqual(np.ptp(cv2.cvtColor(image, cv2.COLOR_BGR2GRAY)), 0)
        with tempfile.TemporaryDirectory() as folder:
            self.assertEqual(worker['recognize_bubble'](lambda crop: 'こんにちは', image, Path(folder)), 'こんにちは')
            image[:] = 173
            image[:, 1::2] = 176
            self.assertIsNone(worker['recognize_bubble'](lambda crop: self.fail('dither'), image, Path(folder)))

    def test_full_crop_preserves_multiple_columns_without_detector(self):
        image = np.full((100, 80, 3), 255, np.uint8)
        image[10:80, 20:25] = 0; image[10:70, 55:60] = 0
        crops = []
        def ocr(crop):
            crops.append(np.asarray(crop))
            return '俺が顧問になったからには'
        with tempfile.TemporaryDirectory() as folder:
            text = worker['recognize_bubble'](ocr, image, Path(folder))
        self.assertEqual(text, '俺が顧問になったからには')
        self.assertEqual(len(crops), 1)
        self.assertTrue(np.array_equal(crops[0], image))

    def test_blank_and_punctuation_never_become_a_correction(self):
        with tempfile.TemporaryDirectory() as folder:
            directory = Path(folder)
            blank = np.full((100, 80, 3), 255, np.uint8)
            def fail(crop):
                raise AssertionError('blank crop must not invoke decoder')
            self.assertIsNone(worker['recognize_bubble'](fail, blank, directory))
            blank[20:40, 20:30] = 0
            self.assertIsNone(worker['recognize_bubble'](lambda crop: '！！', blank, directory))
            (directory/'cancel').touch()
            self.assertIsNone(worker['recognize_bubble'](fail, blank, directory))


class GlyphReplacementTests(unittest.TestCase):
    def test_verified_caption_repairs_missing_bar_and_clipped_strokes_without_moving_type(self):
        image = np.full((160, 200, 3), 255, np.uint8)
        mask = np.zeros(image.shape[:2], np.uint8)
        # The first stroke has no detector support. Two other glyphs
        # extend a few pixels past the padded bottom and right edges.
        image[56:60, 30:58] = 0
        for x, r, t in ((67, 75, 77), (98, 106, 70), (143, 151, 70)):
            image[44:t, x:r] = 0
            image[t, x:r] = 232
            mask[44:min(73, t), x:min(149, r)] = 255
        text = '一緒だよ'
        hints = [dict(text=text, confidence=.98, box=[30, 39, 151, 77])]
        class Detector:
            def __call__(self, _):
                return mask, mask, [SimpleNamespace(xyxy=[35, 40, 145, 70], font_size=25, language='ja')]
        class Reader:
            def read(self, images):
                return [text]*len(images)
        with tempfile.TemporaryDirectory() as folder, ThreadPoolExecutor(1) as executor:
            directory = Path(folder)
            (directory/'hints.json').write_text(json.dumps(hints))
            restore = worker['recognize_page'](directory, image, Detector(), Reader(), None, executor, None,
                                               'cpu', False, time.monotonic(), {}, make_patches=False)
            initial, = json.loads((directory/'state.json').read_text())['page']['blocks']
            restore(directory, time.monotonic(), {})
            block, = json.loads((directory/'state.json').read_text())['page']['blocks']
        self.assertEqual(block['id'], 't30_35_150_75')
        self.assertEqual(block['text'], text)
        self.assertEqual(block['layoutBounds'], dict(x=150, y=218.75, width=600, height=250))
        self.assertEqual(block['bounds'], initial['bounds'])
        patch = decode(block['replacementPNG'])
        x, y = round(block['bounds']['x']*.2), round(block['bounds']['y']*.16)
        h, w = patch.shape[:2]
        repaired = image.copy()
        opaque = patch[:, :, 3] == 255
        repaired[y:y+h, x:x+w][opaque] = patch[:, :, :3][opaque]
        self.assertTrue(np.all(repaired == 255))

    def test_caption_edge_repair_rejects_unconfirmed_rules_and_nearby_borders(self):
        box = [30, 35, 150, 75]
        mask = np.zeros((160, 200), np.uint8)
        def candidate(image, text='一緒だよ', confirmation='一緒だよ'):
            _, labels, stats, _ = cv2.connectedComponentsWithStats((image[:, :, 0] < 215).astype(np.uint8))
            hints = [dict(text=confirmation, confidence=.98, box=box)]
            return worker['caption_edge_ink'](image, box, text, hints, 25, mask, labels, stats)
        image = np.full((*mask.shape, 3), 255, np.uint8)
        image[55:58, 30:58] = 0
        self.assertEqual(candidate(image, confirmation='緒だよ'), (box, []))
        self.assertEqual(candidate(image, '大丈夫だ', '大丈夫だ'), (box, []))
        image[:, 28] = 0  # A separate rule in the proposed margin.
        self.assertEqual(candidate(image), (box, []))
        image[55:58, :30] = 0  # The stroke itself continues beyond the crop.
        self.assertEqual(candidate(image), (box, []))

    def test_tiny_caption_padding_does_not_block_text_and_duplicate_ids_count_once(self):
        class Reader:
            def read(self, images):
                return ['みんな'] * len(images)

        for bottom in (23, 29):
            # The second variant overlaps even the tight rectangle; the actual
            # strokes still end two pixels above the upper edge of the patch.
            with self.subTest(bottom=bottom), tempfile.TemporaryDirectory() as folder, ThreadPoolExecutor(1) as executor:
                directory = Path(folder)
                mask = np.zeros((180, 220), np.uint8)
                for x in (40, 65, 90):
                    mask[35:65, x:x+5] = 255
                mask[19:23, 65:79] = 255
                image = np.full((*mask.shape, 3), 255, np.uint8)
                image[mask > 0] = 0
                body = SimpleNamespace(xyxy=[30, 30, 120, 70], font_size=25, language='ja')
                small = SimpleNamespace(xyxy=[65, 19, 79, bottom], font_size=5, language='ja')
                class Detector:
                    def __call__(self, _):
                        return mask, mask, [body, small, small]
                plan = worker['recognize_page'](directory, image, Detector(), Reader(), None, executor, None,
                                                'cpu', False, time.monotonic(), {}, make_patches=False)
                def check(page):
                    self.assertEqual(page['skippedCount'], 1)
                    self.assertEqual([b['id'] for b in page['skippedBlocks']], [f't61_15_83_{bottom+4}'])
                    self.assertEqual([b['text'] for b in page['blocks']], ['みんな'])
                check(json.loads((directory/'state.json').read_text())['page'])
                plan(directory, time.monotonic(), {})
                check(json.loads((directory/'text.json').read_text()))
                page = json.loads((directory/'state.json').read_text())['page']
                check(page)
                self.assertTrue(page['blocks'][0]['replacementAllowed'])
                self.assertEqual(decode(page['blocks'][0]['replacementPNG'])[15, 16, 3], 255)

    def test_skipped_count_excludes_repeated_and_already_read_ids(self):
        known = dict(id='read', text='今日は', textStyle=None, bounds=dict(x=0, y=0, width=50, height=50))
        missed = dict(id='missed', text='', textStyle=None, readingOrder=1)
        with tempfile.TemporaryDirectory() as folder:
            directory = Path(folder)
            worker['finish_page'](directory, [known], 4, {}, time.monotonic(), make_patches=False,
                                  skipped_blocks=[missed, dict(missed, readingOrder=2), dict(known, text='')])
            page = json.loads((directory/'state.json').read_text())['page']
            self.assertEqual(page['skippedBlocks'], [missed])
            self.assertEqual(page['skippedCount'], 2, 'one editable region plus one omission without a box')

    def test_matching_colour_frame_rule_is_not_a_stroke_or_ruby(self):
        image = np.full((220, 160, 3), 255, np.uint8)
        mask = np.zeros(image.shape[:2], np.uint8)
        for y in range(45, 170, 30):
            mask[y:y+17, 75:91] = 255
        image[mask > 0] = (128, 18, 20)
        box = [67, 39, 97, 188]
        for x in (95, 92):
            sample = image.copy()
            sample[:, x:x+2] = (128, 18, 20)
            patch = decode(replacement_patch(sample, mask, box, open_text=True, font_size=25))
            alpha = patch[:, :, 3]
            self.assertFalse(alpha[:, x-67:x-65].any(), 'frame survives even when dilation reaches it')
            self.assertTrue(np.all(alpha[mask[39:188, 67:97] > 0] == 255), 'actual letters are still erased')

    def test_disputed_mark_in_an_overlapping_caption_keeps_its_original_pixels(self):
        image = np.full((180, 220, 3), 255, np.uint8)
        mask = np.zeros(image.shape[:2], np.uint8)
        for x in (40, 65, 90):
            mask[35:65, x:x+5] = 255
        mask[69:73, 72:107] = 255
        image[mask > 0] = 0
        first = SimpleNamespace(xyxy=[30, 30, 120, 70], font_size=25, language='ja')
        second = SimpleNamespace(xyxy=[70, 67, 110, 76], font_size=12, language='ja')
        class Detector:
            def __call__(self, _):
                return mask, mask, [first, second]
        class Reader:
            def read(self, images):
                return ['みんな' if crop.width >= 60 else 'あ' if np.median(np.asarray(crop)) < 128 else 'ー'
                        for crop in images]
        with tempfile.TemporaryDirectory() as folder, ThreadPoolExecutor(1) as executor:
            directory = Path(folder)
            worker['recognize_page'](directory, image, Detector(), Reader(), None, executor, None,
                                     'cpu', False, time.monotonic(), {})
            page = json.loads((directory/'state.json').read_text())['page']
        self.assertEqual([b['text'] for b in page['blocks']], ['みんな'])
        self.assertEqual([b['text'] for b in page['skippedBlocks']], [''])
        self.assertFalse(page['blocks'][0]['replacementAllowed'])
        self.assertIsNone(page['blocks'][0]['replacementPNG'])

    def test_connected_balloons_start_with_the_only_occupied_lobe(self):
        mask = np.zeros((260, 320), np.uint8)
        mask[30:210, 26:126] = mask[30:210, 190:290] = 1
        mask[95:113, 120:196] = 1
        _, labels, stats, _ = cv2.connectedComponentsWithStats(mask)
        for x in (44, 208):
            boxes = worker['layout_boxes'](labels, stats, 1, [x, 42, x+66, 195], 25)
            self.assertEqual(len(boxes), 2)
            self.assertTrue(boxes[0][0] <= x+33 < boxes[0][2])

    def test_paper_restores_missing_colour_stroke_but_keeps_black_border(self):
        image = np.full((240, 150, 3), 255, np.uint8)
        mask = np.zeros(image.shape[:2], np.uint8)
        for y in (34, 74, 114, 154):
            image[y:y+25, 60:86] = (161, 45, 23)
            if y > 34:
                mask[y:y+25, 60:86] = 255
        image[192:195, 30:60] = 0
        def fail(*_):
            self.fail('solid paper does not need a neural repair')
        patch = decode(replacement_patch(image, mask, [30, 15, 110, 205], open_text=True, restorer=fail,
                                          font_size=50))
        self.assertTrue(np.all(patch[30, 40] == 255))
        self.assertEqual(patch[178, 10, 3], 0)

    def test_coloured_dialogue_includes_ruby_but_never_the_dark_panel_edge(self):
        for tone in [(30, 60, 195), (201, 65, 16), (37, 180, 25)]:
            with self.subTest(tone=tone):
                image = np.full((180, 130, 3), 22, np.uint8)
                mask = np.zeros(image.shape[:2], np.uint8)
                for y in (36, 74, 112):
                    cv2.rectangle(image, (53, y-4), (77, y+26), (255, 255, 255), -1)
                    image[y:y+23, 57:74] = tone
                    mask[y:y+23, 57:74] = 255
                    cv2.circle(image, (82, y+6), 7, (255, 255, 255), -1)
                    cv2.circle(image, (82, y+6), 3, tone, -1)
                box = [40, 20, 100, 154]
                patch = decode(replacement_patch(image, mask, box, open_text=True, font_size=34,
                                                  restorer=lambda crop, holes: np.full_like(crop, 22)))
                self.assertEqual(patch[22, 42, 3], 255, 'small ruby outside the detector seed')
                self.assertEqual(patch[46, 14, 3], 0, 'dark area between lines')
                self.assertEqual(patch[10, 0, 3], 0)
                self.assertEqual(patch[20, 20, 3], 255)

    def test_coloured_paper_or_plain_fill_does_not_imply_an_outlined_glyph(self):
        mask = np.zeros((100, 60), np.uint8)
        mask[10:90, 20:40] = 255
        paper = np.full((100, 60, 3), (195, 61, 26), np.uint8)
        detect = worker['outlined_ink']
        self.assertIsNone(detect(paper, mask))
        paper[mask == 0] = 26
        self.assertIsNone(detect(paper, mask))
        paper[mask == 0] = 252
        self.assertTrue(np.array_equal(detect(paper, mask), mask > 0))

    def test_glyph_touching_frame_gets_same_safe_interior_for_layout_and_erase(self):
        mask = np.zeros((150, 150), np.uint8)
        cv2.ellipse(mask, (75, 75), (50, 55), 0, 0, 360, 1, -1)
        original = mask.copy()
        mask[38:112, 65:85] = 0
        mask[19:40, 73:75] = 0  # narrow bridge to the rim
        _, labels, stats, _ = cv2.connectedComponentsWithStats(mask)
        rect = worker['layout_boxes'](labels, stats, 1, [57, 32, 93, 118], 30)[0]
        self.assertTrue(rect[0] < 75 < rect[2])
        self.assertGreater(rect[2]-rect[0], 20)
        self.assertTrue(original[rect[1]:rect[3], rect[0]:rect[2]].all())
        (x, y, w, h), safe = worker['bubble_fill_region'](labels, stats, 1)
        self.assertTrue(safe[75-y, 75-x])
        self.assertFalse(safe[0, 74-x])
        self.assertFalse(np.any(safe > original[y:y+h, x:x+w]))
        # A broad opening is outside the balloon and must stay outside.
        mask[18:60, 61:89] = 0
        _, labels, stats, _ = cv2.connectedComponentsWithStats(mask)
        (x, y, _, _), safe = worker['bubble_fill_region'](labels, stats, 1)
        self.assertFalse(safe[75-y, 75-x])

    def test_balloon_neck_does_not_replace_two_tall_lobes_with_one_horizontal_strip(self):
        mask = np.zeros((190, 210), np.uint8)
        cv2.ellipse(mask, (65, 110), (50, 70), 0, 0, 360, 1, -1)
        cv2.ellipse(mask, (145, 80), (42, 61), 0, 0, 360, 1, -1)
        _, labels, stats, _ = cv2.connectedComponentsWithStats(mask)
        regions = worker['layout_boxes'](labels, stats, 1, [25, 30, 165, 170], 21)
        self.assertEqual(len(regions), 2)
        self.assertGreater(regions[0][0], regions[1][0])
        for x, y, r, t in regions:
            self.assertTrue(mask[y:t, x:r].all())
            self.assertGreater(t-y, r-x)

    def test_off_centre_background_never_moves_the_word_onto_adjacent_art(self):
        mask = np.zeros((210, 350), np.uint8)
        mask[14:75, 15:335] = 1
        mask[14:188, 270:335] = 1
        _, labels, stats, _ = cv2.connectedComponentsWithStats(mask)
        boxes = worker['layout_boxes'](labels, stats, 1, [220, 15, 335, 184], 32)
        for x, y, r, t in boxes:
            self.assertGreaterEqual(x, 220)
            self.assertTrue(mask[y:t, x:r].all())

    def test_screentone_is_not_whitened_like_a_flat_balloon(self):
        mask = np.zeros((146, 150), np.uint8)
        mask[10:-10, 10:-10] = 1
        for y in range(16, 130, 7):
            for x in range(16, 134, 7):
                mask[y:y+2, x:x+2] = 0
        _, labels, stats, _ = cv2.connectedComponentsWithStats(mask)
        region = worker['bubble_fill_region'](labels, stats, 1)
        self.assertFalse(region[1].any())
        source = cv2.cvtColor(mask*255, cv2.COLOR_GRAY2BGR)
        text = np.zeros_like(mask)
        text[20:100, 80:90] = 255
        self.assertIsNone(replacement_patch(source, text, [30, 15, 130, 120], bubble_region=region, font_size=25))

    def test_large_decorative_text_on_artwork_is_preserved_at_both_capture_scales(self):
        yy, xx = np.indices((600, 800))
        base = np.where((xx+yy)%12 < 6, 90, 220).astype(np.uint8)
        image = np.repeat(base[:, :, None], 3, axis=2)
        mask = np.zeros(base.shape, np.uint8); mask[250:310, 350:380] = 255
        for scale in (1, 2):
            full = cv2.resize(image, None, fx=scale, fy=scale, interpolation=cv2.INTER_NEAREST)
            holes = cv2.resize(mask, None, fx=scale, fy=scale, interpolation=cv2.INTER_NEAREST)
            def unexpected_repair(*args):
                self.fail('unverifiable decorative lettering must keep the original artwork')
            self.assertIsNone(replacement_patch(full, holes, [v*scale for v in [330, 230, 400, 330]],
                                               open_text=True, font_size=40*scale, restorer=unexpected_repair))

    @staticmethod
    def vertical_fold():
        # Offset the fold from the centre of the page. Its position must
        # come from the paper, not from any particular reader window size.
        paper = np.full((300, 225, 3), 255, np.uint8)
        profile = [253, 250, 246, 240, 232, 218, 202, 193, 210, 228, 239, 246, 250, 253]
        paper[:, 76:90] = np.array(profile, np.uint8)[:, None]
        image = paper.copy()
        mask = np.zeros(image.shape[:2], np.uint8)
        for y in (58, 103, 148, 193):
            mask[y:y+6, 59:94] = mask[y:y+30, 68:75] = 255
            image[y-1, 59:94] -= 13  # A faint fringe outside the detector.
        image[mask > 0] = 4
        return paper, image, mask, [45, 33, 109, 248]

    def test_vertical_fold_is_reconstructed_only_under_confirmed_ink(self):
        paper, image, mask, box = self.vertical_fold()
        x, y, r, t = box
        self.assertIsNone(worker['surrounding_flat_color'](image, box, mask[y:t, x:r]))
        def unexpected(*args):
            self.fail('matching paper profiles must not need a neural repair')
        patch = decode(replacement_patch(image, mask, box, open_text=True, font_size=45, restorer=unexpected))
        alpha = patch[:, :, 3] > 0
        strokes = np.any(image[y:t, x:r] != paper[y:t, x:r], axis=2)
        self.assertTrue(np.array_equal(alpha, cv2.dilate(strokes.astype(np.uint8), np.ones((5, 5))) > 0))
        self.assertFalse(alpha[80, 83-x], 'unprinted fold between glyphs stays transparent')
        result = image.copy()
        result[y:t, x:r][alpha] = patch[:, :, :3][alpha]
        np.testing.assert_array_equal(result, paper)

    def test_vertical_fold_rejects_panel_rules_drift_and_unverified_ink(self):
        for case in ('moving', 'sharp', 'crossing', 'missing'):
            with self.subTest(case=case):
                _, image, mask, box = self.vertical_fold()
                if case == 'moving':
                    image[248:] = np.roll(image[248:], shift=2, axis=1)
                elif case == 'sharp':
                    image[:, 78:88] = 200
                elif case == 'crossing':
                    image[141:143] = 0
                else:
                    mask[58:90] = 0
                self.assertIsNone(replacement_patch(image, mask, box, open_text=True, font_size=45))

    def test_open_text_repair_preserves_unmasked_line_running_through_its_margin(self):
        yy, xx = np.indices((120, 160))
        values = np.where((xx+yy)%4 < 2, 190, 230).astype(np.uint8)
        image = np.repeat(values[:, :, None], 3, axis=2)
        image[15:100, 53:56] = 0
        image[40:61, 60:67] = 0
        mask = np.zeros(values.shape, np.uint8); mask[39:62, 59:68] = 255
        patch = decode(replacement_patch(image, mask, [45, 30, 76, 75], open_text=True,
                                        font_size=24, restorer=lambda crop, holes: np.full_like(crop, 225)))
        result = image.copy(); alpha = patch[:, :, 3] > 0
        result[30:75, 45:76][alpha] = patch[:, :, :3][alpha]
        self.assertTrue(np.array_equal(result[:, 53:56], image[:, 53:56]))
        self.assertTrue(np.all(result[42:59, 61:66] == 225))

    def test_dark_caption_recovers_gray_strokes_and_missing_dot_without_erasing_panel_border(self):
        image = np.full((128, 100, 3), 14, np.uint8)
        mask = np.zeros((128, 100), np.uint8)
        for y in (24, 45, 66):
            cv2.rectangle(image, (43, y), (53, y+12), (105, 105, 105), -1)
            cv2.rectangle(mask, (42, y-1), (54, y+13), 255, -1)
        cv2.circle(image, (49, 84), 2, (220, 220, 220), -1)
        image[10:110, 70:72] = 255
        def unexpected_repair(*args):
            self.fail('uniform dark lettering must use its actual background color')
        patch = decode(replacement_patch(image, mask, [20, 10, 72, 110], open_text=True,
                                        font_size=20, restorer=unexpected_repair))
        result = image.copy()
        alpha = patch[:, :, 3] > 0
        result[10:110, 20:72][alpha] = patch[:, :, :3][alpha]
        self.assertTrue(np.all(result[21:89, 40:57] == 14))
        self.assertTrue(np.array_equal(result[:, 70:], image[:, 70:]))

    def test_balloon_fill_clips_to_its_inset_boundary(self):
        image = np.full((120, 160, 3), 120, np.uint8)
        cv2.ellipse(image, (80, 60), (64, 48), 0, 0, 360, (0, 0, 0), -1)
        cv2.ellipse(image, (80, 60), (61, 45), 0, 0, 360, (248, 248, 248), -1)
        for y in (40, 58):
            cv2.rectangle(image, (72, y), (79, y+9), (0, 0, 0), -1)
        gray = cv2.cvtColor(image, cv2.COLOR_BGR2GRAY)
        labels, stats, _ = worker['bubble_regions'](gray)
        region = worker['bubble_fill_region'](labels, stats, int(labels[75, 80]))
        mask = np.zeros(gray.shape, np.uint8)
        mask[36:72, 69:83] = 255
        mask[50:57, 14:24] = 255  # A bad detector edge touches the outline.
        patch = decode(replacement_patch(image, mask, [10, 10, 150, 110], font_size=16,
                                        bubble_region=region))
        result = image.copy()
        alpha = patch[:, :, 3] > 0
        result[10:110, 10:150][alpha] = patch[:, :, :3][alpha]
        self.assertTrue(np.all(result[40:68, 72:80] == 248))
        (x, y, w, h), safe = region
        allowed = np.zeros(gray.shape, bool); allowed[y:y+h, x:x+w] = safe > 0
        self.assertTrue(np.array_equal(result[~allowed], image[~allowed]))

    def test_solid_glyph_background_between_two_rules_skips_neural_repair(self):
        image = np.full((180, 130, 3), (248, 246, 243), np.uint8)
        mask = np.zeros(image.shape[:2], np.uint8)
        box = [40, 20, 88, 158]
        image[:, 38:40] = image[:, 88:90] = 0
        for y in (35, 63, 91, 119):
            image[y:y+16, 56:71] = 0
            mask[y:y+16, 56:71] = 255
        self.assertIsNone(worker['surrounding_flat_color'](image, box, mask[20:158, 40:88]))
        def unexpected(*args):
            self.fail('a complete solid perimeter should not load the neural model')
        patch = decode(replacement_patch(image, mask, box, open_text=True, font_size=20, restorer=unexpected))
        alpha = patch[:, :, 3] > 0
        self.assertTrue(alpha[mask[20:158, 40:88] > 0].all())
        self.assertTrue(np.all(patch[:, :, :3][alpha] == (248, 246, 243)))
        self.assertFalse(alpha[:, :6].any() or alpha[:, -6:].any())

    def test_repair_ring_rejects_a_single_mark_even_beyond_the_crop(self):
        image = np.full((100, 120, 3), 248, np.uint8)
        mask = np.zeros((50, 60), np.uint8)
        mask[5:20, :15] = mask[32:40, 40:50] = 255
        box = [30, 20, 90, 70]
        ring = worker['flat_repair_ring']
        self.assertTrue(np.all(ring(image, box, mask) == 248))
        for y, x in ((30, 29), (55, 82)):
            sample = image.copy()
            sample[y, x] = 90
            self.assertIsNone(ring(sample, box, mask))
        self.assertIsNone(ring(image, [0, 20, 60, 70], mask))

    def test_textured_repair_masks_neighboring_words_without_pasting_over_them(self):
        values = np.tile(np.arange(160, dtype=np.uint8)+60, (120, 1))
        image = np.repeat(values[:, :, None], 3, axis=2)
        mask = np.zeros(values.shape, np.uint8)
        image[40:65, 50:60] = 0; mask[39:66, 49:61] = 255
        image[40:65, 90:100] = 0; mask[39:66, 89:101] = 255
        calls = []
        def restore(crop, holes):
            calls.append(holes.copy())
            # Context starts at x=8, y=0 for this box and 36px padding.
            self.assertTrue(np.all(holes[40:65, 82:92] > 0))
            return crop
        patch = decode(replacement_patch(image, mask, [44, 30, 68, 75], open_text=True,
                                        font_size=18, restorer=restore))
        self.assertEqual(len(calls), 1)
        self.assertEqual(patch.shape[:2], (45, 24))

    def test_shaded_background_and_artwork_outside_glyphs_are_preserved(self):
        image = np.full((100, 140, 3), 210, np.uint8)
        cv2.rectangle(image, (2, 2), (137, 97), (0, 0, 0), 2)
        mask = np.zeros((100, 140), np.uint8)
        for y in (30, 50, 70):
            cv2.rectangle(image, (45, y), (85, y+4), (0, 0, 0), -1)
            cv2.rectangle(mask, (44, y-1), (86, y+5), 255, -1)
        patch = decode(replacement_patch(image, mask, [20, 15, 120, 90]))
        alpha = patch[:, :, 3]
        self.assertTrue(np.array_equal(alpha, mask[15:90, 20:120]))
        self.assertGreater(np.mean(patch[:, :, :3][alpha > 0]), 190)
        self.assertTrue(np.all(patch[:, :, :3][alpha == 0] == 0))
        result = image.copy()
        result[15:90, 20:120][alpha > 0] = patch[:, :, :3][alpha > 0]
        self.assertTrue(np.array_equal(result[mask == 0], image[mask == 0]))

    def test_punctuation_missed_by_neural_mask_is_erased(self):
        image = np.full((80, 80, 3), 228, np.uint8)
        cv2.circle(image, (40, 40), 3, (0, 0, 0), 1)
        ink = (cv2.cvtColor(image, cv2.COLOR_BGR2GRAY) < 215).astype(np.uint8)
        _, labels, _, _ = cv2.connectedComponentsWithStats(ink, connectivity=8)
        patch = decode(replacement_patch(image, np.zeros_like(ink), [20, 20, 60, 60], labels, [1]))
        self.assertGreater(patch[:, :, 3].sum(), 0)
        self.assertGreater(np.mean(patch[:, :, :3][patch[:, :, 3] > 0]), 200)

    def test_empty_mask_does_not_produce_an_erasure_layer(self):
        image = np.full((40, 40, 3), 228, np.uint8)
        self.assertIsNone(replacement_patch(image, np.zeros((40, 40), np.uint8), [2, 2, 38, 38]))

    def small_caption(self):
        image = np.full((60, 100, 3), 254, np.uint8)
        mask = np.zeros((60, 100), np.uint8)
        mask[20:40, 20:80] = 255
        for x in range(23, 79, 7):
            cv2.rectangle(image, (x, 23), (x+3, 36), (0, 0, 0), -1)
        return image, mask, [20, 20, 80, 40]

    def test_small_flat_caption_does_not_require_a_solid_erasure_or_neural_repair(self):
        image, mask, box = self.small_caption()
        self.assertIsNone(replacement_patch(image, mask, box, open_text=True))
        def unexpected_repair(*args):
            self.fail('verified flat caption must not run neural inpainting')
        patch = decode(replacement_patch(image, mask, box, open_text=True,
                                        restorer=unexpected_repair, font_size=12))
        alpha = patch[:, :, 3] > 0
        self.assertLessEqual(np.mean(alpha), .95)
        result = image.copy()
        result[20:40, 20:80][alpha] = patch[:, :, :3][alpha]
        self.assertFalse(np.any(result[20:40, 20:80] < 190))
        self.assertTrue(np.array_equal(result[mask == 0], image[mask == 0]))
        self.assertIsNone(replacement_patch(image, mask, box, open_text=True, font_size=24))

    def test_small_caption_fallback_rejects_diagonal_and_mismatching_backgrounds(self):
        image, mask, box = self.small_caption()
        cv2.line(image, (10, 10), (90, 50), (0, 0, 0), 3)
        self.assertIsNone(replacement_patch(image, mask, box, open_text=True, font_size=12))
        image, mask, box = self.small_caption()
        crop = image[20:40, 20:80]
        crop[np.all(crop > 200, axis=2)] = 220
        self.assertIsNone(replacement_patch(image, mask, box, open_text=True, font_size=12))

    def test_small_caption_keeps_neighboring_ink_outside_its_patch(self):
        image, mask, box = self.small_caption()
        cv2.rectangle(image, (80, 23), (84, 36), (0, 0, 0), -1)
        patch = decode(replacement_patch(image, mask, box, open_text=True, font_size=12))
        alpha = patch[:, :, 3] > 0
        result = image.copy()
        result[20:40, 20:80][alpha] = patch[:, :, :3][alpha]
        self.assertEqual(patch.shape[:2], (20, 60))
        self.assertTrue(np.array_equal(result[:, 80:], image[:, 80:]))


class RecognitionTests(unittest.TestCase):
    def test_two_title_halves_need_shared_coloured_strokes_at_the_seam(self):
        first = SimpleNamespace(xyxy=[10, 20, 70, 180], vertical=True, lines=[[]], font_size=56, language='ja')
        last = SimpleNamespace(xyxy=[12, 170, 72, 335], vertical=True, lines=[[]], font_size=56, language='unknown')
        image = np.full((380, 120, 3), 40, np.uint8)
        mask = np.zeros(image.shape[:2], np.uint8)
        mask[45:315, 25:50] = 255
        image[mask > 0] = (205, 71, 18)
        join = worker['join_display_lettering']
        title = join(image, mask, [first, last])
        self.assertEqual([b.xyxy for b in title], [[10, 20, 72, 335]])
        self.assertTrue(title[0].display_ink)
        self.assertEqual(title[0].language, 'ja')
        image[170:180] = 40
        self.assertEqual(join(image, mask, [first, last]), [first, last])

    def test_colour_stroke_continuing_beyond_the_mask_is_not_a_lone_glyph(self):
        image = np.full((100, 100, 3), 245, np.uint8)
        mask = np.zeros((100, 100), np.uint8)
        mask[36:64, 46:54] = 255
        image[mask > 0] = (20, 40, 198)
        box = [30, 30, 70, 70]
        self.assertFalse(worker['clipped_stroke'](image, mask, box))
        image[10:36, 46:54] = (20, 40, 198)
        self.assertTrue(worker['clipped_stroke'](image, mask, box))

    def test_aligned_weak_script_evidence_allows_reader_kanji_only_for_a_matching_unknown(self):
        unknown = SimpleNamespace(xyxy=[10, 10, 100, 35], language='unknown')
        neighbor = SimpleNamespace(xyxy=[5, 5, 250, 105], language='unknown')
        hint = dict(text='高枝生', box=[11, 10, 100, 34], confidence=.3)
        result = worker['supplement_candidates']([unknown, neighbor], [hint])
        self.assertEqual([b.language for b in result], ['ja', 'unknown'])

    def test_fragment_on_suffix_reads_full_line_and_preserves_incomplete_ink(self):
        first = SimpleNamespace(xyxy=[10, 14, 102, 35], language='ja', font_size=22)
        tail = SimpleNamespace(xyxy=[96, 12, 135, 37], language='ja', font_size=22, recovered=True)
        hint = dict(text='今日はお休みです', box=[5, 10, 185, 40], confidence=.99)
        joined = worker['join_caption_prefixes']([tail, first], [hint])
        self.assertEqual([b.xyxy for b in joined], [hint['box']])
        self.assertTrue(joined[0].display_ink)
        hint['box'][2] = 260
        self.assertEqual(worker['join_caption_prefixes']([tail, first], [hint]), [tail, first])

    def test_coloured_islands_recover_a_full_heading_but_not_a_neighbour(self):
        img = np.full((260, 180, 3), (217, 198, 51), np.uint8)
        raw = np.zeros(img.shape[:2], np.uint8)
        pieces = []
        for y in range(30, 191, 32):
            cv2.circle(img, (60, y), 13, (19, 57, 206), 5)
            cv2.circle(img, (128, y), 13, (19, 57, 206), 5)
            if len(pieces) < 2:
                cv2.circle(raw, (60, y), 13, 255, 5)
                pieces.append(SimpleNamespace(xyxy=[43, y-17, 78, y+18], language='unknown', recovered=True))
        group = worker['join_display_lettering']
        merged = group(img, raw, pieces)
        self.assertEqual(len(merged), 1)
        self.assertTrue(merged[0].vertical and merged[0].display_ink)
        x, y, r, t = merged[0].xyxy
        self.assertTrue(40 < x < 50 and 70 < r < 85 and y < 20 and t > 200)
        # Real text on the extension takes precedence over the colour cue.
        other = SimpleNamespace(xyxy=[42, 130, 82, 186], language='ja')
        self.assertEqual(group(img, raw, pieces+[other]), pieces+[other])
        self.assertEqual(group(img, raw, pieces[:1]), pieces[:1])
        pieces[0].language = 'ja'
        self.assertEqual(group(img, raw, pieces), pieces)

    def test_horizontal_badge_and_flat_background_are_distinct(self):
        img = np.full((128, 210, 3), (34, 26, 10), np.uint8)
        raw = np.zeros(img.shape[:2], np.uint8)
        pieces = []
        for x in (80, 112):
            raw[45:85, x:x+21] = 255
            pieces.append(SimpleNamespace(xyxy=[x, 45, x+21, 85], language='unknown', recovered=True))
        img[raw > 0] = (70, 230, 210)
        group = worker['join_display_lettering']
        self.assertEqual(len(group(img, raw, pieces)), 2, 'solid bands are not a heading')
        img[55:73, 88:95] = img[55:73, 120:127] = img[0, 0]
        merged = group(img, raw, pieces)
        self.assertEqual(len(merged), 1)
        self.assertFalse(merged[0].vertical)
        self.assertTrue(merged[0].display_ink)

        class Detector:
            def __call__(self, image):
                return raw, raw, []

        class Reader:
            def read(self, images):
                return [reading]*len(images)

            def __call__(self, image):
                return reading

        for reading in ('13', '空へ'):
            with self.subTest(reading=reading), tempfile.TemporaryDirectory() as folder, \
                    patch.dict(worker, recover_candidates=lambda *args: pieces, separate_caption_lines=lambda found: found):
                directory = Path(folder)
                jobs = {}
                worker['recognize_page'](directory, img, Detector(), Reader(), None, None, lambda *args: raw,
                                         'cpu', False, time.monotonic(), jobs)
                page = json.loads((directory/'state.json').read_text())['page']
                self.assertEqual(page['skippedCount'], 0)
                self.assertEqual([b['text'] for b in page['blocks']], [] if reading.isdecimal() else [reading])
                self.assertEqual(jobs, {}, 'partial segmentation must not erase a complete graphic')

    def test_overlapping_header_prefix_needs_single_independent_full_line(self):
        head = SimpleNamespace(xyxy=[10, 20, 90, 50], language='ja', font_size=25, recovered=True)
        main = SimpleNamespace(xyxy=[60, 20, 350, 50], language='ja', font_size=25)
        hint = dict(text='今日の天気は晴れです', box=[8, 19, 352, 51], confidence=.99)
        join = worker['join_caption_prefixes']
        self.assertEqual(join([head, main], []), [head, main])
        self.assertEqual(join([head, main], [dict(hint, confidence=.45)]), [head, main])
        self.assertEqual([b.xyxy for b in join([head, main], [hint])], [hint['box']])
        main.xyxy[0] = 95
        self.assertEqual(join([head, main], [hint]), [head, main])

    def test_isolated_vowel_marks_are_editable_but_never_sent_for_translation(self):
        crop = np.zeros((12, 12, 3), np.uint8)
        for value in ('ー', 'ｰ', 'ー ー'):
            self.assertFalse(worker['japanese_text'](value, {'ja'}))
            self.assertFalse(worker['punctuation_only'](value))
            self.assertEqual(worker['recognize_text'](None, crop, {'ja'}, 10, value), value)
        for value in ('あ', '一', 'えー', 'キー'):
            self.assertTrue(worker['japanese_text'](value, {'ja'}))

    def test_isolated_unstable_glyph_keeps_text_but_cannot_erase_artwork(self):
        image = np.zeros((50, 80, 3), dtype=np.uint8)
        image[:, :40] = 255
        a, b = dict(id='left', text='せ'), dict(id='right', text='あ')
        def check(_ocr, crops):
            self.assertEqual([np.mean(crop) for crop in crops], [0, 255])
            return ['ロ', 'あ']
        with patch.dict(worker, recognize_crops=check):
            protected = worker['check_isolated_glyphs'](None, image, [(a, (0, 0, 40, 50)), (b, (40, 0, 80, 50))])
        self.assertEqual(protected, {'left', 'right'})
        self.assertEqual(a['text'], 'せ')
        self.assertEqual(a['uncertainFragments'], ['せ'])
        self.assertNotIn('uncertainFragments', b)

    def test_parallel_detector_waits_for_complete_hints_and_cancel_does_not_hang(self):
        with tempfile.TemporaryDirectory() as folder:
            directory = Path(folder)
            def publish():
                time.sleep(.03)
                temporary = directory / 'hints.tmp'
                temporary.write_text('[{"text":"おはよう","confidence":0.9,"box":[10,10,40,60]}]')
                temporary.replace(directory / 'hints.json')
            thread = threading.Thread(target=publish); thread.start()
            self.assertEqual(worker['read_hints'](directory, True)[0]['text'], 'おはよう')
            thread.join()
            (directory / 'hints.json').unlink()
            (directory / 'cancel').touch()
            self.assertIsNone(worker['read_hints'](directory, True))

    def test_batches_preserve_ids_and_stop_before_returning_cancelled_results(self):
        batches = []
        original = worker['recognize_crops']
        def recognize(ocr, crops):
            batches.append(len(crops))
            return ['あ' + str(int(crop[0, 0, 0])) for crop in crops]
        worker['recognize_crops'] = recognize
        image = np.zeros((60, 20, 3), np.uint8)
        for index in range(3):
            image[index*20:(index+1)*20] = index
        boxes = [(index+1, [0, index*20, 20, (index+1)*20]) for index in range(3)]
        try:
            with tempfile.TemporaryDirectory() as folder:
                directory = Path(folder)
                values = list(worker['recognized_boxes'](None, image, boxes, {1: {'ja'}, 2: {'ja'}, 3: {'ja'}},
                                                       {1: 10, 2: 10, 3: 10}, directory, 2))
                self.assertEqual(batches, [2, 1])
                self.assertEqual([(v[0], v[1], v[3]) for v in values], [(0, 1, 'あ0'), (1, 2, 'あ1'), (2, 3, 'あ2')])
                stream = worker['recognized_boxes'](None, image, boxes, {1: {'ja'}, 2: {'ja'}, 3: {'ja'}},
                                                    {1: 10, 2: 10, 3: 10}, directory, 2)
                self.assertEqual(next(stream)[1], 1)
                (directory / 'cancel').touch()
                self.assertEqual(list(stream), [])
        finally:
            worker['recognize_crops'] = original

    def test_incomplete_batch_fails_instead_of_silently_losing_bubbles(self):
        original = worker['recognize_crops']
        worker['recognize_crops'] = lambda ocr, crops: []
        try:
            with tempfile.TemporaryDirectory() as folder, self.assertRaises(ValueError):
                list(worker['recognized_boxes'](None, np.zeros((20, 20, 3), np.uint8), [(1, [0, 0, 20, 20])],
                                               {1: {'ja'}}, {1: 10}, Path(folder), 8))
        finally:
            worker['recognize_crops'] = original

    def test_system_ocr_recovers_unknown_japanese_without_duplicate_boxes(self):
        block = SimpleNamespace(xyxy=[10, 10, 100, 50], font_size=20, language='unknown')
        hints = [{'box': [12, 12, 98, 48], 'text': 'おはよう', 'confidence': .9},
                 {'box': [200, 200, 260, 240], 'text': 'またね', 'confidence': .9},
                 {'box': [300, 300, 360, 340], 'text': 'あ', 'confidence': .4}]
        result = worker['supplement_candidates']([block], hints)
        self.assertEqual(len(result), 2)
        self.assertTrue(all(b.language == 'ja' for b in result))

    def test_short_japanese_dialogue_overrides_an_english_label_when_independently_confirmed(self):
        labels = np.ones((100, 120), np.int32)
        stats = np.array([[0, 0, 0, 0, 0], [0, 0, 120, 100, 12000]], np.int32)
        for text in ['え？', 'はい', 'ホント？']:
            with self.subTest(text=text):
                block = SimpleNamespace(xyxy=[20, 20, 60, 80], font_size=16, language='eng')
                hints = [{'box': [20, 20, 60, 80], 'text': text, 'confidence': .95}]
                result = worker['supplement_candidates']([block], hints)
                groups, _, languages = worker['group_candidates'](result, labels, stats, {0, 1})
                self.assertEqual(len(result), 1)
                self.assertEqual(len(groups), 1)
                self.assertEqual(list(languages.values()), [{'ja'}])

    def test_partial_japanese_hint_uses_its_own_crop_inside_a_larger_english_detection(self):
        block = SimpleNamespace(xyxy=[10, 10, 110, 90], font_size=16, language='eng')
        box = [70, 20, 100, 70]
        result = worker['supplement_candidates']([block], [{'box': box, 'text': 'はい', 'confidence': .95}])
        self.assertEqual([(b.xyxy, b.language) for b in result], [(block.xyxy, 'eng'), (box, 'ja')])

    def test_weak_short_japanese_or_english_controls_do_not_override_an_english_detection(self):
        for text, confidence in [('え？', .7), ('はい', .3), ('NEXT', .99)]:
            with self.subTest(text=text):
                block = SimpleNamespace(xyxy=[20, 20, 60, 80], font_size=16, language='eng')
                result = worker['supplement_candidates']([block],
                    [{'box': block.xyxy, 'text': text, 'confidence': confidence}])
                self.assertEqual(len(result), 1)
                self.assertEqual(block.language, 'eng')

    def test_open_bubble_is_kept_for_ocr_and_english_controls_are_excluded(self):
        labels = np.ones((100, 120), np.int32)
        stats = np.array([[0, 0, 0, 0, 0], [0, 0, 120, 100, 12000]], np.int32)
        blocks = [SimpleNamespace(xyxy=[20, 20, 50, 80], font_size=12, language='ja'),
                  SimpleNamespace(xyxy=[60, 20, 100, 40], font_size=12, language='eng')]
        groups, _, languages = worker['group_candidates'](blocks, labels, stats, {0, 1})
        self.assertEqual(len(groups), 1)
        self.assertLess(next(iter(groups)), 0)
        self.assertEqual(next(iter(languages.values())), {'ja'})

    def test_closed_bubble_lines_merge_without_inflating_total(self):
        labels = np.ones((100, 120), np.int32)
        labels[10:90, 10:110] = 2
        stats = np.array([[0, 0, 0, 0, 0], [0, 0, 120, 100, 4000], [10, 10, 100, 80, 8000]], np.int32)
        blocks = [SimpleNamespace(xyxy=box, font_size=12, language='ja')
                  for box in [[25, 25, 45, 75], [65, 25, 85, 75]]]
        groups, _, _ = worker['group_candidates'](blocks, labels, stats, {0, 1})
        self.assertEqual(list(groups), [2])

    def test_leaking_balloons_with_same_interior_keep_separate_text_regions(self):
        gray = np.full((260, 400), 255, np.uint8)
        cv2.rectangle(gray, (10, 10), (390, 250), 0, 2)
        for x in [110, 290]:
            cv2.ellipse(gray, (x, 130), (70, 100), 0, 0, 360, 0, 2)
            cv2.rectangle(gray, (x-77, 119), (x-62, 141), 255, -1)
        blocks = [SimpleNamespace(xyxy=[x-32, 75, x+32, 190], font_size=18, language='ja')
                  for x in [110, 290]]
        labels, stats, exterior = worker['bubble_regions'](gray)
        groups, _, _ = worker['group_candidates'](blocks, labels, stats, exterior)
        self.assertEqual(labels[110, 110], labels[110, 290], 'the broken outlines share white pixels')
        self.assertEqual(len(groups), 2)
        self.assertTrue(all(key < 0 for key in groups), 'each ambiguous interior uses its own erasure geometry')
        left, right = sorted(groups.values())
        self.assertLess(left[2], right[0])

    def test_dense_line_uses_bubble_ring_and_merges_with_other_lines(self):
        labels = np.ones((140, 160), np.int32)
        labels[10:130, 10:150] = 2
        labels[25:50, 25:130] = 0  # Ink fills a tight detector box.
        stats = np.array([[0, 0, 160, 140, 2625], [0, 0, 160, 140, 5600],
                          [10, 10, 140, 120, 14175]], np.int32)
        blocks = [SimpleNamespace(xyxy=box, font_size=20, language='ja')
                  for box in [[25, 25, 130, 50], [25, 75, 130, 100]]]
        groups, _, _ = worker['group_candidates'](blocks, labels, stats, {0, 1})
        self.assertEqual(list(groups), [2])
        self.assertLess(groups[2][1], 25)
        self.assertGreater(groups[2][3], 100)

    def test_kanji_only_dialogue_uses_detector_language_and_empty_text_fails(self):
        accept = worker['japanese_text']
        self.assertTrue(accept('雨', {'ja'}))
        self.assertTrue(accept('おはよう', {'unknown'}))
        self.assertFalse(accept('设置', {'unknown'}))
        self.assertFalse(accept('', {'ja'}))

    def test_page_with_only_open_japanese_lettering_is_retained(self):
        groups = {-1: [10, 10, 60, 90]}
        self.assertEqual(worker['reading_groups'](groups, {-1: 12}), groups)

    def test_gray_bubble_with_small_outline_break_stays_one_region(self):
        gray = np.full((160, 200), 255, np.uint8)
        cv2.rectangle(gray, (20, 20), (180, 140), 208, -1)
        cv2.rectangle(gray, (20, 20), (180, 140), 0, 2)
        gray[19:22, 90] = 208
        labels, stats, exterior = worker['bubble_regions'](gray)
        blocks = [SimpleNamespace(xyxy=box, font_size=15, language='ja')
                  for box in [[40, 40, 80, 120], [120, 40, 160, 120]]]
        groups, _, _ = worker['group_candidates'](blocks, labels, stats, exterior)
        self.assertEqual(len(groups), 1)
        self.assertGreater(next(iter(groups)), 0)

    def test_punctuation_is_preserved_without_counting_as_failed_text(self):
        self.assertTrue(worker['punctuation_only']('……！！'))
        self.assertFalse(worker['punctuation_only'](''))
        self.assertFalse(worker['punctuation_only']('朝！！'))
        self.assertFalse(worker['punctuation_only']('ABC'))
        self.assertFalse(worker['japanese_text']('・…！！', {'ja'}))

    def test_failed_crop_is_retried_once_with_padding(self):
        seen = []
        def recognize(image):
            seen.append(image.size)
            return '' if len(seen) == 1 else 'おはよう'
        text = worker['recognize_text'](recognize, np.full((80, 30, 3), 255, np.uint8), {'ja'}, 20)
        self.assertEqual(text, 'おはよう')
        self.assertEqual(len(seen), 2)
        self.assertGreater(seen[1][0], seen[0][0])

    def test_punctuation_does_not_trigger_an_ocr_retry(self):
        seen = []
        def recognize(image):
            seen.append(image.size)
            return '……！！'
        worker['recognize_text'](recognize, np.full((80, 30, 3), 255, np.uint8), {'ja'}, 20)
        self.assertEqual(len(seen), 1)

    def test_unknown_open_toolbar_text_does_not_become_japanese_hallucinations(self):
        labels = np.ones((100, 120), np.int32)
        stats = np.array([[0, 0, 0, 0, 0], [0, 0, 120, 100, 12000]], np.int32)
        groups, _, _ = worker['group_candidates']([
            SimpleNamespace(xyxy=[20, 20, 100, 40], font_size=12, language='unknown')
        ], labels, stats, {0, 1})
        self.assertEqual(groups, {})

    def test_unknown_curved_lettering_next_to_japanese_dialogue_is_retained(self):
        labels = np.ones((160, 200), np.int32)
        stats = np.array([[0, 0, 0, 0, 0], [0, 0, 200, 160, 32000]], np.int32)
        blocks = [SimpleNamespace(xyxy=[80, 30, 120, 130], font_size=20, language='ja'),
                  SimpleNamespace(xyxy=[45, 40, 70, 120], font_size=22, language='unknown')]
        groups, _, _ = worker['group_candidates'](blocks, labels, stats, {0, 1})
        self.assertEqual(len(groups), 2)

    def test_open_text_far_from_bubbles_is_kept_but_tiny_thumbnails_are_excluded(self):
        groups = {1: [130, 350, 320, 550], -1: [190, 620, 270, 650], -2: [120, 10, 230, 40]}
        self.assertEqual(set(worker['reading_groups'](groups, {1: 20, -1: 18, -2: 5})), {1, -1})

    def test_partial_system_hint_cannot_drop_a_caption_column(self):
        hint = [{'box': [0, 0, 20, 100], 'text': '本当の願いを', 'confidence': 1.0}]
        self.assertIsNone(worker['reliable_hint']([0, 0, 50, 100], hint, '彼女の本当の願いを'))

    def test_vertical_hint_cannot_remove_a_short_negative_ending(self):
        line = '明日は早く帰っていいわけではない'
        for bottom in (316, 360):
            hint = [dict(box=[0, 0, 24, bottom], text=line[:-2], confidence=.99)]
            self.assertIsNone(worker['reliable_hint']([0, 0, 24, 360], hint, line))

    def test_horizontal_hint_distinguishes_model_repetition_from_missing_words(self):
        def read(source, text, right=356):
            hint = [dict(box=[4, 1, right, 23], text=text, confidence=.99)]
            return worker['reliable_hint']([0, 0, 360, 24], hint, source, horizontal=True)
        line = '明日は早く帰っていい'
        self.assertIsNone(read(line + 'の？', '明日は、早く帰っていい'))
        self.assertIsNone(read('本当に' + line, line))
        self.assertIsNone(read(line*2, line, right=180))
        self.assertEqual(read(line*2, line), line)
        self.assertEqual(read(line + '帰っていい', line), line)

    def test_independent_phrase_restores_one_missing_voicing_mark(self):
        hints = [{'box': [0, 0, 50, 100], 'text': '観たバンド', 'confidence': .3}]
        self.assertEqual(worker['restore_voicing']('去年観たハンドがかっこよかった', [0, 0, 50, 100], hints), '去年観たバンドがかっこよかった')
        self.assertEqual(worker['restore_voicing']('私はハンドボール部', [0, 0, 50, 100], hints), '私はハンドボール部')

    def test_large_panel_interior_is_not_a_small_bubble(self):
        labels = np.ones((400, 400), np.int32); labels[30:350, 30:350] = 2
        stats = np.array([[0, 0, 0, 0, 0], [0, 0, 400, 400, 57600], [30, 30, 320, 320, 102400]], np.int32)
        candidate = SimpleNamespace(xyxy=[100, 100, 125, 155], font_size=25, language='ja')
        groups, _, _ = worker['group_candidates']([candidate], labels, stats, {0, 1})
        self.assertTrue(all(key < 0 for key in groups))

    def test_local_ink_search_covers_the_same_nearby_components(self):
        labels = np.zeros((500, 500), np.int32)
        labels[30:35, 30:35] = 1
        labels[75:80, 75:80] = 2
        labels[400:405, 400:405] = 3
        self.assertEqual(set(worker['nearby_ink_ids'](labels, [20, 20, 100, 100])), {1, 2})

    def test_recovery_preserves_text_on_dark_sides_and_at_page_bottom(self):
        mask = np.zeros((400, 800), np.uint8)
        mask[30:180, 15:30] = 220
        mask[80:140, 400:440] = 220  # Already covered by the detector.
        mask[375:395, 410:450] = 220
        mask[100:180, 760:780] = 220
        boxes = worker['recover_candidates'](mask, [SimpleNamespace(xyxy=[395,75,445,145])])
        self.assertEqual(len(boxes), 3)
        self.assertEqual(sorted(box.xyxy[0] for box in boxes), [11, 406, 756])

    def test_same_overlapping_text_is_deduplicated_but_separate_repeated_bubbles_remain(self):
        blocks = [dict(id='a', text='まあこうなるか．．', textStyle='outlinedDark', bounds=dict(x=10,y=10,width=100,height=100)),
                  dict(id='b', text='まあこうなるか．．．', textStyle=None, bounds=dict(x=30,y=30,width=40,height=40)),
                  dict(id='c', text='まあこうなるか', textStyle=None, bounds=dict(x=200,y=30,width=40,height=40))]
        self.assertEqual([b['id'] for b in worker['unique_blocks'](blocks)], ['b', 'c'])

    def test_two_readings_of_one_paragraph_do_not_generate_duplicate_translations(self):
        source = dict(id='full', text='もう一度このお話を聞かせてください', textStyle='outlinedDark',
                      bounds=dict(x=10, y=10, width=180, height=36))
        retry = dict(source, id='retry', text='もう一度このお話を聞かせて下さい',
                     bounds=dict(x=11, y=11, width=180, height=34))
        separate = dict(retry, id='next', bounds=dict(x=11, y=44, width=180, height=34))
        different = dict(retry, id='other', text='この映画を見に行きたいです')
        self.assertEqual(worker['unique_blocks']([source, retry, separate, different]), [source, separate, different])

    def test_nested_caption_fragment_is_not_a_second_line_of_dialogue(self):
        def block(identifier, text, x, width, style='outlinedDark', vertical=False):
            return dict(id=identifier, text=text, textStyle=style, vertical=vertical,
                        bounds=dict(x=x, y=20, width=width, height=32))
        fragment = block('part', '気持ち', 50, 60)
        whole = block('all', '本当の気持ち', 0, 120)
        other = block('next', '気持ち', 110, 60)
        unique = worker['unique_blocks']
        self.assertEqual(unique([fragment, other, whole]), [other, whole])
        for separate in [block('new', '本当に', 0, 48), block('one', '気', 50, 20),
                         block('vertical', '気持ち', 40, 30, vertical=True),
                         block('balloon', '気持ち', 0, 50, style=None)]:
            self.assertEqual(unique([whole, separate]), [whole, separate])


class InferenceSchedulingTests(unittest.TestCase):
    def test_real_reader_recovers_bad_cache_and_verifies_both_shapes_in_isolation(self):
        from PIL import Image
        model = Path(sys.prefix).parent/'models/nar-small-81ff4f3'
        if sys.platform != 'darwin' or not (model/'coreml').is_dir():
            self.skipTest('requires the local Core ML package')
        with tempfile.TemporaryDirectory() as folder:
            scratch = Path(folder)
            helper = os.getenv('SHIORI_READER_TEST_HELPER')
            if not helper:
                helper = scratch/'ShioriReader'
                subprocess.run(['xcrun', 'swiftc', '-swift-version', '5', '-target', 'arm64-apple-macosx15.0',
                                source.parents[1]/'Helpers/ShioriReader.swift', '-framework', 'CoreML', '-o', helper],
                               check=True, timeout=90)
            local = scratch/'models'/model.name
            compiled = local/'reader.mlmodelc'
            compiled.mkdir(parents=True)
            marker = compiled/'damaged'
            marker.touch()
            (local/'nar_vocabulary_6817.json').symlink_to(model/'nar_vocabulary_6817.json')
            # A broken source package must not consume the old cache.
            check = [helper, local, '--verify']
            self.assertNotEqual(subprocess.run(check, capture_output=True, timeout=60).returncode, 0)
            self.assertTrue(marker.exists())
            (local/'coreml').symlink_to(model/'coreml')
            reader = worker['PageReader'](scratch, helper=helper, prepare=True)
            try:
                sample = Image.new('RGB', (64, 48), 'white')
                self.assertEqual(len(reader.batch([sample])), 1)
                self.assertEqual(len(reader.batch([sample]*8)), 8)
            finally:
                reader.close()
            self.assertFalse(marker.exists())
            inode = compiled.stat().st_ino
            verified = subprocess.run(check, capture_output=True, timeout=60)
            self.assertEqual(verified.returncode, 0, verified.stderr)
            self.assertEqual(compiled.stat().st_ino, inode, 'healthy cache should not be replaced')

    def test_bgr_views_and_already_decoded_text_keep_the_original_model_input(self):
        from PIL import Image
        image = np.random.default_rng(91).integers(0, 256, (80, 120, 3), np.uint8)
        crops = [image[:, 7:54], image[::2, 4:96], image[::-1, 68:]]
        reference = [worker['reader_input'](Image.fromarray(crop[:, :, ::-1])) for crop in crops]
        reader = SimpleNamespace(read=lambda batch: [worker['reader_input'](item) for item in batch])
        self.assertEqual(worker['recognize_crops'](reader, crops), reference)
        with patch.object(Image, 'fromarray', side_effect=AssertionError('repeated image conversion')):
            self.assertEqual(worker['recognize_text'](None, crops[0], {'ja'}, 16, ' 今日は '), '今日は')
            self.assertEqual(worker['recognize_text'](None, crops[0], {'ja'}, 16, '！？'), '！？')

    def test_flat_runs_and_equal_balloon_lobes_preserve_layout_and_reading_order(self):
        for gap, expected in [
            (None, [[1, 1, 119, 119]]),
            (np.s_[54:66, :110], [[1, 1, 119, 50], [1, 70, 119, 119]]),
            (np.s_[20:, 54:66], [[70, 1, 119, 119], [1, 1, 50, 119]]),
        ]:
            labels = np.ones((120, 120), np.uint8)
            if gap is not None:
                labels[gap] = 0
            stats = cv2.connectedComponentsWithStats(labels, connectivity=4)[2]
            self.assertEqual(worker['layout_boxes'](labels, stats, 1, [10, 10, 110, 110], 16), expected)

    def test_first_detector_call_and_connected_components_can_overlap(self):
        entered, release = threading.Event(), threading.Event()
        original = worker['bubble_regions']
        image = np.full((72, 144, 3), 255, np.uint8)

        def components(gray):
            entered.set()
            self.assertTrue(release.wait(2))
            return original(gray)

        def detect(source):
            self.assertTrue(entered.wait(2))
            release.set()
            mask = np.zeros(source.shape[:2], np.uint8)
            return mask, mask, []

        with tempfile.TemporaryDirectory() as folder, patch.dict(worker, {'bubble_regions': components}):
            worker['recognize_page'](Path(folder), image, detect, None, None, None, None,
                                     'mps', False, time.monotonic(), {})
            page = json.loads((Path(folder)/'state.json').read_text())['page']
            self.assertEqual(page['blocks'], [])


if __name__ == '__main__':
    unittest.main()
