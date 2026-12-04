"""中文双字词与英文单词的轻量BM25对照，不依赖额外分词包。"""

import math
import re
import unicodedata
from collections import Counter

import numpy as np


def terms(text):
    text = unicodedata.normalize("NFKC", text).casefold().replace("岡部", "冈部").replace("中鉢", "中钵")
    for old, new in [("妈妈", "母亲"), ("爸爸", "父亲"), ("没有见过", "没见"),
                     ("没见过", "没见"), ("国外", "出国")]:
        text = text.replace(old, new)
    tokens = re.findall(r"[a-z0-9@]+", text)
    for run in re.findall(r"[\u3400-\u9fff]+", text):
        tokens.extend(run[i:i+2] for i in range(len(run)-1))
        if len(run) == 1:
            tokens.append(run)
    return tokens


class LexicalIndex:
    def __init__(self, chunks):
        self.count = len(chunks)
        self.fields = []
        for weight, texts in [(2., [c["claim_zh"] for c in chunks]),
                              (1., ["\n".join(e["text_en"] for e in (c.get("source_evidence") or []) if "text_en" in e) for c in chunks])]:
            counts = [Counter(terms(text)) for text in texts]
            lengths = [sum(c.values()) for c in counts]
            frequency = Counter(term for c in counts for term in c)
            self.fields.append((weight, counts, lengths, max(1., sum(lengths)/len(lengths)), frequency))

    def scores(self, question):
        query = set(terms(question))
        scores = np.zeros(self.count, dtype=np.float32)
        for weight, counts, lengths, average, frequencies in self.fields:
            for term in query:
                df = frequencies.get(term, 0)
                if not df:
                    continue
                idf = math.log(1 + (self.count-df+.5)/(df+.5))
                for i, count in enumerate(counts):
                    tf = count.get(term, 0)
                    if tf:
                        scores[i] += weight * idf * tf * 2.2 / (tf + 1.2 * (.25 + .75*lengths[i]/average))
        return scores
