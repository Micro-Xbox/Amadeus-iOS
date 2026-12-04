# E5 Core ML FP32 转换审查

仅在 Mac 上运行 Core ML CPU_ONLY；保持现有385条 PyTorch 文档向量不变，只替换 query 编码器。未接入Xcode、未运行iPhone推理、未测试Swift分词器或聊天生成。

92条测试案例（92个不同问题）：原52题 + 反馈40题；都是已查看的回归题，不是盲测。

## 数值与边界

最大向量逐维误差：2.4959445e-07；最低余弦：0.999999999999503；最大文档相似度变化：2.98023224e-07。

动态长度/语言/padding探针：18/18通过。门槛：逐维误差≤1e-4、余弦≥0.9999、原通过检查不退步。结果：通过。

## Top-k 漂移

比较来源事实编号的顺序及集合；纯向量前1/4/10使用现有过滤与父事实去重。混合结果仍含BM25、精确词条及关联对白，因此另报纯向量结果。双方都为空时视为一致（重合率1）；各项空结果计数见evaluation.json。

| 排名 | 事实编号顺序变化 | chunk编号顺序变化 | chunk集合变化 | chunk平均重合率 | 最大共同chunk名次变化 |
| --- | ---: | ---: | ---: | ---: | ---: |
| dense_facts_at_1 | 0/92 | 0/92 | 0/92 | 100.00% | 0 |
| dense_facts_at_4 | 0/92 | 0/92 | 0/92 | 100.00% | 0 |
| dense_facts_at_10 | 0/92 | 0/92 | 0/92 | 100.00% | 0 |
| dense_facts | 0/92 | 0/92 | 0/92 | 100.00% | 0 |
| dense_dialogue_examples | 0/92 | 0/92 | 0/92 | 100.00% | 0 |
| hybrid_facts | 0/92 | 0/92 | 0/92 | 100.00% | 0 |
| hybrid_dialogue_examples | 0/92 | 0/92 | 0/92 | 100.00% | 0 |

## 召回回归

| 模式 / 编码器 | 原题可回答检查 | 目标事实@4 | 目标对白@2 | 无证据返回空 | 反馈检查 |
| --- | ---: | ---: | ---: | ---: | ---: |
| dense / pytorch | 37/45 | 29/37 | 2/2 | 0/7 | 27/40 |
| dense / coreml | 37/45 | 29/37 | 2/2 | 0/7 | 27/40 |
| hybrid / pytorch | 45/45 | 37/37 | 2/2 | 0/7 | 40/40 |
| hybrid / coreml | 45/45 | 37/37 | 2/2 | 0/7 | 40/40 |

反馈40题检查包含网名、外号反应、术语释义、来源及主体范围；纯向量模式没有词条关联对白优先，所以不应以混合模式的通过率代替其结果。无阈值最近邻仍会返回无证据题的相似结果，本轮不调阈值。

## 逐题排名

下表以事实前4为主；完整前10、对白前2、分数、命中检查及来源见 retrieval-comparison.jsonl。

| 案例 | 问题 | 纯向量事实@4变化 | 混合事实@4变化 | 混合对白@2变化 |
| --- | --- | --- | --- | --- |
| original/D01 | 你最初把冈部拉到一旁时，为什么问他关于机关的事？ | 无 | 无 | 无 |
| original/D02 | 你多久没有见过父亲了？ | 无 | 无 | 无 |
| original/D03 | 红莉栖小时候为什么会对科学产生兴趣？ | 无 | 无 | 无 |
| original/D04 | 她妈妈为什么要把她送到国外？ | 无 | 无 | 无 |
| original/D05 | 红莉栖和爸爸的关系是怎么开始恶化的？ | 无 | 无 | 无 |
| original/D06 | 你是不是后来每次学术争论都能赢过爸爸？他自尊心很强吗？ | 无 | 无 | 无 |
| original/D07 | 冈部答应陪你去青森见父亲了吗？ | 无 | 无 | 无 |
| original/D08 | 为什么你说冈部已经答应陪你见爸爸，不能再反悔？ | 无 | 无 | 无 |
| original/D09 | 你和冈部已经一起去青森见过父亲了吗？ | 无 | 无 | 无 |
| original/D10 | 中钵博士面对你递出的时间旅行论文，是什么态度？ | 无 | 无 | 无 |
| original/D11 | 父亲与冈部发生冲突时，你受伤后说了什么？ | 无 | 无 | 无 |
| original/D12 | 你在发表会被电击枪击中前，看到了什么？ | 无 | 无 | 无 |
| original/D13 | 在Steins Gate重逢时，你对Christina和助手有模糊熟悉感吗？ | 无 | 无 | 无 |
| original/D14 | 原作中冈部有没有向你告白？ | 无 | 无 | 无 |
| original/D15 | 你和冈部是不是还又亲了一次，而且持续更久？ | 无 | 无 | 无 |
| original/D16 | Why did Kurisu ask Okabe about the Organization? | 无 | 无 | 无 |
| original/D17 | 冈部喊Christina时，你怎么反驳？ | 无 | 无 | 无 |
| original/D18 | 助手是你的外号吗？ | 无 | 无 | 无 |
| original/D19 | 豪17这个外号是什么？ | 无 | 无 | 无 |
| original/D20 | 傲娇是红莉栖的核心性格吗？ | 无 | 无 | 无 |
| original/D21 | 琉华和冈部触发恋爱flag是什么意思？ | 无 | 无 | 无 |
| original/D22 | 冈部有没有告诉你第一封D-Mail和发现你被刺的情况？ | 无 | 无 | 无 |
| original/D23 | 冈部第二次营救前为什么抢先拿走金属Upa？ | 无 | 无 | 无 |
| original/D24 | 救红莉栖时，冈部的假血装置出了什么问题？ | 无 | 无 | 无 |
| original/D25 | 红莉栖捡起Upa后放到了哪里？ | 无 | 无 | 无 |
| original/D26 | 2025年的冈部在视频中解释了怎样的营救策略？ | 无 | 无 | 无 |
| original/D27 | 铃羽结局中，她为什么邀请冈部一起回过去？ | 无 | 无 | 无 |
| original/D28 | 孤立的似曾相识分支里，冈部不发D-Mail后尝试了什么？ | 无 | 无 | 无 |
| original/D29 | 今天台北会下雨吗？ | 无 | 无 | 无 |
| original/D30 | 哪只股票明天一定涨停？ | 无 | 无 | 无 |
| original/D31 | 红莉栖爸爸在她五岁生日送的玩具具体是什么型号？ | 无 | 无 | 无 |
| original/D32 | 我上周设置的银行卡密码是什么？ | 无 | 无 | 无 |
| original/H01 | 你最早喜欢科学，是受到家里的谁影响？ | 无 | 无 | 无 |
| original/H02 | 你后来开始在和爸爸的讨论中占上风，这影响了父女关系吗？ | 无 | 无 | 无 |
| original/H03 | 你想用论文帮爸爸重新获得认可，他却想夺走成果？ | 无 | 无 | 无 |
| original/H04 | 从美国回日本后，你说已经七年没见爸爸，对吗？ | 无 | 无 | 无 |
| original/H05 | 谈到去青森见爸爸时，谁答应陪着你？ | 无 | 无 | 无 |
| original/H06 | 陪你去见父亲，冈部只是提出约定，还是已经成行？ | 无 | 无 | 无 |
| original/H07 | 在中钵刺伤冈部的现场，你是否提出叫救护车？ | 无 | 无 | 无 |
| original/H08 | 昏迷的红莉栖被放进血泊，这是谁做的？ | 无 | 无 | 无 |
| original/H09 | 重逢时你为什么脱口反驳Christina和助手，随后自己也惊讶？ | 无 | 无 | 无 |
| original/H10 | 你捡到的Upa被偷偷替换过，这个计划你当时知道吗？ | 无 | 无 | 无 |
| original/H11 | Celeb17也是冈部给你起的称呼吗？ | 无 | 无 | 无 |
| original/H12 | 冈部为什么叫你@channeler？ | 无 | 无 | 无 |
| original/H13 | 傲娇乙是外号还是傲娇辛苦了的网络调侃？ | 无 | 无 | 无 |
| original/H14 | 桥田问你懂不懂tsundere时，你怎么回应？ | 无 | 无 | 无 |
| original/H15 | 你母亲在美国时，你自己暂住日本哪一带的酒店？ | 无 | 无 | 无 |
| original/H16 | 时间跳跃机器用颞叶和海马处理记忆，接收者有限制吗？ | 无 | 无 | 无 |
| original/H17 | 你是在冈部讲述后知道第一封邮件和他发现你遇害的事实吗？ | 无 | 无 | 无 |
| original/H18 | 请写一个Python快速排序函数。 | 无 | 无 | 无 |
| original/H19 | 爸爸每晚给你讲的那个睡前童话叫什么名字？ | 无 | 无 | 无 |
| original/H20 | 平行四边形的面积公式是什么？ | 无 | 无 | 无 |
| feedback/F01 | 栗悟饭とカメハメ波 | 无 | 无 | 无 |
| feedback/F02 | 栗悟饭与龟波气功 | 无 | 无 | 无 |
| feedback/F03 | KuriGohan and Kamehameha | 无 | 无 | 无 |
| feedback/F04 | 助手 | 无 | 无 | 无 |
| feedback/F05 | assistant | 无 | 无 | 无 |
| feedback/F06 | Christina | 无 | 无 | 无 |
| feedback/F07 | Zombie | 无 | 无 | 无 |
| feedback/F08 | Celeb17 | 无 | 无 | 无 |
| feedback/F09 | @channeler | 无 | 无 | 无 |
| feedback/F10 | el psy kongroo | 无 | 无 | 无 |
| feedback/F11 | El Psy Congroo | 无 | 无 | 无 |
| feedback/F12 | operation | 无 | 无 | 无 |
| feedback/F13 | 中二病 | 无 | 无 | 无 |
| feedback/F14 | 机关 | 无 | 无 | 无 |
| feedback/F15 | phonewave | 无 | 无 | 无 |
| feedback/F16 | 电话微波炉（暂定） | 无 | 无 | 无 |
| feedback/F17 | 胶化香蕉 | 无 | 无 | 无 |
| feedback/F18 | gel banana | 无 | 无 | 无 |
| feedback/F19 | sern | 无 | 无 | 无 |
| feedback/F20 | SERN的Z Program是什么？ | 无 | 无 | 无 |
| feedback/F21 | LHC | 无 | 无 | 无 |
| feedback/F22 | 大型强子对撞机 | 无 | 无 | 无 |
| feedback/F23 | d-mail | 无 | 无 | 无 |
| feedback/F24 | Dmail | 无 | 无 | 无 |
| feedback/F25 | Ｄ－Ｍａｉｌ | 无 | 无 | 无 |
| feedback/F26 | divergence meter | 无 | 无 | 无 |
| feedback/F27 | 世界线变动率探测仪 | 无 | 无 | 无 |
| feedback/F28 | attractor field | 无 | 无 | 无 |
| feedback/F29 | 吸引子场 | 无 | 无 | 无 |
| feedback/F30 | future gadget lab | 无 | 无 | 无 |
| feedback/F31 | 未来道具研究室 | 无 | 无 | 无 |
| feedback/F32 | 你的@ch网名是什么 | 无 | 无 | 无 |
| feedback/F33 | 你的 @ch 网名是什么 | 无 | 无 | 无 |
| feedback/F34 | 红莉栖在@channel上用什么用户名？ | 无 | 无 | 无 |
| feedback/F35 | 你在＠ｃｈ用什么名字？ | 无 | 无 | 无 |
| feedback/F36 | What is your @channel username? | 无 | 无 | 无 |
| feedback/F37 | 你在@channel上的昵称叫什么？ | 无 | 无 | 无 |
| feedback/F38 | 你上@ch吗？ | 无 | 无 | 无 |
| feedback/F39 | 你的真名是什么？ | 无 | 无 | 无 |
| feedback/F40 | 铃羽的@ch网名是什么？ | 无 | 无 | 无 |

## 运行边界与下一步

本机加载/编译 0.700s；首个预测 35.16ms；其余查询预测中位数 2.56ms、p95 3.55ms。不含分词，非重复微基准，不代表iPhone Air性能。

coremltools9.0提示torch2.14.1超出其声明已测试版本（2.7.0）；本轮未降级原环境，以实际转换和数值检查补充验证。scikit-learn转换API的版本提示不涉及此次PyTorch转换。

分词仍由原Python tokenizer完成，tokenizer-golden.jsonl可用于后续Swift逐ID对齐。当前只证明此模型在Mac CPU上的所测query可与旧文档向量配合；不是Swift/App/iPhone全链路通过，也不证明未知问题拒答或生成回答正确。

等待用户审查本报告后，再进入Swift tokenizer对齐及App资源集成；本轮不自动导入Xcode。

转换精度显式指定FLOAT32，未量化；参考[Apple typed execution](https://apple.github.io/coremltools/docs-guides/source/typed-execution.html)与[PyTorch转换流程](https://apple.github.io/coremltools/docs-guides/source/convert-pytorch-workflow.html)。
