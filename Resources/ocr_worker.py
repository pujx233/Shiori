"""Persistent, offline manga detection/OCR worker. One JSON job directory per input line."""
import os
import sys
import json
import time
import traceback
import base64
from pathlib import Path
from concurrent.futures import ThreadPoolExecutor, TimeoutError as FutureTimeout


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


def recognize_text(ocr, crop, languages, font_size, initial_text=None):
    """Retry a failed tight crop once; punctuation has no translation to recover."""
    import numpy as np
    from PIL import Image, ImageOps
    image = Image.fromarray(crop[:, :, ::-1])
    text = (ocr(image) if initial_text is None else initial_text).strip()
    if japanese_text(text, languages) or punctuation_only(text):
        return text
    border = max(4, int(font_size * .35))
    background = tuple(int(v) for v in np.median(crop.reshape(-1, 3), axis=0)[::-1])
    return ocr(ImageOps.expand(image, border=border, fill=background)).strip()


def recognize_bubble(ocr, image, directory):
    """The user's selected balloon is the crop; never re-detect its columns."""
    import cv2
    import numpy as np
    if cancelled(directory):
        return None
    gray = cv2.cvtColor(image, cv2.COLOR_BGR2GRAY)
    # Never transcribe a blank selection.
    if min(gray.shape) < 4 or float(np.max(gray))-float(np.min(gray)) < 8:
        return None
    text = recognize_text(ocr, image, {'ja'}, max(8, min(gray.shape)*.16))
    if cancelled(directory) or not japanese_text(text, {'ja'}):
        return None
    return text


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
    rgb = np.asarray(image.convert('RGB').resize(size, Image.Resampling.BICUBIC))
    if size == (cols * 14, rows * 14):
        canvas = rgb
    else:
        canvas = np.empty((rows * 14, cols * 14, 3), np.uint8)
        edges = np.concatenate((rgb[:, 0], rgb[:, -1], rgb[0], rgb[-1]))
        canvas[:] = np.median(edges, axis=0)
        canvas[:size[1], :size[0]] = rgb
    patches = canvas.reshape(rows, 14, cols, 14, 3).transpose(0, 2, 4, 1, 3)
    return struct.pack('<HH', rows, cols) + np.ascontiguousarray(patches).tobytes()


def crop_ink(gray):
    # Dense lettering can cover most pixels while the margins still show
    # the background. Use the margins to choose the text polarity.
    import numpy as np
    edges = np.concatenate((gray[0], gray[-1], gray[1:-1, 0], gray[1:-1, -1]))
    return gray < 175 if np.median(edges) >= 145 else gray > 175


def subdivide_text(image):
    """Split a full decoder window at a clear gap between columns or lines."""
    import numpy as np
    gray = np.asarray(image.convert('L'))
    ink = crop_ink(gray)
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
        return [image.crop((cut, 0, width, height)), image.crop((0, 0, cut, height))]
    return [image.crop((0, 0, width, cut)), image.crop((0, cut, width, height))]


class PageReader:
    """One persistent NAR reader. A broken transport fails the affected job."""
    def __init__(self, root, helper=None):
        self.folder = root / 'models/nar-small-81ff4f3'
        self.helper = helper or Path(__file__).resolve().parents[1] / 'Helpers/ShioriReader'
        self.process = None
        self.start()

    def start(self):
        import subprocess
        self.process = subprocess.Popen([self.helper, self.folder], stdin=subprocess.PIPE, stdout=subprocess.PIPE)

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
            # Avoid padding a nine-crop tail to sixteen.
            if 8 < len(batch) <= 12:
                texts.extend(self.batch(batch[:8]))
                batch = batch[8:]
            texts.extend(self.batch(batch))
        for index, text in enumerate(texts):
            if text is None:
                # At most one extra pass, always with the same model. An
                # unresolved overflow must not silently truncate dialogue.
                parts = subdivide_text(images[index])
                decoded = self.batch(parts) if parts else []
                texts[index] = ''.join(decoded) if decoded and all(decoded) else ''
        return texts

    def __call__(self, image):
        return self.read([image])[0]


def recognize_crops(ocr, crops):
    from PIL import Image
    return ocr.read([Image.fromarray(crop[:, :, ::-1]) for crop in crops])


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
    ink = crop_ink(gray)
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


def recognized_boxes(ocr, image, boxes, languages, font_sizes, directory, batch_size, text_mask=None,
                     offset=0, total=None):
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
            if component < 0 and font_sizes[component] > large_font and text_mask is not None:
                mask = text_mask[box[1]:box[3], box[0]:box[2]] > 0
                if .03 < np.mean(mask) < .9 and np.median(crop) >= 145:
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
        texts, cursor = [], 0
        for parts in segments:
            texts.append(''.join(decoded[cursor:cursor+len(parts)]))
            cursor += len(parts)
        if len(texts) != len(group):
            raise ValueError('识字结果数量不完整')
        for item, ((component, box), crop, text) in enumerate(zip(group, crops, texts)):
            if cancelled(directory):
                return
            index = indices[item]
            yield index, component, box, recognize_text(ocr, crop, languages[component], font_sizes[component], text)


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
        kanji = any('\u3400' <= char <= '\u9fff' for char in hint['text'])
        japanese = (kana >= 3 and confidence >= .5
                    or kana > 0 and confidence >= .8
                    or kanji and confidence >= .85)
        matches = [b for b in result if coverage(box, b.xyxy) > .3 or coverage(b.xyxy, box) > .5]
        if matches:
            for block in matches:
                if block.language == 'unknown' and (kana or kanji) and confidence >= .55:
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


def layout_boxes(labels, stats, component, fallback, font_size):
    """Fit text inside balloon lobes, without using erasure rectangles as layout bounds."""
    import cv2
    import numpy as np
    bx, by, bw, bh, _ = [int(v) for v in stats[component]]
    interior = (labels[by:by+bh, bx:bx+bw] == component).astype(np.uint8)
    contours, _ = cv2.findContours(interior, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE)
    if not contours:
        return [fallback]
    cv2.drawContours(interior, contours, -1, 1, cv2.FILLED)
    inset = max(2, min(6, int(font_size * .12)))
    interior = cv2.erode(interior, np.ones((inset*2+1, inset*2+1), np.uint8))
    small = cv2.resize(interior.astype(np.float32), (max(1, bw//3), max(1, bh//3)), interpolation=cv2.INTER_AREA) > .98
    sx, sy = bw/small.shape[1], bh/small.shape[0]
    result, areas = [], []
    for _ in range(2):
        heights = np.zeros(small.shape[1], dtype=np.int32)
        best_area, best = 0, None
        for y, row in enumerate(small):
            heights = (heights + 1) * row
            stack = []
            for x in range(len(heights)+1):
                value = int(heights[x]) if x < len(heights) else 0
                left = x
                while stack and stack[-1][1] > value:
                    start, height = stack.pop(); left = start
                    area = (x-start)*height
                    if area > best_area:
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
    result.sort(key=lambda b:(int(b[1]/max(10,font_size)), -b[0]))
    return result or [fallback]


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
    selected = []
    for hint in hints:
        x1,y1,x2,y2 = hint['box']
        overlap = max(0,min(box[2],x2)-max(box[0],x1))*max(0,min(box[3],y2)-max(box[1],y1))
        if hint['confidence'] >= (.3 if horizontal else .7) and overlap / max(1,(x2-x1)*(y2-y1)) >= .85:
            selected.append(hint)
    if not selected:
        return None
    if horizontal and len(selected) == 1 and box[2]-box[0] > (box[3]-box[1])*4:
        from difflib import SequenceMatcher
        import unicodedata
        hint = selected[0]
        def normalized(value):
            return ''.join(c for c in unicodedata.normalize('NFKC', value) if c.isalnum()).casefold()
        if (hint['confidence'] >= .5 and len(hint['text']) >= 8
            and SequenceMatcher(None, normalized(original), normalized(hint['text'])).ratio() >= .55):
            return hint['text']
    if horizontal and (len(selected) < 2 or not any(h['confidence'] >= .9 for h in selected)):
        return None
    selected.sort(key=lambda h:(int(h['box'][1]/max(12,(h['box'][3]-h['box'][1])*.7)), h['box'][0]))
    text = ' '.join(h['text'] for h in selected)
    # A single recognized column must never replace an entire multi-column caption.
    return text if len(text.replace(' ', '')) >= len(original.replace(' ', '')) * .85 else None


def confirm_fragments(ocr, image, box, text, original, hints, directory, budget):
    """Cross-check doubtful Vision fragments, without treating confidence as illegibility.

    Agreement with the independent full-block decoder needs no extra inference.
    Otherwise retry only the relevant line crop, at most four times per page.
    Disagreements remain explicit instead of replacing text with a new guess.
    """
    import unicodedata
    def normalized(value):
        return ''.join(c for c in unicodedata.normalize('NFKC', value) if c.isalnum())
    unknown = []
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
                retry = recognize_crops(ocr, [image[top:bottom, left:right]])[0]
                confirmed = normalized(retry) == target
        if not confirmed and fragment not in unknown:
            unknown.append(fragment)
    return unknown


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
        retry = normalized(recognize_crops(ocr, [image[top:bottom, left:right]])[0])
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


def bubble_fill_region(labels, stats, component):
    """An inset balloon interior; its outline is never an erasure target."""
    import cv2
    import numpy as np
    x, y, w, h, _ = [int(v) for v in stats[component]]
    interior = (labels[y:y+h, x:x+w] == component).astype(np.uint8)
    contours, _ = cv2.findContours(interior, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE)
    cv2.drawContours(interior, contours, -1, 1, cv2.FILLED)
    interior = cv2.erode(interior, np.ones((3, 3), np.uint8))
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
    if open_text and flat_color is None and font_size is not None and font_size >= max(32, image.shape[0]*.036):
        # Large decorative lettering hides too much line art to validate a
        # reconstructed background. Keep the source; its translation remains
        # available in the existing bubble editor. The relative-size check
        # keeps this decision consistent between 1x and Retina captures.
        return None
    if font_size is not None and np.any(mask):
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
    pad = max(32, min(128, max(min(x2-x1,y2-y1), round((font_size or 0)*2))))
    left, top = max(0,x1-pad), max(0,y1-pad)
    right, bottom = min(image.shape[1],x2+pad), min(image.shape[0],y2+pad)
    context = image[top:bottom,left:right]
    context_mask = np.zeros(context.shape[:2], np.uint8)
    if open_text and font_size is not None:
        # Neighboring lettering must not become texture for this repair. It is
        # hidden from the model but only this block's alpha is pasted back.
        context_mask = cv2.dilate((text_mask[top:bottom,left:right] > 0).astype(np.uint8),
                                  np.ones((3, 3), np.uint8))*255
    context_mask[y1-top:y2-top,x1-left:x2-left] = mask
    ring = cv2.dilate(mask, np.ones((11, 11), np.uint8)) > 0
    background = crop[ring & (mask == 0)]
    flat = font_size is None and len(background) >= 12 and np.max(np.std(background, axis=0)) < 10
    if flat_color is not None:
        restored = np.empty_like(crop); restored[:] = flat_color
    elif flat:
        restored = np.empty_like(crop); restored[:] = np.median(background, axis=0)
    else:
        restored = (restorer(context, context_mask) if open_text and restorer is not None
                    else cv2.inpaint(context, context_mask, 3, cv2.INPAINT_TELEA))
        restored = restored[y1-top:y2-top,x1-left:x2-left]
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
    component_text_area = {}
    for block in candidates:
        x1,y1,x2,y2 = [int(v) for v in block.xyxy]
        region = labels[max(0,y1):min(height,y2), max(0,x1):min(width,x2)]
        if not region.size or block.language == 'eng':
            continue
        values, counts = np.unique(region, return_counts=True)
        for component, count in zip(values, counts):
            if int(component) not in exterior and count / region.size >= .55:
                component_text_area[int(component)] = component_text_area.get(int(component), 0) + region.size
    japanese_boxes = [(b.xyxy, float(b.font_size)) for b in candidates if b.language == 'ja']
    for index, block in enumerate(candidates):
        if block.language == 'eng':
            exclude('language')
            continue
        x1, y1, x2, y2 = [int(v) for v in block.xyxy]
        x1, y1, x2, y2 = max(0, x1), max(0, y1), min(width, x2), min(height, y2)
        if x2 <= x1 or y2 <= y1:
            continue
        values, counts = np.unique(labels[y1:y2, x1:x2], return_counts=True)
        valid = [(int(n), int(v)) for v, n in zip(values, counts) if int(v) not in exterior]
        count, component = max(valid) if valid else (0, 0)
        closed = component > 0 and count / ((x2-x1)*(y2-y1)) >= .55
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
        near_japanese = any(
            max(float(other[0])-x2, x1-float(other[2]), 0) ** 2
            + max(float(other[1])-y2, y1-float(other[3]), 0) ** 2
            <= (max(float(block.font_size), font) * 1.25) ** 2
            for other, font in japanese_boxes)
        has_lines = len(getattr(block, 'lines', [])) > 0
        if not closed and block.language != 'ja' and not near_japanese and not has_lines and not getattr(block, 'recovered', False):
            # Curved lettering often has an unknown language label. Nearby
            # Japanese dialogue can confirm its reading context; isolated URL/UI
            # text still needs independent Japanese evidence from system OCR.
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
    return not punctuation_only(text) and (any('\u3040' <= char <= '\u30ff' for char in text) or (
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
    def key(text):
        return ''.join(c for c in unicodedata.normalize('NFKC', text) if unicodedata.category(c)[0] in 'LN')
    result = []
    for block in sorted(blocks, key=lambda b: b['textStyle'] is not None):
        text = key(block['text'])
        box = block['bounds']
        duplicate = False
        for old in result:
            if key(old['text']) != text:
                continue
            other = old['bounds']
            overlap = max(0, min(box['x']+box['width'], other['x']+other['width'])-max(box['x'],other['x'])) * max(0, min(box['y']+box['height'],other['y']+other['height'])-max(box['y'],other['y']))
            if overlap > .5 * min(box['width']*box['height'],other['width']*other['height']):
                duplicate = True; break
        if not duplicate:
            result.append(block)
    accepted = {id(block) for block in result}
    seen, ordered = set(), []
    for block in blocks:
        if id(block) in accepted and block['id'] not in seen:
            seen.add(block['id']); ordered.append(block)
    return ordered


def publish_text(directory, page, patches, name='text'):
    """Attach only finished, safe patches to verified text."""
    if cancelled(directory):
        return
    blocks = []
    for block in page['blocks']:
        candidate = dict(block, replacementPNG=None, replacementAllowed=False)
        future = patches.get(block['id'])
        if block['textStyle'] is None and future is not None and future.done() and not future.cancelled():
            if future.exception() is None:
                patch = future.result()
                if patch is not None:
                    candidate.update(replacementPNG=patch, replacementAllowed=True)
        blocks.append(candidate)
    write_json(directory, name, dict(page, blocks=blocks))


def preserve_overlapping_lettering(blocks):
    """An effect split into overlapping boxes must not be erased only halfway."""
    opened = [block for block in blocks if block.get('textStyle') is not None]
    changed = True
    while changed:
        changed = False
        retained = [b['bounds'] for b in opened if not b.get('replacementAllowed')]
        for block in opened:
            if not block.get('replacementAllowed'):
                continue
            a = block['bounds']
            for b in retained:
                overlap = max(0, min(a['x']+a['width'], b['x']+b['width'])-max(a['x'], b['x'])) \
                    * max(0, min(a['y']+a['height'], b['y']+b['height'])-max(a['y'], b['y']))
                if overlap > .1*min(a['width']*a['height'], b['width']*b['height']):
                    block.update(replacementPNG=None, replacementAllowed=False)
                    changed = True
                    break


def finish_page(directory, blocks, skipped, patches, start, make_patches=True, retains_patches=False,
                timings=None, review='complete', counts=None):
    if cancelled(directory):
        write_state(directory, phase='cancelled')
        return
    result = [dict(block) for block in unique_blocks(blocks)]
    page = {'blocks': result, 'skippedCount': skipped, 'elapsed': time.monotonic()-start,
            'textOnly': not make_patches, 'review': review, 'stages': timings, 'regions': counts}
    repair_start = time.monotonic()
    if make_patches:
        publish_text(directory, page, patches)
        write_state(directory, phase='repairing')
        for block in result:
            future = patches.get(block['id'])
            while future is not None and not cancelled(directory):
                try:
                    patch = future.result(timeout=.05)
                except FutureTimeout:
                    if not future.done():
                        continue
                    # TimeoutError can be raised by the repair itself.
                    patch = None
                except Exception:
                    patch = None
                block['replacementPNG'] = patch
                block['replacementAllowed'] = patch is not None
                break
            if cancelled(directory):
                write_state(directory, phase='cancelled')
                return
        preserve_overlapping_lettering(result)
    page['elapsed'] = time.monotonic()-start
    if timings is not None:
        page['stages'] = dict(timings, patchWait=time.monotonic()-repair_start)
    write_state(directory, phase='done', retainsPatches=retains_patches, page=page)


def page_groups(candidates, gray, labels, stats, exterior, ink_labels, ink_stats, excluded):
    height, width = gray.shape
    shared = {}
    groups, fonts, languages = group_candidates(candidates, labels, stats, exterior, excluded, shared)
    filtered = reading_groups(groups, fonts)
    skipped, groups = len(groups)-len(filtered), filtered
    if skipped:
        excluded['size'] = skipped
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
    boxes = sorted(groups.items(), key=lambda pair: (int((pair[1][0]+pair[1][2])/2 < width/2) if width > height*1.1 else 0,
                                                     int(pair[1][1]/max(40, height*.08)), -pair[1][0]))
    targets = {component: padded_box(box, gray, labels, stats, component, fonts[component])
               if component > 0 else box for component, box in boxes}
    return boxes, fonts, languages, directions, extra_ink, targets, skipped, shared


def block_identifier(component, box):
    # Bubble interiors depend only on page pixels, never detector/Vision order.
    # Open text has no stable interior, so give its actual crop a geometry ID.
    return f'c{component}' if component > 0 else 't' + '_'.join(str(int(v)) for v in box)


def check_isolated_glyphs(ocr, image, candidates):
    """Keep the original graphic when contrast reversal changes a lone glyph.

    Retain the transcription for review. No page coordinates, site names or
    background colours determine whether an area gets read.
    """
    if not candidates:
        return set()
    import cv2
    from unicodedata import normalize
    inverted = [cv2.bitwise_not(image[y1:y2, x1:x2]) for _, (x1, y1, x2, y2) in candidates]
    readings = recognize_crops(ocr, inverted)
    if len(readings) != len(candidates):
        raise ValueError('识字复核结果数量不完整')
    protected = set()
    for (block, _), check in zip(candidates, readings):
        text = block['text']
        if normalize('NFKC', check.strip()) != normalize('NFKC', text):
            protected.add(block['id'])
            block['uncertainFragments'] = [text]
    return protected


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


def recognize_page(directory, image, detector, ocr, restorer, repairs, refine_mask, device, pending, start, patch_jobs,
                   make_patches=True, early_translation=False, resolution_history=None, scope=None):
    import cv2
    import numpy as np
    detecting = time.monotonic()
    height, width = image.shape[:2]
    gray = cv2.cvtColor(image, cv2.COLOR_BGR2GRAY)
    labels, stats, exterior = bubble_regions(gray)
    _, ink_labels, ink_stats, _ = cv2.connectedComponentsWithStats((gray < 215).astype(np.uint8), connectivity=8)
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
        return mask, separate_caption_lines(found) + recovered, counts

    resolution = resolution_for(hints or [])
    if resolution_history is not None:
        likely_small = resolution_history.predict(scope, width, height)
        if likely_small and pending and not hint_path.exists():
            resolution = 1536
    text_mask, candidates, counts = detect(resolution)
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
        text_mask, candidates, counts = detect(resolution)
    supplemental = supplement_candidates(candidates, hints)
    counts['supplemented'] = len(supplemental)-len(candidates)
    boxes, fonts, languages, directions, extra, targets, skipped, shared = page_groups(
        supplemental, gray, labels, stats, exterior, ink_labels, ink_stats, counts['excluded'])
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
    result, uncertainty_budget = [], [4]
    verification_seconds = 0.0
    for index, group in enumerate(groups):
        decode([(c, b) for c, b in group if (c, tuple(b), fonts[c]) not in texts], fonts, languages,
               **({'offset': index*8, 'total': len(boxes)} if split else {}))
        write_state(directory, phase='verifying')
        verifying = time.monotonic()
        for component, box in group:
            if cancelled(directory):
                write_state(directory, phase='cancelled'); return
            text = texts[(component, tuple(box), fonts[component])]
            original = text
            hint = reliable_hint(box, hints, text, horizontal=not directions[component])
            if hint and component < 0 and len(hint) >= 4:
                text = hint
            text = restore_voicing(text, box, hints)
            text, uncertain = reconcile_fragments(ocr, image, box, text, hints, directory, uncertainty_budget)
            uncertain += confirm_fragments(ocr, image, box, text, original, hints, directory, uncertainty_budget)
            if (component < 0 and component not in shared and not hint
                    and not plausible_crop_text(text, box, fonts[component])):
                skipped += 1
                counts['excluded']['density'] = counts['excluded'].get('density', 0) + 1
                continue
            if not japanese_text(text, languages[component]):
                if not punctuation_only(text):
                    skipped += 1
                    counts['excluded']['unreadable'] = counts['excluded'].get('unreadable', 0) + 1
                else:
                    counts['excluded']['punctuation'] = counts['excluded'].get('punctuation', 0) + 1
                continue
            result.append(page_block(component, box, text, uncertain, targets[component], fonts[component],
                                     directions[component], gray, labels, stats, shared=component in shared))
            if result[-1]['textStyle'] is not None and not hint and len(text) == 1:
                isolated.append((result[-1], box))
        verification_seconds += time.monotonic() - verifying
        if split and index == 0:
            opening = [block for block in unique_blocks(result) if block['textStyle'] is None]
            if len(opening) >= 3:
                publish_text(directory, {
                    'blocks': opening, 'skippedCount': skipped, 'elapsed': time.monotonic()-start,
                    'textOnly': not make_patches, 'review': review,
                    'pendingRegions': len(boxes)-len(group)+len(result)-len(opening)
                }, patches, name='opening')
    if cancelled(directory):
        write_state(directory, phase='cancelled')
        return
    verifying = time.monotonic()
    protected = check_isolated_glyphs(ocr, image, isolated)
    eligible = {b['id'] for b in unique_blocks(result) if b['textStyle'] is not None} - protected
    opened = [(c, b) for c, b in boxes if block_identifier(c, b) in eligible]
    verification_seconds += time.monotonic() - verifying
    if make_patches:
        patches.update(schedule_patches(patch_jobs, opened))
    timings = {'detection': detection_seconds, 'recognition': recognition_seconds,
               'verification': verification_seconds, 'visionWait': hint_wait}
    finish_page(directory, result, skipped, patches, start, make_patches=make_patches,
                retains_patches=not make_patches and review == 'complete',
                timings=timings, review=review, counts=counts)
    if not make_patches and review == 'complete' and not cancelled(directory):
        def restore(next_directory, next_start, jobs):
            patches = schedule_patches(jobs, closed + opened)
            finish_page(next_directory, result, skipped, patches, next_start, review=review, counts=counts)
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
    ocr = PageReader(root)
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
    restorer = BackgroundRestorer(root / 'models/big-lama.pt')
    repairs = ThreadPoolExecutor(max_workers=1, thread_name_prefix='background-repair')
    write_state(runtime, phase='ready')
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
