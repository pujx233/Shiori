"""Persistent, offline manga detection/OCR worker. One JSON job directory per input line."""
import os
import sys
import json
import time
import traceback
import base64
from pathlib import Path
from concurrent.futures import FIRST_COMPLETED, ThreadPoolExecutor, wait


def write_state(directory, **state):
    write_json(directory, 'state', state)


def write_json(directory, name, value):
    if not directory.exists():
        return
    temporary = directory / (name + '.tmp')
    temporary.write_text(json.dumps(value, ensure_ascii=False), encoding='utf-8')
    temporary.replace(directory / (name + '.json'))


def cancelled(directory):
    return not directory.exists() or (directory / 'cancel').exists()


def read_hints(directory, pending=False):
    path = directory / 'hints.json'
    deadline = time.monotonic()+30
    while pending and not path.exists() and not cancelled(directory):
        if time.monotonic() >= deadline:
            return None
        time.sleep(.02)
    if not path.exists():
        return None
    try:
        result = json.loads(path.read_text())
        if isinstance(result, list) and all(isinstance(hint, dict) and isinstance(hint.get('text'), str)
                and isinstance(hint.get('confidence'), (int, float)) and isinstance(hint.get('box'), list)
                and len(hint['box']) == 4 and all(isinstance(value, (int, float)) for value in hint['box'])
                for hint in result):
            return result
    except (OSError, ValueError):
        pass
    return None


def bubble_regions(gray):
    """Find light interiors, including gray fills and small breaks in outlines."""
    import cv2
    import numpy as np
    outline = (gray < 175).astype(np.uint8)
    outline = cv2.morphologyEx(outline, cv2.MORPH_CLOSE, np.ones((3, 3), np.uint8))
    _, labels, stats, _ = cv2.connectedComponentsWithStats(1-outline, connectivity=4)
    exterior = set(np.concatenate((labels[0], labels[-1], labels[:, 0], labels[:, -1])).tolist())
    exterior.add(0)
    return labels, stats, exterior


def punctuation_only(text):
    import unicodedata
    return bool(text.strip()) and not any(unicodedata.category(c)[0] in 'LN' for c in text)


def unresolved_mark(text):
    # A lone vowel extender is a Unicode letter but has no reading on its
    # own. Keep its box editable, including when both OCR passes agree.
    return bool(text) and not text.strip('ーｰ ')


def join_readings(parts):
    """None marks an unresolved split, distinct from an empty tight crop."""
    if not parts or any(not part or not part.strip() for part in parts):
        return None
    return ''.join(parts)


def recognize_text(ocr, crop, languages, font_size, initial_text=None):
    """Retry a failed tight crop once; punctuation has no translation to recover."""
    import numpy as np
    from PIL import Image, ImageOps
    image = Image.fromarray(crop[:, :, ::-1]) if initial_text is None else None
    text = ocr(image) if initial_text is None else initial_text
    if text is None:
        return None
    text = text.strip()
    if japanese_text(text, languages) or punctuation_only(text) or unresolved_mark(text):
        return text
    if image is None:
        image = Image.fromarray(crop[:, :, ::-1])
    border = max(4, int(font_size * .35))
    background = tuple(int(v) for v in np.median(crop.reshape(-1, 3), axis=0)[::-1])
    retry = ocr(ImageOps.expand(image, border=border, fill=background))
    return retry.strip() if retry is not None else None


def recognize_bubble(ocr, image, directory):
    """The user's selected balloon is the crop; never re-detect its columns."""
    import cv2
    import numpy as np
    if cancelled(directory):
        return None
    gray = cv2.cvtColor(image, cv2.COLOR_BGR2GRAY)
    # Never transcribe a blank selection.
    if min(gray.shape) < 4:
        return None
    if np.ptp(gray) < 8:
        # A coloured letter and its paper may have the same luminance. Use
        # the same margin check as the full-page decoder before rejecting it.
        if np.ptp(image, axis=(0, 1)).max() < 16 or not .01 < crop_ink(gray, image).mean() < .85:
            return None
    text = recognize_text(ocr, image, {'ja'}, max(8, min(gray.shape)*.16))
    if cancelled(directory) or not text or not japanese_text(text, {'ja'}):
        return None
    return text


def simple_color_boundary(image, box):
    """An uninterrupted flat colour boundary has no strokes on either axis."""
    import numpy as np
    x, y, r, t = box
    crop = image[y:t, x:r]
    if crop.size == 0:
        return False
    # Compare all channels. An equal-luminance headline can be invisible in grey.
    horizontal = np.any(crop[:, 1:] != crop[:, :-1], axis=2)
    if np.any(horizontal.sum(axis=1) > 1):
        return False
    vertical = np.any(crop[1:] != crop[:-1], axis=2)
    return not np.any(vertical.sum(axis=0) > 1)


def plausible_crop_text(text, box, font_size):
    # A tiny, blurred sign can otherwise become an entire invented sentence.
    # Require both an implausible character density and too little room at the
    # detected font size. Do not filter small lettering on length alone.
    count = sum(c.isalnum() for c in text)
    area = (box[2]-box[0]) * (box[3]-box[1])
    return count < 10 or area >= count * min(10, font_size * .55) ** 2


def reader_input(image):
    """Aspect-fit RGB pixels to a grid of at most 324 patches of 14 x 14."""
    import math
    import struct
    import numpy as np
    from PIL import Image
    w, h = image.size
    low, high = 0., 4536.
    for _ in range(60):
        scale = (low + high) * .5
        if math.ceil(h * scale / 14) * math.ceil(w * scale / 14) <= 324:
            low = scale
        else:
            high = scale
    rows, cols = math.ceil(h * low / 14), math.ceil(w * low / 14)
    size = max(1, round(w * low)), max(1, round(h * low))
    if image.mode != 'RGB':
        image = image.convert('RGB')
    rgb = np.asarray(image.resize(size, Image.Resampling.BICUBIC))
    if size == (cols * 14, rows * 14):
        canvas = rgb
    else:
        canvas = np.empty((rows * 14, cols * 14, 3), np.uint8)
        edges = np.concatenate((rgb[:, 0], rgb[:, -1], rgb[0], rgb[-1]))
        canvas[:] = np.median(edges, axis=0)
        canvas[:size[1], :size[0]] = rgb
    patches = canvas.reshape(rows, 14, cols, 14, 3).transpose(0, 2, 4, 1, 3)
    return struct.pack('<HH', rows, cols) + np.ascontiguousarray(patches).tobytes()


def crop_ink(gray, pixels=None):
    # Dense lettering can cover most pixels while the margins still show
    # the background. Use the margins to choose the text polarity.
    import numpy as np
    edges = np.concatenate((gray[0], gray[-1], gray[1:-1, 0], gray[1:-1, -1]))
    ink = gray < 175 if np.median(edges) >= 145 else gray > 175
    if pixels is None or .01 < ink.mean() < .85:
        return ink
    # Equal-luminance colour pairs can leave the entire line looking blank
    # (or solid) in grayscale. Only infer a colour key on a uniform margin.
    edge_pixels = np.concatenate((pixels[0], pixels[-1], pixels[1:-1, 0], pixels[1:-1, -1]))
    background = np.median(edge_pixels, axis=0).astype(np.int16)
    if np.mean(np.max(np.abs(edge_pixels-background), axis=1) <= 12) < .9:
        return ink
    contrast = np.max(np.abs(pixels-background), axis=2)
    alternative = contrast > max(16, np.percentile(contrast, 95)*.20)
    return alternative if .01 < alternative.mean() < .85 else ink


def subdivide_text(image):
    """Split a full decoder window at a clear gap between columns or lines."""
    import numpy as np
    gray = np.asarray(image.convert('L'))
    ink = crop_ink(gray, np.asarray(image.convert('RGB')))
    width, height = image.size
    # Use the widest whitespace run in the middle half. Prefer right-to-left
    # columns for vertical text, and top-to-bottom rows for horizontal text.
    best = None
    for axis, length in enumerate((width, height)):
        if length < 12:
            continue
        blank = ~ink.any(axis=axis)
        boundaries = np.flatnonzero(np.diff(np.r_[False, blank, False]))
        for left, right in boundaries.reshape(-1, 2):
            cut = int(left + right) // 2
            if left == 0 or right == length or not length / 4 <= cut <= 3 * length / 4:
                continue
            score = (right - left) / length
            if best is None or score > best[0]:
                best = (score, axis, cut)
    if best is None:
        return []
    _, axis, cut = best
    if axis == 0:
        # Manual selections bypass ocr_segments. Use its long-line threshold
        # to distinguish a split within a row from a gap between columns.
        left = image.crop((0, 0, cut, height))
        right = image.crop((cut, 0, width, height))
        return [left, right] if width > height * 8 else [right, left]
    return [image.crop((0, 0, width, cut)), image.crop((0, cut, width, height))]


class PageReader:
    """One persistent NAR reader. A broken transport fails the affected job."""
    def __init__(self, root, helper=None, prepare=False):
        self.folder = root / 'models/nar-small-81ff4f3'
        self.helper = helper or Path(__file__).resolve().parents[1] / 'Helpers/ShioriReader'
        self.process = None
        # Only app preflight overlaps the first Core ML prediction with the
        # detector imports. Direct OCR jobs go straight to real crops.
        if prepare:
            try:
                self.start(prepare=True)
            except OSError:
                # Preflight is optional. A real batch will retry the launch.
                pass
        elif not (self.folder / 'reader.mlmodelc').is_dir():
            self.start()

    def start(self, prepare=False):
        import subprocess
        if self.process is not None:
            return
        args = [self.helper, self.folder] + (['--prepare'] if prepare else [])
        self.process = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE)

    def close(self):
        process, self.process = self.process, None
        if process is not None:
            if process.poll() is None:
                process.kill()
            process.wait()
            try:
                process.stdin.close()
            except OSError:
                pass
            process.stdout.close()

    def batch(self, images):
        import threading
        if not 1 <= len(images) <= 16:
            raise ValueError('无效的识字批次')
        if self.process is None:
            self.start()
        process = self.process
        payload = bytes([len(images)]) + b''.join(map(reader_input, images))
        # Cover both pipe directions. The write may block during model loading.
        timeout = threading.Timer(30, process.kill)
        timeout.daemon = True
        timeout.start()
        try:
            process.stdin.write(payload)
            process.stdin.flush()
            texts = json.loads(process.stdout.readline(65536))
            if (not isinstance(texts, list) or len(texts) != len(images)
                    or any(t is not None and not isinstance(t, str) for t in texts)):
                raise ValueError('无效的识字结果')
            return texts
        except (OSError, ValueError) as error:
            self.close()
            raise RuntimeError('Core ML 识字失败') from error
        finally:
            timeout.cancel()

    def read(self, images):
        texts = []
        for start in range(0, len(images), 16):
            batch = images[start:start + 16]
            # The helper schedules groups internally. Keep a single round
            # trip for the entire packet, including nine-to-twelve crops.
            texts.extend(self.batch(batch))
        for index, text in enumerate(texts):
            if text is None:
                # At most one extra pass, always with the same model. An
                # unresolved overflow must not silently truncate dialogue.
                parts = subdivide_text(images[index])
                decoded = self.batch(parts) if parts else []
                texts[index] = join_readings(decoded)
        return texts

    def __call__(self, image):
        return self.read([image])[0]


def recognize_crops(ocr, crops):
    import cv2
    from PIL import Image
    return ocr.read([Image.fromarray(cv2.cvtColor(crop, cv2.COLOR_BGR2RGB)) for crop in crops])


def ocr_segments(crop):
    """Keep small characters legible in very long lines."""
    import cv2
    import numpy as np
    height, width = crop.shape[:2]
    vertical = height > width
    length, cross = (height, width) if vertical else (width, height)
    if length <= cross * 8 or cross < 8:
        return [crop]
    count = min(12, int(np.ceil(length / (cross * 6))))
    gray = cv2.cvtColor(crop, cv2.COLOR_BGR2GRAY)
    ink = crop_ink(gray, crop)
    projection = ink.mean(axis=1 if vertical else 0)
    cuts = [0]
    for index in range(1, count):
        target = int(length * index / count)
        start, end = max(cuts[-1]+cross*2, target-cross//2), min(length-cross*2, target+cross//2)
        if end <= start:
            continue
        candidates = np.arange(start, end)
        cut = int(candidates[np.argmin(projection[start:end] + abs(candidates-target)/max(1,cross)*.05)])
        cuts.append(cut)
    cuts.append(length)
    return [crop[a:b, :] if vertical else crop[:, a:b] for a,b in zip(cuts,cuts[1:])]


def straighten_caption(crop, box, line):
    """Read a slanted line without the neighbouring text in its corners."""
    import cv2
    import numpy as np
    points = np.asarray(line, np.float32).reshape(-1, 2)
    if len(points) != 4:
        return crop
    direction = ((points[1]-points[0]) + (points[2]-points[3]))*.5
    angle = np.degrees(np.arctan2(direction[1], direction[0]))
    thickness = max(np.linalg.norm(points[0]-points[3]), np.linalg.norm(points[1]-points[2]))
    if not 5 <= abs(angle) <= 40 or thickness < 7 or np.linalg.norm(direction) < 1.8*thickness:
        return crop
    height, width = crop.shape[:2]
    line_height = round(thickness*1.3)
    if line_height >= height:
        return crop
    # The polygon can stop short of the final glyphs. Follow the line all
    # the way to both edges, including the extra length exposed by rotation.
    midpoint = points.mean(axis=0) - np.asarray(box[:2])
    cx = width*.5
    cy = midpoint[1] + (cx-midpoint[0])*direction[1]/direction[0]
    matrix = cv2.getRotationMatrix2D((cx, float(cy)), float(angle), 1.)
    line_width = round(width / matrix[0, 0])
    matrix[0, 2] += (line_width-width)*.5
    matrix[1, 2] += line_height*.5-cy
    return cv2.warpAffine(crop, matrix, (line_width, line_height), borderMode=cv2.BORDER_REPLICATE)


def white_paper(crop, ink):
    """Verify the paper outside the tinted strokes and antialiasing fringe."""
    import cv2
    import numpy as np
    near = cv2.dilate(ink.astype(np.uint8), np.ones((5, 5), np.uint8))
    paper = crop[near == 0]
    if len(paper) >= 64 and np.mean(np.min(paper, axis=1) > 240) >= .97:
        return np.median(paper, axis=0)
    return None


def outlined_ink(crop, mask, protected=None):
    """Find coloured lettering with a white keyline, including fine ruby marks."""
    import cv2
    import numpy as np
    seed = mask > 0
    seeds = np.count_nonzero(seed)
    if seeds < 24:
        return None
    # Most pages are grayscale. Eliminate them before hue conversion or
    # connected components, using OpenCV's vectorized channel arithmetic.
    b, g, r = cv2.split(crop)
    chroma = cv2.max(cv2.max(b, g), r) - cv2.min(cv2.min(b, g), r)
    pixels = crop[seed & (chroma >= 55)]
    if len(pixels) < max(24, .5*seeds):
        return None
    tone = np.median(pixels, axis=0).astype(np.uint8)
    if np.ptp(tone) < 55:
        return None
    hue = int(cv2.cvtColor(tone.reshape(1, 1, 3), cv2.COLOR_BGR2HSV)[0, 0, 0])
    distance = np.abs(cv2.cvtColor(crop, cv2.COLOR_BGR2HSV)[:, :, 0].astype(np.int16)-hue)
    ink = ((distance <= 9) | (distance >= 171)) & (chroma >= 28)
    # Require agreement in both directions. A coloured background shining
    # through the detector mask must never be interpreted as the lettering.
    if np.mean(ink[seed]) < .72:
        return None
    # A frame rule can share the exact hue of the type. Unseeded strokes
    # must stay inside the crop and align with the printed line or sit
    # close enough to be ruby. Protect them even from later mask dilation.
    count, labels, stats, _ = cv2.connectedComponentsWithStats(ink.astype(np.uint8))
    if count > 2:
        xs, ys, widths, heights, _ = stats.T
        hit = np.bincount(labels[seed], minlength=count) > 0
        hit[0] = False
        edge = (xs == 0) | (ys == 0) | (xs + widths == crop.shape[1]) | (ys + heights == crop.shape[0])
        axis, sizes = (xs, widths) if crop.shape[0] >= crop.shape[1] else (ys, heights)
        margin = max(3, round(np.median(sizes[hit])*.75))
        far = (axis + sizes < axis[hit].min() - margin) | (axis > (axis+sizes)[hit].max() + margin)
        reject = ~hit & (edge | far)
        reject[0] = False
        if reject.any():
            excluded = reject[labels]
            ink[excluded] = False
            if protected is not None:
                protected |= excluded
    coverage = np.mean(seed[ink])
    if coverage < .65 or (coverage < .86 and white_paper(crop, ink) is None):
        return None
    near = cv2.dilate(ink.astype(np.uint8), np.ones((5, 5), np.uint8)) > 0
    ring = crop[near & ~ink]
    if len(ring) < 16 or np.mean(np.min(ring, axis=1) > 185) < .82:
        return None
    return ink


def recognized_boxes(ocr, image, boxes, languages, font_sizes, directory, batch_size, text_mask=None,
                     offset=0, total=None, open_lines=None, unmasked=()):
    import numpy as np
    large_font = max(40, float(np.median(list(font_sizes.values()))) * 2) if font_sizes else 40
    # Keep stable IDs while processing similarly sized crops together.
    order = sorted(enumerate(boxes), key=lambda item:
        (item[1][1][2]-item[1][1][0])*(item[1][1][3]-item[1][1][1]) / max(8,font_sizes[item[1][0]])**2)
    for first in range(0, len(order), batch_size):
        if cancelled(directory):
            return
        indices = [item[0] for item in order[first:first+batch_size]]
        group = [item[1] for item in order[first:first+batch_size]]
        crops = []
        for component, box in group:
            crop = image[box[1]:box[3], box[0]:box[2]]
            original = crop
            if open_lines and component in open_lines:
                crop = straighten_caption(crop, box, open_lines[component])
            if crop is original and component < 0 and component not in unmasked and text_mask is not None:
                mask = text_mask[box[1]:box[3], box[0]:box[2]] > 0
                ink = outlined_ink(crop, mask) if max(mask.shape) >= 3*font_sizes[component] else None
                if ink is not None:
                    crop = crop.copy(); crop[~ink] = 255
                elif font_sizes[component] > large_font and .03 < np.mean(mask) < .9 and np.median(crop) >= 145:
                    crop = crop.copy(); crop[~mask] = 255
            crops.append(crop)
        write_state(directory, phase='recognizing', completed=offset+first, total=total or len(boxes))
        segments = [ocr_segments(crop) for crop in crops]
        flattened = [part for parts in segments for part in parts]
        decoded = []
        for start in range(0, len(flattened), batch_size):
            if cancelled(directory):
                return
            decoded.extend(recognize_crops(ocr, flattened[start:start+batch_size]))
        if len(decoded) != len(flattened):
            raise ValueError('识字结果数量不完整')
        cursor = 0
        for item, ((component, box), crop, parts) in enumerate(zip(group, crops, segments)):
            if cancelled(directory):
                return
            # A whole-crop retry can return the same readable prefix and lose
            # the gap. Keep an incomplete line editable instead of translating it.
            text = decoded[cursor] if len(parts) == 1 else join_readings(decoded[cursor:cursor+len(parts)])
            cursor += len(parts)
            if text is not None:
                text = recognize_text(ocr, crop, languages[component], font_sizes[component], text)
            yield indices[item], component, box, text


def supplement_candidates(candidates, hints):
    """Use system OCR to verify unknown Japanese and recover detector omissions."""
    from types import SimpleNamespace
    def coverage(first, second):
        x1, y1, x2, y2 = first
        left, top, right, bottom = second
        area = max(0, min(x2, right)-max(x1, left)) * max(0, min(y2, bottom)-max(y1, top))
        return area / max(1, (x2-x1)*(y2-y1))
    result = list(candidates)
    for hint in hints:
        box = hint['box']
        kana = sum('\u3041' <= char <= '\u30fa' for char in hint['text'])
        confidence = hint['confidence']
        kanji = sum('\u3400' <= char <= '\u9fff' for char in hint['text'])
        japanese = (kana >= 3 and confidence >= .5
                    or kana > 0 and confidence >= .8
                    or kanji and confidence >= .85)
        matches = [b for b in result if coverage(box, b.xyxy) > .3 or coverage(b.xyxy, box) > .5]
        if matches:
            for block in matches:
                # A weak transcription can still confirm the writing system
                # of a tightly matching line. Keep the reader's own kanji.
                aligned = (confidence >= .3 and (kanji >= 2 or kana >= 4)
                           and coverage(box, block.xyxy) >= .7 and coverage(block.xyxy, box) >= .5)
                if block.language == 'unknown' and (kana or kanji) and (confidence >= .55 or aligned):
                    block.language = 'ja'
                elif block.language == 'eng' and japanese and coverage(block.xyxy, box) >= .55:
                    block.language = 'ja'
            # An oversized English box must not swallow an independently read
            # Japanese line beside it. Keep that line's own crop and language.
            if japanese and hint['confidence'] >= .55 and all(block.language == 'eng' for block in matches):
                result.append(SimpleNamespace(xyxy=box, language='ja', font_size=min(box[2]-box[0], box[3]-box[1])))
        elif (kana or kanji) and confidence >= .55:
            result.append(SimpleNamespace(xyxy=box, language='ja', font_size=min(box[2]-box[0], box[3]-box[1])))
    return result


def separate_caption_lines(candidates):
    """Keep unrelated header/credit lines out of one rectangular OCR crop."""
    import numpy as np
    from comic_text_detector.utils.textblock import TextBlock
    result = []
    for block in candidates:
        lines = getattr(block, 'lines', [])
        if block.language != 'unknown' or len(lines) < 2:
            result.append(block); continue
        for line in lines:
            points = np.asarray(line).reshape(-1, 2)
            low, high = points.min(axis=0), points.max(axis=0)
            box = [int(low[0]), int(low[1]), int(high[0])+1, int(high[1])+1]
            result.append(TextBlock(box, lines=[line], language='unknown', vertical=block.vertical,
                                    font_size=min(box[2]-box[0],box[3]-box[1])))
    merged = []
    for block in result:
        if block.language == 'unknown' and not block.vertical:
            for old in merged:
                if old.language != 'unknown' or old.vertical:
                    continue
                a, b = old.xyxy, block.xyxy
                ah, bh = a[3]-a[1], b[3]-b[1]
                gap = max(a[0]-b[2],b[0]-a[2],0)
                if (max(ah,bh) <= min(ah,bh)*1.8 and abs((a[1]+a[3])-(b[1]+b[3])) < max(ah,bh)*.7
                    and gap <= max(ah,bh)*.8):
                    old.xyxy = [min(a[0],b[0]),min(a[1],b[1]),max(a[2],b[2]),max(a[3],b[3])]
                    break
            else:
                merged.append(block)
        else:
            merged.append(block)
    return merged


def recover_candidates(raw_mask, candidates):
    """Recover lettering present in CTD's segmentation but absent from its boxes."""
    import cv2
    import numpy as np
    from comic_text_detector.utils.textblock import TextBlock
    height, width = raw_mask.shape
    binary = (raw_mask > 140).astype(np.uint8)
    joined = cv2.morphologyEx(binary, cv2.MORPH_CLOSE, np.ones((5, 5), np.uint8))
    _, _, stats, _ = cv2.connectedComponentsWithStats(joined)
    boxes = []
    for x, y, w, h, area in stats[1:]:
        if area < 35 or min(w,h) < 6 or max(w,h) < 16 or w*h > width*height*.08 or area/(w*h) < .09:
            continue
        boxes.append([max(0,int(x)-4), max(0,int(y)-4), min(width,int(x+w)+4), min(height,int(y+h)+4)])
    # Curved letters can form several mask islands whose rectangles overlap.
    merged = []
    for box in boxes:
        index = 0
        while index < len(merged):
            old = merged[index]
            overlap = max(0,min(box[2],old[2])-max(box[0],old[0])) * max(0,min(box[3],old[3])-max(box[1],old[1]))
            area = min((box[2]-box[0])*(box[3]-box[1]), (old[2]-old[0])*(old[3]-old[1]))
            if overlap > area*.05:
                box = [min(box[0],old[0]),min(box[1],old[1]),max(box[2],old[2]),max(box[3],old[3])]
                merged.pop(index); index = 0
            else:
                index += 1
        merged.append(box)
    recovered = []
    for box in merged:
        w, h = box[2]-box[0], box[3]-box[1]
        # Compare whole mask islands. Subtracting detector rectangles first
        # sliced curved glyphs into fragments and produced duplicate OCR crops.
        overlaps = [max(0,min(box[2],b.xyxy[2])-max(box[0],b.xyxy[0])) * max(0,min(box[3],b.xyxy[3])-max(box[1],b.xyxy[1])) for b in candidates]
        if any(area > .3*min(w*h,(b.xyxy[2]-b.xyxy[0])*(b.xyxy[3]-b.xyxy[1])) for area,b in zip(overlaps,candidates)):
            continue
        block = TextBlock(box, language='unknown', font_size=min(w,h), vertical=h > w*1.4)
        block.recovered = True
        recovered.append(block)
    return recovered


def join_display_lettering(image, raw, candidates):
    """Grow matching mask fragments into a single printed heading or badge.

    Match nearby segmentation islands with the same uniform ink. Two full
    detector lines must also share printed strokes in the overlapping area.
    The mask is incomplete here, so never use it to erase the artwork.
    """
    import cv2
    import numpy as np
    from types import SimpleNamespace
    seeds, headings = [], []
    for block in candidates:
        x, y, r, t = block.xyxy
        size = max(r-x, t-y)
        heading = (block.language != 'eng' and getattr(block, 'vertical', False)
                   and len(getattr(block, 'lines', [])) == 1
                   and block.font_size >= max(40, image.shape[0]*.045) and t-y > 2*(r-x))
        if not heading and (not getattr(block, 'recovered', False) or block.language != 'unknown'
                            or size > 3*min(r-x, t-y)):
            continue
        pixels = image[y:t, x:r][raw[y:t, x:r] > 140]
        if len(pixels) < 25:
            continue
        ink = np.median(pixels, axis=0).astype(np.int16)
        if np.ptp(ink) >= 55 and np.mean(np.max(np.abs(pixels-ink), axis=1) < 28) > .65:
            (headings if heading else seeds).append((block, ink, size))
    result = list(candidates)
    # Two tall title crops can each include the same character at the seam.
    # Require actual shared ink, not just overlapping padding or similar text.
    while len(headings) > 1:
        first, ink, _ = headings.pop()
        x, y, r, t = first.xyxy
        for i, (other, tone, _) in enumerate(headings):
            a, b, c, d = other.xyxy
            left, top, right, bottom = max(x,a), max(y,b), min(r,c), min(t,d)
            if (right-left < .75*max(r-x,c-a) or bottom <= top or bottom-top > min(t-y,d-b)*.4
                    or np.max(np.abs(ink-tone)) > 22):
                continue
            seam = image[top:bottom, left:right]
            if np.mean(np.max(np.abs(seam-ink), axis=2) < 28) < .10:
                continue
            language = 'ja' if 'ja' in (first.language, other.language) else 'unknown'
            joined = SimpleNamespace(xyxy=[min(x,a),min(y,b),max(r,c),max(t,d)], language=language,
                                     font_size=max(first.font_size, other.font_size), vertical=True,
                                     recovered=True, display_ink=True)
            result = [v for v in result if v is not first and v is not other] + [joined]
            headings.pop(i)
            break
    while len(seeds) > 1:
        first, ink, size = seeds.pop()
        group = [first]
        x, y, r, t = first.xyxy
        for i in range(len(seeds)-1, -1, -1):
            other, colour, extent = seeds[i]
            a, b, c, d = other.xyxy
            if np.max(np.abs(ink-colour)) > 22 or max(x-c, a-r, y-d, b-t) > .85*max(size, extent):
                continue
            x, y, r, t = min(x,a), min(y,b), max(r,c), max(t,d)
            size = max(size, extent)
            group.append(other)
            seeds.pop(i)
        if len(group) < 2:
            continue
        # Follow the axis of the seeds. Join stroke-sized gaps, not unrelated
        # objects elsewhere on the page that happen to share the ink colour.
        cross, along = max(6, round(.35*size)), 7*size
        dx, dy = (cross, along) if t-y > r-x else (along, cross)
        left, top = max(0, x-dx), max(0, y-dy)
        patch = image[top:t+dy, left:r+dx]
        mask = cv2.inRange(patch, tuple(map(int, ink-27)), tuple(map(int, ink+27)))
        joined = cv2.morphologyEx(mask, cv2.MORPH_CLOSE, np.ones((cross|1,)*2, np.uint8))
        _, labels = cv2.connectedComponents(joined)
        region = labels[y-top:t-top, x-left:r-left]
        if not np.any(region):
            continue
        target = np.bincount(region[region > 0]).argmax()
        if any(np.mean(labels[b-top:d-top, a-left:c-left] == target) < .10
               for a,b,c,d in (item.xyxy for item in group)):
            continue
        rows, cols = np.nonzero((labels == target) & (mask > 0))
        if not len(rows):
            continue
        x, y = int(cols.min()) + left, int(rows.min()) + top
        r, t = int(cols.max()) + left + 1, int(rows.max()) + top + 1
        breadth = min(r-x, t-y)
        if not .55*size <= breadth <= 1.8*size or len(rows) > .75*(r-x)*(t-y):
            continue
        def overlaps(item):
            a,b,c,d = item.xyxy
            area = max(0, min(r,c)-max(x,a)) * max(0, min(t,d)-max(y,b))
            if area <= .25*min((r-x)*(t-y), (c-a)*(d-b)):
                return False
            if not getattr(item, 'recovered', False) or item.language != 'unknown':
                return True
            # Two decorative rectangles may overlap only in the empty corners.
            inside = (rows+top >= b) & (rows+top < d) & (cols+left >= a) & (cols+left < c)
            return np.count_nonzero(inside) > .10*area
        others = [item for item in result if all(item is not member for member in group)]
        if any(overlaps(item) for item in others):
            continue
        result = others + [SimpleNamespace(xyxy=[x,y,r,t], language='unknown', font_size=breadth,
                                           vertical=t-y > r-x, recovered=True, display_ink=True)]
    return result


def join_caption_prefixes(candidates, hints):
    """A recovered prefix and an overlapping detector line can be one caption."""
    from types import SimpleNamespace
    for hint in hints:
        x, y, r, t = hint['box']
        if hint['confidence'] < .9 or len(hint['text']) < 5 or r-x < 4*(t-y):
            continue
        matches = []
        for block in candidates:
            if block.language != 'ja' or text_column(block):
                continue
            a,b,c,d = block.xyxy
            area = max(0,min(r,c)-max(x,a))*max(0,min(t,d)-max(y,b))
            if area >= .8*(c-a)*(d-b):
                matches.append(block)
        if len(matches) != 2 or sum(bool(getattr(b, 'recovered', False)) for b in matches) != 1:
            continue
        first, second = sorted(matches, key=lambda b: b.xyxy[0])
        if first.xyxy[2] <= second.xyxy[0]:
            continue
        span = second.xyxy[2]-first.xyxy[0]
        # The mask may end midway through a suffix. Read the independent
        # complete line, but don't use those partial strokes to erase it.
        partial = span < .85*(r-x)
        if partial and (span < .65*(r-x) or hint['confidence'] < .95
                        or not getattr(second, 'recovered', False)):
            continue
        merged = SimpleNamespace(xyxy=[int(x),int(y),round(r),round(t)], language='ja', vertical=False,
                                 font_size=min(b.font_size for b in matches), recovered=True, display_ink=partial)
        candidates = [b for b in candidates if b is not first and b is not second] + [merged]
    return candidates


def padded_box(box, gray, labels, stats, component, font_size):
    """Add writing space only while the perimeter remains inside this bubble."""
    import numpy as np
    bx, by, bw, bh, _ = stats[component]
    padding = max(6, int(font_size * .65))
    for pad in range(padding, 0, -2):
        x1, y1, x2, y2 = (max(int(bx)+2, box[0]-pad), max(int(by)+2, box[1]-pad),
                          min(int(bx+bw)-2, box[2]+pad), min(int(by+bh)-2, box[3]+pad))
        if x2 <= x1 or y2 <= y1:
            continue
        region = labels[y1:y2, x1:x2]
        perimeter = np.concatenate((region[0], region[-1], region[:, 0], region[:, -1]))
        if np.mean(perimeter == component) >= .9 and np.mean(gray[y1:y2, x1:x2] > 175) > .72:
            return [x1, y1, x2, y2]
    return box


def reading_rows(items, box, tolerance, right_to_left=True, align_panels=False):
    """Anchor each row at its first top edge, independent of the page origin."""
    rows, anchor = [], None
    for item in sorted(items, key=lambda entry: (box(entry)[1], -box(entry)[0])):
        rect = box(item)
        if anchor is not None:
            # Nearby tops alone must not merge two short stacked captions.
            limit = min(tolerance, .6 * min(anchor[3]-anchor[1], rect[3]-rect[1]))
            if align_panels and (rect[2] <= anchor[0] or rect[0] >= anchor[2]):
                # Across panels a shorter line can start lower while still
                # sharing almost its full height with the neighbouring line.
                overlap = min(rect[3], anchor[3]) - max(rect[1], anchor[1])
                if overlap >= .7 * min(rect[3]-rect[1], anchor[3]-anchor[1]):
                    limit = tolerance
            if rect[1]-anchor[1] <= limit:
                rows[-1].append(item)
                continue
        rows.append([item])
        anchor = rect
    return [item for row in rows for item in sorted(row, key=lambda entry: box(entry)[0], reverse=right_to_left)]


def page_order(groups, width, height):
    # A dialogue crossing the supposed gutter is evidence of a single
    # landscape page. Keep its panels together, even on very wide monitors.
    center = width / 2
    spread = width > height * 1.1 and not any(
        rect[0] < center - width * .01 and rect[2] > center + width * .01
        for rect in groups.values())
    pages = [[], []]
    for component, rect in groups.items():
        left = spread and rect[0]+rect[2] < width
        pages[int(left)].append((component, rect))
    return [item for page in pages for item in reading_rows(page, lambda pair: pair[1], max(40, height*.08), align_panels=True)]


def balloon_interior(labels, stats, component):
    """Use the same enclosed lettering area for layout and background removal."""
    import cv2
    import numpy as np
    bx, by, bw, bh, _ = [int(v) for v in stats[component]]
    interior = (labels[by:by+bh, bx:bx+bw] == component).astype(np.uint8)
    contours, _ = cv2.findContours(interior, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE)
    cv2.drawContours(interior, contours, -1, 1, cv2.FILLED)
    # A thin ink bridge from a glyph to the outline can leave a deep notch.
    # Require a newly enclosed pocket, not a broad opening or an edge strip.
    sealed = cv2.morphologyEx(interior, cv2.MORPH_CLOSE,
        cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (5, 5)), borderType=cv2.BORDER_CONSTANT, borderValue=0)
    contours, _ = cv2.findContours(sealed, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE)
    filled = sealed.copy()
    cv2.drawContours(filled, contours, -1, 1, cv2.FILLED)
    area = cv2.countNonZero(interior)
    repaired = .05*area < cv2.countNonZero(filled-sealed) <= .25*area
    if repaired:
        interior |= filled
    return interior, repaired


def layout_boxes(labels, stats, component, fallback, font_size):
    """Fit text inside balloon lobes, anchored to the original lettering."""
    import cv2
    import numpy as np
    bx, by, bw, bh, _ = [int(v) for v in stats[component]]
    x1, y1, x2, y2 = fallback
    interior, repaired = balloon_interior(labels, stats, component)
    inset = max(2, min(6, int(font_size * .12)))
    interior = cv2.erode(interior, np.ones((inset*2+1, inset*2+1), np.uint8))
    small = cv2.resize(interior.astype(np.float32), (max(1, bw//3), max(1, bh//3)), interpolation=cv2.INTER_AREA) > .98
    sx, sy = bw/small.shape[1], bh/small.shape[0]

    def fit(small, prefer_tall=False):
        result, areas = [], []
        y_index = np.arange(small.shape[0], dtype=np.int32)[:, None]
        heights = np.zeros((small.shape[0], small.shape[1]+2), dtype=np.int32)
        for _ in range(2):
            # Histogram height equals the distance to the last empty pixel.
            # Only changes affect the stack. Zero margins flush each row and
            # row-major traversal preserves the original tie-breaking order.
            heights[:, 1:-1] = y_index - np.maximum.accumulate(np.where(small, -1, y_index), axis=0)
            rows, columns = np.nonzero(heights[:, 1:] != heights[:, :-1])
            best_area, best_score, best = 0, 0, None
            stack = []
            for y, x, value in zip(rows.tolist(), columns.tolist(), heights[rows, columns+1].tolist()):
                left = x
                while stack and stack[-1][1] > value:
                    start, height = stack.pop(); left = start
                    area = (x-start)*height
                    score = area
                    if prefer_tall:
                        # A strip across a balloon neck can outscore either lobe
                        # by area even though it wastes both tall spaces.
                        ratio = height*(x2-x1)/max(1, (x-start)*(y2-y1))
                        score *= min(1, ratio) if repaired else .5 + .5*min(1, ratio)
                    if score > best_score:
                        best_score = score
                        best_area, best = area, (start, y-height+1, x, y+1)
                if not stack or stack[-1][1] < value:
                    stack.append((left, value))
            if not best or best_area < 9:
                break
            rect = [int(bx+best[0]*sx+1),int(by+best[1]*sy+1),int(bx+best[2]*sx-1),int(by+best[3]*sy-1)]
            if result and (best_area < areas[0]*.45 or min(rect[2]-rect[0],rect[3]-rect[1]) < font_size*1.15):
                break
            result.append(rect); areas.append(best_area)
            small[best[1]:best[3], best[0]:best[2]] = False
        result = reading_rows(result, lambda rect: rect, max(10, font_size))
        if len(result) == 2:
            # Short translations use the first lobe alone. A connected empty
            # lobe should never take precedence over the actual source text.
            def overlap(rect):
                x, y, r, t = rect
                return max(0, min(r, x2)-max(x, x1))*max(0, min(t, y2)-max(y, y1))
            first, second = map(overlap, result)
            if first < .1 * second:
                result.reverse()
        return result

    original = fit(small.copy(), prefer_tall=repaired and y2-y1 > x2-x1)
    if len(original) != 1:
        return original or [fallback]
    x, y, r, t = original[0]
    # A connected light background can wrap around a face or panel border.
    # When its centre misses the text, search only within the text crop.
    if abs(x+r-x1-x2) > .8*(x2-x1) or abs(y+t-y1-y2) > .8*(y2-y1):
        small[:max(0, int(np.ceil((y1-by)/sy)))] = False
        small[:, :max(0, int(np.ceil((x1-bx)/sx)))] = False
        small[max(0, int((y2-by)/sy)):] = False
        small[:, max(0, int((x2-bx)/sx)):] = False
        local = fit(small, prefer_tall=y2-y1 > x2-x1)
        return local[:1] or [fallback]
    if r-x > 2*(t-y) and y2-y1 >= x2-x1:
        lobes = fit(small, prefer_tall=True)
        if len(lobes) == 2 and sum((c-a)*(d-b) for a,b,c,d in lobes) > 1.1*(r-x)*(t-y):
            return lobes
    return original


def group_geometry(candidates, groups):
    """Retain detector direction and the original glyph rectangle for each group."""
    geometry = {}
    for component, box in groups.items():
        members = []
        for candidate in candidates:
            x1,y1,x2,y2 = candidate.xyxy
            cx,cy = (x1+x2)/2,(y1+y2)/2
            if box[0] <= cx <= box[2] and box[1] <= cy <= box[3]:
                members.append(candidate)
        vertical = sum(bool(getattr(b, 'vertical', (b.xyxy[3]-b.xyxy[1]) > (b.xyxy[2]-b.xyxy[0])*1.4)) for b in members)
        geometry[component] = vertical > len(members)/2 if members else box[3]-box[1] > (box[2]-box[0])*1.4
    return geometry


def reliable_hint(box, hints, original='', horizontal=False):
    """Use independent system OCR for oblique captions and small handwritten text."""
    import unicodedata
    from difflib import SequenceMatcher

    def normalized(value):
        return ''.join(c for c in unicodedata.normalize('NFKC', value) if c.isalnum()).casefold()

    selected = []
    for hint in hints:
        x1,y1,x2,y2 = hint['box']
        overlap = max(0,min(box[2],x2)-max(box[0],x1))*max(0,min(box[3],y2)-max(box[1],y1))
        if hint['confidence'] >= (.3 if horizontal else .7) and overlap / max(1,(x2-x1)*(y2-y1)) >= .85:
            selected.append(hint)
    if not selected:
        return None
    wide = horizontal and box[2]-box[0] > (box[3]-box[1])*4
    if horizontal and len(selected) == 1:
        if not wide or selected[0]['confidence'] < .5 or len(selected[0]['text']) < 8:
            return None
    elif horizontal:
        if not any(h['confidence'] >= .9 for h in selected):
            return None
        selected = reading_rows(selected, lambda hint: hint['box'], float('inf'), right_to_left=False)
    else:
        # Reading along a vertical column is top to bottom, columns run RTL.
        def column(hint):
            x1, y1, x2, y2 = hint['box']
            return y1, -x2, y2, -x1
        selected = reading_rows(selected, column, float('inf'), right_to_left=False)
    text = ' '.join(h['text'] for h in selected)
    source, candidate = normalized(original), normalized(text)
    if len(candidate) < len(source):
        # A hint may cover only the beginning of a row or column. Even a
        # short omitted suffix can contain the negation of an entire sentence.
        axis = 0 if horizontal else 1
        start = max(box[axis], min(h['box'][axis] for h in selected))
        end = min(box[axis+2], max(h['box'][axis+2] for h in selected))
        if end - start < .85 * (box[axis+2]-box[axis]):
            return None
        if candidate in source:
            # A full-length hint may remove a repeated prefix or suffix.
            extra = len(source) - len(candidate)
            repeated = (source.startswith(candidate) and candidate.endswith(source[-extra:])
                        or source.endswith(candidate) and candidate.startswith(source[:extra]))
            return text if repeated else None
    if wide and len(selected) == 1:
        return text if SequenceMatcher(None, source, candidate).ratio() >= .55 else None
    # A single recognized column must never replace an entire multi-column caption.
    return text if len(text.replace(' ', '')) >= len(original.replace(' ', '')) * .85 else None


def confirm_fragments(ocr, image, box, text, original, hints, directory, budget, repairs=None):
    """Cross-check doubtful Vision fragments, without treating confidence as illegibility.

    Agreement with the independent full-block decoder needs no extra inference.
    Otherwise retry only the relevant line crop, at most four times per page.
    Disagreements remain explicit instead of replacing text with a new guess.
    """
    import unicodedata
    def normalized(value):
        return ''.join(c for c in unicodedata.normalize('NFKC', value) if c.isalnum())
    unknown, alternatives = [], {}
    for hint in hints:
        fragment = hint['text']
        if hint['confidence'] >= .5 or fragment not in text or not normalized(fragment):
            continue
        x1, y1, x2, y2 = hint['box']
        overlap = max(0, min(box[2], x2)-max(box[0], x1))*max(0, min(box[3], y2)-max(box[1], y1))
        if overlap < .85*max(1, (x2-x1)*(y2-y1)):
            continue
        target = normalized(fragment)
        if target in normalized(original):
            continue
        confirmed = False
        if budget[0] > 0 and not cancelled(directory):
            height, width = image.shape[:2]
            left, top = max(0, int(x1)), max(0, int(y1))
            right, bottom = min(width, int(x2+.999)), min(height, int(y2+.999))
            if right > left and bottom > top:
                budget[0] -= 1
                retry = recognize_crops(ocr, [image[top:bottom, left:right]])[0] or ''
                confirmed = normalized(retry) == target
                if (not confirmed and repairs is not None and text.count(fragment) == 1
                        and len(normalized(retry)) >= 3 and japanese_text(retry, {'ja'})):
                    alternatives[fragment] = retry
        if not confirmed and fragment not in unknown:
            unknown.append(fragment)
    # One confident row must not make a whole table of weak system readings
    # authoritative. Only use a disputed line if a full-block read agrees.
    full = normalized(original)
    if len(alternatives) >= 2 and budget[0] > 0 and not cancelled(directory):
        x, y, r, t = box
        budget[0] -= 1
        full += ' ' + normalized(recognize_crops(ocr, [255-image[y:t, x:r]])[0] or '')
    for fragment, retry in alternatives.items():
        if normalized(retry) in full:
            repairs[fragment] = retry
            unknown.remove(fragment)
    return unknown


def review_vertical_columns(ocr, image, gray, mask, box, font, text, budget):
    """Check dense runs of different doubled glyphs against the actual columns."""
    import numpy as np
    from difflib import SequenceMatcher

    # Short reactions, stutters and repeated words alone are not evidence.
    if len(text) < 12:
        return text, []
    pairs = [i for i, c in enumerate(text[:-1]) if c.isalnum() and c == text[i+1]]
    for first in pairs:
        cluster = [i for i in pairs if first <= i < first+7]
        if len({text[i] for i in cluster}) >= 3:
            break
    else:
        return text, []
    x, y, right, bottom = box
    ink = (gray[y:bottom, x:right] < 175) & (mask[y:bottom, x:right] > 0)
    edges = np.flatnonzero(np.diff(np.r_[False, ink.any(axis=0), False]))
    columns = []
    for left, end in edges.reshape(-1, 2):
        if columns and left-columns[-1][1] < max(2, int(font*.1)):
            columns[-1][1] = end
        else:
            columns.append([left, end])
    if not 3 <= len(columns) <= 8:
        return text, []
    crops = []
    pad = max(1, round(font*.1))
    for left, end in reversed(columns):
        rows = np.flatnonzero(ink[:, left:end].any(axis=1))
        if end-left < font/4 or rows[-1]+1-rows[0] < font:
            return text, []
        crop = image[y+rows[0]:y+rows[-1]+1, x+left:x+end]
        crops.append(np.pad(crop, ((pad, pad), (pad, pad), (0, 0)), constant_values=255))
    unresolved = [text[first:cluster[-1]+2]]
    if budget[0] <= 0:
        return text, unresolved
    budget[0] -= 1
    readings = recognize_crops(ocr, crops)
    if len(readings) != len(crops):
        raise ValueError('识字复核结果数量不完整')
    retry = join_readings(readings)
    if (not retry or any(not japanese_text(part, {'ja'}) for part in readings)
            or any(c.isalnum() and c == retry[i+1] for i, c in enumerate(retry[:-1]))
            or SequenceMatcher(None, text, retry).ratio() < .75):
        return text, unresolved
    return retry, []


def reconcile_fragments(ocr, image, box, text, hints, directory, budget):
    """Confirm a single disputed glyph in otherwise matching dialogue.

    Whole-line agreement is free. A strong system reading can nominate a local
    disagreement, but only another crop decode may correct it. This also works
    for closed balloons and vertical columns, without replacing their full text
    with an incomplete system-OCR line. Shared page budget bounds extra decoding.
    """
    import unicodedata
    def normalized(value):
        return ''.join(c for c in unicodedata.normalize('NFKC', value) if c.isalnum())
    uncertain = []
    for hint in hints:
        target = normalized(hint['text'])
        if hint['confidence'] < .95 or not 4 <= len(target) <= 24 or budget[0] <= 0:
            continue
        x1, y1, x2, y2 = hint['box']
        overlap = max(0, min(box[2], x2)-max(box[0], x1))*max(0, min(box[3], y2)-max(box[1], y1))
        if overlap < .9*max(1, (x2-x1)*(y2-y1)):
            continue
        # Preserve source character offsets while ignoring only punctuation and
        # spacing. Multi-codepoint normalizations are not safe edit candidates.
        mapped = [(i, normalized(c)) for i, c in enumerate(text)]
        if any(len(value) > 1 for _, value in mapped):
            continue
        mapped = [(i, value) for i, value in mapped if value]
        source = ''.join(value for _, value in mapped)
        if target in source:
            continue
        matches = []
        for offset in range(len(source)-len(target)+1):
            fragment = source[offset:offset+len(target)]
            if sum(a != b for a, b in zip(fragment, target)) == 1:
                matches.append((offset, fragment))
        # Repeated or weakly matching text is not enough evidence for a repair.
        if len(matches) != 1 or cancelled(directory):
            continue
        offset, original = matches[0]
        height, width = image.shape[:2]
        left, top = max(0, int(x1)), max(0, int(y1))
        right, bottom = min(width, int(x2+.999)), min(height, int(y2+.999))
        if right <= left or bottom <= top:
            continue
        budget[0] -= 1
        retry = normalized(recognize_crops(ocr, [image[top:bottom, left:right]])[0] or '')
        if retry == target:
            # Correct only the one glyph confirmed by both independent readings.
            index = next(i for i, (a, b) in enumerate(zip(original, target)) if a != b)
            position = mapped[offset+index][0]
            text = text[:position] + target[index] + text[position+1:]
        elif retry != original:
            first, last = mapped[offset][0], mapped[offset+len(target)-1][0]+1
            fragment = text[first:last]
            if fragment not in uncertain:
                uncertain.append(fragment)
    return text, uncertain


def restore_voicing(text, box, hints):
    """Recover dropped dakuten only where independent OCR reads the same phrase."""
    import unicodedata
    def base(value):
        return ''.join(c for c in unicodedata.normalize('NFD', value) if c not in '\u3099\u309a')
    for hint in hints:
        phrase = unicodedata.normalize('NFKC', hint['text']).replace(' ', '')
        x1,y1,x2,y2 = hint['box']
        overlap = max(0,min(box[2],x2)-max(box[0],x1))*max(0,min(box[3],y2)-max(box[1],y1))
        if len(phrase) < 4 or overlap/max(1,(x2-x1)*(y2-y1)) < .85:
            continue
        for start in range(len(text)-len(phrase)+1):
            part = text[start:start+len(phrase)]
            if part != phrase and base(part) == base(phrase):
                before = sum(c in '\u3099\u309a' for c in unicodedata.normalize('NFD', part))
                after = sum(c in '\u3099\u309a' for c in unicodedata.normalize('NFD', phrase))
                if after == before+1:
                    text = text[:start]+phrase+text[start+len(phrase):]
    return text


class BackgroundRestorer:
    """One local CPU LaMa model, reused for textured lettering regions."""
    def __init__(self, path):
        self.path = path
        self.model = None

    def prepare(self):
        if self.path is not None:
            import torch
            if self.path.exists():
                self.model = torch.jit.load(str(self.path), map_location='cpu').eval()
            self.path = None

    def __call__(self, image, mask):
        import cv2
        import numpy as np
        import torch
        self.prepare()
        if self.model is None:
            return cv2.inpaint(image, mask, 3, cv2.INPAINT_TELEA)
        height, width = mask.shape
        # These are local lettering crops, not whole pages. Keep enough detail
        # for screentones and thin outlines before returning to screen pixels.
        scale = min(1., 512 / max(height, width))
        size = (max(8, round(width*scale)), max(8, round(height*scale)))
        small = cv2.resize(image, size, interpolation=cv2.INTER_AREA) if scale < 1 else image
        holes = cv2.resize(mask, size, interpolation=cv2.INTER_NEAREST) if scale < 1 else mask
        h, w = holes.shape
        rgb = cv2.copyMakeBorder(small[:, :, ::-1], 0, (-h)%8, 0, (-w)%8, cv2.BORDER_REFLECT)
        holes = cv2.copyMakeBorder(holes, 0, (-h)%8, 0, (-w)%8, cv2.BORDER_CONSTANT)
        values = torch.from_numpy(np.ascontiguousarray(rgb)).permute(2,0,1).unsqueeze(0).float()/255
        binary = torch.from_numpy(holes).unsqueeze(0).unsqueeze(0).float()/255
        with torch.inference_mode():
            output = self.model(values, binary)
        restored = np.clip(output[0].permute(1,2,0).numpy()*255, 0, 255).astype(np.uint8)[:h,:w,::-1]
        return cv2.resize(restored, (width,height), interpolation=cv2.INTER_CUBIC) if scale < 1 else restored


def surrounding_flat_color(image, box, mask):
    """Verify a small caption's background without sampling a neighboring glyph."""
    import numpy as np
    x1, y1, x2, y2 = box
    bands = [image[max(0,y1-3):y1, x1:x2], image[y2:y2+3, x1:x2],
             image[y1:y2, max(0,x1-3):x1], image[y1:y2, x2:x2+3]]
    samples = [band.reshape(-1, 3) for band in bands if band.size >= 36]
    if len(samples) < 3:
        return None
    color = np.median(np.concatenate(samples), axis=0)
    consistent = lambda pixels: np.max(np.abs(pixels.astype(float)-color), axis=1) <= 10
    if sum(np.mean(consistent(band)) >= .95 for band in samples) < 3:
        return None
    background = image[y1:y2, x1:x2][mask == 0]
    if len(background) < 12 or np.mean(consistent(background)) < .90:
        return None
    return color


def caption_edge_ink(image, box, text, hints, font, mask, labels, stats):
    """Extend only the erasure patch for verified glyphs clipped by a line crop."""
    import numpy as np
    from unicodedata import normalize
    if not hints or len(text) < 2:
        return box, []
    x, y, r, t = box
    crop = labels[y:t, x:r]
    edges = np.unique(np.concatenate((crop[0], crop[-1], crop[:, 0], crop[:, -1])))
    if not edges.any():
        return box, []
    # Require a second reading of this same line. The detector rectangle
    # remains the stable ID and layout region for saved translations.
    phrase = normalize('NFKC', text)
    for hint in hints:
        a, b, c, d = hint['box']
        if (c > a and d > b and hint['confidence'] >= .9 and normalize('NFKC', hint['text']) == phrase
                and max(abs(x-a), abs(y-b), abs(r-c), abs(t-d)) <= font*.6):
            break
    else:
        return box, []
    left, top, right, bottom = box
    ink = []
    for label in edges[edges > 0]:
        u, v, w, h, _ = map(int, stats[label])
        # A continuing panel edge or a line outside both readings is artwork.
        if (max(w, h) > 1.65*font or max(x-u, y-v, u+w-r, v+h-t) > font*.25
                or max(a-u, b-v, u+w-c, v+h-d) > font*.25):
            continue
        region = labels[v:v+h, u:u+w] == label
        if np.mean(mask[v:v+h, u:u+w][region] > 0) < .5:
            # The detector can miss an entire horizontal stroke. Only accept
            # one at the expected character centre, never an arbitrary rule.
            advance = (c-a)/len(phrase)
            slot = (u+w/2-a)/advance
            if not (.45*font <= w <= 1.5*font and h <= font*.25
                    and abs(v+h/2-(b+d)/2) <= font*.3 and 0 <= slot < len(phrase)
                    and abs(slot-int(slot)-.5) <= .28 and phrase[int(slot)] in '一ー'):
                continue
        ink.append(int(label))
        left, top = max(0, min(left, u-2)), max(0, min(top, v-2))
        right, bottom = min(labels.shape[1], max(right, u+w+2)), min(labels.shape[0], max(bottom, v+h+2))
    if not ink:
        return box, []
    # Do not expose a neighbouring border or caption to mask dilation.
    bands = (labels[top:y, left:right], labels[t:bottom, left:right],
             labels[y:t, left:x], labels[y:t, r:right])
    if any(band.size and not np.isin(band, [0, *ink]).all() for band in bands):
        return box, []
    target = [left, top, right, bottom]
    paper = surrounding_flat_color(image, target, mask[top:bottom, left:right])
    return (target, ink) if paper is not None and min(paper) >= 215 else (box, [])


def bubble_fill_region(labels, stats, component):
    """An inset balloon interior; its outline is never an erasure target."""
    import cv2
    import numpy as np
    x, y, w, h, _ = [int(v) for v in stats[component]]
    interior, _ = balloon_interior(labels, stats, component)
    interior = cv2.erode(interior, np.ones((3, 3), np.uint8))
    # A screen of tiny, repeated holes is printed halftone, not a flat
    # balloon. Filling it with white would erase the texture around a glyph.
    holes = (interior > 0) & (labels[y:y+h, x:x+w] != component)
    if np.count_nonzero(holes) >= 64:
        areas = cv2.connectedComponentsWithStats(holes.astype(np.uint8))[2][1:, cv2.CC_STAT_AREA]
        dots = areas[(areas >= 2) & (areas <= 12)]
        if len(dots) >= 64 and dots.sum() >= .03*cv2.countNonZero(interior):
            interior.fill(0)
    return (x, y, w, h), interior


def complete_glyphs(gray, mask, font_size, light=False, background=None, protect_edges=False):
    """Recover antialiased strokes and nearby punctuation without following art lines."""
    import cv2
    import numpy as np
    threshold = max(35, float(background)+18) if light else min(225, float(background)-18)
    foreground = gray > threshold if light else gray < threshold
    count, labels, stats, _ = cv2.connectedComponentsWithStats(foreground.astype(np.uint8), connectivity=8)
    near = cv2.dilate(mask, np.ones((max(3, round(font_size*.45)) | 1,)*2, np.uint8)) > 0
    recovered = mask.copy()
    for component in range(1, count):
        x, y, w, h, area = [int(v) for v in stats[component]]
        # A panel border or a strand continuing outside the text box is not a
        # missing glyph. Both seeded components and recovered dots obey this.
        if max(w, h) > font_size*2.2 or area > font_size**2*2:
            continue
        if protect_edges and (x == 0 or y == 0 or x+w == gray.shape[1] or y+h == gray.shape[0]):
            continue
        region = labels[y:y+h, x:x+w] == component
        if np.any(mask[y:y+h, x:x+w][region]) or (area >= 2 and np.any(near[y:y+h, x:x+w][region])):
            pixels = region if area <= max(9, font_size**2*.08) else region & near[y:y+h, x:x+w]
            recovered[y:y+h, x:x+w][pixels] = 255
    return recovered


def protect_art_lines(gray, original_mask, repair_mask, font_size):
    """Keep visible thin lines that continue beyond an open lettering crop."""
    import cv2
    import numpy as np
    count, labels, stats, _ = cv2.connectedComponentsWithStats((gray < 135).astype(np.uint8), connectivity=8)
    protected = np.zeros(gray.shape, np.uint8)
    for component in range(1, count):
        x, y, w, h, area = [int(v) for v in stats[component]]
        edge = x == 0 or y == 0 or x+w == gray.shape[1] or y+h == gray.shape[0]
        if not edge or max(w, h) < font_size*.8 or area/(w*h) > .65:
            continue
        region = labels[y:y+h, x:x+w] == component
        if np.mean(original_mask[y:y+h, x:x+w][region] > 0) > .05:
            continue
        protected[y:y+h, x:x+w][region & (original_mask[y:y+h, x:x+w] == 0)] = 255
    protected = cv2.dilate(protected, np.ones((3, 3), np.uint8))
    return cv2.bitwise_and(repair_mask, cv2.bitwise_not(protected))


def flat_repair_ring(image, box, mask):
    """Check the entire perimeter of the final holes, including outside the crop."""
    import cv2
    import numpy as np
    x, y, r, t = box
    radius = 4
    if min(x, y, image.shape[1]-r, image.shape[0]-t) < radius:
        return None
    holes = cv2.copyMakeBorder(mask, radius, radius, radius, radius, cv2.BORDER_CONSTANT)
    ring = cv2.dilate(holes, np.ones((2*radius+1,)*2, np.uint8)) > holes
    pixels = image[y-radius:t+radius, x-radius:r+radius][ring]
    # No outliers: even a single continuing stroke or screentone dot
    # crossing the ring must keep the ordinary artwork reconstruction.
    if len(pixels) >= 64 and np.max(np.ptp(pixels, axis=0)) <= 4:
        return np.median(pixels, axis=0)
    return None


def folded_paper(image, box, mask):
    """Recover the soft vertical shadow of a book fold underneath printed ink."""
    import cv2
    import numpy as np
    x, y, r, t = box
    if t-y < 2*(r-x) or y < 6 or t+6 > len(image) or not np.any(mask):
        return None
    # Measure the same profile independently above and below the lettering.
    # A dark frame, a sharp rule, or a moving/uneven shadow is not a fold.
    strips = np.concatenate((image[y-6:y, x:r], image[t:t+6, x:r]))
    if np.max(np.ptp(strips, axis=0)) > 4:
        return None
    profile = np.rint(np.median(strips, axis=0)).astype(np.int16)
    tone = profile.min(axis=1)
    valley = int(tone.argmin())
    if (not 175 <= tone[valley] <= 230 or np.mean(tone >= 240) < .7
            or min(tone[0], tone[-1]) < 240 or np.max(np.abs(np.diff(tone))) > 24
            or np.any(np.diff(tone[:valley+1]) > 2) or np.any(np.diff(tone[valley:]) < -2)):
        return None
    # Each column must also show the measured paper *inside* the crop.
    # A crossing line, missing glyph or screentone invalidates this shortcut.
    crop = image[y:t, x:r]
    support = cv2.dilate(mask, np.ones((5, 5), np.uint8)) > 0
    if (np.any(support[[0, -1]]) or np.any(support[:, [0, -1]])
            or np.max(support.mean(axis=0)) > .95 or np.max(np.ptp(crop, axis=2)) > 10):
        return None
    delta = profile - crop
    ink = delta.min(axis=2) > 24
    changed = np.max(np.abs(delta), axis=2) > 4
    if (np.any(changed & ~support) or np.any(ink & (mask == 0))
            or np.mean(ink[mask > 0]) < .45):
        return None
    # Keep two pixels of original paper around the restored strokes so that
    # resampling the overlay cannot blend the old ink back through its alpha.
    restored = np.where(changed[:, :, None], profile, crop).astype(np.uint8)
    alpha = cv2.dilate(changed.astype(np.uint8), np.ones((5, 5), np.uint8))*255
    return restored, alpha


def replacement_patch(image, text_mask, box, ink_labels=None, ink_ids=(), open_text=False, restorer=None,
                      font_size=None, bubble_region=None):
    """Separate background sampling, glyph coverage, and the protected balloon boundary."""
    import cv2
    import numpy as np
    x1, y1, x2, y2 = box
    crop = image[y1:y2, x1:x2]
    mask = (text_mask[y1:y2, x1:x2] > 0).astype(np.uint8) * 255
    gray = cv2.cvtColor(crop, cv2.COLOR_BGR2GRAY)
    if open_text and font_size is None:
        # The neural mask may include gaps between letters. Erase the ink and
        # its antialiasing fringe, leaving artwork visible through those gaps.
        foreground = (gray < 190) if np.median(gray) >= 145 else (gray > 165)
        support = cv2.dilate(foreground.astype(np.uint8), np.ones((3, 3), np.uint8)) * 255
        mask = cv2.bitwise_and(mask, support)
    if ink_labels is not None and ink_ids:
        extra = np.isin(ink_labels[y1:y2, x1:x2], ink_ids).astype(np.uint8) * 255
        extra = cv2.dilate(extra, np.ones((3, 3), np.uint8), iterations=1)
        mask = cv2.bitwise_or(mask, extra)
    flat_color = None
    safe = None
    if bubble_region is not None:
        (bx, by, bw, bh), interior = bubble_region
        safe = np.zeros(mask.shape, np.uint8)
        ix1, iy1, ix2, iy2 = max(x1, bx), max(y1, by), min(x2, bx+bw), min(y2, by+bh)
        if ix2 > ix1 and iy2 > iy1:
            safe[iy1-y1:iy2-y1, ix1-x1:ix2-x1] = interior[iy1-by:iy2-by, ix1-bx:ix2-bx]
        # Sample the full balloon, excluding every detected word and its gray
        # fringe, instead of a small ring that can contain a neighboring glyph.
        text = text_mask[by:by+bh, bx:bx+bw]
        excluded = cv2.dilate((text > 0).astype(np.uint8), np.ones((5, 5), np.uint8))
        pixels = image[by:by+bh, bx:bx+bw][(interior > 0) & (excluded == 0)]
        if len(pixels) >= 32:
            color = np.median(pixels, axis=0)
            if np.mean(np.max(np.abs(pixels.astype(float)-color), axis=1) <= 10) >= .97:
                flat_color = color
    if open_text and font_size is not None:
        flat_color = surrounding_flat_color(image, box, mask)
        # A dark caption may touch a white panel border. Recover its light
        # glyphs from the dominant dark interior, not that exterior border.
        pixels = crop[mask == 0]
        if flat_color is None and len(pixels) >= 32:
            color = np.median(pixels, axis=0)
            close = np.max(np.abs(pixels.astype(float)-color), axis=1) <= 12
            if np.max(color) < 48 and np.mean(close) >= .72 and np.max(np.std(pixels[close], axis=0)) < 6:
                flat_color = color
    outlined = protected = None
    if open_text and font_size is not None and max(mask.shape) >= 3*font_size:
        protected = np.zeros(mask.shape, bool)
        outlined = outlined_ink(crop, mask, protected)
    paper = white_paper(crop, outlined) if outlined is not None else None
    if paper is not None:
        flat_color = paper
    fold = None
    if open_text and font_size is not None and flat_color is None and outlined is None:
        fold = folded_paper(image, box, mask)
        if fold is not None:
            flat_color, mask = fold
    large = max(32, image.shape[0]*.036)
    if open_text and flat_color is None and font_size is not None and font_size >= large:
        # Large decorative lettering hides too much line art to validate a
        # reconstructed background. Keep the source; its translation remains
        # available in the existing bubble editor. The relative-size check
        # keeps this decision consistent between 1x and Retina captures.
        if outlined is None or font_size > large*1.2:
            return None
    if paper is not None:
        mask = cv2.dilate(outlined.astype(np.uint8), np.ones((5, 5), np.uint8))*255
    elif outlined is not None:
        # The detector often misses small ruby and the entire white contour.
        # Leaving even part of that contour supplies false edges to LaMa.
        radius = max(2, round(font_size*.19))
        disk = cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (2*radius+1,)*2)
        mask = cv2.dilate(outlined.astype(np.uint8), disk)*255
        mask = cv2.morphologyEx(mask, cv2.MORPH_CLOSE, disk)
    elif font_size is not None and fold is None and np.any(mask):
        background = float(np.mean(flat_color)) if flat_color is not None else float(np.median(gray))
        mask = complete_glyphs(gray, mask, font_size, light=background < 100, background=background,
                               protect_edges=open_text and flat_color is None)
        if open_text:
            radius = max(2, min(6, int(np.ceil(font_size*.09))))
            mask = cv2.dilate(mask, np.ones((radius*2+1,)*2, np.uint8))
            if flat_color is None:
                mask = protect_art_lines(gray, text_mask[y1:y2, x1:x2], mask, font_size)
        elif flat_color is not None:
            mask = cv2.dilate(mask, np.ones((3, 3), np.uint8))
    if safe is not None:
        mask = cv2.bitwise_and(mask, safe*255)
    if protected is not None:
        mask[protected] = 0
    if open_text and font_size is None:
        # Include white outlines around black letters, not just their dark cores.
        mask = cv2.dilate(mask, np.ones((7, 7), np.uint8))
    if open_text and np.mean(mask > 0) > .95 and font_size is not None and 6 <= font_size <= 18:
        # Tiny flat captions still need a sparse, bounded erasure layer.
        smaller = cv2.dilate((text_mask[y1:y2, x1:x2] > 0).astype(np.uint8)
                            & (gray < 190 if np.median(gray) >= 145 else gray > 165),
                            np.ones((3, 3), np.uint8))*255
        color = surrounding_flat_color(image, box, smaller)
        if color is not None and np.mean(smaller > 0) <= .95:
            mask, flat_color = smaller, color
    if not np.any(mask) or np.mean(mask > 0) > .95:
        return None
    if flat_color is None and open_text and font_size is not None:
        # Adjacent columns and frames can spoil the outer box samples even
        # when every stroke is surrounded by the same solid paper.
        flat_color = flat_repair_ring(image, box, mask)
    if flat_color is None and font_size is None:
        ring = cv2.dilate(mask, np.ones((11, 11), np.uint8)) > 0
        background = crop[ring & (mask == 0)]
        if len(background) >= 12 and np.max(np.std(background, axis=0)) < 10:
            flat_color = np.median(background, axis=0)
    if flat_color is not None:
        restored = np.empty_like(crop); restored[:] = flat_color
    else:
        pad = max(32, min(128, max(min(x2-x1,y2-y1), round((font_size or 0)*2))))
        left, top = max(0,x1-pad), max(0,y1-pad)
        right, bottom = min(image.shape[1],x2+pad), min(image.shape[0],y2+pad)
        context = image[top:bottom,left:right]
        if open_text and font_size is not None:
            # Neighboring lettering must not become texture for this repair. It is
            # hidden from the model but only this block's alpha is pasted back.
            context_mask = cv2.dilate((text_mask[top:bottom,left:right] > 0).astype(np.uint8),
                                      np.ones((3, 3), np.uint8))*255
        else:
            context_mask = np.zeros(context.shape[:2], np.uint8)
        context_mask[y1-top:y2-top,x1-left:x2-left] = mask
        restored = (restorer(context, context_mask) if open_text and restorer is not None
                    else cv2.inpaint(context, context_mask, 3, cv2.INPAINT_TELEA))
        restored = restored[y1-top:y2-top,x1-left:x2-left]
    if outlined is not None:
        # Give the restorer room to infer the background, but paste only on
        # the lettering and its light outline, never the underlying dark art.
        dark = ((gray < 145) & ~outlined).astype(np.uint8)
        mask[cv2.erode(dark, np.ones((5, 5), np.uint8)) > 0] = 0
    patch = cv2.cvtColor(restored, cv2.COLOR_BGR2BGRA)
    patch[:, :, 3] = mask
    patch[mask == 0, :3] = 0
    ok, encoded = cv2.imencode('.png', patch)
    return base64.b64encode(encoded).decode('ascii') if ok else None


def text_column(block):
    x1, y1, x2, y2 = block.xyxy
    return bool(getattr(block, 'vertical', y2-y1 > (x2-x1)*1.4))


def neighboring_text(first, second, labels, component):
    """Use the connected white region as a prior, then compare text geometry."""
    a, b = first.xyxy, second.xyxy
    width = min(a[2]-a[0], b[2]-b[0])
    height = min(a[3]-a[1], b[3]-b[1])
    x_overlap = min(a[2], b[2]) - max(a[0], b[0])
    y_overlap = min(a[3], b[3]) - max(a[1], b[1])
    if x_overlap > .6*width and y_overlap > .6*height:
        return True
    vertical = text_column(first)
    if vertical != text_column(second):
        return False
    font = max(6, min(first.font_size, second.font_size))
    if max(first.font_size, second.font_size) > 2.3*font:
        return False
    span, cross = (y_overlap, x_overlap) if vertical else (x_overlap, y_overlap)
    length, breadth = (height, width) if vertical else (width, height)
    if span >= -.75*font and cross >= .55*breadth:
        return True
    if span < .2*length or cross < -3*font:
        return False
    if cross >= 0:
        return True
    # Check straight paths between the columns/rows. A small break in an
    # outline connects components, but most paths still cross the black rim.
    a, b = [list(map(int, rectangle)) for rectangle in (a, b)]
    if vertical:
        corridor = labels[max(a[1], b[1]):min(a[3], b[3]), min(a[2], b[2]):max(a[0], b[0])]
        axis = 1
    else:
        corridor = labels[min(a[3], b[3]):max(a[1], b[1]), max(a[0], b[0]):min(a[2], b[2])]
        axis = 0
    return corridor.size > 0 and (corridor == component).all(axis=axis).mean() >= .45


def group_candidates(candidates, labels, stats, exterior, excluded=None, shared=None):
    """Group closed bubbles, but retain unrenderable text for OCR/translation."""
    import numpy as np
    height, width = labels.shape
    groups, font_sizes, languages = {}, {}, {}
    interiors = {}
    if excluded is None:
        excluded = {}

    def exclude(reason):
        excluded[reason] = excluded.get(reason, 0) + 1

    def add(key, box, block):
        font_sizes[key] = max(font_sizes.get(key, 0), float(block.font_size))
        languages.setdefault(key, set()).add(block.language)
        if key not in groups:
            groups[key] = box
            return
        old = groups[key]
        groups[key] = [min(old[0], box[0]), min(old[1], box[1]), max(old[2], box[2]), max(old[3], box[3])]
    typical_font = np.median([float(b.font_size) for b in candidates if float(b.font_size) >= 6] or [20])
    # Count each detector crop once. At most one interior can own 55% or
    # more, which is the same test used for grouping and total text area.
    component_text_area, owners = {}, {}
    for index, block in enumerate(candidates):
        if block.language == 'eng':
            exclude('language')
            continue
        x1, y1, x2, y2 = map(int, block.xyxy)
        x1, y1, x2, y2 = max(0, x1), max(0, y1), min(width, x2), min(height, y2)
        if x2 <= x1 or y2 <= y1:
            continue
        region = labels[y1:y2, x1:x2]
        values, counts = np.unique(region, return_counts=True)
        winner = counts.argmax()
        component = int(values[winner])
        if component in exterior or counts[winner] / region.size < .55:
            component = 0
        else:
            component_text_area[component] = component_text_area.get(component, 0) + region.size
        owners[index] = (x1, y1, x2, y2, component)
    japanese_boxes = [(b.xyxy, float(b.font_size)) for b in candidates if b.language == 'ja']
    for index, (x1, y1, x2, y2, component) in owners.items():
        block = candidates[index]
        closed = component > 0
        margin = max(4, int(float(block.font_size) * .20))
        if not closed:
            # A tight detector box can be mostly ink. Its surrounding ring still
            # identifies the bubble, so all lines share one OCR crop and patch.
            ring_box = labels[max(0, y1-margin):min(height, y2+margin),
                              max(0, x1-margin):min(width, x2+margin)]
            ring = np.concatenate((ring_box[0], ring_box[-1], ring_box[:, 0], ring_box[:, -1]))
            ring_values, ring_counts = np.unique(ring, return_counts=True)
            choices = [(int(n), int(v)) for v, n in zip(ring_values, ring_counts) if int(v) not in exterior]
            ring_count, ring_component = max(choices) if choices else (0, 0)
            if ring_component > 0 and ring_count / len(ring) >= .85:
                bx, by, bw, bh, _ = stats[ring_component]
                if bx <= x1 < x2 <= bx+bw and by <= y1 < y2 <= by+bh:
                    component, closed = ring_component, True
        if closed:
            bx, by, bw, bh, area = stats[component]
            text_area = max((x2-x1)*(y2-y1), component_text_area.get(component, 0))
            closed = 100 <= area <= min(width * height * .85, max(text_area*7, float(block.font_size)**2*20))
            # A large effect printed across panel whitespace is not a speech balloon.
            if float(block.font_size) > max(40, typical_font * 2):
                closed = False
        if getattr(block, 'recovered', False):
            # Recovery islands are individual text lines, not evidence that all
            # whitespace connected behind them belongs to a single speech bubble.
            closed = False
        has_lines = len(getattr(block, 'lines', [])) > 0
        if not closed and block.language != 'ja' and not has_lines and not getattr(block, 'recovered', False):
            # Curved lettering often has an unknown language label. Nearby
            # Japanese dialogue can confirm its reading context; isolated URL/UI
            # text still needs independent Japanese evidence from system OCR.
            near_japanese = any(
                max(float(other[0])-x2, x1-float(other[2]), 0) ** 2
                + max(float(other[1])-y2, y1-float(other[3]), 0) ** 2
                <= (max(float(block.font_size), font) * 1.25) ** 2
                for other, font in japanese_boxes)
            if not near_japanese:
                exclude('isolated')
                continue
        if closed:
            box = [max(int(bx)+2, x1-margin), max(int(by)+2, y1-margin),
                   min(int(bx+bw)-2, x2+margin), min(int(by+bh)-2, y2+margin)]
        else:
            component = -index-1
            box = [max(0, x1-margin), max(0, y1-margin), min(width, x2+margin), min(height, y2+margin)]
        if box[2] <= box[0] or box[3] <= box[1]:
            continue
        if closed:
            interiors.setdefault(component, []).append((index, box, block))
        else:
            add(component, box, block)
    for component, members in interiors.items():
        clusters = []
        for member in members:
            nearby = [cluster for cluster in clusters if any(
                neighboring_text(member[2], value[2], labels, component) for value in cluster)]
            combined = [member]
            for cluster in nearby:
                clusters.remove(cluster)
                combined.extend(cluster)
            clusters.append(combined)
        for cluster in clusters:
            # A leaking outline can connect multiple balloons. Keep separate
            # crops while retaining evidence for safe local background repair.
            key = component if len(clusters) == 1 else -min(member[0] for member in cluster)-1
            if shared is not None and key < 0:
                shared[key] = component
            for _, box, block in cluster:
                add(key, box, block)
    return groups, font_sizes, languages


def japanese_text(text, languages):
    # Kana is direct evidence; the detector's Japanese label also permits kanji-only dialogue.
    return not unresolved_mark(text) and not punctuation_only(text) and (any('\u3040' <= char <= '\u30ff' for char in text) or (
        'ja' in languages and any('\u3400' <= char <= '\u9fff' for char in text))
    )


def reading_groups(groups, font_sizes):
    """Retain captions anywhere on the page, excluding tiny thumbnail lettering."""
    minimum = 6
    return {c: box for c, box in groups.items() if font_sizes[c] >= minimum}


def nearby_ink_ids(ink_labels, nearby):
    """Only inspect connected components near this bubble, not the whole page."""
    import numpy as np
    height, width = ink_labels.shape
    x1, y1, x2, y2 = nearby
    region = ink_labels[max(0, int(y1)):min(height, int(y2)+1),
                        max(0, int(x1)):min(width, int(x2)+1)]
    return np.unique(region[region > 0])


def unique_blocks(blocks):
    """A detector box and a balloon group can describe the same printed words."""
    import unicodedata
    from difflib import SequenceMatcher
    def key(text):
        return ''.join(c for c in unicodedata.normalize('NFKC', text) if unicodedata.category(c)[0] in 'LN')
    keys = {id(block): key(block['text']) for block in blocks}
    result = []
    # Closed balloons still win exact duplicates. Among open captions, check
    # whole lines before nested fragments, then restore the original order.
    for block in sorted(blocks, key=lambda b: (b['textStyle'] is not None, -len(keys[id(b)]))):
        text = keys[id(block)]
        box = block['bounds']
        duplicate = False
        for old in result:
            whole = keys[id(old)]
            same_caption = (block['textStyle'] is not None and old['textStyle'] is not None
                            and block.get('vertical') == old.get('vertical'))
            nested = same_caption and 3 <= len(text) < len(whole) and text in whole
            if whole != text and not nested and not (same_caption and len(text) >= 12):
                continue
            other = old['bounds']
            overlap = max(0, min(box['x']+box['width'], other['x']+other['width'])-max(box['x'],other['x'])) * max(0, min(box['y']+box['height'],other['y']+other['height'])-max(box['y'],other['y']))
            area, other_area = box['width']*box['height'], other['width']*other['height']
            if whole == text:
                duplicate = overlap > .5 * min(area, other_area)
            elif nested and area <= .65*other_area:
                duplicate = overlap >= .95*area
            else:
                # Two nearly identical crops can disagree on a few glyphs.
                duplicate = (len(text) >= 12 and overlap >= .85*max(area, other_area)
                             and SequenceMatcher(None, text, whole).ratio() >= .9)
            if duplicate:
                break
        if not duplicate:
            result.append(block)
    accepted = {id(block) for block in result}
    seen, ordered = set(), []
    for block in blocks:
        if id(block) in accepted and block['id'] not in seen:
            seen.add(block['id']); ordered.append(block)
    return ordered


def opening_blocks(blocks):
    # Keep the first request short even when the whole first OCR batch is
    # readable. A long opening can finish after the rest of the page.
    verified = [b for b in unique_blocks(blocks) if b['textStyle'] is None]
    return verified[:4] if len(verified) >= 3 else []


def completed_patch(future):
    if future is not None and future.done() and not future.cancelled() and future.exception() is None:
        return future.result()


def closed_patch(block, patches):
    if block['textStyle'] is None:
        return completed_patch(patches.get(block['id']))


def publish_text(directory, page, patches, name='text'):
    """Attach only finished, safe patches to verified text and saved edits."""
    if cancelled(directory):
        return
    ready = set()
    def snapshot(block):
        patch = closed_patch(block, patches)
        if patch is not None:
            ready.add(block['id'])
        return dict(block, replacementPNG=patch, replacementAllowed=patch is not None)

    draft = dict(page, blocks=[snapshot(b) for b in page['blocks']])
    if page.get('skippedBlocks'):
        draft['skippedBlocks'] = [snapshot(b) for b in page['skippedBlocks']]
    write_json(directory, name, draft)
    return ready


def preserve_overlapping_lettering(blocks, text_mask=None, source_boxes=None):
    """An effect split into overlapping boxes must not be erased only halfway."""
    opened = [block for block in blocks if block.get('textStyle') is not None]

    def touches_lettering(bounds, retained):
        # The repair covers the padded crop, but only actual lettering in the
        # retained region needs protection. Do not mistake two blank margins
        # for a shared stroke. Vision-only captions may have no mask at all:
        # keep their original detector rectangle protected in that case.
        if text_mask is None or not source_boxes or retained['id'] not in source_boxes:
            return True
        height, width = text_mask.shape
        x, y, r, t = source_boxes[retained['id']]
        x, y, r, t = max(0, int(x)), max(0, int(y)), min(width, round(r)), min(height, round(t))
        left = max(x, round(bounds['x']*width/1000))
        top = max(y, round(bounds['y']*height/1000))
        right = min(r, round((bounds['x']+bounds['width'])*width/1000))
        bottom = min(t, round((bounds['y']+bounds['height'])*height/1000))
        if right <= left or bottom <= top:
            return False
        return text_mask[top:bottom, left:right].any() or not text_mask[y:t, x:r].any()

    changed = True
    while changed:
        changed = False
        retained = [b for b in opened if not b.get('replacementAllowed')]
        for block in opened:
            if not block.get('replacementAllowed'):
                continue
            a = block['bounds']
            for other in retained:
                b = other['bounds']
                overlap = max(0, min(a['x']+a['width'], b['x']+b['width'])-max(a['x'], b['x'])) \
                    * max(0, min(a['y']+a['height'], b['y']+b['height'])-max(a['y'], b['y']))
                if (overlap > .1*min(a['width']*a['height'], b['width']*b['height'])
                        and touches_lettering(a, other)):
                    block.update(replacementPNG=None, replacementAllowed=False)
                    changed = True
                    break


def collect_patches(directory, result, missed, patches, ready, text_mask, source_boxes):
    """Stream only patches that would survive if every pending repair failed."""
    required = {b['id'] for b in result}
    # A closed repair for a saved edit may finish between ordinary patches.
    # Observe those futures while working, but never hold the page for them.
    pending = [(b, patches[b['id']]) for b in result + missed
               if (b['id'] in required or b['textStyle'] is None) and patches.get(b['id']) is not None]
    for block in result + missed:
        block.update(replacementPNG=None, replacementAllowed=False)
    closed, sent_open, dirty = {}, set(), set()
    next_update = {'closed': 0., 'open': 0.}
    while pending and not cancelled(directory):
        remaining = []
        for block, future in pending:
            if not future.done():
                remaining.append((block, future))
                continue
            patch = completed_patch(future)
            if patch is not None:
                block.update(replacementPNG=patch, replacementAllowed=True)
                if block['textStyle'] is not None:
                    dirty.add('open')
                elif block['id'] not in ready:
                    closed[block['id']] = patch
                    dirty.add('closed')
        pending = remaining
        if not any(b['id'] in required for b, _ in pending):
            break  # The terminal page already includes the last batch.
        # Each file is cumulative, so a missed wakeup cannot lose a patch.
        # Deliver the first safe batch of each kind without waiting on the other.
        for name in ('closed', 'open'):
            if name not in dirty or time.monotonic() < next_update[name]:
                continue
            dirty.remove(name)
            safe = closed
            if name == 'open':
                # A pending neighbour can block a whole chain of otherwise ready
                # captions. Do not mutate the originals: all may succeed later.
                snapshot = [dict(b) for b in result + missed]
                preserve_overlapping_lettering(snapshot, text_mask, source_boxes)
                safe = {b['id']: b['replacementPNG'] for b in snapshot
                        if b['textStyle'] is not None and b['replacementAllowed']}
                if not safe.keys() > sent_open:
                    continue
            if cancelled(directory):
                return
            try:
                write_json(directory, name, safe)
                if name == 'open':
                    sent_open = set(safe)
                next_update[name] = time.monotonic() + .12
            except OSError:
                pass  # The final page still carries all completed patches.
        # Wake for a coalesced update even when the next repair takes seconds.
        timeout = .05
        if dirty:
            timeout = min(timeout, max(0., min(next_update[name] for name in dirty)-time.monotonic()))
        wait([f for _, f in pending], timeout=timeout, return_when=FIRST_COMPLETED)


def finish_page(directory, blocks, skipped, patches, start, make_patches=True, retains_patches=False,
                timings=None, review='complete', counts=None, skipped_blocks=(), text_mask=None, source_boxes=None):
    if cancelled(directory):
        write_state(directory, phase='cancelled')
        return
    result = [dict(block) for block in unique_blocks(blocks)]
    page = {'blocks': result, 'skippedCount': skipped, 'elapsed': time.monotonic()-start,
            'textOnly': not make_patches, 'review': review, 'stages': timings, 'regions': counts}
    # Keep failed crops selectable, but never expose guesses to translation.
    available = {block['id'] for block in result}
    missed = []
    for block in skipped_blocks:
        if block['id'] not in available:
            available.add(block['id'])
            missed.append(dict(block))
    # Count each editable region once, keeping any omissions without geometry.
    page['skippedCount'] = max(0, skipped - len(skipped_blocks)) + len(missed)
    if missed:
        page['skippedBlocks'] = missed
    repair_start = time.monotonic()
    if make_patches:
        ready = publish_text(directory, page, patches) or set()
        write_state(directory, phase='repairing')
        collect_patches(directory, result, missed, patches, ready, text_mask, source_boxes)
        if cancelled(directory):
            write_state(directory, phase='cancelled')
            return
        # Keep skipped regions selectable without ever waiting on their jobs.
        for block in missed:
            patch = closed_patch(block, patches)
            block.update(replacementPNG=patch, replacementAllowed=patch is not None)
        # Unreadable lettering remains on the original page, including a
        # disputed isolated mark. A neighbouring patch must not erase it.
        preserve_overlapping_lettering(result + missed, text_mask, source_boxes)
    page['elapsed'] = time.monotonic()-start
    if timings is not None:
        page['stages'] = dict(timings, patchWait=time.monotonic()-repair_start)
    write_state(directory, phase='done', retainsPatches=retains_patches, page=page)


def page_groups(candidates, gray, labels, stats, exterior, ink_labels, ink_stats, excluded):
    height, width = gray.shape
    shared = {}
    groups, fonts, languages = group_candidates(candidates, labels, stats, exterior, excluded, shared)
    filtered = reading_groups(groups, fonts)
    tiny = {}
    seen = {block_identifier(c, box) for c, box in filtered.items()}
    for component, box in groups.items():
        if component not in filtered:
            identifier = block_identifier(component, box)
            if identifier not in seen:
                seen.add(identifier)
                tiny[component] = box
    groups = filtered
    if tiny:
        excluded['size'] = len(tiny)
    directions = group_geometry(candidates, groups)
    extra_ink = {}
    for component, box in groups.items():
        if component < 0:
            continue
        bx, by, bw, bh, _ = stats[component]
        radius = max(8, fonts[component] * 1.5)
        nearby = [box[0]-radius, box[1]-radius, box[2]+radius, box[3]+radius]
        for ink_id in nearby_ink_ids(ink_labels, nearby):
            ix, iy, iw, ih, area = ink_stats[ink_id]
            if (area >= 2 and bx < ix and by < iy and ix+iw < bx+bw and iy+ih < by+bh
                and max(iw, ih) < radius*2 and ix >= nearby[0] and iy >= nearby[1]
                and ix+iw <= nearby[2] and iy+ih <= nearby[3]
                and labels[max(0, iy-1), max(0, ix-1)] == component):
                extra_ink.setdefault(component, []).append(ink_id)
                box[:] = [min(box[0], int(ix)-3), min(box[1], int(iy)-3),
                          max(box[2], int(ix+iw)+3), max(box[3], int(iy+ih)+3)]
    boxes = page_order(groups, width, height)
    targets = {component: padded_box(box, gray, labels, stats, component, fonts[component])
               if component > 0 else box for component, box in boxes}
    return boxes, fonts, languages, directions, extra_ink, targets, tiny, shared


def block_identifier(component, box):
    # Bubble interiors depend only on page pixels, never detector/Vision order.
    # Open text has no stable interior, so give its actual crop a geometry ID.
    return f'c{component}' if component > 0 else 't' + '_'.join(str(int(v)) for v in box)


def clipped_stroke(image, text_mask, box):
    """Check if an isolated mask island belongs to a much larger printed stroke."""
    import cv2
    import numpy as np
    x, y, r, t = box
    seed = text_mask[y:t, x:r] > 0
    if not np.any(seed):
        return False
    tone = np.median(image[y:t, x:r][seed], axis=0).astype(np.int16)
    pad = max(4, round(.25*min(r-x, t-y)))
    left, top = max(0, x-pad), max(0, y-pad)
    context = image[top:t+pad, left:r+pad]
    ink = cv2.inRange(context, tuple(map(int, tone-45)), tuple(map(int, tone+45)))
    _, labels = cv2.connectedComponents(ink)
    edges = np.unique(np.concatenate((labels[0], labels[-1], labels[:, 0], labels[:, -1])))
    region = labels[y-top:t-top, x-left:r-left]
    return np.mean(np.isin(region[seed], edges[edges > 0])) >= .30


def check_isolated_glyphs(ocr, image, candidates, text_mask=None):
    """Do not paint over an isolated open glyph without independent evidence.

    A logo can look like the same kana under both polarities. Retain the
    reading for hover and copy, marking only disputed readings as uncertain.
    """
    if not candidates:
        return set()
    import cv2
    from unicodedata import normalize
    inverted = [cv2.bitwise_not(image[y1:y2, x1:x2]) for _, (x1, y1, x2, y2) in candidates]
    readings = recognize_crops(ocr, inverted)
    if len(readings) != len(candidates):
        raise ValueError('识字复核结果数量不完整')
    for (block, box), check in zip(candidates, readings):
        text = block['text']
        if (not check or normalize('NFKC', check.strip()) != normalize('NFKC', text)
                or text_mask is not None and clipped_stroke(image, text_mask, box)):
            block['uncertainFragments'] = [text]
    return {block['id'] for block, _ in candidates}


def page_block(component, box, text, uncertain, target, font, direction, gray, labels, stats, shared=False):
    import numpy as np
    height, width = gray.shape
    closed = component > 0
    layouts = layout_boxes(labels, stats, component, box, font) if closed else [list(box)]
    x1, y1, x2, y2 = target
    def bounds(rect):
        return {'x': rect[0]/width*1000, 'y': rect[1]/height*1000,
                'width': (rect[2]-rect[0])/width*1000, 'height': (rect[3]-rect[1])/height*1000}
    style = None if closed or shared else ('outlinedLight' if np.median(gray[y1:y2, x1:x2]) < 145 else 'outlinedDark')
    return {'id': block_identifier(component, box), 'text': text,
            'uncertainFragments': uncertain or None, 'replacementAllowed': False,
            'vertical': direction, 'fontSize': font/height*1000,
            'layoutRegions': [bounds(rect) for rect in layouts], 'layoutBounds': bounds(layouts[0]),
            'replacementPNG': None, 'textStyle': style, 'bounds': bounds(target)}


class ResolutionHistory:
    """Keep one reader's last two size decisions, without text or window titles."""
    def __init__(self):
        self.key = None
        self.small = 0

    def predict(self, scope, width, height):
        key = (scope, width, height)
        if not scope or self.key != key:
            self.key, self.small = key, 0
        return bool(scope and self.small >= 2)

    def observe(self, small):
        self.small = min(self.small + 1, 2) if small else 0


def footer_buttons(strip, matte, left, right):
    """Only match dim labels that repeat an outside button's icon layout."""
    import numpy as np
    height = len(strip)
    peaks = strip.max(axis=0)
    x = np.flatnonzero(peaks > matte + 35)
    buttons = []
    for run in np.split(x, np.flatnonzero(np.diff(x) > height * .4) + 1):
        if not len(run) or not height * .6 <= run[-1]-run[0] <= height * 3:
            continue
        icon = run[peaks[run] >= 200]
        if len(icon) and icon[-1] < (run[0]+run[-1])*.5 + height*.1 and run[-1]-icon[-1] > height*.4:
            buttons.append((int(run[0]), int(run[-1])))
    return buttons if any(end < left or start >= right for start, end in buttons) else []


def reader_footer(gray, page_edges=None, controls=None):
    """Look for a detached control strip and a control outside the printed page."""
    import numpy as np
    height, width = gray.shape
    if width < height or height < 300:
        return height
    edges = gray[height//10:height*8//10:8, [width//20, width*19//20]]
    matte = int(np.median(edges))
    if matte > 95 or np.mean(np.abs(edges.astype(np.int16)-matte) < 5) < .97:
        return height
    band = gray[-height//7:, ::3].astype(np.int16)
    ink = np.abs(band-matte) >= 5
    busy = np.flatnonzero(ink.mean(axis=1) > .30)
    if not len(busy):
        return height
    strip = ink[busy[-1]+1:]
    if not height*.02 <= len(strip) <= height*.10 or strip.mean() > .10:
        return height
    # Estimate actual page edges just above the strip. Fixed-width margins
    # can include real dialogue on a spread that nearly fills the viewport.
    end = busy[-1]+1
    # A scrollbar continues through the matte. It defines neither the page
    # boundary nor the detached button needed to confirm a toolbar.
    scrollbar = strip.mean(axis=0) > .9
    paper = np.flatnonzero((ink[max(0, end-12):end].mean(axis=0) >= .5) & ~scrollbar)
    if not len(paper):
        return height
    left, right = int(paper[0]), int(paper[-1])+1
    cols = strip.shape[1]
    strip[:, scrollbar] = False
    outside = [band.mean() for band in (strip[:, :left], strip[:, right:]) if band.shape[1] >= 4]
    if (right-left < cols*.3 or not outside or max(outside) <= .01
            or strip[:, cols*2//5:cols*3//5].mean() <= .01):
        return height
    if page_edges is not None:
        page_edges.extend((left*3, min(width, right*3)))
    if controls is not None:
        controls.extend(footer_buttons(gray[-len(strip):], matte, left*3, right*3))
    return height-len(strip)


def recognize_page(directory, image, detector, ocr, restorer, repairs, refine_mask, device, pending, start, patch_jobs,
                   make_patches=True, early_translation=False, resolution_history=None, scope=None):
    import cv2
    import numpy as np
    detecting = time.monotonic()
    height, width = image.shape[:2]
    gray = cv2.cvtColor(image, cv2.COLOR_BGR2GRAY)
    page_edges, controls = [], []
    footer = reader_footer(gray, page_edges, controls)

    def components():
        regions = bubble_regions(gray)
        _, ink_labels, ink_stats, _ = cv2.connectedComponentsWithStats((gray < 215).astype(np.uint8), connectivity=8)
        return regions, ink_labels, ink_stats

    hints = read_hints(directory)
    hint_path = directory / 'hints.json'

    def resolution_for(values):
        sizes = [min(h['box'][2]-h['box'][0], h['box'][3]-h['box'][1]) for h in values]
        return 1536 if max(width, height) > 1800 or (sizes and np.median(sizes) < 24) else 1024

    def detect(resolution):
        write_state(directory, phase='detecting')
        detector.input_size = (resolution, resolution)
        raw, mask, found = detector(image)
        # A dark margin may itself contain captions. Use the whole web viewport.
        recovered = recover_candidates(raw, found)
        if recovered:
            mask = cv2.bitwise_or(mask, refine_mask(image, raw, recovered))
        counts = {'detected': len(found), 'recovered': len(recovered), 'supplemented': 0,
                  'grouped': 0, 'excluded': {}}
        return raw, mask, separate_caption_lines(found) + recovered, counts

    resolution = resolution_for(hints or [])
    if resolution_history is not None:
        likely_small = resolution_history.predict(scope, width, height)
        if likely_small and pending and not hint_path.exists():
            resolution = 1536
    # Compute CPU-only masks while the detector is running. Keep this work
    # independent of the previous page's potentially slow artwork repairs.
    with ThreadPoolExecutor(max_workers=1) as pool:
        components_job = pool.submit(components)
        raw, text_mask, candidates, counts = detect(resolution)
        (labels, stats, exterior), ink_labels, ink_stats = components_job.result()
    detection_seconds = time.monotonic() - detecting
    recognition_seconds = 0.0
    texts = {}
    batch_size = 16

    def decode(boxes, fonts, languages, stop_at_hints=False, **progress):
        nonlocal recognition_seconds
        started = time.monotonic()
        for completed, (_, component, box, text) in enumerate(recognized_boxes(
                ocr, image, boxes, languages, fonts, directory, batch_size, text_mask, **progress), 1):
            texts[(component, tuple(box), fonts[component])] = text
            # Finish the current decoder batch before regrouping changed crops.
            if stop_at_hints and completed % batch_size == 0 and hint_path.exists():
                break
        recognition_seconds += time.monotonic()-started

    if pending and not hint_path.exists() and not cancelled(directory):
        # During cold Vision the detector's closed Japanese crops are already
        # available. Their strings are reused only for identical final crops.
        detecting = time.monotonic()
        boxes, fonts, languages, *_ = page_groups(
            candidates, gray, labels, stats, exterior, ink_labels, ink_stats, {})
        detection_seconds += time.monotonic()-detecting
        if not hint_path.exists():
            decode([(c, b) for c, b in boxes if c > 0 and 'ja' in languages[c]],
                   fonts, languages, stop_at_hints=True)

    awaiting_hints = time.monotonic()
    if pending and not hint_path.exists():
        write_state(directory, phase='verifying')
    hints = read_hints(directory, pending)
    hint_wait = time.monotonic()-awaiting_hints
    if cancelled(directory):
        write_state(directory, phase='cancelled')
        return
    review = 'unavailable' if pending and hints is None else 'complete'
    hints = hints or []
    detecting = time.monotonic()
    if resolution_history is not None:
        resolution_history.observe(bool(hints) and max(width, height) <= 1800 and resolution_for(hints) == 1536)
    if resolution_for(hints) > resolution:
        resolution = resolution_for(hints)
        raw, text_mask, candidates, counts = detect(resolution)
    # Do not crop or rescale the screenshot. All masks and saved corrections
    # stay in the original coordinate system.
    if footer < height:
        left, right = page_edges
        def on_page(box):
            center = (box[0]+box[2])*.5
            return left <= center < right and not any(a <= center <= b for a, b in controls)
        # Real captions can coexist with a reader toolbar. Preserve Japanese
        # evidence within the page even when a detached button is present.
        retained = [c for c in candidates if c.xyxy[1] < footer or c.language == 'ja' and on_page(c.xyxy)]
        counts['excluded']['controls'] = len(candidates)-len(retained)
        candidates = retained
        hints = [hint for hint in hints if hint['box'][1] < footer
                 or (hint['confidence'] >= .55 and on_page(hint['box']) and japanese_text(hint['text'], {'ja'}))]
    supplemental = supplement_candidates(candidates, hints)
    counts['supplemented'] = len(supplemental)-len(candidates)
    supplemental = join_caption_prefixes(supplemental, hints)
    supplemental = join_display_lettering(image, raw, supplemental)
    boxes, fonts, languages, directions, extra, targets, tiny, shared = page_groups(
        supplemental, gray, labels, stats, exterior, ink_labels, ink_stats, counts['excluded'])
    skipped = len(tiny)
    source_boxes = {block_identifier(c, box): supplemental[-c-1].xyxy
                    for c, box in boxes + list(tiny.items()) if c < 0 and c not in shared}
    open_lines, display_ink = {}, set()
    for component, _ in boxes:
        if component < 0 and component not in shared:
            block = supplemental[-component-1]
            if getattr(block, 'display_ink', False):
                display_ink.add(component)
            if len(getattr(block, 'lines', [])) == 1 and not text_column(block):
                open_lines[component] = block.lines[0]
    counts['grouped'] = len(boxes)
    detection_seconds += time.monotonic()-detecting

    def schedule_patches(jobs, selected):
        patches = {}
        interiors = {}
        for component, box in selected:
            interior = shared.get(component, component)
            if interior > 0 and interior not in interiors:
                interiors[interior] = bubble_fill_region(labels, stats, interior)
            future = repairs.submit(replacement_patch, image, text_mask, targets[component],
                ink_labels, extra.get(component, []), interior < 0, restorer, font_size=fonts[component],
                bubble_region=interiors.get(interior))
            jobs[component] = future
            patches[block_identifier(component, box)] = future
        return patches

    # Closed balloons can be filled while OCR runs. Only send artwork to the
    # expensive background restorer after its text has been verified.
    closed = [(c, b) for c, b in boxes if c > 0 or c in shared]
    patches = schedule_patches(patch_jobs, closed) if make_patches else {}
    isolated = []
    # On dense pages start a separate request only for reviewed, stable
    # balloons. Closed regions win deduplication and retain their reading order.
    # Keep the complete text and final patch snapshot on the usual path.
    split = (early_translation and review == 'complete' and len(boxes) >= 16
             and sum(c > 0 or c in shared for c, _ in boxes[:8]) >= 3)
    groups = (boxes[:8], boxes[8:]) if split else (boxes,)
    result, missed, uncertainty_budget = [], [], [4]
    verification_seconds = 0.0
    for index, group in enumerate(groups):
        decode([(c, b) for c, b in group if (c, tuple(b), fonts[c]) not in texts], fonts, languages,
               open_lines=open_lines, unmasked=display_ink,
               **({'offset': index*8, 'total': len(boxes)} if split else {}))
        write_state(directory, phase='verifying')
        verifying = time.monotonic()
        for component, box in group:
            if cancelled(directory):
                write_state(directory, phase='cancelled'); return
            reading = texts[(component, tuple(box), fonts[component])]
            original = text = reading or ''
            # A Vision hint may cover only the readable part of a split line.
            hint = None if reading is None else reliable_hint(box, hints, text, horizontal=not directions[component])
            if hint and component < 0 and len(hint) >= 4:
                text = hint
            text = restore_voicing(text, box, hints)
            disputed = []
            if component > 0 and directions[component] and text:
                text, disputed = review_vertical_columns(ocr, image, gray, text_mask, box, fonts[component],
                                                           text, uncertainty_budget)
            text, uncertain = reconcile_fragments(ocr, image, box, text, hints, directory, uncertainty_budget)
            uncertain += disputed
            corrected = {}
            uncertain += confirm_fragments(ocr, image, box, text, original, hints, directory, uncertainty_budget,
                                           corrected if hint and not directions[component] and component < 0 else None)
            for fragment, retry in corrected.items():
                text = text.replace(fragment, retry, 1)
            # Only a segmentation-only region without a detector or Vision
            # reading may be dropped here. A sloped panel border can otherwise
            # produce an entire invented sentence.
            if (component < 0 and component not in shared and not hint
                    and getattr(supplemental[-component-1], 'recovered', False)
                    and len(text) >= 4 and simple_color_boundary(image, box)):
                excluded = counts['excluded']
                excluded['boundary'] = excluded.get('boundary', 0) + 1
                continue
            reason = None
            if (component < 0 and component not in shared and not hint
                    and not plausible_crop_text(text, box, fonts[component])):
                reason = 'density'
            elif component in display_ink and text.isdecimal():
                reason = 'number'
            elif not japanese_text(text, languages[component]):
                reason = 'punctuation' if punctuation_only(text) else 'unreadable'
            if reason:
                counts['excluded'][reason] = counts['excluded'].get(reason, 0) + 1
                if reason in ('punctuation', 'number'):
                    continue
            elif (component < 0 and component not in shared and component not in display_ink
                  and not directions[component] and not uncertain and text == original):
                targets[component], extra[component] = caption_edge_ink(
                    image, box, text, hints, fonts[component], text_mask, ink_labels, ink_stats)
            block = page_block(component, box, '' if reason else text, uncertain, targets[component],
                               fonts[component], directions[component], gray, labels, stats, shared=component in shared)
            block['readingOrder'] = len(result) + len(missed)
            if reason:
                skipped += 1
                missed.append(block)
                continue
            result.append(block)
            if result[-1]['textStyle'] is not None and not hint and len(text) == 1:
                isolated.append((result[-1], box))
        verification_seconds += time.monotonic() - verifying
        if split and index == 0:
            opening = opening_blocks(result)
            if opening:
                publish_text(directory, {
                    'blocks': opening, 'skippedCount': skipped, 'elapsed': time.monotonic()-start,
                    'textOnly': not make_patches, 'review': review,
                    'pendingRegions': len(boxes)-len(group)+len(result)-len(opening)
                }, patches, name='opening')
    if cancelled(directory):
        write_state(directory, phase='cancelled')
        return
    verifying = time.monotonic()
    protected = check_isolated_glyphs(ocr, image, isolated, text_mask)
    eligible = {b['id'] for b in unique_blocks(result) if b['textStyle'] is not None} - protected
    opened = [(c, b) for c, b in boxes if c not in display_ink and block_identifier(c, b) in eligible]
    verification_seconds += time.monotonic() - verifying
    if make_patches:
        patches.update(schedule_patches(patch_jobs, opened))
    # Thumbnail-size lettering is never auto-translated or erased. Keep its
    # crop for explicit correction without changing the verified reading order.
    for component, box in page_order(tiny, width, height):
        vertical = box[3]-box[1] > (box[2]-box[0])*1.4
        block = page_block(component, box, '', [], box, fonts[component], vertical, gray, labels, stats)
        block['readingOrder'] = len(result) + len(missed)
        missed.append(block)
    timings = {'detection': detection_seconds, 'recognition': recognition_seconds,
               'verification': verification_seconds, 'visionWait': hint_wait}
    finish_page(directory, result, skipped, patches, start, make_patches=make_patches,
                retains_patches=not make_patches and review == 'complete',
                timings=timings, review=review, counts=counts, skipped_blocks=missed,
                text_mask=text_mask, source_boxes=source_boxes)
    if not make_patches and review == 'complete' and not cancelled(directory):
        def restore(next_directory, next_start, jobs):
            patches = schedule_patches(jobs, closed + opened)
            finish_page(next_directory, result, skipped, patches, next_start, review=review, counts=counts,
                        skipped_blocks=missed, text_mask=text_mask, source_boxes=source_boxes)
        return restore


def detector_extent(length, longest, resolution):
    # Preserve the original resize ratio plus a guard band for convolution.
    # Only omit black letterbox padding, in complete network stride groups.
    pixels = round(length * resolution / longest)
    return min(resolution, ((pixels + 127) // 128 + 1) * 128)


class ReaderDetector:
    """Keep CTD postprocessing in its original square coordinate space."""
    def __init__(self, factory, path, device):
        import torch
        # Loading on CPU first avoids a separate device copy for each checkpoint tensor.
        self.detector = factory(path, device='cpu', input_size=1024, act='leaky')
        self.detector.device = device
        self.input_size = (1024, 1024)
        if device == 'mps':
            self.network = self.detector.net.to(device=device, memory_format=torch.channels_last)
            self.detector.net = self.forward

    def __call__(self, image):
        height, width = image.shape[:2]
        self.shape = tuple(detector_extent(dim, max(height, width), self.input_size[0]) for dim in (height, width))
        self.detector.input_size = self.input_size
        return self.detector(image)

    def forward(self, features):
        import torch
        height, width = self.shape
        region = features[:, :, :height, :width].contiguous(memory_format=torch.channels_last)
        boxes, mask, lines = self.network(region)

        def restore(tensor):
            right = (features.shape[-1] - width) * tensor.shape[-1] // width
            bottom = (features.shape[-2] - height) * tensor.shape[-2] // height
            if not right and not bottom:
                return tensor
            return torch.nn.functional.pad(tensor, (0, right, 0, bottom))

        return boxes, restore(mask), restore(lines)


def main():
    import atexit
    root = Path(sys.argv[1])
    preflight = '--prepare-reader' in sys.argv[3:]
    ocr = PageReader(root, prepare=preflight)
    atexit.register(ocr.close)
    import cv2
    import torch
    sys.path.insert(0, str(root/'ctd-0.2.5'))
    from comic_text_detector.inference import TextDetector
    from comic_text_detector.utils.textmask import refine_mask
    torch.set_num_threads(4)
    cv2.setNumThreads(2)
    runtime = Path(sys.argv[2])
    device = 'mps' if torch.backends.mps.is_available() else 'cpu'
    detector = ReaderDetector(TextDetector, root / 'models/comictextdetector.pt', device)
    if sys.argv[2] == '--verify-detector':
        # Import the real runtime and load the weights during installation.
        # No screenshot, job directory or persistent helper is needed here.
        return
    restorer = BackgroundRestorer(root / 'models/big-lama.pt')
    repairs = ThreadPoolExecutor(max_workers=1, thread_name_prefix='background-repair')
    write_state(runtime, phase='ready')
    if preflight and ocr.process is not None:
        # Never pin an unused Core ML helper in a paused menu-bar app.
        # Only the first read is polled, before Python buffers any input.
        import select
        if not select.select([sys.stdin], [], [], 60)[0] or ocr.process.poll() is not None:
            ocr.close()
    deferred_patches = None
    resolution_history = ResolutionHistory()
    for line in sys.stdin:
        request = json.loads(line)
        directory = Path(request['directory'])
        start = time.monotonic()
        patch_jobs = {}
        try:
            if cancelled(directory):
                write_state(directory, phase='cancelled')
                continue
            if request.get('kind') == 'patches':
                plan, deferred_patches = deferred_patches, None
                if plan is None or request.get('pageDigest') != plan[0]:
                    raise ValueError('Deferred page does not match')
                plan[1](directory, start, patch_jobs)
                continue
            write_state(directory, phase='detecting')
            # Begin loading the ordinary Core ML group during page decode and
            # detection, without waiting for a model or sending a dummy image.
            ocr.start()
            image = cv2.imread(str(directory / 'page.png'))
            if image is None:
                raise ValueError('无法读取截图')
            if request.get('kind') == 'bubble':
                write_state(directory, phase='recognizing')
                text = recognize_bubble(ocr, image, directory)
                if cancelled(directory):
                    write_state(directory, phase='cancelled')
                elif text:
                    write_state(directory, phase='done', text=text, elapsed=time.monotonic()-start)
                else:
                    write_state(directory, phase='error', message='没能读出文字，可以直接修改原文。')
                continue
            deferred_patches = None
            restore = recognize_page(directory, image, detector, ocr, restorer, repairs, refine_mask,
                                     device, request.get('hintsPending', False), start, patch_jobs,
                                     make_patches=request.get('makePatches', True),
                                     early_translation=request.get('earlyTranslation', False),
                                     resolution_history=resolution_history, scope=request.get('detectionScope'))
            if restore is not None:
                deferred_patches = (request.get('pageDigest'), restore)
        except Exception:
            traceback.print_exc(file=sys.stderr)
            write_state(directory, phase='error', message='本地识字失败，请重试。')
        finally:
            for future in patch_jobs.values():
                future.cancel()


if __name__ == '__main__':
    main()
