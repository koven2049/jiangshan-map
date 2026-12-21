# 公网网站访问统计

所有对外公开的网站在设计和上线验收时遵守本规范。服务端记录页面浏览，管理平台统一采集、去重、聚合和展示。各站无需另建统计库、业务埋点或转化漏斗。

## 服务端日志

在部署目录创建普通文件 `logs/traffic.jsonl`，权限 `0600`，管理账号可读。按 UTF-8 追加，每行一个 JSON 对象，以换行结束。轮转时上一份保留为 `traffic.jsonl.1`。静态站由能识别页面请求的服务端或网关写入。

每次成功浏览只写一条浏览记录。排除健康检查、静态资源、预取、后台 API、轮询及统计上报。支持排除本人访问和内部监控，优先在写入前过滤，也可标记 `exclude:true` 或 `internal:true`。

```jsonl
{"time":"2026-12-21T10:30:00Z","host":"www.example.com","path":"/","visitor":"a8f23c","source":"reddit.com","country":"US","device":"desktop","type":"human","id":"abc123","utm_source":"reddit"}
```

- `time` 用带时区的 ISO 8601 时间。`host` 与管理平台清单域名一致，不带协议和端口。`path` 只写路由模板，如 `/article/:id`。
- `visitor` 是站点内复用的随机匿名标识。`id` 每次浏览独立生成，重试沿用。两者推荐随机 UUID，仅用 1–128 个英文字母、数字、下划线或短横线。
- `source` 只取来源域名，直接访问写 `direct`。有推广渠道时另存清洗后的 `utm_source` 短名，丢弃自由文本。
- `country` 取可信代理提供的两位国家或地区码，缺失写 `unknown`。`device` 取 `desktop`、`mobile`、`tablet` 或 `unknown`。
- `type` 优先依据可信机器人标识，再按 User-Agent 估计。普通浏览器、AI Agent、搜索引擎爬虫、其他机器人、无法判断分别写 `human`、`ai`、`crawler`、`bot`、`unknown`。

不记录 IP、原始 User-Agent、Cookie、凭证、完整 URL、查询串、用户输入、页面内容或其他敏感信息。不要转存原始请求日志。

## 可选的停留时间

复用管理平台的 `static/ui/js/visible-time.js`，随产品静态资源发布。页面传入本次浏览 ID 和本站同源接收地址。

```html
<script defer src="/static/visible-time.js" data-id="{{page_id}}" data-endpoint="/traffic/duration"></script>
```

脚本在页面隐藏、离开或站内换页时上报累计可见秒数，后台时间不计。服务端校验同源、近期签发的 ID、访客归属和时长范围（0–86400 秒），在浏览记录后追加到同一文件。

```jsonl
{"time":"2026-12-21T10:31:25Z","event":"duration","host":"www.example.com","id":"abc123","duration":85}
```

同一 `host` 和 `id` 只取最大累计值，上报不增加 PV。兼容浏览行内直接写 `duration`。未接脚本或未收到上报时省略该字段，时长未知，不计入平均值分母。实测零秒参与平均。

## 上线验收

1. 用页面和过滤请求实测，确认仅有效浏览新增记录，字段已脱敏，站点域名、部署目录与采集清单匹配。无脚本也能统计访问。接入脚本时验证切到后台不计时，重复上报不累加。
2. 用样例核对管理平台口径。默认 PV、UV、访问次数、平均和累计停留仅计人类。UV 按站点和匿名访客去重，同一访客闲置满 30 分钟另计一次访问。AI、爬虫、其他机器人和未知流量分列。
3. 发布后从平台首页流量表进入产品详情，核对采集状态、主要来源和 UTM、地区、设备、访客类型及小时、日、周、月趋势。采集失败或未接入须单独说明，不能当作零访问。
