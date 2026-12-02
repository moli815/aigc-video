# BossAI 三项成图问题迭代与复验

北京时间 2026 年 12 月 2 日 10:15 · 服务端候选

## 逐项结论

| 原问题 | 本轮处理 | 复验 |
|---|---|---|
| T04 只改分机，区域外被改动 | 明确要求像素不变时，前置保留本轮原话。服务端跳过旧海报重排和分辨率档位转换，确认原画布与单一像素选区，再从候选图取出该选区贴回原图。缺少选区、尺寸不符或框住整张图时返回明确错误。 | 上轮真实图通过候选 HTTP 回放，原画布 1392×1856，6218 可读，选区内 10,735 像素变化，外部 2,568,827 个 RGBA 像素逐点相同。重放同一请求命中缓存，无第二次图片调用。 [回放记录](../../outputs/fidelity-iteration-20261202/replay.json) · [最终样张](../../outputs/fidelity-iteration-20261202/t04-http-composed.png) |
| T08 514 字海报自行新增运营指令 | 长文明确要求只用定稿时，禁止走未核读的生成路径。若服务端启用了已有的原稿核读流程，由其对全部文字区域做比对，多出的识别行不可通过。缺少核读配置时在调用供应商前结束。现有排字修正正文经过联系方式后仍错误归入上一节的问题。 | 原 23 项/514 字请求在缺核读的候选环境返回 `IMAGE_TEXT_REVIEW_REQUIRED`，供应商零调用。已有场景图的字体排版复跑显示 23 个唯一文本框，没有生造运营指令，后续普通正文脱离异常区。备用图仍偏文档式且未体现琥珀色异常块，仅证明保真和分组，不能作为默认商业海报效果。 [排字结果](../../outputs/fidelity-iteration-20261202/t08-approved-copy.png) · [文字结构](../../outputs/fidelity-iteration-20261202/t08-approved-copy-manifest.json) |
| T07 教育图看不清种子和发芽的区别 | 对照供应商提示指南，把三个阶段具体写为完整种皮、带根的双叶幼苗和带花成熟植株，并给出两个箭头。原样直传路径仍按用户原文发送。 | 真实 1920×1080 图通过，三阶段、两处箭头、纸拼贴和无字均符合。改进来自指令区分，不会强改用户原样直传的提示。 [复测图](../../outputs/release-readiness-20261202/image-matrix/11-education-retest.png) · [实际载荷](../../outputs/release-readiness-20261202/image-matrix/11-education-retest-payload.json) · [回执](../../outputs/release-readiness-20261202/image-matrix/11-education-retest-receipt.json) |

## 研究与实现范围

火山方舟的图层拆分可返回规整文字的 OCR 以及位置，不能作为所有字体、图标和非文字标识的完整识别承诺。已有原稿核读运行时的逐行匹配可用于拒绝意外文字。实际需要像素一致时，主流图片工具采用原图和选区结果合成。此次复用项目中已有的 PNG 解码、账户资产入库、请求幂等和字体排版，不引入外部库或运行时依赖。 [Seedream 5.5](https://docs.volcengine.com/docs/ark/seedream-5-5?lang=zh) · [官方 OCR 字体范围](https://docs.volcengine.com/docs/ark/ocr-supported-fonts?lang=en) · [OpenAI 图像编辑提示](https://developers.openai.com/api/docs/guides/image-prompting) · [OpenAI 图像验收样例](https://developers.openai.com/cookbook/examples/multimodal/image_evals)

本轮新增一张 5.5 实图，按回执估算 ¥0.13。累计占本次 ¥2 扩展预算的 ¥1.98。T04 和 T08 使用已存样张及候选 HTTP 回放，未新增生图费用。

## 回归与发布状态

- 匹配线上 Node 18.15 的后端回归 **1101/1101**。新重点覆盖旧比例误转重排、未明确选区无付费调用、同请求缓存、全画布选区拒绝、未核读长文拒绝和异常分组。五份 shared 内容检查一致。 [回归日志](../../outputs/fidelity-iteration-20261202/accepted-tests-node18.txt) · [新增回归](../../tests-backend/image-delivery-fidelity.test.js)
- 基于已核验的线上备份重新打出两个候选 ZIP，锁文件、审批、账务及其他非范围文件未改。今回滚沿用原备份，本轮无生产部署、配置变更或 IPA 改动。 [候选与备份 SHA-256](../../outputs/fidelity-iteration-20261202/package-evidence.json)
- 严格局部编辑已接通**明确选区**的服务端路径。只有“右上角”等自然语言位置时，当前路径要求确认选区。客户端可视选区、自动定位、以及精确修改目标内容的独立核验仍需验收。一般换色、修图不受严格选区约束。
- 锁稿超长海报已能拦住未复核交付。配置了图层核读的长文真链路，还需以同题实图验证无新增标志、颜色限制、版式以及视读完整性。当前 ¥2 额度余约 ¥0.02，未额外运行付费拆层。实体设备验收仍沿用上一轮待验状态。
