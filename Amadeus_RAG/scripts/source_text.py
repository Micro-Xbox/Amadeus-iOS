"""按物理行与可选字符范围读取原文；字符坐标从0开始、末尾不包含。"""


def extract_ref(ref, source_lines):
    lines = source_lines[ref["source_id"]]
    lower, upper = ref["line_start"], ref["line_end"]
    if not 1 <= lower <= upper <= len(lines):
        raise ValueError("来源行号越界")
    text = "\n".join(lines[lower - 1:upper])
    if "char_start" in ref or "char_end" in ref:
        if lower != upper or not {"char_start", "char_end"} <= ref.keys():
            raise ValueError("字符范围必须同时提供起止值，且只引用一行")
        start, end = ref["char_start"], ref["char_end"]
        if type(start) is not int or type(end) is not int or not 0 <= start < end <= len(text):
            raise ValueError("来源字符范围越界")
        text = text[start:end]
    return text
