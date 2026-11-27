# X 数据源核验

2026-11-27 12:43（Asia/Shanghai），使用无需登录的公开文档、X 官方 oEmbed、短链响应头和 GitHub 公共 REST 核对。没有调用会消耗 X API 额度的时间线、用户或帖子查询。

## 真实样本

| 公开原帖 | 可核对的仓库链接 | GitHub 核验 |
| --- | --- | --- |
| [@geekbb / 2055928306445537576](https://x.com/geekbb/status/2055928306445537576) | oEmbed 返回本人及原帖地址。`t.co/y6fVgEiBDB` 的 HTTP 301 `Location` 指向 `https://github.com/basionwang-bot/HermesPet`。 | REST `id=1239473321`，`full_name=basionwang-bot/HermesPet`，`private=false`。 |
| [@osanseviero / 2002747011230269893](https://x.com/osanseviero/status/2002747011230269893) | oEmbed 返回本人及原帖地址。`t.co/kGs3tOXtzY` 的 HTTP 301 `Location` 指向 `https://github.com/google/A2UI/`。 | REST 对旧名跟随公开重定向，返回 `id=1063641074`，`full_name=a2ui-project/a2ui`，`private=false`。 |

复核步骤是对 `https://publish.x.com/oembed` 附 `url=<帖子链接>&omit_script=true` 做 GET，只在内存提取作者、原帖 URL 和短链。对已看到的短链做 HEAD，记录 `Location`。最后对 `https://api.github.com/repos/{owner}/{repo}` 做 GET，跟随 GitHub 自身重定向，读取 `id`、`full_name`、`private`。未持久化 oEmbed HTML、全文、用户资料或媒体。[oEmbed 文档](https://docs.x.com/x-for-websites/oembed-api) · [GitHub REST 仓库接口](https://docs.github.com/en/rest/repos/repos#get-a-repository)

两个正例由帖子直接到达项目，第二个同时验证旧仓库名。另据协调者的独立核验，`karpathy/autoresearch` README 引用 [2029701092347630069](https://x.com/karpathy/status/2029701092347630069) 和 [2031135152349524125](https://x.com/karpathy/status/2031135152349524125)，其 oEmbed 短链指向帖子图片；这两条不满足“帖子内提供 GitHub 仓库链接”的收录规则。仓库引用帖子与帖子推荐仓库分别核验。

## 官方接口与样本边界

- 用户时间线按稳定用户 ID 请求 `GET /2/users/{id}/tweets`，支持应用 Bearer 鉴权、`start_time`、`max_results=5…100`、`pagination_token`、排除回复及转推。用户时间线一般最多回溯 3,200 条，排除回复的查询最多回溯最近 800 条。引用帖只读取作者自己发出的文字和 URL 实体。批量回查 `GET /2/tweets` 每次最多 100 个字符串 ID。[接口定义](https://docs.x.com/x-api/users/get-posts) · [时间线集成说明](https://docs.x.com/x-api/posts/timelines/integrate) · [原帖查询](https://docs.x.com/x-api/posts/lookup/introduction)
- 适配器按操作定义请求 `post.fields`。时间线集成示例仍用 `tweet.fields`，两处文档有差异。适配器的最终参数、回查归属字段、分页边界及错误格式需要使用获批凭据核对；fixture 验证协议映射和失败路径。公开 oEmbed 的两条记录只用于验证帖子到仓库的链路。名单、一周覆盖率、遗漏原因、入选延迟分位数和实际额度均待确认。
- App 使用 `X-SC-Svc: discovery` 取得目录，不接触 X 凭据。采集默认禁用，定时任务另须显式设置 cron。采集使用当前名单、保留窗口与逐账号页数上限。名单退出、确认受保护、撤回、超过约定窗口或公开仓库失效会在下次完整发布时撤除。部分翻页、超页数、未明确说明的缺项、服务错误和限流保留旧版；下一次获准触发重新取数。限流按 `x-rate-limit-reset`／`Retry-After` 延后，应用重启后的首次请求仍可能收到上游限流。凭据失效、余额耗尽须由运营确认后恢复。[限流](https://docs.x.com/x-api/fundamentals/rate-limits)

## 费用和许可

截至核验日，官方文档列 Posts Read 为 **USD 0.005 / 返回资源**，User Read 为 **USD 0.010 / 返回资源**。计费去重窗口在 UTC 零点重置。同一资源在窗口内重复读取通常去重，官方注明这是软保证。每次 HTTP 调用可能返回多个计费资源。以每天 100 个不同帖子和 5 个不同用户为例，基础读费用估算为每日 USD 0.55，一周 USD 3.85。次日的重新核验、展开资源及账单差异按实际返回值调整。控制台支持账期支出上限，达到上限后请求阻断至下一账期。实际试采成本和运营预算仍待确认。[X API 计价及去重](https://docs.x.com/x-api/getting-started/pricing)

公开展示要遵循 X 的署名、展示和可用性规定。缓存内容须随原帖修改、删除、保护或平台下架更新；收到 X 或相关账号持有人要求时，政策要求尽快或在 24 小时内处理。通过 API 或可下载数据给第三方分发 X 内容，政策一般只允许分发 ID；自动化接口不能直接套用非自动化分发例外。`author_handle`、`published_at`、`url`、离线证据与 App/CLI/MCP 的交付方式须由维护者根据已获实际授权确认，必要时调整为只发 ID、重新获取资料或只提供获准展示。当前契约及 UI 均在本地 fixture 范围验收。[开发者政策](https://docs.x.com/developer-terms/policy) · [展示要求](https://docs.x.com/developer-terms/display-requirements) · [开发者协议](https://docs.x.com/developer-terms/agreement)

## 进入生产前仍需的证据

1. 取得覆盖此产品、自动化目录 API、缓存期限和删除处理的授权，确认可展示及可向第三方输出的字段。
2. 确认首批账号的稳定 ID、授权凭据、UTC 采集频次、最大页数、保留天数、账单硬限额和停用责任人。
3. 在批准限额内测量连续七天的活动账号、原帖、入选仓库、延迟、回查删除和账单，再决定是否启用定时任务与聚合装配。
