"""Install model weights into the app's isolated OCR directory."""
from pathlib import Path
from concurrent.futures import ThreadPoolExecutor
import hashlib
import os
import requests
import json
import sys
import time

root = Path(os.environ.get('SHIORI_OCR_ROOT', str(Path.home() / 'Library/Application Support/Shiori/OCR')))
verify_only = '--verify-only' in sys.argv
models = root / 'models'
models.mkdir(parents=True, exist_ok=True)

def weights(name, url, expected):
    path = models / name
    path.parent.mkdir(parents=True, exist_ok=True)
    valid = False
    if path.is_file():
        with path.open('rb') as existing:
            valid = hashlib.file_digest(existing, 'sha256').hexdigest() == expected
    if not valid:
        if verify_only:
            raise RuntimeError(name + ' is missing or failed checksum verification')
        temporary = path.with_suffix('.download')
        digest = hashlib.sha256()
        try:
            with requests.get(url, stream=True, timeout=(30, 120)) as response:
                response.raise_for_status()
                total = int(response.headers.get('content-length', 0))
                received, last_report = 0, 0
                with temporary.open('wb') as output:
                    for chunk in response.iter_content(1024 * 1024):
                        output.write(chunk)
                        digest.update(chunk)
                        received += len(chunk)
                        if time.monotonic() - last_report > .75:
                            suffix = (' / %.0f MB' % (total/1024**2)) if total else ' MB'
                            print(json.dumps({'message': '下载 %s：%.0f%s' % (name, received/1024**2, suffix)}, ensure_ascii=False), flush=True)
                            last_report = time.monotonic()
            if digest.hexdigest() != expected:
                raise RuntimeError(name + ' failed checksum verification')
            os.replace(temporary, path)
        finally:
            temporary.unlink(missing_ok=True)
    print(json.dumps({'message': name + ' 已通过校验'}, ensure_ascii=False), flush=True)


def detector():
    weights('comictextdetector.pt',
            'https://github.com/zyddnys/manga-image-translator/releases/download/beta-0.2.1/comictextdetector.pt',
            '1f90fa60aeeb1eb82e2ac1167a66bf139a8a61b8780acd351ead55268540cccb')


def inpainting():
    weights('big-lama.pt',
            'https://github.com/enesmsahin/simple-lama-inpainting/releases/download/v0.1.0/big-lama.pt',
            '7ba7aa7ac37a4d41fdbbeba3a2af7ead18058552997e3a3cd1a3b2210c9e6b4c')


def recognition():
    revision = '81ff4f3313263d1da349946a9dd20d14e0fb0e66'
    base = 'https://huggingface.co/muscgab/manga-ocr-nar-small/resolve/' + revision + '/'
    package = 'coreml/mangaocr_nar_small_fp16.mlpackage/'
    assets = {
        'LICENSE': 'cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30',
        'LICENSE_MODEL': 'e66c269d4819aaab34b49ef5220c4ddab6756f21bb5180761a4eb8561f2b7bbd',
        'NOTICE.md': '2ac6cbd920832dd5c7038866a3e36c4bb9174d074c2a492ba0e5165948cd173f',
        'THIRD_PARTY_LICENSE_MONKEYOCRV2': '0977b6c98fc9e60d620baff8a3e28dc3876538ea66d3bddabd0e6c20d3401cbb',
        package + 'Manifest.json': '6f94922f0b0aa9e14c44c73357c13fbaa9b3e96cc65c954cd227da758044621b',
        package + 'Data/com.apple.CoreML/model.mlmodel': '8dce66cd3397bfe428390300800f587f13cc8806c6bcc50e6bd56104cffc658f',
        package + 'Data/com.apple.CoreML/weights/weight.bin': '6278c58e20c5cf27ca2fb2ed26ad70df137c84d9644779c596d91b5dd33a42a0',
        'nar_vocabulary_6817.json': '9f1059427b54216c869dbf1244157f86bef74b1a0061c46a6001402c6f0c1dbf',
    }
    for name, digest in assets.items():
        weights('nar-small-' + revision[:7] + '/' + name, base + name, digest)


if __name__ == '__main__':
    with ThreadPoolExecutor(max_workers=3) as pool:
        futures = [pool.submit(work) for work in (detector, recognition, inpainting)]
        for future in futures:
            future.result()
