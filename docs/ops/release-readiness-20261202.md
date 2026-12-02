# BossAI 发布前验收与多场景实图

北京时间 2026 年 12 月 2 日

**发布结论：暂缓。** 扩展阵列 10/10 成功出图，7 项达到要求，1 项部分通过，2 项未通过。高密度业务图新增未确认的操作指令，精确编辑改变了指定区域之外的像素。iPhone、iPad 模拟器和同机覆盖升级通过。当前生产未修改，已分发 IPA 沿用。

## 复测方法和费用

- 初次验收用当前候选编译器的实际载荷测试了一张展馆夜间交接图。1392×1856，目视核对 17 项定稿，值班分机、门号、恢复条件和禁行项均正确。照片、图标和信息层次完整。分机号码用了本应仅用于异常信息的琥珀色。Logo 用测试原件合成，变更范围外 2,532,476 个 RGBA 像素完全一致。按此前预算计 ¥0.13。 [初次样张](../../outputs/release-readiness-20261202/candidate.png) · [图像回执](../../outputs/release-readiness-20261202/provider-receipt.json) · [Logo 像素证据](../../outputs/release-readiness-20261202/logo-proof.json)
- 扩展阵列从两个**实际验收候选 ZIP**提取代码，在本地隔离调用生产同款 5.5 型号，记录编译后的提示词、参考图顺序、实际尺寸和供应商回执。前置意图、会员鉴权、幂等、流式和扣费边界另用接口夹具验证。实图不包含线上账号、真实 iPhone 网络或生产流量。参考图来自同批生成的测试素材。样张涉及人物均为测试生成图。
- 新授权 ¥2。10 个请求各发一次，10 张返回，无二次重试。按供应商回执的输入张数和实际像素档估算新增 **¥1.85**，剩余 ¥0.15。组图编排、计费和幂等已做离线覆盖，透明抠图、付费拆层、4 张以外的附件数量无本轮真实样张。 [样张总览](../../outputs/release-readiness-20261202/image-matrix/contact-sheet.jpg) · [详细计划](../../outputs/release-readiness-20261202/image-matrix/test-plan.json) · [前 9 项回执](../../outputs/release-readiness-20261202/image-matrix/results.json) · [4 图用例回执](../../outputs/release-readiness-20261202/image-matrix/four-results.json)

## 10 项实图结果

| 用例 | 结论 | 对照观察与根因 |
|---|---|---|
| T01 电商商品主图 | 通过 · ¥0.13 | 出现单一墨绿杯、黑色提环盖、银色口沿和真实接触阴影，无伪品牌。 [样张](../../outputs/release-readiness-20261202/image-matrix/01-product.png) |
| T02 职业肖像 | 通过 · ¥0.13 | 竖版、深蓝外套、暖色光线与淡雀斑，有自然皮肤纹理。作为 T05 原图。 [样张](../../outputs/release-readiness-20261202/image-matrix/02-portrait.png) |
| T03 建筑夜景整体调色 | 通过 · ¥0.18 | 建筑主体、视角及主要窗格保留，玻璃和窗光变蓝青。平均 R−B 从 −2.31 到 −41.73。此类整体调色允许全图像素变化。 [原图](../../outputs/release-readiness-20261202/image-matrix/facade-reference.png) · [结果](../../outputs/release-readiness-20261202/image-matrix/03-tone.png) |
| T04 精确局部改号 | **未通过 · ¥0.18** | 6217→6218 正确，版面肉眼基本一致。选区外 2,568,827 像素中有 1,623,231 个发生变化，最大通道误差大于 15 的像素为 0。供应商收到的提示正确，当前生成式交付只做相似度诊断，未将变更限制在选区。 [修改结果](../../outputs/release-readiness-20261202/image-matrix/04-precision.png) · [像素统计](../../outputs/release-readiness-20261202/image-matrix/metrics.json) |
| T05 人像轻度修饰 | 通过 · ¥0.18 | 两侧雀斑略淡，脸型、眼鼻嘴、发型、服装、光线和原皮肤纹理保留。全图仅 208 像素的最大通道误差超过 15。 [原图和结果裁切](../../outputs/release-readiness-20261202/image-matrix/05-face-detail.jpg) |
| T06 两图参考 | 通过 · ¥0.23 | 同款杯的绿色、银口沿和提环留存，环境来自图二，有自然阴影和背景景深，无可见伪字。 [样张](../../outputs/release-readiness-20261202/image-matrix/06-multiref.png) |
| T07 教育无字插画、提示词原样传输 | 部分通过 · ¥0.13 | 供应商请求与用户提示逐字符相同。低饱和纸拼贴、从左到右和无文字均符合。第一格种子已经长出绿芽，和第二格阶段区别不够。示意理解发生在模型侧。 [样张](../../outputs/release-readiness-20261202/image-matrix/07-education.png) · [载荷](../../outputs/release-readiness-20261202/image-matrix/07-education-payload.json) |
| T08 514 字中文业务海报 | **未通过 · ¥0.23** | 23 项全部各传一次，视觉确认日期、门号、异常规则、分机及六个长段都出现。模型仍添加了虚构展馆标志、英文名、宣传语和“请各班组提前到达”，并把正常签到段归到异常区。未授权的操作指令没有出现在请求或定稿，根因在成图及交付核读。 [样张](../../outputs/release-readiness-20261202/image-matrix/08-long-copy.png) · [实际载荷](../../outputs/release-readiness-20261202/image-matrix/08-long-copy-payload.json) |
| T09 21:9 文旅版画 | 通过 · ¥0.13 | 2352×1008，河谷、桥、小屋完整，石版画表达与土红及新叶绿符合，无附加文字。 [样张](../../outputs/release-readiness-20261202/image-matrix/09-illustration.png) |
| T10 四图不同角色 | 通过 · ¥0.33 | 输入按商品、环境、阅读顺序、点缀色排列。玻璃大厅、右置保温杯、暗红石台和左留白正确，没有把种子、桥、河或参考画风误植成主视觉。 [样张](../../outputs/release-readiness-20261202/image-matrix/10-four-reference.png) · [素材顺序及哈希](../../outputs/release-readiness-20261202/image-matrix/10-four-reference-payload.json) |

“地面湿滑时暂停转运，值班主管确认后恢复”可追溯到展馆用例中用户明确提供的天气异常条款。此前截图显示这句符合该用例来源。“请各班组提前到达”是本轮新出现的无来源操作规则，需要拦截。 [原始用户消息证据](../../outputs/release-readiness-20261202/source-check.json)

## 已修复和已验证

- **普通生图重复传文案。** 初次实图载荷里同一份 17 项定稿出现两遍。删除重叠追加点，保留带角色的文案编译和旧格式兜底。候选 ZIP 回放普通、试用两种路径，514 字 23 项均各出现一次，旧项目内容未进入载荷。 [生图入口](../../cloudfunctions/bf-image/index.js) · [包内回放](../../outputs/release-readiness-20261202/release-payload-proof.json)
- **前置将内线误标公开号码。** 实际历史回放解析出的号码是正确的值班台分机 6217，规划指南仍硬加“全国服务热线”。改为复用号码语义格式化，保留内线前缀。 [意图入口](../../cloudfunctions/bf-api/intent-contract.js)
- **App 图片提示缓存。** 请求绑定已分开，清理只删字典没删顺序表，空 ID 也会形成不可消费项。修复后同时淘汰，拒绝空 ID。两种尺寸模拟器均通过独立用例。 [App 图片服务](../../BossAI/Services/ImageService.swift)
- **局部成品保真验证。** 用同一张 T04 模型输出，对当前样张的已知分机矩形做合成。肉眼可读 6218，区外 2,568,827 个 RGBA 像素逐点一致。此方法适用于用户选定或能够独立确认的区域。自然语言位置到选区的 App 接线仍待实现和真机验收。 [合成结果](../../outputs/release-readiness-20261202/image-matrix/04-precision-composite.png) · [现有像素工具](../../scripts/verify-edit-pixels-20261201.py)
- **长正文备选渲染。** 复用项目字体渲染器，以无字展馆图为背景，把 514 字排入 23 个可追踪文本框，正文基准字体约 40.85 px，无新增模型文字。成品左右列失衡，后续六段被归到异常标题下，并未保留琥珀色异常区，不能作为默认发布方案。 [排字验证图](../../outputs/release-readiness-20261202/image-matrix/08-deterministic-proof.png) · [文字区域清单](../../outputs/release-readiness-20261202/image-matrix/08-deterministic-manifest.json)

## 服务端与客户端核验

- Node 18.15.0 全量 **1097/1097**，覆盖接口、引用、权限、计费幂等、流式、管理端与重试相关用例。保留线上两个函数的原始 ZIP，SHA-256 与腾讯云一致。基于这两份 ZIP 制作候选，只替换与本次图像链路相关的文件。其余 bf-api 5,653 项与 bf-image 6,175 项逐项哈希一致，保留 DS 线上已有规则、审批和账务代码。依赖锁未变。生产探针 /api/health 与 /img/ping 返回 200，未登录 /api/me 返回 401。 [Node 18 日志](../../outputs/release-readiness-20261202/backend-node18-gate.txt) · [部署包核验](../../outputs/release-readiness-20261202/package-evidence.json) · [线上探针](../../outputs/release-readiness-20261202/production-smoke.json)
- iPhone 与 iPad 分别执行 64 项应用测试和 8 项 UI 测试，均 0 失败。覆盖键盘、聊天滚动、布局旋转、图片编辑比例、参考图绑定、价格提示隔离和文档导出测试。基于归档的 2026112702 构建源码，在同一个 iPad 模拟器先写会话、附件和记忆，再覆盖安装候选，数据读取和登录入口均通过。当前环境没有可操作的实体 iPhone 或 iPad，签名安装、弱网及客户实际使用方式仍待设备验收。 [双端 CI](https://github.com/moli815/aigc-video/actions/runs/46786525197) · [iPad 覆盖升级 CI](https://github.com/moli815/aigc-video/actions/runs/46788197371) · [覆盖升级日志](../../outputs/release-readiness-20261202/log-upgrade/upgrade.log)

## 发布前行动

1. **P0 业务文案证据核对。** 用受控 OCR 或可定位文本层，逐行比对本轮确认的可见正文及相应区域。凡新增指令、数字、品牌、联系方式或错误归类均拒绝直接发布。优先复用原生文案核读与现有字体排版，只有明确要求逐字、视觉仍合格且测过字体和排版时才走确定性文字合成。T08 同题验收必须满足 23 项保留、场景清楚、正常段落不进异常区、无新增规则且手机可读。
2. **P1 局部修改选择区域。** 优先沿用原图资产和确定性合成。对用户明确要求区域外像素不变的请求，只有选区可靠时才合成并核验。此门槛不用于用户要求整体换色、全局修饰或重绘的请求。复测 T04 及“删除右上两行、保留橙线”，选区外差异必须为 0。
3. **P1 交付复核。** 在现有 IPA 与候选分别使用隔离测试账号，验收登录、附件、局部编辑、弱网重连、重试取回同一结果和不重复计费。通过后重查线上包哈希与 runtime，按已备份版本发布，并通过同一请求 ID 观察实际交付和计费。本轮未部署，未触发分发 IPA。
4. **P2 进一步覆盖。** T07 用三格清晰的“干燥未发芽种子→幼苗→开花”再测。后续独立覆盖透明抠图、拆层、长会话自动召回、6–8 张真实附件、真机文件导出和联网引用。十个用例是代表性检查。

两个平台的官方指导都强调明确素材角色、编辑范围与保留项。Seedream 提供生成与编辑能力，交付时仍需要业务校验。与历史 ChatGPT 同题展馆样张相比，本轮更接近高密度、真实场景背景和分区重点，但业务新增指令的风险优先级高于风格相似度。 [Seedream 5.5](https://docs.volcengine.com/docs/ark/seedream-5-5?lang=zh) · [OpenAI 图像提示与验收](https://developers.openai.com/api/docs/guides/image-prompting) · [展馆同题存档](ds-review-release-1649-audit-20261201.md)
