# Swift 本地分词与 Core ML smoke 审查

基线本地提交：`4a32b7c`。本轮工具和结果仍在工作区，未修改App或Xcode工程，未运行iPhone推理。

## 实测

| 检查 | 结果 |
| --- | --- |
| 同一份原tokenizer-golden.jsonl | 92/92逐ID和mask一致 |
| 扩展JSONL有效输入 | 653/653，token ID、mask、padding逐项一致 |
| 超长/非法padding | 3/3按预期拒绝，无静默截断 |
| Swift直接调用Core ML与Python向量 | 488/488 |
| 最大向量逐维误差 | 2.4959445e-07 |
| 最低向量余弦 | 0.999999999999504 |
| 原92题纯向量事实Top-1/4/10 | 0题漂移 |
| 原92题混合事实前4/对白前2 | 0题漂移 |

656条=原92题+385条文档+32条Unicode专项+4条原始输入+128条固定种子Unicode组合+2条511/512-token边界+9条padding+1条不加特殊token+3条拒绝。488条向量对照=92题+385文档+2边界+9 padding；其余额外输入只测分词。

混合召回维持45/45可回答题、37/37目标事实和40/40反馈检查；原7道无证据题仍为0/7返回空，这次未新增拒答策略。

## 核查发现与修复

直接使用原始tokenizer.json及HF swift-transformers固定版本时，92题与385条文档都一致，但526条扩展测试只通过512条。14个失败例见[候选库原始结果](hf-expanded-results.jsonl)，输入快照见[hf-candidate-fixtures.jsonl](hf-candidate-fixtures.jsonl)。

1. Transformers5.20.2加载XLM-R时会重建实际管线：运行时为Precompiled正规化，再做WhitespaceSplit→Metaspace；原JSON为Precompiled+Replace、再单独Metaspace。必须导出Python实际运行的tokenizer，而非把原JSON原封不动移植。

2. 候选Swift库的PrecompiledNormalizer是简化NFKC实现；分解韩文等输入与模型自带字符映射不同。最终工具使用当前检查点专用Swift实现，直接读取同一张Darts字符映射表，随后做相同的空白切分和Unigram最高分分词。

3. 词表键按UTF8字节比较，避免Swift String把规范等价字符合并。特殊token在正规化前识别；实际输入中的<pad>仍有mask=1，只有补齐的pad才是0。

最终Swift包无外部SPM依赖，只使用Foundation、CryptoKit和CoreML；原候选库没有加入App。算法出处与许可证见[THIRD-PARTY.md](../swift-tools/THIRD-PARTY.md)。

## 可复现性与边界

[运行说明及模块职责](../swift-tools/README.md)；[汇总与哈希](evaluation.json)；[逐题召回排名](retrieval-comparison.jsonl)。Python只生成参考/核验结果；实际分词和Core ML预测由Swift二进制完成。

支持当前E5单句输入，最多512 tokens，右侧padding；不实现句对、decode、采样或其他tokenizer配置。Unicode组合测试是固定种子的回归，不能穷尽所有Unicode序列；Swift与Rust的字素分组版本差异仍需在未来升级工具链时重跑。

本机模型加载/编译约0.719s，不含tokenizer初始化，也不是iPhone性能。分词器解析完整JSON词表及内存占用尚待Air真机评估；不能把本轮Mac通过当作App和iOS16真机已验证。

后续App集成必须使用本轮导出的有效tokenizer及其哈希；不能退回原始JSON，也不能把ID=0的<s>当作padding。
