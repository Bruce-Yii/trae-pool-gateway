# 决策记录（ADR）

本目录存**不可逆或代价高的选择**，每条一个文件，命名 `YYYY-MM-DD-<slug>.md`。

格式：

```markdown
# <标题>

- 日期：
- 状态：accepted / superseded by <file>
- 背景：当时面对什么
- 选项：考虑过哪些
- 决定：选了哪个
- 依据：实测/issue/上游行为（不写"一般来说"）
- 代价：接受什么不好
```

## 已记录的决策

| 日期 | 决策 | 文件 |
|---|---|---|
| 2026-12-02 | 不用容器，改上游 Release 二进制 + `upstream.lock` 哈希钉扎 | 见 `02-architecture.md`、`UPSTREAM.md` |
| 2026-12-02 | 池子上限 10（软）/12（硬），不随需求放大 | 见 `04-risk.md` |
| 2026-12-03 | 企业号钉企业租户网关以换取 prompt 缓存 | 见 `06-enterprise-accounts.md`、`policy.jq` 注释 |
| 2026-12-03 | 会话粘性 1h（对齐 CLIProxyAPI / sub2api 默认） | 见 `policy.jq`、`README.md` 策略表 |
| 2026-12-03 | 思考档位：接受反代侧不可用，不加自研加密 | 见 `08-thinking-effort.md` |
| 2026-12-03 | 白名单放宽允许 `console.enterprise.trae.cn` / `.py` / `www.apple.com` | 见 `04-risk.md` 对应小节 |

（上表是索引；详细论证在正文文档里。新增真正独立的 ADR 时再单独建文件。）
